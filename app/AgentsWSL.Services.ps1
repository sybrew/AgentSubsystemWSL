# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

$script:serviceJob        = $null
$script:servicesView      = $null
$script:servicePageActive = $false
$script:serviceRefreshAt  = 0.0
$script:serviceSnapshot   = $null
$script:serviceMonitor    = $null
$script:serviceTimer      = $null

function Test-UiServiceUrl ( [string] $Address ) {
	return $Address -cmatch '\Ahttp://127\.0\.0\.1:([1-9][0-9]{3,4})/\z' -and [int] $Matches[1] -ge 1024 -and [int] $Matches[1] -le 65535
}

function New-UiServiceLogin ( $Result ) {
	# Keep the short-lived login out of URLs, diagnostic logs and the clipboard.
	if ( -not (Test-UiServiceUrl $Result.url) -or $Result.user -cnotmatch '\Aview(?:agents|ass)[a-f0-9]{16}w[1-8]\z' -or
		$Result.password -cnotmatch '\A[a-f0-9]{36}\z' ) { throw 'Invalid inspection details.' }
	$dialog = [AgentsWSL.MonitorAwareForm]::new()

	try {
		$dialog.SuspendLayout()
		Initialize-UiHomeDialog $dialog 'Inspect database'
		$layout = New-UiHomeDialogLayout
		$dialog.Controls.Add($layout)
		$list = New-UiSettingsList $layout
		$purpose = New-UiLabel 'Sign in to phpMyAdmin with this read-only account. Access expires in 10 minutes.'
		Add-UiLine $list $purpose
		$dialog.Tag = @{
			List = $list; Feedback = $purpose; Purpose = $purpose.Text
			Resized = $false; Fitting = $false
		}

		foreach ( $field in 'User', 'Password' ) {
			$label = New-UiLabel $field
			$label.Margin = [Windows.Forms.Padding]::new(0, 16, 0, 6)
			Add-UiLine $list $label
			$box = [Windows.Forms.TextBox]::new()
			$box.AccessibleName = $field
			$box.ReadOnly = $true
			$box.Dock = 'Top'
			$box.Text = $Result.$field
			$box.Add_Enter({ param($sender, $eventArgs) $sender.SelectAll() })
			Add-UiLine $list ( [AgentsWSL.TextEditorFrame]::new( $box, 1 ) )
		}
		$actions = New-UiHomeDialogActions
		$close = New-UiButton 'Close' 'CloseLogin'
		$open = New-UiButton 'Open phpMyAdmin' 'OpenInspector'
		Set-UiHomeDialogActionStyle $close -Trailing
		Set-UiHomeDialogActionStyle $open
		$close.DialogResult = 'Cancel'
		$open.Tag = $Result.url
		$open.Add_Click({ param($sender, $eventArgs) Open-UiAboutLink $sender.Tag })
		$actions.Controls.AddRange(@($close, $open))
		Add-UiLine $layout $actions
		$dialog.CancelButton = $close
		Register-UiSettingsLayout $dialog
		$dialog.DarkTitleBar = (Get-UiThemeMode) -eq 'Dark'
		[AgentsWSL.AppTheme]::Apply($dialog, $dialog.DarkTitleBar)
		$dialog.ResumeLayout($true)
		return $dialog
	} catch {
		$dialog.Dispose()
		throw
	}
}

function Show-UiServiceLogin ( $Result ) {
	$dialog = New-UiServiceLogin $Result
	try {
		[void] $dialog.ShowDialog($script:form)
	} finally {
		$dialog.Dispose()
	}
}

function Get-UiServiceDestination ( $Options ) {
	$picker = [Windows.Forms.SaveFileDialog]::new()
	try {
		$picker.Title    = 'Export to a new SQL file'
		$picker.Filter   = 'SQL dump (*.sql)|*.sql'
		$picker.FileName = "agents$($Options.Session)w$($Options.Worker).sql"
		$picker.OverwritePrompt = $false
		if ( $picker.ShowDialog($script:form) -ne 'OK' ) { return }
		if ( [IO.File]::Exists($picker.FileName) ) { throw 'Choose a new file to keep your previous export.' }
		return $picker.FileName
	} finally {
		$picker.Dispose()
	}
}

function New-UiServiceReader ( [switch] $Watch ) {

	# Reuse the worker's ownership check and tool probe without starting
	# Windows PowerShell for each inventory. Only Refresh runs in-process.
	$channel = [hashtable]::Synchronized( @{
		Stop   = [Threading.CancellationTokenSource]::new()
		Watch  = $Watch.IsPresent
		Latest = $null
	} )
	$pipeline = [PowerShell]::Create()

	try {
		$worker = Join-Path $PSScriptRoot 'AgentsWSL.ServiceWorker.ps1'
		[void] $pipeline.AddCommand( $worker ).AddParameter( 'Action', 'Refresh' ).AddParameter( 'Reader', $channel )
		$pending = $pipeline.BeginInvoke()

		return @{ Pipeline = $pipeline; Pending = $pending; Channel = $channel }
	} catch {
		$pipeline.Dispose()
		$channel.Stop.Dispose()
		throw
	}
}

function Close-UiServiceReader ( $Job ) {

	$Job.Pipeline.Dispose()
	$Job.Channel.Stop.Dispose()
}

function Stop-UiServiceMonitor ( [switch] $Exiting ) {

	$job = $script:serviceMonitor
	if ( -not $job ) { return }
	$job.Channel.Stop.Cancel()

	# The UI never waits for a guest lock, slow boot or interrupted pipe.
	if ( -not $job.Pending.IsCompleted -and
		( -not $Exiting -or -not $job.Pending.AsyncWaitHandle.WaitOne( 100 ) ) ) { return }

	try { [void] $job.Pipeline.EndInvoke( $job.Pending ) } catch { }
	Close-UiServiceReader $job
	$script:serviceMonitor = $null
}

function Update-UiServiceMonitor {

	$job = $script:serviceMonitor

	if ( $job -and $job.Channel.Stop.IsCancellationRequested ) {
		Stop-UiServiceMonitor
		return
	}

	if ( -not $script:servicePageActive -or $script:serviceJob -or $script:quitting -or
		$script:exitAfterSoftware -or $script:vmObserved -ne 'Online' ) { return }

	# Don't move a target while the user is choosing an action.
	if ( -not $script:form.Enabled -or $script:servicesView.Keep.DroppedDown -or
		$script:servicesView.Delete.ContextMenuStrip.Visible ) { return }

	try {
		if ( -not $job ) {
			if ( ( Get-AgentsTelemetrySeconds ) -ge $script:serviceRefreshAt ) {
				$script:serviceMonitor = New-UiServiceReader -Watch
				if ( -not $script:servicesView.Ready ) { Set-UiServicesView -Message 'Checking environments...' }
			}
			return
		}

		if ( $job.Pending.IsCompleted ) {
			# Missing or outdated tools return a single inventory, with no
			# stream to keep alive. Do not retry the same probe every tick.
			$script:serviceMonitor = $null
			try {
				$json = [string] $job.Pipeline.EndInvoke( $job.Pending )[0]
				$script:serviceRefreshAt = ( Get-AgentsTelemetrySeconds ) + 30
			} finally {
				Close-UiServiceReader $job
			}
			if ( -not $json ) { throw 'Server monitor ended unexpectedly.' }
		} else {
			$json = $job.Channel.Latest
		}

		# No repaint on heartbeats or a quick return to an unchanged page.
		if ( -not $json -or [object]::ReferenceEquals( $json, $script:serviceSnapshot ) -or
			$json -ceq $script:serviceSnapshot ) { return }
		$result = $json | ConvertFrom-Json -ErrorAction Stop
		if ( -not $result.PSObject.Properties['Rows'] ) { throw 'Missing environment list.' }
		Set-UiServiceInventory $result
		$script:serviceSnapshot = $json
	} catch {
		Stop-UiServiceMonitor
		$script:serviceSnapshot = $null
		$script:serviceRefreshAt = ( Get-AgentsTelemetrySeconds ) + 10
		Set-UiServicesView -Message 'Could not load environments. Retrying in 10 seconds.' -Warning -Unavailable
	}
}

function Reset-UiServiceInventory {

	$checking = $script:servicePageActive
	Stop-UiServiceMonitor
	$script:serviceSnapshot   = $null
	$script:serviceRefreshAt  = 0.0
	$script:servicePageActive = $false

	if ( $script:serviceJob -and $script:serviceJob.Action -eq 'Refresh' -and -not $script:serviceJob.Waking ) {
		$script:serviceJob.Disconnected = $true
	}
	if ( $script:servicesView -and ( $checking -or $script:servicesView.Ready ) -and -not $script:serviceJob ) {
		Set-UiServicesView -Message 'Refresh to start agents and check for environments.' -Unavailable
	}
}

function Sync-UiServicePage {

	if ( -not $script:servicesView -or $script:quitting ) { return }
	if ( $script:workspacePowerJob -or $script:wslShutdownJob -or $script:mountPhase -in 'Restarting', 'Booting' -or
		$script:vmObserved -eq 'Offline' ) {
		Reset-UiServiceInventory
		return
	}

	# Keep cached rows across tab changes. Start the reader on the next timer
	# tick, so navigating past Servers doesn't open a WSL connection.
	$script:servicePageActive = $script:vmObserved -eq 'Online' -and
		$script:servicesView.Page.Visible -and $script:form.WindowState -ne 'Minimized'

	if ( -not $script:servicePageActive ) {
		Stop-UiServiceMonitor
	} elseif ( $script:serviceTimer ) {
		$script:serviceTimer.Start()
	}
}

function Start-UiServiceAction ( [string] $Action, [hashtable] $Options ) {

	if ( $script:serviceJob ) { return }
	if ( $script:workspacePowerJob -or $script:wslShutdownJob -or $script:exitAfterSoftware -or
		($Action -in 'Install', 'Enable', 'Disable' -and (Test-UiInstallInProgress)) ) {
		Set-UiServicesView -Message 'Another update is in progress. Refresh when it finishes.'
		return
	}

	$path = Join-Path $PSScriptRoot 'AgentsWSL.ServiceWorker.ps1'
	$json = $Options | ConvertTo-Json -Compress -Depth 4
	$encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
	$arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action {1} -Request {2}' -f $path, $Action, $encoded

	if ( $Action -eq 'Export' ) {
		$destination = Get-UiServiceDestination $Options
		if ( -not $destination ) { return }
		$arguments += ' -Destination ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($destination))
	}

	$engine = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
	try {
		Stop-UiServiceMonitor
		$script:serviceRefreshAt = 0.0
		$script:serviceJob = if ( $Action -eq 'Refresh' ) {
			New-UiServiceReader
		} else {
			Start-UiBackgroundProcess $engine $arguments
		}

		if ( $script:serviceTimer ) { $script:serviceTimer.Start() }
		$script:serviceJob.Action = $Action
		$script:serviceJob.Waking = $Action -eq 'Refresh' -and $script:vmObserved -ne 'Online'
		$message = switch ( $Action ) {
			'Enable'        { 'Enabling servers...' }
			'Disable'       { 'Stopping environments and disabling servers...' }
			'Install'       { 'Applying server tool changes...' }
			'Refresh'       { 'Loading environments...' }
			'Preview'       { 'Checking the site address...' }
			'Inspect'       { 'Preparing read-only database access...' }
			'Export'        { 'Exporting the database...' }
			'Create'        { 'Creating the environment...' }
			'Start'         { 'Starting the environment...' }
			'Stop'          { 'Stopping the environment...' }
			'Keep'          { 'Saving storage preferences...' }
			'Purge'         { 'Deleting the environment...' }
			'PurgeInactive' { 'Deleting inactive environments...' }
		}
		Set-UiServicesView -Message $message -Busy
		Update-UiSoftwareExitAction
	} catch {
		Set-UiServicesView -Message 'Could not start the server manager. Refresh to try again.' -Warning -Unavailable:( $Action -eq 'Refresh' )
	}
}

function Set-UiServiceInventory ( $Result, [string] $SelectSession ) {

	if ( $Result.PSObject.Properties['NeedsInstall'] -and $Result.NeedsInstall ) {
		$update = $Result.NeedsUpdate
		$repair = $Result.NeedsRepair
		$hint = if ( $repair ) {
			'Some server files are missing. Repair tools to restore them.'
		} elseif ( $update ) {
			'Update your installed tools to manage environments.'
		} else { 'Choose which tools to install in agents.' }
		Set-UiServicesView -ServersEnabled $Result.ServersEnabled -Message $hint -NeedsInstall -NeedsUpdate:$update -NeedsRepair:$repair -Tools $Result.Tools
	} else {
		$message = if ( $Result.Unreadable -and -not $Result.ServersEnabled ) {
			'Some environments could not be checked and may still be running. Refresh to retry.'
		} elseif ( $Result.Unreadable -eq 1 ) {
			'One environment could not be read. Its files were left in place.'
		} elseif ( $Result.Unreadable ) {
			"$($Result.Unreadable) environments could not be read. Their files were left in place."
		} else { '' }
		$selection = @{ ServersEnabled = $Result.ServersEnabled }
		if ( $SelectSession ) { $selection.SelectSession = $SelectSession }
		Set-UiServicesView -Rows @($Result.Rows) -Tools $Result.Tools -Message $message -Warning:( [bool] $Result.Unreadable ) @selection
	}
}

function Update-UiServiceJob {

	$job = $script:serviceJob
	if ( -not $job ) { return }

	if ( $job['Pipeline'] ) {
		if ( -not $job.Pending.IsCompleted ) { return }
	} elseif ( -not $job.Process.HasExited -or -not $job.Output.IsCompleted ) {
		return
	}

	$script:serviceJob = $null
	try {
		# Ignore an inventory from before a confirmed shutdown, even if its
		# output reaches Windows after the distro has already come back.
		if ( $job['Disconnected'] ) {
			$script:servicePageActive = $false
			Set-UiServicesView -Message 'Refresh to start agents and check for environments.' -Unavailable
			return
		}
		if ( $job['Pipeline'] ) {
			$json = [string] $job.Pipeline.EndInvoke( $job.Pending )[0]
		} else {
			if ( $job.Process.ExitCode ) { throw 'Request failed.' }
			$bytes = [Convert]::FromBase64String( $job.Output.GetAwaiter().GetResult().Trim() )
			$json = [Text.Encoding]::UTF8.GetString( $bytes )
		}
		$result = $json | ConvertFrom-Json -ErrorAction Stop

		# A manual refresh can start WSL before the next host inventory.
		if ( $job.Waking -and $result.PSObject.Properties['Rows'] ) {
			Register-UiWorkerResponse ( [datetime]::UtcNow )
		}

		if ( $result.PSObject.Properties['MemoryError'] ) {
			$message = if ( $result.MemoryError -eq 76 ) {
				'Not enough memory. Stop an unused environment or run fewer sites.'
			} else {
				'Server memory limits are unavailable. Check the systemd user session in agents.'
			}
			Set-UiServicesView -Message $message -Warning
		} elseif ( $job.Action -eq 'Export' ) {
			Set-UiServicesView
			Set-UiStatus 'Database exported.' 'Ready'
		} else {
			$selected = if ( $job.Action -eq 'Create' ) { $result.Session }
			$script:serviceSnapshot = $null
			Set-UiServiceInventory $result $selected

			if ( $job.Action -eq 'Preview' ) {
				if ( -not (Test-UiServiceUrl $result.url) ) { throw 'Invalid preview address.' }
				Open-UiAboutLink $result.url
			} elseif ( $job.Action -eq 'Inspect' ) {
				Show-UiServiceLogin $result
			}
		}
	} catch {
		if ( $job.Action -in 'Refresh', 'Preview', 'Enable', 'Disable' ) {
			$script:serviceSnapshot = $null
			$script:serviceRefreshAt = ( Get-AgentsTelemetrySeconds ) + 10
		}
		$message = switch ( $job.Action ) {
			'Enable'        { 'Could not confirm that servers are enabled. Refresh to check.' }
			'Disable'       { 'Could not confirm that all environments stopped. Refresh to check and retry.' }
			'Install'       { 'Could not apply tool changes. Refresh to review which environments are using them.' }
			'Preview'       { 'This site is unavailable. Refresh to check its address and status.' }
			'Refresh'       { 'Could not load environments from agents. Refresh to try again.' }
			'Purge'         { 'Could not delete the environment. Refresh to check its status.' }
			'PurgeInactive' { 'Could not delete all inactive environments. Refresh to check which remain.' }
			'Inspect'       { 'Could not open database inspection. Refresh to check the site status.' }
			'Export'        { 'Could not export the database. Check the site status and destination folder.' }
			'Keep'          { 'Could not save storage preferences. Refresh to check the current setting.' }
			default         { "Could not $($job.Action.ToLowerInvariant()) the environment. Refresh to check its status." }
		}
		Set-UiServicesView -Message $message -Warning -Unavailable:( $job.Action -in 'Refresh', 'Preview', 'Enable', 'Disable' )
	} finally {
		if ( $job['Pipeline'] ) {
			Close-UiServiceReader $job
		} else {
			foreach ( $reader in $job.Readers ) { $reader.Dispose() }
			$job.Process.Dispose()
		}
		Update-UiSoftwareExitAction
		if ( $script:exitAfterSoftware -and -not (Test-UiInstallInProgress) ) { Close-UiAfterSoftware }
	}
}
