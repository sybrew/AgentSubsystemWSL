# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

$script:explicitAppRefresh    = $false
$script:pendingAppSetup       = $null
$script:homeCheckMessage      = ''
$script:homeCheckFailed       = $false
$script:homeAvailable         = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$script:homeChecked           = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$script:homeProfileIssues     = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
$script:homeProbe             = $null
$script:homeCheckKey          = $null
$script:pendingSshLaunches    = @{}
$script:editorLaunchJobs      = @{}
$script:workspaceSyncPending  = [ordered]@{}
$script:workspaceSyncJob      = $null
$script:workspaceSyncError    = ''
$script:workspaceSyncBusyText = 'Updating workspace...'
$script:workspaceSyncWaitText = 'Saved. Waiting for folder access...'
$script:claudeDesktopState    = $null
$script:desktopEnrollment     = $null
$script:desktopEnrollmentErrors = @{}
$script:t3DesktopState        = $null
$script:claudeCliInstall      = $null
$script:claudeCliInstallError = ''

function Get-UiClaudeDesktopState {

	if ( -not $script:claudeDesktopState ) {
		$script:claudeDesktopState = Get-AgentsClaudeDesktopState
	}

	return $script:claudeDesktopState
}

function Get-UiT3DesktopState {

	if ( -not $script:t3DesktopState ) {
		try {
			$script:t3DesktopState = if ( Test-AgentsSshEditorAvailable 't3' ) { 'Installed' } else { 'Missing' }
		} catch {
			$script:t3DesktopState = 'Unknown'
		}
	}

	return $script:t3DesktopState
}

function Test-UiNativeAntigravity {
	return [IO.File]::Exists((Get-AgentsAntigravitySshConfigPath))
}

function Test-UiSshEnrolled ([string]$App) {
	return Test-AgentsSshClientReady $App
}

function Get-UiHomeApps {

	$builtIns = @(Get-AgentsBuiltInApps)

	foreach ( $pair in ([ordered]@{ 'vscode' = 'VS Code'; 'codex' = 'Codex desktop' }).GetEnumerator() ) {
		if ( Test-UiSshEnrolled $pair.Key ) {
			$builtIns += @{ Name = $pair.Value; Command = ('ssh:' + $pair.Key); Kind = 'IDE'; Description = 'Desktop editor' }
		}
	}
	$builtIns += @{ Name = 'Claude Code'; Command = 'claude'; Kind = 'CLI'; Description = 'Command line' }
	$builtIns += @{ Name = 'Claude desktop'; Command = 'ssh:claude'; Kind = 'IDE'; Description = 'Desktop editor' }
	$builtIns += @{ Name = 'T3 Code'; Command = 'ssh:t3'; Kind = 'IDE'; Description = 'Desktop editor' }

	foreach ( $app in $builtIns ) {
		$command = [string]$app.Command
		$lookup  = if ( $command ) { $command } else { 'bash' }

		if ( $command -ceq 'grok-build' -and (Test-UiSshEnrolled 'grok-build') ) {
			$command = 'ssh:grok-build'
		}
		$native      = $command.StartsWith('ssh:') -or ($command -ceq 'antigravity' -and (Test-UiNativeAntigravity))
		$available   = if ( $native ) { $true } elseif ( $script:homeChecked.Contains($lookup) ) { $script:homeAvailable.Contains($lookup) }
		$missing     = $false -eq $available
		$setupAction = $setupStatus = $null

		if ( $app.Kind -ceq 'IDE' -and -not $native -and (Test-AgentsHeadless $script:config) ) {
			$available = $false
			$setupStatus = 'Linux GUI apps are off in WSL resources.'
		}

		if ( $command -cin 'ssh:claude', 'ssh:t3' ) {
			$client    = $command.Substring(4)
			$desktop   = if ( $client -ceq 't3' ) { Get-UiT3DesktopState } else { Get-UiClaudeDesktopState }
			$enroll    = if ( $client -ceq 't3' ) { 'EnrollT3' } else { 'EnrollDesktop' }
			$enrolling = ($script:desktopEnrollment -and $script:desktopEnrollment.Client -ceq $client) -or
				($script:pendingAppSetup -and $script:pendingAppSetup.Action -ceq $enroll)
			$missing   = $desktop -ceq 'Missing' -and -not $enrolling
			$available = $desktop -ceq 'Installed' -and (Test-UiSshEnrolled $client)

			if ( $enrolling ) {
				$available = $false
				$setupStatus = 'Setting up the SSH connection...'
			} elseif ( $desktop -ceq 'Missing' ) {
				$setupAction = if ( $client -ceq 't3' ) { 'T3Guide' } else { 'DesktopGuide' }
			} elseif ( $desktop -ceq 'Unknown' ) {
				$setupStatus = 'Could not check the Windows installation. Select Refresh to retry.'
			} elseif ( $desktop -ceq 'Incompatible' ) {
				$setupAction = 'DesktopGuide'
				$setupStatus = 'Requires the direct-download Claude app and Windows OpenSSH 9.4 or newer.'
			} elseif ( -not $available ) {
				$setupAction = $enroll
				$setupStatus = $script:desktopEnrollmentErrors[$client]
				if ( -not $setupStatus ) { $setupStatus = 'SSH connection needs setup' }
			}
		} elseif ( $command -ceq 'opencode' ) {
			$job = Get-Variable softwareJob -Scope Script -ValueOnly -ErrorAction SilentlyContinue
			if ( ($job -and $job.Action -in 'OpenCodeCheck', 'OpenCodeInstall') -or
				($script:pendingAppSetup -and $script:pendingAppSetup.Action -ceq 'OpenCodeInstall') ) {
				$missing     = $false
				$available   = $false
				$setupStatus = 'Setting up OpenCode in agents...'
			} elseif ( $false -eq $available ) {
				$setupAction = 'OpenCodeGuide'
			}
		} elseif ( $command -ceq 'claude' ) {
			if ( $script:claudeCliInstall -or $script:claudeCliInstallError -or ($script:pendingAppSetup -and $script:pendingAppSetup.Action -ceq 'CliInstall') ) {
				$missing = $false
			}

			if ( $script:claudeCliInstall ) {
				$available = $false
				$setupStatus = 'Installing in agents...'
			} elseif ( $false -eq $available ) {
				$setupAction = 'CliGuide'
				$setupStatus = $script:claudeCliInstallError
			}
		}
		[pscustomobject]@{
			Name      = $app.Name; Command = $command; Kind = $app.Kind; Description = $app.Description
			Section   = if ( $native ) { 'IDE over SSH' } else { $app.Kind }
			Available = $available; Missing = $missing; SetupAction = $setupAction; SetupStatus = $setupStatus
		}
	}
}

function Start-UiBackgroundProcess ($Program, $Arguments, [switch] $FirstLine) {

	$start                       = New-AgentsProcessStartInfo -Program $Program -Arguments $Arguments
	$start.RedirectStandardError = $start.RedirectStandardOutput = $true
	$process                     = [Diagnostics.Process]::Start($start)

	# A desktop child can keep the worker's stdout open for its lifetime.
	$output = if ( $FirstLine ) { $process.StandardOutput.ReadLineAsync() } else { $process.StandardOutput.ReadToEndAsync() }
	return @{ Process = $process; Errors = $process.StandardError.ReadToEndAsync(); Output = $output
		Readers = @($process.StandardError, $process.StandardOutput) }
}

function Start-UiEditorWorker {
	param(
		[ValidateSet('antigravity', 'grok-build', 'vscode', 'codex', 'claude', 't3', 'shell', 'grok', 'agy', 'opencode', 'sync')][string] $App,
		[ValidatePattern('^[a-fA-F0-9]{64}$')][string] $PolicyHash,
		[switch] $OpenAnyway,
		[ValidatePattern('\A[A-Za-z0-9_-]{1,48}-[a-f0-9]{16}\z')][string] $WorkspaceKey,
		[ValidatePattern('\A[a-f0-9]{64}\z')][string] $WorkspaceRevision,
		[switch] $Terminal
	)

	$worker    = Join-Path $PSScriptRoot 'AgentsWSL.EditorWorker.ps1'
	$arguments = '-NoLogo -NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -File "{0}" -App {1} -PolicyHash {2}' -f $worker, $App, $PolicyHash
	if ( $OpenAnyway ) { $arguments += ' -OpenAnyway' }
	if ( $WorkspaceKey ) {
		if ( -not $WorkspaceRevision ) { throw 'The workspace revision is missing.' }
		$arguments += ' -WorkspaceKey ' + $WorkspaceKey + ' -WorkspaceRevision ' + $WorkspaceRevision
	}
	if ( $Terminal ) { $arguments += ' -Terminal' }
	Start-UiBackgroundProcess (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe') $arguments -FirstLine:($App -ceq 't3')
}

function Close-UiEditorLaunchJob ($Job) {

	foreach ( $reader in $Job['Readers'] ) {
		$reader.Dispose()
	}
	$Job.Process.Dispose()
}

function Request-UiWorkspaceSync ($Updates, [switch] $Automatic) {

	# Save can change an inactive group, too. Keep only the latest request for
	# each key, without treating a refresh as an app launch that wakes WSL.
	foreach ( $entry in $Updates ) {
		$script:workspaceSyncPending[$entry.Key] = $entry
	}
	# Automatic refreshes run on the next queue drain. They must not
	# replace a launch, copy confirmation or other action in the footer.
	if ( $Automatic -or -not ($script:workspaceSyncJob -or $script:workspaceSyncPending.Count) ) { return }

	$script:workspaceSyncError = ''
	if ( $script:mountBusy ) {
		Set-UiStatus $script:workspaceSyncWaitText 'Busy'
	} else {
		Set-UiStatus $script:workspaceSyncBusyText 'Busy'
	}
	Update-UiWorkspaceSync
}

function Update-UiWorkspaceSync {

	$job = $script:workspaceSyncJob
	$pending = $script:workspaceSyncPending
	if ( -not ($job -or $pending.Count) ) { return }
	$updated = $false
	$notify  = $script:actionText -in $script:workspaceSyncWaitText, $script:workspaceSyncBusyText

	if ( $job ) {
		if ( -not ($job.Process.HasExited -and $job.Errors.IsCompleted -and $job.Output.IsCompleted) ) { return }
		try {
			# A later Save supersedes this result. The next worker reads the latest
			# settings under the same per-workspace mutex as a regular launch.
			if ( -not $pending.Contains($job.Key) -and
				(-not $job.Key -or (Get-AgentsRequestedWorkspace $script:config $job.Key -SyncOnly)) ) {
				if ( $job.Process.ExitCode -ne 0 ) {
					$detail = $job.Errors.GetAwaiter().GetResult().Trim()
					if ( -not $detail ) { $detail = 'Try saving the workspace again.' }
					$prefix = if ( $notify ) { 'Saved. ' } else { '' }
					$script:workspaceSyncError = $prefix + "Could not update $($job.Name) in WSL. $detail"
				} elseif ( $job.Output.GetAwaiter().GetResult().Trim() -ceq 'Deferred' ) {
					$pending.Clear()
					if ( -not $script:workspaceSyncError ) {
						if ( $notify ) { Set-UiStatus 'Saved. Workspace will update on the next launch.' 'Info' }
						return
					}
				} else {
					$updated = $true
				}
			}
		} catch {
			$script:workspaceSyncError = 'Saved. Could not confirm the workspace update. Try saving again.'
		} finally {
			Close-UiEditorLaunchJob $job
			$script:workspaceSyncJob = $null
		}
	}

	if ( $pending.Count -and ($script:workspacePowerJob -or $script:wslShutdownJob) ) {
		$pending.Clear()
		if ( $notify ) { Set-UiStatus 'Saved. Workspace will update on the next launch.' 'Info' }
		return
	}
	if ( $pending.Count -and $script:mountBusy ) { return }

	foreach ( $key in @($pending.Keys) ) {
		$entry = $pending[$key]
		$pending.Remove($key)
		try {
			$options = @{}
			if ( $key ) {
				$revision = Get-AgentsWorkspaceRevision $entry
				$current  = Get-AgentsRequestedWorkspace $script:config $key -SyncOnly
				if ( -not $current -or (Get-AgentsWorkspaceRevision $current) -cne $revision ) { continue }
				$options.WorkspaceKey      = $key
				$options.WorkspaceRevision = $revision
			}

			if ( $script:actionText -eq $script:workspaceSyncWaitText ) {
				Set-UiStatus $script:workspaceSyncBusyText 'Busy'
			}
			$job = Start-UiEditorWorker -App sync -PolicyHash (Get-AgentsPolicyHash $script:config) @options
			$job.Key  = $key
			$job.Name = $entry.Name
			$script:workspaceSyncJob = $job
			return
		} catch {
			$script:workspaceSyncError = "Saved. Could not update $($entry.Name) in WSL. Try saving again."
		}
	}

	if ( $script:workspaceSyncError ) {
		Set-UiStatus $script:workspaceSyncError 'Error'
		$script:workspaceSyncError = ''
	} elseif ( $updated -and $script:actionText -eq $script:workspaceSyncBusyText ) {
		Set-UiStatus 'Workspace updated in WSL.' 'Ready'
	} elseif ( $script:actionText -in $script:workspaceSyncWaitText, $script:workspaceSyncBusyText ) {
		Set-UiStatus ''
	}
}

function Update-UiEditorLaunchJobs {
	foreach ( $command in @($script:editorLaunchJobs.Keys) ) {
		$job = $script:editorLaunchJobs[$command]

		if ( -not $job -or -not $job.Process.HasExited ) { continue }

		if ( $command -ceq 'ssh:t3' -and $job.Process.ExitCode -eq 0 -and -not $job.Output.IsCompleted ) {
			# Let the reader finish without blocking the Forms message loop.
			if ( -not $job['OutputDeadline'] ) { $job.OutputDeadline = [datetime]::UtcNow.AddSeconds(3) }
			if ( [datetime]::UtcNow -lt $job.OutputDeadline ) { continue }
		}
		$script:editorLaunchJobs.Remove($command)
		$failure = ''
		$t3Path = ''

		try {
			# A Windows client can inherit a pipe and keep it open after handoff.
			# Its lifetime must never keep the launch button busy.
			if ( $job.Process.ExitCode -ne 0 ) {
				$failure = 'Windows could not open the app. Try opening it again.'

				if ( $job.Errors.IsCompleted ) {
					$detail = $job.Errors.GetAwaiter().GetResult().Trim()

					if ( $detail ) {
						$failure = $detail
					}
				}
			}
			if ( $command -ceq 'ssh:t3' -and -not $failure ) {
				# The worker returns the exact selected folder, even if Home
				# has switched workspaces while the desktop app was starting.
				$failure = 'T3 Code opened, but its Linux folder could not be determined.'
				if ( $job.Output.IsCompleted -and $job.Output.Result -cmatch '\AT3Path:([A-Za-z0-9+/]+=*)\z' ) {
					$t3Path  = Get-AgentsWorkspacePath ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])))
					$failure = ''
				}
			}
		} catch {
			$failure = $_.Exception.Message
		} finally {
			Close-UiEditorLaunchJob $job
		}
		Set-UiLaunchAvailability $script:homeReady

		if ( $failure ) {
			Show-UiError $failure
		} elseif ( $t3Path ) {
			Show-AgentsT3Connection $t3Path
		}
	}
}

function Invoke-UiAppSetup ([string]$Action) {
	try {
		switch -CaseSensitive ($Action) {
			'T3Guide' {
				Start-Process -FilePath 'https://t3.codes/docs/remote-access#desktop-managed-ssh'
				return
			}
			'T3Install' {
				Start-Process -FilePath 'https://t3.codes/download'
				return
			}
			'OpenCodeGuide' {
				Start-Process -FilePath 'https://opencode.ai/docs/cli/'
				return
			}
			'DesktopGuide' {
				Start-Process -FilePath 'https://code.claude.com/docs/en/desktop'
				return
			}
			'CliGuide' {
				Start-Process -FilePath 'https://code.claude.com/docs/en/setup'
				return
			}
			'DesktopInstall' {
				Start-Process -FilePath 'https://claude.ai/api/desktop/win32/x64/setup/latest/redirect'
				return
			}
			'CliInstall' {
				if ( $script:claudeCliInstall ) { return }
			}
			'EnrollDesktop' { $client = 'claude' }
			'EnrollT3' { $client = 't3' }
			'OpenCodeInstall' {}
			default {
				throw 'Unknown app setup action.'
			}
		}
		$script:config     = Read-UiConfig
		$script:mountState = Get-AgentsMountState

		if ( -not (Test-UiCanLaunch) ) {
			throw 'Review folder access before setting up this app.'
		}

		if ( -not (Test-UiProtectionReady) ) {
			if ( $script:protectionState -eq 'Failed' ) {
				throw $script:protectionMessage
			}
			$script:pendingAppSetup = @{ Action = $Action; Policy = (Get-AgentsPolicyHash $script:config) }
			Begin-UiProtectionMonitor -Retry

			return
		}

		if ( $Action -ceq 'CliInstall' ) {
			$owner        = Get-AgentsOwner $script:config
			$registration = [guid]::Parse($owner.Id).ToString('B')
			$installer    = Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\install-claude-code.py'
			$source       = [Convert]::ToBase64String([IO.File]::ReadAllBytes($installer))
			$arguments    = '--distribution-id ' + $registration + ' -u agent --cd /home/agent --exec ' +
				'/usr/local/bin/agentswsl-launch /usr/bin/python3 -I -B -c "import base64;exec(base64.b64decode(''' + $source + '''))"'
			$script:claudeCliInstall      = Start-UiBackgroundProcess (Join-Path ([Environment]::SystemDirectory) 'wsl.exe') $arguments
			$script:claudeCliInstallError = ''
			Refresh-UiHomeApps
			Update-UiSoftwareExitAction

			return
		}

		if ( $Action -ceq 'OpenCodeInstall' ) {
			Start-UiOpenCodeInstall
			return
		}
		if ( $script:desktopEnrollment ) { return }

		$desktop = if ( $client -ceq 't3' ) {
			$script:t3DesktopState = $null
			Get-UiT3DesktopState
		} else {
			$script:claudeDesktopState = $null
			Get-UiClaudeDesktopState
		}

		if ( $desktop -cne 'Installed' ) {
			Refresh-UiHomeApps
			return
		}

		$setup      = Join-Path (Split-Path -Parent $PSScriptRoot) 'setup\Enable-AgentsSSH.ps1'
		$powerShell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
		$arguments  = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $setup + '" -App ' + $client
		$script:desktopEnrollment        = Start-UiBackgroundProcess $powerShell $arguments
		$script:desktopEnrollment.Client = $client
		$script:desktopEnrollmentErrors.Remove($client)
		Refresh-UiHomeApps
	} catch {
		Show-UiError $_.Exception.Message -Failure $_
	}
}

function Update-UiClaudeCliInstall {

	$job = $script:claudeCliInstall

	if ( -not $job -or -not $job.Process.HasExited -or -not $job.Errors.IsCompleted -or -not $job.Output.IsCompleted ) {
		return
	}

	try {
		if ( $job.Process.ExitCode -ne 0 ) {
			$script:claudeCliInstallError = 'Install failed. Try again.'
			$reason                       = $job.Errors.GetAwaiter().GetResult().Trim()

			if ( $reason ) {
				Show-UiError $reason
			}
		}
	} finally {
		$job.Process.Dispose()
		$script:claudeCliInstall = $null
	}
	Stop-UiAppProbe
	Refresh-UiHomeApps
	Start-UiAppCheck
	Update-UiSoftwareExitAction

	if ( $script:exitAfterSoftware -and -not (Test-UiInstallInProgress) ) {
		Close-UiAfterSoftware
	}
}

function Update-UiDesktopEnrollment {

	$job = $script:desktopEnrollment

	if ( -not $job -or -not $job.Process.HasExited -or -not $job.Errors.IsCompleted -or -not $job.Output.IsCompleted ) {
		return
	}

	try {
		if ( $job.Process.ExitCode -ne 0 -or -not (Test-UiSshEnrolled $job.Client) ) {
			$reason = $job.Errors.GetAwaiter().GetResult().Trim()
			$script:desktopEnrollmentErrors[$job.Client] = 'SSH setup failed. You can try again.'

			if ( $reason ) {
				Show-UiError $reason
			}
		}
	} finally {
		$job.Process.Dispose()
		$script:desktopEnrollment = $null
	}
	Refresh-UiHomeApps
}

function Start-AgentsAppProbe {
	param([string[]]$Commands, [guid]$RegistrationId = [guid]::Empty)

	$start                        = New-AgentsProcessStartInfo
	$target                       = if ( $RegistrationId -ne [guid]::Empty ) { '--distribution-id ' + $RegistrationId.ToString('B') } else { '-d agents' }
	$start.Arguments              = $target + ' -u agent --cd /home/agent --exec ' + ( Get-AgentsInventoryArguments )
	$start.RedirectStandardOutput = $start.RedirectStandardError = $true
	$start.StandardOutputEncoding = $start.StandardErrorEncoding = New-Object Text.UTF8Encoding $false
	$process                      = Start-AgentsPipeProcess $start

	try {
		$output      = $process.StandardOutput.ReadToEndAsync()
		$errorOutput = $process.StandardError.ReadToEndAsync()
		$bytes       = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Commands -Compress))
		$inputTask   = $process.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length)

		return @{
			Process   = $process
			InputTask = $inputTask
			Output    = $output
			Error     = $errorOutput
			Clock     = [Diagnostics.Stopwatch]::StartNew()
			Commands  = $Commands
		}
	} catch {
		try {
			if ( -not $process.HasExited ) {
				$process.Kill()
			}
		} finally {
			$process.Dispose()
		}
		throw
	}
}

function Get-UiAppCommands {
	param($Apps = @(Get-UiHomeApps))
	foreach ( $app in $Apps ) {
		if ( $app.Command -clike 'ssh:*' ) { continue }

		if ( $app.Command ) {
			$app.Command
		} else {
			'bash'
		}
	}
}

function Wait-UiOptionalCliInventory ([string] $Command, [string] $Revision) {
	if ( $Command -cnotin 'claude', 'opencode' -or $script:homeChecked.Contains($Command) ) { return $false }

	# A cold launch can finish the folder check before the first inventory.
	# Reuse an in-flight lookup and revalidate the workspace before dispatch.
	Start-UiAppCheck
	if ( $script:homeProbe ) {
		$script:pendingSshLaunches[$Command] = @{
			PolicyHash        = Get-AgentsPolicyHash $script:config
			WorkspaceRevision = $Revision
			Inventory         = $true
		}
	}
	return $true
}

function Complete-UiOptionalCliInventory {
	foreach ( $command in 'claude', 'opencode' ) {
		$request = $script:pendingSshLaunches[$command]
		if ( $request -and $request['Inventory'] -and
			($script:homeCheckFailed -or -not $script:homeAvailable.Contains($command)) ) {
			$script:pendingSshLaunches.Remove($command)
		}
	}
}

function Start-UiAppCheck {

	if ( $script:homeProbe -or -not (Test-UiCanLaunch) -or -not (Test-UiProtectionReady) ) {
		return
	}

	$script:claudeDesktopState = $null
	$script:t3DesktopState     = $null
	$apps                      = @(Get-UiHomeApps)
	$commands                  = @(Get-UiAppCommands $apps)
	$script:homeCheckKey       = Get-UiAppCatalogKey $apps

	try {
		$script:explicitAppRefresh = $false
		$script:homeCheckFailed    = $false
		$script:homeProbe          = Start-AgentsAppProbe $commands
		$script:homeCheckMessage   = 'Checking installed apps in WSL...'
	} catch {
		Set-UiAppCheckFailure $_.Exception.Message
	}
	Refresh-UiHomeApps
}

function Set-UiAppCheckFailure ([string]$Detail) {

	$script:homeCheckFailed  = $true
	$script:homeCheckMessage = if ( $script:homeChecked.Count ) {
		'Refresh failed. Showing the last app list. ' + $Detail
	} else {
		'Could not check installed apps. ' + $Detail
	}
}

function Get-UiAppCatalogKey ($Apps) {

	$enabled = foreach ( $item in $Apps ) {
		if ( $item.Command -cin 'ssh:claude', 'ssh:t3' ) { [string]$item.Available }
	}

	return ($Apps.Command -join ' ') + '/' + ($enabled -join '/')
}

function Stop-UiAppProbe {
	if ( $script:homeProbe ) {
		$process = $script:homeProbe.Process

		try {
			if ( -not $process.HasExited ) {
				$process.Kill()
			}
		} catch [InvalidOperationException] { } finally {
			$process.Dispose()
			$script:homeProbe = $null
		}
	}
}

function Update-UiAppProbe {

	if ( $script:pendingAppSetup ) {
		if ( -not $script:homeReady -or $script:protectionState -eq 'Failed' -or
			$script:pendingAppSetup.Policy -cne (Get-AgentsPolicyHash $script:config) ) {
			$script:pendingAppSetup = $null
		} elseif ( Test-UiProtectionReady ) {
			$action                 = $script:pendingAppSetup.Action
			$script:pendingAppSetup = $null
			Invoke-UiAppSetup $action
		}
	}

	if ( -not $script:homeReady ) {
		$script:explicitAppRefresh = $false
		Stop-UiAppProbe

		if ( $null -ne $script:homeCheckKey ) {
			$script:homeCheckKey = $null
			$script:homeChecked.Clear()
			$script:homeAvailable.Clear()
			$script:homeProfileIssues.Clear()
			$script:homeCheckMessage = ''
			$script:homeCheckFailed  = $false
			Refresh-UiHomeApps
		}

		return
	}

	if ( $script:protectionState -eq 'Failed' ) {
		$script:explicitAppRefresh = $false
	}
	$job = $script:homeProbe

	if ( $job ) {
		try {
			if ( $job.Clock.Elapsed.TotalSeconds -gt 45 ) {
				throw 'The lookup timed out. Select Refresh to try again.'
			}

			if ( $job['InputTask'] ) {
				if ( -not $job.InputTask.IsCompleted ) { return }

				[void]$job.InputTask.GetAwaiter().GetResult()
				$job.Process.StandardInput.Close()
				$job.InputTask = $null
			}

			if ( -not $job.Process.HasExited -or -not $job.Output.IsCompleted -or -not $job.Error.IsCompleted ) {
				return
			}

			if ( $job.Process.ExitCode -ne 0 ) {
				throw ('WSL could not look up the apps. ' + $job.Error.GetAwaiter().GetResult().Trim())
			}
			$data = $job.Output.GetAwaiter().GetResult() | ConvertFrom-Json

			if ( $data.available -isnot [array] -or $data.profileIssues -isnot [pscustomobject] ) {
				throw 'WSL returned an incomplete app inventory.'
			}
			# Publish only a complete inventory. Invalid or interrupted replies leave the last one intact.
			$checked   = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
			$available = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
			$issues    = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)

			foreach ( $name in $job.Commands ) {
				[void]$checked.Add($name)
			}

			foreach ( $name in $data.available ) {
				if ( $name -isnot [string] -or -not $checked.Contains($name) ) {
					throw 'WSL returned an unexpected app name.'
				}
				[void]$available.Add($name)
			}

			foreach ( $issue in $data.profileIssues.PSObject.Properties ) {
				if ( $issue.Name -cnotin @('grok-build', 'antigravity') -or -not $available.Contains($issue.Name) -or
					$issue.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($issue.Value) ) {
					throw 'WSL returned an invalid editor profile result.'
				}

				if ( (Test-AgentsHeadless $script:config) -or ($issue.Name -ceq 'antigravity' -and (Test-UiNativeAntigravity)) ) {
					continue
				}

				if ( $issue.Name -ceq 'grok-build' -and (Test-UiSshEnrolled 'grok-build') ) {
					continue
				}

				$issues[$issue.Name] = $issue.Value
			}
			$script:homeChecked       = $checked
			$script:homeAvailable     = $available
			$script:homeProfileIssues = $issues
			$script:homeCheckMessage  = ''
			$script:homeCheckFailed   = $false
		} catch {
			Set-UiAppCheckFailure $_.Exception.Message
		}
		Stop-UiAppProbe
		Complete-UiOptionalCliInventory
		Refresh-UiHomeApps -RefreshIcons
	}
	$warmHome = $script:config['KeepWarm'] -and $script:form.Visible -and $script:tabs.SelectedTab.Name -eq 'Home'

	if ( (Test-UiProtectionReady) -and ($script:explicitAppRefresh -or
		($warmHome -and $script:homeCheckKey -cne (Get-UiAppCatalogKey @(Get-UiHomeApps)))) ) {
		Start-UiAppCheck
	}
}
