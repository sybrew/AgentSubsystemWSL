# Query the Win32 menus Windows builds, without opening Explorer or invoking a command.
param( [switch] $VerifyInstalled )

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Add-Type -Path ( Join-Path $root 'windows/AgentsWSL.ExplorerMenus.cs' )
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32;

public static class ExplorerShellMenuTest {
	private static readonly Guid FolderId  = new Guid( "000214e6-0000-0000-c000-000000000046" );
	private static readonly Guid ViewId    = new Guid( "000214e3-0000-0000-c000-000000000046" );
	private static readonly Guid ContextId = new Guid( "000214e4-0000-0000-c000-000000000046" );

	// Only the documented methods used here need marshalled arguments. Unused COM slots
	// are kept in Windows SDK order so method calls use the native interface layout.
	[ComImport, Guid( "000214e6-0000-0000-c000-000000000046" ), InterfaceType( ComInterfaceType.InterfaceIsIUnknown )]
	private interface IShellFolder {
		void ParseDisplayName();
		void EnumObjects();
		void BindToObject( IntPtr child, IntPtr binding, ref Guid iid, out IShellFolder folder );
		void BindToStorage();
		void CompareIDs();
		void CreateViewObject( IntPtr window, ref Guid iid, out IShellView view );
		void GetAttributesOf();
		void GetUIObjectOf( IntPtr window, uint count, ref IntPtr child, ref Guid iid, IntPtr reserved, out IContextMenu menu );
	}

	[ComImport, Guid( "000214e3-0000-0000-c000-000000000046" ), InterfaceType( ComInterfaceType.InterfaceIsIUnknown )]
	private interface IShellView {
		void GetWindow();
		void ContextSensitiveHelp();
		void TranslateAccelerator();
		void EnableModeless();
		void UIActivate();
		void Refresh();
		void CreateViewWindow();
		void DestroyViewWindow();
		void GetCurrentInfo();
		void AddPropertySheetPages();
		void SaveViewState();
		void SelectItem();
		void GetItemObject( uint selection, ref Guid iid, out IContextMenu menu );
	}

	[ComImport, Guid( "000214e4-0000-0000-c000-000000000046" ), InterfaceType( ComInterfaceType.InterfaceIsIUnknown )]
	private interface IContextMenu {
		void QueryContextMenu( IntPtr menu, uint index, uint first, uint last, uint flags );
	}

	[DllImport( "shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false )]
	private static extern void SHParseDisplayName( string name, IntPtr binding, out IntPtr pidl, uint mask, IntPtr attributes );

	[DllImport( "shell32.dll", PreserveSig = false )]
	private static extern void SHBindToParent( IntPtr pidl, ref Guid iid, out IShellFolder folder, out IntPtr child );

	[DllImport( "user32.dll" )] private static extern IntPtr CreatePopupMenu();
	[DllImport( "user32.dll" )] private static extern bool DestroyMenu( IntPtr menu );
	[DllImport( "user32.dll" )] private static extern int GetMenuItemCount( IntPtr menu );
	[DllImport( "user32.dll", CharSet = CharSet.Unicode )]
	private static extern int GetMenuString( IntPtr menu, uint item, StringBuilder label, int size, uint flags );

	[DllImport( "advapi32.dll" )] private static extern int RegOverridePredefKey( IntPtr key, IntPtr replacement );

	public static void UseFixtureClasses( RegistryKey key ) {

		// Predefined registry handles are sign-extended on x64. Redirection is process-local.
		var classes = new IntPtr( unchecked( (int) 0x80000000 ) );
		int result  = RegOverridePredefKey( classes, key == null ? IntPtr.Zero : key.Handle.DangerousGetHandle() );

		if ( result != 0 )
			throw new System.ComponentModel.Win32Exception( result );
	}

	public static string[] Labels( string path, bool background ) {

		var folderId = FolderId;
		var viewId   = ViewId;
		var menuId   = ContextId;
		IntPtr pidl = IntPtr.Zero, popup = IntPtr.Zero, child;
		IShellFolder parent = null, folder = null;
		IShellView view      = null;
		IContextMenu context = null;

		try {
			SHParseDisplayName( path, IntPtr.Zero, out pidl, 0, IntPtr.Zero );
			SHBindToParent( pidl, ref folderId, out parent, out child );

			if ( background ) {
				parent.BindToObject( child, IntPtr.Zero, ref folderId, out folder );
				folder.CreateViewObject( IntPtr.Zero, ref viewId, out view );
				view.GetItemObject( 0, ref menuId, out context ); // SVGIO_BACKGROUND
			} else {
				parent.GetUIObjectOf( IntPtr.Zero, 1, ref child, ref menuId, IntPtr.Zero, out context );
			}
			popup = CreatePopupMenu();

			if ( popup == IntPtr.Zero ) throw new InvalidOperationException( "Could not create a shell menu." );
			context.QueryContextMenu( popup, 0, 1, 0x7fff, 0 ); // Normal right-click, without Shift.
			int count = GetMenuItemCount( popup );

			if ( count < 0 ) throw new InvalidOperationException( "Could not read the shell menu." );
			var labels = new List<string>();
			var text   = new StringBuilder( 512 );

			for ( uint i = 0; i < count; ++i ) {
				text.Length = 0;

				if ( GetMenuString( popup, i, text, text.Capacity, 0x400 ) <= 0 ) continue; // MF_BYPOSITION
				string label = text.ToString().Replace( "&", "" );

				if ( label.StartsWith( "Open with AgentSubSystem - ", StringComparison.Ordinal ) )
					labels.Add( label );
			}

			return labels.ToArray();
		} finally {
			if ( popup != IntPtr.Zero ) DestroyMenu( popup );
			if ( context != null ) Marshal.ReleaseComObject( context );
			if ( view != null ) Marshal.ReleaseComObject( view );
			if ( folder != null ) Marshal.ReleaseComObject( folder );
			if ( parent != null ) Marshal.ReleaseComObject( parent );
			if ( pidl != IntPtr.Zero ) Marshal.FreeCoTaskMem( pidl );
		}
	}
}
'@

function Assert-ShellMenu( $ItemPath, $Background, $Expected, $Surface ) {

	$actual = @( [ExplorerShellMenuTest]::Labels( $ItemPath, $Background ) | Sort-Object )
	$wanted = @( $Expected | Sort-Object )

	if ( ($actual -join '|') -cne ($wanted -join '|') ) {
		throw "$Surface showed $($actual.Count) of the expected $($wanted.Count) folder commands or different labels."
	}
}

$token     = [guid]::NewGuid().ToString( 'N' )
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('agents-folder-commands-' + $token)
$directory = [IO.Directory]::CreateDirectory( $temporary )
$file      = Join-Path $temporary 'example.txt'
$fixture   = 'Software\AgentsSubsystem-ShellMenuTest-' + $token
$account   = $null
$classes   = $null

try {
	[IO.File]::WriteAllText( $file, 'example' )

	if ( $VerifyInstalled ) {
		$expected = @( foreach ( $id in [AgentsWSL.ExplorerMenus]::Registered( [Microsoft.Win32.Registry]::CurrentUser, [NullString]::Value ) ) {
			$key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey( 'Software\Classes\Directory\shell\AgentsSubsystem.' + $id.Replace(':','.') )

			try {
				if ( $key -and $key.GetValueNames() -notcontains 'LegacyDisable' ) {
					$key.GetValue( '' )
				}
			} finally {
				if ( $key ) { $key.Dispose() }
			}
		})
	} else {
		. ( Join-Path $root 'app/AgentsWSL.ExplorerMenu.ps1' )
		# Only offer apps that can open the selected folder directly.
		$apps = @(
			@{ Section = 'IDE over SSH'; Command = 'ssh:t3'; Name = 'T3 Code'; Available = $true }
			@{ Section = 'CLI'; Command = 'opencode'; Name = 'OpenCode'; Available = $true }
		)
		$choices = @( Get-UiExplorerApps $apps )
		if ( $choices.Count -ne 1 -or $choices[0].Id -cne 'opencode' -or -not $choices[0].Available ) {
			throw 'OpenCode should be available from Explorer. T3 Code requires manual project selection.'
		}

		$account = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey( $fixture )
		$exe     = Join-Path $temporary 'AgentsWSL.exe'

		$script:explorerAccount   = $account
		$script:explorerDirectory = $temporary
		$script:modernChecks      = 0
		$script:cancelUpdate      = $true
		function Set-AgentsModernExplorerMenu( $Enabled, $Directory ) {
			if ( -not $Enabled -or $Directory -cne $temporary ) { throw 'Unexpected main-menu operation.' }
			++$script:modernChecks
			if ( $script:cancelUpdate ) { throw 'Consent canceled.' }
		}

		foreach ( $id in 'ssh:vscode', 'bash', 'claude' ) {
			Set-UiExplorerChoice $id $true $true
		}
		Set-UiExplorerChoice 'opencode' $true $false
		Set-UiExplorerChoice 'opencode' $false $true
		if ( $script:modernChecks ) { throw 'Classic commands, other apps and removal must never refresh the MSIX.' }

		try {
			Set-UiExplorerChoice 'opencode' $true $true
			throw 'Expected canceled consent.'
		} catch {
			if ( $_.Exception.Message -cne 'Consent canceled.' ) { throw }
		}
		if ( [AgentsWSL.ExplorerMenus]::Registered( $account, $exe ) -ccontains 'opencode' ) {
			throw 'Canceling the upgrade must leave the new command unselected.'
		}
		$script:cancelUpdate = $false
		Set-UiExplorerChoice 'opencode' $true $true
		if ( $script:modernChecks -ne 2 ) { throw 'Retrying OpenCode must check the existing MSIX before registering.' }
		[void] [AgentsWSL.ExplorerMenus]::SetAvailable( $account, $exe, 'claude', $false )
		$classes = $account.OpenSubKey( 'Software\Classes' )
		[ExplorerShellMenuTest]::UseFixtureClasses( $classes )
		$expected = 'Open with AgentSubSystem - VS Code', 'Open with AgentSubSystem - Shell', 'Open with AgentSubSystem - OpenCode'
	}
	Assert-ShellMenu $directory.FullName $false $expected 'Selected directory'
	Assert-ShellMenu $directory.FullName $true  $expected 'Directory background'
	Assert-ShellMenu $file               $false @()       'Selected file'
	"PASS  Real Windows shell menus: $($expected.Count) command(s) on a selected directory and its background; zero on files."
} finally {
	if ( $classes ) {
		[ExplorerShellMenuTest]::UseFixtureClasses( $null )
		$classes.Dispose()
	}

	if ( $account ) {
		$account.Dispose()
		[Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree( $fixture )
	}
	[IO.File]::Delete( $file )
	$directory.Delete()
}
