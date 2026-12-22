// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32.SafeHandles;

// Keep the interactive launcher at ordinary user privileges, including when a developer
// starts the per-user MSI from an elevated terminal.
public static class OpenInstalledUserApp {
	[StructLayout( LayoutKind.Sequential, CharSet = CharSet.Unicode )]
	private struct StartupInfo {
		internal int Size;
		internal string Reserved, Desktop, Title;
		internal int X, Y, Width, Height, CharsX, CharsY, Fill, Flags;
		internal short Show, ReservedSize;
		internal IntPtr ReservedData, Input, Output, Error;
	}

	[StructLayout( LayoutKind.Sequential )]
	private struct ProcessInfo {
		internal IntPtr Process, Thread;
		internal int ProcessId, ThreadId;
	}

	[StructLayout( LayoutKind.Sequential )]
	private struct JobLimits {
		internal long ProcessTime, JobTime;
		internal int Flags;
		internal UIntPtr MinWorkingSet, MaxWorkingSet;
		internal int ActiveProcesses;
		internal UIntPtr Affinity;
		internal int Priority, Scheduling;
	}

	private const int JobObjectBasicLimitInformation = 2;
	private const int JobBreakawayOk = 0x0800;
	private const int JobKillOnClose = 0x2000;
	private const int CreateBreakawayFromJob = 0x01000000;
	private const int TokenAssignPrimary = 0x0001;
	private const int TokenDuplicate = 0x0002;
	private const int TokenQuery = 0x0008;
	private const int TokenAdjustDefault = 0x0080;
	private const int TokenAdjustSession = 0x0100;
	private const int TokenLinkedToken = 19;
	private const int TokenElevation = 20;
	private const int SecurityImpersonation = 2;
	private const int TokenPrimary = 1;
	private const int ProcessQueryLimited = 0x1000;
	private const int ErrorAccessDenied = 5;
	private const int ErrorPrivilegeNotHeld = 1314;
	private const int ErrorBadImpersonation = 1346;
	// A zero flag value also requests a new process group. A job object can refuse that.
	private const int CreateDefaultErrorMode = 0x04000000;

	[DllImport( "advapi32.dll", SetLastError = true )]
	private static extern bool GetTokenInformation( IntPtr token, int kind, IntPtr buffer, int size, out int returned );
	[DllImport( "advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true )]
	private static extern bool CreateProcessWithTokenW( SafeFileHandle token, int logonFlags, string application,
		StringBuilder arguments, int flags, IntPtr environment, string directory, ref StartupInfo startup, out ProcessInfo process );
	[DllImport( "advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true )]
	private static extern bool CreateProcessAsUserW( SafeFileHandle token, string application, StringBuilder arguments,
		IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, int flags, IntPtr environment,
		string directory, ref StartupInfo startup, out ProcessInfo process );
	[DllImport( "advapi32.dll", SetLastError = true )]
	private static extern bool DuplicateTokenEx( IntPtr existing, int access, IntPtr attributes, int impersonation, int type, out IntPtr primary );
	[DllImport( "advapi32.dll", SetLastError = true )]
	private static extern bool OpenProcessToken( IntPtr process, int access, out IntPtr token );
	[DllImport( "advapi32.dll", SetLastError = true )]
	private static extern bool SaferCreateLevel( int scope, int level, int flags, out IntPtr result, IntPtr reserved );
	[DllImport( "advapi32.dll", SetLastError = true )]
	private static extern bool SaferComputeTokenFromLevel( IntPtr level, IntPtr input, out IntPtr result, int flags, IntPtr reserved );
	[DllImport( "advapi32.dll" )]
	private static extern bool SaferCloseLevel( IntPtr level );
	[DllImport( "kernel32.dll" )]
	private static extern bool QueryInformationJobObject( IntPtr job, int kind, out JobLimits limits, int size, out int returned );
	[DllImport( "kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true )]
	private static extern bool CreateProcessW( string application, StringBuilder arguments, IntPtr processAttributes,
		IntPtr threadAttributes, bool inheritHandles, int flags, IntPtr environment, string directory,
		ref StartupInfo startup, out ProcessInfo process );
	[DllImport( "kernel32.dll", SetLastError = true )]
	private static extern IntPtr OpenProcess( int access, bool inherit, int processId );
	[DllImport( "kernel32.dll" )]
	private static extern bool CloseHandle( IntPtr handle );

	private static IntPtr ReadLinkedToken( IntPtr token ) {

		IntPtr buffer = Marshal.AllocHGlobal( IntPtr.Size );
		try {
			int returned;
			if ( !GetTokenInformation( token, TokenLinkedToken, buffer, IntPtr.Size, out returned ) )
				return IntPtr.Zero;
			return Marshal.ReadIntPtr( buffer );
		} finally {
			Marshal.FreeHGlobal( buffer );
		}
	}

	private static bool IsElevated( IntPtr token ) {

		IntPtr buffer = Marshal.AllocHGlobal( 4 );
		try {
			int returned;
			if ( !GetTokenInformation( token, TokenElevation, buffer, 4, out returned ) )
				throw new Win32Exception();
			return Marshal.ReadInt32( buffer ) != 0;
		} finally {
			Marshal.FreeHGlobal( buffer );
		}
	}

	// With UAC disabled there is no linked token. Windows' Normal User level removes
	// administrative groups and privileges from this account's token.
	private static IntPtr NormalUserToken( IntPtr token ) {

		const int UserScope = 2, NormalUser = 0x20000, Open = 1;
		IntPtr level;
		if ( !SaferCreateLevel( UserScope, NormalUser, Open, out level, IntPtr.Zero ) )
			throw new Win32Exception();

		try {
			IntPtr result;
			if ( !SaferComputeTokenFromLevel( level, token, out result, 0, IntPtr.Zero ) )
				throw new Win32Exception();
			return result;
		} finally {
			SaferCloseLevel( level );
		}
	}

	private static SafeFileHandle CopyPrimary( IntPtr source ) {

		int[] access = {
			TokenAssignPrimary | TokenDuplicate | TokenQuery | TokenAdjustDefault | TokenAdjustSession,
			TokenAssignPrimary | TokenDuplicate | TokenQuery | TokenAdjustDefault
		};

		int error = 0;
		foreach ( int mask in access ) {
			IntPtr primary;
			if ( DuplicateTokenEx( source, mask, IntPtr.Zero, SecurityImpersonation, TokenPrimary, out primary ) )
				return new SafeFileHandle( primary, true );
			error = Marshal.GetLastWin32Error();
		}

		// A same-access copy keeps an unusable impersonation level and cannot start a process.
		throw new Win32Exception( error );
	}

	private static SafeFileHandle UserToken( WindowsIdentity user ) {

		IntPtr source = ReadLinkedToken( user.Token );
		if ( source == IntPtr.Zero )
			source = NormalUserToken( user.Token );

		try {
			return CopyPrimary( source );
		} finally {
			CloseHandle( source );
		}
	}

	// Explorer already runs as this user's ordinary token. Its handle can be duplicated
	// when the linked token from the elevated process cannot start a program.
	private static SafeFileHandle ExplorerToken( WindowsIdentity user ) {

		int session;
		using ( var current = Process.GetCurrentProcess() )
			session = current.SessionId;

		foreach ( var found in Process.GetProcessesByName( "explorer" ) ) {
			using ( found ) {
				IntPtr process = IntPtr.Zero;
				try {
					if ( found.SessionId != session ) continue;
					process = OpenProcess( ProcessQueryLimited, false, found.Id );
				} catch ( Win32Exception ) {
					continue;
				} catch ( InvalidOperationException ) {
					continue;
				}
				if ( process == IntPtr.Zero ) continue;

				try {
					IntPtr token;
					if ( !OpenProcessToken( process, TokenDuplicate, out token ) ) continue;

					SafeFileHandle primary = null;
					try {
						primary = CopyPrimary( token );
						using ( var owner = new WindowsIdentity( primary.DangerousGetHandle() ) ) {
							if ( !user.User.Equals( owner.User ) || IsAdministrator( owner, primary.DangerousGetHandle() ) ) {
								primary.Dispose();
								primary = null;
								continue;
							}
						}
						SafeFileHandle ready = primary;
						primary = null;
						return ready;
					} catch ( Win32Exception ) {
						continue;
					} catch ( ArgumentException ) {
						continue;
					} finally {
						CloseHandle( token );
						if ( primary != null ) primary.Dispose();
					}
				} finally {
					CloseHandle( process );
				}
			}
		}

		return null;
	}

	private static bool IsAdministrator( WindowsIdentity user, IntPtr token ) {

		return IsElevated( token ) || new WindowsPrincipal( user ).IsInRole( WindowsBuiltInRole.Administrator );
	}

	private static void RejectWrongUser( WindowsIdentity user, SafeFileHandle token ) {

		using ( var limited = new WindowsIdentity( token.DangerousGetHandle() ) ) {
			if ( !user.User.Equals( limited.User ) || IsAdministrator( limited, token.DangerousGetHandle() ) )
				throw new Win32Exception( ErrorAccessDenied, "Could not open AgentSubSystem as the installing Windows user." );
		}
	}

	// A temporary installer job may close long after setup returns. Only request a
	// separate lifetime when Windows explicitly permits it for that kind of job.
	private static void StartOnDesktop( string executable, string directory ) {

		JobLimits limits;
		int returned;
		const int required = JobBreakawayOk | JobKillOnClose;
		bool independent = QueryInformationJobObject( IntPtr.Zero, JobObjectBasicLimitInformation,
			out limits, Marshal.SizeOf( typeof( JobLimits ) ), out returned ) && ( limits.Flags & required ) == required;

		// Inherit the installing user's session and environment, never setup's pipe handles.
		int flags = independent ? CreateBreakawayFromJob : 0;
		ProcessInfo process;

		while ( true ) {
			var startup = new StartupInfo { Size = Marshal.SizeOf( typeof( StartupInfo ) ) };
			var command = new StringBuilder( "\"" + executable + "\"" );
			if ( CreateProcessW( executable, command, IntPtr.Zero, IntPtr.Zero, false, flags,
				IntPtr.Zero, directory, ref startup, out process ) ) break;

			// A containing job may still deny the request. Retry with ordinary inheritance.
			int error = Marshal.GetLastWin32Error();
			if ( flags == 0 || error != ErrorAccessDenied ) throw new Win32Exception( error );
			flags = 0;
		}
		CloseHandle( process.Thread );
		CloseHandle( process.Process );
	}

	private static void StartWithToken( SafeFileHandle token, string executable, string directory ) {

		var startup = new StartupInfo {
			Size = Marshal.SizeOf( typeof( StartupInfo ) ),
			Desktop = @"winsta0\default"
		};
		ProcessInfo process;
		var command = new StringBuilder( "\"" + executable + "\"" );

		if ( CreateProcessAsUserW( token, executable, command, IntPtr.Zero, IntPtr.Zero,
			false, 0, IntPtr.Zero, directory, ref startup, out process ) ) {
			CloseHandle( process.Thread );
			CloseHandle( process.Process );
			return;
		}

		int error = Marshal.GetLastWin32Error();
		if ( error != ErrorAccessDenied && error != ErrorPrivilegeNotHeld )
			throw new Win32Exception( error );

		command = new StringBuilder( "\"" + executable + "\"" );
		if ( !CreateProcessWithTokenW( token, 0, executable, command, CreateDefaultErrorMode,
			IntPtr.Zero, directory, ref startup, out process ) )
			throw new Win32Exception();

		CloseHandle( process.Thread );
		CloseHandle( process.Process );
	}

	internal static bool CanOpenDesktop( int sessionId, bool interactive ) {
		return sessionId != 0 && interactive;
	}

	// A split administrator has a linked ordinary token. An auto-elevated runner token does not.
	internal static bool HasOrdinaryUserToken() {

		using ( var user = WindowsIdentity.GetCurrent() ) {
			if ( !new WindowsPrincipal( user ).IsInRole( WindowsBuiltInRole.Administrator ) )
				return true;

			IntPtr linked = ReadLinkedToken( user.Token );
			if ( linked == IntPtr.Zero ) return false;
			CloseHandle( linked );
			return true;
		}
	}

	public static bool HasInteractiveDesktop {
		get {
			using ( var current = Process.GetCurrentProcess() )
				return CanOpenDesktop( current.SessionId, Environment.UserInteractive );
		}
	}

	public static void Start( string executable, string directory ) {

		if ( !HasInteractiveDesktop ) return;

		// CreateProcessW uses the process token even when the thread is impersonating.
		using ( var impersonated = WindowsIdentity.GetCurrent( true ) ) {
			if ( impersonated != null ) throw new Win32Exception( ErrorAccessDenied );
		}

		using ( var user = WindowsIdentity.GetCurrent() ) {
			if ( !IsAdministrator( user, user.Token ) ) {
				StartOnDesktop( executable, directory );
				return;
			}

			try {
				using ( SafeFileHandle token = UserToken( user ) ) {
					RejectWrongUser( user, token );
					StartWithToken( token, executable, directory );
				}
			} catch ( Win32Exception error ) {
				if ( error.NativeErrorCode != ErrorAccessDenied && error.NativeErrorCode != ErrorBadImpersonation ) throw;

				using ( SafeFileHandle explorer = ExplorerToken( user ) ) {
					if ( explorer == null ) throw;
					RejectWrongUser( user, explorer );
					StartWithToken( explorer, executable, directory );
				}
			}
		}
	}
}
