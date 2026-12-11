// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Windows.Forms;

[assembly: AssemblyTitle( "AgentSubSystem Setup" )]
[assembly: AssemblyProduct( "AgentSubSystem" )]
[assembly: AssemblyCopyright( "Copyright (c) 2026 Sybre Waaijer, CyberWire B.V." )]

internal static class SetupLauncher {
	[DllImport( "msi.dll", CharSet = CharSet.Unicode )]
	private static extern int MsiOpenPackageEx( string package, uint options, out uint handle );

	[DllImport( "msi.dll", CharSet = CharSet.Unicode )]
	private static extern int MsiGetProperty( uint handle, string property, StringBuilder value, ref uint length );

	[DllImport( "msi.dll" )]
	private static extern int MsiCloseHandle( uint handle );

	[DllImport( "msi.dll", CharSet = CharSet.Unicode )]
	private static extern int MsiQueryProductState( string productCode );

	internal static string GetInstallerArguments( string package ) {

		const uint IgnoreMachineState = 1;
		const int Installed = 5;
		uint handle;
		int result = MsiOpenPackageEx( package, IgnoreMachineState, out handle );

		if ( result != 0 )
			throw new Win32Exception( result );

		try {
			// A braced product GUID has 38 characters plus the terminating null.
			var code = new StringBuilder( 39 );
			uint length = (uint)code.Capacity;
			result = MsiGetProperty( handle, "ProductCode", code, ref length );

			if ( result != 0 )
				throw new Win32Exception( result );

			if ( length != 38 )
				throw new InvalidDataException( "The installer has an invalid product code." );

			string arguments = "/i \"" + package + "\"";

			// Repair only this exact product. Rebuilt packages use the MSI upgrade table.
			if ( MsiQueryProductState( code.ToString() ) == Installed )
				arguments += " REINSTALL=ALL REINSTALLMODE=vamus";

			return arguments;
		} finally {
			MsiCloseHandle( handle );
		}
	}

	internal static FileStream CacheInstaller( string cacheRoot ) {

		var assembly = Assembly.GetExecutingAssembly();
		string name  = Array.Find(
			assembly.GetManifestResourceNames(),
			resource => resource.EndsWith( ".msi", StringComparison.OrdinalIgnoreCase )
		);

		if ( name == null || name != Path.GetFileName( name ) )
			throw new InvalidDataException( "Setup is missing its embedded MSI package." );

		using ( var installer = assembly.GetManifestResourceStream( name ) )
		using ( var sha256 = SHA256.Create() ) {
			string digest = BitConverter.ToString( sha256.ComputeHash( installer ) ).Replace( "-", "" );
			string cache  = Path.Combine( cacheRoot, digest );
			Directory.CreateDirectory( cache );

			// Windows Installer needs the same filename for repairs from either download.
			string package = Path.Combine( cache, name );

			if ( !File.Exists( package ) ) {
				string pending = Path.Combine( cache, Guid.NewGuid().ToString( "N" ) + ".tmp" );

				try {
					installer.Position = 0;

					using ( var output = new FileStream(
						pending, FileMode.CreateNew, FileAccess.Write, FileShare.None
					) )
						installer.CopyTo( output );

					try {
						File.Move( pending, package );
					} catch ( IOException ) {
						if ( !File.Exists( package ) )
							throw;
					}
				} finally {
					File.Delete( pending );
				}
			}

			// Keep the verified file open until Windows Installer finishes.
			var source = File.OpenRead( package );

			try {
				if ( BitConverter.ToString( sha256.ComputeHash( source ) ).Replace( "-", "" ) != digest )
					throw new InvalidDataException(
						"The cached installer is damaged. Run the separate MSI download to install or repair the application."
					);
				source.Position = 0;

				return source;
			} catch {
				source.Dispose();
				throw;
			}
		}
	}

	[STAThread]
	private static int Main( string[] args ) {

		try {
			// A source installation also provisions the guest. Its final stage opens the app.
			bool deferOpen = args.Length == 1 && args[0] == "--defer-open";
			if ( args.Length != 0 && !deferOpen )
				throw new ArgumentException( "Open the setup executable without arguments to install AgentSubSystem." );

			string cacheRoot = Path.Combine(
				Environment.GetFolderPath( Environment.SpecialFolder.LocalApplicationData ),
				"AgentsWSL", "InstallerCache"
			);

			using ( var package = CacheInstaller( cacheRoot ) ) {
				var start = new ProcessStartInfo {
					FileName        = Path.Combine( Environment.SystemDirectory, "msiexec.exe" ),
					Arguments       = GetInstallerArguments( package.Name ) + ( deferOpen ? " AGENTSUBSYSTEM_DEFEROPEN=1" : "" ),
					UseShellExecute = false
				};

				using ( var process = Process.Start( start ) ) {
					process.WaitForExit();

					return process.ExitCode;
				}
			}
		} catch ( Exception error ) {
			MessageBox.Show( error.Message, "AgentSubSystem Setup", MessageBoxButtons.OK, MessageBoxIcon.Error );

			return 1;
		}
	}
}
