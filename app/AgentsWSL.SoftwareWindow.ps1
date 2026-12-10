# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

$script:recentUpdateDialog = $null

function Test-UiInstallableUpdate {
	param($Entry)

	if ( $Entry -and $Entry.PSObject.Properties['IsPublisherTrustRequired'] ) {
		if ( $Entry.IsPublisherTrustRequired -isnot [bool] ) {
			return $false
		}

		if ( $Entry.IsPublisherTrustRequired ) {
			# The operator must be able to identify the specific publisher file being approved.
			if ( $Entry.Id -cnotin @('grok', 'antigravity') -or -not $Entry.PSObject.Properties['Artifacts'] -or @($Entry.Artifacts).Count -ne 1 ) {
				return $false
			}

			$artifact = $Entry.Artifacts[0]
			$url      = $null

			if ( -not $artifact -or -not $artifact.PSObject.Properties['Url'] -or
				-not [Uri]::TryCreate([string]$artifact.Url, [UriKind]::Absolute, [ref]$url) -or $url.Scheme -cne 'https' -or
				-not $artifact.PSObject.Properties['ETag'] -or [string]::IsNullOrWhiteSpace($artifact.ETag) -or
				-not $artifact.PSObject.Properties['Size'] -or $artifact.Size -notmatch '^[1-9][0-9]{0,15}$' ) {
				return $false
			}
		}
	} elseif ( $Entry -and $Entry.Id -cin @('grok', 'antigravity') ) {
		return $false
	}

	return ($null -ne $Entry -and $Entry.Status -ceq 'Available' -and
		$Entry.Id -cin $script:softwareAgentIds -and $Entry.Latest -cmatch '\A(0|[1-9][0-9]{0,5})(\.(0|[1-9][0-9]{0,5})){2}\z' -and
		$Entry.PSObject.Properties['AgeText'] -and -not [string]::IsNullOrWhiteSpace($Entry.AgeText) -and
		$Entry.PSObject.Properties['IsRecent'] -and $Entry.IsRecent -is [bool] -and
		$Entry.PSObject.Properties['ReleaseToken'] -and $Entry.ReleaseToken -cmatch '\A[a-f0-9]{64}\z')
}

function Set-UiRecentUpdateTheme ([bool]$Dark) {
	if ( $script:recentUpdateDialog ) {
		$script:recentUpdateDialog.DarkTitleBar = $Dark
		[AgentsWSL.AppTheme]::Apply($script:recentUpdateDialog, $Dark)
	}
}

function Confirm-UiSoftwareUpdates ($Entries) {

	$choices        = @($Entries | ForEach-Object { '{0} {1} ({2} old)' -f $_.Name, $_.Latest, $_.AgeText }) -join [Environment]::NewLine
	$recent         = @($Entries | Where-Object IsRecent).Count -gt 0
	$publisherTrust = @($Entries | Where-Object { $_.PSObject.Properties['IsPublisherTrustRequired'] -and $_.IsPublisherTrustRequired })

	if ( -not $recent -and -not $publisherTrust.Count ) {
		return Confirm-UiAction ("Install the following updates in the agents distro?" + [Environment]::NewLine + [Environment]::NewLine + $choices) 'Install software updates'
	}

	$dialog                    = New-Object AgentsWSL.MonitorAwareForm
	$script:recentUpdateDialog = $dialog

	try {
		$dialog.Name                = 'RecentSoftwareUpdate'
		$dialog.Text                = if ( $publisherTrust.Count ) { 'Trust publisher downloads?' } else { 'Install recent updates?' }
		$dialog.FormBorderStyle     = 'FixedDialog'
		$dialog.StartPosition       = 'CenterParent'
		$dialog.MinimizeBox         = $dialog.MaximizeBox = $dialog.ShowInTaskbar = $false
		$dialog.Font                = $script:uiFont
		$dialog.Icon                = $script:form.Icon
		$dialog.AutoScaleDimensions = [Drawing.SizeF]::new(96, 96)
		$dialog.AutoScaleMode       = 'Dpi'
		$dialog.AutoSize            = $true
		$dialog.AutoSizeMode        = 'GrowAndShrink'
		$layout                     = New-Object Windows.Forms.TableLayoutPanel
		$layout.AutoSize            = $true
		$layout.AutoSizeMode        = 'GrowAndShrink'
		$layout.Dock                = 'Fill'
		$layout.Padding             = [Windows.Forms.Padding]::new(12)
		$layout.ColumnCount         = 1
		$paragraphs                 = @('Install in the agents distro?', $choices)

		if ( $recent ) {
			$paragraphs += 'We recommend waiting 72 hours after publication. You can install these updates now.'
		}

		if ( $publisherTrust.Count ) {
			$names = @($publisherTrust | ForEach-Object Name) -join ', '
			$paragraphs += "For $names, the publisher provides an HTTPS download without a SHA-256 or SHA-512 checksum. Choose Trust and install to accept the exact files listed below."
		}
		$message                      = $paragraphs -join ([Environment]::NewLine + [Environment]::NewLine)
		$dialog.AccessibleDescription = $message
		$label                        = New-UiLabel $message
		$label.MaximumSize            = [Drawing.Size]::new(410, 0)
		Add-UiLine $layout $label

		if ( $publisherTrust.Count ) {
			$files = foreach ( $entry in $publisherTrust ) {
				$artifact = $entry.Artifacts[0]
				@("$($entry.Name) $($entry.Latest)", $artifact.Url, ('{0:N0} bytes' -f [long]$artifact.Size), ('ETag ' + $artifact.ETag)) -join [Environment]::NewLine
			}
			$details                = [Windows.Forms.TextBox]::new()
			$details.Name           = 'PublisherFileDetails'
			$details.AccessibleName = 'Publisher download URLs, sizes and file identifiers'
			$details.Multiline      = $details.ReadOnly = $details.WordWrap = $true
			$details.ScrollBars     = 'Vertical'
			$details.Size           = [Drawing.Size]::new(410, 96)
			$details.Text           = $files -join ([Environment]::NewLine + [Environment]::NewLine)
			Add-UiLine $layout $details
		}
		$actions               = New-UiLine
		$actions.FlowDirection = 'RightToLeft'
		$cancel                = New-UiButton '&Cancel' 'CancelRecentSoftware'
		$cancel.DialogResult   = 'Cancel'
		$confirmText           = if ( $publisherTrust.Count ) { '&Trust and install' } else { '&Install anyway' }
		$install               = New-UiButton $confirmText 'ConfirmRecentSoftware'
		$install.DialogResult  = 'OK'
		$actions.Controls.AddRange(@($cancel, $install))
		Add-UiLine $layout $actions
		$dialog.Controls.Add($layout)
		$dialog.AcceptButton  = $dialog.CancelButton = $cancel
		$dialog.ActiveControl = $cancel
		Set-UiRecentUpdateTheme ((Get-UiThemeMode) -eq 'Dark')

		return $dialog.ShowDialog($script:form) -eq [Windows.Forms.DialogResult]::OK
	} finally {
		$script:recentUpdateDialog = $null
		$dialog.Dispose()
	}
}

function Update-UiSoftwareColumns {
	param([switch]$Measure)

	if ( $Measure ) {
		$script:softwareColumnMetrics = $null
	}
	$list = $script:softwareList

	if ( $script:softwareSizing -or -not $list.IsHandleCreated -or -not $list.Visible -or $list.ClientSize.Width -le 0 ) {
		return
	}

	$script:softwareSizing = $true

	try {
		$scale = [Math]::Max(96, $script:form.MonitorDpi) / 96.0

		if ( -not $script:softwareColumnMetrics ) {
			# Size from the stable catalog and the column formats. Live versions,
			# release ages and progress must never move a divider.
			$graphics = $list.CreateGraphics()

			try {
				$flags   = [Windows.Forms.TextFormatFlags]'SingleLine,NoPrefix,NoPadding'
				$space   = [Drawing.Size]::new(32767, 32767)
				$padding = [int][Math]::Ceiling(14 * $scale)
				$headers = [int[]]::new(5)
				$ideal   = [int[]]::new(5)

				for ( $i = 0; $i -lt 5; $i++ ) {
					$headers[$i] = [Windows.Forms.TextRenderer]::MeasureText($graphics, $list.Columns[$i].Text, $list.Font, $space, $flags).Width + $padding
					$ideal[$i] = $headers[$i]
				}
				$slot = [int][Math]::Ceiling(20 * $scale)

				if ( $list.Items.Count ) {
					$row  = $list.Items[0]
					$slot = [Math]::Max($slot, ($row.GetBounds('Label').Left - $row.Bounds.Left))
				}

				foreach ( $item in $script:softwareCatalog.Values ) {
					$width = [Windows.Forms.TextRenderer]::MeasureText($graphics, $item.Name, $list.Font, $space, $flags).Width
					$ideal[0] = [Math]::Max($ideal[0], $width + $padding + $slot)
				}
				$version = [Windows.Forms.TextRenderer]::MeasureText($graphics, '888.888.888', $list.Font, $space, $flags).Width + $padding

				foreach ( $i in 1, 2 ) {
					$ideal[$i] = [Math]::Max($headers[$i], $version)
				}

				foreach ( $entry in $script:config.Software ) {
					$width = [Windows.Forms.TextRenderer]::MeasureText($graphics, [string]$entry.Version, $list.Font, $space, $flags).Width + $padding
					$ideal[1] = [Math]::Max($ideal[1], [Math]::Min($width, ($headers[1] + [int](75 * $scale))))
				}
				$status = [Windows.Forms.TextRenderer]::MeasureText($graphics, 'Available (9999 days 23 hours old)', $list.Font, $space, $flags).Width
				$ideal[3] = [Math]::Max($headers[3], $status + $padding)
				$script:softwareColumnMetrics = @{ Headers = $headers; Ideal = $ideal }
			} finally {
				$graphics.Dispose()
			}
		}
		$metrics = $script:softwareColumnMetrics
		$widths  = [int[]]$metrics.Ideal.Clone()

		foreach ( $i in $script:softwareManualWidths.Keys ) {
			$widths[$i] = [int][Math]::Round($script:softwareManualWidths[$i] * $scale)
		}
		$available = $list.ViewportWidth
		$used      = $widths[0] + $widths[1] + $widths[2] + $widths[3] + $widths[4]

		# Abbreviate versions first. Keep operator-sized columns where space
		# permits and retain their preferred widths for the next resize.
		foreach ( $manual in $false, $true ) {
			foreach ( $i in 4, 1, 2, 3, 0 ) {
				if ( $used -le $available ) { break }

				if ( $script:softwareManualWidths.ContainsKey($i) -ne $manual ) { continue }

				$shrink = [Math]::Min(($used - $available), [Math]::Max(0, ($widths[$i] - $metrics.Headers[$i])))
				$widths[$i] -= $shrink
				$used -= $shrink
			}
		}
		if ( $used -gt $available ) {
			# Even the headers can exceed the viewport at large text sizes.
			for ( $i = 0; $i -lt 5; $i++ ) {
				$widths[$i] = [int][Math]::Floor($widths[$i] * $available / $used)
			}
		} elseif ( -not $script:softwareManualWidths.ContainsKey(4) ) {
			$widths[4] += [Math]::Max(0, ($available - $used))
		}

		for ( $i = 0; $i -lt 5; $i++ ) {
			if ( $list.Columns[$i].Width -ne $widths[$i] ) {
				$list.Columns[$i].Width = $widths[$i]
			}
		}
	} finally {
		$script:softwareSizing = $false
	}
}

function Request-UiSoftwareColumnFit {

	$list = $script:softwareList
	if ( $script:softwareSizing -or $script:softwareFitPending -or -not $list.IsHandleCreated ) { return }

	# Let the native list finish changing its scroll range before setting widths.
	$script:softwareFitPending = $true
	[void]$list.BeginInvoke([Action]{
		$script:softwareFitPending = $false
		Update-UiSoftwareColumns
	})
}

function Set-UiUpdateSelection {
	param([Windows.Forms.ItemCheckEventArgs]$Change)

	$list                        = $script:softwareList
	$idle                        = -not ($script:softwareJob -or $script:softwareBatch)
	$script:checkUpdates.Enabled = $idle -and $script:softwareDeferredAction -ne 'Check'
	$hasCheckedUpdate            = $false

	foreach ( $item in $list.Items ) {
		# ItemCheck fires before CheckedItems reflects the proposed change.
		$checked = if ( $Change -and $Change.Index -eq $item.Index ) { $Change.NewValue -eq 'Checked' } else { $item.Checked }

		if ( $checked -and $item.CanCheck ) {
			$hasCheckedUpdate = $true
			break
		}
	}
	$script:installUpdate.Enabled = $idle -and $hasCheckedUpdate

	if ( -not $idle ) { return }

	$item      = if ( $list.SelectedItems.Count ) { $list.SelectedItems[0] }
	$selection = if ( $item ) { $item.Tag }

	$detail = if ( $selection ) {
		[string]$selection.Message
	} elseif ( $item -and $item.UpdateInstructions ) {
		$item.UpdateInstructions
	} else {
		$script:softwareSummary
	}

	if ( $selection -and $selection.Status -eq 'Review' ) {
		$detail += ' To use the version packaged with a newer AgentSubSystem release, run its Setup.cmd.'
	}

	if ( $selection -and $selection.Id -cin @('grok-build', 'antigravity') ) {
		$detail += ' This is the Linux IDE in agents. The Windows SSH client updates separately.'
	}
	# The details field also exposes values that are truncated in narrow columns.
	$fields = if ( $item ) {
		for ( $i = 0; $i -lt $item.SubItems.Count; $i++ ) {
			$value = $item.SubItems[$i].Text

			if ( $value ) {
				if ( $i -in 1, 2 ) {
					"$($list.Columns[$i].Text) $value"
				} else {
					$value
				}
			}
		}
	}
	$source = if ( $item ) { $item.PackageSource }
	$downloads = if ( $selection -and $selection.PSObject.Properties['Artifacts'] ) {
		foreach ( $artifact in $selection.Artifacts ) {
			if ( $artifact.PSObject.Properties['Url'] -and $artifact.Url ) { 'Update download: ' + $artifact.Url }
		}
	}
	$text = @($script:softwareOutcome, ($fields -join '  |  '), $source, $detail) + @($downloads)
	$text = ($text | Where-Object { $_ }) -join [Environment]::NewLine

	if ( $script:softwareNote.Text -cne $text ) {
		$script:softwareNote.Text = $text
	}
}

function Start-UiSoftwareProcess {
	param([string] $Arguments)

	$start                        = New-Object Diagnostics.ProcessStartInfo
	$start.FileName               = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
	$start.Arguments              = $Arguments
	$start.WorkingDirectory       = Split-Path -Parent $PSScriptRoot
	$start.UseShellExecute        = $false
	$start.CreateNoWindow         = $true
	$start.RedirectStandardOutput = $start.RedirectStandardError = $true
	$start.StandardOutputEncoding = $start.StandardErrorEncoding = New-Object Text.UTF8Encoding $false
	$process                      = [Diagnostics.Process]::Start($start)

	return @{ Process = $process; Output = $process.StandardOutput.ReadToEndAsync(); Error = $process.StandardError.ReadToEndAsync() }
}

function Start-UiSoftwareWorker {
	param([string]$Action, $Entry)

	$arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action {1}' -f (Join-Path $PSScriptRoot 'AgentsWSL.UpdateWorker.ps1'), $Action

	if ( $Action -eq 'Install' ) {
		$arguments += ' -Id ' + $Entry.Id + ' -Version ' + $Entry.Latest + ' -ExpectedRelease ' + $Entry.ReleaseToken

		if ( $Entry.IsRecent ) {
			$arguments += ' -AllowRecent'
		}

		if ( $Entry.PSObject.Properties['IsPublisherTrustRequired'] -and $Entry.IsPublisherTrustRequired ) {
			$arguments += ' -AllowPublisherTrust'
		}
	} elseif ( $Action -in 'Inventory', 'Check' -and (Test-UiSoftwareGuestBusy) ) {
		$arguments += ' -SkipGuest'
	}
	$job                          = Start-UiSoftwareProcess $arguments
	$job.Action                   = $Action
	$job.Entry                    = $Entry
	$script:softwareJob           = $job
	$script:checkUpdates.Enabled  = $false
	$script:installUpdate.Enabled = $false
}

function Test-UiSoftwareGuestBusy {

	return ($script:wslShutdownJob -or $script:mountBusy -or $script:mountProcess -or (Test-UiExternalWorker) -or $script:workspacePowerJob)
}

function Reset-UiSoftwareOffers {
	param([switch]$KeepResults)

	# Publisher information can remain readable after installation eligibility expires.
	$script:softwareOffersLive = $false

	foreach ( $item in $script:softwareList.Items ) {
		if ( $item.Name -in $script:softwareAgentIds ) {
			$item.CanCheck = $false
			$item.Checked  = $false

			if ( $KeepResults ) { continue }

			$item.Tag      = $null
			$item.SubItems[2].Text = ''
			$item.SubItems[3].Text = 'Check again'
		}
	}
}

function Start-UiSoftwareCheck {

	Reset-UiSoftwareOffers
	try {
		Start-UiSoftwareWorker Check
		Set-UiStatus 'Checking software updates...' 'Busy'
	} catch {
		Set-UiSoftwareFailure $_.Exception.Message
		Set-UiUpdateSelection
	}
}

function Start-UiSoftwareInventory {

	if ( $script:softwareJob -or $script:softwareBatch -or $script:softwareDeferredAction -or -not $script:softwareList.Visible ) {
		return
	}

	try {
		Start-UiSoftwareWorker Inventory
	} catch {
		Set-UiSoftwareFailure $_.Exception.Message
		Set-UiUpdateSelection
	}
}

function Sync-UiSoftwareInventory ($Inventory) {

	$list      = $script:softwareList
	$installed = $Inventory.Installed
	$index     = 0
	$updating  = $false
	$partial   = $Inventory.PSObject.Properties['GuestState'] -and $Inventory.GuestState -ne 'Running'
	$owner     = if ( $Inventory.PSObject.Properties['GuestOwner'] ) { [string]$Inventory.GuestOwner }
	$sameOwner = $owner -and $script:softwareGuestOwner -ceq $owner

	if ( $script:softwareGuestOwner -and -not $sameOwner ) {
		Reset-UiSoftwareOffers
		$script:softwareSummary = 'Check for updates to compare the managed versions with publisher releases.'
		$script:softwareOutcome = ''

		foreach ( $entry in $script:config.Software ) {
			$script:softwareCatalog[$entry.Name].SubItems[1].Text = [string]$entry.Version
		}
	} elseif ( $partial ) {
		Reset-UiSoftwareOffers -KeepResults:$sameOwner
	}
	$script:softwareGuestOwner = $owner

	if ( $Inventory.PSObject.Properties['GuestState'] -and $Inventory.GuestState -ceq 'Running' -and
		$Inventory.PSObject.Properties['GitRestricted'] -and
		(-not $Inventory.PSObject.Properties['Cached'] -or -not $Inventory.Cached) ) {
		Set-UiObservedGitRestriction $owner $Inventory.GitRestricted
	}

	try {
		foreach ( $item in $script:softwareCatalog.Values ) {
			$present = $item.Name -cin $installed

			if ( $partial -and $sameOwner -and $item.ListView -eq $list -and -not $item.Name.EndsWith(' (Windows)') ) {
				# A skipped guest probe cannot confirm an uninstall.
				$present = $true
			}

			if ( $present -and $Inventory.PSObject.Properties['Locations'] ) {
				$location = $Inventory.Locations.PSObject.Properties[$item.Name]

				if ( $location -and $item.SubItems[4].Text -cne $location.Value ) {
					$item.SubItems[4].Text = $location.Value
				}
			}

			if ( $present -and $item.ListView -eq $list ) {
				$index++
				continue
			}

			if ( -not $present -and -not $item.ListView ) { continue }

			if ( -not $updating ) {
				$list.BeginUpdate()
				$updating = $true
			}

			if ( $present ) {
				[void]$list.Items.Insert($index, $item)
				$index++
			} else {
				$item.Remove()

				if ( $item.Name -in $script:softwareAgentIds ) {
					$item.Checked = $item.CanCheck = $false
					$item.Tag     = $null
					$item.Text    = $item.Name
					$item.SubItems[2].Text = ''
					$item.SubItems[3].Text = 'Not checked'
				}
			}
		}
	} finally {
		if ( $updating ) {
			$list.EndUpdate()
			$list.UpdateCheckBoxes()
			Request-UiSoftwareColumnFit
		}
	}
	$script:softwareInventoryMessage = [string]$Inventory.Message

	if ( $partial -and @($list.Items | Where-Object { -not $_.Name.EndsWith(' (Windows)') }).Count ) {
		$script:softwareInventoryMessage = 'Showing last detected Linux software. ' + $script:softwareInventoryMessage
	}
}

function Set-UiSoftwareFailure ([string]$Failure) {

	Reset-UiSoftwareOffers
	$script:softwareInventoryMessage = 'Could not refresh installed software. Choose Check for updates to retry.'
	$script:softwareSummary          = $script:softwareInventoryMessage + ' ' + $Failure
	Set-UiSoftwareGuide
}

function Set-UiSoftwareGuide {

	$available = @($script:softwareList.Items | Where-Object CanCheck).Count

	$script:softwareGuide.Text = if ( $script:softwareInventoryMessage ) {
		$script:softwareInventoryMessage
	} elseif ( $script:softwareList.Items.Count -eq 0 ) {
		'No supported software found.'
	} elseif ( $available -eq 0 ) {
		'No updates are ready to install.'
	} elseif ( $available -eq 1 ) {
		'1 update available. Check its box to install.'
	} else {
		"$available updates available. Check the ones to install."
	}
}

function Set-UiInstallOutcome {
	param($Entry, [string]$Failure)

	$item = $script:softwareList.Items[[string]$Entry.Id]

	if ( $Failure ) {
		$item.SubItems[3].Text = 'Failed'
		$script:softwareBatch.Results.Add(('{0} {1} failed. {2}' -f $Entry.Name, $Entry.Latest, $Failure))
	} else {
		$item.SubItems[1].Text = [string]$Entry.Latest
		$item.SubItems[3].Text = 'Installed'
		$script:softwareBatch.Installed++
		$script:softwareBatch.Results.Add(('Installed {0} {1}.' -f $Entry.Name, $Entry.Latest))
	}
}

function Start-UiNextSoftwareInstall {

	$batch = $script:softwareBatch

	while ( $batch.Queue.Count ) {
		$entry = $batch.Queue.Dequeue()

		try {
			Start-UiSoftwareWorker Install $entry
		} catch {
			Set-UiInstallOutcome $entry $_.Exception.Message
			continue
		}
		$script:softwareList.Items[[string]$entry.Id].SubItems[3].Text = 'Installing'
		$script:softwareGuide.Text = 'Installing the selected Linux updates in agents.'
		$script:softwareNote.Text  = 'Installing {0} {1} ({2} of {3})...' -f $entry.Name, $entry.Latest, ($batch.Results.Count + 1), $batch.Total

		return
	}
	$script:softwareOutcome = $batch.Results -join [Environment]::NewLine
	$script:softwareBatch   = $null

	if ( $batch.Installed ) {
		Start-UiSoftwareCheck
	} else {
		$script:softwareSummary = 'Check for updates to try again.'

		foreach ( $item in $script:softwareList.Items ) {
			$item.CanCheck = $script:softwareOffersLive -and (Test-UiInstallableUpdate $item.Tag)
		}
		Set-UiSoftwareGuide
		Set-UiUpdateSelection
	}
}

function Start-UiSoftwareJob {
	param([ValidateSet('Check', 'Install')][string] $Action)

	if ( $script:softwareJob -or $script:softwareBatch ) { return }

	if ( $Action -eq 'Check' ) {
		if ( $script:softwareDeferredAction -eq 'Check' ) { return }
		$script:softwareDeferredAction = ''
		$script:softwareOutcome = ''
		Start-UiSoftwareCheck

		return
	}

	$entries = @(foreach ( $item in $script:softwareList.Items ) {
		if ( $item.Checked -and $item.CanCheck -and (Test-UiInstallableUpdate $item.Tag) ) {
			$item.Tag
		}
	})

	if ( -not $entries.Count ) { return }

	if ( -not (Confirm-UiSoftwareUpdates $entries) ) { return }

	$script:softwareBatch = @{
		Queue     = [Collections.Generic.Queue[object]]::new()
		Results   = [Collections.Generic.List[string]]::new()
		Installed = 0
		Total     = $entries.Count
	}
	$script:softwareOutcome = ''

	foreach ( $entry in $entries ) {
		$script:softwareBatch.Queue.Enqueue($entry)
		$item     = $script:softwareList.Items[[string]$entry.Id]
		$item.Tag = $null
		$item.SubItems[3].Text = 'Queued'
	}

	foreach ( $item in $script:softwareList.Items ) {
		$item.CanCheck = $false
		$item.Checked  = $false
	}
	Start-UiNextSoftwareInstall
	Update-UiSoftwareExitAction
}

function Update-UiSoftwareJob {

	$job = $script:softwareJob

	if ( -not $job ) {
		if ( $script:softwareDeferredAction -and -not $script:softwareBatch -and
			($script:softwareDeferredAction -eq 'Check' -or $script:softwareList.Visible) -and -not (Test-UiSoftwareGuestBusy) ) {
			$action = $script:softwareDeferredAction
			$script:softwareDeferredAction = ''
			if ( $action -eq 'Check' ) { Start-UiSoftwareCheck } else { Start-UiSoftwareInventory }
		}
		return
	}

	if ( -not $job.Process.HasExited -or -not $job.Output.IsCompleted -or -not $job.Error.IsCompleted ) {
		return
	}

	$failure           = ''
	$report            = $null
	$inventoryAccepted = $false

	try {
		$result    = $job.Output.GetAwaiter().GetResult()
		$errorText = $job.Error.GetAwaiter().GetResult()

		if ( $job.Process.ExitCode -ne 0 ) {
			if ( [string]::IsNullOrWhiteSpace($errorText) ) {
				throw "The update worker exited with code $($job.Process.ExitCode)."
			}
			throw $errorText.Trim()
		}
		$report = $result | ConvertFrom-Json -ErrorAction Stop

		if ( -not $report -or -not $report.PSObject.Properties['Message'] -or -not $report.PSObject.Properties['Rows'] -or $report.Rows -isnot [array] ) {
			throw 'The worker returned an incomplete report.'
		}

		if ( $job.Action -in 'Inventory', 'Check' ) {
			if ( -not $report.PSObject.Properties['Inventory'] -or $report.Inventory.Installed -isnot [array] -or
				-not $report.Inventory.PSObject.Properties['Message'] ) {
				throw 'The worker returned an incomplete software inventory.'
			}
			Sync-UiSoftwareInventory $report.Inventory
			$inventoryAccepted = $true
			if ( $report.Inventory.PSObject.Properties['GuestState'] -and $report.Inventory.GuestState -eq 'Busy' ) {
				$script:softwareDeferredAction = $job.Action
			}
		}

		if ( $job.Action -eq 'Check' ) {
			$live = $report.Inventory.GuestState -ceq 'Running'
			$cached = $report.Inventory.GuestState -in 'Stopped', 'Unavailable' -and $report.Inventory.GuestOwner -and
				$report.Inventory.PSObject.Properties['Cached'] -and $report.Inventory.Cached -is [bool] -and $report.Inventory.Cached

			if ( -not ($live -or $cached) -and $report.Rows.Count ) {
				throw 'Check for updates again to verify installed Linux software.'
			}
			$ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

			foreach ( $row in $report.Rows ) {
				foreach ( $field in @('Id', 'Name', 'Current', 'Latest', 'Status', 'Message') ) {
					if ( -not $row -or -not $row.PSObject.Properties[$field] ) {
						throw 'The worker returned an incomplete version entry.'
					}
				}

				if ( -not $ids.Add([string]$row.Id) ) {
					throw 'The worker returned a duplicate version entry.'
				}

				if ( $cached -and $row.Id -cnotin $report.Inventory.Installed ) {
					throw 'The package is missing from the last Linux inventory.'
				}

				if ( $row.Status -ceq 'Available' -and $row.Id -cin $script:softwareAgentIds -and -not (Test-UiInstallableUpdate $row) ) {
					throw 'The worker returned an incomplete release offer. Check for updates again.'
				}
			}

			foreach ( $row in $report.Rows ) {
				if ( $row.Id -cnotin $script:softwareAgentIds ) { continue }

				$item = $script:softwareList.Items[[string]$row.Id]

				if ( -not $item ) { continue }

				$item.Tag = $row
				$item.SubItems[0].Text = [string]$row.Name
				$item.SubItems[1].Text = [string]$row.Current
				$item.SubItems[2].Text = [string]$row.Latest
				$item.SubItems[3].Text = switch ( $row.Status ) {
					'Review' { 'Direct update unavailable' }
					'Available' {
						'Available (' + $row.AgeText + ' old)'
					}
					'Current' {
						if ( $row.PSObject.Properties['AgeText'] -and $row.AgeText ) {
							'Current (' + $row.AgeText + ' old)'
						} else {
							'Current'
						}
					}
					'Unavailable' { 'Check failed. Try again.' }
					default { [string]$row.Status }
				}
				$item.CanCheck = $live -and (Test-UiInstallableUpdate $row)
			}
			$script:softwareOffersLive = $live
			$script:softwareSummary    = [string]$report.Message
			Set-UiSoftwareGuide
			if ( $cached -or (-not $script:softwareInventoryMessage -and
				(-not $report.Rows.Count -or @($report.Rows | Where-Object Status -eq 'Unavailable').Count)) ) {
				$script:softwareGuide.Text = $script:softwareSummary
			}
		} elseif ( $job.Action -eq 'Inventory' ) {
			if ( $script:softwareInventoryMessage -or -not $script:softwareList.Items.Count -or
				@($script:softwareList.Items | Where-Object CanCheck).Count ) {
				Set-UiSoftwareGuide
			} elseif ( -not $script:softwareOffersLive -and @($script:softwareList.Items | Where-Object { $_.Tag -and $_.Tag.Status -ceq 'Available' }).Count ) {
				$script:softwareGuide.Text = 'Check for updates again to install a listed release.'
			} else {
				$script:softwareGuide.Text = 'Select a tool for update details.'
			}
		}
	} catch {
		$failure = $_.Exception.Message
	} finally {
		$job.Process.Dispose()
		$script:softwareJob = $null
	}

	if ( $job.Action -in 'GitOn', 'GitOff', 'GitStatus' ) {
		Complete-UiRestrictionWorker $job.Action $report $failure
		Set-UiUpdateSelection
		# Software may have opened while the shared worker was still occupied.
		Start-UiSoftwareInventory
	} elseif ( $job.Action -eq 'Install' ) {
		Set-UiInstallOutcome $job.Entry $failure
		Start-UiNextSoftwareInstall
	} else {
		if ( $script:statusRow -and $script:statusRow.ActionText -eq 'Checking software updates...' ) {
			Set-UiStatus ''
		}

		if ( $failure -and -not $inventoryAccepted ) {
			Set-UiSoftwareFailure $failure
		} elseif ( $failure ) {
			$script:softwareSummary = 'Version check failed. ' + $failure
			$script:softwareGuide.Text = $script:softwareSummary
		}
		Set-UiUpdateSelection
	}

	if ( $job['QueuedRestriction'] -cin 'GitOn', 'GitOff' ) {
		try {
			Start-UiSoftwareWorker $job.QueuedRestriction
			Set-UiStatus (Get-UiRestrictionProgress $job.QueuedRestriction) 'Busy'
		} catch {
			Set-UiStatus 'Git change failed.' 'Error'
			Show-UiError -Message $_.Exception.Message -Failure $_ -Operation 'Change Git restriction'
		}
	}
	if ( $script:exitAfterSoftware -and -not (Test-UiInstallInProgress) ) {
		Close-UiAfterSoftware
	} else {
		Update-UiSoftwareExitAction
	}
}

function New-UiSoftwarePage {

	$script:softwareJob              = $null
	$script:softwareBatch            = $null
	$script:softwareOutcome          = ''
	$script:softwareInventoryMessage = ''
	$script:softwareGuestOwner       = ''
	$script:softwareOffersLive       = $false
	$script:softwareDeferredAction   = ''
	$script:softwareCatalog          = [ordered]@{}
	$page                            = New-UiPage 'Software'
	$line                            = New-UiLine
	$script:checkUpdates             = New-UiButton 'Check for updates' 'CheckSoftwareUpdates'
	$script:installUpdate            = New-UiButton 'Install selected updates' 'InstallSoftwareUpdate'
	$script:installUpdate.Enabled    = $false
	$script:checkUpdates.Add_Click({ Start-UiSoftwareJob 'Check' })
	$script:installUpdate.Add_Click({ Start-UiSoftwareJob 'Install' })
	$line.Controls.AddRange(@($script:checkUpdates, $script:installUpdate))
	Add-UiLine $page $line
	$script:softwareGuide              = New-UiLabel 'Select a tool for update details.'
	$script:softwareGuide.AutoSize     = $false
	$script:softwareGuide.AutoEllipsis = $true
	$script:softwareGuide.Anchor       = 'Left,Right'
	$script:softwareGuide.Height       = $script:softwareGuide.PreferredHeight
	$script:softwareGuide.Add_FontChanged({ param($sender, $eventArgs) $sender.Height = $sender.PreferredHeight })
	Add-UiLine $page $script:softwareGuide
	$list                = New-Object AgentsWSL.ThemeListView
	$script:softwareList = $list
	$list.Dock           = 'Fill'
	$list.AccessibleName = 'Software versions and update options'
	$list.View           = 'Details'
	$list.FullRowSelect  = $true
	$list.HideSelection  = $false
	$list.MultiSelect    = $false
	$list.CheckBoxes     = $true

	foreach ( $heading in 'Software', 'Managed version', 'Latest version', 'Update status', 'Location' ) {
		[void]$list.Columns.Add($heading)
	}
	$script:softwareAgentIds = @('codex', 'grok', 'agy', 'grok-build', 'antigravity')
	$entries                 = @($script:config.Software | Sort-Object @{ Expression = { $script:softwareAgentIds -notcontains $_.Name } }, @{ Expression = { $_.Name } })
	$lock                    = Import-PowerShellDataFile -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'config\AgentsWSL.Software.lock.psd1')
	$artifacts               = @{}

	foreach ( $artifact in $lock.Artifacts ) {
		$artifacts[$artifact.Id] = $artifact.Url
	}

	foreach ( $entry in $entries ) {
		$item      = [AgentsWSL.SoftwareListItem]::new([string]$entry.Name)
		$item.Name = [string]$entry.Name
		[void]$item.SubItems.Add([string]$entry.Version)
		[void]$item.SubItems.Add('')
		$status = if ( $item.Name -in $script:softwareAgentIds ) { 'Not checked' } else { 'AgentSubSystem setup' }
		[void]$item.SubItems.Add($status)
		[void]$item.SubItems.Add([string]$entry.Path)

		$package = if ( $entry['Package'] ) { $entry.Package } else { $item.Name }
		$item.PackageSource = if ( $lock.Apt.ContainsKey($package) ) {
			"Setup source: Ubuntu package $package ($($lock.Apt[$package])) from snapshot $($lock.Snapshot)."
		} elseif ( $artifacts.ContainsKey($item.Name) ) {
			'Setup source: ' + $artifacts[$item.Name]
		} elseif ( $item.Name -eq 'powershell-command' ) {
			'Setup creates this command as a link to /usr/bin/pwsh.'
		} else {
			'Setup source unknown.'
		}

		if ( $item.Name -notin $script:softwareAgentIds ) {
			$item.UpdateInstructions = 'To update this pinned dependency, run Setup.cmd from an AgentSubSystem release that includes the new version.'
		}
		$script:softwareCatalog.Add($item.Name, $item)
	}
	$external = [ordered]@{
		'Claude Code'              = 'In the Linux shell, run claude update.'
		'Antigravity (Windows)'    = 'Use the Windows Antigravity updater. The SSH connection also needs a compatible Linux server.'
		'Grok Build (Windows)'     = 'Use the Windows Grok Build updater.'
		'VS Code (Windows)'        = 'Use Check for Updates in the Windows VS Code app or the package manager used to install it.'
		'Codex desktop (Windows)'  = 'Update the Windows Codex app through its installer or the Microsoft Store Library.'
		'Claude desktop (Windows)' = 'Use the Windows Claude desktop updater.'
	}

	foreach ( $name in $external.Keys ) {
		$item                    = [AgentsWSL.SoftwareListItem]::new($name)
		$item.Name               = $name
		$item.UpdateInstructions = $external[$name]
		$item.PackageSource      = 'Installed separately. Original package source unknown.'
		[void]$item.SubItems.Add('')
		[void]$item.SubItems.Add('')

		if ( $name -eq 'Claude Code' ) {
			[void]$item.SubItems.Add('claude update')
			[void]$item.SubItems.Add('Linux')
		} else {
			[void]$item.SubItems.Add('Windows app updater')
			[void]$item.SubItems.Add('Windows')
		}
		$script:softwareCatalog.Add($item.Name, $item)
	}
	$list.Add_ItemCheck({
		param($sender, $change)
		Set-UiUpdateSelection -Change $change
	})
	$list.Add_SelectedIndexChanged({ Set-UiUpdateSelection })
	Add-UiLine $page $list -Fill
	$script:softwareSummary = 'Check for updates to compare the managed versions with publisher releases.'
	# Keep a three-line viewport for selection details, progress and batch
	# results. Longer messages remain readable and copyable inside this field.
	$script:softwareNote            = [Windows.Forms.TextBox]::new()
	$script:softwareNote.Multiline  = $script:softwareNote.ReadOnly = $true
	$script:softwareNote.AutoSize   = $false
	$script:softwareNote.ScrollBars = 'Vertical'
	$script:softwareNote.Text       = $script:softwareSummary
	$script:softwareNote.Anchor     = 'Left,Right'
	$script:softwareNote.Height     = $script:softwareNote.PreferredHeight + 2 * $script:softwareNote.Font.Height
	$script:softwareNote.Add_FontChanged({
		param($sender, $eventArgs)
		$sender.Height = $sender.PreferredHeight + 2 * $sender.Font.Height
	})
	$script:softwareNote.AccessibleName = 'Software update details'
	Add-UiLine $page $script:softwareNote
	$script:softwareSizing        = $false
	$script:softwareFitPending    = $false
	$script:softwareColumnMetrics = $null
	$script:softwareManualWidths  = @{}
	$list.Add_ColumnWidthChanging({
		param($sender, $eventArgs)
		if ( -not $script:softwareSizing -and $eventArgs.NewWidth -gt 0 ) {
			$scale = [Math]::Max(96, $script:form.MonitorDpi) / 96.0
			$script:softwareManualWidths[[int]$eventArgs.ColumnIndex] = $eventArgs.NewWidth / $scale
		}
	})
	$list.Add_ColumnWidthChanged({ Request-UiSoftwareColumnFit })
	$list.Add_ClientSizeChanged({ Request-UiSoftwareColumnFit })
	$list.Add_VisibleChanged({ Update-UiSoftwareColumns -Measure; Start-UiSoftwareInventory })
	$list.Add_FontChanged({ Update-UiSoftwareColumns -Measure })
	$script:form.Add_MonitorMetricsChanged({ Update-UiSoftwareColumns -Measure })
}
