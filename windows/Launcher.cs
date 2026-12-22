// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

[assembly: AssemblyTitle( "AgentSubSystem" )]
[assembly: AssemblyProduct( "AgentSubSystem" )]
[assembly: AssemblyCopyright( "Copyright (c) 2026 Sybre Waaijer, CyberWire B.V." )]
#if !RELEASE_VERSION
[assembly: AssemblyVersion( "1.2.1.0" )]
[assembly: AssemblyFileVersion( "1.2.1.0" )]
[assembly: AssemblyInformationalVersion( "1.2.1" )]
#endif

internal static class AgentsWslLauncher {
	// PowerShell cannot log its own startup failure or a fatal process exit.
	// Share the diagnostic writer's lock and size limit. Never record arguments.
	private static void RecordFailure( int processId, int code, bool child ) {

		try {
			string directory = Path.Combine( Environment.GetEnvironmentVariable( "LOCALAPPDATA" ), "AgentsWSL" );
			string path      = Path.Combine( directory, "diagnostics.jsonl" );
			string entry     = string.Format(
				CultureInfo.InvariantCulture,
				"{{\"id\":\"{0}\",\"time\":\"{1:o}\",\"operation\":\"{2}\",\"pid\":{3},\"{4}\":\"0x{5:X8}\"}}",
				Guid.NewGuid().ToString( "N" ).Substring( 0, 12 ), DateTimeOffset.Now,
				child ? "Window process failed" : "Launcher failed", processId,
				child ? "exitCode" : "hresult", code
			);
			Directory.CreateDirectory( directory );

			using ( File.Open( Path.Combine( directory, "diagnostics.lock" ), FileMode.OpenOrCreate, FileAccess.Write, FileShare.None ) ) {
				if ( File.Exists( path ) && new FileInfo( path ).Length + entry.Length + Environment.NewLine.Length > 256 * 1024 ) {
					string previous = Path.Combine( directory, "diagnostics.1.jsonl" );
					if ( File.Exists( previous ) )
						File.Replace( path, previous, null );
					else
						File.Move( path, previous );
				}
				File.AppendAllText( path, entry + Environment.NewLine );
			}
		} catch ( Exception ) {
			// A locked or unavailable log must not hide the original error.
		}
	}

	[STAThread]
	private static int Main( string[] args ) {

		string directory = AppDomain.CurrentDomain.BaseDirectory;
		string script    = Path.Combine( directory, "AgentsWSL.ps1" );
		bool startup     = args.Length == 1 && args[0] == "--startup";
		bool editor      = args.Length == 1 && args[0] == "--codex-vscode";
		bool window      = args.Length == 0 || startup;

		try {
			bool explorer = args.Length == 3 && args[0] == "--explorer";

			if ( args.Length != 0 && !explorer && !startup && !editor )
				throw new ArgumentException( "Open the app from Start or right-click a folder in File Explorer." );

			if ( explorer )
				script = Path.Combine( directory, "app", "AgentsWSL.ExplorerLaunch.ps1" );
			if ( editor )
				script = Path.Combine( directory, "app", "AgentsWSL.OpenEditor.ps1" );

			if ( !File.Exists( script ) )
				throw new FileNotFoundException(
					"Extract the entire AgentSubSystem package before opening it.",
					script
				);

			var start = new ProcessStartInfo {
				FileName         = Path.Combine(
					Environment.SystemDirectory,
					@"WindowsPowerShell\v1.0\powershell.exe"
				),
				Arguments        = "-NoLogo -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \""
					+ script
					+ "\"" + ( startup ? " -Startup" : "" ),
				WorkingDirectory = directory,
				UseShellExecute  = false,
				CreateNoWindow   = true
			};
			// Let Windows PowerShell locate its own modules when launched from PowerShell 7.
			start.EnvironmentVariables.Remove( "PSModulePath" );

			if ( explorer ) {
				// Pass Explorer's selection as data, outside PowerShell's command line.
				start.EnvironmentVariables["AgentsWSL_ExplorerApp"]    = args[1];
				start.EnvironmentVariables["AgentsWSL_ExplorerFolder"] = args[2];
			}

			// Codex sends the file, location and host as UTF-8 data, never shell arguments.
			start.RedirectStandardInput = editor;

			using ( Process child = Process.Start( start ) ) {
				if ( editor ) {
					using ( Stream output = child.StandardInput.BaseStream )
						Console.OpenStandardInput().CopyTo( output );
				}
				child.WaitForExit();

				if ( window && child.ExitCode != 0 )
					RecordFailure( child.Id, child.ExitCode, true );

				return child.ExitCode;
			}
		} catch ( Exception error ) {
			if ( window ) {
				using ( Process process = Process.GetCurrentProcess() )
					RecordFailure( process.Id, error.HResult, false );
			}

			if ( startup || editor )
				return 1;

			MessageBox.Show(
				error.Message,
				"AgentSubSystem",
				MessageBoxButtons.OK,
				MessageBoxIcon.Error
			);

			return 1;
		}
	}
}
