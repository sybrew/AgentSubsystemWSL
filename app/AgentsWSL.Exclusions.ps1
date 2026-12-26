# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

param( [hashtable] $MonitorControl )

function Close-AgentsExclusionWatch ( $State ) {

	if ( $State.Watcher ) { $State.Watcher.Dispose() }
	$State.Watcher  = $null
	$State.Identity = ''
	$State.Session  = ''
}

function New-AgentsExclusionWatch ( [string[]] $Roots ) {
	return [AgentsWSLExclusionWatcher]::new( $Roots )
}

function Sync-AgentsExclusionWatch ( $State, $Control ) {

	# Leave the worker mutex available to setup, shutdown and folder edits.
	# Return the delay before the next health check, in seconds.
	if ( $Control.Paused -or (Test-AgentsWorkerActive) ) { return 3 }

	$path   = Get-AgentsConfigPath
	$config = Import-PowerShellDataFile -LiteralPath $path

	if ( -not $config['HiddenGlobs'] -or (-not $State.Watcher -and -not (Test-AgentsWorkspaceRunning)) ) {
		Close-AgentsExclusionWatch $State

		return 15
	}

	$owner = Get-AgentsWorkspaceOwner $path -RequireVerified
	$roots = [ordered]@{}

	foreach ( $entry in @((Get-AgentsInboxEntry $config)) + @($config.Folders) ) {
		# Watch the same volume-bound source as the guest. Never follow a
		# replacement disk just because it has the original drive letter.
		if ( -not (Test-AgentsVolumeMatch $entry) ) { continue }
		$source = Get-AgentsMountSource $entry

		if ( [IO.Directory]::Exists( $source ) ) { $roots.Add( $source, $entry.Mount ) }
	}

	if ( -not $roots.Count ) {
		Close-AgentsExclusionWatch $State

		return 15
	}

	$identity = @($owner.Id, (Get-AgentsPolicyHash $config), ($roots.Values -join [char]10)) -join '|'

	if ( $identity -cne $State.Identity ) {
		Close-AgentsExclusionWatch $State
		$State.Watcher  = New-AgentsExclusionWatch ( [string[]] $roots.Keys )
		$State.Identity = $identity
		$State.Session  = [guid]::NewGuid().ToString( 'N' )
	}

	$policy = Get-AgentsGuestPolicyArguments $config

	$pairs = $State.Watcher.Snapshot()

	if ( $null -eq $pairs ) {
		# Lost events require a new session and a guest reconciliation.
		Close-AgentsExclusionWatch $State

		return 1
	}

	$changes = [Collections.Generic.List[string[]]]::new()

	foreach ( $pair in $pairs ) {
		$changes.Add( [string[]] @( $roots[$pair[0]], $pair[1] ) )
	}

	$message = @{
		session = $State.Session
		roots   = [string[]] $roots.Values
		changes = $changes.ToArray()
	}
	$json    = ConvertTo-Json -InputObject $message -Depth 4 -Compress
	$batch   = [Convert]::ToBase64String( [Text.Encoding]::UTF8.GetBytes( $json ) )
	$values  = @($owner.Token, $policy.Fstab, $policy.Globs, $policy.Roots, $batch)

	# Drive discovery can stall when a device disappears. Check the running
	# inventory immediately before dispatch, after preparing the batch.
	if ( -not (Test-AgentsWorkspaceRunning) ) {
		Close-AgentsExclusionWatch $State

		return 15
	}

	if ( $Control.Paused -or $Control.Stop.IsCancellationRequested -or (Test-AgentsWorkerActive) ) {
		if ( $changes.Count ) { Close-AgentsExclusionWatch $State }

		return 3
	}

	try {
		$reply = Invoke-AgentsGuest watch $values -RegistrationId ([guid]$owner.Id) -TimeoutSeconds 90 -CancellationToken $Control.Stop.Token -PassThru
		$State.IndexDue = $reply -ceq 'index'
	} catch {
		if ( $_.Exception.Data['WslExitCode'] -ne 76 ) { throw }

		# Older installations still have their original periodic scanner.
		Close-AgentsExclusionWatch $State

		return 600
	}

	return 70
}

function Invoke-AgentsExclusionMonitor ( $Control ) {

	$state    = @{ Watcher = $null; Identity = ''; Session = ''; IndexDue = $false }
	$bridge   = $null
	$retry    = 0
	$clock    = [Diagnostics.Stopwatch]::StartNew()
	$due      = 0
	$revision = ''

	try {
		do {
			# Attach early during boot, or for a reconciliation requested by
			# the guest. Don't keep an otherwise idle distro alive for the tray.
			$wanted = -not $Control.PowerBusy -and ($Control.Active -or ($state.IndexDue -and $state.Watcher))
			if ( $bridge -and (-not $wanted -or $bridge.Pending.IsCompleted) ) {
				Stop-AgentsIndexBridge $bridge
				$bridge = $null
				$retry  = $clock.Elapsed.TotalSeconds + 2
			}
			if ( $wanted -and -not $bridge -and $clock.Elapsed.TotalSeconds -ge $retry ) {
				$bridge = Start-AgentsIndexBridge
			}
			if ( $Control.Paused ) { continue }

			try {
				if ( $clock.Elapsed.TotalSeconds -lt $due -and $Control.Revision -ceq $revision -and
					-not ($state.Watcher -and $state.Watcher.Pending) ) { continue }

				$revision = $Control.Revision
				$delay    = Sync-AgentsExclusionWatch $state $Control
			} catch {
				# An unacknowledged batch might be lost. The guest watchdog
				# resumes full checks when renewals stop, including on old installs.
				Close-AgentsExclusionWatch $state
				$delay = 15
			}
			$due = $clock.Elapsed.TotalSeconds + $delay
		} while ( -not $Control.Stop.Token.WaitHandle.WaitOne( 1500 ) )
	} finally {
		if ( $bridge ) { Stop-AgentsIndexBridge $bridge }
		Close-AgentsExclusionWatch $state
	}
}

if ( $MonitorControl ) {
	$ErrorActionPreference = 'Stop'
	$script:DistroName     = 'agents'
	. (Join-Path $PSScriptRoot 'AgentsWSL.Portable.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.Apply.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.WorkspacePower.ps1')
	Invoke-AgentsExclusionMonitor $MonitorControl

	return
}

$script:exclusionMonitor = $null

function Stop-UiExclusionMonitor ( [switch] $Exiting ) {

	$job = $script:exclusionMonitor

	if ( -not $job ) { return }
	$job.Control.Stop.Cancel()

	# A guest operation can still be in flight. Never hold the window open
	# waiting for WSL. On a settings change the next tick reaps the worker.
	if ( -not $job.Pending.IsCompleted -and
		(-not $Exiting -or -not $job.Pending.AsyncWaitHandle.WaitOne( 100 )) ) { return }

	try { [void] $job.Pipeline.EndInvoke( $job.Pending ) } catch { }
	$job.Pipeline.Dispose()
	$job.Control.Stop.Dispose()
	$script:exclusionMonitor = $null
}

function Update-UiExclusionMonitor {

	$job = $script:exclusionMonitor

	if ( -not $script:config['HiddenGlobs'] -or ($job -and $job.Pending.IsCompleted) ) {
		Stop-UiExclusionMonitor

		return
	}

	$power  = [bool]($script:workspacePowerJob -or $script:wslShutdownJob)
	$paused = [bool]($power -or $script:mountBusy -or $script:mountChangeQueued)

	if ( $job ) {
		$job.Control.Active    = [bool] $script:protectionProcess
		$job.Control.PowerBusy = $power
		$job.Control.Paused   = $paused
		$job.Control.Revision = $script:settingsRevision

		return
	}

	if ( $paused ) { return }

	# File handles, drive checks and WSL calls belong to one background
	# runspace. It continues when the window is hidden or minimized.
	$control = [hashtable]::Synchronized( @{
		Active    = [bool] $script:protectionProcess
		PowerBusy = $false
		Stop     = [Threading.CancellationTokenSource]::new()
		Paused   = $false
		Revision = $script:settingsRevision
	} )
	$pipeline = [PowerShell]::Create()

	try {
		$worker  = Join-Path $PSScriptRoot 'AgentsWSL.Exclusions.ps1'
		[void] $pipeline.AddCommand( $worker ).AddParameter( 'MonitorControl', $control )
		$pending = $pipeline.BeginInvoke()
		$script:exclusionMonitor = @{ Control = $control; Pipeline = $pipeline; Pending = $pending }
	} catch {
		$pipeline.Dispose()
		$control.Stop.Dispose()
	}
}
