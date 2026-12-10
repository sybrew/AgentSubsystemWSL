# Windows-only checks. All junctions and data belong to this temporary directory.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.ExplorerLaunch.ps1')

function Assert-Volume ( $Condition, [string] $Message ) {
	if ( -not $Condition ) { throw $Message }
}

function Assert-VolumeFailure ( [scriptblock] $Action, [string] $Message ) {
	try { & $Action } catch { return }
	throw $Message
}

$fixture = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'ass-vol-' + [guid]::NewGuid().ToString('N'))
$state   = [IO.Path]::Combine($fixture, 'state')
$links   = [IO.Path]::Combine($state, 'MountSources')
function Get-AgentsConfigPath { [IO.Path]::Combine($state, 'sandbox.psd1') }

try {
	$original = [IO.Directory]::CreateDirectory((Join-Path $fixture 'original')).FullName
	$other    = [IO.Directory]::CreateDirectory((Join-Path $fixture 'other')).FullName
	$base     = Get-AgentsVolumeRoot $fixture
	Assert-Volume (Test-AgentsVolumeRoot $base) 'Windows did not return a local volume ID.'
	Assert-Volume (-not (Test-AgentsVolumeRoot ($base + '..\'))) 'A traversal was accepted in a volume root.'

	foreach ( $directory in $original, $other ) {
		foreach ( $name in 'Project', 'Inbox' ) {
			$folder = [IO.Directory]::CreateDirectory((Join-Path $directory $name))
			[IO.File]::WriteAllText((Join-Path $folder.FullName 'identity'), [IO.Path]::GetFileName($directory))
		}
	}

	# Model two drive mappings without reserving any global drive letters.
	$drive = if ( $fixture[0] -eq 'R' ) { 'S:\' } else { 'R:\' }
	$first = $base + $original.Substring(3) + '\'
	$next  = $base + $other.Substring(3) + '\'
	$script:currentVolume = $first
	function Get-AgentsVolumeRoot ( $Path ) { return $script:currentVolume }
	function Test-AgentsDriveOffline ( $Path ) { return -not $script:currentVolume }

	$config = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '..\config\sandbox.psd1')
	$config.InboxWindows = $drive + 'Inbox'
	$config.Folders = @(@{ Windows = $drive + 'Project'; Mount = '/work/Project'; Access = 'read-write' })
	$legacy = Get-AgentsPolicyHash $config
	Save-SandboxConfig $config (Get-AgentsConfigPath)
	Initialize-AgentsConfig -UpgradeVolumes
	$config = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	Assert-Volume ($config.InboxVolumeRoot -ceq $first -and $config.Folders[0].VolumeRoot -ceq $first) 'Setup did not bind the inbox and project.'
	Assert-Volume ((Get-AgentsPolicyHash $config) -cne $legacy) 'A legacy verification receipt survived a source change.'
	Initialize-AgentsMountSources $config
	$project = Get-AgentsMountSource $config.Folders[0]
	$inbox   = Get-AgentsMountSource (Get-AgentsInboxEntry $config)
	$fstab   = New-FstabText $config
	Assert-Volume ($fstab.Contains((ConvertTo-FstabPath $project) + ' /work/Project drvfs rw,') -and
		$fstab.Contains((ConvertTo-FstabPath $inbox) + ' ' + $config.InboxMount + ' drvfs ro,') -and
		-not $fstab.Contains($drive)) 'Mount table exposed the drive letter or changed permissions.'

	$script:currentVolume = $next
	Initialize-AgentsConfig -UpgradeVolumes
	$again = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	Initialize-AgentsMountSources $again
	Assert-Volume ((New-FstabText $again) -ceq $fstab) 'Repeated setup silently authorized a replacement drive.'
	Assert-Volume (-not (Test-AgentsVolumeMatch (Get-AgentsInboxEntry $again))) 'The replacement received the approved inbox.'
	Assert-Volume (-not (Test-AgentsVolumeMatch $again.Folders[0])) 'The replacement inherited folder access.'
	Assert-Volume ((Test-SandboxConfig $again -AllowOfflineSavedFolders).Errors.Count -eq 0) 'A missing volume blocked unrelated edits.'
	Assert-Volume ((Test-SandboxConfig $again -AllowOfflineSavedFolders -PickerSelectionCount 1).Errors.Count -gt 0) 'New grants bypassed the volume check.'
	Assert-VolumeFailure { Get-AgentsExplorerWorkspace $again ($drive + 'Project') } 'Explorer opened a replacement drive.'

	foreach ( $source in $project, $inbox ) {
		Assert-Volume ([IO.File]::ReadAllText((Join-Path $source 'identity')) -ceq 'original') 'A mounted path followed a reused drive letter.'
	}

	# An actual dangling junction stays unavailable even if the other drive has an identical tree.
	$away = Join-Path $fixture 'offline'
	[IO.Directory]::Move($original, $away)
	Initialize-AgentsMountSources $again
	Assert-Volume (-not [IO.File]::Exists((Join-Path $project 'identity'))) 'The missing project resolved to the second volume.'
	[IO.Directory]::Move($away, $original)
	$script:currentVolume = $first
	Assert-Volume ((Test-AgentsVolumeMatch $again.Folders[0]) -and [IO.File]::Exists((Join-Path $project 'identity'))) 'The original volume could not return.'

	$again.Folders[0].VolumeRoot = $next
	$again.Folders[0].Access = 'read-only'
	Assert-Volume (-not (Test-AgentsOnlyChangedAccess $config $again)) 'Rebinding was mistaken for a permission-only update.'
	Assert-Volume ((Get-AgentsMountSource $again.Folders[0]) -cne $project) 'A distinct volume reused the old junction.'
	$again.Folders[0].VolumeRoot = 'invalid'
	Assert-VolumeFailure { Initialize-AgentsMountSources $again } 'A malformed identity was accepted.'

	$export = Join-Path $fixture 'portable.json'
	Export-AgentsSettings $export
	Assert-Volume ([IO.File]::ReadAllText($export) -notmatch 'VolumeRoot|Volume\{|MountSources') 'Machine identity appeared in a portable export.'

	$config.Folders[0].Remove('VolumeRoot')
	$config.Remove('InboxVolumeRoot')
	$script:currentVolume = ''
	Initialize-AgentsVolumeBindings $config -Upgrade
	$script:currentVolume = $next
	Initialize-AgentsVolumeBindings $config -Upgrade
	Initialize-AgentsMountSources $config
	Assert-Volume ($config.InboxVolumeRoot -eq 'unbound' -and $config.Folders[0].VolumeRoot -eq 'unbound' -and
		-not [IO.Directory]::Exists((Get-AgentsMountSource $config.Folders[0]))) 'An offline upgrade adopted the next available volume.'

	Remove-AgentsRetiredSources $config
	Assert-Volume (-not [IO.Directory]::Exists($project) -and -not [IO.Directory]::Exists($inbox) -and
		[IO.File]::Exists((Join-Path $original 'Project\identity'))) 'Revocation left a stale junction or removed original data.'
	[AgentsWSL.FolderPath]::EnsureJunction($project, ($next + 'Project'))
	Assert-VolumeFailure { [AgentsWSL.FolderPath]::EnsureJunction($project, ($first + 'Project')) } 'An unexpected junction was reused.'
	Write-Output 'PASS  Volume identity, replacement, recovery, upgrade, inbox and export isolation.'
} finally {
	# Remove junctions without ever recursing through a reparse point.
	if ( [IO.Directory]::Exists($links) ) {
		foreach ( $link in [IO.Directory]::GetDirectories($links) ) {
			[IO.Directory]::Delete($link, $false)
		}
	}
	if ( [IO.Directory]::Exists($fixture) ) { [IO.Directory]::Delete($fixture, $true) }
}
