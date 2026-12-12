# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# A workspace is a view of already shared folders. It never requests mounts.
function Resolve-AgentsWorkspaceFolder ($Config, [string] $WindowsPath, [switch] $CheckLocation) {

	$selected = Get-FullPathSafe $WindowsPath
	$source   = ''
	$share    = $null

	foreach ( $entry in $Config.Folders ) {
		$base = Get-FullPathSafe $entry.Windows

		if ( $base.Length -gt $source.Length -and (Test-PathUnder $selected $base) ) {
			$source = $base
			$share  = $entry
		}
	}
	if ( -not $share ) {
		throw "Add the parent of '$selected' in Folder access first, or choose a shared folder."
	}
	if ( -not (Test-AgentsLinuxPath $share.Mount) ) {
		throw 'Review the WSL path in Folder access.'
	}

	if ( $CheckLocation ) {
		if ( -not (Test-AgentsVolumeMatch $share) ) {
			throw "Reconnect the original drive for '$source' and try again."
		}
		$reason = Get-RefusedReason $selected $Config['VhdxDirectory']

		if ( $reason ) { throw $reason }
		if ( -not [IO.Directory]::Exists($selected) ) {
			throw "The folder '$selected' is unavailable. Reconnect its drive or edit the workspace."
		}
	}

	$relative = $selected.Substring($source.Length).TrimStart('\').Replace('\', '/')
	$mount    = Get-AgentsWorkspacePath ($share.Mount + '/' + $relative)

	return @{
		Root   = $share.Mount
		Folder = @{ Windows = $selected; Mount = $mount; VolumeRoot = Get-ToolField $share 'VolumeRoot' }
	}
}

function New-AgentsWorkspaceFolder ($Config, [string] $WindowsPath) {
	return (Resolve-AgentsWorkspaceFolder $Config $WindowsPath -CheckLocation).Folder
}

function ConvertTo-AgentsWorkspaceDefinition ([string] $Name, $Folders) {

	$Name = $Name.Trim()
	if ( -not $Name -or $Name.Length -gt 64 -or $Name -match '[\\/\x00-\x1f\x7f]' ) {
		throw 'Use a workspace name of up to 64 characters without slashes or control characters.'
	}
	if ( $Name -eq 'App defaults' ) { throw 'Choose a name other than App defaults.' }
	if ( -not $Folders ) { throw 'Add at least one folder to this workspace.' }

	$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
	$members = foreach ( $item in $Folders ) {
		$windows = Get-FullPathSafe (Get-ToolField $item 'Windows')
		$mount   = Get-AgentsWorkspacePath (Get-ToolField $item 'Mount')

		if ( -not $seen.Add($windows) ) { throw "The workspace already includes '$windows'." }
		@{ Windows = $windows; Mount = $mount; VolumeRoot = Get-ToolField $item 'VolumeRoot' }
	}
	return @{ Name = $Name; Folders = @($members) }
}

function Get-AgentsWorkspaceDigest ([string] $Text) {
	$hash = [Security.Cryptography.SHA256]::Create()
	try {
		$bytes = [Text.Encoding]::UTF8.GetBytes($Text)
		return [BitConverter]::ToString($hash.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
	} finally {
		$hash.Dispose()
	}
}

function Get-AgentsWorkspaceRevision ($Workspace) {
	if ( -not $Workspace ) { return '' }
	return Get-AgentsWorkspaceDigest (ConvertTo-AgentsDataLiteral $Workspace)
}

function Get-AgentsWorkspaceMembers ($Workspace) {
	$names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

	foreach ( $item in $Workspace.Folders ) {
		$leaf = [IO.Path]::GetFileName($item.Windows)
		if ( -not $leaf ) { $leaf = $item.Mount.Split('/')[-1] }
		$name  = $leaf
		$index = 2
		while ( -not $names.Add($name) ) {
			$name = "$leaf-$index"
			$index++
		}
		@{ Name = $name; Folder = $item }
	}
}

function New-AgentsNamedWorkspace ($Config, [string] $Name, $Folders, $Original) {

	$entry = ConvertTo-AgentsWorkspaceDefinition $Name $Folders
	if ( $Original -and ($Original.Contains('Key') -or $Original.Contains('OriginalDigest')) ) {
		$key    = [string]$Original['Key']
		$digest = [string]$Original['OriginalDigest']
		if ( $key -cnotmatch '\A[A-Za-z0-9_-]{1,48}-[a-f0-9]{16}\z' -or $digest -cnotmatch '\A[a-f0-9]{64}\z' ) {
			throw 'Invalid saved workspace identity. Review the workspace settings.'
		}
	} else {
		# Older builds derived both the file and directory names from the original
		# definition. Recover that exact path before the first edit, even offline.
		$first = $entry
		if ( $Original ) {
			$first = ConvertTo-AgentsWorkspaceDefinition $Original.Name $Original.Folders
			$suffix = (Get-AgentsWorkspaceRevision $first).Substring(0, 16)
		} else {
			# A newly created group must never take over a deleted group's files.
			$suffix = [guid]::NewGuid().ToString('N').Substring(16)
		}
		$slug = ($first.Name -creplace '[^A-Za-z0-9_-]+', '-').Trim('-_')
		if ( -not $slug ) { $slug = 'Workspace' }
		$key = $slug.Substring(0, [Math]::Min(48, $slug.Length)) + '-' + $suffix

		# The Linux helper can recognize an unmarked, pre-upgrade workspace by
		# its ordered list of link names and destinations, even after several edits.
		$rows = foreach ( $member in Get-AgentsWorkspaceMembers $first ) {
			$member.Name + [char]9 + $member.Folder.Mount + [char]10
		}
		$digest = Get-AgentsWorkspaceDigest ($rows -join '')
	}
	$entry.Key            = $key
	$entry.OriginalDigest = $digest
	return $entry
}

function Get-AgentsActiveWorkspace ($Config) {

	$name = [string]$Config['ActiveWorkspace']
	if ( -not $name ) { return }
	$found = @($Config['NamedWorkspaces'] | Where-Object { $_ -and $_.Name -eq $name })
	if ( $found.Count -ne 1 ) {
		throw 'Select an existing workspace or App defaults on Home.'
	}
	return New-AgentsNamedWorkspace $Config $found[0].Name $found[0].Folders -Original $found[0]
}

function Get-AgentsWorkspaceKey ($Workspace) {

	if ( -not $Workspace ) { return '' }
	return $Workspace.Key
}

function Get-AgentsWorkspacePlan ($Config, $Workspace, [switch] $CheckLocation) {

	$folders = foreach ( $member in Get-AgentsWorkspaceMembers $Workspace ) {
		$item  = $member.Folder
		$match = Resolve-AgentsWorkspaceFolder $Config $item.Windows -CheckLocation:$CheckLocation
		if ( $match.Folder.Mount -cne $item.Mount -or $match.Folder.VolumeRoot -cne $item.VolumeRoot ) {
			throw "The share for '$($item.Windows)' changed. Remove and add this folder again in Workspaces."
		}

		[ordered]@{ root = $match.Root; path = $item.Mount; name = $member.Name }
	}
	return [ordered]@{ key = $Workspace.Key; original = $Workspace.OriginalDigest; folders = @($folders) }
}

function Get-AgentsRequestedWorkspace ($Config, [string] $WorkspaceKey, [switch] $SyncOnly) {

	if ( -not $SyncOnly ) { return Get-AgentsActiveWorkspace $Config }

	# Save can edit several groups. A client may still have any of them open,
	# even after Home switches to a different group or back to app defaults.
	$matchesByKey = @($Config['NamedWorkspaces'] | Where-Object { $_ -and $_['Key'] -ceq $WorkspaceKey })
	if ( $matchesByKey.Count -ne 1 ) { return }
	$entry = $matchesByKey[0]
	return New-AgentsNamedWorkspace $Config $entry.Name $entry.Folders -Original $entry
}

function Initialize-AgentsNamedWorkspace {
	param($Config, [string] $WorkspaceKey, [string] $WorkspaceRevision, [string] $PolicyHash, [switch] $OpenAnyway, [switch] $SyncOnly)

	$workspace = Get-AgentsRequestedWorkspace $Config $WorkspaceKey -SyncOnly:$SyncOnly
	$changed   = 'The workspace or folder access changed. Check the selection on Home and try again.'
	if ( -not $workspace -or $workspace.Key -cne $WorkspaceKey -or
		(Get-AgentsWorkspaceRevision $workspace) -cne $WorkspaceRevision ) { throw $changed }
	$plan  = Get-AgentsWorkspacePlan $Config $workspace -CheckLocation
	$owner = Get-AgentsOwner $Config
	$wsl   = Join-Path ([Environment]::SystemDirectory) 'wsl.exe'
	$file  = Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\workspace.py'
	$code  = [Convert]::ToBase64String([IO.File]::ReadAllBytes($file))
	$argsText = '--distribution-id {0:B} -u agent --cd /home/agent --exec /usr/local/bin/agentswsl-launch ' -f ([guid]$owner.Id)
	$argsText += '/usr/bin/python3 -I -B -c "import base64;exec(base64.b64decode(''' + $code + '''))"'
	[void](Invoke-AgentsSshTool $wsl $argsText ($plan | ConvertTo-Json -Compress -Depth 5) 120)

	# Preparation can span a drive change, policy edit or a second choice on Home.
	$latest = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	if ( (Get-AgentsPolicyHash $latest) -cne $PolicyHash -or
		(Get-AgentsWorkspaceRevision (Get-AgentsRequestedWorkspace $latest $WorkspaceKey -SyncOnly:$SyncOnly)) -cne $WorkspaceRevision -or
		(Get-AgentsOwner $latest).Id -ne $owner.Id ) { throw $changed }

	if ( -not (Test-AgentsLaunchPolicy $latest) ) {
		if ( -not $OpenAnyway ) { throw $changed }
		$effective = Get-AgentsAddingLaunchConfig $latest
		if ( -not $effective ) { throw $changed }
		[void](Get-AgentsWorkspacePlan $effective $workspace)
	}
	return "/home/agent/Workspaces/$WorkspaceKey"
}

function Start-AgentsWorkspaceTerminal ($Config, [string] $Folder, [string] $Command, [string] $PolicyHash) {

	if ( $Folder -cnotmatch '\A/home/agent/Workspaces/[a-zA-Z0-9_-]{1,48}-[a-f0-9]{16}\z' ) {
		throw 'Invalid workspace directory.'
	}
	$owner = Get-AgentsOwner $Config
	$arguments = '--distribution-id {0:B} -u agent --cd / --exec /usr/local/bin/agentswsl-launch /usr/bin/env --chdir "{1}"' -f ([guid]$owner.Id), $Folder
	$arguments += if ( $Command -ceq 'shell' ) { ' /bin/bash -l' } else { Get-AgentsGuestAppArguments $Command }
	if ( $Command -cin 'grok-build', 'antigravity' ) { $arguments += ' .' }
	Start-AgentsWslTerminal $arguments -PreferTerminal -AddingPolicyHash $PolicyHash
}
