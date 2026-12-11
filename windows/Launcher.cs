// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Diagnostics;
using System.IO;
using System.Windows.Forms;
using System.Reflection;

[assembly: AssemblyTitle( "AgentSubSystem" )]
[assembly: AssemblyProduct( "AgentSubSystem" )]
[assembly: AssemblyCopyright( "Copyright (c) 2026 Sybre Waaijer, CyberWire B.V." )]
#if !RELEASE_VERSION
[assembly: AssemblyVersion( "1.0.0.0" )]
[assembly: AssemblyFileVersion( "1.0.1.0" )]
[assembly: AssemblyInformationalVersion( "1.0.1" )]
#endif

internal static class AgentsWslLauncher {
	[STAThread]
	private static int Main( string[] args ) {

		string directory = AppDomain.CurrentDomain.BaseDirectory;
		string script    = Path.Combine( directory, "AgentsWSL.ps1" );
		bool startup     = args.Length == 1 && args[0] == "--startup";

		try {
			bool explorer = args.Length == 3 && args[0] == "--explorer";

			if ( args.Length != 0 && !explorer && !startup )
				throw new ArgumentException( "Open the app from Start or right-click a folder in File Explorer." );

			if ( explorer )
				script = Path.Combine( directory, "app", "AgentsWSL.ExplorerLaunch.ps1" );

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

			using ( Process child = Process.Start( start ) ) {
				child.WaitForExit();

				return child.ExitCode;
			}
		} catch ( Exception error ) {
			if ( startup )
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
