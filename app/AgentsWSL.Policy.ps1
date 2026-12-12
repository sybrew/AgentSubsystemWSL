# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Data-only settings, mount validation and persistence shared by the UI and worker.
. (Join-Path $PSScriptRoot 'AgentsWSL.Volume.ps1')

function Test-AgentsResourceSize ($Value) {
	return ($Value -is [string] -and $Value -match '\A(?:0|[1-9][0-9]*(?:KB|MB|GB|TB))?\z')
}

function Write-AgentsAtomicText {
	param([string] $Path, [string] $Text, [switch] $Bom)

	$parent = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path))
	[void][IO.Directory]::CreateDirectory($parent)
	$temp = Join-Path $parent ('.agentswsl-' + [guid]::NewGuid().ToString('N') + '.tmp')

	try {
		[IO.File]::WriteAllText($temp, $Text, (New-Object Text.UTF8Encoding ([bool]$Bom)))

		if ( [IO.File]::Exists($Path) ) {
			[IO.File]::Replace($temp, $Path, [NullString]::Value)
		} else {
			[IO.File]::Move($temp, $Path)
		}
	} finally {
		if ( [IO.File]::Exists($temp) ) {
			[IO.File]::Delete($temp)
		}
	}
}

function Format-PsLiteral {
	param([string] $Value)
	return "'" + $Value.Replace("'", "''") + "'"
}

function ConvertTo-AgentsDataLiteral {
	param([AllowNull()] $Value, [int] $Level = 0)

	$indent = '    ' * $Level

	if ( $null -eq $Value ) {
		return '$null'
	}

	if ( $Value -is [string] ) {
		return Format-PsLiteral $Value
	}

	if ( $Value -is [bool] ) {
		if ( $Value ) {
			return '$true'
		}
		return '$false'
	}

	if ( $Value -is [int] -or $Value -is [long] ) {
		return $Value.ToString([Globalization.CultureInfo]::InvariantCulture)
	}

	if ( $Value -is [Collections.IDictionary] ) {
		$entries = foreach ( $key in @($Value.Keys | Sort-Object) ) {
			$indent + '    ' + (Format-PsLiteral $key) + ' = ' + (ConvertTo-AgentsDataLiteral $Value[$key] ($Level + 1))
		}

		return "@{`r`n" + ($entries -join "`r`n") + "`r`n" + $indent + '}'
	}

	if ( $Value -is [Collections.IEnumerable] ) {
		$entries = foreach ( $element in $Value ) { $indent + '    ' + (ConvertTo-AgentsDataLiteral $element ($Level + 1)) }

		return "@(`r`n" + ($entries -join "`r`n") + "`r`n" + $indent + ')'
	}

	throw "Unsupported setting type $($Value.GetType().Name)."
}

function Enter-AgentsSettingsLock ([string] $Path) {

	$sha = [Security.Cryptography.SHA256]::Create()

	try {
		$key = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes([IO.Path]::GetFullPath($Path).ToUpperInvariant()))).Replace('-', '')
	} finally {
		$sha.Dispose()
	}
	$guard = New-Object Threading.Mutex($false, ('Local\AgentsWSL-Settings-' + $key))

	try {
		try {
			$locked = $guard.WaitOne(5000)
		} catch [Threading.AbandonedMutexException] {
			$locked = $true
		}

		if ( -not $locked ) {
			throw 'Another process is saving settings. Try again.'
		}

		return $guard
	} catch {
		$guard.Dispose()
		throw
	}
}

function Save-SandboxConfig {
	param($Config, [string] $Path, [AllowEmptyString()][string] $ExpectedHash, [switch] $PassThru,
		  [switch] $QueuePolicy, [switch] $RequestFolderUpdate)

	$guard = Enter-AgentsSettingsLock $Path

	try {
		if ( $PSBoundParameters.ContainsKey('ExpectedHash') -and (Get-AgentsConfigRevision $Path) -ne $ExpectedHash ) {
			throw 'Settings changed in another window. Reload them before saving.'
		}
		if ( $QueuePolicy -or $RequestFolderUpdate ) {
			$queue    = Join-Path ([IO.Path]::GetDirectoryName($Path)) 'queued-folder-policy.sha256'
			$previous = Import-PowerShellDataFile -LiteralPath $Path
			$old      = Get-AgentsPolicyHash $previous
			$next     = Get-AgentsPolicyHash $Config
			$approved = Test-AgentsQueuedPolicy $queue $old

			if ( $QueuePolicy -and -not $approved ) {
				throw 'The queued folder settings changed. Open the folder menu again.'
			}
			if ( $old -cne $next ) {
				Write-AgentsFolderEditOrder $Path $previous $Config $old $next
			}
			# Across a crash, only the saved request may run. Preserve the old
			# revision across the replacement only if it was already approved.
			$pending = if ( $approved -and $old -cne $next ) { $old + [Environment]::NewLine + $next } else { $next }
			Write-AgentsAtomicText $queue $pending
		}
		Write-AgentsAtomicText $Path ((ConvertTo-AgentsDataLiteral $Config) + "`r`n") -Bom

		if ( ($QueuePolicy -or $RequestFolderUpdate) -and $pending -cne $next ) {
			Write-AgentsAtomicText $queue $next
		}
		if ( $PassThru ) {
			return Get-AgentsConfigRevision $Path
		}
	} finally {
		$guard.ReleaseMutex()
		$guard.Dispose()
	}
}

function Get-AgentsFolderEditOrder ([string] $ConfigPath, [string] $ExpectedPolicyHash, [string] $VerifiedPolicyHash) {

	$file = Join-Path ([IO.Path]::GetDirectoryName($ConfigPath)) 'folder-edit-order.txt'
	try {
		$lines = [IO.File]::ReadAllLines($file)
	} catch [IO.FileNotFoundException] {
		return
	} catch [IO.DirectoryNotFoundException] {
		return
	}
	# All changes in a single submission from the verified baseline share a
	# priority. Let the worker handle a multi-folder selection as one batch.
	if ( $VerifiedPolicyHash -and $lines.Length -eq 2 -and $lines[0].Split(' ')[0] -ceq $VerifiedPolicyHash -and
		$lines[1].Split(' ')[0] -ceq $ExpectedPolicyHash ) { return }

	# Mount names contain no spaces. The hash identifies the precise set
	# of requested mappings; each entry only ranks work within that set.
	foreach ( $line in $lines ) {
		if ( $line.StartsWith($ExpectedPolicyHash + ' ', [StringComparison]::Ordinal) ) {
			foreach ( $mount in $line.Substring($ExpectedPolicyHash.Length + 1).Split(' ') ) {
				if ( Test-AgentsLinuxPath $mount ) { $mount }
			}
			return
		}
	}
}

function Write-AgentsFolderEditOrder ($ConfigPath, $Previous, $Config, $OldHash, $NewHash) {

	$before = @{}
	$after  = @{}
	foreach ( $folder in $Previous.Folders ) { $before[$folder.Mount] = $folder }

	$edited = @(
		foreach ( $folder in $Config.Folders ) {
			$after[$folder.Mount] = $true
			$old = $before[$folder.Mount]
			if ( -not $old -or $old.Windows -ne $folder.Windows -or $old.Access -cne $folder.Access ) { $folder.Mount }
		}
		foreach ( $folder in $Previous.Folders ) {
			if ( -not $after.ContainsKey($folder.Mount) ) { $folder.Mount }
		}
	)
	# A second edit to the same folder moves it to the front. Simultaneous
	# additions in a single picker submission retain their selection order.
	$order = @(Get-AgentsFolderEditOrder $ConfigPath $OldHash)
	$next  = $edited + @($order | Where-Object { $edited -cnotcontains $_ })
	$lines = @(((@($OldHash) + $order) -join ' '), ((@($NewHash) + $next) -join ' '))
	$file  = Join-Path ([IO.Path]::GetDirectoryName($ConfigPath)) 'folder-edit-order.txt'
	Write-AgentsAtomicText $file ($lines -join [Environment]::NewLine)
}

function Clear-AgentsFolderEditOrder ([string] $ConfigPath, [string] $VerifiedHash) {

	$file = Join-Path ([IO.Path]::GetDirectoryName($ConfigPath)) 'folder-edit-order.txt'
	if ( -not [IO.File]::Exists($file) ) { return }
	$guard = Enter-AgentsSettingsLock $ConfigPath
	try {
		if ( (Get-AgentsPolicyHash (Import-PowerShellDataFile -LiteralPath $ConfigPath)) -ceq $VerifiedHash ) {
			[IO.File]::Delete($file)
		}
	} finally {
		$guard.ReleaseMutex()
		$guard.Dispose()
	}
}

function Test-AgentsQueuedPolicy ([string] $Path, [string] $Hash) {

	if ( $Hash -cnotmatch '^[A-Fa-f0-9]{64}$' ) { return $false }
	try {
		return [IO.File]::ReadAllLines($Path) -contains $Hash
	} catch [IO.FileNotFoundException] {
		return $false
	} catch [IO.DirectoryNotFoundException] {
		return $false
	}
}

function Set-AgentsQueuedPolicy ([string] $ConfigPath, [string] $ExpectedPolicyHash) {

	$guard = Enter-AgentsSettingsLock $ConfigPath
	try {
		if ( (Get-AgentsPolicyHash (Import-PowerShellDataFile -LiteralPath $ConfigPath)) -cne $ExpectedPolicyHash ) { return $false }
		$file = Join-Path ([IO.Path]::GetDirectoryName($ConfigPath)) 'queued-folder-policy.sha256'
		if ( -not (Test-AgentsQueuedPolicy $file $ExpectedPolicyHash) ) {
			Write-AgentsAtomicText $file $ExpectedPolicyHash
		}
		return $true
	} finally {
		$guard.ReleaseMutex()
		$guard.Dispose()
	}
}

function Clear-AgentsQueuedPolicy ([string] $ConfigPath, [string] $ExpectedPolicyHash, [string] $MarkerRevision) {

	$guard = Enter-AgentsSettingsLock $ConfigPath
	try {
		if ( (Get-AgentsPolicyHash (Import-PowerShellDataFile -LiteralPath $ConfigPath)) -cne $ExpectedPolicyHash ) { return $false }
		$file = Join-Path ([IO.Path]::GetDirectoryName($ConfigPath)) 'queued-folder-policy.sha256'
		if ( $MarkerRevision ) {
			if ( (Get-AgentsConfigRevision $file) -cne $MarkerRevision ) { return $false }
		} elseif ( -not (Test-AgentsQueuedPolicy $file $ExpectedPolicyHash) ) {
			return $false
		}
		[IO.File]::Delete($file)
		return $true
	} finally {
		$guard.ReleaseMutex()
		$guard.Dispose()
	}
}

# Each Explorer process holds a handle until handoff or cancellation. Windows
# removes the named event when the last handle closes, including on process exit.
function New-AgentsExplorerPriority {
	return [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, ((Get-AgentsWorkerMutexName) + '.ExplorerPriority'))
}

function Test-AgentsExplorerPriority {
	$event = $null

	if ( -not [Threading.EventWaitHandle]::TryOpenExisting(((Get-AgentsWorkerMutexName) + '.ExplorerPriority'), [ref]$event) ) {
		return $false
	}
	$event.Dispose()
	return $true
}

function Get-AgentsConfigRevision {
	param([string] $Path)

	if ( -not [IO.File]::Exists($Path) ) {
		return ''
	}

	$sha = [Security.Cryptography.SHA256]::Create()

	try {
		return [BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($Path))).Replace('-', '')
	} finally {
		$sha.Dispose()
	}
}

function Get-ToolField {
	param($Tool, [string] $Name)

	if ( $Tool -is [Collections.IDictionary] ) {
		return [string] $Tool[$Name]
	}

	if ( $Tool -and $Tool.PSObject.Properties[$Name] ) {
		return [string] $Tool.$Name
	}

	return ''
}

function Get-FullPathSafe {
	param([string] $Path)

	if ( $Path -notmatch '^[A-Za-z]:[\\/]' -or $Path -match '[\x00-\x1f*?"<>|]' -or $Path.Substring(2).Contains(':') ) {
		throw 'Choose an absolute local drive path.'
	}
	$parts = $Path.Substring(3) -split '[\\/]'

	if ( @($parts | Where-Object { $_ -in @('.', '..') -or $_ -match '[. ]$' }).Count ) {
		throw 'The Windows path contains an ambiguous component.'
	}
	$full = [IO.Path]::GetFullPath($Path)

	if ( $full.Length -gt 3 ) {
		return $full.TrimEnd('\')
	}

	return $full
}

function Test-PathUnder {
	param([string] $Child, [string] $Parent)

	if ( -not $Parent -or -not $Child ) {
		return $false
	}

	$prefix = $Parent.TrimEnd('\')

	return $Child.TrimEnd('\').Equals($prefix, [StringComparison]::OrdinalIgnoreCase) -or
		$Child.StartsWith($prefix + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Get-RefusedReason {
	param([string] $Path, [string] $VhdxDirectory, [switch] $Offline)

	try {
		$full = Get-FullPathSafe $Path
	} catch {
		return $_.Exception.Message
	}
	$boundaries = @(
		@{ Path = (Split-Path -Parent $PSScriptRoot); Name = 'the AgentSubSystem installation' }
		@{ Path = $VhdxDirectory; Name = 'the WSL virtual disk directory' }
		@{ Path = (Join-Path $env:LOCALAPPDATA 'AgentsWSL'); Name = 'the AgentSubSystem settings directory' }
	)

	foreach ( $boundary in $boundaries ) {
		if ( Test-PathUnder $full $boundary.Path ) {
			return "This location is part of $($boundary.Name). Choose a project folder outside it."
		}

		if ( Test-PathUnder $boundary.Path $full ) {
			return "Sharing this location would also share $($boundary.Name). Choose a narrower project folder."
		}
	}
	if ( $Offline ) { return '' }

	# Inspect literal components in order so an unsupported link stops traversal.
	$current = $full.Substring(0, 3)

	foreach ( $part in ($full.Substring(3) -split '\\' | Where-Object { $_ }) ) {
		$current = [IO.Path]::Combine($current, $part)

		try {
			Initialize-AgentsFolderPath
			$kind = [AgentsWSL.FolderPath]::Inspect($current)
		} catch {
			return 'Windows could not verify the location. Choose an accessible local project folder.'
		}

		if ( $kind -eq [AgentsWSL.FolderEntryKind]::Missing ) { break }

		if ( $kind -eq [AgentsWSL.FolderEntryKind]::UnsupportedReparsePoint ) {
			return 'This path passes through a link or an unsupported Windows reparse point. Choose the project folder directly.'
		}
	}

	return ''
}

function Test-AgentsLinuxPath {
	param([string] $Path)
	return ($Path -cmatch '^/(?:[A-Za-z0-9._-]+/)*[A-Za-z0-9._-]+$' -and
		$Path -cnotmatch '(?:^|/)\.{1,2}(?:/|$)')
}

function Get-MountName {
	param([string] $WindowsPath, $Existing)

	$leaf = if ( $WindowsPath.Length -eq 3 ) { $WindowsPath.Substring(0, 1) } else { Split-Path -Leaf $WindowsPath }
	$safe = [regex]::Replace($leaf, '[^A-Za-z0-9._-]', '-').Trim('.')

	if ( -not $safe ) {
		$safe = 'folder'
	}
	$base      = $script:WorkPrefix.TrimEnd('/') + '/' + $safe
	$used      = @($Existing | ForEach-Object { $_.Mount })
	$candidate = $base

	for ( $i = 2; $used -contains $candidate; $i++ ) {
		$candidate = "$base-$i"
	}

	return $candidate
}

function Test-AgentsDriveOffline ( [string] $Path ) {
	if ( $Path -notmatch '^[A-Za-z]:[\\/]' ) { return $false }

	try {
		return -not [IO.DriveInfo]::new( $Path.Substring(0, 3) ).IsReady
	} catch {
		return $false
	}
}

function Test-SandboxConfig {
	param($Config, [int] $PickerSelectionCount = 0, [switch] $AllowOfflineSavedFolders)

	$errors       = New-Object 'Collections.Generic.List[string]'
	$destinations = @()
	$sources      = @()
	$savedPaths   = $null

	if ( [int] $Config.DumpRecentDays -lt 1 ) {
		$errors.Add('DumpRecentDays must be positive.')
	}

	if ( $Config.DefaultAccess -notin @('read-only', 'read-write') ) {
		$errors.Add('Unknown default access mode.')
	}
	if ( $Config.ContainsKey('RestrictGitCommands') -and $Config.RestrictGitCommands -isnot [bool] ) {
		$errors.Add('RestrictGitCommands must be true or false.')
	}

	if ( -not (Test-AgentsLinuxPath $Config.InboxMount) -or
		$Config.InboxMount -cmatch '^/(?:bin|boot|dev|etc|home|lib[^/]*|lost\+found|media|mnt|opt|proc|root|run|sbin|srv|sys|tmp|usr|var|work)(?:/|$)' ) {
		$errors.Add('Choose a dedicated inbox mount, such as /dump.')
	}
	$entries = @((Get-AgentsInboxEntry $Config)) + @($Config.Folders)

	for ( $i = 0; $i -lt $entries.Count; $i++ ) {
		$row = $entries[$i]

		if ( -not $row ) {
			$errors.Add('An empty folder rule was found.')
			continue
		}

		$wrongVolume  = -not (Test-AgentsVolumeMatch $row)
		$driveOffline = $wrongVolume -or (Test-AgentsDriveOffline $row.Windows)
		$offline      = $false
		if ( $driveOffline -and $AllowOfflineSavedFolders -and $row.Mount -and $i -lt ($entries.Count - $PickerSelectionCount) ) {
			# Offline drives cannot be inspected. Only defer an existing grant to
			# this exact Windows path and Linux target. New selections stay strict.
			if ( $null -eq $savedPaths ) {
				$savedPaths = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
				$path = Get-AgentsConfigPath
				if ( [IO.File]::Exists($path) ) {
					$saved = Import-PowerShellDataFile -LiteralPath $path
					if ( $saved.InboxMount ) { $savedPaths[$saved.InboxMount] = $saved.InboxWindows }

					foreach ( $entry in @($saved.Folders) ) {
						if ( $entry.Mount ) { $savedPaths[$entry.Mount] = $entry.Windows }
					}
				}
			}
			$offline = $savedPaths.ContainsKey($row.Mount) -and $savedPaths[$row.Mount] -eq $row.Windows
		}
		$reason = Get-RefusedReason $row.Windows $Config.VhdxDirectory -Offline:$offline

		$prefix = if ( $i -eq 0 ) {
			'Check the inbox folder. '
		} elseif ( $i -lt ($entries.Count - $PickerSelectionCount) ) {
			"Check shared folder $i. "
		} elseif ( $PickerSelectionCount -gt 1 ) {
			"$($row.Windows): "
		} else {
			''
		}

		if ( $reason ) {
			$errors.Add($prefix + $reason)
			continue
		}

		$source = Get-FullPathSafe $row.Windows
		$target = [string]$row.Mount

		if ( $i -gt 0 -and (-not (Test-AgentsLinuxPath $target) -or -not $target.StartsWith('/work/', [StringComparison]::Ordinal)) ) {
			$errors.Add('Project mount paths must be normalized paths below /work.')
		}

		if ( $wrongVolume -and -not $offline ) {
			$errors.Add($prefix + 'Reconnect the drive you originally shared.')
		} elseif ( -not $offline -and [IO.File]::Exists($source) ) {
			$errors.Add($prefix + 'Choose a folder instead of a file.')
		} elseif ( $i -eq 0 -and $driveOffline -and -not $offline ) {
			$errors.Add($prefix + 'Connect the drive before choosing a new inbox location.')
		} elseif ( $i -gt 0 -and -not $offline -and -not [IO.Directory]::Exists($source) ) {
			$errors.Add($prefix + 'The folder no longer exists or cannot be opened.')
		}

		if ( $row.Access -notin @('read-only', 'read-write') ) {
			$errors.Add('Unknown folder access mode.')
		}

		foreach ( $existing in $destinations ) {
			if ( $existing -eq $target -or $target.StartsWith($existing + '/', [StringComparison]::OrdinalIgnoreCase) -or
				$existing.StartsWith($target + '/', [StringComparison]::OrdinalIgnoreCase) ) {
				$errors.Add('Linux mount paths overlap.')
				break
			}
		}

		foreach ( $existing in $sources ) {
			if ( $source -eq $existing ) {
				$errors.Add($prefix + 'This folder is already shared. Choose a different folder.')
				break
			}

			if ( (Test-PathUnder $source $existing) -or (Test-PathUnder $existing $source) ) {
				$errors.Add($prefix + 'This folder overlaps another shared folder or the inbox. Choose a separate project folder.')
				break
			}
		}
		$sources += $source
		$destinations += $target
	}

	foreach ( $pattern in @($Config.HiddenGlobs) ) {
		if ( -not $pattern -or $pattern -match '[/\\\x00-\x1f]' -or $pattern.Length -gt 255 ) {
			$errors.Add('Use one filename pattern of up to 255 characters per exclusion.')
			break
		}
	}

	if ( $Config.PlaywrightConfig ) {
		$inside = $false

		if ( Test-AgentsLinuxPath $Config.PlaywrightConfig ) {
			foreach ( $target in $destinations ) {
				if ( $Config.PlaywrightConfig.StartsWith($target + '/', [StringComparison]::Ordinal) ) {
					$inside = $true
				}
			}
		}

		if ( -not $inside ) {
			$errors.Add('Playwright config must be a file inside an approved mount.')
		}
	}

	return @{ Errors = $errors.ToArray(); Warnings = @() }
}

function Get-AgentsStatePath { Join-Path ([IO.Path]::GetDirectoryName((Get-AgentsConfigPath))) 'mount-state.json' }

function Test-AgentsStopOnExit ( $Config ) {

	# Only an explicit boolean opt-in may end running sessions.
	return $Config -is [Collections.IDictionary] -and $Config['StopAgentsOnExit'] -is [bool] -and $Config['StopAgentsOnExit']
}

function Test-AgentsHeadless ( $Config ) {

	# Older settings predate this choice. Keep Linux GUI launches opt-in.
	return -not $Config.Contains( 'Headless' ) -or $Config['Headless'] -ne $false
}

function Get-AgentsPolicyHash {
	param($Config)

	$rows = foreach ( $entry in @($Config.Folders) ) {
		$record = [ordered]@{
			Windows = $entry.Windows
			Mount   = $entry.Mount
			Access  = $entry.Access
		}
		$root = Get-ToolField $entry 'VolumeRoot'
		if ( $root ) { $record['VolumeRoot'] = $root }
		$record
	}
	# Keep the legacy field in the digest so existing verification receipts and queued approvals still match.
	$data = [ordered]@{
		InboxWindows          = $Config.InboxWindows
		InboxMount            = $Config.InboxMount
		Folders               = @($rows)
		HiddenGlobs           = @($Config.HiddenGlobs)
		ProtectedWindowsPaths = @($Config['ProtectedWindowsPaths'])
	}
	if ( $Config['InboxVolumeRoot'] ) { $data['InboxVolumeRoot'] = $Config['InboxVolumeRoot'] }
	$hash = [Security.Cryptography.SHA256]::Create()

	try {
		return [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes(($data | ConvertTo-Json -Compress -Depth 6)))).Replace('-', '')
	} finally {
		$hash.Dispose()
	}
}

function Get-AgentsMountState {

	$path = Get-AgentsStatePath

	if ( [IO.File]::Exists($path) ) {
		try {
			$state = [IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop

			if ( $state.Status -eq 'Verified' -and [IO.File]::Exists((Join-Path ([IO.Path]::GetDirectoryName($path)) 'mount-transaction.json')) ) {
				return [pscustomobject]@{
					Status       = 'Pending'
					Folders      = @()
					InboxWindows = ''
					InboxMount   = ''
					Message      = 'A sandbox update is finishing or needs recovery.'
				}
			}

			if ( $state.Status -in @('Verified', 'Failed', 'Pending') -and $state.PSObject.Properties['Folders'] ) {
				return $state
			}
		} catch { }
	}
	[pscustomobject]@{
		Status       = 'Unknown'
		Folders      = @()
		InboxWindows = ''
		InboxMount   = ''
		Message      = 'No verified mount state is available.'
	}
}

function Set-AgentsMountState {
	param([string] $Status, [string] $Message, $Config, [string] $Phase, [switch] $Restarted, $Addition)

	$state = [ordered]@{
		Status       = $Status
		Message      = $Message
		Folders      = @()
		InboxWindows = ''
		InboxMount   = ''
		CheckedUtc   = [DateTime]::UtcNow.ToString('o')
	}

	if ( $Status -eq 'Pending' -and $Phase ) {
		$state.Phase     = $Phase
		$state.WorkerPid = $PID
		if ( $Addition ) {
			$state.WorkerStartedUtc = $Addition.WorkerStartedUtc
			$state.PolicyHash       = $Addition.PolicyHash
			$state.OwnerId          = $Addition.OwnerId
			$state.PriorHash        = $Addition.PriorHash
			$state.Folders          = $Addition.Folders
			$state.Progress         = $Addition.Progress
		}
	}

	if ( $Status -eq 'Verified' ) {
		$state.Folders      = @($Config.Folders)
		$state.InboxWindows = $Config.InboxWindows
		$state.InboxMount   = $Config.InboxMount
		$state.PolicyHash   = Get-AgentsPolicyHash $Config
		$state.OwnerId      = (Get-AgentsOwner $Config).Id
		if ( $Restarted ) { $state.RestartedDistro = $true }
	}
	Write-AgentsAtomicText (Get-AgentsStatePath) ($state | ConvertTo-Json -Depth 7)
}
