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

	[DllImport( "advapi32.dll", SetLastError = true )]
	private static extern bool GetTokenInformation( IntPtr token, int kind, out IntPtr value, int size, out int returned );
	[DllImport( "advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true )]
	private static extern bool CreateProcessWithTokenW( SafeFileHandle token, int logonFlags, string application,
		StringBuilder arguments, int flags, IntPtr environment, string directory, ref StartupInfo startup, out ProcessInfo process );
	[DllImport( "advapi32.dll", SetLastError = true )]
	private static extern bool SaferCreateLevel( int scope, int level, int flags, out IntPtr result, IntPtr reserved );
	[DllImport( "advapi32.dll", SetLastError = true )]
	private static extern bool SaferComputeTokenFromLevel( IntPtr level, IntPtr input, out IntPtr result, int flags, IntPtr reserved );
	[DllImport( "advapi32.dll" )]
	private static extern bool SaferCloseLevel( IntPtr level );
	[DllImport( "kernel32.dll" )]
	private static extern bool CloseHandle( IntPtr handle );

	private static SafeFileHandle UserToken( WindowsIdentity user ) {

		const int TokenLinkedToken = 19;
		IntPtr token;
		int size;
		if ( GetTokenInformation( user.Token, TokenLinkedToken, out token, IntPtr.Size, out size ) )
			return new SafeFileHandle( token, true );

		// With UAC disabled there is no linked token. Windows' Normal User level
		// removes administrative groups and privileges from this account's token.
		const int UserScope = 2, NormalUser = 0x20000, Open = 1;
		IntPtr level;
		if ( !SaferCreateLevel( UserScope, NormalUser, Open, out level, IntPtr.Zero ) )
			throw new Win32Exception();

		try {
			if ( !SaferComputeTokenFromLevel( level, user.Token, out token, 0, IntPtr.Zero ) )
				throw new Win32Exception();
			return new SafeFileHandle( token, true );
		} finally {
			SaferCloseLevel( level );
		}
	}

	public static void Start( string executable, string directory ) {

		using ( var user = WindowsIdentity.GetCurrent() ) {
			if ( !new WindowsPrincipal( user ).IsInRole( WindowsBuiltInRole.Administrator ) ) {
				using ( Process.Start( new ProcessStartInfo {
					FileName = executable, WorkingDirectory = directory, UseShellExecute = false
				} ) ) { }
				return;
			}

			using ( SafeFileHandle token = UserToken( user ) )
			using ( var limited = new WindowsIdentity( token.DangerousGetHandle() ) ) {
				if ( !user.User.Equals( limited.User ) || new WindowsPrincipal( limited ).IsInRole( WindowsBuiltInRole.Administrator ) )
					throw new InvalidOperationException( "Could not open AgentSubSystem as the installing Windows user." );
				var startup = new StartupInfo { Size = Marshal.SizeOf( typeof( StartupInfo ) ) };
				ProcessInfo process;
				if ( !CreateProcessWithTokenW( token, 0, executable, new StringBuilder( "\"" + executable + "\"" ),
					0, IntPtr.Zero, directory, ref startup, out process ) ) throw new Win32Exception();

				CloseHandle( process.Thread );
				CloseHandle( process.Process );
			}
		}
	}
}
