// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32;

internal static class MsiCleanup {
	private static bool OwnedDescription( string value ) {
		return value == "AgentSubSystem per-user sandbox manager" || value == "Agents WSL per-user sandbox manager";
	}

	private static bool SamePath( string left, string right ) {
		return string.Equals( left, right, StringComparison.OrdinalIgnoreCase );
	}

	private static void ClearModernMenu( string directory ) {

		const string state = @"Software\AgentsWSL\ExplorerIntegration";

		using ( var key = Registry.CurrentUser.OpenSubKey( state ) ) {
			if ( key == null || !SamePath( key.GetValue( "Directory" ) as string, directory ) )
				return;
			string family = key.GetValue( "Family" ) as string;

			if ( family == null || !System.Text.RegularExpressions.Regex.IsMatch(
				family, @"\ASybrew\.AgentsSubsystem\.Explorer_[a-z0-9]{13}\z"
			) )
				throw new InvalidDataException( "Unrecognized Explorer integration registration." );

			// A full uninstall has already removed the program scripts at this point.
			string command = "$ErrorActionPreference='Stop'; Get-AppxPackage -Name Sybrew.AgentsSubsystem.Explorer"
				+ " | Where-Object PackageFamilyName -eq '" + family + "'"
				+ " | ForEach-Object { Remove-AppxPackage -Package $_.PackageFullName }";
			var start = new System.Diagnostics.ProcessStartInfo {
				FileName = Path.Combine( Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe" ),
				Arguments = "-NoProfile -NonInteractive -EncodedCommand "
					+ Convert.ToBase64String( System.Text.Encoding.Unicode.GetBytes( command ) ),
				UseShellExecute = false, CreateNoWindow = true
			};

			using ( var worker = System.Diagnostics.Process.Start( start ) ) {
				worker.WaitForExit();

				if ( worker.ExitCode != 0 )
					throw new IOException( "Windows could not remove the Explorer package." );
			}
		}
		Registry.CurrentUser.DeleteSubKey( state, false );
	}

	private static void ClearStartup( string directory ) {

		string launcher = Path.Combine( directory, "AgentsWSL.exe" );
		string programs = Environment.GetFolderPath( Environment.SpecialFolder.Programs );
		string startup  = Environment.GetFolderPath( Environment.SpecialFolder.Startup );

		if ( !String.IsNullOrEmpty( startup ) ) {
			string link = Path.Combine( startup, "AgentSubSystem.lnk" );

			if ( File.Exists( link ) && AgentsWSL.Shortcut.IsStartupLink( AgentsWSL.Shortcut.Read( link ), launcher ) )
				File.Delete( link );
		}

		foreach ( string entryName in new[] { "AgentSubSystem.lnk", "Agents SubSystem.lnk", "Agents WSL.lnk" } ) {
			string shortcut = Path.Combine( programs, entryName );

			if ( !File.Exists( shortcut ) ) continue;
			string[] link = AgentsWSL.Shortcut.Read( shortcut );

			if ( SamePath( link[0], launcher ) && OwnedDescription( link[1] ) && string.IsNullOrEmpty( link[2] ) )
				File.Delete( shortcut );
		}

		dynamic scheduler = Activator.CreateInstance( Type.GetTypeFromProgID( "Schedule.Service", true ) );
		scheduler.Connect();
		dynamic folder = scheduler.GetFolder( @"\" );
		string name    = "AgentsWSL-" + WindowsIdentity.GetCurrent().User.Value;
		dynamic task;

		try {
			task = folder.GetTask( name );
		} catch ( FileNotFoundException ) {
			return;
		} catch ( COMException error ) {
			if ( error.HResult == unchecked( (int) 0x80070002 ) ) return; // Task doesn't exist.
			throw;
		}

		dynamic definition = task.Definition;
		dynamic actions    = definition.Actions;

		if ( OwnedDescription( (string) definition.RegistrationInfo.Description ) && actions.Count == 1 ) {
			dynamic action = actions[1];

			if ( action.Type == 0 && SamePath( (string) action.Path, launcher )
				&& string.IsNullOrEmpty( (string) action.Arguments ) ) {
				folder.DeleteTask( name, 0 );
			}
		}
	}

	private static void ClearResume( string directory ) {

		const string name = "AgentsWSLSetupResume";
		string setup      = Path.Combine( directory, "Setup.ps1" );
		string powershell = Path.Combine( Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe" );
		string command    = "\"" + powershell + "\" -NoProfile -ExecutionPolicy Bypass -Command \"& (Get-ItemPropertyValue HKCU:\\Software\\AgentsWSL ResumeScript) -ResumeSetup\"";

		using ( var state = Registry.CurrentUser.OpenSubKey( @"Software\AgentsWSL", true ) ) {
			if ( state == null || !SamePath( state.GetValue( "ResumeScript" ) as string, setup ) )
				return;

			using ( var once = Registry.CurrentUser.OpenSubKey( @"Software\Microsoft\Windows\CurrentVersion\RunOnce", true ) ) {
				if ( once != null && (string) once.GetValue( name ) == command )
					once.DeleteValue( name );
			}

			state.DeleteValue( "ResumeScript" );
		}
	}

	// Windows Installer invokes these actions as the installing user.
	[STAThread]
	private static int Main( string[] args ) {

		if ( args.Length < 1 || args.Length > 2 || !Path.IsPathRooted( args[args.Length - 1] ) )
			return 1;

		try {
			string directory = Path.GetFullPath( args[args.Length - 1] ).TrimEnd( Path.DirectorySeparatorChar );
			if ( args.Length == 2 ) {
				if ( args[0] == "--close" ) MsiTrayHandoff.Close( directory );
				else if ( args[0] == "--open" ) MsiTrayHandoff.Open( directory );
				else return 1;

				return 0;
			}
			try {
				AgentsWSL.CodexPreferences.Sync(
					AgentsWSL.CodexPreferences.UserFile(), Path.Combine( directory, "AgentsWSL.exe" ), true
				);
			} catch ( Exception ) {
				Console.Error.WriteLine( "Could not remove the Codex editor registration." );
			}
			ClearModernMenu( directory );
			AgentsWSL.ExplorerMenus.Uninstall( Registry.CurrentUser, Path.Combine( directory, "AgentsWSL.exe" ) );
			ClearResume( directory );
			ClearStartup( directory );

			return 0;
		} catch ( Exception error ) {
			Console.Error.WriteLine( error.Message );

			if ( args[0] == "--open" && error is Win32Exception )
				return ( (Win32Exception) error ).NativeErrorCode;
			return 1;
		}
	}
}
