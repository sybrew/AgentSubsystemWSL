# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Windows PowerShell 5.1 / native WinForms presentation layer.
. (Join-Path $PSScriptRoot 'AgentsWSL.UiControls.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.FirstRun.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.SoftwareWindow.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.RestrictionsWindow.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.InstructionsWindow.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.Services.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.ServicesWindow.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.About.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.AppLauncher.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.Readiness.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.Exclusions.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.SshKeys.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.NativeIDE.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.SshEditors.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.SshCodex.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.Workspaces.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.WorkspaceDialog.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.HomeWindow.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.Telemetry.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.Status.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.ResourceWindow.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.WorkspacePowerWindow.ps1')
$script:uiThemeMode          = $null
$script:tray                 = $null
$script:exitAfterSoftware    = $false
$script:wslShutdownJob       = $null
$script:trayProtectionAction = $null
$script:traySignInAction     = $null
$script:displayedPendingMounts = ''
$script:lastLaunchSurface    = [Diagnostics.Stopwatch]::StartNew()

function Get-UiSystemThemeMode {

	# Windows Custom mode allows the taskbar and application colors to differ.
	if ( [Windows.Forms.SystemInformation]::HighContrast ) { return 'HighContrast' }

	try {
		$key = 'HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'

		if ( [Microsoft.Win32.Registry]::GetValue( $key, 'SystemUsesLightTheme', 0 ) -eq 1 ) {
			return 'Light'
		}
	} catch {
		# Use the white ring when the Windows color preference is unavailable.
	}

	return 'Dark'
}

function Update-UiTrayIcon {

	if ( -not $script:tray ) { return }
	$icon = $script:trayIcons[( Get-UiIconMode ( Get-UiSystemThemeMode ) )]

	if ( -not [object]::ReferenceEquals( $script:tray.Icon, $icon ) ) {
		$script:tray.Icon = $icon
	}
}

function Set-UiTrayTheme ([bool]$Dark) {
	if ( $script:tray -and $script:tray.ContextMenuStrip ) {
		[AgentsWSL.AppTheme]::ApplyMenu($script:tray.ContextMenuStrip, $Dark)
	}
}

function Set-UiTheme {
	param([ValidateSet('Light', 'Dark', 'HighContrast')][string]$Mode)

	$dark                     = $Mode -eq 'Dark' -and -not [Windows.Forms.SystemInformation]::HighContrast
	$script:form.DarkTitleBar = $dark
	$script:form.Icon         = $script:appIcons[( Get-UiIconMode $Mode )]

	foreach ( $dialog in $script:form.OwnedForms ) {
		$dialog.Icon = $script:form.Icon

		if ( $dialog -is [AgentsWSL.MonitorAwareForm] ) {
			Set-UiDialogTheme $dialog $dark
		}
	}

	[AgentsWSL.AppTheme]::Apply($script:form, $dark)
	$script:folders.SetDarkMode($dark)
	if ( $script:servicesView ) { $script:servicesView.List.SetDarkMode( $dark ) }
	Set-UiTrayTheme $dark
	Set-UiAboutTheme $dark
	$script:uiThemeMode = $Mode
}

function Update-UiTheme {

	$mode = Get-UiThemeMode

	if ( $mode -ne $script:uiThemeMode ) {
		Set-UiTheme -Mode $mode
	}
	Update-UiTrayIcon
}

function New-UiLine {

	$panel              = New-Object System.Windows.Forms.FlowLayoutPanel
	$panel.AutoSize     = $true
	$panel.AutoSizeMode = 'GrowAndShrink'
	$panel.Dock         = 'Fill'
	$panel.WrapContents = $true

	return $panel
}

function Confirm-UiAction {
	param([string] $Message, [string] $Title)
	return [Windows.Forms.MessageBox]::Show($script:form, $Message, $Title, 'YesNo', 'Warning', 'Button2') -eq 'Yes'
}

function Read-UiConfig {

	$revision = Get-AgentsConfigRevision $script:configPath
	$settings = Import-PowerShellDataFile -LiteralPath $script:configPath
	# This property belongs to the in-memory snapshot, outside the serialized settings keys.
	Add-Member -InputObject $settings -NotePropertyName AgentsUiRevision -NotePropertyValue $revision

	return $settings
}

function Show-UiError {
	param([string] $Message, [Management.Automation.ErrorRecord]$Failure, [Exception]$Exception,
		  [string]$Operation = 'App action', [string]$Caption = 'Action failed', $Owner = $script:form)

	$reference = Write-AgentsDiagnostic -Operation $Operation -Failure $Failure -Exception $Exception -Message $Message
	$status    = if ( $reference ) { "$Caption (error $reference)" } else { $Caption }
	Set-UiStatus $status 'Error'
	$display = Format-AgentsDiagnosticMessage $Message $reference
	[void][Windows.Forms.MessageBox]::Show($Owner, $display, 'AgentSubSystem', 'OK', 'Error')
}

function Get-UiAccess {
	param($Folder, [switch] $SavedPolicy, $Prior)

	if ( (Get-ToolField $Folder 'VolumeRoot') -eq 'unbound' ) { return 'Re-add folder' }

	# A live addition can show a previous result without accepting it as a new receipt.
	if ( $script:mountBusy -or $script:mountState.Status -ne 'Verified' ) {
		if ( $SavedPolicy -or $null -eq $Prior ) { return 'Unknown' }
		$folders = @($Prior)
	} else {
		$folders = @($script:mountState.Folders)
	}

	foreach ( $active in $folders ) {
		if ( $active.Mount -ceq $Folder.Mount -and $active.Windows -eq $Folder.Windows -and
			(Get-ToolField $active 'VolumeRoot') -ceq (Get-ToolField $Folder 'VolumeRoot') ) {
			if ( -not $SavedPolicy -and $script:pendingFolderMounts -ccontains $Folder.Mount ) {
				return 'Waiting to mount'
			}
			return [string]$active.Access
		}
	}

	return 'Unmapped'
}

function Get-UiFolderElapsed ($Stamp) {

	# Windows PowerShell returns an ISO string. Newer JSON readers may return a DateTime.
	$start = [DateTimeOffset]::MinValue
	if ( $Stamp -is [DateTime] -or $Stamp -is [DateTimeOffset] ) {
		$start = [DateTimeOffset]$Stamp
	} elseif ( -not [DateTimeOffset]::TryParse([string]$Stamp, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$start) ) {
		return ''
	}
	$elapsed = [DateTimeOffset]::UtcNow - $start
	if ( $elapsed.TotalSeconds -lt 0 ) { return '' }
	$format = if ( $elapsed.TotalHours -ge 1 ) { 'h\:mm\:ss' } else { 'm\:ss' }
	return $elapsed.ToString($format)
}

function Format-UiScanCount ([long] $Count) {

	if ( $Count -ge 1000000000 ) { return '{0:0.#}B' -f ($Count / 1000000000) }
	if ( $Count -ge 1000000 ) { return '{0:0.#}M' -f ($Count / 1000000) }
	if ( $Count -ge 1000 ) { return '{0:0.#}k' -f ($Count / 1000) }
	return [string]$Count
}

$script:displayedBootScan = $null

function Update-UiFolderProgress {
	param([switch] $Refresh)

	$state = $script:mountState
	$pending = $script:mountBusy -and $state.Status -eq 'Pending' -and $state.PSObject.Properties['Phase']
	if ( -not $pending -and -not $Refresh ) { return }

	# A newer edit can reorder the rows while the previous worker is still running.
	$prior = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
	$steps = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
	$checking = ''
	if ( $pending -and $state.PSObject.Properties['Progress'] -and $state.Progress ) {
		foreach ( $entry in $state.Folders ) { $prior[$entry.Mount] = $entry }
		foreach ( $entry in $state.Progress ) { $steps[$entry.Mount] = $entry }
	}
	if ( $pending -and $state.Phase -cin 'Checking', 'Exclusions' -and $state.PSObject.Properties['CheckedUtc'] ) {
		$checking = ('Checking ' + (Get-UiFolderElapsed $state.CheckedUtc)).TrimEnd()
	}

	$grid = $script:folders
	$wanted = @($script:config.Folders)
	if ( $grid.Rows.Count -ne $wanted.Count ) { return }

	for ( $i = 0; $i -lt $wanted.Count; $i++ ) {
		$folder = $wanted[$i]
		$row = $grid.Rows[$i]
		if ( $row.Tag -cne $folder.Mount -or $row.Cells['Windows'].Value -ne $folder.Windows ) { continue }

		$cell = $row.Cells['Effective']
		$step = $steps[$folder.Mount]
		$detail = ''
		if ( -not $script:mountBusy -and $script:bootScan -and $folder.Mount -cin $script:bootScan.waiting ) {
			$label  = 'Queued'
			$detail = 'This folder stays unavailable until WSL verifies it.'

			if ( $folder.Mount -ceq $script:bootScan.mount ) {
				$count  = [long]$script:bootScan.items
				$label  = if ( $count ) { 'Scanned ' + (Format-UiScanCount $count) } else { 'Scanning' }
				$detail = 'Checked {0:N0} entries against your filename exclusions.' -f $count
			}
		} elseif ( $step -and $step.Windows -eq $folder.Windows -and $step.Access -ceq $folder.Access -and
			(Get-ToolField $step 'VolumeRoot') -ceq (Get-ToolField $folder 'VolumeRoot') -and
			(Get-ToolField $folder 'VolumeRoot') -ne 'unbound' ) {
			$elapsed = Get-UiFolderElapsed $step.StartedUtc
			$label = ($step.Phase + ' ' + $elapsed).TrimEnd()
			$detail = switch -CaseSensitive ($step.Phase) {
				'Checking'   {
					$label = 'Queued'
					'Checking existing folder permissions before attaching this folder.'
				}
				'Mounting'   { 'Attaching this folder privately in WSL.' }
				'Scanning'   {
					$items = 0L
					if ( [long]::TryParse((Get-ToolField $step 'Items'), [ref]$items) -and $items -gt 0 ) {
						$label = 'Scanned ' + (Format-UiScanCount $items)
						$time = if ( $elapsed ) { " in $elapsed" }
						'Checked {0:N0} entries{1} against your filename exclusions.' -f $items, $time
					} else {
						'Checking this folder for names that match your filename exclusions.'
					}
				}
				'Verifying'  { 'Testing the requested access as the Linux agent.' }
				'Staged'     {
					$label = 'Waiting to share'
					'This folder is ready. It will be shared when the rest of the batch is ready.'
				}
				'Publishing' {
					$label = ('Sharing ' + $elapsed).TrimEnd()
					'Making this folder available in WSL and confirming its permissions.'
				}
				'Offline'    {
					$label = 'Waiting to mount'
					'WSL will retry when the Windows folder is available.'
				}
				default {
					$label = 'Queued'
					'Waiting for the current folder check.'
				}
			}
		} else {
			$label = Get-UiAccess $folder -Prior $prior[$folder.Mount]
			if ( $checking -and $label -in 'read-only', 'read-write' ) {
				$detail = "Last verified access was $label. WSL is checking the current mount."
				$label = $checking
			} elseif ( $checking -and -not $steps.Count -and $label -eq 'Unknown' ) {
				$label = $checking
				$detail = 'WSL is checking the current folder settings.'
			} elseif ( $steps.Count -and $label -in 'Unknown', 'Unmapped' ) {
				$label = 'Queued'
			} elseif ( $steps.Count -and $label -in 'read-only', 'read-write' ) {
				$detail = 'Last verified access. WSL is checking the new folders.'
			}
		}
		if ( $cell.Value -cne $label ) { $cell.Value = $label }
		if ( $cell.ToolTipText -cne $detail ) { $cell.ToolTipText = $detail }
	}
}

function Sync-UiFolderRows {
	param([string] $SelectMount)

	$grid      = $script:folders
	$activeCol = 'Windows'

	if ( $grid.CurrentCell ) {
		$activeCol = $grid.CurrentCell.OwningColumn.Name

		if ( -not $SelectMount ) {
			$SelectMount = [string] $grid.CurrentRow.Tag
		}
	}
	$wanted = @($script:config.Folders)
	$same   = $grid.Rows.Count -eq $wanted.Count

	for ( $i = 0; $same -and $i -lt $wanted.Count; $i++ ) {
		$same = $grid.Rows[$i].Tag -ceq $wanted[$i].Mount -and $grid.Rows[$i].Cells['Windows'].Value -eq $wanted[$i].Windows
	}

	if ( $same ) {
		for ( $i = 0; $i -lt $wanted.Count; $i++ ) {
			$cells = $grid.Rows[$i].Cells
			if ( $cells['Requested'].Value -cne $wanted[$i].Access ) { $cells['Requested'].Value = $wanted[$i].Access }
		}
	} else {
		$first = $grid.CaptureScrollPosition()
		$grid.CancelAccessEdit()
		$grid.Rows.Clear()

		foreach ( $folder in $wanted ) {
			$grid.AddFolder($folder.Windows, $folder.Mount, $folder.Access, '')

			if ( $folder.Mount -ceq $SelectMount ) {
				$grid.CurrentCell = $grid.Rows[$grid.Rows.Count - 1].Cells[$activeCol]
			}
		}

		$grid.RestoreScrollPosition( $first )
	}
	Update-UiFolderProgress -Refresh
	$script:emptyFolders.Visible = $wanted.Count -eq 0
}

function Start-UiMountWorker {
	param([ValidatePattern('^[0-9a-fA-F]{64}$')][string] $ExpectedPolicyHash, [switch] $AllowRecoveryRestart)

	$exe  = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
	$file = Join-Path (Split-Path -Parent $PSScriptRoot) 'AgentsWSL.ps1'

	$arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Mounts -ExpectedPolicyHash {1}' -f $file, $ExpectedPolicyHash

	if ( $AllowRecoveryRestart ) { $arguments += ' -AllowRecoveryRestart' }

	return Start-Process -FilePath $exe -ArgumentList $arguments -WorkingDirectory (Split-Path -Parent $PSScriptRoot) -WindowStyle Hidden -PassThru
}

function Test-UiExternalWorker {
	return Test-AgentsWorkerActive
}

function Get-UiMountReceiptStamp {

	$directory   = [IO.Path]::GetDirectoryName($script:configPath)
	$receipt     = Get-AgentsConfigRevision (Join-Path $directory 'mount-state.json')
	$transaction = [IO.File]::Exists((Join-Path $directory 'mount-transaction.json'))

	return "$receipt/$transaction"
}

function Test-UiFolderPolicy {

	if ( $script:mountBusy -or $script:mountState.Status -ne 'Verified' ) {
		return $false
	}

	if ( @($script:mountState.Folders).Count -ne @($script:config.Folders).Count ) {
		return $false
	}

	foreach ( $folder in @($script:config.Folders) ) {
		if ( (Get-UiAccess $folder -SavedPolicy) -cne $folder.Access ) {
			return $false
		}
	}

	return Test-AgentsLaunchPolicy $script:config
}

function Test-UiCanLaunch ([bool]$PolicyMatches = (Test-UiFolderPolicy)) {
	return ($PolicyMatches -and -not $script:workspacePowerJob -and -not $script:wslShutdownJob -and -not (Test-UiExternalWorker))
}

function Update-UiAvailability ([bool]$PolicyMatches = (Test-UiFolderPolicy)) {

	$ready = Test-UiCanLaunch $policyMatches
	Update-UiFolderStatus $policyMatches

	if ( -not $ready -and $script:protectionState -ne 'Idle' ) {
		Stop-UiProtectionMonitor
	}
	Set-UiLaunchAvailability $ready
	$idle                    = -not ($script:workspacePowerJob -or $script:wslShutdownJob -or $script:mountBusy)
	$script:shutdown.Enabled = $idle
	$needsCheck              = -not $PolicyMatches -and $idle -and -not (Test-UiExternalWorker)

	if ( $needsCheck ) {
		$caption                    = if ( $script:mountState.Status -in @('Failed', 'Pending') ) { 'Retry folder check' } else { 'Verify changes' }
		$script:folderRecovery.Text = $script:folderRecovery.AccessibleName = $caption
	}
	$script:folderRecovery.Visible = $needsCheck
	$script:folders.Enabled        = $script:addFolder.Enabled = -not ($script:wslShutdownJob -or $script:workspacePowerJob)
}

function Set-UiLaunchAvailability ([bool]$Ready) {

	if ( -not $Ready -or $script:protectionState -eq 'Failed' ) {
		$script:pendingSshLaunches.Clear()
	}
	Update-UiHomeAvailability -Ready $ready
	$canStart = $Ready -and ((Test-UiProtectionReady) -or $script:protectionState -eq 'Idle')

	foreach ( $item in $script:launchItems ) {
		if ( $item.Name -ceq 'Grok Build' ) {
			$item.Tag = if ( Test-UiSshEnrolled 'grok-build' ) { 'ssh:grok-build' } else { 'grok-build' }
		}
		$command = [string]$item.Tag

		if ( $command -clike 'ssh:*' ) {
			$enrolled = Test-UiSshEnrolled $command.Substring(4)

			if ( $command -ceq 'ssh:claude' ) {
				$enrolled = $enrolled -and (Get-UiClaudeDesktopState) -ceq 'Installed'
			} elseif ( $command -ceq 'ssh:t3' ) {
				$enrolled = $enrolled -and (Get-UiT3DesktopState) -ceq 'Installed'
			}
			$allowed        = Test-AgentsSshAllowed $script:config $command.Substring( 4 )
			$item.Available = $enrolled
			$item.Enabled   = $allowed -and $Ready -and $enrolled -and $script:protectionState -ne 'Failed' -and
				-not ($script:pendingSshLaunches.ContainsKey($command) -or $script:editorLaunchJobs.ContainsKey($command))
			$item.Text        = $item.Name
			$item.ToolTipText = $item.AccessibleDescription = if ( -not $allowed ) {
				'SSH access is off in Restrictions.'
			} elseif ( $item.Enabled ) { '' } elseif ( -not $enrolled ) {
				'Set up this SSH client on Home.'
			} elseif ( -not $Ready -or $script:protectionState -eq 'Failed' ) {
				'See Folder access for the current status.'
			} else { 'Opening this editor.' }
			continue
		}

		$editor = $command -ceq 'grok-build' -or ($command -ceq 'antigravity' -and -not (Test-UiNativeAntigravity))

		if ( $editor -and (Test-AgentsHeadless $script:config) ) {
			$item.Enabled = $false
			$item.Text = $item.Name
			$item.ToolTipText = $item.AccessibleDescription = 'Linux GUI apps are off in WSL resources.'
			continue
		}

		if ( $command -cin 'claude', 'opencode' ) {
			$item.Available = $script:homeAvailable.Contains($command)
			$item.Enabled   = $canStart -and $item.Available
			$item.ToolTipText = $item.AccessibleDescription = if ( $item.Enabled ) { '' } else { 'See Home for availability and launch status.' }
			continue
		}

		$issue        = $script:homeProfileIssues[$command]
		$knownMissing = $script:homeChecked.Contains($command) -and -not $script:homeAvailable.Contains($command)

		if ( $command -ceq 'antigravity' -and -not $editor ) {
			if ( -not (Test-AgentsSshAllowed $script:config $command) ) {
				$item.Enabled = $false
				$item.ToolTipText = $item.AccessibleDescription = 'SSH access is off in Restrictions.'
				continue
			}
			$item.Enabled = $Ready -and $script:protectionState -ne 'Failed' -and
				-not ($script:pendingSshLaunches.ContainsKey($command) -or $script:editorLaunchJobs.ContainsKey($command))
		} else {
			$item.Enabled = $canStart -and -not $knownMissing -and -not $issue
		}

		if ( $editor ) {
			$item.Text                  = if ( $issue ) { $item.Name + ' (Profile needs repair)' } else { $item.Name }
		}
		$item.ToolTipText = $item.AccessibleDescription = if ( $item.Enabled ) { '' } elseif ( $issue ) {
			[string]$issue
		} elseif ( $knownMissing ) {
			'Not installed in the agents distro.'
		} else { 'See Home for the current launch status.' }
	}

	if ( $script:trayProtectionAction -and -not $script:trayProtectionAction.IsDisposed ) {
		$script:trayProtectionAction.Visible = $Ready -and (-not $canStart -or $script:homeProfileIssues.Count -gt 0)
		$script:trayProtectionAction.Text    = if ( $canStart -and $script:homeProfileIssues.Count ) {
			'Editor profile needs repair - open Home'
		} elseif ( $script:protectionState -eq 'Failed' ) {
			'Folder protection needs attention - open Home'
		} elseif ( $script:protectionProcess -and -not $script:protectionProcess.Received ) {
			'Connecting to VM - open Home'
		} else { 'Folder access status - open Home' }
	}

	if ( $script:traySignInAction -and -not $script:traySignInAction.IsDisposed ) {
		$script:traySignInAction.Available = $script:protectionProcess -and $script:protectionProcess['AtSignIn'] -and
			-not $script:workspaceAutoStartPaused
		$script:traySignInAction.Text = if ( $script:protectionState -eq 'Ready' -and -not $script:bootScan ) {
			'Let agents go idle'
		} else {
			'Cancel background start'
		}
	}
}

function Send-UiPreparationSignal ( [ValidateSet('background', 'active', 'cancel')][string] $Signal ) {

	# Only the launcher that opened this pipe can change its sign-in request.
	# Normal health checks handle an exit racing a button click.
	try {
		$script:protectionProcess.Input.WriteLine( $Signal )
		$script:protectionProcess.Input.Flush()
	} catch [IO.IOException], [ObjectDisposedException] { }
}

function Start-UiSignInPreparation {

	if ( -not $script:config['KeepWarm'] -or $script:workspaceAutoStartPaused -or
		-not $script:homeReady -or $script:protectionProcess -or $script:protectionState -ne 'Idle' ) { return }

	Begin-UiProtectionMonitor -AtSignIn

	if ( $script:protectionProcess ) {
		$script:protectionProcess['AtSignIn'] = $true
		Send-UiPreparationSignal 'background'
		$script:lastLaunchSurface.Restart()
	}
	Set-UiLaunchAvailability $script:homeReady
}

function Stop-UiSignInPreparation {

	if ( -not $script:protectionProcess -or -not $script:protectionProcess['AtSignIn'] ) { return }

	# Release only the idle launcher connection. A pending launch or setup
	# still owns the monitor until it finishes or takes over the connection.
	$script:workspaceAutoStartPaused = $true
	Update-UiProtectionSession
}

function Test-UiBootWorkspaceWaiting ( $Config, [string] $Command ) {

	if ( -not $script:bootScan -or -not $script:pendingFolderMounts.Count ) { return $false }

	try {
		if ( $Config['ActiveWorkspace'] ) {
			$group = Get-AgentsActiveWorkspace $Config
			$plan  = Get-AgentsWorkspacePlan $Config $group
			foreach ( $item in $plan.folders ) {
				if ( $item.root -cin $script:pendingFolderMounts ) { return $true }
			}
		} elseif ( $Command -clike 'ssh:*' -or ($Command -eq 'antigravity' -and (Test-UiNativeAntigravity)) ) {
			$id = $Command -creplace '^ssh:', ''
			$path = Get-AgentsRemoteWorkspace $Config $id
			foreach ( $root in $script:pendingFolderMounts ) {
				if ( $path -ceq $root -or $path.StartsWith($root + '/', [StringComparison]::Ordinal) ) { return $true }
			}
		}
	} catch {
		# Let the normal launch path explain an invalid workspace.
	}

	return $false
}

function Update-UiProtectionSession {

	if ( $script:workspacePowerJob -or -not $script:homeReady ) { return }

	$onHome   = $script:form.Visible -and $script:tabs.SelectedTab.Name -eq 'Home'
	$onFolders = $script:form.Visible -and $script:form.WindowState -ne 'Minimized' -and
		$script:tabs.SelectedTab.Name -eq 'Folder access' -and $script:vmObserved -eq 'Online'
	$trayOpen = $script:tray -and $script:tray.ContextMenuStrip.Visible
	$prewarm  = [bool]$script:config['KeepWarm'] -and -not $script:workspaceAutoStartPaused
	$signIn   = $script:protectionProcess -and $script:protectionProcess['AtSignIn']
	$needed   = $script:pendingSshLaunches.Count -or $script:editorLaunchJobs.Count -or $script:explicitAppRefresh -or $script:homeProbe -or
		$script:pendingAppSetup -or $script:claudeCliInstall -or $script:desktopEnrollment

	if ( $needed -or ($onFolders -and -not $script:workspaceAutoStartPaused) -or
		($script:workspacePowerHold -and $script:protectionProcess) -or ($prewarm -and ($signIn -or $onHome -or $trayOpen)) ) {
		$script:lastLaunchSurface.Restart()

		if ( $script:protectionState -eq 'Idle' -and (Test-UiCanLaunch) ) {
			Begin-UiProtectionMonitor
		}
	} elseif ( $script:protectionProcess -and (-not $prewarm -or $script:lastLaunchSurface.Elapsed.TotalMinutes -ge 5) ) {
		if ( $signIn ) { Send-UiPreparationSignal 'cancel' }
		# Release our Linux process so an otherwise idle distro can stop normally.
		Stop-UiProtectionMonitor
	}
	Update-UiProtectionMonitor
	$pending = $script:pendingFolderMounts -join [char]10
	if ( $pending -cne $script:displayedPendingMounts ) {
		$script:displayedPendingMounts = $pending
		Sync-UiFolderRows
		Update-UiFolderStatus (Test-UiFolderPolicy)
	}

	if ( -not [object]::ReferenceEquals($script:bootScan, $script:displayedBootScan) ) {
		$script:displayedBootScan = $script:bootScan
		Update-UiFolderProgress -Refresh
	}

	if ( $script:pendingSshLaunches.Count -and (Test-UiProtectionReady) ) {
		$current = Read-UiConfig
		$policy  = Get-AgentsPolicyHash $current

		foreach ( $command in @($script:pendingSshLaunches.Keys) ) {
			$requested = $script:pendingSshLaunches[$command]
			if ( $requested.PolicyHash -ceq $policy -and (Test-UiBootWorkspaceWaiting $current $command) ) { continue }
			if ( $requested.PolicyHash -ceq $policy -and $requested['Inventory'] -and $script:homeProbe ) { continue }
			$script:pendingSshLaunches.Remove($command)

			if ( $requested.PolicyHash -ceq $policy ) {
				Start-UiAgent $command -FromQueue -QueuedRevision $requested.WorkspaceRevision
			}
		}
	}
	Set-UiLaunchAvailability $script:homeReady
}

function Cancel-UiPendingLaunch {

	$script:pendingSshLaunches.Clear()
	Update-UiProtectionSession
}

function Start-UiSync {
	param([switch] $AllowRecoveryRestart)

	Set-UiStatus ''
	$script:addingLaunchConfig = $null
	$requestedHash = Get-AgentsPolicyHash $script:config
	$script:mountChangeQueued = [IO.File]::Exists($script:queuedPolicyPath)

	if ( $script:mountBusy -or $script:wslShutdownJob -or $script:workspacePowerJob -or (Test-UiExternalWorker) ) {
		$script:mountBusy = $true
		$script:mountChangeQueued = Set-AgentsQueuedPolicy $script:configPath $requestedHash
		Sync-UiFolderRows
		Update-UiAvailability

		return
	}

	if ( -not $AllowRecoveryRestart -and (Test-AgentsExplorerPriority) ) {
		$script:mountChangeQueued = Set-AgentsQueuedPolicy $script:configPath $requestedHash
		$verified = Get-AgentsVerifiedLaunchConfig $script:config
		if ( $verified -and (Test-AgentsOnlyAddedFolders $verified $script:config) ) {
			$script:waitingForExplorer = $true
			Sync-UiFolderRows
			Update-UiFolderStatus $false
			return
		}
	}
	$script:waitingForExplorer = $false
	# Consume the specific approval before starting its worker. A yield can then
	# safely put that request back, even if it happens before Start-Process returns.
	if ( $script:mountChangeQueued ) {
		[void](Clear-AgentsQueuedPolicy $script:configPath $requestedHash)
		$script:mountChangeQueued = [IO.File]::Exists($script:queuedPolicyPath)
	}
	$script:mountBusy = $true

	try {
		Stop-AgentsTelemetry -KeepHistory
		$script:mountPhase        = ''
		$script:phaseStamp        = 0L
		$script:mountProcess      = Start-UiMountWorker $requestedHash -AllowRecoveryRestart:$AllowRecoveryRestart
		$script:startedPolicyHash = $requestedHash
	} catch {
		$script:mountBusy  = $false
		$script:mountState = [pscustomobject]@{ Status = 'Failed'; Folders = @(); Message = $_.Exception.Message }
		Show-UiError ("Could not start the folder check. " + $_.Exception.Message) -Failure $_ -Caption 'Folder check could not start'
	}

	Sync-UiFolderRows
	Update-UiAvailability
}

function Show-UiFolderNotice {
	param([string] $Message)
	[void][Windows.Forms.MessageBox]::Show($script:form, $Message, 'Check folder settings', 'OK', 'Information')
}

function Save-UiMountChange {
	param($Next, [string] $Message)

	$result = Test-SandboxConfig $Next -AllowOfflineSavedFolders

	if ( $result.Errors.Count ) {
		Show-UiFolderNotice ($result.Errors -join [Environment]::NewLine)
		return
	}

	if ( $Message ) {
		$notice = "$Message Applying this change restarts the agents distro and closes its shells and running agents. Continue?"

		if ( $script:mountBusy -or (Test-UiExternalWorker) ) {
			$notice = "$Message Another update is running. Save this change and restart the agents distro again if needed? Restarting closes its shells and running agents."
		}

		if ( -not (Confirm-UiAction $notice 'Apply folder access') ) { return }
	}
	Save-SandboxConfig $Next $script:configPath -ExpectedHash $Next.AgentsUiRevision -RequestFolderUpdate
	$script:config        = $Next
	$script:inboxBox.Text = [string]$Next.InboxWindows
	Start-UiSync
}

function Set-UiFolderAccess {
	param([string] $Mount, [string] $Access, [string] $WindowsPath)

	if ( $Access -cnotin @('read-only', 'read-write') ) {
		throw 'Unknown access mode.'
	}
	$next   = Read-UiConfig
	$target = @($next.Folders | Where-Object { $_.Mount -ceq $Mount })

	if ( $target.Count -ne 1 -or $target[0].Windows -ne $WindowsPath ) {
		$script:config = $next
		Sync-UiFolderRows
		Update-UiAvailability
		Set-UiStatus 'The folder mapping changed before your selection was applied. Review the refreshed list.'

		return
	}

	if ( $target[0].Access -ceq $Access ) { return }

	$target[0].Access = $Access
	Save-UiMountChange $next
}

function Remove-UiFolder {
	param([string] $Mount, [string] $WindowsPath)

	$next   = Read-UiConfig
	$target = @($next.Folders | Where-Object { $_.Mount -ceq $Mount })

	if ( $target.Count -ne 1 -or $target[0].Windows -ne $WindowsPath ) {
		$script:config = $next
		Sync-UiFolderRows
		Update-UiAvailability

		return
	}

	$next.Folders = @($next.Folders | Where-Object { $_.Mount -cne $Mount })
	Save-UiMountChange $next
}

function New-UiFolderConfig {
	param([string[]] $WindowsPath)

	$next = Read-UiConfig

	foreach ( $path in $WindowsPath ) {
		$full         = Get-FullPathSafe $path
		$next.Folders = @($next.Folders) + @(@{ Windows = $full; Mount = (Get-MountName $full $next.Folders); Access = 'read-only' })
		Set-AgentsDriveBinding $next.Folders[-1]
	}

	return $next
}

function Get-UiFolderSelectionMessage {
	param([string[]] $WindowsPath)

	if ( -not $WindowsPath ) {
		return 'Select at least one folder.'
	}

	try {
		$next = New-UiFolderConfig $WindowsPath
	} catch {
		return $_.Exception.Message
	}

	return ((Test-SandboxConfig $next -PickerSelectionCount $WindowsPath.Count -AllowOfflineSavedFolders).Errors -join [Environment]::NewLine)
}

function Add-UiFolder {
	param([string[]] $WindowsPath)

	if ( -not $WindowsPath ) { return }

	$next = New-UiFolderConfig $WindowsPath
	Save-UiMountChange $next
}

function Update-UiWorkerPhase {

	$writtenUtc = [IO.File]::GetLastWriteTimeUtc((Get-AgentsStatePath))
	$stamp      = $writtenUtc.Ticks

	if ( $stamp -eq $script:phaseStamp ) {
		Update-UiFolderProgress
		return
	}

	$script:phaseStamp = $stamp
	$phase             = ''
	$state             = Get-AgentsMountState

	if ( $state.Status -eq 'Pending' -and $state.PSObject.Properties['Phase'] -and $state.PSObject.Properties['WorkerPid'] ) {
		# A terminated worker can leave a pending receipt. Never use that
		# receipt alone as evidence that the distro is booting.
		if ( $script:mountProcess ) {
			if ( $script:mountProcess.PSObject.Properties['Id'] -and $state.WorkerPid -eq $script:mountProcess.Id ) {
				$phase = $state.Phase
			}
		} elseif ( Get-Process -Id $state.WorkerPid -ErrorAction SilentlyContinue ) {
			$phase = $state.Phase
		}
	}

	$transition = $phase -ne $script:mountPhase
	if ( $phase ) {
		$transition = $transition -or $state.WorkerPid -ne (Get-ToolField $script:mountState 'WorkerPid')
		$script:mountState = $state
		if ( $transition -and $state.PSObject.Properties['Progress'] -and -not $script:mountProcess -and
			$script:settingsRevision -ne (Get-AgentsConfigRevision $script:configPath) ) {
			# An Explorer request can add a row while this window is already open.
			$current = Read-UiConfig
			if ( (Get-AgentsPolicyHash $current) -ceq $state.PolicyHash ) {
				$script:config           = $current
				$script:settingsRevision = $current.AgentsUiRevision
				Sync-UiFolderRows
			}
		}
		Update-UiFolderProgress -Refresh
	}

	if ( $transition ) {
		$script:mountPhase = $phase
		$script:addingLaunchConfig = $null
		if ( $phase -in 'Adding', 'NewExclusions' -and -not $script:mountChangeQueued ) {
			$script:addingLaunchConfig = Get-AgentsAddingLaunchConfig $script:config
		}

		if ( $phase -in 'Checking', 'Exclusions', 'Installing', 'Applying', 'Adding', 'Removing', 'ChangingAccess', 'NewExclusions' ) {
			Register-UiWorkerResponse $writtenUtc
		}
		Update-UiFolderStatus $false
		if ( $script:mountBusy ) { Update-UiHomeAvailability $false }
	}
}

function Update-UiSyncState {

	if ( $script:wslShutdownJob -or $script:workspacePowerJob ) { return }

	$code = 0
	$script:mountChangeQueued = [IO.File]::Exists($script:queuedPolicyPath)
	if ( $script:waitingForExplorer -and -not (Test-AgentsExplorerPriority) ) {
		$script:waitingForExplorer = $false
	}

	if ( $script:mountProcess ) {
		if ( -not $script:mountProcess.HasExited ) {
			Update-UiWorkerPhase
			return
		}

		$code = $script:mountProcess.ExitCode
		$script:mountProcess.Dispose()
		$script:mountProcess = $null
	}

	if ( Test-UiExternalWorker ) {
		Update-UiWorkerPhase

		if ( -not $script:mountBusy ) {
			$script:mountBusy = $true
			Sync-UiFolderRows
			Update-UiAvailability
		} elseif ( $code -ne 0 -and -not $script:mountChangeQueued ) {
			# Another worker won the race to start. Reconcile our request after it exits.
			$script:mountChangeQueued = Set-AgentsQueuedPolicy $script:configPath $script:startedPolicyHash
		}

		if ( $script:mountChangeQueued ) {
			Update-UiFolderStatus $false -ExternalWorker
		}

		return
	}

	$script:mountPhase = ''
	$script:addingLaunchConfig = $null
	$script:phaseStamp = 0L
	$stamp             = Get-UiMountReceiptStamp
	$revision          = Get-AgentsConfigRevision $script:configPath

	if ( -not $script:mountBusy -and (-not $script:mountChangeQueued -or $script:waitingForExplorer) -and
		$stamp -eq $script:receiptStamp -and $revision -eq $script:settingsRevision ) {
		return
	}

	$script:mountBusy        = $false
	$oldInbox                = [string]$script:config.InboxWindows
	$script:config           = Read-UiConfig
	$script:settingsRevision = $script:config.AgentsUiRevision
	$script:receiptStamp     = $stamp
	Refresh-UiHomeApps

	if ( $script:inboxBox.Text -eq $oldInbox ) {
		$script:inboxBox.Text = [string]$script:config.InboxWindows
	}
	$script:mountState = Get-AgentsMountState
	$policyMatches     = Test-UiFolderPolicy

	if ( $script:mountChangeQueued ) {
		$markerRevision = Get-AgentsConfigRevision $script:queuedPolicyPath
		$requestedHash  = Get-AgentsPolicyHash $script:config

		if ( -not $policyMatches -and (Test-AgentsQueuedPolicy $script:queuedPolicyPath $requestedHash) ) {
			Start-UiSync

			return
		}

		# A different external edit needs its own confirmation.
		if ( $markerRevision ) { [void](Clear-AgentsQueuedPolicy $script:configPath $requestedHash -MarkerRevision $markerRevision) }
		$script:mountChangeQueued = [IO.File]::Exists($script:queuedPolicyPath)
	}

	if ( $policyMatches ) {
		Clear-AgentsFolderEditOrder $script:configPath (Get-AgentsPolicyHash $script:config)
	}
	if ( $code -ne 0 -and $script:mountState.Status -ne 'Failed' ) {
		Set-UiStatus 'Folder update did not finish. See %LOCALAPPDATA%\AgentsWSL\apply.log for details.' 'Error'
	}
	Sync-UiFolderRows
	Update-UiAvailability $policyMatches
}

function Open-UiInbox {

	$dir = Get-InboxWindowsPath (Get-Date)
	[void][IO.Directory]::CreateDirectory($dir)
	Start-Process -FilePath explorer.exe -ArgumentList ('"{0}"' -f $dir)
}

function Copy-UiInbox {
	param([datetime] $Date)

	$path = Get-InboxAgentPath $Date
	Set-AgentClipboard $path
	$script:statusRow.ShowCopyFeedback( 'Copied the inbox path' )
}

function Start-UiWslShutdown {

	$start = New-AgentsProcessStartInfo -Arguments '--shutdown'

	return [Diagnostics.Process]::Start($start)
}

function Close-UiWslShutdownJob {
	if ( $script:wslShutdownJob ) {
		$script:wslShutdownJob.Process.Dispose()
		$script:wslShutdownJob = $null
	}
}

function Update-UiWslShutdown {

	$job = $script:wslShutdownJob

	if ( -not $job ) { return }

	$kind = 'Warning'

	try {
		if ( $job.Process.HasExited ) {
			$code    = $job.Process.ExitCode
			$kind    = if ( $code -eq 0 ) { 'Ready' } else { 'Error' }
			$message = if ( $code -eq 0 ) { 'WSL shut down. The saved limits take effect when a distro starts.' } else { "Limits were saved, but WSL shutdown failed (exit $code)." }
		} elseif ( $job.Clock.Elapsed.TotalSeconds -ge 60 ) {
			# End only the launcher-owned wsl.exe client. The service may already have the request.
			$job.Process.Kill()
			$message = 'Limits were saved. WSL did not confirm shutdown within 60 seconds. Check running distros before retrying.'
		} else {
			return
		}
	} catch {
		$message = 'Limits were saved. Could not confirm WSL shutdown. ' + $_.Exception.Message
	}
	Close-UiWslShutdownJob
	Update-UiAvailability
	Set-UiStatus $message $kind
}

function Apply-UiLimits {

	if ( $script:wslShutdownJob -or $script:workspacePowerJob -or $script:serviceJob -or $script:mountBusy -or (Test-UiExternalWorker) ) {
		return
	}

	$next            = Read-UiConfig
	$next.Processors = [int]$script:processors.Tag.Values[$script:processors.SelectedItem]
	$next.Memory     = [string]$script:memory.Tag.Values[$script:memory.SelectedItem]

	if ( -not (Test-AgentsResourceSize $next.Memory) ) {
		[void]$script:memory.Focus()
		Show-UiError 'The saved memory limit is invalid. Choose Default or a listed size.'

		return
	}

	$effects = @('Applying resource limits stops every running WSL distro and its programs.')

	if ( $next.Swap ) {
		$effects += "Your saved profile also sets swap to $($next.Swap)."
	}

	if ( $next.AutoMemoryReclaim ) {
		$effects += "Your saved profile also sets automatic memory reclaim to $($next.AutoMemoryReclaim)."
	}

	if ( -not (Confirm-UiAction (($effects + 'Continue?') -join ' ') 'Shut down all WSL distros') ) {
		return
	}

	Save-SandboxConfig $next $script:configPath -ExpectedHash $next.AgentsUiRevision
	$script:config = $next
	Update-WslResourceConfig $next -PreserveUnspecifiedOptions

	foreach ( $editor in $script:processors, $script:memory ) {
		$legacy = $editor.Tag.Legacy

		if ( $legacy -and $legacy -ne $editor.SelectedItem ) {
			$editor.Items.Remove($legacy)
			$editor.Tag.Values.Remove($legacy)
			$editor.Tag.Legacy = $null
		}
	}
	Stop-UiProtectionMonitor
	Stop-UiAppProbe
	Stop-AgentsTelemetry

	try {
		$process = Start-UiWslShutdown
	} catch {
		throw ('Limits were saved. Could not start WSL shutdown. ' + $_.Exception.Message)
	}
	$script:wslShutdownJob = @{ Process = $process; Clock = [Diagnostics.Stopwatch]::StartNew() }
	Reset-UiServiceInventory
	Update-UiAvailability
	Update-UiResourceCharts @{ Now = (Get-AgentsTelemetrySeconds); Samples = @(); State = 'Stopping'; Message = 'Waiting for WSL shutdown.' }
	Set-UiStatus 'Limits saved. Waiting for WSL to finish shutting down.' 'Busy'
}

function Set-UiDropResult {
	param([string[]] $Paths)

	if ( $Paths.Count -eq 0 ) {
		Set-UiStatus 'No files or image were available to copy.'
		return
	}

	$message = if ( $Paths.Count -eq 1 ) { 'Copied one item to the inbox' } else { "Copied $($Paths.Count) items to the inbox" }
	Set-UiStatus $message 'Ready'
}

function Connect-UiDrop {
	param($Target)

	$Target.AllowDrop = $true
	$Target.Add_DragEnter({
		param($sender, $eventArgs)
		$eventArgs.Effect = 'None'

		if ( ($eventArgs.AllowedEffect -band [Windows.Forms.DragDropEffects]::Copy) -and
			$eventArgs.Data -and $eventArgs.Data.GetDataPresent([Windows.Forms.DataFormats]::FileDrop) ) {
			$eventArgs.Effect = 'Copy'
		}
	})
	$Target.Add_DragDrop({
		param($sender, $eventArgs)
		Set-UiDropResult @(Receive-DumpData $eventArgs.Data)
	})
}

function Start-UiAgent {
	param([string] $Command, [switch]$FromQueue, [switch]$FromHome, [string] $QueuedRevision)

	if ( $script:pendingSshLaunches.ContainsKey($Command) -or $script:editorLaunchJobs.ContainsKey($Command) ) {
		return
	}

	$script:config     = Read-UiConfig
	if ( ($Command -clike 'ssh:*' -or ($Command -ceq 'antigravity' -and (Test-UiNativeAntigravity))) -and
		-not (Test-AgentsSshAllowed $script:config ($Command -creplace '^ssh:', '')) ) {
		Set-UiStatus 'SSH access is off in Restrictions.' 'Info'
		return
	}
	$script:mountState = Get-AgentsMountState

	if ( ($Command -ceq 'grok-build' -or ($Command -ceq 'antigravity' -and -not (Test-UiNativeAntigravity))) -and
		(Test-AgentsHeadless $script:config) ) {
		Set-UiStatus 'Linux GUI apps are off in WSL resources.' 'Info'
		return
	}

	if ( -not $FromQueue ) {
		Update-UiAvailability
	}

	$effective = $null
	if ( Test-UiCanLaunch ) {
		$script:workspaceAutoStartPaused = $false
		Update-UiProtectionMonitor
	} elseif ( $FromHome ) {
		# Never authorize from a cached tile. A newer edit may have revoked access.
		$tile = $script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -ceq $Command } | Select-Object -First 1

		if ( $tile -and $tile.Launch.Visible -and $tile.Launch.Enabled -and -not [IO.File]::Exists($script:queuedPolicyPath) ) {
			$effective = Get-AgentsAddingLaunchConfig $script:config
		}
		if ( -not $effective ) {
			$script:addingLaunchConfig = $null
			Update-UiHomeAvailability $false
			Set-UiStatus 'Folder access changed. Check Folder access and try again.' 'Info'
			return
		}
		$script:workspaceAutoStartPaused = $false
	} else {
		Show-UiError 'Open Folder access to review the current verification status.'
		return
	}

	if ( $script:protectionProcess -and $script:protectionProcess['AtSignIn'] ) {
		$script:protectionProcess.Remove('AtSignIn')
		Send-UiPreparationSignal 'active'
		$script:lastLaunchSurface.Restart()
	}

	$nativeEditor = $Command -cin @('ssh:grok-build', 'ssh:vscode', 'ssh:codex', 'ssh:claude', 'ssh:t3') -or
		($Command -ceq 'antigravity' -and (Test-UiNativeAntigravity))

	try {
		$named    = Get-AgentsActiveWorkspace $script:config
		$revision = Get-AgentsWorkspaceRevision $named
		if ( $FromQueue -and $revision -cne $QueuedRevision ) {
			Set-UiStatus 'Workspace selection changed. Open the app again.' 'Info'
			return
		}
	} catch {
		Show-UiError $_.Exception.Message -Failure $_
		return
	}

	$waiting = -not $effective -and (Test-UiBootWorkspaceWaiting $script:config $Command)
	if ( -not $effective -and ($waiting -or -not (Test-UiProtectionReady)) ) {
		if ( $waiting -or $script:protectionState -eq 'Idle' -or
			($nativeEditor -and $script:protectionState -ne 'Failed') ) {
			$script:pendingSshLaunches[$Command] = @{
				PolicyHash        = Get-AgentsPolicyHash $script:config
				WorkspaceRevision = $revision
			}
		}
		$script:tabs.SelectTab('Home')
		Show-UiMainWindow
		if ( -not $waiting ) { Begin-UiProtectionMonitor -Retry }
		Set-UiLaunchAvailability $true

		return
	}

	if ( Wait-UiOptionalCliInventory $Command $revision ) {
		Set-UiLaunchAvailability $script:homeReady
		return
	}

	if ( $named ) {
		try {
			# Check the selection without disk access. The worker validates the
			# Windows paths, guest mounts and current policy before opening.
			$plan = Get-AgentsWorkspacePlan $script:config $named
			foreach ( $entry in $plan.folders ) {
				if ( $entry.root -cin $script:pendingFolderMounts -or
					($effective -and $entry.root -cnotin @($effective.Folders | ForEach-Object Mount)) ) {
					throw "The workspace needs $($entry.root). Wait for Folder access or select another workspace on Home."
				}
			}
			$id = if ( $Command -clike 'ssh:*' ) { $Command.Substring(4) } elseif ( $Command ) { $Command } else { 'shell' }
			if ( $nativeEditor -and $id -ne 'antigravity' -and -not (Test-UiSshEnrolled $id) ) {
				throw 'Set up the SSH connection for this editor first.'
			}
			if ( -not $nativeEditor -and ($script:homeProfileIssues.ContainsKey($Command) -or
				($script:homeChecked.Contains($Command) -and -not $script:homeAvailable.Contains($Command))) ) {
				throw 'This app is unavailable. Check Home for setup or profile details.'
			}
			$options = @{
				PolicyHash        = Get-AgentsPolicyHash $script:config
				WorkspaceKey      = Get-AgentsWorkspaceKey $named
				WorkspaceRevision = $revision
				OpenAnyway        = [bool]$effective
				Terminal          = -not $nativeEditor
			}
			$script:editorLaunchJobs[$Command] = Start-UiEditorWorker $id @options
			Set-UiLaunchAvailability (-not $effective)
		} catch {
			Show-UiError $_.Exception.Message -Failure $_
		}
		return
	}

	if ( $nativeEditor ) {
		try {
			$id = if ( $Command -ceq 'antigravity' ) { $Command } else { $Command.Substring(4) }
			$workspace = if ( $effective ) {
				Get-AgentsAddingWorkspace $script:config $effective $id
			} else {
				Get-AgentsRemoteWorkspace $script:config $id
			}
			foreach ( $mount in $script:pendingFolderMounts ) {
				if ( $workspace -ceq $mount -or $workspace.StartsWith($mount + '/', [StringComparison]::Ordinal) ) {
					throw "The workspace at $mount is waiting for its Windows folder. Try again when the folder is available or choose another SSH workspace."
				}
			}

			if ( $id -ne 'antigravity' -and -not (Test-UiSshEnrolled $id) ) {
				if ( $id -ceq 't3' ) { throw 'Select Set up SSH for T3 Code on Home.' }
				if ( $id -ceq 'claude' ) {
					throw 'Select Set up SSH for Claude desktop on Home.'
				}
				throw 'The SSH connection needs setup. Run Setup.cmd -EnableAppSSH.'
			}
			$script:editorLaunchJobs[$Command] = Start-UiEditorWorker $id (Get-AgentsPolicyHash $script:config) -OpenAnyway:([bool]$effective)
			Set-UiLaunchAvailability (-not $effective)
		} catch {
			$failure = $_
			Update-UiHomeAvailability $script:homeReady
			Show-UiError $failure.Exception.Message -Failure $failure
		}

		return
	}

	if ( $Command -cin @('grok-build', 'antigravity', 'claude', 'opencode') -and
		(($script:homeChecked.Contains($Command) -and -not $script:homeAvailable.Contains($Command)) -or $script:homeProfileIssues.ContainsKey($Command)) ) {
		$script:tabs.SelectTab('Home')
		Show-UiMainWindow

		if ( -not $script:homeChecked.Contains($Command) ) {
			Start-UiAppCheck
		}

		return
	}

	$argsText = '-d agents -u agent --cd /home/agent -- /usr/local/bin/agentswsl-launch'

	$argsText += Get-AgentsGuestAppArguments $Command
	if ( $effective ) {
		Start-AgentsWslTerminal $argsText -PreferTerminal -DirectClient $Command -AddingPolicyHash (Get-AgentsPolicyHash $script:config)
	} else {
		Start-AgentsWslTerminal $argsText -PreferTerminal -DirectClient $Command
	}
}

function New-UiPage {
	param([string] $Name)

	$page                         = New-Object System.Windows.Forms.TabPage
	$page.Name                    = $Name
	$page.Text                    = $Name
	$page.Padding                 = [Windows.Forms.Padding]::new(8)
	$page.UseVisualStyleBackColor = $true
	[void]$script:tabs.TabPages.Add($page)
	$table             = New-Object System.Windows.Forms.TableLayoutPanel
	$table.Dock        = 'Fill'
	$table.ColumnCount = 1
	$table.AutoScroll  = $true
	[void]$table.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 100))
	$page.Controls.Add($table)

	return $table
}

function Add-UiLine {
	param($Parent, $Control, [switch]$Fill)

	$r               = $Parent.RowStyles.Count
	$Parent.RowCount = $r + 1
	$style           = [Windows.Forms.RowStyle]::new('AutoSize')

	if ( $Fill ) {
		$style = [Windows.Forms.RowStyle]::new('Percent', 100)
	}
	[void]$Parent.RowStyles.Add($style)
	$Parent.Controls.Add($Control, 0, $r)
}

function New-AgentsMainForm {

	$script:queuedPolicyPath  = Join-Path ([IO.Path]::GetDirectoryName($script:configPath)) 'queued-folder-policy.sha256'
	$script:mountChangeQueued = [IO.File]::Exists($script:queuedPolicyPath)
	$script:waitingForExplorer = $false
	$script:startedPolicyHash = ''
	$script:settingsRevision  = $script:receiptStamp = ''
	$script:form              = New-Object AgentsWSL.MonitorAwareForm
	$form                     = $script:form
	$form.SuspendLayout()
	$form.Text                = 'AgentSubSystem'
	$script:appIcons          = @{
		Dark  = New-UiIcon $form 'Dark'
		Light = New-UiIcon $form 'Light'
	}
	$form.AutoScaleDimensions = [Drawing.SizeF]::new(96, 96)
	$form.AutoScaleMode       = 'Dpi'
	$form.Font                = $script:uiFont
	$form.StartPosition       = 'CenterScreen'
	$form.Size                = [AgentsWSL.MainWindowPlacement]::DefaultVisibleSize
	$form.MinimumSize         = [Drawing.Size]::new(640, 350)
	$script:tabs              = New-Object AgentsWSL.ThemeTabControl
	$main                     = [AgentsWSL.MainWindowLayout]::new( $script:tabs, $form )
	$main.Dock                = 'Fill'
	$main.ColumnCount         = 1
	$main.Padding             = [Windows.Forms.Padding]::new(8)
	[void]$main.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 100))
	$script:tabs.Dock           = 'Fill'
	$script:tabs.AccessibleName = 'AgentSubSystem pages'
	Add-UiLine $main $script:tabs -Fill
	New-UiHomePage

	$page            = New-UiPage 'Folder access'
	$bar             = New-Object Windows.Forms.TableLayoutPanel
	$bar.AutoSize    = $true
	$bar.Dock        = 'Fill'
	$bar.ColumnCount = 4
	[void]$bar.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 100))
	[void]$bar.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('AutoSize'))
	[void]$bar.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('AutoSize'))
	[void]$bar.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('AutoSize'))
	$bar.Controls.Add((New-UiLabel 'Allowed folders'), 0, 0)
	$script:folderRecovery         = New-UiButton 'Verify changes' 'FolderRecovery'
	$script:folderRecovery.Visible = $false
	$script:folderRecovery.Add_Click({
		$reviewedHash = Get-AgentsPolicyHash $script:config

		if ( -not (Confirm-UiAction 'Recovering saved folder permissions may restart agents and close its running sessions. Continue?' $script:folderRecovery.Text) ) {
			return
		}

		Update-UiSyncState

		if ( $script:mountBusy -or $script:wslShutdownJob -or $script:workspacePowerJob -or (Test-UiExternalWorker) -or (Test-UiFolderPolicy) ) {
			return
		}

		if ( $reviewedHash -ne (Get-AgentsPolicyHash $script:config) ) {
			Set-UiStatus 'Folder settings changed. Review the refreshed list.'

			return
		}

		Start-UiSync -AllowRecoveryRestart
	})
	$bar.Controls.Add($script:folderRecovery, 1, 0)
	$exclusions = New-UiButton 'Filename exclusions...' 'EditExclusions'
	Set-UiSettingHelp $exclusions 'Block matching files and folders in shared folders and the inbox. New names may be readable until the check finishes.'
	$exclusions.Add_Click({ try { Edit-UiFilenameExclusions } catch { Show-UiError $_.Exception.Message -Failure $_ } })
	$bar.Controls.Add($exclusions, 2, 0)
	$script:addFolder                       = New-UiButton '+ Add folder' 'AddFolder'
	$script:addFolder.AccessibleDescription = 'Choose one or more folders to share read-only. Hold Ctrl or Shift to select multiple folders.'
	$script:addFolder.Add_Click({
		$start    = [string]$script:config.BrowseStart
		$validate = { param($paths) Get-UiFolderSelectionMessage $paths }
		$chosen   = [AgentsFolderDialog]::Pick($script:form.Handle, 'Choose folders for read-only access', $start, $validate)

		if ( $chosen ) {
			Add-UiFolder $chosen
		}
	})
	$bar.Controls.Add($script:addFolder, 3, 0)
	Add-UiLine $page $bar
	Add-UiLine $page (New-UiLabel 'Folder changes apply live when possible. If agents must restart, its running sessions close.')
	$script:emptyFolders = New-UiLabel 'No folders have been added.'
	Add-UiLine $page $script:emptyFolders
	$script:folders = New-Object AgentsWSL.FolderGrid
	$script:folders.Columns['Effective'].ToolTipText = 'Access the Linux agent had when WSL last tested this folder.'
	$script:folders.Add_AccessChanged({ param($sender, $eventArgs) Set-UiFolderAccess $eventArgs.Mount $eventArgs.Access $eventArgs.WindowsPath })
	$script:folders.Add_RemoveRequested({ param($sender, $eventArgs) Remove-UiFolder $eventArgs.Mount $eventArgs.WindowsPath })
	$script:folders.Add_CopyPathRequested({ param($path)
		Set-AgentClipboard $path
		$script:statusRow.ShowCopyFeedback( 'Copied the folder path' )
	})
	Add-UiLine $page $script:folders -Fill

	$page = New-UiPage 'Inbox'
	Add-UiLine $page (New-UiLabel 'Windows inbox folder')
	$script:inboxBox                = New-Object Windows.Forms.TextBox
	$script:inboxBox.AccessibleName = 'Windows inbox folder'
	$script:inboxBox.Text           = [string]$script:config.InboxWindows
	$script:inboxBox.Dock           = 'Fill'
	Add-UiLine $page ( [AgentsWSL.TextEditorFrame]::new( $script:inboxBox, 1 ) )
	$actions          = New-UiLine
	$script:saveInbox = New-UiButton 'Save inbox folder' 'SaveInbox'
	$script:saveInbox.Add_Click({
		$next = Read-UiConfig
		$path = $script:inboxBox.Text.Trim()

		if ( $path -eq $next.InboxWindows -and (Test-AgentsVolumeMatch (Get-AgentsInboxEntry $next)) ) { return }

		$next.InboxWindows = $path
		try {
			Set-AgentsDriveBinding $next -Inbox
		} catch {
			Show-UiFolderNotice $_.Exception.Message
			return
		}
		Save-UiMountChange $next "Use $path for the inbox?"
		$script:inboxBox.Text = [string]$script:config.InboxWindows
	})
	$open          = New-UiButton 'Open today in Explorer' 'OpenToday'
	$copyToday     = New-UiButton "Copy today's path" 'CopyToday'
	$copyYesterday = New-UiButton "Copy yesterday's path" 'CopyYesterday'
	$open.Add_Click({ Open-UiInbox })
	$copyToday.Add_Click({ Copy-UiInbox (Get-Date) })
	$copyYesterday.Add_Click({ Copy-UiInbox (Get-Date).AddDays(-1) })
	$actions.Controls.AddRange(@($script:saveInbox, $open, $copyToday, $copyYesterday))
	Add-UiLine $page $actions
	$drop                 = New-Object Windows.Forms.GroupBox
	$drop.Text            = 'Files and screenshots'
	$drop.Dock            = 'Fill'
	$drop.Padding         = [Windows.Forms.Padding]::new(12)
	$inside               = New-UiLine
	$inside.FlowDirection = 'TopDown'
	$inside.Controls.Add((New-UiLabel "Drop files here to copy them into today's inbox."))
	$paste = New-UiButton 'Paste into inbox' 'PasteIntoInbox'
	$paste.Add_Click({ Set-UiDropResult @(Receive-ClipboardDump) })
	$inside.Controls.Add($paste)
	$drop.Controls.Add($inside)
	Connect-UiDrop $drop
	Connect-UiDrop $inside
	Add-UiLine $page $drop -Fill

	New-UiResourcePage

	New-UiServicesPage (New-UiPage 'Servers')
	New-UiSoftwarePage
	New-UiAboutPage

	$script:statusClock.Reset()
	$script:statusRow = New-Object AgentsWSL.StatusRow
	Set-UiVmIndicator 'Unknown'
	$script:statusRow.Dock = 'Fill'
	Add-UiLine $main $script:statusRow
	$form.Controls.Add($main)
	$script:launchItems = @()
	$form.Add_Shown({
		$script:folders.UpdateMetrics([int]$script:form.MonitorDpi)
		[void]$script:tabs.Focus()
	})
	$form.Add_MonitorMetricsChanging({ $script:scrollBeforeDpi = $script:folders.CaptureScrollPosition() })
	$form.Add_MonitorMetricsChanged({
		param($sender, $eventArgs)
		$script:folders.UpdateMetrics($sender.MonitorDpi)
		$script:folders.RestoreScrollPosition( $script:scrollBeforeDpi )
	})
	Set-UiTheme -Mode (Get-UiThemeMode)
	$form.ResumeLayout($true)
	Sync-UiFolderRows
	Update-UiAvailability
}

function Show-UiMainWindow {
	param([switch]$Inbox)

	if ( $script:workspacePowerJob -and $script:workspacePowerJob['ExitAfterStop'] ) {
		# A stop already sent to WSL cannot be canceled. Keep the reopened window.
		$script:workspacePowerJob['ExitAfterStop'] = $false
		Update-UiSoftwareExitAction
	}

	if ( $script:exitAfterSoftware ) {
		$script:exitAfterSoftware = $false
		Update-UiSoftwareExitAction
	}

	if ( $Inbox ) {
		$script:tabs.SelectTab('Inbox')
	}
	$script:form.Show()

	if ( $script:form.WindowState -eq 'Minimized' ) {
		[AgentsWSL.MainWindowPlacement]::RestoreIfMinimized($script:form)
	}
	$script:form.Activate()
}

function Test-UiInstallInProgress {
	# Live inventory can also be applying an upgrade to an older guest.
	return ($script:serviceJob -or $script:claudeCliInstall -or $script:softwareBatch -or ($script:softwareJob -and
		($script:softwareJob['QueuedRestriction'] -or $script:softwareJob.Action -in 'OpenCodeInstall', 'OpenCodeCheck', 'GitOn', 'GitOff', 'Instructions', 'AllowCodexReads', 'BlockCodexReads' -or
		($script:softwareJob.Action -eq 'Check' -and ($script:softwareOutcome -or
		($script:softwareJob['Background'] -and -not $script:softwareJob['PublishersOnly']))))))
}

function Update-UiSoftwareExitAction {

	if ( -not $script:tray -or -not $script:tray.ContextMenuStrip ) { return }

	$item = $script:tray.ContextMenuStrip.Items['ExitAgentsWSL']

	if ( -not $item ) { return }

	$stopping = $script:workspacePowerJob -and $script:workspacePowerJob['ExitAfterStop']
	$item.Text = if ( $stopping ) {
		'Stopping agents...'
	} elseif ( $script:exitAfterSoftware ) {
		'Exiting after updates finish'
	} elseif ( Test-UiInstallInProgress ) {
		'Exit after updates finish'
	} elseif ( Test-AgentsStopOnExit $script:config ) {
		'Stop agents and exit'
	} else {
		'Exit'
	}
	$item.Enabled = -not ($script:exitAfterSoftware -or $stopping)
}

function Close-UiLauncher {
	param([switch] $ForSetup)

	$script:uiExitReason = if ( $ForSetup ) { 'Setup close' } else { 'Tray exit' }
	$script:quitting     = $true
	$script:form.Close()
}

function New-UiSetupCloseEvent {

	$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
	try {
		$security = [Security.AccessControl.EventWaitHandleSecurity]::new()
		$security.AddAccessRule([Security.AccessControl.EventWaitHandleAccessRule]::new(
			$identity.User, 'FullControl', 'Allow'
		))
		$created = $false
		return [Threading.EventWaitHandle]::new(
			$false, [Threading.EventResetMode]::AutoReset, "Local\AgentSubSystem.Setup.Close.$PID", [ref]$created, $security
		)
	} finally {
		$identity.Dispose()
	}
}

function Update-UiSetupClose {

	if ( -not $script:setupClose.WaitOne(0) ) { return }

	# Setup repeats its request while it waits. Discard a busy request so canceling
	# the installer cannot leave a shutdown queued behind a dialog or a worker.
	if ( $script:form.HasModalDialog -or $script:softwareConfirming -or (Get-UiWorkspacePowerState -ForSetup) -eq 'Busy' ) { return }

	Stop-UiBackgroundPublisherCheck
	Close-UiLauncher -ForSetup
}

function Confirm-UiExitWithoutStop ( [string] $Reason ) {

	Update-UiSoftwareExitAction

	if ( Confirm-UiAction "$Reason Exit AgentSubSystem without waiting for agents to stop?" 'Exit without stopping agents?' ) {
		Close-UiLauncher
	} else {
		Show-UiMainWindow
	}
}

function Close-UiAfterSoftware {

	# Only the tray Exit action and its deferred completion reach this point.
	$script:exitAfterSoftware = $false
	Stop-UiBackgroundPublisherCheck

	if ( -not (Test-AgentsStopOnExit $script:config) ) {
		Close-UiLauncher
		return
	}

	if ( $script:workspacePowerJob -and $script:workspacePowerJob.Action -eq 'Stop' ) {
		$script:workspacePowerJob['ExitAfterStop'] = $true
	} elseif ( (Get-UiWorkspacePowerState) -eq 'Busy' ) {
		Confirm-UiExitWithoutStop 'A workspace operation is still in progress.'
		return
	} else {
		# The worker checks the actual running state and validates distro ownership.
		Start-UiWorkspacePowerAction Stop -ExitAfterStop
	}

	Update-UiSoftwareExitAction
}

function New-UiTray {
	param([switch]$Hidden)

	$script:tray      = New-Object Windows.Forms.NotifyIcon
	$script:tray.Text = 'AgentSubSystem'

	# Application.Run can dispose the form before Windows removes the notification icon.
	$script:trayIcons = @{
		Dark  = New-UiIcon $script:tray 'Dark'
		Light = New-UiIcon $script:tray 'Light'
	}
	Update-UiTrayIcon
	$menu             = New-Object Windows.Forms.ContextMenuStrip
	$open             = $menu.Items.Add('Open AgentSubSystem')
	$open.Add_Click({ Show-UiMainWindow })
	$inbox = $menu.Items.Add('Open inbox')
	$inbox.Add_Click({ Show-UiMainWindow -Inbox })
	[void]$menu.Items.Add([Windows.Forms.ToolStripSeparator]::new())
	$script:trayProtectionAction = $menu.Items.Add('Launch status - open Home')
	$script:trayProtectionAction.Add_Click({
		$script:tabs.SelectTab('Home')
		Show-UiMainWindow
	})
	$script:traySignInAction = $menu.Items.Add('Cancel background start')
	$script:traySignInAction.ToolTipText = $script:traySignInAction.AccessibleDescription =
		'Pause automatic startup until you launch an app. Existing sessions keep running.'
	$script:traySignInAction.Add_Click({ Stop-UiSignInPreparation })
	$commands = [ordered]@{
		'Shell'          = ''
		'Grok'           = 'grok'
		'Grok Build'     = 'grok-build'
		'Codex'          = 'codex'
		'Antigravity'    = 'antigravity'
		'Antigravity CLI' = 'agy'
		'VS Code'        = 'ssh:vscode'
		'Codex desktop'  = 'ssh:codex'
		'Claude desktop' = 'ssh:claude'
		'Claude Code'    = 'claude'
		'T3 Code'        = 'ssh:t3'
		'OpenCode'       = 'opencode'
	}

	foreach ( $pair in $commands.GetEnumerator() ) {
		$item      = $menu.Items.Add($pair.Key)
		$item.Name = $pair.Key
		$item.Tag  = $pair.Value
		$item.Add_Click({ param($sender, $eventArgs) Start-UiAgent ([string]$sender.Tag) })
		$script:launchItems += $item
	}
	$menu.Add_Opening({
		$script:config     = Read-UiConfig
		$script:mountState = Get-AgentsMountState
		Update-UiSoftwareExitAction
		Sync-UiFolderRows
		Update-UiAvailability

		if ( -not $script:workspaceAutoStartPaused -and $script:config['KeepWarm'] -and $script:homeReady -and -not $script:homeCheckKey ) {
			Start-UiAppCheck
		}

		if ( -not $script:workspaceAutoStartPaused -and $script:config['KeepWarm'] -and $script:homeReady -and $script:protectionState -eq 'Idle' ) {
			$script:lastLaunchSurface.Restart()
			Begin-UiProtectionMonitor
			Set-UiLaunchAvailability $true
		}
	})
	[void]$menu.Items.Add([Windows.Forms.ToolStripSeparator]::new())
	$quit      = $menu.Items.Add('Exit')
	$quit.Name = 'ExitAgentsWSL'
	$quit.Add_Click({
		if ( Test-UiInstallInProgress ) {
			$script:exitAfterSoftware = $true
			Update-UiSoftwareExitAction
			$script:form.Hide()
		} else {
			Close-UiAfterSoftware
		}
	})
	$script:tray.ContextMenuStrip = $menu
	Update-UiSoftwareExitAction
	$script:tray.Add_DoubleClick({ Show-UiMainWindow })
	Set-UiTrayTheme ((Get-UiThemeMode) -eq 'Dark')
	$script:tray.Visible = -not $Hidden
	Update-UiAvailability
}

function Sync-UiResourceSampling ([switch]$VisibilityOnly) {

	if ( $script:quitting ) { return }

	$active = $script:form.Visible -and $script:form.WindowState -ne 'Minimized' -and
		$script:tabs.SelectedTab -and $script:tabs.SelectedTab.Name -ceq 'WSL resources'

	if ( -not $active ) {
		Set-UiResourceStatus -State Idle -Text '' -Detail ''

		if ( $script:resourceTimer.Enabled ) {
			$script:resourceTimer.Stop()
			Stop-AgentsTelemetry -KeepHistory
		}

		return
	}

	$script:resourceTimer.Start()

	if ( $VisibilityOnly ) { return }

	if ( $script:wslShutdownJob ) {
		Set-UiResourceStatus -State Stopping -Text 'WSL shutdown pending' -Detail 'Waiting for WSL to finish shutting down.'

		return
	}

	if ( $script:workspacePowerJob -or $script:mountBusy -or (Test-UiExternalWorker) ) {
		if ( $script:telemetryJob -or $script:telemetryState -ne 'Idle' ) {
			Stop-AgentsTelemetry -KeepHistory
		}
		Update-UiResourceCharts @{ Now = (Get-AgentsTelemetrySeconds); Samples = @(); State = 'Paused'; Message = 'Monitoring resumes after the sandbox update.' }

		return
	}

	$snapshot = Update-AgentsTelemetry -Active $true -Config $script:config
	Update-UiResourceCharts $snapshot
}

function Start-AgentsWindow {
	param([switch]$Startup)

	$script:showWindow = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::AutoReset, 'Local\AgentsWSL-ShowWindow')
	$script:mutex      = [Threading.Mutex]::new($false, 'Local\AgentsWSL')
	$script:setupClose = $null
	$owns              = $false
	$marker            = $null
	$completed         = $null

	try {
		try {
			$owns = $script:mutex.WaitOne(0)
		} catch [Threading.AbandonedMutexException] {
			$owns = $true
		}

		if ( -not $owns ) {
			if ( -not $Startup ) { [void]$script:showWindow.Set() }

			return
		}

		$script:setupClose = New-UiSetupCloseEvent
		$script:configPath = Get-AgentsConfigPath

		if ( -not [IO.File]::Exists($script:configPath) ) {
			if ( $Startup ) { return }

			Show-UiFirstRun

			return
		}

		Initialize-AgentsExplorerMenus
		$script:explorerAccount      = [Microsoft.Win32.Registry]::CurrentUser
		$explorerLauncher            = Join-Path $script:explorerDirectory 'AgentsWSL.exe'
		[AgentsWSL.ExplorerMenus]::Upgrade( $script:explorerAccount, $explorerLauncher )
		$script:explorerRegistration = @( [AgentsWSL.ExplorerMenus]::Registered( $script:explorerAccount, $explorerLauncher ) )
		$script:config     = Read-UiConfig
		$script:mountState = Get-AgentsMountState
		$script:quitting   = $false
		[Windows.Forms.Application]::SetUnhandledExceptionMode('CatchException')
		[Windows.Forms.Application]::add_ThreadException({
			param($sender, $eventArgs)
			Show-UiError $eventArgs.Exception.Message -Exception $eventArgs.Exception -Operation 'Window callback'
		})
		New-AgentsMainForm

		try {
			[void][AgentsWSL.MainWindowPlacement]::new($script:form, [AgentsWSL.MainWindowPlacement]::UserKey)
			New-UiTray
			$script:uiStarted    = $true
			$script:uiExitReason = 'Message loop ended'
			$marker              = Start-AgentsUiSession -Startup:$Startup
			$script:form.Add_FormClosing({
				param($sender, $eventArgs)

				if ( $eventArgs.CloseReason -eq 'UserClosing' -and -not $script:quitting ) {
					$eventArgs.Cancel = $true
					$sender.Hide()
				} elseif ( $eventArgs.CloseReason -eq 'WindowsShutDown' ) {
					$script:uiExitReason = 'Windows shutdown'
				}
			})
			$script:resourceTimer          = New-Object Windows.Forms.Timer
			$script:resourceTimer.Interval = 1000
			$script:resourceTimer.Add_Tick({ Sync-UiResourceSampling })
			# Check only in-memory completions here. No guest calls on the UI thread.
			$script:serviceTimer          = [Windows.Forms.Timer]::new()
			$script:serviceTimer.Interval = 150
			$script:serviceTimer.Add_Tick({
				Update-UiServiceJob
				Update-UiServiceMonitor

				if ( -not ( $script:servicePageActive -or $script:serviceJob -or $script:serviceMonitor ) ) {
					$script:serviceTimer.Stop()
				}
			})
			$syncPages = {
				Sync-UiServicePage
				Sync-UiResourceSampling -VisibilityOnly
				Update-UiHomeStatus
			}
			$script:tabs.Add_SelectedIndexChanged( $syncPages )
			$script:form.Add_VisibleChanged( $syncPages )
			$script:form.Add_MinimizedChanged( $syncPages )
			$script:timer          = New-Object Windows.Forms.Timer
			$script:timer.Interval = 1200
			$script:timer.Add_Tick({
				Update-UiSetupClose
				if ( $script:quitting ) { return }
				Update-UiTheme
				Update-UiStatusTimeout
				Update-UiWorkspacePower
				if ( $script:quitting ) { return }

				if ( $script:showWindow.WaitOne(0) ) {
					Show-UiMainWindow
				}
				Update-UiSyncState
				Update-UiEditorLaunchJobs
				Update-UiDisplayModeChange
				Update-UiProtectionSession
				Update-UiPermissionSync
				Update-UiWorkspaceSync
				Update-UiDesktopEnrollment
				Update-UiClaudeCliInstall
				if ( $script:quitting ) { return }
				Update-UiAppProbe
				Update-UiSoftwareJob
				if ( $script:quitting ) { return }
				Update-UiRestrictionsDialog
				Update-UiInstructionsDialog
				Update-UiWslShutdown
				Update-UiVmStatus
				Sync-UiServicePage
				Update-UiExclusionMonitor
				Update-UiScheduledSoftwareCheck
			})
			$script:timer.Start()

			if ( $Startup ) {
				Start-UiSignInPreparation
				# Run(form) shows the window. Keep it hidden until the first manual
				# launch and honor tray Exit even if no form handle was ever created.
				$script:form.Add_Disposed({ [Windows.Forms.Application]::ExitThread() })
				[Windows.Forms.Application]::Run()
			} else {
				[Windows.Forms.Application]::Run($script:form)
			}
		} finally {
			$script:quitting = $true

			if ( Get-Variable timer -Scope Script -ErrorAction SilentlyContinue ) {
				$script:timer.Dispose()
			}

			if ( Get-Variable resourceTimer -Scope Script -ErrorAction SilentlyContinue ) {
				$script:resourceTimer.Dispose()
			}
			if ( $script:serviceTimer ) { $script:serviceTimer.Dispose() }
			Stop-UiServiceMonitor -Exiting
			Close-UiWslShutdownJob
			if ( $script:workspaceSyncJob ) { Close-UiEditorLaunchJob $script:workspaceSyncJob }
			if ( $script:workspacePowerJob ) { Close-UiEditorLaunchJob $script:workspacePowerJob }
			if ( $script:displayModeJob ) { Close-UiEditorLaunchJob $script:displayModeJob }
			Stop-UiVmInventory
			Stop-AgentsTelemetry
			Stop-UiAppProbe
			Stop-UiProtectionMonitor
			Stop-UiExclusionMonitor -Exiting

			foreach ( $job in $script:editorLaunchJobs.Values ) {
				Close-UiEditorLaunchJob $job
			}
			$script:editorLaunchJobs.Clear()

			if ( $script:tray ) {
				$script:tray.Visible = $false

				if ( $script:tray.ContextMenuStrip ) {
					$script:tray.ContextMenuStrip.Dispose()
				}
				$script:tray.Dispose()
			}
			$script:form.Dispose()
		}
		$completed = $script:uiExitReason
	} finally {
		if ( $script:setupClose ) { $script:setupClose.Dispose() }
		if ( $owns ) {
			# A terminating error is recorded by the host trap instead of a normal exit.
			if ( $marker -or $completed ) { Stop-AgentsUiSession $marker $completed }
			[void]$script:mutex.ReleaseMutex()
		}
		$script:mutex.Dispose()
		$script:showWindow.Dispose()
	}
}
