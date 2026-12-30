# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

function Get-AgentsInstructionPath ([string] $ConfigPath = (Get-AgentsConfigPath)) {

	return Join-Path ([IO.Path]::GetDirectoryName($ConfigPath)) 'agent-instructions.json'
}

function Get-AgentsDefaultInstruction {
	param([ValidateSet('Dependency', 'Git', 'Services')][string] $Name)

	$path = Join-Path (Split-Path -Parent $PSScriptRoot) 'config\instructions.json'
	$defaults = [IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop

	return $defaults.$Name
}

function ConvertTo-AgentsInstructionSettingsJson ($Settings) {

	$record = [ordered]@{}
	$Settings = $Settings.Clone()
	if ( -not $Settings.ContainsKey('ServicesEnabled') ) { $Settings.ServicesEnabled = $true }
	if ( -not $Settings.ContainsKey('ServicesText') ) { $Settings.ServicesText = '' }

	foreach ( $field in 'DependencyEnabled', 'GitEnabled', 'ServicesEnabled' ) {
		if ( $Settings[$field] -isnot [bool] ) { throw 'Expected an on or off choice for each instruction.' }
		$record[$field] = $Settings[$field]
	}

	foreach ( $name in 'Dependency', 'Git', 'Services', 'Custom' ) {
		$field = $name + 'Text'
		$value = $Settings[$field]

		if ( $value -isnot [string] -or $value.Length -gt 8192 -or $value.Contains([char]0) ) {
			throw 'Enter up to 8192 characters of plain text in each field.'
		}

		if ( $value -cmatch '(?m)^<!-- (AgentSubSystem instructions|AgentsWSL) (begin|end) -->\r?$' ) {
			throw 'Remove reserved AgentSubSystem markers from the instructions.'
		}

		# Save only explicit overrides. An unchanged default follows future updates.
		if ( $name -ne 'Custom' -and ([string]::IsNullOrWhiteSpace($value) -or
			$value -ceq (Get-AgentsDefaultInstruction $name)) ) {
			$value = ''
		}
		$record[$field] = $value
	}

	return ($record | ConvertTo-Json -Compress)
}

function ConvertFrom-AgentsInstructionSettingsJson ([string] $Json) {

	try {
		$data = ConvertFrom-Json -InputObject $Json -ErrorAction Stop
		$settings = @{ ServicesEnabled = $true; ServicesText = '' }

		foreach ( $field in 'ServicesEnabled', 'ServicesText' ) {
			if ( $data.PSObject.Properties[$field] ) { $settings[$field] = $data.$field }
		}

		foreach ( $field in 'DependencyEnabled', 'GitEnabled', 'DependencyText', 'GitText', 'CustomText' ) {
			$settings[$field] = $data.$field
		}
		$null = ConvertTo-AgentsInstructionSettingsJson $settings

		return $settings
	} catch {
		throw 'Could not read agent instructions. Check agent-instructions.json. No changes were saved.'
	}
}

function Get-AgentsInstructionSettings ([string] $ConfigPath = (Get-AgentsConfigPath)) {

	$path = Get-AgentsInstructionPath $ConfigPath
	$utf8 = [Text.UTF8Encoding]::new($false, $true)

	if ( [IO.File]::Exists($path) ) {
		return ConvertFrom-AgentsInstructionSettingsJson ([IO.File]::ReadAllText($path, $utf8))
	}

	# Keep existing Markdown intact until the operator explicitly saves a draft.
	$legacy = [IO.Path]::ChangeExtension($path, 'md')
	$settings = @{ DependencyEnabled = $true; GitEnabled = $true; ServicesEnabled = $true; ServicesText = ''; DependencyText = ''; GitText = ''; CustomText = '' }

	if ( [IO.File]::Exists($legacy) ) {
		$settings.CustomText = [IO.File]::ReadAllText($legacy, $utf8)
	}

	return $settings
}

function Get-AgentsInstructionPayload ($Settings = (Get-AgentsInstructionSettings), [string] $WorkspaceDescription) {

	$document = @{ custom = $Settings.CustomText; dependency = ''; git = ''; services = '' }

	foreach ( $name in 'Dependency', 'Git', 'Services' ) {
		if ( $Settings[$name + 'Enabled'] ) {
			$text = $Settings[$name + 'Text']
			if ( [string]::IsNullOrWhiteSpace($text) ) { $text = Get-AgentsDefaultInstruction $name }
			$document[$name.ToLowerInvariant()] = $text
		}
	}

	if ( $WorkspaceDescription ) { $document.workspace = $WorkspaceDescription }
	$json = $document | ConvertTo-Json -Compress

	return [Convert]::ToBase64String([Text.UTF8Encoding]::new($false, $true).GetBytes($json))
}

function Sync-AgentsInstructions ($Owner, $Settings) {

	$values = @($Owner.Token, (Get-AgentsInstructionPayload $Settings))
	Invoke-AgentsGuest agent-rules $values -RegistrationId ([guid]$Owner.Id) -TimeoutSeconds 60
}

function Set-AgentsInstructionSettings ([string] $Json) {

	$next = ConvertFrom-AgentsInstructionSettingsJson $Json
	$record = ConvertTo-AgentsInstructionSettingsJson $next
	$worker = Enter-AgentsWorker

	try {
		$config = Get-AgentsConfigPath
		$owner  = Get-AgentsOwner (Import-PowerShellDataFile -LiteralPath $config)
		$path   = Get-AgentsInstructionPath $config
		$prior  = Get-AgentsInstructionSettings $config
		# A crash between guest and host commits is repaired on the next launch.
		$pending = $path + '.pending'
		Write-AgentsAtomicText $pending ''

		try {
			Sync-AgentsInstructions $owner $next
			Write-AgentsAtomicText $path $record
		} catch {
			$failure = $_

			try {
				Sync-AgentsInstructions $owner $prior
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
	$text64   = Get-AgentsInstructionPayload -WorkspaceDescription $WorkspaceDescription
	$action   = if ( $WorkspaceDescription ) { 'workspace-rules' } else { 'rules' }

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
	$values = @($Owner.Token, $mode, $lock.Snapshot, $source, (Get-AgentsInstructionPayload))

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
			Sync-AgentsInstructions $Owner (Get-AgentsInstructionSettings)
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
