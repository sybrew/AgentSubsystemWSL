# Exercise the real modal dialogs with in-memory settings and a timer-driven operator.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$native = Join-Path $PSScriptRoot '..\windows'
Add-Type -Path @((Join-Path $native 'AgentsWSL.FolderGrid.cs'), (Join-Path $native 'AgentsWSL.Theme.cs')) -ReferencedAssemblies 'System.dll','System.Windows.Forms.dll','System.Drawing.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')

function Get-UiThemeMode { return $script:testTheme }

function Read-UiConfig {
	if ( $script:linkSettings ) { return $script:linkSettings.Clone() }
	return @{ Folders = @(); EditorWorkspaces = @{}; HiddenGlobs = @('*.old'); AgentsUiRevision = 'fixture' }
}

function Save-SandboxConfig ($Data, $Path, $ExpectedHash) {

	if ( $script:linkSettings ) {
		Assert-Dialog ($ExpectedHash -ceq $script:linkSettings.AgentsUiRevision) 'Editor defaults used an outdated revision.'
		$script:linkSettings = $Data
		++$script:linkWrites
		return
	}

	if ( $script:writeFailure ) {
		throw $script:writeFailure
	}
	$script:saved = $Data.EditorWorkspaces['vscode']
}

function Save-UiMountChange ($Data) { $script:saved = $Data.HiddenGlobs -join '|' }

function Assert-Dialog ($Condition, [string]$Message) { if ( -not $Condition ) { throw $Message } }

function Get-DialogGeometry ($Form, $Editor, $Save, $Cancel) {
	return @($Form.Bounds, $Editor.RectangleToScreen($Editor.ClientRectangle),
		$Save.RectangleToScreen($Save.ClientRectangle), $Cancel.RectangleToScreen($Cancel.ClientRectangle)) -join '|'
}

function Test-EditorLinkPreference {

	$script:linkSettings = @{ Folders = @(); AgentsUiRevision = 'first' }
	$script:linkWrites   = 0
	$script:issue        = ''
	$timer               = [Windows.Forms.Timer]::new()

	try {
		$timer.Interval = 50
		$timer.Add_Tick({
			param( $sender, $eventArgs )
			$dialog = $script:workspaceDialog
			if ( -not $dialog -or -not $dialog.Visible ) { return }
			$sender.Stop()

			try {
				$dialog.Opacity = 0
				$option = $dialog.Tag.LocalFiles
				Assert-Dialog ($option.Checked -eq ($step -eq 'Disable')) 'Local links must start off and reflect the saved preference.'
				if ( $step -ne 'Unchanged' ) { $option.Checked = -not $option.Checked }
				if ( $step -eq 'Cancel' ) {
					$dialog.CancelButton.PerformClick()
					return
				}
				if ( $step -eq 'Enable' ) {
					$script:linkSettings.AgentsUiRevision = 'second'
					$script:linkSettings.EditorWorkspaces = @{ vscode = '/work/new' }
				}
				$dialog.AcceptButton.PerformClick()
				Assert-Dialog ($dialog.DialogResult -eq 'OK') 'Could not save just the local editor preference.'
			} catch {
				$script:issue = $_.Exception.Message
				$dialog.DialogResult = 'Cancel'
			}
		})

		foreach ( $step in 'Unchanged', 'Cancel', 'Enable', 'Disable' ) {
			$timer.Start()
			Show-UiWorkspaceDialog
			Assert-Dialog (-not $script:issue) $script:issue
			if ( $step -in 'Unchanged', 'Cancel' ) {
				Assert-Dialog ($script:linkWrites -eq 0) 'Editor defaults changed a preference without a save.'
			} else {
				Assert-Dialog ($script:linkSettings.OpenCodexFilesLocally -eq ($step -eq 'Enable')) 'The editor preference did not persist.'
				Assert-Dialog ($script:linkSettings.EditorWorkspaces.Count -eq 1 -and $script:linkSettings.EditorWorkspaces.vscode -ceq '/work/new') 'Saving a file preference replaced a concurrent folder edit.'
			}
		}
		Assert-Dialog ($script:linkWrites -eq 2) 'Expected one write per change to the editor preference.'
	} finally {
		$timer.Dispose()
		$script:linkSettings = $null
	}
}

function Test-FirstRunWindow {

	function Start-UiWorkspaceSetup { ++$script:setupRequests }
	$script:setupRequests = 0
	$script:setupClose = [Threading.AutoResetEvent]::new($false)
	$script:showWindow = [Threading.AutoResetEvent]::new($false)
	$timer = [Windows.Forms.Timer]::new()

	try {
		$timer.Interval = 80
		$timer.Add_Tick({
			param( $sender, $eventArgs )
			$welcome = [Windows.Forms.Application]::OpenForms['WorkspaceSetup']
			if ( -not $welcome ) { return }
			$sender.Stop()
			if ( $operatorClick ) { $welcome.AcceptButton.PerformClick() }
			else { [void]$script:setupClose.Set() }
		})
		foreach ( $operatorClick in $false, $true ) {
			$timer.Start()
			Show-UiFirstRun
			Assert-Dialog ($script:setupRequests -eq [int]$operatorClick) 'Only choosing Set up workspace should start provisioning.'
		}
	} finally {
		$timer.Dispose()
		$script:setupClose.Dispose()
		$script:showWindow.Dispose()
	}
}

function Test-PublisherDialog {

	$url     = 'https://downloads.example.invalid/' + ('artifacts/' * 15) + 'build'
	$entries = foreach ( $package in 'A', 'B' ) {
		[pscustomobject]@{
			Name = "Fixture $package"; Latest = '1.0.1'; AgeText = '2 hours'; IsRecent = $true
			IsPublisherTrustRequired = $true
			Artifacts = @([pscustomobject]@{ Url = "$url-$package"; Size = 8192; ETag = "fixture-$package" })
		}
	}
	$timer        = [Windows.Forms.Timer]::new()
	$script:issue = ''

	try {
		$timer.Interval = 50
		$timer.Add_Tick({
			param( $sender, $eventArgs )
			$dialog = $script:recentUpdateDialog

			if ( -not $dialog -or -not $dialog.Visible ) { return }
			$sender.Stop()

			try {
				$dialog.Opacity = 0
				$area        = [Windows.Forms.Screen]::GetWorkingArea( $dialog )
				$viewport    = $dialog.Controls.Find( 'UpdateViewport', $true )[0]
				$body        = $viewport.Controls['UpdateContent']
				$summary     = $body.GetControlFromPosition( 0, 0 )
				$files       = $body.Controls.Find( 'PublisherFileDetails', $true )[0]
				$install     = $dialog.Controls.Find( 'ConfirmRecentSoftware', $true )[0]
				$cancel      = $dialog.CancelButton
				$constrained = [Drawing.Rectangle]::new( $area.Left, $area.Top, 320, 260 )
				Assert-Dialog ($area.Contains( $dialog.Bounds ) -and $dialog.MinimumSize.Height -gt 0) 'The update prompt must fit its monitor on first opening.'

				foreach ( $workArea in $area, $constrained, $area ) {
					Set-UiUpdateDialogSize $dialog $workArea
					$dialog.PerformLayout()
					[Windows.Forms.Application]::DoEvents()
					Assert-Dialog ($workArea.Contains( $dialog.Bounds )) 'Update prompt exceeds the working area.'
					Assert-Dialog (-not $viewport.HorizontalScroll.Visible) 'Update prompt scrolls horizontally.'
					$client = $dialog.RectangleToScreen( $dialog.ClientRectangle )
					$footer = $install.PointToScreen( [Drawing.Point]::Empty )

					foreach ( $button in $install, $cancel ) {
						Assert-Dialog ($client.Contains( $button.Parent.RectangleToScreen( $button.Bounds ) )) 'An update action is clipped.'
					}
					$required = $summary.GetPreferredSize( [Drawing.Size]::new( $summary.Width, 0 ) )
					Assert-Dialog ($required.Height -le $summary.Height) 'The update instructions are clipped.'
					Assert-Dialog ($files.ClientSize.Height -ge 4 * $files.Font.Height -and $files.Width -le $viewport.ClientSize.Width) 'Publisher download details are clipped.'

					if ( $workArea -eq $constrained ) {
						Assert-Dialog $viewport.VerticalScroll.Visible 'A short work area must scroll the update details.'
						$viewport.ScrollControlIntoView( $files )
						$visible = $viewport.RectangleToScreen( $viewport.ClientRectangle )
						Assert-Dialog ($visible.IntersectsWith( $files.RectangleToScreen( $files.ClientRectangle ) )) 'The publisher files must be reachable by scrolling.'
						Assert-Dialog ($footer -eq $install.PointToScreen( [Drawing.Point]::Empty )) 'Scrolling publisher files moved the install action.'
					}
				}
				Assert-Dialog ($files.ReadOnly -and $files.Text.Contains( "$url-A" ) -and $files.Text.Contains( 'ETag fixture-B' )) 'The complete publisher identities must remain available to copy.'
				Assert-Dialog ($cancel -eq $dialog.AcceptButton) 'Update confirmation must default to Cancel.'
				$cancel.PerformClick()
			} catch {
				$script:issue = $_.Exception.Message
				$dialog.DialogResult = 'Cancel'
			}
		})
		$timer.Start()
		$approved = Confirm-UiSoftwareUpdates $entries
		Assert-Dialog (-not $approved) 'Cancel approved an update.'
		Assert-Dialog (-not $script:issue) $script:issue
	} finally {
		$timer.Dispose()
	}
}

$script:form               = [Windows.Forms.Form]::new()
$script:form.Opacity       = 0
$script:form.ShowInTaskbar = $false
$script:form.Show()
$script:configPath = 'fixture'

try {
	foreach ( $scale in 1.0, 1.5, 2.0 ) {
		$base          = [Drawing.SystemFonts]::MessageBoxFont
		$script:uiFont = [Drawing.Font]::new($base.FontFamily, $base.Size * $scale, $base.Style)

		try {
			$script:testTheme = if ( $scale -eq 1.0 ) { 'Light' } else { 'Dark' }
			Test-FirstRunWindow
			Test-PublisherDialog
			Test-EditorLinkPreference

			foreach ( $case in 'Workspace', 'Short workspace', 'Minimum workspace', 'Exclusions', 'Narrow exclusions' ) {
				$script:testTheme = if ( $scale -eq 1.0 ) { 'Light' } else { 'Dark' }
				$script:saved     = $script:issue = $script:writeFailure = ''
				$timer            = [Windows.Forms.Timer]::new()

				try {
					$timer.Interval = 50
					$timer.Add_Tick({
						param($sender, $eventArgs)
						$dialog = [Windows.Forms.Application]::OpenForms | Where-Object Modal | Select-Object -First 1

						if ( -not $dialog ) { return }

						$sender.Stop()

						try {
							$dialog.Opacity = 0
							$workspace      = $case -like '*workspace'

							if ( $case -eq 'Short workspace' ) {
								$dialog.ClientSize = [Drawing.Size]::new(360, 320)
							}

							if ( $case -eq 'Minimum workspace' ) {
								$dialog.Size = $dialog.MinimumSize
							}

							if ( $case -eq 'Narrow exclusions' ) {
								$dialog.Width = $dialog.MinimumSize.Width
							}
							$dialog.PerformLayout()
							[Windows.Forms.Application]::DoEvents()
							$editor   = if ( $workspace ) { $dialog.Tag.Choices['vscode'] } else { $dialog.Tag.Patterns }
							$feedback = $dialog.Tag.Feedback
							$save     = $dialog.AcceptButton
							$cancel   = $dialog.CancelButton

							if ( $workspace ) {
								$workspaceLayout = $dialog.Controls['WorkspaceLayout']
								$fields          = $dialog.Tag.Fields
								$viewport        = $fields.Parent
								$hint            = $fields.Controls['WorkspaceHint']
								$first           = $dialog.Tag.Choices['grok-build']
								if ( $case -ne 'Workspace' ) {
									# Programmatic sizing does not send the native end-of-resize event.
									$first.Select(1, 2)
									$flags = [Reflection.BindingFlags]'NonPublic,Instance'
									$dialog.GetType().GetMethod('OnResizeEnd', $flags).Invoke($dialog, @([EventArgs]::Empty))
									Assert-Dialog ($first.SelectionStart -eq 1 -and $first.SelectionLength -eq 2) 'Finishing a resize must preserve the active field selection.'
								}

								foreach ( $box in $dialog.Tag.Choices.Values ) {
									Assert-Dialog ( $box -is [AgentsWSL.ThemeChoiceBox] -and $box.DropDownStyle -eq 'DropDown' ) 'Linux folder choices must remain editable with a full focus outline.'
									if ( $box -eq $first ) { continue }
									Assert-Dialog ($box.SelectionLength -eq 0) 'Only the focused workspace field may highlight its initial path.'
								}
								Assert-Dialog ($dialog.FormBorderStyle -eq 'Sizable' -and -not $dialog.MinimumSize.IsEmpty -and
									$save.TabIndex -lt $cancel.TabIndex -and $save.Parent.GetNextControl($save, $true) -eq $cancel) 'Workspace resizing or the visible Save-to-Cancel keyboard order was lost.'
								Assert-Dialog (-not $viewport.HorizontalScroll.Visible) 'Workspace fields must fit the available width.'
								$option   = $dialog.Tag.LocalFiles
								$fileHint = $fields.Controls['CodexFileHint']
								Assert-Dialog ($option.TabStop -and $option.AccessibleDescription -eq $fileHint.Text -and
									$fileHint.Text.Contains('VS Code (AgentSubSystem)') -and $fileHint.Top -ge $option.Bottom + 4) 'Missing or overlapping Codex file guidance.'
								foreach ( $control in $option, $fileHint ) {
									$needed = $control.GetPreferredSize([Drawing.Size]::new($control.Width, 0))
									Assert-Dialog ($needed.Height -le $control.Height -and $control.Right -le $viewport.ClientSize.Width) 'The local file option or its guidance is clipped.'
								}
								if ( $case -eq 'Workspace' -and $dialog.Height -lt [Windows.Forms.Screen]::GetWorkingArea($dialog).Height ) {
									Assert-Dialog (-not $viewport.VerticalScroll.Visible) 'Opening SSH workspaces must fit all six fields when the display has room.'
								}
								Assert-Dialog ($hint -is [Windows.Forms.Label] -and $hint.Visible -and -not $hint.TabStop -and
									$hint.Top -lt $fields.Controls['Workspace_grok-build'].Top -and $hint.Text -like '*Linux folder*' -and
									-not $feedback.Visible) 'Workspace guidance must be visible static text above the choices, with no error field on entry.'
								$hintSize = [Windows.Forms.TextRenderer]::MeasureText($hint.Text, $hint.Font, [Drawing.Size]::new($hint.Width, 0),
									[Windows.Forms.TextFormatFlags]'WordBreak,NoPrefix')
								Assert-Dialog ($hintSize.Height -le $hint.Height -and $hint.Width -le $viewport.ClientSize.Width) 'The complete workspace hint must fit at the current width and font size.'
								$row       = $fields.GetRow($editor)
								$label     = $fields.GetControlFromPosition(0, $row - 1)
								$nextLabel = $fields.GetControlFromPosition(0, $row + 1)
								$labelGap  = $editor.Top - $label.Bottom
								$groupGap  = $nextLabel.Top - $editor.Bottom
								Assert-Dialog ($labelGap -ge 4 -and $groupGap -ge 12) "Workspace gaps measured $labelGap and $groupGap px. Field $($editor.Bounds) preferred $($editor.PreferredHeight) minimum $($editor.MinimumSize) margin $($editor.Margin) next $($nextLabel.Bounds). Rows $($fields.GetRowHeights() -join ',')."
								Assert-Dialog ($workspaceLayout.Padding.Left -ge 24 -and $workspaceLayout.Padding.Bottom -ge 20 -and
									$cancel.Left - $save.Right -ge 8 -and $save.Parent.Top - $feedback.Parent.Bottom -ge 12) 'Workspace edges or footer buttons are cramped.'
								Assert-Dialog ([Windows.Forms.Screen]::GetWorkingArea($dialog).Contains($dialog.Bounds)) 'Workspace dialog exceeds the display working area.'

								if ( $case -in 'Short workspace', 'Minimum workspace' ) {
									Assert-Dialog $viewport.VerticalScroll.Visible 'A short workspace window must scroll its fields.'
									$last = $dialog.Tag.Choices['claude']
									$viewport.ScrollControlIntoView($last)
									$savePosition = $save.PointToScreen([Drawing.Point]::Empty)
									$viewport.ScrollControlIntoView($editor)
									[void]$editor.Focus()
									Assert-Dialog ($save.PointToScreen([Drawing.Point]::Empty) -eq $savePosition) 'Scrolling workspace fields moved Save.'
								}
							}
							$geometry       = Get-DialogGeometry $dialog $editor $save $cancel
							$feedbackRegion = if ( $workspace ) { $feedback.Parent } else { $feedback }
							$rowBefore      = $feedbackRegion.Bounds
							$requiredLines  = if ( $workspace ) { 1 } else { 2 }
							Assert-Dialog ($editor.ClientSize.Height -ge $requiredLines * $editor.Font.Height) "Editor has $($editor.ClientSize.Height) pixels for $requiredLines lines of $($editor.Font.Height) pixels. Dialog $($dialog.Size), minimum $($dialog.MinimumSize), parent bounds $($editor.Parent.Bounds)."
							Assert-Dialog ($dialog.RectangleToScreen($dialog.ClientRectangle).Contains($save.RectangleToScreen($save.ClientRectangle))) 'Save is clipped.'

							if ( $workspace ) {
								$editor.Text = 'relative-folder'
							} else {
								$editor.Lines = [string[]]@('*.keep', 'bad/name')
							}
							$save.PerformClick()
							$dialog.PerformLayout()
							Assert-Dialog ($dialog.Visible -and $dialog.DialogResult -eq 'None' -and -not $script:saved) 'Invalid input closed the dialog or changed settings.'
							$after = Get-DialogGeometry $dialog $editor $save $cancel
							Assert-Dialog ($geometry -ceq $after -and $rowBefore -eq $feedbackRegion.Bounds) "Validation moved $case controls from $geometry to $after."
							Assert-Dialog ($editor.Focused -and $feedback.Visible -and $feedback.AccessibleName) 'Invalid entry has no focused field or accessible feedback.'

							if ( $workspace ) {
								Assert-Dialog ($hint.Visible -and $feedback.Text -like '*absolute Linux folder*' -and
									$editor.AccessibleDescription -ceq $feedback.Text) 'Workspace validation must identify the invalid field and preserve the instructions.'
								$editor.Text         = '/work/fixture'
								$script:writeFailure = 'Fixture save failure. ' * 35
								$save.PerformClick()
								Assert-Dialog ($dialog.Visible -and $feedback.Focused -and $feedback.Text.TrimEnd() -ceq $script:writeFailure.TrimEnd() -and
									$geometry -ceq (Get-DialogGeometry $dialog $editor $save $cancel)) 'A long save error was lost or moved the controls.'
								$script:writeFailure = ''
							} else {
								Assert-Dialog ($feedback.Text -like '*255 characters*' -and $editor.SelectedText -ceq 'bad/name') 'Filename validation did not identify the invalid line.'
								$notice = $dialog.Controls.Find('ExclusionRestartNotice', $true)[0]

								foreach ( $label in $feedback, $notice ) {
									$required = [Windows.Forms.TextRenderer]::MeasureText($label.Text, $label.Font, [Drawing.Size]::new($label.ClientSize.Width, 32767), [Windows.Forms.TextFormatFlags]'WordBreak,NoPrefix,TextBoxControl')
									Assert-Dialog ($label.Visible -and $required.Height -le $label.ClientSize.Height) 'Filename instructions or the restart notice are clipped.'
								}
								$editor.Lines = [string[]]@('*.keep', '*.new')
							}
							$save.PerformClick()
							Assert-Dialog ($dialog.DialogResult -eq 'OK') 'Corrected input could not be saved.'
						} catch {
							$script:issue = $_.Exception.Message
							$dialog.DialogResult = 'Cancel'
						}
					})
					$timer.Start()

					if ( $case -like '*workspace' ) {
						Show-UiWorkspaceDialog
					} else {
						Edit-UiFilenameExclusions
					}
				} finally {
					$timer.Dispose()
				}

				if ( $script:issue ) {
					throw "$case at ${scale}x: $script:issue"
				}
				$expected = if ( $case -like '*workspace' ) { '/work/fixture' } else { '*.keep|*.new' }
				Assert-Dialog ($script:saved -ceq $expected) 'Corrected settings did not persist.'
			}
		} finally {
			$script:uiFont.Dispose()
		}
	}
	'PASS  Workspace and filename validation preserve dialog, editor, Save and Cancel bounds through invalid input and a successful retry, including narrow exclusions and large text.'
	'PASS  Local Codex files are opt-in. Save preserves concurrent defaults and Cancel does not write.'
	'PASS  Publisher download confirmations fit compact work areas at three text sizes and keep the full file details and both actions accessible.'
} finally {
	$script:form.Dispose()
}
