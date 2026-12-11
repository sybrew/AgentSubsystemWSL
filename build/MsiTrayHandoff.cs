// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Management;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;

internal static class MsiTrayHandoff {
	private delegate bool WindowVisitor( IntPtr window, IntPtr context );

	[DllImport( "user32.dll" )]
	private static extern bool EnumWindows( WindowVisitor visitor, IntPtr context );
	[DllImport( "user32.dll" )]
	private static extern uint GetWindowThreadProcessId( IntPtr window, out int process );
	[DllImport( "user32.dll", CharSet = CharSet.Unicode )]
	private static extern int GetWindowText( IntPtr window, StringBuilder text, int length );
	[DllImport( "user32.dll", CharSet = CharSet.Unicode )]
	private static extern int GetClassName( IntPtr window, StringBuilder name, int length );
	[DllImport( "user32.dll" )]
	private static extern bool IsWindowEnabled( IntPtr window );
	[DllImport( "user32.dll" )]
	private static extern bool IsWindowVisible( IntPtr window );
	[DllImport( "user32.dll" )]
	private static extern bool PostThreadMessage( uint thread, uint message, UIntPtr wParam, IntPtr lParam );
	[DllImport( "shell32.dll", CharSet = CharSet.Unicode )]
	private static extern IntPtr CommandLineToArgvW( string command, out int count );
	[DllImport( "kernel32.dll" )]
	private static extern IntPtr LocalFree( IntPtr block );

	private static bool Same( string left, string right ) {
		return string.Equals( left, right, StringComparison.OrdinalIgnoreCase );
	}

	private static readonly string SystemPowerShell = Path.Combine(
		Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"
	);

	private static bool TrayCommand( string command, string entry, out bool startup ) {

		startup = false;
		if ( string.IsNullOrEmpty( command ) ) return false;
		int count;
		IntPtr args = CommandLineToArgvW( command, out count );
		if ( args == IntPtr.Zero ) return false;

		try {
			string[] expected = { SystemPowerShell, "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass",
				"-STA", "-WindowStyle", "Hidden", "-File", entry, "-Startup" };
			startup = count == expected.Length;
			if ( !startup && count != expected.Length - 1 ) return false;

			for ( int i = 0; i < count; ++i ) {
				string value = Marshal.PtrToStringUni( Marshal.ReadIntPtr( args, i * IntPtr.Size ) );
				if ( !Same( value, expected[i] ) ) return false;
			}
			return true;
		} finally {
			LocalFree( args );
		}
	}

	private static bool HasPowerShellChild( int parent ) {

		string select = "SELECT ProcessId FROM Win32_Process WHERE Name='powershell.exe' AND ParentProcessId=" + parent;

		using ( var search = new ManagementObjectSearcher( select ) )
		using ( var children = search.Get() )
			return children.Count != 0;
	}

	private static bool LegacyWorkerActive( string sid ) {

		Mutex worker;

		if ( !Mutex.TryOpenExisting( @"Local\AgentsWSL-Apply-" + sid, MutexRights.Synchronize, out worker ) ) return false;
		worker.Dispose();

		return true;
	}

	private static bool CloseLegacyWindow( int processId, bool startup ) {

		uint hidden = 0, main = 0;
		bool modal = false;

		EnumWindows( delegate( IntPtr window, IntPtr unused ) {
			int owner;
			uint thread = GetWindowThreadProcessId( window, out owner );
			if ( owner != processId ) return true;

			var name = new StringBuilder( 256 );
			GetClassName( window, name, name.Capacity );
			if ( !name.ToString().StartsWith( "WindowsForms10.", StringComparison.Ordinal ) ) {
				if ( IsWindowVisible( window ) ) modal = true;
				return true;
			}

			var title = new StringBuilder( 80 );
			GetWindowText( window, title, title.Capacity );

			if ( title.ToString() == "AgentSubSystem" ) {
				main = thread;
				if ( !IsWindowEnabled( window ) ) modal = true;
			} else if ( IsWindowVisible( window ) ) {
				modal = true;
			} else {
				hidden = thread;
			}
			return true;
		}, IntPtr.Zero );

		// Tray-only startup may have only the notification icon's window. Quit this
		// verified WinForms loop normally, allowing Application.Run to return into finally.
		uint target = main != 0 ? main : startup ? hidden : 0;
		return !modal && target != 0 && PostThreadMessage( target, 0x0012 /* WM_QUIT */, UIntPtr.Zero, IntPtr.Zero );
	}

	private static void CloseGui( Process launcher, ManagementObject child, string entry, string sid ) {

		bool startup;
		if ( !TrayCommand( child["CommandLine"] as string, entry, out startup ) ) return;
		if ( !Same( child["ExecutablePath"] as string, SystemPowerShell ) ) return;

		using ( var owner = child.InvokeMethod( "GetOwnerSid", null, null ) ) {
			if ( (uint)owner["ReturnValue"] != 0 || !Same( owner["Sid"] as string, sid ) ) return;
		}

		using ( var gui = Process.GetProcessById( Convert.ToInt32( child["ProcessId"], CultureInfo.InvariantCulture ) ) ) {
			if ( gui.SessionId != launcher.SessionId || gui.StartTime < launcher.StartTime || launcher.HasExited ) return;
			string name = @"Local\AgentSubSystem.Setup.Close." + gui.Id.ToString( CultureInfo.InvariantCulture );
			var elapsed = Stopwatch.StartNew();

			while ( !gui.HasExited && elapsed.Elapsed.TotalSeconds < 20 ) {
				EventWaitHandle signal;
				if ( EventWaitHandle.TryOpenExisting( name, EventWaitHandleRights.Modify, out signal ) ) {
					using ( signal ) {
						while ( !gui.HasExited && elapsed.Elapsed.TotalSeconds < 20 ) {
							signal.Set();
							gui.WaitForExit( 500 );
						}
						// A canceled or timed-out installation must not leave a pending close.
						signal.Reset();
					}
					break;
				}
				if ( !LegacyWorkerActive( sid ) && !HasPowerShellChild( gui.Id ) && CloseLegacyWindow( gui.Id, startup ) ) {
					gui.WaitForExit( 5000 );
					break;
				}
				gui.WaitForExit( 500 );
			}
			if ( gui.HasExited ) launcher.WaitForExit( 3000 );
		}
	}

	internal static void Close( string directory ) {

		string executable = Path.Combine( directory, "AgentsWSL.exe" );
		string entry      = Path.Combine( directory, "AgentsWSL.ps1" );
		int session;
		using ( var self = Process.GetCurrentProcess() ) session = self.SessionId;

		using ( var user = WindowsIdentity.GetCurrent() ) {
			foreach ( var found in Process.GetProcessesByName( "AgentsWSL" ) ) {
				using ( var launcher = found ) {
					try {
						if ( launcher.SessionId != session || !Same( launcher.MainModule.FileName, executable ) ) continue;
						string select = "SELECT * FROM Win32_Process WHERE Name='powershell.exe' AND ParentProcessId=" + launcher.Id;

						using ( var query = new ManagementObjectSearcher( select ) )
						using ( var children = query.Get() ) {
							foreach ( ManagementObject child in children ) {
								using ( child ) CloseGui( launcher, child, entry, user.User.Value );
							}
						}
					} catch ( InvalidOperationException ) {
						// Either side may have exited since the process snapshot.
					} catch ( ArgumentException ) {
						// Process.GetProcessById can race the GUI's exit.
					} catch ( Win32Exception ) {
						// A different user's or protected process is outside our handoff.
					} catch ( UnauthorizedAccessException ) {
						// The native preflight will recheck the file and offer Retry.
					} catch ( ManagementException ) {
						// WMI may already have discarded the child record.
					}
				}
			}
		}
	}

	internal static void Open( string directory ) {
		string executable = Path.Combine( directory, "AgentsWSL.exe" );
		OpenInstalledUserApp.Start( executable, directory );
	}
}
