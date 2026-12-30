# Saved project groups and command construction. No distro or app is started.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$app = Join-Path $PSScriptRoot '..\app'
. (Join-Path $app 'AgentsWSL.Portable.ps1')
. (Join-Path $app 'AgentsWSL.Workspaces.ps1')
. (Join-Path $app 'AgentsWSL.HomeWindow.ps1')

function Assert-Group ($Pass, $Message) {
	if ( -not $Pass ) { throw "Workspace regression. $Message" }
}

function Assert-GroupError ($Action, $Expected) {
	try { & $Action } catch {
		if ( $_.Exception.Message -like "*$Expected*" ) { return }
		throw
	}
	throw "Expected workspace error containing '$Expected'."
}

$parent  = & "$PSScriptRoot\Get-FixtureRoot.ps1"
$fixture = [IO.Directory]::CreateDirectory((Join-Path $parent ('workspace-' + [guid]::NewGuid().ToString('N'))))
$path = Join-Path $fixture.FullName 'settings.psd1'
$base = Join-Path $fixture.FullName 'Projects'
$other = Join-Path $fixture.FullName 'Other'
$leaf = "Client & Team's " + [char]0x03a9
$directories = @( (Join-Path $base $leaf), (Join-Path $other $leaf), (Join-Path $base 'Library') )

try {
	foreach ( $directory in $directories ) { [void][IO.Directory]::CreateDirectory($directory) }
	$cfg = @{
		Folders = @(
			@{ Windows = $base; Mount = '/work/web'; Access = 'read-only' }
			@{ Windows = $other; Mount = '/work/other'; Access = 'read-write' }
		)
		InboxWindows = 'C:\Example\Inbox'
		InboxMount = '/inbox'
		HiddenGlobs = @('*.key')
		EditorWorkspaces = @{ vscode = '/work/web' }
	}
	$policy = Get-AgentsPolicyHash $cfg
	Assert-Group (-not (Get-AgentsActiveWorkspace $cfg)) 'Old settings selected a new workspace.'
	$folders = @(foreach ( $directory in $directories ) { New-AgentsWorkspaceFolder $cfg $directory })
	$group = New-AgentsNamedWorkspace $cfg 'Web & Docs' $folders
	$cfg.NamedWorkspaces = @($group)
	$cfg.ActiveWorkspace = $group.Name
	Save-SandboxConfig $cfg $path
	$saved = Import-PowerShellDataFile -LiteralPath $path
	$loaded = Get-AgentsActiveWorkspace $saved
	$plan = Get-AgentsWorkspacePlan $saved $loaded -CheckLocation
	Assert-Group ((Get-AgentsPermissionMode $saved) -ceq 'Inherit' -and -not $loaded.Contains('PermissionMode') -and
		-not $plan.permissions.Count) 'A new workspace stored a policy override or implied an extra grant.'
	$old = $loaded.Clone()
	$special = @{ Folders = @(@{ Windows = 'D:\Apps\.cursor' }, @{ Windows = 'D:\Apps\.cursor-2' }) }
	$aliases = @(Get-AgentsWorkspaceMembers $special)
	Assert-Group (($aliases.Name -join '|') -ceq '.cursor-2|.cursor-2-2') 'A link could be mistaken for an app settings directory.'
	Assert-Group ((Get-AgentsWorkspaceMembers $special -OriginalNames)[0].Name -ceq '.cursor') 'Legacy identity recovery lost an original name.'
	$old.CodexNetwork = $true
	$old.CodexWrite = $true
	$old.PermissionMode = 'Custom'
	$old.AgentNetwork = $true
	$prior = New-AgentsNamedWorkspace $cfg $old.Name $old.Folders -Original $old
	Assert-Group ((Get-AgentsWorkspaceRevision $prior) -ceq (Get-AgentsWorkspaceRevision $loaded) -and
		-not (Get-AgentsWorkspacePlan $cfg $old).permissions.Count) 'A legacy setting persisted or granted access to other workspaces.'
	Assert-Group (-not $plan.folders[0].writable -and $plan.folders[1].writable -and -not $plan.folders[2].writable) 'The plan lost individual share permissions.'
	Assert-Group ($plan.key -cmatch '^Web-Docs-[a-f0-9]{16}$' -and $plan.key -ceq (Get-AgentsWorkspaceKey $group)) 'Workspace key changed on reload.'
	Assert-Group ($plan.folders.Count -eq 3 -and $plan.folders[0].name -ceq $leaf -and
		$plan.folders[1].name -ceq "$leaf-2" -and $plan.folders[1].path -ceq "/work/other/$leaf") 'Duplicate leaf names or Unicode paths did not survive.'
	Assert-Group ((Get-AgentsPolicyHash $saved) -ceq $policy -and (Get-AgentsRemoteWorkspace $saved 'vscode') -ceq '/work/web') 'A workspace changed access or editor defaults.'
	Assert-Group (-not (Test-Path -LiteralPath (Join-Path $fixture.FullName 'queued-folder-policy.sha256'))) 'Editing a workspace requested a mount change.'
	$one = New-AgentsNamedWorkspace $cfg 'Web & Docs' @($folders[0]) -Original $loaded
	$single = Get-AgentsWorkspacePlan $cfg $one
	Assert-Group (($single.writeRoots -join '|') -ceq '/work/other' -and
		($plan.writeRoots -join '|') -ceq '/work/other' -and -not $single.folders[0].writable) 'Membership changed the shared write roots.'
	$unsafe = @{ Folders = @(@{ Mount = '/work/../outside'; Access = 'read-write' }) }
	Assert-GroupError { Get-AgentsWriteRoots $unsafe } 'WSL path'
	Assert-Group ($single.key -ceq $plan.key -and $single.original -ceq $plan.original -and
		$single.folders.Count -eq 1) 'Editing the group lost its original identity.'
	Assert-Group ((Get-AgentsWorkspaceRevision $loaded) -ceq (Get-AgentsWorkspaceRevision $group) -and
		(Get-AgentsWorkspaceRevision $one) -cne (Get-AgentsWorkspaceRevision $loaded)) 'The launch revision did not track membership across a reload.'
	$recreated = New-AgentsNamedWorkspace $cfg 'Web & Docs' $folders
	Assert-Group ($recreated.Key -cne $plan.key) 'A new group reused a deleted workspace.'

	# Snapshot of a definition and its on-disk identity from the first workspace build.
	$legacy = @{ Name = 'Demo'; Folders = @(@{ Windows = 'C:\Example\Demo'; Mount = '/work/project/Demo'; VolumeRoot = '' }) }
	$upgraded = New-AgentsNamedWorkspace $cfg 'Renamed' $folders -Original $legacy
	Assert-Group ($upgraded.Key -ceq 'Demo-29d200f5031aab3d' -and
		$upgraded.OriginalDigest -ceq '04246fbdc2f638c5459cd6c99a751d68c4b11d4ca1ac1d1ff1fa211102311852') 'The first edit lost an existing workspace path.'
	$again = New-AgentsNamedWorkspace $cfg 'Renamed' @($folders[1], $folders[0], $folders[2]) -Original $upgraded
	Assert-Group ($again.Key -ceq $upgraded.Key -and $again.OriginalDigest -ceq $upgraded.OriginalDigest -and
		(Get-AgentsWorkspaceRevision $again) -cne (Get-AgentsWorkspaceRevision $upgraded)) 'Reordering failed to keep the original workspace.'
	$again.Key = '../' + $upgraded.Key
	Assert-GroupError { New-AgentsNamedWorkspace $cfg 'Renamed' $folders -Original $again } 'identity'
	$again.Key = $upgraded.Key
	$again.Remove('OriginalDigest')
	Assert-GroupError { New-AgentsNamedWorkspace $cfg 'Renamed' $folders -Original $again } 'identity'
	Assert-Group ((New-AgentsWorkspaceFolder $cfg $base).Mount -ceq '/work/web') 'An exact approved root was refused.'
	Assert-GroupError { New-AgentsWorkspaceFolder $cfg ($base + '-other') } 'Folder access'
	Assert-GroupError { New-AgentsWorkspaceFolder $cfg ($base + '\..\Other') } 'ambiguous'
	Assert-GroupError { New-AgentsWorkspaceFolder $cfg ($base + '\missing') } 'unavailable'
	Assert-GroupError { New-AgentsNamedWorkspace $cfg 'Empty' @() } 'at least one'
	Assert-GroupError { New-AgentsNamedWorkspace $cfg 'App defaults' $folders } 'other than App defaults'
	Assert-GroupError { New-AgentsNamedWorkspace $cfg 'one/two' $folders } 'slashes'
	Assert-GroupError { New-AgentsNamedWorkspace $cfg 'Test' @($folders[0], $folders[0]) } 'already includes'
	$saved.Folders[1].VolumeRoot = 'unbound'
	Assert-GroupError { Get-AgentsWorkspacePlan $saved $loaded } 'changed'
	$saved.Folders = @($cfg.Folders[0])
	Assert-GroupError { Get-AgentsWorkspacePlan $saved $loaded } 'Folder access'
	$saved.ActiveWorkspace = 'Missing'
	Assert-GroupError { Get-AgentsActiveWorkspace $saved } 'existing workspace'

	# Save through the Home handler using a real settings file and an inert queue.
	$script:configPath = $path
	$script:settingsRevision = Get-AgentsConfigRevision $path
	$script:syncRequests = @()
	function Read-UiConfig {
		$current = Import-PowerShellDataFile -LiteralPath $script:configPath
		Add-Member -InputObject $current -NotePropertyName AgentsUiRevision -NotePropertyValue (Get-AgentsConfigRevision $script:configPath)
		return $current
	}
	function Request-UiWorkspaceSync ($Updates) { $script:syncRequests += $Updates }
	$script:config = Read-UiConfig
	$parallel = Read-UiConfig
	$parallel.ShowMissingApps = $true
	$parallel.NamedWorkspaces[0] = $old
	$parallel.NamedWorkspaces += New-AgentsNamedWorkspace $cfg 'Second' @($folders[1])
	$parallel.ActiveWorkspace = 'Second'
	Save-SandboxConfig $parallel $path
	$before = $script:config
	$network = Set-UiAgentPermissions $before Application $true
	$stored = Read-UiConfig
	Assert-Group ($network.AgentNetwork -and $network.AgentPermissionMode -ceq 'Application' -and
		$stored.ShowMissingApps -and $stored.NamedWorkspaces.Count -eq 2 -and $stored.ActiveWorkspace -ceq 'Second' -and
		$script:syncRequests.Count -eq 3 -and $script:syncRequests[0].Key -ceq '') 'The app-wide preference lost concurrent edits or skipped the default folder or a group.'
	foreach ( $entry in $stored.NamedWorkspaces ) {
		Assert-Group (-not $entry.Contains('AgentNetwork') -and -not $entry.Contains('PermissionMode') -and
			-not $entry.Contains('CodexNetwork') -and -not $entry.Contains('CodexWrite')) 'A retired override survived a settings change.'
		$view = Get-AgentsWorkspacePlan $stored $entry
		$grants = $view.permissions
		Assert-Group ($grants.Count -eq 3 -and $grants.codex.network -and $grants.grok.network -and $grants['grok-build'].network -and
			-not $grants.codex.Contains('paths')) 'A network preference changed folder access or missed a workspace.'
	}
	Assert-Group ((Get-AgentsWorkspaceRevision (Get-AgentsRequestedWorkspace $stored $loaded.Key -SyncOnly)) -ceq
		(Get-AgentsWorkspaceRevision $loaded)) 'Network preferences changed the workspace identity.'
	Assert-GroupError { Set-UiAgentPermissions $before Inherit $false } 'Permissions changed'
	Assert-Group ($script:syncRequests.Count -eq 3) 'A stale update reached the workspace queue.'

	$script:syncRequests = @()
	$script:permissionSyncStamp = $null
	$script:homeReady = $true
	$script:mountBusy = $true
	$script:mountChangeQueued = $false
	$script:workspacePowerJob = $script:wslShutdownJob = $null
	$script:mountState = @{ Status = 'Verified' }
	$script:protectionState = 'Idle'
	$script:receiptStamp = 'initial'
	$script:pendingFolderMounts = @()
	Update-UiPermissionSync
	Assert-Group (-not $script:syncRequests.Count) 'A permission refresh ran during a folder transaction.'
	$script:mountBusy = $false
	Update-UiPermissionSync
	Update-UiPermissionSync
	Assert-Group ($script:syncRequests.Count -eq 3 -and $script:syncRequests[0].Key -ceq '' -and
		$script:syncRequests[1].Key -ceq $loaded.Key) 'A verified startup did not refresh the default folder and all groups exactly once.'
	$script:syncRequests = @()
	$script:receiptStamp = 'changed'
	$script:mountState.Status = 'Pending'
	Update-UiPermissionSync
	Assert-Group (-not $script:syncRequests.Count) 'A pending change reached the permission queue.'
	$script:mountState.Status = 'Verified'
	$script:pendingFolderMounts = @('/work/web')
	Update-UiPermissionSync
	Assert-Group ($script:syncRequests.Count -eq 2 -and $script:syncRequests[1].Name -ceq 'Second') 'An offline member blocked unrelated clients or queued an unavailable group.'
	$script:syncRequests = @()
	$script:pendingFolderMounts = @()
	Update-UiPermissionSync
	Update-UiPermissionSync
	Assert-Group ($script:syncRequests.Count -eq 3) 'A returning share did not update all groups exactly once.'

	# Drain the real queue with inert processes. An automatic refresh must
	# update the keyless SSH project without opening an editor or stealing the footer.
	& {
		. (Join-Path $app 'AgentsWSL.AppLauncher.ps1')
		$script:actionText = 'Existing status'
		$script:syncKeys = @()
		$script:syncReply = 'Deferred'
		function Set-UiStatus ($Text) { $script:actionText = $Text }
		function Start-UiEditorWorker ($App, $PolicyHash, $WorkspaceKey, $WorkspaceRevision) {
			Assert-Group ($App -ceq 'sync' -and $PolicyHash -ceq $policy -and
				[bool]$WorkspaceKey -eq [bool]$WorkspaceRevision) 'Permission sync launched a client or lost its policy.'
			$script:syncKeys += [string]$WorkspaceKey
			$process = [pscustomobject]@{ HasExited = $true; ExitCode = 0 }
			$process | Add-Member ScriptMethod Dispose {}
			return @{
				Process = $process
				Errors  = [Threading.Tasks.Task]::FromResult('')
				Output  = [Threading.Tasks.Task]::FromResult($script:syncReply)
			}
		}
		Request-UiPermissionSync $script:config -Automatic
		Update-UiWorkspaceSync
		Update-UiWorkspaceSync
		Assert-Group ($script:syncKeys.Count -eq 1 -and $script:syncKeys[0] -ceq '' -and
			-not $script:workspaceSyncPending.Count -and $script:actionText -ceq 'Existing status') 'An offline refresh woke other clients or replaced the current status.'

		$script:syncReply = ''
		$script:syncKeys = @()
		Request-UiPermissionSync $script:config -Automatic
		Request-UiPermissionSync $script:config -Automatic
		foreach ( $step in 1..4 ) { Update-UiWorkspaceSync }
		Assert-Group ($script:syncKeys.Count -eq 3 -and $script:syncKeys[0] -ceq '' -and
			$script:syncKeys[1] -ceq $loaded.Key -and -not $script:workspaceSyncJob -and
			$script:actionText -ceq 'Existing status') 'Repeated changes skipped the default folder, duplicated work or replaced the current status.'
	}

	$stored.Folders[1].Access = 'read-only'
	Assert-Group (-not (Get-AgentsWorkspacePlan $stored $stored.NamedWorkspaces[1]).folders[0].writable) 'A downgrade left stale write access.'
	$stored.AgentNetwork = 'true'
	Assert-Group (-not (Get-AgentsClientPreferences $stored).Count) 'Malformed network settings granted access.'

	$legacy = @{ AgentPermissionMode = 'Custom'; AgentNetwork = $true }
	Assert-Group ((Get-AgentsPermissionRevision $legacy) -ceq (Get-AgentsPermissionRevision $network) -and
		(Get-AgentsClientPreferences $legacy -ReadPreferences).Count -eq 3) 'A saved network request lost its Linux settings or grants.'
	$legacy.AgentNetwork = $false
	Assert-Group ((Get-AgentsPermissionMode $legacy) -ceq 'Application' -and
		-not (Get-AgentsClientPreferences $legacy -ReadPreferences).Count) 'An old unchecked option enabled network access.'
	foreach ( $invalid in @(@{ AgentNetwork = $true }, @{ AgentPermissionMode = 'Unknown'; AgentNetwork = $true }) ) {
		Assert-Group (-not (Test-AgentsNetworkOverride $invalid)) 'An orphaned network preference enabled the override.'
	}

	$inherited = Set-UiAgentPermissions $network Inherit $true
	Assert-Group ((Get-AgentsPermissionRevision $inherited) -ceq 'Inherit/True') 'Changing source cleared the network override.'
	Assert-GroupError { Set-UiAgentPermissions $network Application $false } 'Permissions changed'
	$off = Set-UiAgentPermissions $inherited Application $false
	Assert-Group (-not $off.AgentNetwork -and -not (Get-AgentsClientPreferences $off -ReadPreferences).Count -and
		(Get-AgentsPolicyHash $off) -ceq $policy) 'Application mode retained network preferences or changed the mount policy.'
	foreach ( $client in 'codex', 'grok', 'agy', 'claude' ) {
		foreach ( $prefix in 'agentswsl-launch ', 'agentswsl-launch /usr/bin/env --chdir "/work/Project & Tools" ' ) {
			$plain = $prefix.TrimEnd() + (Get-AgentsGuestAppArguments $client)
			$start = @{ Arguments = $plain }
			Set-AgentsDirectTerminalPreferences @{ Folders = @(); AgentPermissionMode = 'Application' } $start $client
			Assert-Group ($start.Arguments -ceq $plain) 'An empty policy rewrote a direct launch.'

			foreach ( $mode in $off, $network ) {
				$start = @{ Arguments = $plain }
				Set-AgentsDirectTerminalPreferences $mode $start $client
				Assert-Group ($start.Arguments.StartsWith($prefix) -and $start.Arguments.Contains('/usr/bin/python3 -I -B -c ') -and
					$start.Arguments.Length -lt 32000 -and $start.Arguments -cmatch ' --terminal ([a-zA-Z0-9+/=]+)$') 'Direct terminal lost its directory or interactive arguments.'
				$profile = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json
				Assert-Group ($profile.client -ceq $client -and ($profile.writeRoots -join '|') -ceq '/work/other') 'Incorrect direct terminal write roots.'
				$keys = @($profile.permissions.PSObject.Properties | ForEach-Object Name)
				if ( $mode.AgentNetwork -and $client -cin 'codex', 'grok' ) {
					Assert-Group ($keys.Count -eq 1 -and $keys[0] -ceq $client -and $profile.permissions.$client.network) 'Network settings changed the write grants.'
				} else {
					Assert-Group (-not $keys.Count) 'Unrelated settings passed to a terminal.'
				}
				if ( $client -ceq 'claude' ) {
					Assert-Group ($start.Arguments.Contains('HOME}/.local/bin:')) 'Claude lost its Linux executable search path.'
				}
			}
		}
	}
	Assert-GroupError { Set-AgentsDirectTerminalPreferences $network @{ Arguments = 'launch grok' } codex } 'Unexpected terminal'
	$parallel = Read-UiConfig
	$parallel.ActiveWorkspace = ''
	$parallel.NamedWorkspaces = @()
	Save-SandboxConfig $parallel $path
	$count = $script:syncRequests.Count
	$empty = Set-UiAgentPermissions $off Inherit $false
	Assert-Group ((Get-AgentsPermissionMode $empty) -ceq 'Inherit' -and -not $empty.NamedWorkspaces.Count -and
		$script:syncRequests.Count -eq ($count + 1) -and $script:syncRequests[-1].Key -ceq '') 'Changing preferences skipped the default folder or lost the mode.'

	$registration = [guid]::NewGuid()
	function Get-AgentsOwner { return @{ Id = $registration } }
	function Start-AgentsWslTerminal ($Arguments, [switch]$PreferTerminal, $AddingPolicyHash) {
		Assert-Group ($PreferTerminal -and $AddingPolicyHash -ceq $policy) 'A CLI launch skipped the final policy check.'
		return $Arguments
	}
	$target = '/home/agent/Workspaces/' + $plan.key
	foreach ( $command in 'shell', 'codex', 'claude', 'grok', 'agy', 'grok-build', 'antigravity' ) {
		$line = Start-AgentsWorkspaceTerminal $cfg $target $command $policy
		Assert-Group ($line.Contains($registration.ToString('B')) -and $line.Contains(' -u agent ') -and
			$line.Contains('agentswsl-launch /usr/bin/env --chdir "' + $target + '" ') -and -not $line.Contains($leaf)) 'A guest command used a raw name, the wrong registration or the wrong folder.'
		if ( $command -eq 'shell' ) { Assert-Group ($line.EndsWith(' /bin/bash -l')) 'Shell omitted the interactive login shell.' }
	}
	Assert-GroupError { Start-AgentsWorkspaceTerminal $cfg ($target + '"') 'shell' $policy } 'Invalid workspace'
	Assert-GroupError { Start-AgentsWorkspaceTerminal $cfg $target 'other' $policy } 'Unknown sandbox app'
	foreach ( $client in 'agy', 'grok' ) {
		$line = Start-AgentsWorkspaceTerminal $cfg $target $client $policy 'dGVzdA=='
		Assert-Group ($line.Contains('os.execvp') -and $line.EndsWith(" $client dGVzdA==")) 'Directory arguments were lost or parsed by a shell.'
		Assert-GroupError { Start-AgentsWorkspaceTerminal $cfg $target $client $policy 'text" -x' } 'linked folders'
	}
	Assert-Group ((Start-AgentsWorkspaceTerminal $cfg $target 'grok' $policy 'profile').EndsWith(' grok --sandbox agentsubsystem')) 'Missing Grok profile.'
	'PASS  Workspace persistence, member identity, duplicate names, isolated settings and guarded terminal arguments.'
} finally {
	[IO.File]::Delete($path)
	foreach ( $directory in $directories + @($base, $other, $fixture.FullName) ) {
		if ( [IO.Directory]::Exists($directory) ) { [IO.Directory]::Delete($directory) }
	}
}
