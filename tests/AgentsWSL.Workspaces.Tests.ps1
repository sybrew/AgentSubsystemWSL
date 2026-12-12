# Saved project groups and command construction. No distro or app is started.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$app = Join-Path $PSScriptRoot '..\app'
. (Join-Path $app 'AgentsWSL.Portable.ps1')
. (Join-Path $app 'AgentsWSL.Workspaces.ps1')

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

$fixture = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ('workspace-' + [guid]::NewGuid().ToString('N'))))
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
	Assert-Group ($plan.key -cmatch '^Web-Docs-[a-f0-9]{16}$' -and $plan.key -ceq (Get-AgentsWorkspaceKey $group)) 'Workspace key changed on reload.'
	Assert-Group ($plan.folders.Count -eq 3 -and $plan.folders[0].name -ceq $leaf -and
		$plan.folders[1].name -ceq "$leaf-2" -and $plan.folders[1].path -ceq "/work/other/$leaf") 'Duplicate leaf names or Unicode paths did not survive.'
	Assert-Group ((Get-AgentsPolicyHash $saved) -ceq $policy -and (Get-AgentsRemoteWorkspace $saved 'vscode') -ceq '/work/web') 'A workspace changed access or editor defaults.'
	Assert-Group (-not (Test-Path -LiteralPath (Join-Path $fixture.FullName 'queued-folder-policy.sha256'))) 'Editing a workspace requested a mount change.'
	$one = New-AgentsNamedWorkspace $cfg 'Web & Docs' @($folders[0]) -Original $loaded
	$single = Get-AgentsWorkspacePlan $cfg $one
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
	'PASS  Workspace persistence, member identity, duplicate names, isolated settings and guarded terminal arguments.'
} finally {
	[IO.File]::Delete($path)
	foreach ( $directory in $directories + @($base, $other, $fixture.FullName) ) {
		if ( [IO.Directory]::Exists($directory) ) { [IO.Directory]::Delete($directory) }
	}
}
