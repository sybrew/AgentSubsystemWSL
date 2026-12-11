# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

function Get-AgentsInstructionPath ([string] $ConfigPath = (Get-AgentsConfigPath)) {

	return Join-Path ([IO.Path]::GetDirectoryName($ConfigPath)) 'agent-instructions.md'
}

function Get-AgentsInstructionText ([string] $ConfigPath = (Get-AgentsConfigPath)) {

	$path = Get-AgentsInstructionPath $ConfigPath
	if ( [IO.File]::Exists($path) ) {
		return [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false, $true))
	}
	return ''
}

function Get-AgentsInstructionPayload ([string] $Text) {

	if ( $Text.Length -gt 8192 -or $Text.Contains([char]0) ) {
		throw 'Enter up to 8192 characters of plain text.'
	}
	return [Convert]::ToBase64String([Text.UTF8Encoding]::new($false, $true).GetBytes($Text))
}

function Sync-AgentsInstructionText ($Owner, [string] $Text) {

	$values = @($Owner.Token, (Get-AgentsInstructionPayload $Text))
	Invoke-AgentsGuest agent-rules $values -RegistrationId ([guid]$Owner.Id) -TimeoutSeconds 60
}

function Set-AgentsInstructionText ([string] $Text) {

	$worker = Enter-AgentsWorker
	try {
		$config = Get-AgentsConfigPath
		$owner  = Get-AgentsOwner (Import-PowerShellDataFile -LiteralPath $config)
		$path   = Get-AgentsInstructionPath $config
		$prior  = Get-AgentsInstructionText $config
		$null   = Get-AgentsInstructionPayload $Text
		# A crash between guest and host commits is repaired on the next launch.
		$pending = $path + '.pending'
		Write-AgentsAtomicText $pending ''
		try {
			Sync-AgentsInstructionText $owner $Text
			if ( $prior -cne $Text ) { Write-AgentsAtomicText $path $Text }
		} catch {
			$failure = $_
			try {
				Sync-AgentsInstructionText $owner $prior
				[IO.File]::Delete($pending)
			} catch {
				# Keep the marker until an authenticated connection can finish recovery.
			}
			throw $failure
		}
		[IO.File]::Delete($pending)
	} finally {
		$worker.ReleaseMutex()
		$worker.Dispose()
	}
}

function Get-AgentsGitRuleCommand ([string] $WorkspaceDescription) {

	$source   = [IO.File]::ReadAllBytes((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\git-policy.py'))
	$script64 = [Convert]::ToBase64String($source)
	$custom   = Get-AgentsInstructionText
	$text64   = Get-AgentsInstructionPayload $custom
	$action   = 'rules'
	if ( $WorkspaceDescription ) {
		$document = @{ custom = $custom; workspace = $WorkspaceDescription } | ConvertTo-Json -Compress
		$text64   = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($document))
		$action   = 'workspace-rules'
	}
	return ('mode=off; if cmp -s /usr/bin/git /usr/local/sbin/agentswsl-git-gate; then mode=on; fi; ' +
		'printf %s ''' + $text64 + ''' | base64 -d | runuser -u agent -- /usr/bin/python3 -I -B -c ' +
		'"$(printf %s ''' + $script64 + ''' | base64 -d)" ' + $action + ' "$mode"')
}

function Get-AgentsCachedGitRestriction ([guid]$Owner, [string]$ConfigPath) {

	# Software's snapshot is an observation, separate from the operator's preference.
	$path = Join-Path ([IO.Path]::GetDirectoryName($ConfigPath)) 'software-inventory.json'

	try {
		if ( $Owner -eq [guid]::Empty -or -not [IO.File]::Exists($path) ) { return }
		$inventory = [IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop

		if ( $inventory.Paths -is [array] -and [guid]$inventory.Owner -eq $Owner -and
			$inventory.PSObject.Properties['GitRestricted'] -and $inventory.GitRestricted -is [bool] ) {
			return $inventory.GitRestricted
		}
	} catch {
		# An old, incomplete or unrelated snapshot cannot supply a default.
	}
}

function Get-AgentsGitRestrictionStatus {

	$config = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	$owner  = Get-AgentsOwner $config
	$guest  = Get-AgentsRunningSoftwarePaths $config $owner -Commands @('/usr/bin/git')
	$value  = $null

	$message = switch ( $guest.State ) {
		'Running' {
			$value = $guest['GitRestricted']

			if ( $value -isnot [bool] ) { throw 'WSL did not report the Git restriction.' }
			''
		}
		'Stopped' {
			$value = $config['RestrictGitCommands']

			if ( $value -is [bool] ) { 'Showing the saved setting. Changing it starts agents.' }
			else { 'To check this setting, choose Start agents on Home, then reopen Restrictions.' }
		}
		'Busy' { 'Waiting for the workspace to finish an operation.' }
		default { throw 'Could not verify the Git restriction.' }
	}

	return @{ GuestState = $guest.State; GuestOwner = $owner.Id; Restricted = $value; Message = $message; Rows = @() }
}

function Install-GitGate {
	param($Config, $Owner, [string] $SoftwareBash)

	$directory = Join-Path (Split-Path -Parent $PSScriptRoot) 'guest'
	$mode = if ( -not $Config.ContainsKey('RestrictGitCommands') ) {
		'preserve'
	} elseif ( $Config.RestrictGitCommands ) {
		'on'
	} else {
		'off'
	}
	$lock     = Import-PowerShellDataFile -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'config\AgentsWSL.Software.lock.psd1')
	$snapshot = ConvertTo-AgentsShellWord $lock.Snapshot
	$command  = "/usr/bin/python3 -I -B /usr/lib/agentswsl/git-policy.py $mode $snapshot"
	$commands = @(
		'set -euo pipefail'
		'store=/usr/lib/agentswsl'
		'if [ ! -e "$store" ]; then install -d -o root -g root -m 0700 -- "$store"; fi'
		'[[ ! -L "$store" && -d "$store" && $(stat -c "%u:%a" "$store") =~ ^0:(700|710)$ ]]'
		(Write-AgentsGuestFileCommand '/usr/lib/agentswsl/git-policy.py' ([IO.File]::ReadAllText((Join-Path $directory 'git-policy.py'))) '0600')
		(Write-AgentsGuestFileCommand '/usr/lib/agentswsl/git-gate.c' ([IO.File]::ReadAllText((Join-Path $directory 'git-gate.c'))) '0600')
	)

	if ( $SoftwareBash ) {
		# Protect existing entry points with package diversions before apt runs.
		# A fresh image has neither Git nor a compiler until software setup finishes.
		$commands += 'if [ -x /usr/bin/git ]; then ' + $command + '; fi'
		$commands += '( ' + $SoftwareBash + [char]10 + ')'
	}
	$commands += $command
	$commands += Get-AgentsGitRuleCommand
	Invoke-AgentsGuest ownership @($Owner.Token) -RegistrationId ([guid]$Owner.Id)
	Invoke-WslRoot ($commands -join [char]10) -RegistrationId ([guid]$Owner.Id)
}

function Invoke-AgentsGitRestrictionChange ($Owner, [bool] $Enabled) {

	$root   = Split-Path -Parent $PSScriptRoot
	$lock   = Import-PowerShellDataFile -LiteralPath (Join-Path $root 'config\AgentsWSL.Software.lock.psd1')
	$source = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $root 'guest\git-gate.c')))
	$mode   = if ( $Enabled ) { 'on' } else { 'off' }
	$values = @($Owner.Token, $mode, $lock.Snapshot, $source, (Get-AgentsInstructionPayload (Get-AgentsInstructionText)))

	# Allow the one-time legacy archive recovery. Healthy installations use local files.
	$receipt = Invoke-AgentsGuest git-policy $values -RegistrationId ([guid]$Owner.Id) -PassThru -TimeoutSeconds 150

	if ( $receipt -isnot [string] -or $receipt -cnotmatch "\Agit-policy (on|off) $mode\z" ) {
		throw 'WSL did not confirm the requested Git restriction. The Windows preference was left unchanged.'
	}
	return $Matches[1] -ceq 'on'
}

function Test-AgentsLegacyGitGate ($Owner) {

	try {
		Invoke-AgentsGuest git-gate-version @($Owner.Token) -RegistrationId ([guid]$Owner.Id) -TimeoutSeconds 30
		return $false
	} catch {
		if ( $_.Exception.Data['WslExitCode'] -ne 76 ) { throw }

		return $true
	}
}

function Repair-AgentsGitGate ($Owner, [switch]$LegacyObserved, [switch]$RunningOnly, [switch]$SyncInstructions) {

	$pending = (Get-AgentsInstructionPath) + '.pending'
	if ( -not $SyncInstructions -and -not [IO.File]::Exists($pending) -and -not $LegacyObserved -and -not (Test-AgentsLegacyGitGate $Owner) ) { return }

	# Another launch or a settings change may have finished the migration while we waited.
	$worker = Enter-AgentsWorker -TimeoutMilliseconds 180000

	try {
		# A passive inventory can finish after a queued shutdown. Keep a stopped guest asleep.
		if ( $RunningOnly -and -not (Test-AgentsWorkspaceRunning) ) { return }

		if ( Test-AgentsLegacyGitGate $Owner ) {
			$null = Invoke-AgentsGitRestrictionChange $Owner $true
		} elseif ( $SyncInstructions -or [IO.File]::Exists($pending) ) {
			Sync-AgentsInstructionText $Owner (Get-AgentsInstructionText)
		}
		[IO.File]::Delete($pending)
	} finally {
		$worker.ReleaseMutex()
		$worker.Dispose()
	}
}

function Set-AgentsGitRestriction ([bool] $Enabled) {

	$worker = Enter-AgentsWorker
	try {
		$path     = Get-AgentsConfigPath
		$config   = Import-PowerShellDataFile -LiteralPath $path
		$owner    = Get-AgentsOwner $config
		$previous = Invoke-AgentsGitRestrictionChange $owner $Enabled

		# Merge only our setting. Folder edits may arrive during legacy package recovery.
		try {
			$guard = Enter-AgentsSettingsLock $path
			try {
				$latest      = Import-PowerShellDataFile -LiteralPath $path
				$latestOwner = Get-AgentsOwner $latest
				if ( $latestOwner.Id -ne $owner.Id -or $latestOwner.Token -cne $owner.Token ) {
					throw 'The managed distro changed before the preference could be saved.'
				}
				$latest.RestrictGitCommands = $Enabled
				Save-SandboxConfig $latest $path
			} finally {
				$guard.ReleaseMutex()
				$guard.Dispose()
			}
		} catch {
			$failure = $_
			if ( $previous -ne $Enabled ) {
				try {
					$null = Invoke-AgentsGitRestrictionChange $owner $previous
				} catch {
					throw ('Could not save the preference or restore the previous Git restriction. ' + $_.Exception.Message)
				}
			}
			throw $failure
		}
	} finally {
		$worker.ReleaseMutex()
		$worker.Dispose()
	}
}
