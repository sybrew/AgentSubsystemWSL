# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

$script:restrictionsDialog      = $null
$script:gitRestrictionObserved  = $null
$script:gitRestrictionUncertain = $false

function Set-UiObservedGitRestriction ($Owner, $Value) {

	$id = [guid]::Empty

	if ( $Value -is [bool] -and [guid]::TryParse([string]$Owner, [ref]$id) -and $id -ne [guid]::Empty ) {
		$script:gitRestrictionObserved = @{ Owner = $id; Value = $Value }

		if ( $script:restrictionsDialog ) {
			$state = $script:restrictionsDialog.Tag

			if ( $state.NeedsRead -and $state.Owner -eq $id ) {
				$state.Value = $Value
				$state.NeedsRead = $false
				$state.Message = ''
			}
		}
	}
}

function Initialize-UiRestrictionState ($State) {

	$saved = $script:config['RestrictGitCommands']

	if ( $saved -is [bool] -and -not $script:gitRestrictionUncertain ) {
		$State.Value = $saved
	} else {
		try {
			$State.Owner = [guid](Get-AgentsOwner $script:config).Id

			if ( $script:gitRestrictionObserved -and $script:gitRestrictionObserved.Owner -eq $State.Owner ) {
				$State.Value = $script:gitRestrictionObserved.Value
			} elseif ( -not $script:gitRestrictionUncertain ) {
				$State.Value = Get-AgentsCachedGitRestriction $State.Owner $script:configPath
			}
		} catch {
			# Let the worker report an ownership or configuration problem for an unknown state.
		}
	}
	$State.NeedsRead = $State.Value -isnot [bool]

	if ( -not $State.NeedsRead -and $script:vmObserved -eq 'Offline' ) {
		$State.Message = 'Changing this setting starts agents.'
	}
}

function Get-UiRestrictionProgress ([string]$Action) {

	if ( $Action -eq 'GitOff' ) { return 'Restoring Git commands...' }
	return 'Restricting Git commands...'
}

function New-UiRestrictionRow {
	param( [string] $Name, [string] $Title, [string] $Description, [string] $Help )

	$row                = [Windows.Forms.TableLayoutPanel]::new()
	$row.Name           = $Name + 'Row'
	$row.AccessibleName = $Title
	$row.Dock           = 'Top'
	$row.AutoSize       = $true
	$row.AutoSizeMode   = 'GrowAndShrink'
	$row.ColumnCount    = 1
	$row.Margin         = [Windows.Forms.Padding]::new( 0, 0, 0, 12 )
	[void] $row.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
	$box                       = [AgentsWSL.ThemeCheckBox]::new()
	$box.Name                  = $Name
	$box.Text                  = $Title
	$box.AccessibleName        = $Title
	$box.AccessibleDescription = if ( $Help ) { $Help } else { $Description }
	$box.AutoSize              = $true
	$box.AutoCheck             = $false
	$box.CheckState            = 'Indeterminate'
	$box.Enabled               = $false
	$box.Margin                = [Windows.Forms.Padding]::Empty
	Add-UiLine $row $box
	$commandList = $null

	if ( $Help ) {
		$commandList        = New-UiLabel $Help
		$commandList.Dock   = 'Top'
		$commandList.Margin = [Windows.Forms.Padding]::new( 21, 2, 0, 0 )
		Add-UiLine $row $commandList
	}

	$summary                = New-UiLabel $Description
	$summary.AccessibleName = $Title + ' description'
	$summary.Dock           = 'Top'
	$summary.Margin         = [Windows.Forms.Padding]::new( 21, 4, 0, 0 )
	Add-UiLine $row $summary
	$row.Tag = @{ Box = $box; Feedback = $summary; Commands = $commandList }

	return $row
}

function Update-UiRestrictionsDialog {

	if ( -not $script:restrictionsDialog ) { return }
	$state  = $script:restrictionsDialog.Tag
	$action = if ( $script:softwareJob ) { $script:softwareJob.Action }
	$queued = $script:softwareJob -and $script:softwareJob['QueuedRestriction']
	$busy   = $queued -or $action -in 'Install', 'GitOn', 'GitOff', 'GitStatus', 'Instructions' -or
		$script:softwareBatch -or (Test-UiSoftwareGuestBusy)

	if ( $state.NeedsRead -and -not $busy -and -not $action ) {
		$state.NeedsRead = $false

		try {
			Start-UiSoftwareWorker GitStatus
			$action = 'GitStatus'
			$busy   = $true
		} catch {
			$state.Message = 'Could not check the setting. Reopen Restrictions to retry.'
		}
	}
	$state.Box.Enabled = -not ($busy -or $state.NeedsRead) -and $state.Value -is [bool]
	$state.Editor.ReadOnly = $action -eq 'Instructions'
	$canSave = (-not $action -or (Test-UiBackgroundPublisherCheck)) -and -not $busy
	$state.Save.Enabled = $canSave -and $state.Editor.Text -cne $state.SavedText
	$state.Box.CheckState = if ( $state.Value -isnot [bool] ) { 'Indeterminate' } elseif ( $state.Value ) { 'Checked' } else { 'Unchecked' }
	$message = if ( $action -in 'GitOn', 'GitOff' ) {
		(Get-UiRestrictionProgress $action) + ' You can close this window.'
	} elseif ( $queued ) {
		'Change queued. You can close this window.'
	} elseif ( $action -eq 'GitStatus' ) {
		'Checking Git restriction...'
	} elseif ( $busy -or ($state.NeedsRead -and $action) ) {
		'Waiting for the workspace to finish an operation.'
	} elseif ( $state.Message ) {
		$state.Message
	} else {
		$state.Purpose
	}

	if ( $state.Feedback.Text -cne $message ) { $state.Feedback.Text = $message }
}

function Complete-UiRestrictionWorker ($Action, $Report, [string]$Failure, [string]$SubmittedText) {

	# A write belongs to the launcher. Its dialog may have been closed or reopened.
	$dialog = $script:restrictionsDialog
	$state  = if ( $dialog ) { $dialog.Tag }

	if ( $Action -eq 'Instructions' ) {
		if ( $Failure ) {
			Set-UiStatus 'Could not save agent instructions.' 'Error'
			$owner = if ( $dialog ) { $dialog } else { $script:form }
			Show-UiError -Message $Failure -Operation 'Save agent instructions' -Owner $owner
		} else {
			if ( $state ) { $state.SavedText = $SubmittedText }
			Set-UiStatus 'Agent instructions saved.' 'Ready'
		}
		Update-UiRestrictionsDialog
		return
	}

	if ( $Action -eq 'GitStatus' ) {
		$valid = -not $Failure -and $Report -and $Report.PSObject.Properties['Restricted'] -and
			$Report.PSObject.Properties['GuestState'] -and $Report.GuestState -in 'Running', 'Stopped', 'Busy'

		if ( $valid -and $Report.GuestState -eq 'Running' ) {
			$reportedOwner = [guid]::Empty
			$valid = $Report.Restricted -is [bool] -and $Report.PSObject.Properties['GuestOwner'] -and
				[guid]::TryParse([string]$Report.GuestOwner, [ref]$reportedOwner) -and $reportedOwner -ne [guid]::Empty -and
				(-not $state -or $state.Owner -eq [guid]::Empty -or $state.Owner -eq $reportedOwner)

			if ( $valid ) { Set-UiObservedGitRestriction $reportedOwner $Report.Restricted }
		}

		if ( $state ) {
			$state.NeedsRead = $valid -and $Report.GuestState -eq 'Busy'
			$state.Value     = $null
			$state.Message   = 'Could not check the setting. Reopen Restrictions to retry.'

			if ( $valid ) {
				# An offline read can only repeat the old saved preference after a failed write.
				if ( $Report.GuestState -eq 'Stopped' -and $script:gitRestrictionUncertain ) {
					$state.Message = 'To verify the change, start agents and reopen Restrictions.'
				} else {
					$state.Value   = $Report.Restricted
					$state.Message = $Report.Message
				}
			}
		}
		return
	}

	if ( $Failure ) {
		$script:gitRestrictionUncertain = $true
		$script:gitRestrictionObserved  = $null

		if ( $state ) {
			$state.Value     = $null
			$state.NeedsRead = $true
		}
		Set-UiStatus 'Git change failed.' 'Error'
		$owner = if ( $dialog ) { $dialog } else { $script:form }
		Show-UiError -Message $Failure -Operation 'Change Git restriction' -Caption 'Git preference could not be applied' -Owner $owner
	} else {
		$script:gitRestrictionUncertain = $false
		$script:gitRestrictionObserved  = $null

		if ( $state ) {
			$state.Value     = $Action -eq 'GitOn'
			$state.NeedsRead = $false
			$state.Message   = ''
		}
		$script:config = Read-UiConfig
		$message = if ( $Action -eq 'GitOff' ) { 'Git commands restored.' } else { 'Git commands restricted.' }
		Set-UiStatus $message 'Ready'
	}
}

function Show-UiRestrictionsDialog {

	$dialog = [AgentsWSL.MonitorAwareForm]::new()

	try {
		Initialize-UiHomeDialog $dialog 'Restrictions'
		$dialog.Name        = 'Restrictions'
		$dialog.ClientSize  = [Drawing.Size]::new( 464, 420 )
		$dialog.MinimumSize = [Drawing.Size]::new( 304, 166 )
		$layout              = New-UiHomeDialogLayout
		$viewport            = [Windows.Forms.Panel]::new()
		$viewport.Dock       = 'Fill'
		$viewport.AutoScroll = $true
		$viewport.Margin     = [Windows.Forms.Padding]::Empty
		Add-UiLine $layout $viewport -Fill
		$dialog.Controls.Add($layout)
		$list              = [Windows.Forms.TableLayoutPanel]::new()
		$list.Name         = 'RestrictionList'
		$list.Dock         = 'Top'
		$list.AutoSize     = $true
		$list.AutoSizeMode = 'GrowAndShrink'
		$list.ColumnCount  = 1
		[void] $list.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
		$viewport.Controls.Add($list)
		$heading        = New-UiLabel 'Version control'
		$heading.Font   = [Drawing.Font]::new( $dialog.Font, [Drawing.FontStyle]::Bold )
		$heading.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 8 )
		$heading.Add_Disposed({ param( $sender, $eventArgs ) $sender.Font.Dispose() })
		Add-UiLine $list $heading
		$help = 'Blocks direct use of commit, merge, rebase, cherry-pick, revert, am and push.'
		$purpose = 'Also adds a rule asking agents to leave these commands to you.'
		$git = New-UiRestrictionRow 'RestrictGitCommands' 'Restrict Git commands' $purpose $help
		Add-UiLine $list $git
		$box                             = $git.Tag.Box
		$git.Tag.Feedback.Name           = 'RestrictionStatus'
		$git.Tag.Feedback.AccessibleName = 'Git restriction status'
		$git.Tag.Commands.Name           = 'RestrictedCommands'
		$title        = New-UiLabel 'Agent instructions'
		$title.Font   = $heading.Font
		$title.Margin = [Windows.Forms.Padding]::new( 0, 4, 0, 4 )
		Add-UiLine $list $title
		$hint = New-UiLabel 'Write instructions for new agent chats.'
		$hint.Dock = 'Top'
		$hint.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 8 )
		Add-UiLine $list $hint
		$editor = [Windows.Forms.TextBox]::new()
		$editor.Name                  = 'AgentInstructions'
		$editor.AccessibleName        = $title.Text
		$editor.AccessibleDescription = $hint.Text
		$editor.Multiline             = $true
		$editor.AcceptsReturn         = $true
		$editor.ScrollBars            = 'Vertical'
		$editor.Dock                  = 'Top'
		$editor.Height                = 6 * $dialog.Font.Height
		$editor.MaxLength             = 8192
		$editor.Margin                = [Windows.Forms.Padding]::Empty
		$savedText = ([string](Get-AgentsInstructionText -ConfigPath $script:configPath)) -replace '\r?\n', [Environment]::NewLine
		$editor.Text = if ( $script:softwareJob -and $script:softwareJob.Action -eq 'Instructions' ) { $script:softwareJob.Entry } else { $savedText }
		Add-UiLine $list $editor
		$actions                         = New-UiHomeDialogActions
		$close                           = New-UiButton 'Close' 'CloseRestrictions'
		$close.DialogResult              = 'Cancel'
		Set-UiHomeDialogActionStyle $close -Trailing
		$actions.Controls.Add($close)
		$save = New-UiButton 'Save instructions' 'SaveAgentInstructions'
		$save.Enabled = $false
		Set-UiHomeDialogActionStyle $save
		$actions.Controls.Add($save)
		Add-UiLine $layout $actions
		$dialog.CancelButton = $close
		$dialog.Tag          = @{
			Purpose = $purpose; List = $list; Box = $box; Feedback = $git.Tag.Feedback; Commands = $git.Tag.Commands
			NeedsRead = $true; Value = $null; Owner = [guid]::Empty; Message = ''
			Editor = $editor; SavedText = $savedText; Save = $save
		}
		Initialize-UiRestrictionState $dialog.Tag
		$script:restrictionsDialog = $dialog
		$editor.Add_TextChanged({ Update-UiRestrictionsDialog })
		$save.Add_Click({
			$state = $script:restrictionsDialog.Tag
			Stop-UiBackgroundPublisherCheck
			Update-UiRestrictionsDialog
			if ( -not $state.Save.Enabled ) { return }
			try {
				Start-UiSoftwareWorker Instructions $state.Editor.Text
				Set-UiStatus 'Saving agent instructions...' 'Busy'
				Update-UiSoftwareExitAction
				Update-UiRestrictionsDialog
			} catch {
				Show-UiError $_.Exception.Message -Failure $_ -Operation 'Save agent instructions' -Owner $script:restrictionsDialog
			}
		})
		$box.Add_Click({
			$state = $script:restrictionsDialog.Tag
			Update-UiRestrictionsDialog

			if ( -not $state.Box.Enabled ) { return }

			try {
				$action = if ( $state.Value ) { 'GitOff' } else { 'GitOn' }
				if ( $script:softwareJob ) {
					# Preserve one deliberate click while the shared worker finishes its read.
					$script:softwareJob.QueuedRestriction = $action
					Set-UiStatus 'Git change queued.' 'Busy'
				} else {
					Start-UiSoftwareWorker $action
					Set-UiStatus (Get-UiRestrictionProgress $action) 'Busy'
				}
				Update-UiSoftwareExitAction
				Update-UiRestrictionsDialog
			} catch {
				Show-UiError $_.Exception.Message -Failure $_ -Operation 'Change Git restriction' -Owner $script:restrictionsDialog
			}
		})
		# Paint an available choice correctly on the first frame.
		if ( -not $dialog.Tag.NeedsRead ) { Update-UiRestrictionsDialog }

		$fit = {
			param( $owner, $eventArgs )
			$state       = $owner.Tag
			$list        = $state.List
			$layout      = $list.Parent.Parent
			$area        = [Windows.Forms.Screen]::GetWorkingArea( $owner )
			$owner.Width = [Math]::Min( $owner.Width, $area.Width )
			$space = [Drawing.Size]::new( [Math]::Max( 1, $owner.ClientSize.Width - $layout.Padding.Horizontal ), 0 )
			# Keep the command list and Close button stationary during a change.
			$state.Feedback.MinimumSize = [Drawing.Size]::new( 0, 2 * $owner.Font.Height + 2 )
			$height = $list.GetPreferredSize( $space ).Height
			$actions = $owner.CancelButton.Parent
			$height += $actions.GetPreferredSize( $space ).Height + $actions.Margin.Vertical + $layout.Padding.Vertical
			$owner.Height = [Math]::Min( $area.Height, $height + $owner.Height - $owner.ClientSize.Height )
			$owner.Left = [Math]::Max( $area.Left, [Math]::Min( $owner.Left, $area.Right - $owner.Width ) )
			$owner.Top  = [Math]::Max( $area.Top, [Math]::Min( $owner.Top, $area.Bottom - $owner.Height ) )
		}
		$dialog.Add_Load($fit)
		$dialog.Add_MonitorMetricsChanged($fit)
		$dialog.Add_Shown({ Update-UiRestrictionsDialog })
		Set-UiHomeDialogTheme ((Get-UiThemeMode) -eq 'Dark')
		[void]$dialog.ShowDialog($script:form)
	} finally {
		$script:restrictionsDialog = $null
		$dialog.Dispose()
	}
}
