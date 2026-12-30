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

function Set-UiUpdateDialogSize ( $Dialog, [Drawing.Rectangle] $WorkingArea ) {

	$layout   = $Dialog.Controls['UpdateLayout']
	$body     = $layout.Controls['UpdateViewport'].Controls['UpdateContent']
	$footer   = $Dialog.CancelButton.Parent
	$frame    = $Dialog.Size - $Dialog.ClientSize
	$outer    = $layout.Padding.Horizontal + $frame.Width
	$minWidth = [Math]::Min( $WorkingArea.Width, $footer.PreferredSize.Width + $outer )
	$width    = [Math]::Min( $WorkingArea.Width, [Math]::Max( $minWidth, $Dialog.Width ) )
	$space    = [Drawing.Size]::new( [Math]::Max( 1, $width - $outer ), 0 )

	$fixed = $frame.Height + $layout.Padding.Vertical + $footer.GetPreferredSize( $space ).Height + $footer.Margin.Vertical
	$Dialog.MinimumSize = [Drawing.Size]::new( $minWidth, [Math]::Min( $WorkingArea.Height, $fixed + 3 * $Dialog.Font.Height ) )
	$height = [Math]::Min( $WorkingArea.Height, $fixed + $body.GetPreferredSize( $space ).Height )
	$Dialog.Size = [Drawing.Size]::new( $width, $height )
	$Dialog.Left = [Math]::Max( $WorkingArea.Left, [Math]::Min( $Dialog.Left, $WorkingArea.Right - $Dialog.Width ) )
	$Dialog.Top  = [Math]::Max( $WorkingArea.Top, [Math]::Min( $Dialog.Top, $WorkingArea.Bottom - $Dialog.Height ) )
}

function Confirm-UiSoftwareUpdates ($Entries, [switch]$FirstInstall) {

	$choices        = @($Entries | ForEach-Object { '{0} {1} ({2} old)' -f $_.Name, $_.Latest, $_.AgeText }) -join [Environment]::NewLine
	$recent         = @($Entries | Where-Object IsRecent).Count -gt 0
	$publisherTrust = @($Entries | Where-Object { $_.PSObject.Properties['IsPublisherTrustRequired'] -and $_.IsPublisherTrustRequired })

	if ( -not $recent -and -not $publisherTrust.Count ) {
		if ( $FirstInstall ) {
			return Confirm-UiAction ("Install $choices in agents?") 'Install OpenCode'
		}
		return Confirm-UiAction ("Install the following updates in the agents distro?" + [Environment]::NewLine + [Environment]::NewLine + $choices) 'Install software updates'
	}

	$dialog                    = New-Object AgentsWSL.MonitorAwareForm
	$script:recentUpdateDialog = $dialog

	try {
		$title = if ( $FirstInstall ) { 'Install OpenCode?' } elseif ( $publisherTrust.Count ) { 'Trust publisher downloads?' } else { 'Install recent updates?' }
		Initialize-UiHomeDialog $dialog $title
		$dialog.Name         = 'RecentSoftwareUpdate'
		$dialog.ClientSize   = [Drawing.Size]::new( 490, 250 )
		$layout              = New-UiHomeDialogLayout
		$layout.Name         = 'UpdateLayout'
		$viewport            = [Windows.Forms.Panel]::new()
		$viewport.Name       = 'UpdateViewport'
		$viewport.Dock       = 'Fill'
		$viewport.AutoScroll = $true
		$viewport.Margin     = [Windows.Forms.Padding]::Empty
		Add-UiLine $layout $viewport -Fill
		$body              = [Windows.Forms.TableLayoutPanel]::new()
		$body.Name         = 'UpdateContent'
		$body.Dock         = 'Top'
		$body.ColumnCount  = 1
		$body.AutoSize     = $true
		$body.AutoSizeMode = 'GrowAndShrink'
		[void] $body.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
		$viewport.Controls.Add( $body )
		$paragraphs = @('Install in the agents distro?', $choices)

		if ( $recent ) {
			$paragraphs += 'We recommend waiting 72 hours after publication. You can still install now.'
		}

		if ( $publisherTrust.Count ) {
			$names = @($publisherTrust | ForEach-Object Name) -join ', '
			$paragraphs += "For $names, the publisher provides an HTTPS download without a SHA-256 or SHA-512 checksum. Choose Trust and install to accept the exact files listed below."
		}
		$message                      = $paragraphs -join ([Environment]::NewLine + [Environment]::NewLine)
		$dialog.AccessibleDescription = $message
		$label                        = New-UiLabel $message
		$label.Dock                   = 'Top'
		$label.Margin                 = [Windows.Forms.Padding]::Empty
		Add-UiLine $body $label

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
			$details.Dock           = 'Top'
			$details.Margin         = [Windows.Forms.Padding]::new( 0, 12, 0, 0 )
			$details.Text           = $files -join ([Environment]::NewLine + [Environment]::NewLine)
			Add-UiLine $body ( [AgentsWSL.TextEditorFrame]::new( $details, 5 ) )
		}
		$actions               = New-UiHomeDialogActions
		$actions.WrapContents  = $true
		$cancel                = New-UiButton '&Cancel' 'CancelRecentSoftware'
		$cancel.DialogResult   = 'Cancel'
		$confirmText           = if ( $publisherTrust.Count ) { '&Trust and install' } else { '&Install anyway' }
		$install               = New-UiButton $confirmText 'ConfirmRecentSoftware'
		$install.DialogResult  = 'OK'
		Set-UiHomeDialogActionStyle $cancel -Trailing
		Set-UiHomeDialogActionStyle $install
		$install.TabIndex = 0
		$cancel.TabIndex  = 1
		$actions.Controls.AddRange( @($cancel, $install) )
		Add-UiLine $layout $actions
		$dialog.Controls.Add($layout)
		$dialog.AcceptButton  = $dialog.CancelButton = $cancel
		$dialog.ActiveControl = $cancel
		$fit = {
			param( $sender, $eventArgs )
			Set-UiUpdateDialogSize $sender ([Windows.Forms.Screen]::GetWorkingArea( $sender ))
		}
		$dialog.Add_Load( $fit )
		$dialog.Add_MonitorMetricsChanged( $fit )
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

	if ( $item -and $item.Name -ceq 'lighthouse' ) {
		$detail += ' Lighthouse findings are suggestions. Review them in the context of your site.'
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

function Format-UiDownloadSize ([long]$Bytes) {

	$units = 'B', 'KiB', 'MiB', 'GiB'
	$value = [double]$Bytes
	$unit  = 0

	while ( $value -ge 999.5 -and $unit -lt $units.Count - 1 ) {
		$value /= 1024
		$unit++
	}
	$format = if ( $value -lt 10 ) { '0.##' } elseif ( $value -lt 100 ) { '0.#' } else { '0' }

	return $value.ToString($format, [Globalization.CultureInfo]::CurrentCulture) + ' ' + $units[$unit]
}

function Set-UiDownloadProgress ($Job, [string]$Line) {

	if ( $Line -cnotmatch '\Adownload ([0-9]{1,10}) ([0-9]{1,10})\z' ) { return }
	$received = [long]$Matches[1]
	$total    = [long]$Matches[2]

	if ( $received -gt 2GB -or $total -gt 2GB -or ($total -and $received -gt $total) ) { return }
	$item = $script:softwareList.Items[[string]$Job.Entry.Id]
	if ( -not $item -and $Job['Action'] -ne 'OpenCodeInstall' ) { return }

	$text   = Format-UiDownloadSize $received
	$status = 'Downloading'

	if ( $total ) {
		$text += ' of ' + (Format-UiDownloadSize $total)
		$percent = [Math]::Floor(100.0 * $received / $total)
		$status = if ( $received -eq $total ) { 'Downloaded (100%)' } else { "Downloading ($percent%)" }
	}
	$text += ' downloaded'

	if ( $item -and $item.SubItems[3].Text -cne $status ) { $item.SubItems[3].Text = $status }
	if ( $Job['DownloadStatus'] -cne $text ) {
		$Job.DownloadStatus = $text
		$script:statusRow.SetDownloadProgress($text)
	}
}

function Start-UiSoftwareProcess {
	param([string] $Arguments, [switch]$StreamProgress, [string]$InstructionLine)

	$start                        = New-Object Diagnostics.ProcessStartInfo
	$start.FileName               = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
	$start.Arguments              = $Arguments
	$start.WorkingDirectory       = Split-Path -Parent $PSScriptRoot
	$start.UseShellExecute        = $false
	$start.CreateNoWindow         = $true
	$start.RedirectStandardOutput = $start.RedirectStandardError = $true
	$start.RedirectStandardInput  = $PSBoundParameters.ContainsKey('InstructionLine')
	$start.StandardOutputEncoding = $start.StandardErrorEncoding = New-Object Text.UTF8Encoding $false
	$process = if ( $start.RedirectStandardInput ) {
		Start-AgentsPipeProcess $start
	} else {
		[Diagnostics.Process]::Start($start)
	}

	if ( $StreamProgress ) {
		return @{ Process = $process; Reader = [AgentsWSL.TelemetryReader]::new($process)
			Report = ''; Error = $process.StandardError.ReadToEndAsync() }
	}

	$job = @{ Process = $process; Output = $process.StandardOutput.ReadToEndAsync(); Error = $process.StandardError.ReadToEndAsync() }
	if ( $start.RedirectStandardInput ) {
		# A long note can exceed the pipe capacity before the worker finishes loading.
		$job.InputWrite = $process.StandardInput.WriteLineAsync($InstructionLine)
	}
	return $job
}

function Start-UiSoftwareWorker {
	param([string]$Action, $Entry, [switch]$Background)

	$arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action {1}' -f (Join-Path $PSScriptRoot 'AgentsWSL.UpdateWorker.ps1'), $Action

	if ( $Action -in 'Install', 'OpenCodeInstall' ) {
		$arguments += ' -Id ' + $Entry.Id + ' -Version ' + $Entry.Latest + ' -ExpectedRelease ' + $Entry.ReleaseToken

		if ( $Entry.IsRecent ) {
			$arguments += ' -AllowRecent'
		}

		if ( $Entry.PSObject.Properties['IsPublisherTrustRequired'] -and $Entry.IsPublisherTrustRequired ) {
			$arguments += ' -AllowPublisherTrust'
		}
	} elseif ( $Action -in 'AllowCodexReads', 'BlockCodexReads' ) {
		$arguments += ' -Id ' + ([guid]$Entry).ToString('D')
	} elseif ( $Action -in 'Inventory', 'Check' -and (Test-UiSoftwareGuestBusy) ) {
		$arguments += ' -SkipGuest'
	}

	if ( $Background ) {
		$arguments += ' -Background'
	}
	$inputOptions = @{}
	if ( $Action -eq 'Instructions' ) {
		$inputOptions.InstructionLine = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$Entry))
	}
	$job                          = Start-UiSoftwareProcess $arguments @inputOptions -StreamProgress:($Action -in 'Install', 'OpenCodeInstall' -or $Background)
	$job.Action                   = $Action
	$job.Entry                    = $Entry
	$job.Background               = $Background.IsPresent
	$script:softwareJob           = $job
	$script:checkUpdates.Enabled  = $false
	$script:installUpdate.Enabled = $false
}

function Test-UiSoftwareGuestBusy {

	return ($script:wslShutdownJob -or $script:mountBusy -or $script:mountProcess -or
		(Get-Variable serviceJob -Scope Script -ValueOnly -ErrorAction SilentlyContinue) -or (Test-UiExternalWorker) -or $script:workspacePowerJob)
}

function Test-UiBackgroundPublisherCheck {
	$job = $script:softwareJob
	return ($job -and $job['Background'] -and $job['PublishersOnly'] -and -not $job['QueuedRestriction'])
}

function Stop-UiBackgroundPublisherCheck {
	if ( -not (Test-UiBackgroundPublisherCheck) ) { return }
	$job = $script:softwareJob

	try {
		if ( -not $job.Process.HasExited ) { $job.Process.Kill() }
	} catch [InvalidOperationException] {
		# The worker exited between HasExited and Kill.
	} finally {
		$job.Process.Dispose()
		$script:softwareJob = $null
	}
	$script:softwareNextCheckUtc = [datetime]::MinValue
	Set-UiUpdateSelection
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

function Get-UiSoftwarePublication ($Row) {

	if ( -not $Row.PSObject.Properties['PublishedUtc'] -or -not $Row.PublishedUtc ) { return }
	if ( $Row.PublishedUtc -is [datetime] ) { return [datetimeoffset]$Row.PublishedUtc }

	$published = [datetimeoffset]::MinValue
	if ( [datetimeoffset]::TryParse([string]$Row.PublishedUtc, [cultureinfo]::InvariantCulture,
		[Globalization.DateTimeStyles]::AssumeUniversal, [ref]$published) ) {
		return $published
	}
}

function Sort-UiSoftwareList {

	$list = $script:softwareList

	foreach ( $item in $list.Items ) {
		# Cached offers still have an update even while installation is disabled.
		# Put undated offers after dated ones, ahead of the alphabetical list.
		$item.AvailableSince = if ( $item.Tag -and $item.Tag.Status -ceq 'Available' ) {
			$published = Get-UiSoftwarePublication $item.Tag
			if ( $published ) { $published } else { [datetimeoffset]::MaxValue }
		}
	}

	# Native sorting moves the rows with their selection and checkbox state.
	if ( $list.ListViewItemSorter ) {
		$list.Sort()
	} else {
		$list.ListViewItemSorter = [AgentsWSL.SoftwareListComparer]::new()
	}
}

function Update-UiSoftwareAges ( [datetime] $Now = [datetime]::UtcNow ) {

	foreach ( $item in $script:softwareList.Items ) {
		$row = $item.Tag
		if ( -not $row -or $row.Status -cnotin 'Available', 'Current' -or
			-not $row.PSObject.Properties['AgeText'] -or -not $row.PSObject.Properties['IsRecent'] ) { continue }

		$published = Get-UiSoftwarePublication $row
		if ( -not $published ) { continue }
		$age = $Now - $published.UtcDateTime
		if ( $age -lt [timespan]::Zero ) { continue }
		$label = Get-AgentsReleaseAgeText $age

		if ( $label -cne $row.AgeText ) {
			$row.AgeText = $label
			$item.SubItems[3].Text = "$($row.Status) ($label old)"
		}
		if ( $row.IsRecent -and $age.TotalHours -ge 72 ) {
			$row.IsRecent = $false
			$row.Message = $row.Message.Replace(' We recommend waiting 72 hours after publication. You can install earlier.', '')
		}
	}
	$script:softwareNextAgeUtc = $Now.AddMinutes(1)
}

function Update-UiScheduledSoftwareCheck ( [datetime] $Now = [datetime]::UtcNow ) {

	# A fresh session checks on its first timer tick, including tray-only startup.
	$online = $script:vmObserved -eq 'Online'

	if ( $script:softwareCheckAwaitingInventory -and $online -and -not $script:softwareCheckWasOnline ) {
		$script:softwareNextCheckUtc = [datetime]::MinValue
	}
	$script:softwareCheckWasOnline = $online
	if ( $script:softwareList.Visible -and $Now -ge $script:softwareNextAgeUtc ) {
		Update-UiSoftwareAges $Now
	}

	if ( $Now -lt $script:softwareNextCheckUtc -or $script:quitting -or $script:exitAfterSoftware -or
		$script:softwareJob -or $script:softwareBatch -or $script:softwareConfirming -or $script:softwareDeferredAction -or
		(Test-UiSoftwareGuestBusy) ) {
		return
	}
	$script:softwareOutcome = ''
	Start-UiSoftwareCheck -Background -Now $Now
}

function Start-UiSoftwareCheck {
	param([switch]$Background, [datetime]$Now = [datetime]::UtcNow)

	# Manual checks and the post-install check also refresh the session cache.
	$script:softwareNextCheckUtc = $Now.AddHours(24)
	$script:softwareCheckAwaitingInventory = $false
	$selected = @{}

	if ( $Background ) {
		foreach ( $item in $script:softwareList.Items ) {
			if ( $item.Checked -and $item.CanCheck ) { $selected[$item.Name] = $item.Tag.ReleaseToken }
		}
	}
	Reset-UiSoftwareOffers -KeepResults
	try {
		Start-UiSoftwareWorker Check -Background:$Background
		if ( $selected.Count ) {
			$script:softwareJob.SelectedOffers = $selected
			$script:softwareJob.SelectedOwner  = $script:softwareGuestOwner
		}

		if ( (-not $Background -and -not $script:softwareOutcome) -or ($script:softwareList.Visible -and -not $script:actionText) ) {
			Set-UiStatus 'Checking software updates...' 'Busy'
		}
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
	$updating  = $false
	$partial   = $Inventory.PSObject.Properties['GuestState'] -and $Inventory.GuestState -ne 'Running'
	$owner     = if ( $Inventory.PSObject.Properties['GuestOwner'] ) { [string]$Inventory.GuestOwner }
	$sameOwner = $owner -and $script:softwareGuestOwner -ceq $owner

	if ( -not $partial -and $script:softwareCheckAwaitingInventory ) {
		# Revalidate offline offers and any unconfirmed installation once the guest returns.
		$script:softwareNextCheckUtc = [datetime]::MinValue
		$script:softwareCheckAwaitingInventory = $false
	}

	if ( $script:softwareGuestOwner -and -not $sameOwner ) {
		Reset-UiSoftwareOffers
		if ( $owner -and (-not $script:softwareJob -or $script:softwareJob.Action -ne 'Check') ) {
			$script:softwareNextCheckUtc = [datetime]::MinValue
		}
		$script:softwareSummary = 'Check for updates to compare the managed versions with publisher releases.'
		$script:softwareOutcome = ''

		foreach ( $entry in $script:config.Software ) {
			$script:softwareCatalog[$entry.Name].SubItems[1].Text = [string]$entry.Version
		}
	} elseif ( $partial ) {
		if ( $script:softwareOffersLive -and $sameOwner -and @($list.Items | Where-Object CanCheck).Count ) {
			$script:softwareCheckAwaitingInventory = $true
		}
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

			if ( $present -and $item.ListView -eq $list ) { continue }
			if ( -not $present -and -not $item.ListView ) { continue }

			if ( -not $updating ) {
				$list.BeginUpdate()
				$updating = $true
			}

			if ( $present ) {
				[void]$list.Items.Add($item)
			} else {
				$item.Remove()

				if ( $item.Name -in $script:softwareAgentIds ) {
					$item.Checked = $item.CanCheck = $false
					$item.Tag     = $null
					$item.Text    = Get-AgentsSoftwareName $item.Name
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
	if ( $updating -or -not $sameOwner ) { Sort-UiSoftwareList }
	$script:softwareInventoryMessage = [string]$Inventory.Message

	if ( $partial -and @($list.Items | Where-Object { -not $_.Name.EndsWith(' (Windows)') }).Count ) {
		$script:softwareInventoryMessage = 'Showing last detected Linux software. ' + $script:softwareInventoryMessage
	}
}

function Set-UiSoftwareFailure ([string]$Failure) {

	Reset-UiSoftwareOffers -KeepResults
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
	Sort-UiSoftwareList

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

	Update-UiSoftwareAges
	$entries = @(foreach ( $item in $script:softwareList.Items ) {
		if ( $item.Checked -and $item.CanCheck -and (Test-UiInstallableUpdate $item.Tag) ) {
			$item.Tag
		}
	})

	if ( -not $entries.Count ) { return }

	# Check Lighthouse against the selected Node.js version if both are queued.
	if ( $entries.Id -ccontains 'node' -and $entries.Id -ccontains 'lighthouse' ) {
		$entries = @($entries | Where-Object Id -ceq 'node') + @($entries | Where-Object Id -cne 'node')
	}

	$script:softwareConfirming = $true

	try {
		if ( -not (Confirm-UiSoftwareUpdates $entries) ) { return }
	} finally {
		$script:softwareConfirming = $false
	}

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

function Start-UiOpenCodeInstall {
	if ( $script:softwareJob -or $script:softwareBatch -or $script:softwareConfirming -or (Test-UiSoftwareGuestBusy) ) {
		throw 'Wait for the current operation to finish, then choose Install again.'
	}
	Start-UiSoftwareWorker OpenCodeCheck
	Set-UiStatus 'Checking OpenCode...' 'Busy'
	Refresh-UiHomeApps
	Update-UiSoftwareExitAction
}

function Complete-UiOpenCodeInstall ($Job, $Report, [string]$Failure) {
	if ( $Job['DownloadStatus'] ) { $script:statusRow.SetDownloadProgress('') }

	try {
		if ( $Failure ) { throw $Failure }

		if ( $Job.Action -eq 'OpenCodeCheck' ) {
			Set-UiStatus ''
			if ( $script:exitAfterSoftware -or $script:quitting ) { return }
			if ( $Report.Rows.Count -ne 1 -or $Report.Rows[0].Id -cne 'opencode' ) {
				throw 'The OpenCode release check returned an unexpected result.'
			}
			$entry = $Report.Rows[0]
			if ( -not (Test-UiInstallableUpdate $entry) ) {
				throw "Could not verify the OpenCode release. $($entry.Message)"
			}

			$script:softwareConfirming = $true
			try {
				if ( -not (Confirm-UiSoftwareUpdates @($entry) -FirstInstall) ) { return }
			} finally {
				$script:softwareConfirming = $false
			}
			if ( $script:softwareJob -or $script:softwareBatch -or $Job['QueuedRestriction'] -or (Test-UiSoftwareGuestBusy) ) {
				throw 'Wait for the current operation to finish, then choose Install again.'
			}
			Start-UiSoftwareWorker OpenCodeInstall $entry
			Set-UiStatus 'Installing OpenCode...' 'Busy'
		} else {
			Set-UiStatus 'OpenCode installed.'
			$script:softwareNextCheckUtc = [datetime]::MinValue
			Stop-UiAppProbe
			Start-UiAppCheck
		}
	} catch {
		Set-UiStatus 'OpenCode installation failed.' 'Error'
		Show-UiError $_.Exception.Message -Failure $_ -Operation 'Install OpenCode'
	} finally {
		Refresh-UiHomeApps
		Set-UiUpdateSelection
	}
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

	if ( $job['Reader'] ) {
		# Capture EOF first so a final report arriving during Drain is read on this or the next tick.
		$ready    = $job.Reader.Closed
		$progress = ''

		foreach ( $line in $job.Reader.Drain() ) {
			if ( $job['Background'] -and $line.Text -ceq 'publishers-only' ) {
				$job.PublishersOnly = $true
			} elseif ( $line.Text.StartsWith('download ', [StringComparison]::Ordinal) ) {
				$progress = $line.Text
			} else {
				$job.Report = $line.Text
			}
		}

		if ( $progress ) { Set-UiDownloadProgress $job $progress }
		if ( $script:exitAfterSoftware -and (Test-UiBackgroundPublisherCheck) ) {
			Close-UiAfterSoftware
			return
		}
	} else {
		$ready = $job.Output.IsCompleted
	}

	if ( -not $ready -or -not $job.Process.HasExited -or -not $job.Error.IsCompleted ) {
		return
	}

	$failure           = ''
	$report            = $null
	$inventoryAccepted = $false

	try {
		$result    = if ( $job['Reader'] ) { $job.Report } else { $job.Output.GetAwaiter().GetResult() }
		$errorText = $job.Error.GetAwaiter().GetResult()

		if ( $job.Process.ExitCode -ne 0 ) {
			if ( [string]::IsNullOrWhiteSpace($errorText) ) {
				throw "The update worker exited with code $($job.Process.ExitCode)."
			}
			throw $errorText.Trim()
		}
		if ( $job['InputWrite'] ) { $job.InputWrite.GetAwaiter().GetResult() }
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
				if ( $job['Background'] ) {
					# The guest became busy after dispatch. Retry once it is idle, still without waking it.
					$script:softwareNextCheckUtc = [datetime]::UtcNow.AddSeconds(15)
				} else {
					$script:softwareDeferredAction = $job.Action
				}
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

			if ( $live -or $cached ) {
				Reset-UiSoftwareOffers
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
				if ( $item.CanCheck -and $job['SelectedOffers'] -and $job.SelectedOwner -ceq $script:softwareGuestOwner -and
					$job.SelectedOffers[$row.Id] -ceq $row.ReleaseToken ) {
					$item.Checked = $true
				}
			}
			Sort-UiSoftwareList
			$script:softwareOffersLive = $live
			$script:softwareCheckAwaitingInventory = ($report.Inventory.GuestState -eq 'Stopped' -and -not $cached) -or
				($cached -and @($report.Rows | Where-Object { $_.Status -in 'Available', 'Check installation' }).Count -gt 0)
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
				$script:softwareGuide.Text = if ( $script:softwareNextCheckUtc -eq [datetime]::MinValue ) {
					'Verifying available updates...'
				} else {
					'Check for updates again to install a listed release.'
				}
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

	if ( $job.Action -in 'GitOn', 'GitOff', 'GitStatus', 'Instructions', 'AllowCodexReads', 'BlockCodexReads' ) {
		Complete-UiRestrictionWorker $job.Action $report $failure $job.Entry
		Set-UiUpdateSelection
		# Software may have opened while the shared worker was still occupied.
		Start-UiSoftwareInventory
	} elseif ( $job.Action -in 'OpenCodeCheck', 'OpenCodeInstall' ) {
		Complete-UiOpenCodeInstall $job $report $failure
	} elseif ( $job.Action -eq 'Install' ) {
		if ( $job['DownloadStatus'] ) {
			$script:statusRow.SetDownloadProgress('')
		}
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

	$script:softwareNextCheckUtc           = [datetime]::MinValue
	$script:softwareNextAgeUtc             = [datetime]::MinValue
	$script:softwareCheckAwaitingInventory = $false
	$script:softwareCheckWasOnline         = $false
	$script:softwareConfirming             = $false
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
	$script:softwareAgentIds = @('codex', 'grok', 'agy', 'grok-build', 'antigravity', 'node', 'bun', 'lighthouse', 'opencode')
	$lock                    = Import-PowerShellDataFile -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'config\AgentsWSL.Software.lock.psd1')
	$artifacts               = @{}

	foreach ( $artifact in $lock.Artifacts ) {
		$artifacts[$artifact.Id] = $artifact.Url
	}

	# Home installs OpenCode on demand. It is not a mandatory setup dependency.
	$entries = @($script:config.Software) + @(@{ Name = 'opencode'; Version = ''; Path = '/usr/local/bin/opencode' })
	foreach ( $entry in $entries ) {
		$item      = [AgentsWSL.SoftwareListItem]::new([string]$entry.Name)
		$item.Name = [string]$entry.Name

		if ( $item.Name -cin $script:softwareAgentIds ) {
			$item.Text = Get-AgentsSoftwareName $item.Name
		}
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
		} elseif ( $item.Name -ceq 'opencode' ) {
			'Install source: npm @opencode/cli (Linux x64 baseline).'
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
		'OpenCode (external)'      = 'Update OpenCode with the original Linux installer. Upgrading from 1.x may migrate your session data.'
		'Antigravity (Windows)'    = 'Use the Windows Antigravity updater. The SSH connection also needs a compatible Linux server.'
		'Grok Build (Windows)'     = 'Use the Windows Grok Build updater.'
		'VS Code (Windows)'        = 'Use Check for Updates in the Windows VS Code app or the package manager used to install it.'
		'T3 Code (Windows)'        = 'Use the T3 Code updater in Windows.'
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
		} elseif ( $name -ceq 'OpenCode (external)' ) {
			[void]$item.SubItems.Add('External installer')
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
	$script:softwareNote.Dock       = 'Top'
	$script:softwareNote.AccessibleName = 'Software update details'
	Add-UiLine $page ( [AgentsWSL.TextEditorFrame]::new( $script:softwareNote, 3 ) )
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
