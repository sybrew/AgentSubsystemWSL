// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

// Only Antigravity uses this adapter. Its SSH extension reads its custom config
// to list hosts but omits -F when connecting. Pin that client to its own host.
// Build with build\Build-Launcher.ps1 -IncludeSshAdapter.
using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Threading.Tasks;

internal static class AgentsOpenSsh {
	private const string AntigravityHost = "agentswsl-antigravity";

	private static Process StartSsh( ProcessStartInfo start ) {
		// .NET Framework flushes a text preamble before BaseStream is available.
		// Preserve the editor's code page and forward only bytes it supplied.
		var original = Console.InputEncoding;

		if ( original.CodePage != 65001 || original.GetPreamble().Length == 0 )
			return Process.Start( start );

		try {
			Console.InputEncoding = new System.Text.UTF8Encoding( false );

			return Process.Start( start );
		} finally {
			Console.InputEncoding = original;
		}
	}

	private static async Task SendInput( Stream destination ) {
		using ( destination ) {
			try {
				var source = Console.OpenStandardInput();
				var buffer = new byte[81920];
				int count;

				while ( ( count = await source.ReadAsync( buffer, 0, buffer.Length ) ) != 0 ) {
					await destination.WriteAsync( buffer, 0, count );
					// The editor can wait for a reply before sending its next byte.
					await destination.FlushAsync();
				}
			} catch ( IOException ) { /* SSH can exit before the sender closes its pipe. */
			}
		}
	}

	private static int RunSsh( string program, string arguments ) {
		var start = new ProcessStartInfo {
			FileName               = program,
			Arguments              = arguments,
			UseShellExecute        = false,
			CreateNoWindow         = true,
			RedirectStandardInput  = true,
			RedirectStandardOutput = true,
			RedirectStandardError  = true
		};

		using ( var child = StartSsh( start ) ) {
			var output = child.StandardOutput.BaseStream.CopyToAsync( Console.OpenStandardOutput() );
			var errors = child.StandardError.BaseStream.CopyToAsync( Console.OpenStandardError() );
			var input  = SendInput( child.StandardInput.BaseStream );
			child.WaitForExit();
			Task.WaitAll( output, errors );

			if ( input.IsFaulted )
				throw input.Exception.GetBaseException();

			return child.ExitCode;
		}
	}

	private static int Main( string[] args ) {
		try {
			string arguments;

			if ( args.Length == 1 && args[0] == "-V" ) {
				arguments = "-V";
			} else {
				// This is the command issued by the bundled Remote SSH extension.
				// RemoteCommand=none is added by the vendor when a host has a RemoteCommand.
				int i = 0;

				if ( args.Length < 6 || args[i++] != "-v" || args[i++] != "-T" )
					throw new ArgumentException( "Expected an Antigravity SSH connection." );

				if ( args[i] == "-o" && args[i + 1] == "RemoteCommand=none" )
					i += 2;

				if ( args.Length != i + 4 || args[i++] != "-D" )
					throw new ArgumentException( "Expected the editor's dynamic forwarding port." );

				int port;

				if ( !int.TryParse(
					args[i++],
					NumberStyles.None,
					CultureInfo.InvariantCulture,
					out port
				)
					|| port < 1 || port > 65535
					|| args[i++] != AntigravityHost
					|| ( args[i] != "bash -s" && args[i] != "bash -s -l" ) ) {
					throw new ArgumentException( "Unexpected editor SSH destination or command." );
				}

				string path = Environment.GetEnvironmentVariable( "AGENTSWSL_SSH_CONFIG" );

				if ( String.IsNullOrEmpty( path )
					|| !Path.IsPathRooted( path )
					|| path.IndexOf( '"' ) >= 0
					|| !File.Exists( path ) ) {
					throw new IOException( "The private AgentSubSystem SSH configuration is unavailable." );
				}

				arguments = "-F \""
					+ Path.GetFullPath( path )
					+ "\" -v -T -o RemoteCommand=none -D 127.0.0.1:"
					+ port.ToString( CultureInfo.InvariantCulture )
					+ " "
					+ AntigravityHost
					+ " \""
					+ args[i]
					+ "\"";
			}

			return RunSsh( Path.Combine( Environment.SystemDirectory, @"OpenSSH\ssh.exe" ), arguments );
		} catch ( Exception e ) {
			Console.Error.WriteLine( "AgentSubSystem SSH: " + e.Message );

			return 1;
		}
	}
}
