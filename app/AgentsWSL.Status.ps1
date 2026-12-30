# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# VM status describes the running distro. Folder status describes the last
# permission check. Action feedback shares the space after the VM indicator.
$script:statusRow          = $null
$script:actionText         = ''
$script:homeStatusText     = ''
$script:homeStatusKind     = 'Info'
$script:serviceStatusText  = ''
$script:serviceStatusKind  = 'Info'
$script:statusClock        = [Diagnostics.Stopwatch]::new()
$script:mountPhase         = ''
$script:phaseStamp         = 0L
$script:vmInventory        = $null
$script:vmObserved         = 'Unknown'
$script:vmRefreshAt        = 0.0
$script:vmWorkerResponseAt = [double]::NegativeInfinity

function Set-UiVmIndicator ([string]$State) {
	switch ( $State ) {
		'Online'     {
		$script:statusRow.SetVm('VM online', 'The agents distro is running.', 'Ready')
	}
		'Offline'    {
		$script:statusRow.SetVm('VM offline', 'The agents distro is stopped.', 'Error')
	}
		'Booting'    {
		$script:statusRow.SetVm('Booting VM', 'Waiting for the agents distro to respond.', 'Busy')
	}
		'Connecting' {
		$script:statusRow.SetVm('Connecting to VM', 'Waiting for the first response from the agents distro.', 'Busy')
	}
		'Restarting' {
		$script:statusRow.SetVm('Restarting VM', 'The agents distro is restarting.', 'Busy')
	}
		'Stopping'   {
		$script:statusRow.SetVm('Stopping VM', 'Waiting for the agents distro to stop.', 'Busy')
	}
		default      {
		$script:statusRow.SetVm('VM status unknown', 'The running state of the agents distro has not been confirmed.', 'Info')
	}
	}
}

function Stop-UiVmInventory {

	Close-AgentsWslReader $script:vmInventory
	$script:vmInventory = $null
}

function Register-UiWorkerResponse ([datetime]$WrittenUtc) {

	# Applying and checking are reported after a successful guest command.
	# An already old receipt is not evidence that the guest is still running.
	$age = [Math]::Max(0, ([datetime]::UtcNow - $WrittenUtc).TotalSeconds)

	if ( $age -ge 5 ) { return }

	Stop-UiVmInventory
	$script:vmWorkerResponseAt = (Get-AgentsTelemetrySeconds) - $age
	$script:vmObserved         = 'Online'
	$script:vmRefreshAt        = $script:vmWorkerResponseAt + 5
}

function Update-UiVmStatus {

	if ( -not $script:form.Visible -or $script:form.WindowState -eq 'Minimized' ) {
		Stop-UiVmInventory
		$script:vmRefreshAt = 0.0
		$script:vmObserved  = 'Unknown'

		return
	}

	if ( $script:workspacePowerJob ) {
		$phase = switch ($script:workspacePowerJob.Action) {
			Start   { 'Booting' }
			Stop    { 'Stopping' }
			Restart { 'Restarting' }
		}
		Set-UiVmIndicator $phase
		return
	}

	$now = Get-AgentsTelemetrySeconds

	if ( $script:wslShutdownJob -or $script:mountPhase -in 'Restarting', 'Booting' ) {
		Stop-UiVmInventory
		$script:vmRefreshAt = 0.0
		$script:vmObserved  = 'Unknown'

		if ( $script:wslShutdownJob ) {
			Set-UiVmIndicator 'Stopping'
		} else {
			Set-UiVmIndicator $script:mountPhase
		}

		return
	}

	$monitor = $script:protectionProcess

	if ( ($monitor -and $monitor.Received -and -not $monitor.Process.HasExited -and
			$monitor.Clock.Elapsed.TotalSeconds - $monitor.LastSeen -lt 7) -or $script:telemetryState -eq 'Running' ) {
		Stop-UiVmInventory
		$script:vmObserved  = 'Online'
		$script:vmRefreshAt = $now + 5
	} elseif ( $script:telemetryState -eq 'Stopped' -and $now -lt $script:telemetryRetryAt -and
			$script:telemetryListedAt -gt $script:vmWorkerResponseAt ) {
		Stop-UiVmInventory
		$script:vmObserved  = 'Offline'
		$script:vmRefreshAt = $script:telemetryRetryAt
	} elseif ( -not $script:telemetryJob -or $script:vmInventory ) {
		# With no heartbeat or resource sample, ask Windows to list running
		# distros. This asynchronous host query never opens a guest session.
		try {
			if ( -not $script:vmInventory -and $now -ge $script:vmRefreshAt ) {
				$script:vmInventory = New-AgentsTelemetryJob
			}
			$job = $script:vmInventory

			if ( $job -and $job.Pending.IsCompleted -and $job.Process.HasExited ) {
				$script:vmObserved = if ( Test-AgentsRunningInventory $job ) { 'Online' } else { 'Offline' }
				Stop-UiVmInventory
				$script:vmRefreshAt = $now + 15
			} elseif ( $job -and $now - $job.LastSeen -gt 10 ) {
				throw 'WSL inventory timed out.'
			}
		} catch {
			Stop-UiVmInventory
			$script:vmObserved  = 'Unknown'
			$script:vmRefreshAt = $now + 15
		}
	}
	$connecting = $monitor -and -not $monitor.Received

	if ( $script:vmObserved -eq 'Offline' -and ($connecting -or ($script:mountProcess -and -not $script:mountPhase)) ) {
		Set-UiVmIndicator 'Booting'
	} elseif ( $connecting -and $script:vmObserved -eq 'Unknown' ) {
		Set-UiVmIndicator 'Connecting'
	} else {
		Set-UiVmIndicator $script:vmObserved
	}
}

function Set-UiStatus {
	param([string]$Text, [string]$Kind = 'Info')

	if ( -not $script:statusRow ) { return }

	$script:actionText = $Text

	if ( $Text ) {
		$script:statusRow.SetAction($Text, $Text, $Kind)
	} else {
		Update-UiHomeStatus
	}
	$script:statusClock.Reset()

	if ( $Text -and $Kind -ne 'Busy' ) {
		$script:statusClock.Start()
	}
}

function Update-UiHomeStatus {

	if ( -not $script:statusRow -or $script:actionText ) { return }

	if ( $script:homeStatusText -and $script:tabs.SelectedTab -and $script:tabs.SelectedTab.Name -ceq 'Home' ) {
		$script:statusRow.SetAction($script:homeStatusText, $script:homeStatusText, $script:homeStatusKind)
	} elseif ( $script:serviceStatusText -and $script:tabs.SelectedTab -and $script:tabs.SelectedTab.Name -ceq 'Servers' ) {
		$script:statusRow.SetAction( $script:serviceStatusText, $script:serviceStatusText, $script:serviceStatusKind )
	} else {
		$script:statusRow.SetAction('', '', 'Info')
	}
}

function Update-UiStatusTimeout {

	if ( -not $script:statusClock.IsRunning -or $script:statusClock.Elapsed.TotalSeconds -lt 12 ) {
		return
	}

	$row     = $script:statusRow
	$hovered = $row.Visible -and $row.ClientRectangle.Contains($row.PointToClient([Windows.Forms.Cursor]::Position))

	if ( -not ($row.ContainsFocus -or $hovered) ) {
		Set-UiStatus ''
	}
}

function Set-UiResourceStatus {
	param([string]$State, [string]$Text, [string]$Detail)

	if ( -not $script:statusRow ) { return }

	$kind = switch ( $State ) {
		'Starting'    { 'Busy' }
		'Stopping'    { 'Busy' }
		'Running'     { 'Ready' }
		'Unavailable' { 'Warning' }
		default       { 'Info' }
	}
	$script:statusRow.SetResource($Text, $Detail, $kind)
}

function Update-UiFolderStatus ([bool]$PolicyMatches, [switch]$ExternalWorker) {

	$state = $script:mountState
	$retry = 'Choose Retry folder check on the Folder access tab.'

	if ( $script:mountChangeQueued ) {
		if ( $script:wslShutdownJob ) {
			$script:statusRow.SetFolder(
				'After WSL shutdown',
				'Folder changes will be checked when WSL finishes shutting down.',
				'Busy'
			)
		} elseif ( $script:waitingForExplorer ) {
			$script:statusRow.SetFolder(
				'Opening Explorer folder',
				'Queued folder additions will resume after the Explorer launch.',
				'Busy'
			)
		} elseif ( $script:mountProcess -or $ExternalWorker -or (Test-UiExternalWorker) ) {
			$script:statusRow.SetFolder(
				'Latest change queued',
				'Your latest folder edit takes priority when it is safe to switch. A restart or a mount update already being committed has to finish first.',
				'Busy'
			)
		} else {
			$script:statusRow.SetFolder(
				'Folder changes pending',
				'AgentSubSystem will compare the latest folder settings with the last completed check on its next status update.',
				'Busy'
			)
		}
	} elseif ( $script:mountPhase -eq 'Exclusions' ) {
		$script:statusRow.SetFolder(
			'Applying filename exclusions',
			'WSL looks for names matching your Filename exclusions in shared folders and the inbox. Matching files and folders can still be listed. Apps cannot open their contents.',
			'Busy'
		)
	} elseif ( $script:mountPhase -eq 'NewExclusions' ) {
		$script:statusRow.SetFolder(
			'Checking new folders',
			'WSL scans only the new folders and blocks access to the contents of matching files and folders before sharing.',
			'Busy'
		)
	} elseif ( $script:mountPhase -eq 'Adding' ) {
		$script:statusRow.SetFolder(
			'Adding folders',
			'WSL is attaching the new folders and checking their access. Existing sessions stay open.',
			'Busy'
		)
	} elseif ( $script:mountPhase -eq 'Removing' ) {
		$script:statusRow.SetFolder(
			'Removing folders',
			'WSL is releasing the removed folders and verifying the remaining mounts.',
			'Busy'
		)
	} elseif ( $script:mountPhase -eq 'ChangingAccess' ) {
		$script:statusRow.SetFolder(
			'Changing folder access',
			'WSL is applying the new access level in the running distro. Verified access updates after the permission check succeeds.',
			'Busy'
		)
	} elseif ( $script:mountPhase -eq 'Checking' ) {
		$script:statusRow.SetFolder(
			'Checking folder access',
			'WSL is testing the folder permissions of the Linux agent.',
			'Busy'
		)
	} elseif ( $script:mountPhase -in 'Restarting', 'Booting' ) {
		$script:statusRow.SetFolder(
			'Folder check pending',
			'The folder check begins when the agents distro responds.',
			'Info'
		)
	} elseif ( $script:mountPhase -eq 'Installing' ) {
		$script:statusRow.SetFolder(
			'Setting up software',
			'The folder update is installing software before its final checks.',
			'Busy'
		)
	} elseif ( $script:mountProcess -or $script:mountPhase -eq 'Applying' ) {
		$script:statusRow.SetFolder(
			'Applying folder settings',
			'The folder update is preparing the requested permissions.',
			'Busy'
		)
	} elseif ( $script:mountBusy ) {
		$script:statusRow.SetFolder(
			'Sandbox update in progress',
			'Another operation is using the sandbox. The launcher will refresh folder status when it finishes.',
			'Busy'
		)
	} elseif ( $state.Status -eq 'Failed' ) {
		$script:statusRow.SetFolder('Folder check failed', ("WSL could not verify folder permissions. See %LOCALAPPDATA%\AgentsWSL\apply.log for worker details. " + $retry), 'Error')
	} elseif ( $state.Status -eq 'Pending' ) {
		$script:statusRow.SetFolder('Folder update incomplete', ("The previous update did not finish. " + $retry), 'Warning')
	} elseif ( -not $PolicyMatches ) {
		$script:statusRow.SetFolder(
			'Folder access needs a check',
			'WSL has no completed check for the current settings. Review Folder access and choose Verify changes.',
			'Info'
		)
	} elseif ( $script:pendingFolderMounts.Count ) {
		$script:statusRow.SetFolder(
			'Folders pending',
			'Available shares are ready. WSL automatically mounts and verifies each missing project or inbox when its Windows folder becomes available.',
			'Info'
		)
	} else {
		$caption = 'Folder access checked'
		$detail = 'WSL checked folder permissions. For individual results, see Verified access on the Folder access tab.'
		if ( $state.PSObject.Properties['RestartedDistro'] -and $state.RestartedDistro ) {
			$caption = 'Verified after restart'
			$detail = 'Folder access is verified. If Grok Build no longer shows your files, press Ctrl+Shift+P in that window and choose Developer: Reload Window.'
		}

		if ( $state.PSObject.Properties['CheckedUtc'] ) {
			# ConvertFrom-Json may already have converted the ISO timestamp to a
			# UTC DateTime. Formatting it as plain text first loses its offset.
			$stamp   = $state.CheckedUtc
			$checked = [DateTimeOffset]::MinValue

			if ( $stamp -is [datetime] -or $stamp -is [DateTimeOffset] ) {
				$checked = [DateTimeOffset]$stamp
			} elseif ( -not [DateTimeOffset]::TryParse([string]$stamp, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$checked) ) {
				$checked = $null
			}

			if ( $null -ne $checked ) {
				$detail += [Environment]::NewLine + 'Checked ' + $checked.ToLocalTime().ToString( 'g' ) + '.'
			}
		}
		$script:statusRow.SetFolder($caption, $detail, 'Ready')
	}
}
