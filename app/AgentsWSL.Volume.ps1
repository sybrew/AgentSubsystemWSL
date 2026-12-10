# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

function Initialize-AgentsFolderPath {
	if ( -not ('AgentsWSL.FolderPath' -as [type]) ) {
		$source = Join-Path (Split-Path -Parent $PSScriptRoot) 'windows\AgentsWSL.FolderPath.cs'
		Add-Type -Path $source -ErrorAction Stop
	}
}

function Test-AgentsSystemDrive ( [string] $Path ) {
	return $Path.StartsWith([IO.Path]::GetPathRoot([Environment]::SystemDirectory), [StringComparison]::OrdinalIgnoreCase)
}

function Get-AgentsVolumeRoot ( [string] $Path ) {
	Initialize-AgentsFolderPath
	$root = [AgentsWSL.FolderPath]::VolumeRoot([IO.Path]::GetPathRoot($Path))

	if ( -not (Test-AgentsVolumeRoot $root) ) {
		throw 'Choose a local drive with a stable Windows volume ID.'
	}

	return $root
}

function Test-AgentsVolumeRoot ( [string] $Root ) {
	# A substituted drive can include a directory below the volume root.
	return $Root -match '\A\\\\\?\\Volume\{[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\}\\(?:[^\\/:*?"<>|\x00-\x1f]+\\)*\z' -and
		$Root -notmatch '[. ]\\'
}

function Set-AgentsDriveBinding ( $Entry, [switch] $Inbox, [switch] $Upgrade ) {
	$prefix = if ( $Inbox ) { 'Inbox' } else { '' }
	$field  = $prefix + 'VolumeRoot'
	$path   = Get-FullPathSafe $Entry[($prefix + 'Windows')]

	if ( Test-AgentsSystemDrive $path ) {
		$Entry.Remove($field)
		return
	}

	if ( $Upgrade -and (Test-AgentsDriveOffline $path) ) {
		# Never authorize the first disk to appear after an offline upgrade.
		$Entry[$field] = 'unbound'
		return
	}

	try {
		$Entry[$field] = Get-AgentsVolumeRoot $path
	} catch {
		throw 'Windows could not identify this drive. Connect the original local drive and try again.'
	}
}

function Initialize-AgentsVolumeBindings ( $Config, [switch] $Upgrade ) {
	if ( -not $Config['InboxVolumeRoot'] ) { Set-AgentsDriveBinding $Config -Inbox -Upgrade:$Upgrade }

	foreach ( $row in $Config.Folders ) {
		if ( -not $row['VolumeRoot'] ) { Set-AgentsDriveBinding $row -Upgrade:$Upgrade }
	}
}

function Get-AgentsInboxEntry ( $Config ) {
	return @{
		Windows    = $Config.InboxWindows
		VolumeRoot = Get-ToolField $Config 'InboxVolumeRoot'
		Mount      = $Config.InboxMount
		Access     = 'read-only'
	}
}

function Test-AgentsVolumeMatch ( $Entry ) {
	$root = Get-ToolField $Entry 'VolumeRoot'
	if ( -not $root ) { return $true }
	if ( $root -eq 'unbound' ) { return $false }

	try {
		return (Get-AgentsVolumeRoot $Entry.Windows) -eq $root
	} catch {
		return $false
	}
}

function Get-AgentsMountSource ( $Entry, [switch] $Prepare ) {
	$root = Get-ToolField $Entry 'VolumeRoot'
	$path = Get-FullPathSafe $Entry.Windows

	if ( -not $root ) {
		# Reconstruct old tables for verification and rollback only.
		if ( $Prepare -and -not (Test-AgentsSystemDrive $path) ) {
			throw 'Run Setup.cmd with your original drives connected to upgrade folder access.'
		}
		return $path
	}

	if ( $root -ne 'unbound' -and -not (Test-AgentsVolumeRoot $root) ) {
		throw 'The saved drive identity is invalid. Choose the folder again.'
	}

	$target = $root + $path.Substring(3)
	$parent = [IO.Path]::Combine([IO.Path]::GetDirectoryName((Get-AgentsConfigPath)), 'MountSources')
	if ( -not (Test-AgentsSystemDrive $parent) ) {
		throw 'Folder mount sources require a local settings directory on the Windows system drive.'
	}

	$hash = [Security.Cryptography.SHA256]::Create()
	try {
		$key = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($target))).Replace('-', '')
	} finally {
		$hash.Dispose()
	}

	$link = [IO.Path]::Combine($parent, $key)

	if ( $Prepare ) {
		Initialize-AgentsFolderPath
		[void][IO.Directory]::CreateDirectory($parent)
		if ( [AgentsWSL.FolderPath]::Inspect($parent) -ne [AgentsWSL.FolderEntryKind]::Ordinary ) {
			throw 'The mount source directory must be a local directory.'
		}

		if ( $root -eq 'unbound' ) {
			if ( [AgentsWSL.FolderPath]::Inspect($link) -ne [AgentsWSL.FolderEntryKind]::Missing ) {
				throw 'Unexpected mount source for a disconnected drive.'
			}
		} else {
			[AgentsWSL.FolderPath]::EnsureJunction($link, $target)
		}
	}

	return $link
}

function Initialize-AgentsMountSources ( $Config ) {
	foreach ( $entry in @((Get-AgentsInboxEntry $Config)) + @($Config.Folders) ) {
		[void](Get-AgentsMountSource $entry -Prepare)
	}
}

function Remove-AgentsRetiredSources ( $Config ) {
	# Only prune after guest commit. Rollback may still need the old links before then.
	$parent = [IO.Path]::Combine([IO.Path]::GetDirectoryName((Get-AgentsConfigPath)), 'MountSources')
	if ( -not [IO.Directory]::Exists($parent) -or -not (Test-AgentsSystemDrive $parent) ) { return }
	Initialize-AgentsFolderPath
	if ( [AgentsWSL.FolderPath]::Inspect($parent) -ne [AgentsWSL.FolderEntryKind]::Ordinary ) { return }

	$keep = foreach ( $entry in @((Get-AgentsInboxEntry $Config)) + @($Config.Folders) ) {
		Get-AgentsMountSource $entry
	}

	foreach ( $link in [IO.Directory]::GetDirectories($parent) ) {
		if ( [IO.Path]::GetFileName($link) -cnotmatch '^[A-F0-9]{64}$' -or $link -in $keep ) { continue }
		if ( [AgentsWSL.FolderPath]::Inspect($link) -eq [AgentsWSL.FolderEntryKind]::UnsupportedReparsePoint ) {
			[IO.Directory]::Delete($link, $false)
		}
	}
}
