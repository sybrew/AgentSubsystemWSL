# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# These are choices made during this launcher session. Keep the saved startup preference intact.
$script:workspacePowerJob       = $null
$script:workspaceAutoStartPaused = $false
$script:workspacePowerHold      = $false

function Get-UiWorkspacePowerState {
	param([switch]$ForSetup)

	# A deferred inventory may wait indefinitely for the Software tab to reopen.
	# Setup can discard that read. The new window obtains a fresh inventory.
	$deferred = $script:softwareDeferredAction -and (-not $ForSetup -or $script:softwareDeferredAction -ne 'Inventory')
	if ( $script:workspacePowerJob -or $script:wslShutdownJob -or $script:mountBusy -or $script:mountProcess -or
		(Get-Variable serviceJob -Scope Script -ValueOnly -ErrorAction SilentlyContinue) -or
		$script:mountChangeQueued -or $script:waitingForExplorer -or $script:displayModeJob -or
		($script:softwareJob -and -not (Test-UiBackgroundPublisherCheck)) -or $script:softwareBatch -or $deferred -or
		$script:pendingSshLaunches.Count -or $script:editorLaunchJobs.Count -or $script:workspaceSyncJob -or $script:pendingAppSetup -or
		$script:desktopEnrollment -or $script:claudeCliInstall -or (Test-UiExternalWorker) ) {
		return 'Busy'
	}

	if ( $script:vmObserved -in 'Offline', 'Online' ) { return $script:vmObserved }
	return 'Unknown'
}

function Start-UiWorkspacePowerWorker ([string]$Action) {
	$entry     = Join-Path (Split-Path -Parent $PSScriptRoot) 'AgentsWSL.ps1'
	$arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -WorkspacePower {1}' -f $entry, $Action
	return Start-UiBackgroundProcess (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe') $arguments
}

function Invoke-UiWorkspacePower {
	param([ValidateSet('Start', 'Stop', 'Restart')][string]$Action)

	$expected = if ( $Action -eq 'Start' ) { 'Offline' } else { 'Online' }
	if ( (Get-UiWorkspacePowerState) -ne $expected ) {
		Set-UiStatus 'Workspace state changed. Open the power menu again.' 'Info'
		return
	}

	if ( $Action -ne 'Start' ) {
		$title = if ( $Action -eq 'Stop' ) { 'Shut down agents?' } else { 'Restart agents?' }
		if ( -not (Confirm-UiAction 'This closes terminals, SSH connections and running jobs in agents. Other WSL distros keep running.' $title) ) { return }
		# Timers continue running while the confirmation dialog is open.
		if ( (Get-UiWorkspacePowerState) -ne $expected ) {
			Set-UiStatus 'Workspace state changed. Open the power menu again.' 'Info'
			return
		}
	}

	Start-UiWorkspacePowerAction $Action
}

function Start-UiWorkspacePowerAction {
	param([ValidateSet('Start', 'Stop', 'Restart')][string]$Action, [switch]$ExitAfterStop)

	try {
		Stop-UiBackgroundPublisherCheck
		$job = Start-UiWorkspacePowerWorker $Action
		$job.Action        = $Action
		$job.ExitAfterStop = $ExitAfterStop.IsPresent -and $Action -eq 'Stop'
		$script:workspacePowerJob = $job
		Reset-UiServiceInventory
		$script:workspaceAutoStartPaused = $true
		$script:workspacePowerHold = $false
		$script:explicitAppRefresh = $false
		Stop-UiAppProbe
		Stop-UiProtectionMonitor
		Stop-UiVmInventory
		Stop-AgentsTelemetry -KeepHistory
		Update-UiAvailability
		$message = switch ($Action) {
			Start   { 'Starting agents...' }
			Stop    { 'Shutting down agents...' }
			Restart { 'Restarting agents...' }
		}
		Set-UiStatus $message 'Busy'
	} catch {
		if ( $ExitAfterStop -and -not $script:workspacePowerJob ) {
			Confirm-UiExitWithoutStop 'The shutdown worker could not start.'
			return
		}
		Show-UiError $_.Exception.Message -Failure $_ -Operation 'Workspace power'
	}
}

function Update-UiWorkspacePower {
	$job = $script:workspacePowerJob
	if ( -not $job -or -not $job.Process.HasExited -or -not $job.Errors.IsCompleted -or -not $job.Output.IsCompleted ) { return }
	$stopped = $false

	try {
		$script:workspacePowerJob = $null
		$script:vmRefreshAt = 0.0
		$script:vmObserved = 'Unknown'
		if ( $job.Process.ExitCode -ne 0 ) {
			$detail = $job.Errors.GetAwaiter().GetResult().Trim()
			if ( -not $detail ) { $detail = 'WSL did not confirm the requested operation.' }
			throw $detail
		}
		if ( $job.Action -eq 'Stop' ) {
			$script:vmObserved = 'Offline'
			$stopped = $true
			Set-UiStatus 'Agents shut down.' 'Ready'
		} else {
			$id = [guid]::Empty
			if ( -not [guid]::TryParse($job.Output.GetAwaiter().GetResult().Trim(), [ref]$id) -or $id -eq [guid]::Empty ) {
				throw 'WSL did not confirm the workspace registration.'
			}
			$script:vmObserved = 'Online'
			Begin-UiProtectionMonitor -Retry -RegistrationId $id
			if ( -not $script:protectionProcess ) {
				throw 'Agents started, but folder readiness could not be monitored. Use Refresh on Home to try again.'
			}
			$script:workspaceAutoStartPaused = $false
			$script:workspacePowerHold = $true
			$message = if ( $job.Action -eq 'Restart' ) { 'Agents restarted.' } else { 'Agents started.' }
			Set-UiStatus $message 'Ready'
		}
	} catch {
		Set-UiStatus $_.Exception.Message 'Error'
	} finally {
		Close-UiEditorLaunchJob $job
		Update-UiAvailability
	}

	if ( $job['ExitAfterStop'] ) {
		if ( $stopped ) {
			Close-UiLauncher
		} else {
			Confirm-UiExitWithoutStop 'WSL could not confirm that agents stopped.'
		}
	}
}
