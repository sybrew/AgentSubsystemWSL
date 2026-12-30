# Synthetic Windows settings and an off-screen panel. No editor, user profile or WSL session is needed.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$windows = Join-Path $PSScriptRoot '..\windows'
$sources = @(foreach ( $file in 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs' ) { Join-Path $windows $file })
Add-Type -Path $sources -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.ExplorerLaunch.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.EditorTarget.ps1')
. (Join-Path $PSScriptRoot '..\AgentsWSL.SshProxy.ps1')

function Assert-Denied ( [scriptblock] $Action ) {

	try {
		& $Action
	} catch {
		if ( $_.Exception.Message -like 'SSH access for * is off in Home > Restrictions.*' ) { return }
		throw
	}

	throw 'A disabled SSH connection was allowed.'
}

function Get-AgentsConfigPath { return $script:configPath }
function Get-AgentsOwner { throw 'A disabled route attempted a guest check.' }
function Get-AgentsExplorerWorkspace { throw 'A disabled route attempted to share a folder.' }
function Get-AgentsMountState { throw 'A queued editor attempted to check the guest.' }
function Set-UiStatus ( $Message ) { $script:notice = $Message }
function Test-UiProtectionReady { return $true }
function Test-UiSshEnrolled { return $true }
function Test-UiNativeAntigravity { return $true }
function Get-UiT3DesktopState { return 'Installed' }
function Get-UiClaudeDesktopState { return 'Installed' }
function Set-UiHomeIcon {}
function Update-UiExplorerDiscoveryStatus {}
function Update-UiHomeStatus { $script:refreshed = $true }
function Show-UiError ( $Message ) { throw $Message }

$root = Join-Path (& (Join-Path $PSScriptRoot 'Get-FixtureRoot.ps1')) ('client-access-' + [guid]::NewGuid().ToString('N'))
$script:configPath = Join-Path $root 'sandbox.psd1'
$script:uiFont     = [Drawing.SystemFonts]::MessageBoxFont
$script:pendingSshLaunches = @{}
$script:editorLaunchJobs = @{}
$script:homeReady = $true
$script:homeProfileIssues = @{}
$script:homeChecked = @{}
$script:homeAvailable = @{}
$script:protectionState = 'Ready'
$script:homeCheckMessage = ''
$script:bootScan = $script:homeProbe = $script:homeCheckFailed = $false
$script:trayProtectionAction = $script:traySignInAction = $null
$script:launchItems = @()
$list = [Windows.Forms.TableLayoutPanel]::new()

try {
	$defaults = @{
		Folders = @(); HiddenGlobs = @('*.example'); RestrictGitCommands = $true
		InboxWindows = $root; InboxMount = '/inbox'
	}
	Save-SandboxConfig $defaults $script:configPath
	Save-SandboxConfig $defaults (Join-Path $root 'last-verified.psd1')
	$script:config = Read-UiConfig
	$script:settingsRevision = $script:config.AgentsUiRevision
	$hash = Get-AgentsPolicyHash $script:config

	$list.ColumnCount = 1
	$list.Width = 304
	[void] $list.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
	$panel = Add-UiSshClientPermissions $list
	$list.PerformLayout()
	$group = $panel.Group
	if ( $group.Controls.Count -ne 6 -or -not $group.Controls['AllowSsh_t3'] -or $panel.Risk.Text -notmatch 'chat history' ) { throw 'Missing client controls or Windows history notice.' }

	foreach ( $box in $group.Controls ) {
		if ( -not $box.Checked -or $box.Right -gt $group.Width -or $box.Bottom -gt $group.Height ) {
			throw "Unexpected default or clipped control for $($box.Text)."
		}
		$id = if ( $box.Tag -eq 'antigravity' ) { 'antigravity' } else { 'ssh:' + $box.Tag }
		$app = @{ Name = $box.Text; Section = 'IDE over SSH'; Command = $id; Kind = 'IDE'; Description = ''; Available = $true }
		$tile = New-UiHomeTile $app
		$tile.Launch.Tag = $app
		$script:homeAppTiles += $tile
		$item = [Windows.Forms.ToolStripMenuItem]::new()
		$item.Name = $app.Name
		$item.Tag = $id
		$script:launchItems += $item
	}

	# Invoke the real handler without opening a top-level window or taking focus.
	$click = [Windows.Forms.CheckBox].GetMethod('OnClick', [Reflection.BindingFlags]'NonPublic, Instance')
	$codex = $group.Controls['AllowSsh_codex']
	$click.Invoke( $codex, @( [EventArgs]::Empty ) )
	$saved = Read-UiConfig
	if ( $codex.Checked -or -not $script:refreshed -or $saved.BlockedSshClients -isnot [array] -or
		$saved.BlockedSshClients.Count -ne 1 -or $saved.BlockedSshClients[0] -cne 'codex' -or
		$saved.AgentsUiRevision -cne $script:settingsRevision ) {
		throw 'The first disabled route did not persist correctly.'
	}
	Assert-Denied { Get-AgentsSshLaunchConfig @{} -TimeoutSeconds 0 -Client codex }
	Assert-Denied { Invoke-AgentsExplorerLaunch 'ssh:codex' $root }
	Start-UiAgent 'ssh:codex' -FromQueue
	if ( $script:notice -ne 'SSH access is off in Restrictions.' ) { throw 'A queued launch ignored the change.' }

	$ssh = @{
		hostConfig = @{ kind = 'ssh'; terminal_command = @('ssh', 'agentswsl-codex') }
		remotePath = '/work/example.txt'; remoteWorkspaceRoot = '/work'; location = $null
	}
	$editor = Join-Path $root 'Editor.exe'
	Assert-Denied { New-AgentsCodexEditorStartInfo $ssh $saved -ExecutablePath $editor }
	$native = @{ path = Join-Path $root 'local.txt'; remotePath = $null; remoteWorkspaceRoot = $null; location = $null; hostConfig = $null }
	$info = New-AgentsCodexEditorStartInfo $native $saved -ExecutablePath $editor
	if ( $info.Arguments -cne ('"' + $native.path + '"') ) { throw 'Ordinary Windows links must still work.' }
	if ( (Get-AgentsGuestAppArguments 'codex') -cne ' codex' ) { throw 'The Linux CLI must remain separate.' }

	# A different settings writer changed another route and an unrelated field.
	$saved.BlockedSshClients += 'vscode'
	$saved.KeepWarm = $true
	Save-SandboxConfig $saved $script:configPath
	$click.Invoke( $codex, @( [EventArgs]::Empty ) )
	$saved = Read-UiConfig
	if ( -not $codex.Checked -or $group.Controls['AllowSsh_vscode'].Checked -or -not $saved.KeepWarm -or
		(Get-AgentsPolicyHash $saved) -cne $hash -or (Test-Path -LiteralPath (Join-Path $root 'queued-folder-policy.sha256')) ) {
		throw 'A route change overwrote another preference or invalidated folder protection.'
	}
	Assert-Denied { New-AgentsCodexEditorStartInfo $ssh $saved -ExecutablePath $editor }

	# These are per-editor launch preferences, independent of the SSH routes,
	# the guest's Codex policy and the state of folder verification.
	$editors = Add-UiEditorRestrictions $list
	$grok    = $editors.Rows[0].Box
	$code    = $editors.Rows[1].Box
	if ( $grok.CheckState -ne 'Unchecked' -or $code.CheckState -ne 'Unchecked' -or
		-not $grok.Enabled -or -not $code.Enabled -or $editors.Rows.Feedback.Count -ne 2 ) {
		throw 'Editor restrictions must be independent and off by default.'
	}
	$click.Invoke( $grok, @( [EventArgs]::Empty ) )
	$saved = Read-UiConfig
	if ( -not $grok.Checked -or $code.Checked -or $saved['RestrictGrokAutomation'] -ne $true -or
		$saved.Contains('RestrictVSCodeHistory') ) { throw 'Enabling Grok automation restrictions changed VS Code.' }
	$saved.KeepWarm = $false
	Save-SandboxConfig $saved $script:configPath
	$click.Invoke( $code, @( [EventArgs]::Empty ) )
	$saved = Read-UiConfig
	if ( -not $code.Checked -or $saved['RestrictVSCodeHistory'] -ne $true -or $saved.KeepWarm -or
		$saved['RestrictGrokAutomation'] -ne $true ) { throw 'Editor settings did not merge a concurrent change.' }
	$click.Invoke( $grok, @( [EventArgs]::Empty ) )
	$reopened = Add-UiEditorRestrictions $list
	if ( $reopened.Rows[0].Box.Checked -or -not $reopened.Rows[1].Box.Checked ) { throw 'The saved choices did not survive reopening.' }
	$click.Invoke( $reopened.Rows[1].Box, @( [EventArgs]::Empty ) )
	$saved = Read-UiConfig
	if ( $saved.Contains('RestrictVSCodeHistory') -or $saved.Contains('RestrictGrokAutomation') -or
		(Test-AgentsSshAllowed $saved 'vscode') -or (Get-AgentsPolicyHash $saved) -cne $hash -or
		(Test-Path -LiteralPath (Join-Path $root 'queued-folder-policy.sha256')) ) {
		throw 'Restoring editor defaults affected SSH access or the folder policy.'
	}
	& {
		function Save-SandboxConfig { throw 'Simulated settings conflict' }
		function Show-UiError ( $Message ) { $script:notice = $Message }

		$script:notice = ''
		$click.Invoke( $grok, @( [EventArgs]::Empty ) )
		if ( $script:notice -ne 'Simulated settings conflict' -or $grok.Checked -or
			$script:config.Contains('RestrictGrokAutomation') -or (Read-UiConfig).Contains('RestrictGrokAutomation') ) {
			throw 'An unsaved editor restriction appeared to take effect.'
		}
	}

	foreach ( $box in $group.Controls ) {
		$name = $box.Tag
		$tile = $script:homeAppTiles | Where-Object { $_.Launch.Tag.Name -eq $box.Text }
		$item = $script:launchItems | Where-Object { $_.Name -eq $box.Text }
		Set-UiSshClientAccess $name $false
		Set-UiLaunchAvailability $true
		if ( $tile.Launch.Enabled -or $item.Enabled -or $tile.Caption.Text -ne 'Off in Restrictions' ) {
			throw "Home or tray allowed $name."
		}
		Assert-Denied { Get-AgentsSshLaunchConfig @{} -TimeoutSeconds 0 -Client $name }
		if ( $name -ne 't3' ) { Assert-Denied { Invoke-AgentsExplorerLaunch ('ssh:' + $name) $root } }
		Set-UiSshClientAccess $name $true
		Set-UiLaunchAvailability $true
		if ( -not $tile.Launch.Enabled -or -not $item.Enabled ) { throw "Home or tray kept $name disabled." }
		Assert-AgentsSshAllowed (Read-UiConfig) $name
	}

	if ( (Read-UiConfig).Contains('BlockedSshClients') ) { throw 'Restoring defaults left a stale list.' }
	Assert-Denied { Assert-AgentsSshAllowed @{ BlockedSshClients = 'codex' } 'vscode' }
	Assert-Denied { Assert-AgentsSshAllowed @{ BlockedSshClients = @('codex', 2) } 'vscode' }
	& {
		$id = [guid]::NewGuid()
		function Get-AgentsOwner { return @{ Id = $id } }
		function Test-UiSoftwareGuestBusy { return $false }
		function Update-UiSoftwareExitAction {}
		function Start-UiSoftwareProcess ( $Arguments, [switch] $StreamProgress ) {
			$script:argumentsSeen = $Arguments
			return @{}
		}
		$script:checkUpdates = $script:installUpdate = @{ Enabled = $true }
		$script:softwareJob = $null
		$chat = Add-UiCodexChatAccess $list
		if ( $chat.Box.Enabled -or $chat.Box.CheckState -ne 'Indeterminate' ) { throw 'Missing guest policy appeared verified.' }
		if ( $chat.Commands.Text -notlike '*blocked*no one-time approval*by ID*Windows chats*' -or
			$chat.Box.AccessibleDescription -cne $chat.Commands.Text ) { throw 'The Codex control must explain both states and the lack of a one-time exception.' }

		foreach ( $state in 'managed', 'allowed', 'preserved' ) {
			Write-AgentsAtomicText (Get-AgentsCodexPolicyPath) (@{ Owner = $id; State = $state } | ConvertTo-Json)
			$chat.Record = Get-AgentsCodexPolicyState $script:config
			Update-UiCodexChatAccess $chat $false

			if ( $state -eq 'preserved' ) {
				if ( $chat.Box.Enabled -or $chat.Box.CheckState -ne 'Indeterminate' ) { throw 'An administrator policy appeared editable.' }
				continue
			}
			if ( -not $chat.Box.Enabled -or $chat.Box.Checked -ne ($state -eq 'allowed') ) { throw 'Chat preference not displayed.' }
			$click.Invoke( $chat.Box, @( [EventArgs]::Empty ) )
			$action = if ( $state -eq 'allowed' ) { 'BlockCodexReads' } else { 'AllowCodexReads' }
			if ( $script:argumentsSeen -notlike "* -Action $action -Id $id" ) { throw 'Wrong chat policy worker arguments.' }
			Update-UiCodexChatAccess $chat $false
			if ( $chat.Box.Enabled -or $chat.Box.Checked -ne ($state -eq 'allowed') ) { throw 'Chat permission changed before verification.' }
			$script:softwareJob = $null
		}
		$id = [guid]::NewGuid()
		if ( Get-AgentsCodexPolicyState $script:config ) { throw 'A different distro inherited chat permissions.' }
	}
	Write-Output 'PASS  SSH route controls, persistence, reconnects, folder menu, editor links and isolated Windows defaults.'
} finally {
	$list.Dispose()
	foreach ( $item in $script:launchItems ) { $item.Dispose() }
	foreach ( $tile in $script:homeAppTiles ) { $tile.Card.Dispose() }
	if ( [IO.Directory]::Exists($root) ) { [IO.Directory]::Delete($root, $true) }
}
