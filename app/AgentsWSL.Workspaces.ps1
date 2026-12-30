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
		Root     = $share.Mount
		Writable = (Get-ToolField $share 'Access') -ceq 'read-write'
		Folder   = @{ Windows = $selected; Mount = $mount; VolumeRoot = Get-ToolField $share 'VolumeRoot' }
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

function Get-AgentsWorkspaceMembers ($Workspace, [switch] $OriginalNames) {
	$names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
	if ( -not $OriginalNames ) {
		foreach ( $reserved in '.codex', '.cursor', '.grok', '.claude' ) { [void]$names.Add($reserved) }
	}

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
		$rows = foreach ( $member in Get-AgentsWorkspaceMembers $first -OriginalNames:([bool]$Original) ) {
			$member.Name + [char]9 + $member.Folder.Mount + [char]10
		}
		$digest = Get-AgentsWorkspaceDigest ($rows -join '')
	}
	$entry.Key            = $key
	$entry.OriginalDigest = $digest

	return $entry
}

function Get-AgentsPermissionMode ($Config) {

	if ( -not $Config.Contains('AgentPermissionMode') ) { return 'Inherit' }
	$mode = $Config['AgentPermissionMode']
	if ( $mode -is [string] -and $mode -ceq 'Inherit' ) { return $mode }
	# The former Custom option started with Linux app settings.
	return 'Application'
}

function Test-AgentsNetworkOverride ($Config) {

	$mode = $Config['AgentPermissionMode']
	return $mode -is [string] -and $mode -cin 'Inherit', 'Application', 'Custom' -and
		$Config['AgentNetwork'] -is [bool] -and $Config['AgentNetwork']
}

function Get-AgentsPermissionRevision ($Config) {

	$mode = Get-AgentsPermissionMode $Config
	$allow = Test-AgentsNetworkOverride $Config
	return "$mode/$allow"
}

function Set-AgentsNetworkOverride ($Preferences, [string] $ForApp) {

	foreach ( $client in 'codex', 'grok', 'grok-build' ) {
		if ( $ForApp -cne 'sync' -and $ForApp -cne $client ) { continue }
		if ( -not $Preferences.Contains($client) ) { $Preferences[$client] = @{} }
		$settings = $Preferences[$client]

		# Codex needs a workspace profile to set network access. Never turn
		# a read-only preset into a writable one or replace its reviewer.
		if ( $settings.Contains('preset') ) {
			if ( $settings.preset -cne ':workspace' ) { continue }
			$settings.Remove('preset')
		}
		$settings.network = $true
	}
}

function Get-AgentsClientPreferences ($Config, [switch] $ReadPreferences, [string] $ForApp = 'sync') {

	# Windows preferences never supply writable paths. The guest derives
	# them from Folder access and checks the actual mounts on each launch.
	$preferences = @{}
	if ( $ReadPreferences -and (Get-AgentsPermissionMode $Config) -ceq 'Inherit' ) {
		. (Join-Path $PSScriptRoot 'AgentsWSL.AgentPermissions.ps1')
		$preferences = Get-AgentsWindowsPermissions -ForApp $ForApp
	}

	if ( Test-AgentsNetworkOverride $Config ) {
		Set-AgentsNetworkOverride $preferences $ForApp
	}
	return $preferences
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

function Get-AgentsWriteRoots ($Config) {

	# Launch workers pass the verified configuration, or the previous set
	# during a live addition. Linux also checks the actual mounted shares.
	foreach ( $entry in $Config['Folders'] ) {
		if ( -not $entry -or (Get-ToolField $entry 'Access') -cne 'read-write' ) { continue }
		$root = Get-ToolField $entry 'Mount'
		if ( $root -cnotlike '/work/*' -or -not (Test-AgentsLinuxPath $root) ) {
			throw 'Review the WSL path in Folder access.'
		}
		$root
	}
}

function Get-AgentsWorkspacePlan ($Config, $Workspace, [switch] $CheckLocation, [switch] $ReadPreferences, [string] $ForApp = 'sync') {

	$folders = foreach ( $member in Get-AgentsWorkspaceMembers $Workspace ) {
		$item  = $member.Folder
		$match = Resolve-AgentsWorkspaceFolder $Config $item.Windows -CheckLocation:$CheckLocation
		if ( $match.Folder.Mount -cne $item.Mount -or $match.Folder.VolumeRoot -cne $item.VolumeRoot ) {
			throw "The share for '$($item.Windows)' changed. Remove and add this folder again in Workspaces."
		}

		[ordered]@{ root = $match.Root; path = $item.Mount; name = $member.Name; writable = $match.Writable }
	}
	return [ordered]@{
		key          = $Workspace.Key
		original     = $Workspace.OriginalDigest
		folders      = @($folders)
		writeRoots   = @(Get-AgentsWriteRoots $Config)
		permissions  = Get-AgentsClientPreferences $Config -ReadPreferences:$ReadPreferences -ForApp $ForApp
	}
}

function Get-AgentsRequestedWorkspace ($Config, [string] $WorkspaceKey, [switch] $SyncOnly) {

	if ( -not $SyncOnly ) { return Get-AgentsActiveWorkspace $Config }

	# Save can edit several groups. A client may still have any of them open,
	# even after Home switches to a different group or back to app defaults.
	$matchesByKey = @(foreach ( $item in $Config['NamedWorkspaces'] ) {
		if ( -not $item ) { continue }
		if ( -not $item.Contains('Key') ) {
			$item = New-AgentsNamedWorkspace $Config $item.Name $item.Folders -Original $item
		}
		if ( $item.Key -ceq $WorkspaceKey ) { $item }
	})
	if ( $matchesByKey.Count -ne 1 ) { return }
	$entry = $matchesByKey[0]
	return New-AgentsNamedWorkspace $Config $entry.Name $entry.Folders -Original $entry
}

function Get-AgentsWorkspaceHelper {

	# Keep the WSL command below CreateProcess limits. Project paths and
	# translated preferences travel separately on standard input.
	$file   = Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\workspace.py'
	$source = [IO.File]::ReadAllBytes($file)
	$buffer = [IO.MemoryStream]::new()
	try {
		$gzip = [IO.Compression.GZipStream]::new($buffer, [IO.Compression.CompressionMode]::Compress, $true)
		try {
			$gzip.Write($source, 0, $source.Length)
		} finally {
			$gzip.Dispose()
		}
		$code = [Convert]::ToBase64String($buffer.ToArray())
		return '/usr/bin/python3 -I -B -c "import base64,gzip;exec(gzip.decompress(base64.b64decode(''' + $code + ''')))"'
	} finally {
		$buffer.Dispose()
	}
}

function Invoke-AgentsWorkspaceHelper ($Owner, $Plan) {

	$wsl   = Join-Path ([Environment]::SystemDirectory) 'wsl.exe'
	$argsText = '--distribution-id {0:B} -u agent --cd /home/agent --exec /usr/local/bin/agentswsl-launch ' -f ([guid]$Owner.Id)
	$argsText += Get-AgentsWorkspaceHelper
	return Invoke-AgentsSshTool $wsl $argsText ($Plan | ConvertTo-Json -Compress -Depth 6) 120
}

function Set-AgentsDirectTerminalPreferences ($Config, $StartInfo, [string] $Client) {

	# Direct terminals have no generated project. Pass a single client's
	# preferences as data and leave stdin connected to the interactive shell.
	if ( $Client -cnotin 'codex', 'grok', 'agy', 'claude' ) {
		throw 'Unexpected terminal client.'
	}
	$tail = Get-AgentsGuestAppArguments $Client
	if ( -not $StartInfo.Arguments.EndsWith($tail, [StringComparison]::Ordinal) ) {
		throw 'Unexpected terminal client.'
	}
	$preferences = Get-AgentsClientPreferences $Config -ReadPreferences -ForApp $Client
	$roots = @(Get-AgentsWriteRoots $Config)
	if ( -not ($preferences.Count -or $roots.Count) ) { return }
	$json = @{
		client      = $Client
		permissions = $preferences
		writeRoots  = $roots
	} | ConvertTo-Json -Compress -Depth 5
	$data = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
	$prefix = $StartInfo.Arguments.Substring(0, $StartInfo.Arguments.Length - $tail.Length)
	if ( $Client -ceq 'claude' ) {
		$prefix += ' /usr/bin/env -S "PATH=${HOME}/.local/bin:${PATH}"'
	}
	$arguments = $prefix + ' ' + (Get-AgentsWorkspaceHelper) + ' --terminal ' + $data
	if ( $data.Length -gt 16000 -or $arguments.Length -gt 32000 ) {
		throw 'Too many shared paths for a single terminal command. Open a named workspace instead.'
	}
	$StartInfo.Arguments = $arguments
}

function Initialize-AgentsDefaultEditor {
	param($Config, [string] $App, [string] $PolicyHash, [switch] $OpenAnyway, [string] $RemoteFolder)

	# Only the fixed SSH landing directory is managed. Never write settings
	# into a user-selected project, even when it is on a writable share.
	$owner = Get-AgentsOwner $Config
	$plan = @{
		defaultEditor = $true
		launcher      = if ( $App -ceq 'codex' ) { 'codex-desktop' } else { $App }
		writeRoots    = @(Get-AgentsWriteRoots $Config)
		permissions   = Get-AgentsClientPreferences $Config -ReadPreferences -ForApp $App
	}
	[void](Invoke-AgentsWorkspaceHelper $owner $plan)

	$latest = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	$changed = 'The workspace or folder access changed. Check the selection on Home and try again.'
	if ( (Get-AgentsPolicyHash $latest) -cne $PolicyHash -or
		(Get-AgentsPermissionRevision $latest) -cne (Get-AgentsPermissionRevision $Config) -or
		(Get-AgentsOwner $latest).Id -ne $owner.Id ) { throw $changed }

	if ( $App -ceq 'sync' ) {
		if ( -not (Test-AgentsLaunchPolicy $latest) ) { throw $changed }
		return
	}
	if ( $latest['ActiveWorkspace'] ) { throw $changed }
	$folder = Get-AgentsRemoteWorkspace $latest $App
	if ( -not (Test-AgentsLaunchPolicy $latest) ) {
		if ( -not $OpenAnyway ) { throw $changed }
		$effective = Get-AgentsAddingLaunchConfig $latest
		if ( -not $effective ) { throw $changed }
		$folder = Get-AgentsAddingWorkspace $latest $effective $App
	}
	if ( $App -cne 'vscode' ) { $RemoteFolder = Get-AgentsRemoteWorkspace @{} $App }
	if ( $folder -cne $RemoteFolder ) { throw $changed }
}

function Initialize-AgentsNamedWorkspace {
	param($Config, [string] $WorkspaceKey, [string] $WorkspaceRevision, [string] $PolicyHash,
		[switch] $OpenAnyway, [switch] $SyncOnly, [hashtable] $Launch)

	$workspace = Get-AgentsRequestedWorkspace $Config $WorkspaceKey -SyncOnly:$SyncOnly
	$changed   = 'The workspace or folder access changed. Check the selection on Home and try again.'
	if ( -not $workspace -or $workspace.Key -cne $WorkspaceKey -or
		(Get-AgentsWorkspaceRevision $workspace) -cne $WorkspaceRevision ) { throw $changed }
	$app = if ( $Launch ) { $Launch.App } else { 'sync' }
	if ( $app -ceq 'codex-desktop' ) { $app = 'codex' }
	$plan  = Get-AgentsWorkspacePlan $Config $workspace -CheckLocation -ReadPreferences -ForApp $app
	if ( $Launch ) { $plan.launcher = $Launch.App }
	$owner = Get-AgentsOwner $Config
	$hint = Invoke-AgentsWorkspaceHelper $owner $plan
	if ( $Launch ) { $Launch.Hint = [string] $hint }

	# Preparation can span a drive change, policy edit or a second choice on Home.
	$latest = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	if ( (Get-AgentsPolicyHash $latest) -cne $PolicyHash -or
		(Get-AgentsPermissionRevision $latest) -cne (Get-AgentsPermissionRevision $Config) -or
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

function Start-AgentsWorkspaceTerminal ($Config, [string] $Folder, [string] $Command, [string] $PolicyHash, [string] $Hint) {

	if ( $Folder -cnotmatch '\A/home/agent/Workspaces/[a-zA-Z0-9_-]{1,48}-[a-f0-9]{16}\z' ) {
		throw 'Invalid workspace directory.'
	}
	$owner = Get-AgentsOwner $Config
	$arguments = '--distribution-id {0:B} -u agent --cd / --exec /usr/local/bin/agentswsl-launch /usr/bin/env --chdir "{1}"' -f ([guid]$owner.Id), $Folder
	if ( $Command -ceq 'grok' -and $Hint -ceq 'profile' ) {
		$arguments += ' grok --sandbox agentsubsystem'
	} elseif ( $Command -cin 'agy', 'grok' -and $Hint ) {
		# Decode the guest's data directly into argv. Never interpolate names
		# into a command or let either shell parse directory characters.
		if ( $Hint.Length -gt 10000 -or $Hint -cnotmatch '\A[A-Za-z0-9+/]+={0,2}\z' ) {
			throw 'Could not pass the linked folders to this terminal. Try a smaller workspace.'
		}
		$runner = 'import base64,json,os,sys,zlib; app=sys.argv[1]; ' +
			'paths=json.loads(zlib.decompress(base64.b64decode(sys.argv[2]))); ' +
			'os.execvp(app,[app]+[v for p in paths for v in (''--add-dir'',p)])'
		$arguments += ' /usr/bin/python3 -I -B -c "{0}" {1} {2}' -f $runner, $Command, $Hint
	} else {
		$arguments += if ( $Command -ceq 'shell' ) { ' /bin/bash -l' } else { Get-AgentsGuestAppArguments $Command }
	}
	if ( $Command -cin 'grok-build', 'antigravity' ) { $arguments += ' .' }
	Start-AgentsWslTerminal $arguments -PreferTerminal -AddingPolicyHash $PolicyHash
}
