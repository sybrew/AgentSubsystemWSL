// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;

namespace AgentsWSL {
	// Use the Unicode shell interface for installation folders outside the local ANSI code page.
	[ComImport, Guid( "00021401-0000-0000-C000-000000000046" )]
	internal class ShellLink {}

	[ComImport, Guid( "000214F9-0000-0000-C000-000000000046" ), InterfaceType( ComInterfaceType.InterfaceIsIUnknown )]
	internal interface IShellLinkW {
		void GetPath(
			[Out, MarshalAs( UnmanagedType.LPWStr )] StringBuilder file,
			int size,
			IntPtr findData,
			uint flags
		);

		void GetIDList( out IntPtr list );

		void SetIDList( IntPtr list );

		void GetDescription(
			[Out, MarshalAs( UnmanagedType.LPWStr )] StringBuilder text,
			int size
		);

		void SetDescription( [MarshalAs( UnmanagedType.LPWStr )] string text );

		void GetWorkingDirectory(
			[Out, MarshalAs( UnmanagedType.LPWStr )] StringBuilder path,
			int size
		);

		void SetWorkingDirectory( [MarshalAs( UnmanagedType.LPWStr )] string path );

		void GetArguments(
			[Out, MarshalAs( UnmanagedType.LPWStr )] StringBuilder text,
			int size
		);

		void SetArguments( [MarshalAs( UnmanagedType.LPWStr )] string arguments );

		void GetHotkey( out short key );

		void SetHotkey( short key );

		void GetShowCmd( out int showCommand );

		void SetShowCmd( int showCommand );

		void GetIconLocation(
			[Out, MarshalAs( UnmanagedType.LPWStr )] StringBuilder path,
			int size,
			out int index
		);

		void SetIconLocation( [MarshalAs( UnmanagedType.LPWStr )] string path, int index );

		void SetRelativePath(
			[MarshalAs( UnmanagedType.LPWStr )] string path,
			uint reserved
		);

		void Resolve( IntPtr window, uint flags );

		void SetPath( [MarshalAs( UnmanagedType.LPWStr )] string path );
	}

	public static class Shortcut {
		public static string[] Read( string file ) {

			object instance = new ShellLink();

			try {
				var link = (IShellLinkW)instance;
				( (IPersistFile)instance ).Load( file, 0 );
				var description = new StringBuilder( 1024 );
				var target      = new StringBuilder( 32768 );
				var arguments   = new StringBuilder( 32768 );
				link.GetDescription( description, description.Capacity );
				link.GetPath( target, target.Capacity, IntPtr.Zero, 4 );
				link.GetArguments( arguments, arguments.Capacity );

				return new string[] { target.ToString(), description.ToString(), arguments.ToString() };
			} finally {
				Marshal.FinalReleaseComObject( instance );
			}
		}

		public static void Write(
			string file,
			string programDirectory,
			string description
		) {
			Write( file, programDirectory, description, "" );
		}

		public static void Write(
			string file,
			string programDirectory,
			string description,
			string arguments
		) {

			object instance = new ShellLink();

			try {
				var link = (IShellLinkW)instance;
				link.SetPath( Path.Combine( programDirectory, "AgentsWSL.exe" ) );
				link.SetWorkingDirectory( programDirectory );
				link.SetDescription( description );
				link.SetArguments( arguments );
				link.SetIconLocation(
					Path.Combine( programDirectory, "AgentsWSL.exe" ),
					0
				);
				( (IPersistFile)instance ).Save( file, true );
			} finally {
				Marshal.FinalReleaseComObject( instance );
			}
		}

		public const string StartupDescription = "Start AgentSubSystem in the system tray";
		public const string StartupArguments   = "--startup";

		public static bool IsStartupLink( string[] link, string launcher ) {
			return String.Equals( link[0], launcher, StringComparison.OrdinalIgnoreCase )
				&& link[1] == StartupDescription && link[2] == StartupArguments;
		}

		public static void WriteStartup( string file, string programDirectory, bool replace ) {

			string temporary = Path.Combine( Path.GetDirectoryName( file ), Guid.NewGuid().ToString( "N" ) + ".tmp" );

			try {
				Write( temporary, programDirectory, StartupDescription, StartupArguments );

				if ( !IsStartupLink( Read( temporary ), Path.Combine( programDirectory, "AgentsWSL.exe" ) ) )
					throw new IOException( "Windows could not verify the startup shortcut." );

				if ( replace )
					File.Replace( temporary, file, null );
				else
					File.Move( temporary, file );
			} finally {
				File.Delete( temporary );
			}
		}
	}
}
