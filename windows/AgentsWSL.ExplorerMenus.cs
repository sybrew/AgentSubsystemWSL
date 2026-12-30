// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace AgentsWSL {
	public static class ExplorerMenus {
		private const string DirectoryClass = @"Software\Classes\Directory\";
		private const string Owner = "AgentsSubsystemWSL";

		private static readonly Dictionary<string, string> Apps = new Dictionary<string, string>( StringComparer.Ordinal ) {
			{ "ssh:grok-build", "Grok Build" }, { "ssh:antigravity", "Antigravity" }, { "ssh:vscode", "VS Code" },
			{ "ssh:codex", "Codex desktop" }, { "ssh:claude", "Claude desktop" },
			{ "grok", "Grok" }, { "codex", "Codex" }, { "agy", "Antigravity CLI" }, { "claude", "Claude Code" },
			{ "opencode", "OpenCode" }, { "bash", "Shell" }
		};

		public static string[] AppIds {
			get { return new List<string>( Apps.Keys ).ToArray(); }
		}

		public static string GetAppName( string id ) {
			return Apps[id];
		}

		private static string KeyPath( string id, bool background ) {
			if ( !Apps.ContainsKey( id ) )
				throw new ArgumentException( "Unknown folder command.", "id" );

			return DirectoryClass + ( background ? @"Background\" : "" ) + @"shell\AgentsSubsystem." + id.Replace( ':', '.' );
		}

		private static bool Owned( RegistryKey key, string launcher ) {
			return key != null && key.GetValue( "Owner" ) as string == Owner
				&& ( launcher == null || string.Equals( key.GetValue( "Launcher" ) as string, launcher, StringComparison.OrdinalIgnoreCase ) );
		}

		public static string[] Registered( RegistryKey account, string launcher ) {

			var items = new List<string>();

			foreach ( string id in Apps.Keys ) {
				using ( var key = account.OpenSubKey( KeyPath( id, false ) ) ) {
					if ( Owned( key, launcher ) )
						items.Add( id );
				}
			}

			return items.ToArray();
		}

		private static string MenuTitle( string id ) {
			return "Open with AgentSubSystem - " + Apps[id];
		}

		private static void WriteCommand( RegistryKey key, string launcher, string id, bool background ) {

			key.SetValue( "Launcher", launcher );
			key.SetValue( null, MenuTitle( id ) );
			key.SetValue( "Icon", "\"" + launcher + "\",0" );
			// A folder background has no selected items. Explorer hides single-selection verbs there.
			if ( background ) {
				key.DeleteValue( "MultiSelectModel", false );
			} else {
				key.SetValue( "MultiSelectModel", "Single" );
			}

			// A literal forward slash keeps a root's trailing backslash from escaping the closing quote.
			// The folder mapper normalizes both Windows separators before checking access.
			string folder = background ? "\"%V/\"" : "\"%1\"";

			using ( var command = key.CreateSubKey( "command" ) )
				command.SetValue( null, "\"" + launcher + "\" --explorer " + id + " " + folder );
		}

		private static void Publish( RegistryKey account, string launcher, string id, bool background, bool available ) {

			using ( var key = account.CreateSubKey( KeyPath( id, background ) ) ) {
				key.SetValue( "LegacyDisable", "" );
				key.SetValue( "Owner", Owner );
				WriteCommand( key, launcher, id, background );

				if ( available ) key.DeleteValue( "LegacyDisable", false );
			}
		}

		private static bool RemoveOwned( RegistryKey account, string path, string launcher ) {

			using ( var key = account.OpenSubKey( path ) ) {
				if ( !Owned( key, launcher ) ) return false;
			}
			account.DeleteSubKeyTree( path, false );

			return true;
		}

		public static void SetEnabled( RegistryKey account, string launcher, string id, bool enabled ) {

			launcher = Path.GetFullPath( launcher );
			string selected = KeyPath( id, false ), background = KeyPath( id, true );

			if ( !enabled ) {
				RemoveOwned( account, background, launcher );
				RemoveOwned( account, selected, launcher );
				return;
			}

			// Detect either collision before publishing either half of the choice.
			foreach ( string path in new[] { selected, background } ) {
				using ( var key = account.OpenSubKey( path ) ) {
					if ( key != null && !Owned( key, launcher ) )
						throw new InvalidOperationException( "Another installation owns this folder command. Run Setup.cmd -Repair from this installation." );
				}
			}
			Publish( account, launcher, id, false, true );
			Publish( account, launcher, id, true, true );
		}

		public static bool SetAvailable( RegistryKey account, string launcher, string id, bool available ) {

			bool changed = false;

			foreach ( string path in new[] { KeyPath( id, false ), KeyPath( id, true ) } ) {
				using ( var key = account.OpenSubKey( path, true ) ) {
					if ( !Owned( key, launcher ) || (key.GetValue( "LegacyDisable" ) == null) == available ) continue;

					if ( available ) {
						key.DeleteValue( "LegacyDisable", false );
					} else {
						key.SetValue( "LegacyDisable", "" );
					}
					changed = true;
				}
			}

			return changed;
		}

		// The selected-folder verb stores the operator's choice in all supported versions.
		private static void RestoreCommands( RegistryKey account, string launcher, bool relocate ) {

			bool changed = false;
			launcher     = Path.GetFullPath( launcher );

			foreach ( string id in Registered( account, relocate ? null : launcher ) ) {
				using ( var selected = account.OpenSubKey( KeyPath( id, false ) ) ) {
					if ( !Owned( selected, relocate ? null : launcher ) ) continue;
					bool available = selected.GetValue( "LegacyDisable" ) == null;

					if ( relocate || selected.GetValue( null ) as string != MenuTitle( id ) ) {
						Publish( account, launcher, id, false, available );
						changed = true;
					}

					using ( var background = account.OpenSubKey( KeyPath( id, true ) ) ) {
						if ( background != null && !Owned( background, relocate ? null : launcher ) ) continue;
						if ( background == null || relocate || background.GetValue( "MultiSelectModel" ) != null
							|| background.GetValue( null ) as string != MenuTitle( id ) ) {
							Publish( account, launcher, id, true, available );
							changed = true;
						}
					}
				}
			}

			if ( changed ) NotifyChanged( account );
		}

		public static void Upgrade( RegistryKey account, string launcher ) {
			RestoreCommands( account, launcher, false );
		}

		public static void Repair( RegistryKey account, string launcher ) {
			RestoreCommands( account, launcher, true );
		}

		public static void Uninstall( RegistryKey account, string launcher ) {

			launcher = Path.GetFullPath( launcher );
			bool changed = false;

			foreach ( string id in Apps.Keys ) {
				changed |= RemoveOwned( account, KeyPath( id, true ), launcher );
				changed |= RemoveOwned( account, KeyPath( id, false ), launcher );
			}

			if ( changed ) NotifyChanged( account );
		}

		[DllImport( "shell32.dll" )]
		private static extern void SHChangeNotify( int change, uint flags, IntPtr first, IntPtr second );

		public static void NotifyChanged( RegistryKey account ) {
			if ( account.Name == Registry.CurrentUser.Name )
				SHChangeNotify( 0x08000000, 0, IntPtr.Zero, IntPtr.Zero ); // SHCNE_ASSOCCHANGED
		}
	}
}
