# Cross the real Windows PowerShell worker boundary with test-owned settings and mounts.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

function Assert-Launch ([bool] $Pass, [string] $Reason) {
	if ( -not $Pass ) { throw "Workspace launch failed. $Reason" }
}

function Test-WorkspaceWorker {
	param(
		[string] $App = 'vscode',
		[string] $Key = $workspaceKey,
		[string] $Revision = $workspaceRevision,
		[string] $Hash = $policyHash,
		[string[]] $Paths = @('/work/shared/Library #1', '/work/shared/Package & Tests'),
		[string[]] $WriteRoots = @(),
		[switch] $Terminal,
		[switch] $OpenAnyway,
		[string] $ErrorPrefix,
		[switch] $BeforePreparation,
		[switch] $DefaultEditor,
		[switch] $AsFolder,
		[switch] $Deferred
	)

	[IO.File]::Delete($handoff)
	[IO.File]::Delete($manifest)
	$options = @{
		App        = $App
		PolicyHash = $Hash
		Terminal   = $Terminal
		OpenAnyway = $OpenAnyway
	}
	if ( $Key ) {
		$options.WorkspaceKey      = $Key
		$options.WorkspaceRevision = $Revision
	}
	$job = Start-UiEditorWorker @options
	try {
		if ( -not $job.Process.WaitForExit(30000) ) {
			$job.Process.Kill()
			throw 'Workspace preparation timed out.'
		}
		$detail = $job.Errors.GetAwaiter().GetResult().Trim()
		Assert-Launch (($job.Process.ExitCode -ne 0) -eq [bool]$ErrorPrefix) "Unexpected exit code for $App. $detail"
		Assert-Launch ([IO.File]::Exists($manifest) -ne ($BeforePreparation -or $Deferred)) "Unexpected guest preparation for $App. $detail"

		if ( $ErrorPrefix ) {
			Assert-Launch ($detail.StartsWith($ErrorPrefix)) "Expected '$ErrorPrefix' but received '$detail'."
			Assert-Launch (-not [IO.File]::Exists($handoff)) 'A rejected launch reached a client.'
			return
		}
		if ( $App -ceq 'sync' ) {
			$output = $job.Output.GetAwaiter().GetResult().Trim()
			Assert-Launch (-not [IO.File]::Exists($handoff)) 'Saving a workspace opened a client.'
			Assert-Launch (($output -ceq 'Deferred') -eq $Deferred.IsPresent) 'The worker reported the wrong live update state.'
			if ( $Deferred ) { return }
		}

		if ( -not $BeforePreparation ) {
			$plan = [IO.File]::ReadAllText($manifest) | ConvertFrom-Json
			Assert-Launch ($plan.writeRoots -is [array] -and ($plan.writeRoots -join '|') -ceq ($WriteRoots -join '|')) 'The worker passed incorrect writable shares.'
			if ( $App -ceq 'sync' -and -not $Key ) {
				Assert-Launch ($plan.defaultEditor -and $plan.launcher -ceq 'sync' -and $plan.permissions.codex.network -and
					-not $plan.PSObject.Properties['folders']) 'Default sync used the active group or lost the client preferences.'
				return
			}
		}
		if ( $DefaultEditor ) {
			$result = [IO.File]::ReadAllText($handoff) | ConvertFrom-Json
			Assert-Launch ($result.App -ceq $App -and -not $result.NamedWorkspace -and $result.Folder -ceq $Paths[0]) 'Direct editor target changed.'
			if ( $BeforePreparation ) { return }
			Assert-Launch ($plan.defaultEditor -and $plan.launcher -ceq 'grok-build' -and
				$plan.permissions.'grok-build'.network -eq $false -and -not $plan.PSObject.Properties['folders']) 'Default editor received incorrect settings or project paths.'
			return
		}
		Assert-Launch ($plan.key -ceq $Key -and $plan.original -ceq $originalDigest) 'The guest manifest lost the original workspace identity.'
		Assert-Launch (@($plan.folders).Count -eq $Paths.Count -and ($plan.folders.path -join '|') -ceq ($Paths -join '|') -and
			-not @($plan.folders | Where-Object { $_.root -cne '/work/shared' }).Count) 'The manifest lost the Linux roots, paths or order.'
		$hasCodex = $null -ne $plan.permissions.PSObject.Properties['codex']
		Assert-Launch ($plan.launcher -ceq $App -and $hasCodex -eq ($App -cin 'codex', 'sync') -and
			(-not $hasCodex -or $plan.permissions.codex.network) -and
			-not ([IO.File]::ReadAllText($manifest).Contains('never-export'))) 'Windows settings were missing or exported unfiltered.'
		if ( $App -ceq 'sync' ) { return }
		$target = "/home/agent/Workspaces/$Key"
		$result = [IO.File]::ReadAllText($handoff) | ConvertFrom-Json

		if ( $Terminal ) {
			$tail = if ( $App -ceq 'shell' ) { '/bin/bash -l' } elseif ( $App -ceq 'opencode' ) {
				'/usr/bin/env -S "PATH=${PATH}:${HOME}/.opencode/bin:${HOME}/.local/bin opencode"'
			} else { $App }
			$expected = '--distribution-id {0:B} -u agent --cd / --exec /usr/local/bin/agentswsl-launch /usr/bin/env --chdir "{1}" {2}' -f $id, $target, $tail
			Assert-Launch ($result.Arguments -ceq $expected -and $result.PreferTerminal -and $result.PolicyHash -ceq $Hash) 'Incorrect terminal working directory, identity or policy.'
		} else {
			Assert-Launch ($result.App -ceq $App -and $result.NamedWorkspace -eq (-not $AsFolder) -and $result.Folder -ceq $target -and
				$result.Config -ceq (Join-Path $state "ssh-$App\config")) 'The editor opened the wrong project or SSH profile.'
		}
	} finally {
		Close-UiEditorLaunchJob $job
	}
}

$base = ( & "$PSScriptRoot\Get-FixtureRoot.ps1" ).TrimEnd( '\' )
$root = Join-Path $base ('agentswsl-workspace-' + [guid]::NewGuid().ToString('N'))
$worker = $null
try {
	$source = Split-Path -Parent $PSScriptRoot
	$runtime = Join-Path $root 'Test installation'
	$appDir = [IO.Directory]::CreateDirectory((Join-Path $runtime 'app')).FullName
	$state = [IO.Directory]::CreateDirectory((Join-Path $root 'settings')).FullName
	$t3 = [IO.Directory]::CreateDirectory((Join-Path $state 'ssh-t3')).FullName
	[IO.File]::WriteAllText((Join-Path $t3 'host.conf'), 'fixture')
	$ssh = [IO.Directory]::CreateDirectory((Join-Path $state 'ssh-vscode')).FullName
	$grok = [IO.Directory]::CreateDirectory((Join-Path $state 'ssh-grok-build')).FullName
	$settings = Join-Path $state 'sandbox.psd1'
	$manifest = Join-Path $state 'manifest.json'
	$handoff = Join-Path $state 'handoff.json'
	$running = Join-Path $state 'running.txt'
	$swap = Join-Path $state 'change.psd1'
	$id = [guid]::NewGuid()
	$registration = @{ Id = $id.ToString('B'); Version = 2; BasePath = Join-Path $root 'disk' }
	$owner = $registration.Clone()
	$owner.Token = [guid]::NewGuid().ToString('N')

	foreach ( $file in 'windows\AgentsWSL.FolderPath.cs', 'guest\workspace.py' ) {
		$copy = Join-Path $runtime $file
		[void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($copy))
		[IO.File]::Copy((Join-Path $source $file), $copy)
	}
	foreach ( $module in 'Portable', 'Policy', 'Volume', 'Apps', 'Workspaces', 'AgentPermissions', 'WorkspacePower', 'EditorWorker', 'AppLauncher', 'Apply',
		'Wsl', 'Software', 'Updates', 'GitPolicy', 'ExclusionBridge', 'SshKeys', 'SshEditors', 'T3', 'NativeIDE', 'SshCodex', 'CodexPreferences' ) {
		$name = "AgentsWSL.$module.ps1"
		[IO.File]::Copy((Join-Path $source "app\$name"), (Join-Path $appDir $name))
	}
	foreach ( $name in 'config', 'known_hosts', 'id_ed25519', '.ready' ) {
		[IO.File]::WriteAllText((Join-Path $ssh $name), 'fixture')
		[IO.File]::WriteAllText((Join-Path $t3 $name), 'fixture')
		[IO.File]::WriteAllText((Join-Path $grok $name), 'fixture')
	}
	$testUser = [IO.Directory]::CreateDirectory((Join-Path $state '.codex'))
	$grokrules = [IO.Directory]::CreateDirectory((Join-Path $state '.cursor'))
	[IO.File]::WriteAllText((Join-Path $grokrules.FullName 'sandbox.json'), '{"networkPolicy":{"default":"deny"}}')
	[IO.File]::WriteAllText((Join-Path $testUser.FullName 'config.toml'), @'
unrelated = "never-export"
sandbox_mode = "workspace-write"
[sandbox_workspace_write]
network_access = true
'@)
	$reader = Join-Path $appDir 'AgentsWSL.AgentPermissions.ps1'
	$sourceText = [IO.File]::ReadAllText($reader)
	$isolated = $sourceText -replace "\[Environment\]::GetFolderPath\(\s*'UserProfile'\s*\)", '(Split-Path (Get-AgentsConfigPath))'
	Assert-Launch ($isolated -cne $sourceText) 'The Windows settings fixture is not isolated.'
	[IO.File]::WriteAllText($reader, $isolated)

	# Use private registration and worker records. Keep ownership, SSH enrollment,
	# path validation, policy receipts and the launch routing under test.
	[IO.File]::AppendAllText((Join-Path $appDir 'AgentsWSL.Portable.ps1'), @'

function Get-AgentsConfigPath {
	Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'settings\sandbox.psd1'
}
'@)
	[IO.File]::AppendAllText((Join-Path $appDir 'AgentsWSL.Apply.ps1'), @'

function Get-AgentsRegistration {
	[IO.File]::ReadAllText((Join-Path (Split-Path (Get-AgentsConfigPath)) 'registration.json')) | ConvertFrom-Json
}
function Get-AgentsWorkerMutexName { 'Local\AgentsWSL-Workspace-' + (Get-AgentsRegistration).Id }
'@)
	[IO.File]::AppendAllText((Join-Path $appDir 'AgentsWSL.WorkspacePower.ps1'), @'

function Invoke-AgentsWorkspaceCommand ($Command, $TimeoutSeconds) {
	if ( $Command -cne 'List' ) { throw 'Saving a workspace must not change its power state.' }
	return [IO.File]::ReadAllText((Join-Path (Split-Path (Get-AgentsConfigPath)) 'running.txt'))
}
'@)
	[IO.File]::AppendAllText((Join-Path $appDir 'AgentsWSL.SshKeys.ps1'), @'

function Invoke-AgentsSshTool ($Executable, $Arguments, $InputText, $TimeoutSeconds) {
	$owner = Get-AgentsRegistration
	$prefix = '--distribution-id {0:B} -u agent --cd /home/agent --exec /usr/local/bin/agentswsl-launch /usr/bin/python3 -I -B -c ' -f ([guid]$owner.Id)
	if ( [IO.Path]::GetFileName($Executable) -ine 'wsl.exe' -or -not $Arguments.StartsWith($prefix) -or $Arguments.Contains('/work/shared') ) {
		throw 'The workspace helper lost its gated agent identity or exposed a project path on the command line.'
	}
	$file = Get-AgentsConfigPath
	$state = Split-Path $file
	Write-AgentsAtomicText (Join-Path $state 'manifest.json') $InputText
	$plan = $InputText | ConvertFrom-Json
	if ( $plan.launcher -ceq 'grok-build' -and $plan.permissions.'grok-build'.network -eq $false ) { 'folder' }
	$replacement = Join-Path $state 'change.psd1'
	if ( [IO.File]::Exists($replacement) ) { [IO.File]::Replace($replacement, $file, [NullString]::Value) }
}
'@)
	[IO.File]::AppendAllText((Join-Path $appDir 'AgentsWSL.Wsl.ps1'), @'

function Start-AgentsWslTerminal ($Arguments, [switch] $PreferTerminal, $AddingPolicyHash) {
	$result = @{ Arguments = $Arguments; PreferTerminal = $PreferTerminal.IsPresent; PolicyHash = $AddingPolicyHash }
	Write-AgentsAtomicText (Join-Path (Split-Path (Get-AgentsConfigPath)) 'handoff.json') ($result | ConvertTo-Json)
}
'@)
	[IO.File]::AppendAllText((Join-Path $appDir 'AgentsWSL.SshEditors.ps1'), @'

function Start-AgentsSshT3 ($SshConfigPath, $RemoteFolder) {
	Start-AgentsSshEditor t3 $SshConfigPath $RemoteFolder -NamedWorkspace
}

function Start-AgentsSshEditor ($App, $SshConfigPath, $RemoteFolder, [switch] $NamedWorkspace) {
	$result = @{ App = $App; Config = $SshConfigPath; Folder = $RemoteFolder; NamedWorkspace = $NamedWorkspace.IsPresent }
	Write-AgentsAtomicText (Join-Path (Split-Path (Get-AgentsConfigPath)) 'handoff.json') ($result | ConvertTo-Json)
}
'@)

	. (Join-Path $appDir 'AgentsWSL.Portable.ps1')
	. (Join-Path $appDir 'AgentsWSL.Apply.ps1')
	. (Join-Path $appDir 'AgentsWSL.Workspaces.ps1')
	. (Join-Path $appDir 'AgentsWSL.AppLauncher.ps1')
	Assert-Launch ((Get-AgentsConfigPath) -ceq $settings) 'The fixture is not isolated.'
	Write-AgentsAtomicText (Join-Path $state 'registration.json') ($registration | ConvertTo-Json)
	Write-AgentsAtomicText (Get-AgentsOwnerPath) ($owner | ConvertTo-Json)
	$projects = Join-Path $root 'Projects'
	$config = @{
		InboxWindows = Join-Path $root 'Inbox'
		InboxMount = '/inbox'
		VhdxDirectory = $registration.BasePath
		HiddenGlobs = @()
		Folders = @(@{ Windows = $projects; Mount = '/work/shared'; Access = 'read-only' })
	}
	$members = foreach ( $project in 'Library #1', 'Package & Tests' ) {
		$directory = [IO.Directory]::CreateDirectory((Join-Path $projects $project))
		New-AgentsWorkspaceFolder $config $directory.FullName
	}
	$config.ActiveWorkspace = 'Example group'
	$config.NamedWorkspaces = @(New-AgentsNamedWorkspace $config $config.ActiveWorkspace $members)
	$original          = Get-AgentsActiveWorkspace $config
	$workspaceKey      = Get-AgentsWorkspaceKey $original
	$workspaceRevision = Get-AgentsWorkspaceRevision $original
	$originalDigest    = $original.OriginalDigest

	# Test both sources against the same isolated Windows profile.
	$preferences = $config.Clone()
	$preferences.AgentPermissionMode = 'Inherit'
	$preferences.AgentNetwork = $true
	$codexFile = Join-Path $testUser.FullName 'config.toml'
	$previous = [IO.File]::ReadAllText($codexFile)
	foreach ( $preset in ':workspace', ':read-only' ) {
		[IO.File]::WriteAllText($codexFile, @"
default_permissions = "$preset"
approval_policy = "on-request"
approvals_reviewer = "auto_review"
"@)
		$plan = Get-AgentsWorkspacePlan $preferences $original -ReadPreferences
		$codex = $plan.permissions.codex
		Assert-Launch ($codex.reviewer -ceq 'auto_review' -and $plan.permissions.grok.network -and
			$plan.permissions['grok-build'].network -and -not $plan.folders[0].writable) 'The override changed approvals or folder access, or skipped compatible apps.'
		if ( $preset -ceq ':read-only' ) {
			Assert-Launch ($codex.preset -ceq ':read-only' -and -not $codex.Contains('network')) 'The override replaced a read-only preset.'
		} else {
			Assert-Launch ($codex.network -and -not $codex.Contains('preset')) 'The override produced an invalid workspace profile.'
		}
	}
	$preferences.AgentNetwork = $false
	$restored = Get-AgentsClientPreferences $preferences -ReadPreferences -ForApp grok-build
	Assert-Launch ($restored.Count -eq 1 -and $restored['grok-build'].network -eq $false) 'Removing the override failed to restore app settings.'
	$preferences.AgentPermissionMode = 'Application'
	Assert-Launch (-not (Get-AgentsClientPreferences $preferences -ReadPreferences).Count) 'Linux app settings inherited Windows permissions.'
	[IO.File]::WriteAllText($codexFile, $previous)

	# SHA-256 of the original ordered link names and Linux targets, separated by tabs and LF.
	Assert-Launch ($originalDigest -ceq 'e93013a3f7a721456044d2cf3f45a64e3b8b711cf7887d9c73c47cecc049883d' -and
		$workspaceRevision -cmatch '^[0-9a-f]{64}$') 'The workspace lacks the original link digest or revision.'
	$policyHash = Get-AgentsPolicyHash $config
	Save-SandboxConfig $config $settings
	Set-AgentsMountState Verified 'Test verified.' $config
	try {
		Start-UiEditorWorker -App vscode -PolicyHash $policyHash -WorkspaceKey $workspaceKey
		throw 'A named launch had no revision.'
	} catch {
		if ( $_.Exception.Message -cne 'The workspace revision is missing.' ) { throw }
	}
	Test-WorkspaceWorker
	Test-WorkspaceWorker -App grok-build -AsFolder
	Test-WorkspaceWorker -App t3
	Test-WorkspaceWorker -App opencode -Terminal
	Test-WorkspaceWorker -App shell -Terminal
	Test-WorkspaceWorker -App codex -Terminal
	Test-WorkspaceWorker -Hash ('0' * 64) -ErrorPrefix 'Folder access changed' -BeforePreparation
	Test-WorkspaceWorker -Key ('Changed-' + ('a' * 16)) -ErrorPrefix 'The workspace or folder access changed' -BeforePreparation
	$permissionChange = $config.Clone()
	$permissionChange.AgentPermissionMode = 'Application'
	Save-SandboxConfig $permissionChange $swap
	Test-WorkspaceWorker -App codex -Terminal -ErrorPrefix 'The workspace or folder access changed'
	Save-SandboxConfig $config $settings

	# An edit keeps the destination but invalidates a request made before the edit.
	# Have the guest fixture publish the new settings while handling the old request.
	$extra = [IO.Directory]::CreateDirectory((Join-Path $projects 'Tools'))
	$expanded = $members + @(New-AgentsWorkspaceFolder $config $extra.FullName)
	$edited = $config.Clone()
	$edited.NamedWorkspaces = @(New-AgentsNamedWorkspace $edited $edited.ActiveWorkspace $expanded -Original $original)
	$second = Get-AgentsActiveWorkspace $edited
	$nextRevision = Get-AgentsWorkspaceRevision $second
	Assert-Launch ($second.Key -ceq $workspaceKey -and $second.OriginalDigest -ceq $originalDigest -and
		$nextRevision -cne $workspaceRevision) 'Adding a member must keep the original identity and change the launch revision.'
	Save-SandboxConfig $edited $swap
	Test-WorkspaceWorker -ErrorPrefix 'The workspace or folder access changed'
	Test-WorkspaceWorker -App shell -Terminal -ErrorPrefix 'The workspace or folder access changed' -BeforePreparation
	Test-WorkspaceWorker -Revision $nextRevision -Paths '/work/shared/Library #1', '/work/shared/Package & Tests', '/work/shared/Tools'

	# Reopen the saved definition before editing it again, as the dialog does.
	$edited = Import-PowerShellDataFile -LiteralPath $settings
	$second = Get-AgentsActiveWorkspace $edited
	$edited.ActiveWorkspace = 'Renamed group'
	$remaining = @($second.Folders[2], $second.Folders[0])
	$edited.NamedWorkspaces = @(New-AgentsNamedWorkspace $edited $edited.ActiveWorkspace $remaining -Original $second)
	$third = Get-AgentsActiveWorkspace $edited
	$latestRevision = Get-AgentsWorkspaceRevision $third
	Assert-Launch ($third.Key -ceq $workspaceKey -and $third.OriginalDigest -ceq $originalDigest -and
		$latestRevision -cnotin $nextRevision, $workspaceRevision) 'Repeated edits lost the workspace identity or reused a stale revision.'
	Save-SandboxConfig $edited $settings
	Test-WorkspaceWorker -App shell -Terminal -Revision $latestRevision -Paths '/work/shared/Tools', '/work/shared/Library #1'

	# Save updates both guest views, without starting an editor, terminal or stopped distro.
	[IO.File]::WriteAllText($running, 'agents-other')
	Test-WorkspaceWorker -App sync -Revision $latestRevision -Deferred
	Test-WorkspaceWorker -App sync -Key '' -Deferred
	[IO.File]::WriteAllText($running, "other`nagents")
	$sync = @{ App = 'sync'; Revision = $latestRevision; Paths = @('/work/shared/Tools', '/work/shared/Library #1') }
	Test-WorkspaceWorker -App sync -Key ''
	Test-WorkspaceWorker -App sync -Key '' -OpenAnyway -ErrorPrefix 'Invalid workspace update.' -BeforePreparation
	Test-WorkspaceWorker @sync -OpenAnyway -ErrorPrefix 'Invalid workspace update.' -BeforePreparation
	Test-WorkspaceWorker @sync -Terminal -ErrorPrefix 'Invalid workspace update.' -BeforePreparation
	Test-WorkspaceWorker @sync -Hash ('0' * 64) -ErrorPrefix 'Folder access changed' -BeforePreparation
	Test-WorkspaceWorker -App sync -Revision $nextRevision -ErrorPrefix 'The workspace or folder access changed' -BeforePreparation

	# A dialog can save several groups at once. Only the edited key and revision
	# matter, even if the user switches the Home selection during preparation.
	$elsewhere = $edited.Clone()
	$elsewhere.ActiveWorkspace = 'Another group'
	$elsewhere.NamedWorkspaces = @((New-AgentsNamedWorkspace $edited $elsewhere.ActiveWorkspace $members), $third)
	Save-SandboxConfig $elsewhere $swap
	Test-WorkspaceWorker @sync
	Test-WorkspaceWorker @sync
	Save-SandboxConfig $config $swap
	Test-WorkspaceWorker @sync -ErrorPrefix 'The workspace or folder access changed'

	# A second selection or policy edit may arrive during the guest handoff.
	$changed = $config.Clone()
	$changed.ActiveWorkspace = ''
	Save-SandboxConfig $changed $swap
	Test-WorkspaceWorker -ErrorPrefix 'The workspace or folder access changed'

	# Home applies preferences to the managed landing directory only. A
	# project chosen as the editor's starting folder must remain untouched.
	$direct = @{ Key = ''; App = 'grok-build'; DefaultEditor = $true }
	Test-WorkspaceWorker @direct -Paths '/home/agent/Workspace'
	$changed.EditorWorkspaces = @{ 'grok-build' = '/work/shared' }
	Save-SandboxConfig $changed $swap
	Test-WorkspaceWorker @direct -ErrorPrefix 'The workspace or folder access changed'
	Test-WorkspaceWorker @direct -Paths '/work/shared' -BeforePreparation
	Save-SandboxConfig $config $settings
	$changed = $config.Clone()
	$changed.Folders = @($config.Folders[0].Clone())
	$changed.Folders[0].Access = 'read-write'
	Save-SandboxConfig $changed $swap
	Test-WorkspaceWorker -App shell -Terminal -ErrorPrefix 'The workspace or folder access changed'

	# A live addition can only launch groups wholly covered by the old policy.
	$last = Join-Path $state 'last-verified.psd1'
	Save-SandboxConfig $config $last
	$pending = $config.Clone()
	$new = [IO.Directory]::CreateDirectory((Join-Path $root 'Additional'))
	$pending.Folders += @{ Windows = $new.FullName; Mount = '/work/extra'; Access = 'read-write' }
	Save-SandboxConfig $pending $settings
	$policyHash = Get-AgentsPolicyHash $pending
	$worker = [Threading.Mutex]::new($false, (Get-AgentsWorkerMutexName))
	$journal = @{ Owner = $owner.Id; Phase = 'Adding'; PriorHash = Get-AgentsConfigRevision $last }
	Write-AgentsAtomicText (Join-Path $state 'mount-transaction.json') ($journal | ConvertTo-Json)
	$progress = New-AgentsAdditionProgress $config $pending $owner $policyHash $journal.PriorHash
	Set-AgentsMountState Pending 'Private staging.' $null 'Adding' -Addition $progress
	Test-WorkspaceWorker -ErrorPrefix 'Folder access changed' -BeforePreparation
	Test-WorkspaceWorker -App sync -ErrorPrefix 'Folder access changed' -BeforePreparation
	Test-WorkspaceWorker -OpenAnyway
	# Opening during a check receives only old verified shares. Once the new
	# mount is verified, both the default and unrelated named profiles gain it.
	$worker.Dispose()
	$worker = $null
	[IO.File]::Delete((Join-Path $state 'mount-transaction.json'))
	Set-AgentsMountState Verified 'Test verified.' $pending
	Test-WorkspaceWorker -App sync -Key '' -WriteRoots '/work/extra'
	Test-WorkspaceWorker -App sync -WriteRoots '/work/extra'
	Test-WorkspaceWorker -App codex -Terminal -WriteRoots '/work/extra'
	$noGroup = $pending.Clone()
	$noGroup.ActiveWorkspace = ''
	Save-SandboxConfig $noGroup $settings
	Test-WorkspaceWorker @direct -Paths '/home/agent/Workspace' -WriteRoots '/work/extra'
	$noGroup.Folders[1].Access = 'read-only'
	Save-SandboxConfig $noGroup $settings
	$downgraded = Get-AgentsPolicyHash $noGroup
	Test-WorkspaceWorker -App sync -Key '' -ErrorPrefix 'Folder access changed' -BeforePreparation
	Set-AgentsMountState Verified 'Read only.' $noGroup
	Test-WorkspaceWorker -App sync -Key '' -Hash $downgraded
	Test-WorkspaceWorker -App sync -Hash $downgraded

	# Recreate private staging for an attempted launch of the unverified member.
	$pending.Folders[1].Access = 'read-write'
	$worker = [Threading.Mutex]::new($false, (Get-AgentsWorkerMutexName))
	Write-AgentsAtomicText (Join-Path $state 'mount-transaction.json') ($journal | ConvertTo-Json)
	Set-AgentsMountState Pending 'Private staging.' $null 'Adding' -Addition $progress
	$members += New-AgentsWorkspaceFolder $pending $new.FullName
	$pending.NamedWorkspaces = @(New-AgentsNamedWorkspace $pending $pending.ActiveWorkspace $members -Original $original)
	$workspaceRevision = Get-AgentsWorkspaceRevision (Get-AgentsActiveWorkspace $pending)
	Save-SandboxConfig $pending $settings
	Test-WorkspaceWorker -Terminal -App shell -OpenAnyway -ErrorPrefix 'Add the parent' -BeforePreparation
	'PASS Stable workspace identity, live edits without launching clients, stopped guest deferral, stale revision rejection and verified-only launches.'
} finally {
	if ( $worker ) { $worker.Dispose() }
	if ( [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($root)) -eq $base -and
		[IO.Path]::GetFileName($root) -cmatch '^agentswsl-workspace-[a-f0-9]{32}$' ) {
		[IO.Directory]::Delete($root, $true)
	}
}
