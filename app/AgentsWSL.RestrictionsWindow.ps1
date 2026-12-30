# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

$script:restrictionsDialog      = $null
$script:gitRestrictionObserved  = $null
$script:gitRestrictionUncertain = $false

function Set-UiObservedGitRestriction ($Owner, $Value) {

	$id = [guid]::Empty

	if ( $Value -is [bool] -and [guid]::TryParse([string]$Owner, [ref]$id) -and $id -ne [guid]::Empty ) {
		$script:gitRestrictionObserved = @{ Owner = $id; Value = $Value }

		if ( $script:instructionsDialog -and $script:instructionsDialog.Tag.Git.Owner -eq $id ) {
			$script:instructionsDialog.Tag.Git.Value = $Value
		}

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
	$row.Margin         = [Windows.Forms.Padding]::Empty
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
		$commandList.Margin = [Windows.Forms.Padding]::new( 16, 4, 0, 0 )
		Add-UiLine $row $commandList
	}

	$summary                = New-UiLabel $Description
	$summary.AccessibleName = $Title + ' description'
	$summary.Dock           = 'Top'
	$summary.Margin         = [Windows.Forms.Padding]::new( 16, 2, 0, 0 )
	Add-UiLine $row $summary
	$row.Tag = @{ Box = $box; Feedback = $summary; Commands = $commandList }

	return $row
}

function Update-UiAgentPermissions ($State) {

	$mode = Get-AgentsPermissionMode $State.Config

	$State.Updating = $true
	try {
		$State.Choices[$mode].Checked = $true
		$State.Network.Checked = Test-AgentsNetworkOverride $State.Config
	} finally {
		$State.Updating = $false
	}
}

function Add-UiAgentPermissions ( $List ) {

	$title        = [AgentsWSL.SectionHeading]::new()
	$title.Text   = 'Agent permissions'
	$title.Margin = [Windows.Forms.Padding]::new( 0, 24, 0, 4 )
	Add-UiLine $List $title
	$scope        = New-UiLabel 'All workspaces use the permissions in Folder access.'
	$scope.Name   = 'PermissionScope'
	$scope.Dock   = 'Top'
	$scope.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 12 )
	Add-UiLine $List $scope

	# Only the two settings sources are mutually exclusive.
	$group                = [Windows.Forms.TableLayoutPanel]::new()
	$group.Name           = 'AgentPermissionMode'
	$group.AccessibleName = 'Permission source'
	$group.AccessibleRole = 'Grouping'
	$group.Dock           = 'Top'
	$group.AutoSize       = $true
	$group.AutoSizeMode   = 'GrowAndShrink'
	$group.ColumnCount    = 1
	$group.Margin         = [Windows.Forms.Padding]::Empty
	[void] $group.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
	Add-UiLine $List $group

	$choices = [ordered]@{
		Inherit     = @( 'Inherit Windows settings', 'Use compatible network and approval settings from Windows.' )
		Application = @( 'Use Linux app settings', 'Let each app in WSL handle network access and approvals.' )
	}
	$state = @{ Config = $script:config; Choices = @{}; Group = $group; Heading = $title; Scope = $scope; Updating = $false }

	foreach ( $mode in $choices.Keys ) {
		$choice                       = [Windows.Forms.RadioButton]::new()
		$choice.Name                  = 'Permission' + $mode
		$choice.Tag                   = $mode
		$choice.Text                  = $choices[$mode][0]
		$choice.AccessibleName        = $choice.Text
		$choice.AccessibleDescription = $choices[$mode][1]
		$choice.AutoSize              = $true
		$choice.Dock                  = 'Top'
		$choice.Margin                = [Windows.Forms.Padding]::Empty
		Add-UiLine $group $choice
		$state.Choices[$mode] = $choice

		$info        = New-UiLabel $choice.AccessibleDescription
		$info.Name   = $choice.Name + 'Help'
		$info.Dock   = 'Top'
		$info.Margin = [Windows.Forms.Padding]::new( 16, 2, 0, 12 )
		Add-UiLine $group $info
	}

	$network = New-UiRestrictionRow 'AgentNetwork' 'Allow network access' (
		'Override the selected settings for DNS, downloads, uploads and local previews. Leave unchecked to follow the selected settings.'
	)
	Add-UiLine $List $network
	$state.Network = $network.Tag.Box
	$state.NetworkHelp = $network.Tag.Feedback
	$state.Network.AutoCheck = $true
	$state.Network.CheckState = 'Unchecked'
	$state.Network.Enabled = $true
	Update-UiAgentPermissions $state

	$change = {
		param( $sender, $eventArgs )

		if ( -not $script:restrictionsDialog ) { return }
		if ( $sender -is [Windows.Forms.RadioButton] -and -not $sender.Checked ) { return }
		$state = $script:restrictionsDialog.Tag.Permissions
		if ( $state.Updating ) { return }

		try {
			$mode = if ( $state.Choices.Inherit.Checked ) { 'Inherit' } else { 'Application' }
			$state.Config = Set-UiAgentPermissions $state.Config $mode $state.Network.Checked
		} catch {
			Update-UiAgentPermissions $state
			Show-UiError $_.Exception.Message -Failure $_ -Operation 'Change agent permissions' -Owner $script:restrictionsDialog
		}
	}

	foreach ( $choice in $state.Choices.Values ) {
		$choice.Add_CheckedChanged( $change )
	}
	$state.Network.Add_CheckedChanged( $change )
	return $state
}

function Update-UiCodexChatAccess ( $Chat, [bool] $Busy ) {

	$record  = $Chat.Record
	$pending = $script:softwareJob -and $script:softwareJob.Action -in 'AllowCodexReads', 'BlockCodexReads'
	$known   = $record -and $record.State -cin 'allowed', 'managed'
	$Chat.Box.Enabled = $known -and -not $Busy -and -not $script:softwareJob
	$Chat.Box.CheckState = if ( -not $known ) { 'Indeterminate' } elseif ( $record.State -ceq 'allowed' ) { 'Checked' } else { 'Unchecked' }
	$message = if ( $pending ) {
		'Changing Codex chat access...'
	} elseif ( -not $record ) {
		'Run Setup.cmd -Repair to verify the Codex setting.'
	} elseif ( -not $known ) {
		'An administrator policy controls Codex in agents.'
	} elseif ( $Busy -or $script:softwareJob ) {
		'Waiting for the current operation to finish.'
	} else {
		'Excludes tool output. Listing, sharing and editing chats stay blocked.'
	}
	if ( $Chat.Feedback.Text -cne $message ) { $Chat.Feedback.Text = $message }
}

function Add-UiCodexChatAccess ( $List ) {

	$row = New-UiRestrictionRow 'AllowCodexReads' 'Allow Codex to read other chats' '' (
		'When off, reads are blocked. There is no one-time approval. When on, Codex can read chats by ID across workspaces, including Windows chats.'
	)
	$row.Margin = [Windows.Forms.Padding]::new( 0, 16, 0, 0 )
	Add-UiLine $List $row
	$chat = $row.Tag
	$chat.Record = Get-AgentsCodexPolicyState $script:config
	Update-UiCodexChatAccess $chat $false
	$chat.Box.Add_Click({
		param( $sender, $eventArgs )

		$chat = $sender.Parent.Tag
		Update-UiCodexChatAccess $chat (Test-UiSoftwareGuestBusy)
		if ( -not $sender.Enabled ) { return }

		try {
			$action = if ( $sender.Checked ) { 'BlockCodexReads' } else { 'AllowCodexReads' }
			Start-UiSoftwareWorker $action $chat.Record.Owner
			Update-UiSoftwareExitAction
			Update-UiRestrictionsDialog
		} catch {
			Show-UiError $_.Exception.Message -Failure $_ -Operation 'Change Codex chat access' -Owner $script:restrictionsDialog
		}
	})
	return $chat
}

function Update-UiRestrictionsDialog {

	if ( -not $script:restrictionsDialog ) { return }
	$state  = $script:restrictionsDialog.Tag
	$action = if ( $script:softwareJob ) { $script:softwareJob.Action }
	$queued = $script:softwareJob -and $script:softwareJob['QueuedRestriction']
	$busy   = $queued -or $action -in 'Install', 'OpenCodeCheck', 'OpenCodeInstall',
		'GitOn', 'GitOff', 'GitStatus', 'Instructions', 'AllowCodexReads', 'BlockCodexReads' -or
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
	if ( $state['Chat'] ) { Update-UiCodexChatAccess $state.Chat $busy }
	$state.Box.Enabled = -not ($busy -or $state.NeedsRead) -and $state.Value -is [bool]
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

	if ( $Action -in 'AllowCodexReads', 'BlockCodexReads' ) {
		if ( $state -and $state['Chat'] ) {
			$state.Chat.Record = Get-AgentsCodexPolicyState $script:config
			Update-UiCodexChatAccess $state.Chat $false
		}
		if ( $Failure ) {
			$owner = if ( $dialog ) { $dialog } else { $script:form }
			Show-UiError -Message $Failure -Operation 'Change Codex chat access' -Owner $owner
		} else {
			Set-UiStatus 'Codex chat preference saved.' 'Ready'
		}
		return
	}

	if ( $Action -eq 'Instructions' ) {
		Complete-UiInstructionWorker $Failure $SubmittedText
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
		if ( $script:instructionsDialog ) { $script:instructionsDialog.Tag.Git.Value = $null }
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
		if ( $script:instructionsDialog ) { $script:instructionsDialog.Tag.Git.Value = $Action -eq 'GitOn' }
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

function Set-UiRestrictionStatusSize ( $State ) {

	# Reserve the wrapped explanation while a shorter progress message is
	# visible. Wide dialogs only need a single line.
	$label = $State.Feedback
	$width = $label.Parent.ClientSize.Width - $label.Margin.Horizontal
	if ( $width -le 0 ) { return }
	$space = [Drawing.Size]::new( $width, [int]::MaxValue )
	$flags = [Windows.Forms.TextFormatFlags]::WordBreak -bor [Windows.Forms.TextFormatFlags]::NoPrefix
	$size = [Windows.Forms.TextRenderer]::MeasureText( $State.Purpose, $label.Font, $space, $flags )
	$label.MinimumSize = [Drawing.Size]::new( 0, $size.Height )
}

function Save-UiClientPreference ( [scriptblock] $Update ) {

	$guard = Enter-AgentsSettingsLock $script:configPath

	try {
		# A Windows-only choice needs no WSL worker or remount. Merge it
		# with the latest settings in case a folder changed in another window.
		$next = Read-UiConfig
		& $Update $next
		$revision = Save-SandboxConfig $next $script:configPath -ExpectedHash $next.AgentsUiRevision -PassThru

		if ( $script:settingsRevision -ceq $next.AgentsUiRevision ) {
			$script:settingsRevision = $revision
		}
		$next.AgentsUiRevision = $revision
		$script:config = $next
	} finally {
		$guard.ReleaseMutex()
		$guard.Dispose()
	}
}

function Set-UiSshClientAccess ( [string] $App, [bool] $Allowed ) {

	if ( -not (Get-AgentsSshClients).Contains( $App ) ) { throw 'Unknown SSH client.' }

	Save-UiClientPreference {
		param( $next )
		$blocked = $next['BlockedSshClients']

		if ( $next.Contains( 'BlockedSshClients' ) -and
			($blocked -isnot [array] -or @($blocked | Where-Object { $_ -isnot [string] }).Count) ) {
			throw 'The saved SSH client list is invalid. Check your settings before allowing connections.'
		}

		$remaining = @( $blocked | Where-Object { $_ -and $_ -ne $App } )
		if ( -not $Allowed ) { $remaining += $App }

		if ( $remaining.Count ) {
			$next.BlockedSshClients = $remaining
		} else {
			$next.Remove( 'BlockedSshClients' )
		}
	}
}

function Add-UiEditorRestrictions ( $List ) {

	$title        = [AgentsWSL.SectionHeading]::new()
	$title.Text   = 'Desktop tools'
	$title.Margin = [Windows.Forms.Padding]::new( 0, 24, 0, 8 )
	Add-UiLine $List $title
	$options = [ordered]@{
		RestrictGrokAutomation = @(
			'Block Grok Build automation'
			'Disable the computer and browser automation extensions in new Grok Build windows opened here.'
		)
		RestrictVSCodeHistory = @(
			'Limit VS Code history and tools'
			'Turn off Copilot chat indexing, chat sync and automatic MCP discovery in the managed VS Code profile on next launch.'
		)
	}
	$rows = @()

	foreach ( $entry in $options.GetEnumerator() ) {
		$row = New-UiRestrictionRow $entry.Key $entry.Value[0] $entry.Value[1]
		if ( $rows.Count ) { $row.Margin = [Windows.Forms.Padding]::new( 0, 12, 0, 0 ) }
		Add-UiLine $List $row
		$box            = $row.Tag.Box
		$box.Enabled    = $true
		$box.CheckState = if ( Test-AgentsEditorRestriction $script:config $entry.Key ) { 'Checked' } else { 'Unchecked' }
		$box.Add_Click({
			param( $sender, $eventArgs )

			$name    = $sender.Name
			$enabled = -not $sender.Checked
			try {
				Save-UiClientPreference {
					param( $next )
					if ( $enabled ) { $next[$name] = $true } else { $next.Remove( $name ) }
				}
				$sender.Checked = $enabled
			} catch {
				Show-UiError $_.Exception.Message -Failure $_ -Operation 'Change desktop tools' -Owner $script:restrictionsDialog
			}
		})
		$rows += $row.Tag
	}
	return @{ Heading = $title; Rows = $rows }
}

function Add-UiSshClientPermissions ( $List ) {

	$title        = [AgentsWSL.SectionHeading]::new()
	$title.Text   = 'Windows clients over SSH'
	$title.Margin = [Windows.Forms.Padding]::new( 0, 24, 0, 4 )
	Add-UiLine $List $title
	$risk = New-UiLabel 'Windows tools and extensions can access local files and chat history. Use a Linux CLI to avoid desktop tools.'
	$risk.Name   = 'WindowsClientAccess'
	$risk.Dock   = 'Top'
	$risk.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 8 )
	Add-UiLine $List $risk
	$scope = New-UiLabel 'Allow new connections and reconnects. Existing sessions stay open.'
	$scope.Dock   = 'Top'
	$scope.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 8 )
	Add-UiLine $List $scope
	$group              = [Windows.Forms.FlowLayoutPanel]::new()
	$group.Dock         = 'Top'
	$group.AutoSize     = $true
	$group.AutoSizeMode = 'GrowAndShrink'
	$group.Margin       = [Windows.Forms.Padding]::Empty
	Add-UiLine $List $group

	foreach ( $entry in (Get-AgentsSshClients).GetEnumerator() ) {
		$box                       = [AgentsWSL.ThemeCheckBox]::new()
		$box.Name                  = 'AllowSsh_' + $entry.Key
		$box.Tag                   = $entry.Key
		$box.Text                  = $entry.Value
		$box.AccessibleName        = 'Allow ' + $entry.Value + ' over SSH'
		$box.AccessibleDescription = $scope.Text
		$box.AutoSize              = $true
		$box.AutoCheck             = $false
		$box.Checked               = Test-AgentsSshAllowed $script:config $entry.Key
		$box.Margin                = [Windows.Forms.Padding]::new( 0, 4, 20, 6 )
		$box.Add_Click({
			param( $sender, $eventArgs )

			try {
				Set-UiSshClientAccess $sender.Tag (-not $sender.Checked)

				foreach ( $choice in $sender.Parent.Controls ) {
					$choice.Checked = Test-AgentsSshAllowed $script:config $choice.Tag
				}
				Set-UiLaunchAvailability $script:homeReady
			} catch {
				Show-UiError $_.Exception.Message -Failure $_ -Operation 'Change SSH access' -Owner $script:restrictionsDialog
			}
		})
		$group.Controls.Add( $box )
	}

	return @{ Heading = $title; Risk = $risk; Scope = $scope; Group = $group }
}

function Show-UiRestrictionsDialog {

	$dialog = [AgentsWSL.MonitorAwareForm]::new()

	try {
		# Scale the complete tree once, including margins and footer buttons.
		$dialog.SuspendLayout()
		Initialize-UiHomeDialog $dialog 'Restrictions'
		$dialog.Name        = 'Restrictions'
		$dialog.ClientSize  = [Drawing.Size]::new( 584, 560 )
		$layout              = New-UiHomeDialogLayout
		$list                 = New-UiSettingsList $layout
		$dialog.Controls.Add($layout)
		$heading        = [AgentsWSL.SectionHeading]::new()
		$heading.Text   = 'Version control'
		$heading.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 8 )
		Add-UiLine $list $heading
		$help = 'Blocks direct use of commit, merge, rebase, cherry-pick, revert, am and push.'
		$purpose = 'Read-only checks still work. Edit the related guidance in Instructions.'
		$git = New-UiRestrictionRow 'RestrictGitCommands' 'Restrict Git commands' $purpose $help
		Add-UiLine $list $git
		$box                             = $git.Tag.Box
		$git.Tag.Feedback.Name           = 'RestrictionStatus'
		$git.Tag.Feedback.AccessibleName = 'Git restriction status'
		$git.Tag.Commands.Name           = 'RestrictedCommands'
		$permissions = Add-UiAgentPermissions $list
		$clients     = Add-UiSshClientPermissions $list
		$editors     = Add-UiEditorRestrictions $list
		$chat        = Add-UiCodexChatAccess $list
		$actions                         = New-UiHomeDialogActions
		$actions.Margin                  = [Windows.Forms.Padding]::new( 0, 16, 0, 0 )
		$close                           = New-UiButton 'Close' 'CloseRestrictions'
		$close.DialogResult              = 'Cancel'
		Set-UiHomeDialogActionStyle $close -Trailing
		$actions.Controls.Add($close)
		Add-UiLine $layout $actions
		$dialog.CancelButton = $close
		$dialog.Tag          = @{
			Purpose = $purpose; List = $list; Box = $box; Feedback = $git.Tag.Feedback; Commands = $git.Tag.Commands
			NeedsRead = $true; Value = $null; Owner = [guid]::Empty; Message = ''
			Permissions = $permissions
			Chat = $chat
			Fitting = $false; Resized = $false
			Headings = @( $heading, $permissions.Heading, $clients.Heading, $editors.Heading )
			Descriptions = @( $git.Tag.Commands, $git.Tag.Feedback, $permissions.Scope, $permissions.NetworkHelp, $clients.Risk, $clients.Scope ) +
				@( $editors.Rows.Feedback ) + @( $chat.Commands, $chat.Feedback ) +
				@( $permissions.Group.Controls | Where-Object { $_ -is [Windows.Forms.Label] } )
		}
		Initialize-UiRestrictionState $dialog.Tag
		$script:restrictionsDialog = $dialog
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

		Register-UiSettingsLayout $dialog
		$git.Add_ClientSizeChanged({
			param( $sender, $eventArgs )
			$state = $sender.FindForm().Tag
			if ( $state -and -not $state.Fitting ) { Set-UiRestrictionStatusSize $state }
		})
		$dialog.Add_Shown({ Update-UiRestrictionsDialog })
		Set-UiHomeDialogTheme ((Get-UiThemeMode) -eq 'Dark')
		$dialog.ResumeLayout( $true )
		[void]$dialog.ShowDialog($script:form)
	} finally {
		$script:restrictionsDialog = $null
		$dialog.Dispose()
	}
}
