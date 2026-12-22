// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace AgentsWSL {
	// Shared with the MSI uninstaller, which runs after the app files have gone.
	public static class CodexPreferences {
		private const string Preferences = "desktop.open-in-target-preferences";
		private const string Paths       = Preferences + ".perPath";
		private const string Created     = "[" + Paths + "] # AgentSubSystem";
		private const string Handler     = "desktop.custom_file_handlers.agentswsl_vscode";
		private const string Target      = "custom:agentswsl_vscode";
		private static readonly Encoding Utf8 = new UTF8Encoding( false, true );

		public static string UserFile() {
			return Path.Combine( Environment.GetFolderPath( Environment.SpecialFolder.UserProfile ), ".codex", "config.toml" );
		}

		private static string Quote( string value ) {
			return "\"" + value.Replace( "\\", "\\\\" ).Replace( "\"", "\\\"" ) + "\"";
		}

		private static string[] Registration( string launcher ) {
			return new[] {
				"[" + Handler + "]",
				"label = \"VS Code (AgentSubSystem)\"",
				"icon = \"apps/vscode.png\"",
				"command = " + Quote( launcher.Replace( '\\', '/' ) ),
				"args = [\"--codex-vscode\"]",
				"input = \"json_stdin\"",
				"supports_ssh = true"
			};
		}

		// Codex writes ordinary TOML tables. Decline ambiguous forms instead of
		// reserializing the whole file, which may contain unrelated credentials.
		private static string Edit( string source, string launcher, bool remove ) {

			if ( source.Contains( "\"\"\"" ) || source.Contains( "'''" ) )
				return source;

			string newline = source.Contains( "\r\n" ) ? "\r\n" : "\n";

			if ( newline == "\r\n" && Regex.IsMatch( source, @"(?<!\r)\n" ) )
				return source;

			var lines = new List<string>( source.Split( new[] { newline }, StringSplitOptions.None ) );
			var registration = Registration( launcher );
			var existing = new HashSet<string>( StringComparer.Ordinal );
			var managed = new List<int>();
			string table = "", global = "";
			int section = -1, insert = -1, globalLine = -1;
			bool seenPreferences = false;

			for ( int i = 0; i < lines.Count; ++i ) {
				string line = lines[i].Trim();

				if ( line == "" || line.StartsWith( "#" ) )
					continue;

				if ( ( table == "" && Regex.IsMatch( line, "^['\"]?desktop['\"]?\\s*=" ) ) ||
					Regex.IsMatch( line, "^\\[\\[\\s*['\"]?desktop['\"]?\\s*\\]\\]" ) )
					return source;

				if ( line.StartsWith( "[" ) ) {
					if ( line.StartsWith( "[[" ) ) {
						if ( line.Contains( "custom_file_handlers" ) || line.Contains( "open-in-target-preferences" ) )
							return source;
						table = "other";
						continue;
					}
					Match header = Regex.Match( line, @"^\[\s*([^\]]+?)\s*\]\s*(?:#.*)?$" );

					if ( !header.Success )
						return source;
					table = header.Groups[1].Value;

					if ( table == Handler ) {
						// Only the install that wrote this exact entry may remove it.
						if ( section >= 0 || lines.Count - i < registration.Length )
							return source;

						for ( int j = 0; j < registration.Length; ++j ) {
							if ( lines[i + j] != registration[j] )
								return source;
						}
						section = i;
						i += registration.Length - 1;
					} else if ( table == Paths ) {
						if ( insert >= 0 )
							return source;
						insert = i + 1;
					} else if ( table == Preferences ) {
						if ( seenPreferences )
							return source;
						seenPreferences = true;
					} else if ( table.Contains( "agentswsl_vscode" ) || table.Contains( "open-in-target-preferences" )
						|| ( table.Contains( "custom_file_handlers" ) && !table.StartsWith( "desktop.custom_file_handlers", StringComparison.Ordinal ) ) ) {
						return source;
					}
					continue;
				}

				if ( table == Handler )
					return source;

				if ( table == Preferences ) {
					Match setting = Regex.Match( line, "^global\\s*=\\s*(['\"])([\\w:.-]+)\\1\\s*(?:#.*)?$" );

					if ( !setting.Success || globalLine >= 0 )
						return source;
					globalLine = i;
					global = setting.Groups[2].Value;
				} else if ( table == Paths ) {
					Match item = Regex.Match( line, @"^(?:'([^']*)'|""((?:[^""\\]|\\[\\/""])*)"")\s*=\s*(['""])([\w:.-]+)\3\s*(?:#.*)?$" );

					if ( !item.Success )
						return source;
					string key = item.Groups[1].Success ? item.Groups[1].Value
						: Regex.Replace( item.Groups[2].Value, @"\\(.)", "$1" );

					if ( !existing.Add( key ) )
						return source;

					if ( item.Groups[4].Value == Target )
						managed.Add( i );
				} else if ( line.Contains( "custom_file_handlers" ) || line.Contains( "open-in-target-preferences" )
					|| ( table == "desktop.custom_file_handlers" && line.Contains( "agentswsl_vscode" ) ) ) {
					return source;
				}
			}

			if ( remove ) {
				if ( section < 0 )
					return source;

				if ( global == Target )
					lines[globalLine] = lines[globalLine].Replace( Target, "vscode" );

				// Preserve a pre-existing table, or one the user has since populated.
				if ( insert > 0 && lines[insert - 1] == Created && existing.Count == managed.Count )
					managed.Add( insert - 1 );

				// Delete from the bottom so earlier offsets stay valid.
				for ( int j = 0; j < registration.Length; ++j )
					managed.Add( section + j );
				managed.Sort();

				for ( int j = managed.Count - 1; j >= 0; --j )
					lines.RemoveAt( managed[j] );
			} else {
				// Signed-in Codex can hold a separate preference for each account.
				// Register an option without changing either global or project choices.
				if ( section >= 0 )
					return source;

				int tail = lines.Count - ( lines[lines.Count - 1] == "" ? 1 : 0 );
				lines.InsertRange( tail, registration );
			}

			return string.Join( newline, lines );
		}

		public static bool Sync( string path, string launcher, bool remove ) {

			if ( !File.Exists( path ) || new FileInfo( path ).Length > 1048576 )
				return false;

			for ( string part = path; part != null; part = Path.GetDirectoryName( part ) ) {
				if ( ( File.GetAttributes( part ) & FileAttributes.ReparsePoint ) != 0 )
					return false;
			}

			using ( var mutex = new Mutex( false, @"Local\AgentSubSystem-CodexEditor" ) ) {
				try {
					if ( !mutex.WaitOne( 1500 ) )
						return false;
				} catch ( AbandonedMutexException ) { }

				try {
					byte[] bytes = File.ReadAllBytes( path );
					string original = Utf8.GetString( bytes );
					string bom = original.Length > 0 && original[0] == '\ufeff' ? "\ufeff" : "";
					string updated = bom + Edit( original.Substring( bom.Length ), launcher, remove );

					if ( original == updated )
						return false;

					string temp = path + "." + Guid.NewGuid().ToString( "N" ) + ".tmp";
					try {
						File.WriteAllText( temp, updated, Utf8 );

						if ( Utf8.GetString( File.ReadAllBytes( path ) ) != original )
							return false;
						File.Replace( temp, path, null );

						return true;
					} finally {
						File.Delete( temp );
					}
				} finally {
					mutex.ReleaseMutex();
				}
			}
		}
	}
}
