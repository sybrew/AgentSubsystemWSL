# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

$script:instructionsDialog = $null

function New-UiInstructionEditor ( $Name, $Title ) {

	$editor                = [Windows.Forms.TextBox]::new()
	$editor.Name           = $Name
	$editor.AccessibleName = $Title
	$editor.Multiline      = $true
	$editor.AcceptsReturn  = $true
	$editor.ScrollBars     = 'Vertical'
	$editor.Dock           = 'Fill'
	$editor.MaxLength      = 8192
	$editor.Margin         = [Windows.Forms.Padding]::Empty
	$editor.Add_TextChanged({ Update-UiInstructionsDialog })

	return $editor
}

function Add-UiInstructionRule ( $List, $Name, $Title, $Summary ) {

	$row              = [Windows.Forms.TableLayoutPanel]::new()
	$row.Dock         = 'Top'
	$row.AutoSize     = $true
	$row.AutoSizeMode = 'GrowAndShrink'
	$row.Margin       = [Windows.Forms.Padding]::new( 0, 12, 0, 0 )
	$row.ColumnCount  = 2
	[void] $row.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'AutoSize' ) )
	[void] $row.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
	$toggle                       = [AgentsWSL.ThemeToggle]::new()
	$toggle.Name                  = $Name + 'InstructionEnabled'
	$toggle.AccessibleName        = $Title
	$toggle.AccessibleDescription = $Summary
	$toggle.Anchor                = 'Left'
	$toggle.Margin                = [Windows.Forms.Padding]::new( 0, 0, 8, 0 )
	$row.Controls.Add( $toggle, 0, 0 )
	$heading              = [AgentsWSL.InstructionHeading]::new()
	$heading.Name         = 'Edit' + $Name + 'Instruction'
	$heading.Text         = $Title
	$heading.AutoSize     = $true
	$heading.AutoSizeMode = 'GrowAndShrink'
	$heading.Dock         = 'Fill'
	$heading.TextAlign    = 'MiddleLeft'
	$heading.Padding      = [Windows.Forms.Padding]::new( 8, 3, 32, 3 )
	$heading.Margin       = [Windows.Forms.Padding]::Empty
	Set-UiSettingHelp $heading 'View or edit the instruction without changing its switch.'
	$row.Controls.Add( $heading, 1, 0 )
	$label        = New-UiLabel $Summary
	$label.Dock   = 'Top'
	$label.Margin = [Windows.Forms.Padding]::new( 0, 4, 0, 0 )
	$row.Controls.Add( $label, 1, 1 )
	Add-UiLine $List $row

	$hint                         = New-UiLabel 'Clear this field and save to restore the default.'
	$hint.Dock                    = 'Top'
	$hint.Margin                  = [Windows.Forms.Padding]::new( 0, 4, 0, 0 )
	$hint.Visible                 = $false
	$editor                       = New-UiInstructionEditor ($Name + 'InstructionText') ($Title + ' instruction')
	$editor.AccessibleDescription = $hint.Text
	$editor.Dock                  = 'Top'
	$editor.Margin                = [Windows.Forms.Padding]::new( 0, 8, 0, 0 )
	$frame                        = [AgentsWSL.TextEditorFrame]::new( $editor, 5 )
	$frame.Visible                = $false
	Add-UiLine $List $frame
	Add-UiLine $List $hint

	$rule = @{
		Name = $Name; Title = $Title; Heading = $heading; Toggle = $toggle
		Editor = $editor; Hint = $hint; Label = $label; Summary = $Summary
		Default = (Get-AgentsDefaultInstruction -Name $Name) -replace '\r?\n', [Environment]::NewLine
	}
	$toggle.Tag = $rule
	$toggle.Add_Click({
		param( $sender, $eventArgs )
		$sender.Tag.Requested = $sender.Checked
		Update-UiInstructionsDialog
	})
	$heading.Tag = $rule
	$heading.Add_Click({
		param( $sender, $eventArgs )
		$rule     = $sender.Tag
		$dialog   = $sender.FindForm()
		$viewport = $dialog.Tag.List.Parent

		# Let the list measure its new contents, but only decide whether to
		# scroll once the dialog has made room for the editor and hint.
		$viewport.SuspendLayout()

		try {
			$sender.Expanded     = -not $sender.Expanded
			$rule.Editor.Parent.Visible = $sender.Expanded
			$rule.Hint.Visible   = $sender.Expanded
			$sender.Invalidate()
			Update-UiInstructionsDialog
			Set-UiSettingsLayout $dialog ( [Windows.Forms.Screen]::GetWorkingArea( $dialog ) )
		} finally {
			$viewport.ResumeLayout( $true )
		}
	})

	return $rule
}

function Set-UiInstructionValues {
	param( $State, $Settings, [switch] $Draft )

	$State.Loading = $true
	try {
		$custom = $Settings.CustomText -replace '\r?\n', [Environment]::NewLine
		if ( -not $Draft ) { $State.CustomText = $custom }
		if ( $State.Editor.Text -cne $custom ) { $State.Editor.Text = $custom }

		foreach ( $rule in $State.Rules ) {
			$rule.Requested = $Settings.($rule.Name + 'Enabled')
			$text = $Settings.($rule.Name + 'Text') -replace '\r?\n', [Environment]::NewLine
			if ( -not $text ) { $text = $rule.Default }

			if ( -not $Draft ) {
				$rule.Enabled = $rule.Requested
				$rule.Text    = $text
			}
			if ( $rule.Editor.Text -cne $text ) { $rule.Editor.Text = $text }
		}
	} finally {
		$State.Loading = $false
	}
}

function Update-UiInstructionsDialog {

	if ( -not $script:instructionsDialog ) { return }
	$state = $script:instructionsDialog.Tag
	if ( $state.Loading ) { return }

	$saving = $script:softwareJob -and $script:softwareJob.Action -eq 'Instructions'
	$idle   = ( -not $script:softwareJob -or (Test-UiBackgroundPublisherCheck) ) -and
		-not $script:softwareBatch -and -not (Test-UiSoftwareGuestBusy)
	$state.Editor.ReadOnly = $saving
	$dirty = $state.Editor.Text -cne $state.CustomText

	foreach ( $rule in $state.Rules ) {
		$active = $rule.Name -ne 'Git' -or $state.Git.Value -eq $true
		# The Git switch reflects the effective state. Keep its saved preference while inactive.
		$rule.Toggle.Checked  = $active -and $rule.Requested
		$rule.Toggle.Enabled  = $active -and -not $saving
		$rule.Editor.ReadOnly = $saving
		$summary = if ( $active ) {
			$rule.Summary
		} elseif ( $null -eq $state.Git.Value ) {
			'Open Restrictions to check whether Git commands are restricted.'
		} else {
			'Inactive. Turn on Restrict Git commands in Restrictions to use this instruction.'
		}
		if ( $rule.Label.Text -cne $summary ) { $rule.Label.Text = $summary }

		$caption = $rule.Title
		if ( $rule.Editor.Text -cne $rule.Default -and -not [string]::IsNullOrWhiteSpace( $rule.Editor.Text ) ) {
			$caption += ' (Modified)'
		}
		if ( $rule.Heading.Text -cne $caption ) { $rule.Heading.Text = $caption }
		$action = if ( $rule.Heading.Expanded ) { 'Collapse' } else { 'Expand' }
		if ( $rule.Heading.AccessibleName -cne "$action $caption" ) { $rule.Heading.AccessibleName = "$action $caption" }
		if ( $rule.Requested -ne $rule.Enabled -or $rule.Editor.Text -cne $rule.Text ) { $dirty = $true }
	}
	$state.Save.Enabled = $dirty -and $idle
}

function Save-UiInstructions {

	$state = $script:instructionsDialog.Tag
	try {
		Stop-UiBackgroundPublisherCheck
		Update-UiInstructionsDialog
		if ( -not $state.Save.Enabled ) { return }
		$settings = @{ CustomText = $state.Editor.Text }

		foreach ( $rule in $state.Rules ) {
			$settings[$rule.Name + 'Enabled'] = $rule.Requested
			$text = $rule.Editor.Text

			# An untouched or cleared rule follows future versions of the default.
			if ( [string]::IsNullOrWhiteSpace( $text ) -or $text -ceq $rule.Default ) { $text = '' }
			$settings[$rule.Name + 'Text'] = $text
		}
		Start-UiSoftwareWorker Instructions ( ConvertTo-AgentsInstructionSettingsJson $settings )
		Set-UiStatus 'Saving agent instructions...' 'Busy'
		Update-UiSoftwareExitAction
		Update-UiInstructionsDialog
	} catch {
		Show-UiError $_.Exception.Message -Failure $_ -Operation 'Save agent instructions' -Owner $script:instructionsDialog
	}
}

function Complete-UiInstructionWorker ( $Failure, $SubmittedText ) {

	$dialog = $script:instructionsDialog

	if ( $Failure ) {
		Set-UiStatus 'Could not save agent instructions.' 'Error'
		$owner = if ( $dialog ) { $dialog } else { $script:form }
		Show-UiError -Message $Failure -Operation 'Save agent instructions' -Owner $owner
	} else {
		if ( $dialog ) { Set-UiInstructionValues $dialog.Tag ( ConvertFrom-AgentsInstructionSettingsJson $SubmittedText ) }
		Set-UiStatus 'Agent instructions saved.' 'Ready'
	}
	Update-UiInstructionsDialog
}

function Initialize-UiInstructionsDialog ( $dialog ) {

	$dialog.SuspendLayout()
	Initialize-UiHomeDialog $dialog 'Instructions'
	$dialog.Name       = 'Instructions'
	$dialog.ClientSize = [Drawing.Size]::new( 584, 480 )
	$layout            = New-UiHomeDialogLayout
	$list              = New-UiSettingsList $layout
	$list.Name         = 'InstructionList'
	$dialog.Controls.Add( $layout )

	$heading        = [AgentsWSL.SectionHeading]::new()
	$heading.Text   = 'Predefined instructions'
	$heading.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 4 )
	Add-UiLine $list $heading
	$scope        = New-UiLabel 'Saved instructions apply to new chats in all workspaces.'
	$scope.Dock   = 'Top'
	$scope.Margin = [Windows.Forms.Padding]::Empty
	Add-UiLine $list $scope
	$dependency = Add-UiInstructionRule $list 'Dependency' 'Dependencies' (
		'Ask before installing platform-specific dependencies in a shared project.'
	)
	$git = Add-UiInstructionRule $list 'Git' 'Git restrictions' (
		'Explain restricted commands to agents. Editing this instruction leaves enforcement unchanged.'
	)
	$services = Add-UiInstructionRule $list 'Services' 'Development servers' (
		'Start only the services a site needs. Finish temporary environments when done.'
	)
	$custom        = [AgentsWSL.SectionHeading]::new()
	$custom.Text   = 'Custom instructions'
	$custom.Margin = [Windows.Forms.Padding]::new( 0, 24, 0, 8 )
	Add-UiLine $list $custom
	$editor = New-UiInstructionEditor 'AgentInstructions' $custom.Text
	Add-UiLine $list ( [AgentsWSL.TextEditorFrame]::new( $editor, 5 ) ) -Fill

	$actions = New-UiHomeDialogActions
	$close   = New-UiButton 'Close' 'CloseInstructions'
	$close.DialogResult = 'Cancel'
	Set-UiHomeDialogActionStyle $close -Trailing
	$actions.Controls.Add( $close )
	$save = New-UiButton 'Save instructions' 'SaveAgentInstructions'
	Set-UiHomeDialogActionStyle $save
	$actions.Controls.Add( $save )
	Add-UiLine $layout $actions
	$dialog.CancelButton = $close
	$dialog.Tag = @{
		List = $list; Editor = $editor; Save = $save; Rules = @( $dependency, $git, $services )
		Fitting = $false; Resized = $false; Loading = $true
		Headings = @( $heading, $custom )
		Descriptions = @( $scope, $dependency.Label, $dependency.Hint, $git.Label, $git.Hint, $services.Label, $services.Hint )
		Git = @{ Owner = [guid]::Empty; Value = $null }
	}
	Initialize-UiRestrictionState $dialog.Tag.Git
	$script:instructionsDialog = $dialog
	Set-UiInstructionValues $dialog.Tag ( Get-AgentsInstructionSettings -ConfigPath $script:configPath )

	# A reopened dialog displays the pending save but can still retry on failure.
	if ( $script:softwareJob -and $script:softwareJob.Action -eq 'Instructions' ) {
		Set-UiInstructionValues $dialog.Tag ( ConvertFrom-AgentsInstructionSettingsJson $script:softwareJob.Entry ) -Draft
	}
	$save.Add_Click({ Save-UiInstructions })
	Register-UiSettingsLayout $dialog
	Set-UiHomeDialogTheme ((Get-UiThemeMode) -eq 'Dark')
	Update-UiInstructionsDialog
	$dialog.ResumeLayout( $true )
}

function Show-UiInstructionsDialog {

	$dialog = [AgentsWSL.MonitorAwareForm]::new()

	try {
		Initialize-UiInstructionsDialog $dialog
		[void] $dialog.ShowDialog( $script:form )
	} finally {
		$script:instructionsDialog = $null
		$dialog.Dispose()
	}
}
