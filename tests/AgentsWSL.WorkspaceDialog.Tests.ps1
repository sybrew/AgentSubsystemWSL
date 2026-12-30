# Exercise the real workspace editor with a simulated native picker and in-memory settings.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
Add-Type -Path (Join-Path $PSScriptRoot 'AgentsWSL.TestMonitor.cs') -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll'
$native = Join-Path $PSScriptRoot '..\windows'
Add-Type -Path @((Join-Path $native 'AgentsWSL.FolderGrid.cs'), (Join-Path $native 'AgentsWSL.Theme.cs')) -ReferencedAssemblies 'System.dll','System.Windows.Forms.dll','System.Drawing.dll','Accessibility.dll'
Add-Type -TypeDefinition @'
using System;
public static class AgentsFolderDialog {
	public static string[] Paths;
	public static string Message;
	public static string[] Pick( IntPtr owner, string title, string start, Func<string[],string> validate ) {
		if ( owner == IntPtr.Zero || !start.StartsWith( @"C:\Example" ) ) throw new Exception( "Wrong picker owner or start folder" );
		Message = validate( Paths );
		return String.IsNullOrEmpty( Message ) ? Paths : null;
	}
}
'@
$app = Join-Path $PSScriptRoot '..\app'
. (Join-Path $app 'AgentsWSL.Policy.ps1')
. (Join-Path $app 'AgentsWSL.Apps.ps1')
. (Join-Path $app 'AgentsWSL.Window.ps1')

function Assert-Manager ( $Pass, [string] $Message ) { if ( -not $Pass ) { throw $Message } }
function Get-UiThemeMode { return $script:testTheme }
function Read-UiConfig { return $script:settings.Clone() }
function New-AgentsWorkspaceFolder ( $Config, $WindowsPath ) {
	return (Resolve-AgentsWorkspaceFolder $Config $WindowsPath).Folder
}
function Show-UiWorkspaceDialog ( $OwnerWindow ) {
	Assert-Manager ( $OwnerWindow -eq $script:namedWorkspacesDialog ) 'Defaults must open over the editor.'
	$script:settings.EditorWorkspaces = @{ vscode = '/work/defaults' }
	$script:settings.AgentsUiRevision = 'defaults'
}
function Save-SandboxConfig ( $Data, $Path, $ExpectedHash ) {
	Assert-Manager ( $ExpectedHash -ceq $script:settings.AgentsUiRevision ) 'Lost optimistic concurrency protection.'
	$script:settings = $Data
	++$script:writes
}

$script:initializeDialog = (Get-Command Initialize-UiHomeDialog).ScriptBlock

function Invoke-TestWorkspaceDialog ( [scriptblock] $Operator, [string[]] $ExpectedUpdates = @() ) {

	# Exercise the dialog once its actual Load and layout events have completed.
	# Waiting for a timer leaves the name field exposed to unrelated keystrokes.
	$script:problem = ''

	function Initialize-UiHomeDialog ( $Window, $Title ) {
		& $script:initializeDialog $Window $Title
		$Window.Opacity = 0
		$Window.ShowInTaskbar = $false
		$Window.Add_Shown({
			param( $dialog, $eventArgs )
			try {
				$model = $dialog.Tag
				$new = $dialog.Controls.Find( 'NewWorkspace', $true )[0]
				$delete = $dialog.Controls.Find( 'DeleteWorkspace', $true )[0]
				$add = $dialog.Controls.Find( 'AddWorkspaceFolders', $true )[0]
				$defaults = $dialog.Controls.Find( 'EditorDefaults', $true )[0]
				$save = $dialog.AcceptButton
				$cancel = $dialog.CancelButton
				& $Operator
				Assert-Manager ( $dialog.DialogResult -ne 'None' ) 'Expected dialog action did not finish.'
			} catch {
				$script:problem = $_.Exception.Message + [Environment]::NewLine + $_.ScriptStackTrace
				$dialog.DialogResult = 'Cancel'
			}
		})
	}

	$updates = @( Show-UiNamedWorkspaces )
	if ( $script:problem ) { throw $script:problem }
	Assert-Manager ( -not $script:namedWorkspacesDialog ) 'The dialog was not released.'
	Assert-Manager ( $updates.Count -eq $ExpectedUpdates.Count ) "Expected $($ExpectedUpdates.Count) workspace updates, got $($updates.Count)."

	foreach ( $key in $ExpectedUpdates ) {
		$queued = @( $updates | Where-Object { $_.Key -ceq $key } )
		$saved  = @( $script:settings.NamedWorkspaces | Where-Object { $_.Key -ceq $key } )
		Assert-Manager ( $queued.Count -eq 1 -and $saved.Count -eq 1 ) 'A saved workspace was skipped or queued twice.'
		Assert-Manager ( (Get-AgentsWorkspaceRevision $queued[0]) -ceq (Get-AgentsWorkspaceRevision $saved[0]) ) 'The dialog queued an outdated folder list.'
	}
}

function Test-WorkspaceIdentity {

	# Model an upgrade with one older workspace that has no saved identity.
	$groups = $script:settings.NamedWorkspaces
	$groups[0] = @{ Name = $groups[0].Name; Folders = $groups[0].Folders }
	$legacy = Get-AgentsActiveWorkspace $script:settings
	$firstKey = Get-AgentsWorkspaceKey $legacy
	$secondKey = $groups[1].Key
	Assert-Manager ( $firstKey -and $secondKey -and $firstKey -cne $secondKey ) 'Missing initial workspace identities.'

	Invoke-TestWorkspaceDialog {
		$model.Members.Items[0].Selected = $true
		$model.Remove.PerformClick()
		[AgentsFolderDialog]::Paths = @('C:\Example\Two')
		$add.PerformClick()
		$save.PerformClick()
	} -ExpectedUpdates $firstKey
	$first = $script:settings.NamedWorkspaces[0]
	Assert-Manager ( $first.Folders[0].Mount -ceq '/work/demo/Three' -and $first.Folders[1].Mount -ceq '/work/demo/Two' ) 'Folder edits were lost.'
	Assert-Manager ( $first.Key -ceq $firstKey -and $first.OriginalDigest -and $first.OriginalDigest -ceq $legacy.OriginalDigest ) 'The first edit replaced the legacy workspace identity.'

	# Save also retries a selected workspace after an earlier offline edit.
	Invoke-TestWorkspaceDialog { $save.PerformClick() } -ExpectedUpdates $firstKey

	# An editor can still have the other workspace open when Save is pressed.
	Invoke-TestWorkspaceDialog {
		$model.Members.Items[0].Selected = $true
		$model.Remove.PerformClick()
		[AgentsFolderDialog]::Paths = @('C:\Example\Three')
		$add.PerformClick()
		$model.Groups.Items[1].Selected = $true
		$save.PerformClick()
	} -ExpectedUpdates $firstKey, $secondKey
	$reordered = $script:settings.NamedWorkspaces[0]
	Assert-Manager ( $script:settings.ActiveWorkspace -ceq 'Second' -and
		($reordered.Folders.Mount -join ',') -ceq '/work/demo/Two,/work/demo/Three' ) 'An inactive workspace lost its new folder order.'

	Invoke-TestWorkspaceDialog {
		$model.Groups.Items[0].Selected = $true
		$model.Name.Text = 'Second'
		$model.Groups.Items[1].Selected = $true
		$model.Name.Text = 'Example'
		$save.PerformClick()
	} -ExpectedUpdates $firstKey, $secondKey
	$renamed = $script:settings.NamedWorkspaces
	Assert-Manager ( $renamed[0].Name -ceq 'Second' -and $renamed[0].Key -ceq $firstKey -and
		$renamed[0].OriginalDigest -ceq $first.OriginalDigest -and $renamed[1].Name -ceq 'Example' -and
		$renamed[1].Key -ceq $secondKey ) 'Swapping display names exchanged the underlying workspaces.'

	Invoke-TestWorkspaceDialog {
		$delete.PerformClick()
		$new.PerformClick()
		$model.Name.Text = 'Example'
		[AgentsFolderDialog]::Paths = @('C:\Example\Other')
		$add.PerformClick()
		$save.PerformClick()
	}
	$replacement = Get-AgentsActiveWorkspace $script:settings
	Assert-Manager ( $replacement.Name -ceq 'Example' -and $replacement.Folders[0].Mount -ceq '/work/demo/Other' -and
		$replacement.Key -and $replacement.Key -cnotin @($firstKey, $secondKey) ) 'Recreating a deleted workspace reused a previous identity.'
}

$script:form = [Windows.Forms.Form]::new()
$script:form.Opacity = 0
$script:form.ShowInTaskbar = $false
$script:form.Show()
$script:configPath = 'fixture'

try {
	foreach ( $scale in 1.0, 1.5, 2.0 ) {
		$script:settings = @{
			Folders = @(@{ Windows = 'C:\Example'; Mount = '/work/demo'; Access = 'read-only' })
			EditorWorkspaces = @{}; AgentsUiRevision = 'first'
		}
		$script:writes = 0
		$base = [Drawing.SystemFonts]::MessageBoxFont
		$script:uiFont = [Drawing.Font]::new( $base.FontFamily, $base.Size * $scale, $base.Style )
		$script:testTheme = if ( $scale -eq 1.0 ) { 'Light' } else { 'Dark' }

		try {
			Invoke-TestWorkspaceDialog {
				Assert-Manager ( $model.Name.Parent -is [AgentsWSL.TextEditorFrame] -and $model.Name.Focused -and $model.Groups.Items.Count -eq 1 ) 'A fresh workspace starts at its name.'
				Assert-Manager ( -not $new.Enabled -and -not $delete.Enabled ) 'An empty placeholder enabled redundant actions.'
				if ( $scale -eq 1.0 ) {
					$start = $dialog.MonitorDpi

					foreach ( $dpi in 96, 144, 96, $start ) {
						[AgentsTestMonitor]::MoveDialog( $dialog, $dialog.MonitorDpi, $dpi )
						Assert-Manager ( $dialog.MonitorDpi -eq $dpi -and $model.Name.Focused ) "Lost the focused workspace at $dpi DPI."

						foreach ( $control in $new, $delete, $add, $model.Remove, $defaults, $save, $cancel, $model.Members ) {
							Assert-Manager ($control.Parent.ClientRectangle.Contains($control.Bounds)) "Clipped $($control.Name) at $dpi DPI."
						}
					}
				}
				$dialog.Size = $dialog.MinimumSize
				$dialog.PerformLayout()
				[Windows.Forms.Application]::DoEvents()
				foreach ( $control in $new, $delete, $add, $model.Remove, $defaults, $save, $cancel, $model.Members ) {
					Assert-Manager ( $control.Parent.ClientRectangle.Contains( $control.Bounds ) ) "Clipped control at minimum size: $($control.Name)."
				}
				Assert-Manager ( $model.Members.Height -gt 3 * $dialog.Font.Height ) 'Too little space for folders.'
				$required = [Windows.Forms.TextRenderer]::MeasureText( $model.Hint.Text, $model.Hint.Font,
					[Drawing.Size]::new( $model.Hint.ClientSize.Width, 32767 ), [Windows.Forms.TextFormatFlags]'WordBreak,NoPrefix' )
				Assert-Manager ( $model.Hint.ClientSize.Height -ge $required.Height ) 'The workspace description is clipped.'
				$bounds = $save.RectangleToScreen( $save.ClientRectangle )
				$save.PerformClick()
				Assert-Manager ( $model.Feedback.Visible -and $bounds -eq $save.RectangleToScreen( $save.ClientRectangle ) ) 'Validation must leave Save stationary.'
				$model.Name.Text = 'Example'
				[AgentsFolderDialog]::Paths = @('C:\Example\One', 'C:\Other')
				$add.PerformClick()
				Assert-Manager ( [AgentsFolderDialog]::Message -and -not $model.Members.Items.Count ) 'An invalid batch must stay in the picker.'
				[AgentsFolderDialog]::Paths = @('C:\Example\One', 'C:\Example\Two', 'C:\Example\Three')
				$add.PerformClick()
				Assert-Manager ( $model.Members.Items.Count -eq 3 -and $model.Members.Items[1].SubItems[1].Text -ceq '/work/demo/Two' ) 'The picker lost a folder or its Linux path.'
				Assert-Manager ( $new.Enabled -and $delete.Enabled ) 'Workspace actions remained disabled after adding folders.'
				$add.PerformClick()
				Assert-Manager ( [AgentsFolderDialog]::Message -and $model.Members.Items.Count -eq 3 ) 'Duplicate paths were accepted.'
				$model.Members.Items[1].Selected = $true
				$model.Remove.PerformClick()
				Assert-Manager ( $model.Members.Items.Count -eq 2 -and $model.Members.Items[1].Text -ceq 'C:\Example\Three' ) 'The wrong folder was removed.'
				$new.PerformClick()
				$model.Name.Text = 'example'
				[AgentsFolderDialog]::Paths = @('C:\Example\Other')
				$add.PerformClick()
				$save.PerformClick()
				Assert-Manager ( $model.Feedback.Visible -and $model.Feedback.Text -like '*different name*' -and -not $script:writes ) 'Duplicate names should not save.'
				$model.Name.Text = 'Second'
				$defaults.PerformClick()
				$save.PerformClick()
			}
			Assert-Manager ( $script:writes -eq 1 -and $script:settings.ActiveWorkspace -ceq 'Second' -and $script:settings.NamedWorkspaces.Count -eq 2 ) 'The selected workspace did not persist.'
			Assert-Manager ( $script:settings.EditorWorkspaces.vscode -ceq '/work/defaults' -and $script:settings.Folders[0].Access -ceq 'read-only' ) 'The dialog lost unrelated edits or changed permissions.'

			Invoke-TestWorkspaceDialog {
				Assert-Manager ( $model.Name.Text -ceq 'Second' -and $model.Members.Items.Count -eq 1 ) 'Incorrect active workspace.'
				$model.Groups.Items[0].Selected = $true
				Assert-Manager ( $model.Name.Text -ceq 'Example' -and $model.Members.Items.Count -eq 2 ) 'Selecting a workspace lost its draft.'
				$model.Name.Text = 'Renamed'
				$delete.PerformClick()
				$cancel.PerformClick()
			}
			Assert-Manager ( $script:writes -eq 1 -and $script:settings.NamedWorkspaces[0].Name -ceq 'Example' ) 'Cancel did not discard edits.'

			Invoke-TestWorkspaceDialog {
				$model.Name.Text = 'Renamed'
				$script:settings.ActiveWorkspace = 'Example'
				$save.PerformClick()
				Assert-Manager ( $model.Feedback.Visible -and $model.Feedback.Text -like '*changed*' -and $script:writes -eq 1 ) 'A stale dialog overwrote an external change.'
				$cancel.PerformClick()
			}
			if ( $scale -eq 1.0 ) { Test-WorkspaceIdentity }
			$beforeDelete = $script:writes
			Invoke-TestWorkspaceDialog {
				$delete.PerformClick()
				$delete.PerformClick()
				$save.PerformClick()
			}
			Assert-Manager ( $script:writes -eq ($beforeDelete + 1) -and -not $script:settings.ActiveWorkspace -and -not $script:settings.NamedWorkspaces.Count ) 'Deleting all definitions did not restore app defaults.'
		} finally { $script:uiFont.Dispose() }
	}
	'PASS  Workspace editing, live updates on Save, stable identity, native picker callback, cancellation, concurrent defaults and resizing at 100-200% text size.'
} finally { $script:form.Dispose() }

