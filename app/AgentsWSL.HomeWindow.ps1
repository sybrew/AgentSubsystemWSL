# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Home uses the same verified Linux launch path as the notification-area menu.
. (Join-Path $PSScriptRoot 'AgentsWSL.ExplorerMenu.ps1')
$script:homeAppTiles      = @()
$script:homeReady         = $false
$script:homeRefreshButton = $null
$script:workspaceDialog   = $null

function Update-UiHomeAvailability {
	param([bool]$Ready)

	$script:homeReady = $Ready

	if ( $script:homeRefreshButton ) {
		$cancel = $script:pendingSshLaunches.Count -gt 0 -and $script:protectionState -eq 'Checking'
		$script:homeRefreshButton.CancelPending = $cancel
		$script:homeRefreshButton.Enabled       = $cancel -or -not $script:homeProbe
	}
	$protected = $Ready -and (Test-UiProtectionReady)
	$idle      = $Ready -and $script:protectionState -eq 'Idle'

	foreach ( $tile in $script:homeAppTiles ) {
		$app                     = $tile.Launch.Tag
		$profileIssue            = $script:homeProfileIssues[[string]$app.Command]
		$waitable                = $idle -or ($Ready -and $app.Section -eq 'IDE over SSH' -and $script:protectionState -eq 'Checking')
		$available               = $true -eq $app.Available -or ($idle -and $null -eq $app.Available)
		$pending                 = $script:pendingSshLaunches.ContainsKey([string]$app.Command) -or $script:editorLaunchJobs.ContainsKey([string]$app.Command)
		$hadLaunchFocus          = $tile.Launch.Focused
		$tile.Launch.IsLaunching = $pending
		$tile.Launch.Enabled     = $Ready -and ($pending -or (($protected -or $waitable) -and $available -and -not $profileIssue))
		$caption                 = [string]$app.Description

		if ( $app.Section -ceq 'IDE' -and (Test-AgentsHeadless $script:config) ) {
			$tile.Launch.Enabled = $false
			$caption = 'Linux GUI apps are off in WSL resources.'
			$profileIssue = $null
		} elseif ( $profileIssue ) {
			$caption = 'Profile needs repair'
		} elseif ( -not $tile.Setup -and $false -eq $app.Available ) {
			$caption = 'Not installed in WSL'
		}

		if ( $tile.Setup ) {
			$action = $app.SetupAction
			$status = [string]$app.SetupStatus

			if ( $action -ceq 'CliGuide' -and $false -ne $app.Available ) {
				$action = $null
				$status = ''
			}

			if ( $status ) {
				$caption = $status
			}
			$primary = switch -CaseSensitive ($action) {
				'DesktopGuide' { 'DesktopInstall' }
				'CliGuide' { 'CliInstall' }
				'EnrollDesktop' { 'EnrollDesktop' }
			}
			$hadSetupFocus                    = $tile.Setup.Focused -or $tile.Info.Focused
			$tile.Setup.Tag                   = $primary
			$tile.Setup.Text                  = if ( $primary -ceq 'EnrollDesktop' ) { 'Set up SSH' } else { 'Install' }
			$tile.Setup.AccessibleName        = $app.Name + ' - ' + $tile.Setup.Text
			$help = if ( $status ) {
				$status
			} elseif ( $primary -ceq 'DesktopInstall' ) {
				'Install the Windows app to enable SSH launch.'
			} elseif ( $primary -ceq 'CliInstall' ) {
				'Install Claude Code in the agents workspace.'
			}
			$tile.Setup.AccessibleDescription = $help
			$tile.Setup.Enabled               = [bool]$primary -and ($primary -ceq 'DesktopInstall' -or $protected -or $idle)
			$tile.Info.Tag                    = if ( $action -ceq 'EnrollDesktop' ) { 'DesktopGuide' } else { $action }
			$tile.Info.AccessibleDescription  = $help
			$tile.Info.Enabled                = [bool]$primary
		}

		if ( $caption -cin @('Command line', 'Desktop editor', 'Linux terminal') ) {
			$caption = ''
		}

		if ( $tile.Setup ) {
			if ( $tile.Launch.Enabled -and -not $status ) {
				$caption = ''
			}
			$tile.Card.SetContent($caption.Trim(), [bool]$primary)

			if ( $hadSetupFocus -and -not $primary -and $tile.Launch.Enabled ) {
				[void]$tile.Launch.Focus()
			} elseif ( $hadLaunchFocus -and -not $tile.Launch.Enabled ) {
				if ( $tile.Setup.CanFocus ) {
					[void]$tile.Setup.Focus()
				} elseif ( $tile.Info.CanFocus ) {
					[void]$tile.Info.Focus()
				}
			}
		} else {
			$tile.Card.SetContent($caption.Trim(), $false)
		}
		$tile.Card.SetDetail([string]$profileIssue)
		$tile.Launch.AccessibleDescription = if ( $pending ) {
			'Opening ' + $app.Name
		} elseif ( $profileIssue ) {
			$profileIssue
		} elseif ( $tile.Setup ) {
			$tile.Setup.AccessibleDescription
		} else {
			$tile.Caption.Text
		}
	}
	$message = [string]$script:homeCheckMessage
	$kind    = 'Info'

	if ( -not $Ready ) {
		$message = if ( $script:mountBusy -or $script:wslShutdownJob -or $script:workspacePowerJob ) { '' } else { 'Review folder access before launching apps.' }
	} elseif ( $script:protectionState -in @('Checking', 'Failed') ) {
		$message = $script:protectionMessage
		$kind    = if ( $script:protectionState -eq 'Failed' ) { 'Error' } else { 'Busy' }
	} elseif ( $script:homeProbe ) {
		$kind = 'Busy'
	} elseif ( $script:homeCheckFailed ) {
		$kind = 'Error'
	} elseif ( $script:homeProfileIssues.Count ) {
		$message = 'An editor profile needs repair.'
		$kind = 'Warning'
	}
	$script:homeStatusText = $message
	$script:homeStatusKind = $kind
	Update-UiExplorerDiscoveryStatus
	Update-UiHomeStatus
}

function Get-UiAntigravityIconPath {
	try {
		return Get-AgentsNativeAntigravityExecutable
	} catch {
		return $null
	}
}

function Get-UiHomeIconSource ( [string] $Command ) {

	try {
		switch -CaseSensitive ( $Command ) {
			{ $_ -in 'grok-build', 'ssh:grok-build' } { return Get-AgentsSshEditorExecutable -App 'grok-build' }
			'ssh:vscode'                              { return Get-AgentsSshEditorExecutable -App 'vscode' }
			{ $_ -in 'antigravity', 'agy' }           { return Get-UiAntigravityIconPath }
			{ $_ -in 'codex', 'ssh:codex' }           { return 'shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App' }
			'grok' {
				$grok = Get-Command 'grok.exe' -CommandType Application -ErrorAction SilentlyContinue

				if ( $grok ) { return $grok.Source }
			}
		}
	} catch {
		# A missing Windows client leaves the tile's editor or terminal symbol in place.
		return $null
	}
}

function Set-UiHomeIcon ( $Button, $App ) {

	$source = Get-UiHomeIconSource $App.Command
	$logo   = $null

	if ( $source -like 'shell:AppsFolder\*' ) {
		# Resolve the current package version on refresh, outside the paint loop.
		try {
			$shell  = New-Object -ComObject Shell.Application
			$item   = $shell.NameSpace( 'shell:AppsFolder' ).ParseName( $source.Split( '\' )[-1] )
			$folder = $item.ExtendedProperty( 'System.AppUserModel.PackageInstallPath' )
			$path   = $item.ExtendedProperty( 'System.Tile.SmallLogoPath' )

			if ( $folder -and $path ) {
				$logo = [IO.Path]::Combine( $folder, $path )
			}
		} catch {
			# The registered shell icon still works without package metadata.
		}
	}
	$Button.Configure( $App.Kind, $source, $logo )
}

function New-UiHomeTile {
	param($App)

	$button      = New-Object AgentsWSL.HomeAppButton
	$button.Name = 'LaunchApp_' + $App.Command
	$button.Text = [string]$App.Name
	Set-UiHomeIcon $button $App
	$button.UseMnemonic    = $false
	$button.AccessibleName = 'Launch ' + $App.Name
	$button.AutoSize       = $false
	$button.AutoEllipsis   = $true
	$button.Dock           = 'Fill'
	$button.Add_Click({ param($sender, $eventArgs) Start-UiAgent ([string]$sender.Tag.Command) })
	$setup        = $info = $null
	$widestAction = ''

	if ( $App.Command -cin @('claude', 'ssh:claude') -and
		(($App -is [Collections.IDictionary] -and $App.Contains('SetupAction')) -or $App.PSObject.Properties['SetupAction']) ) {
		$widestAction        = if ( $App.Command -ceq 'ssh:claude' ) { 'Set up SSH' } else { 'Install' }
		$setup               = New-UiButton 'Install' ('SetupApp_' + $App.Command)
		$info                = New-UiButton 'Info' ('InfoApp_' + $App.Command)
		$info.AccessibleName = $App.Name + ' - Info'
		$setup.Add_Click({ param($sender, $eventArgs) Invoke-UiAppSetup ([string]$sender.Tag) })
		$info.Add_Click({ param($sender, $eventArgs) Invoke-UiAppSetup ([string]$sender.Tag) })
	}
	$card                = [AgentsWSL.HomeActionTile]::new($button, $setup, $info, $widestAction)
	$card.AccessibleRole = 'Grouping'
	$card.AccessibleName = $App.Name
	$card.Dock           = 'Fill'

	return @{ Container = $card; Launch = $button; Caption = $card.Status; Setup = $setup; Info = $info; Card = $card }
}

function Refresh-UiHomeApps {
	param([switch]$RefreshIcons)

	$showMissing                    = $script:config['ShowMissingApps'] -ne $false
	$script:showMissingApps.Checked = $showMissing
	$catalog                        = @(Get-UiHomeApps)
	# The built-in Shell uses an empty command. Keep it last as new launchers are added.
	$apps = @($catalog | Where-Object { $showMissing -or -not $_.Missing } |
		Sort-Object { -not $_.Command }, { $_.Name }, { $_.Command })
	$existing = @{}

	foreach ( $tile in $script:homeAppTiles ) {
		$existing[[string]$tile.Launch.Tag.Command] = $tile
	}
	$groups = @{}

	foreach ( $key in $script:homeSections.Keys ) {
		$groups[$key] = [Collections.Generic.List[AgentsWSL.HomeActionTile]]::new()
	}
	$tiles = @(foreach ( $app in $apps ) {
		$key  = [string]$app.Command
		$tile = $existing[$key]

		if ( $tile -and $tile.Launch.Tag.Kind -ceq $app.Kind -and $tile.Launch.Tag.Name -ceq $app.Name ) {
			$existing.Remove($key)

			if ( $RefreshIcons ) {
				Set-UiHomeIcon $tile.Launch $app
			}
		} else {
			$tile = New-UiHomeTile $app

			if ( $script:uiThemeMode ) {
				[AgentsWSL.AppTheme]::Apply($tile.Container, ($script:uiThemeMode -eq 'Dark'))
			}
		}
		$tile.Launch.Tag = $app
		$groups[$app.Section].Add($tile.Container)
		$tile
	})
	$changed = @(foreach ( $key in $groups.Keys ) {
		if ( -not $script:homeSections[$key].HasTiles($groups[$key].ToArray()) ) {
			$key
		}
	})

	if ( $changed.Count ) {
		# Only sections whose membership changed need a layout pass.
		$focused = $null

		if ( $script:homeAppGrid.ContainsFocus ) {
			foreach ( $tile in $script:homeAppTiles ) {
				if ( $tile.Launch.Focused ) {
					$focused = $tile.Launch
					break
				}

				if ( $tile.Setup -and $tile.Setup.Focused ) {
					$focused = $tile.Setup
					break
				}

				if ( $tile.Info -and $tile.Info.Focused ) {
					$focused = $tile.Info
					break
				}
			}
		}
		$script:homeAppGrid.SuspendLayout()

		foreach ( $key in $changed ) {
			$script:homeSections[$key].SuspendLayout()
		}

		try {
			foreach ( $key in $changed ) {
				$section = $script:homeSections[$key]
				$section.SetTiles($groups[$key].ToArray())
				$section.Visible = $groups[$key].Count -gt 0
			}

			foreach ( $old in $existing.Values ) {
				$old.Container.Dispose()
			}
		} finally {
			foreach ( $key in $changed ) {
				$script:homeSections[$key].ResumeLayout($true)
			}
			$script:homeAppGrid.ResumeLayout($true)
		}

		if ( $focused -and -not $focused.Focused ) {
			if ( $focused.IsDisposed ) {
				[void]$script:showMissingApps.Focus()
			} else {
				[void]$focused.Focus()
			}
		}
	}
	$script:homeAppTiles = $tiles
	Update-UiExplorerMenu $catalog
	Update-UiHomeAvailability $script:homeReady
}

function Set-UiHomeDialogTheme ([bool]$Dark) {
	foreach ( $dialog in $script:workspaceDialog, $script:explorerDialog, $script:restrictionsDialog ) {
		if ( $dialog -and -not $dialog.IsDisposed ) {
			$dialog.DarkTitleBar = $Dark
			[AgentsWSL.AppTheme]::Apply($dialog, $Dark)
		}
	}
}

function Show-UiWorkspaceDialog {

	$dialog                 = New-Object AgentsWSL.MonitorAwareForm
	$script:workspaceDialog = $dialog

	try {
		Initialize-UiHomeDialog $dialog 'SSH workspaces'
		$dialog.ClientSize = [Drawing.Size]::new(464, 440)
		$layout            = New-UiHomeDialogLayout
		$layout.Name       = 'WorkspaceLayout'
		# Keep feedback and actions visible when a small display needs to scroll the fields.
		$viewport            = [Windows.Forms.Panel]::new()
		$viewport.Dock       = 'Fill'
		$viewport.Margin     = [Windows.Forms.Padding]::Empty
		$viewport.AutoScroll = $true
		Add-UiLine $layout $viewport -Fill
		$dialog.Controls.Add($layout)
		$fields              = New-Object Windows.Forms.TableLayoutPanel
		$fields.Dock         = 'Top'
		$fields.AutoSize     = $true
		$fields.AutoSizeMode = 'GrowAndShrink'
		$fields.ColumnCount  = 1
		[void]$fields.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 100))
		$viewport.Controls.Add($fields)
		$config       = Read-UiConfig
		$clients      = [ordered]@{ 'grok-build' = 'Grok Build'; antigravity = 'Antigravity'; vscode = 'VS Code'; codex = 'Codex desktop'; claude = 'Claude desktop' }
		$choices      = [ordered]@{}
		$saved        = $config['EditorWorkspaces']
		$intro        = New-UiLabel 'For each app, type or choose the Linux folder to open.'
		$intro.Name   = 'WorkspaceHint'
		$intro.Dock   = 'Top'
		$intro.Margin = [Windows.Forms.Padding]::new(0, 0, 0, 16)
		Add-UiLine $fields $intro

		foreach ( $client in $clients.GetEnumerator() ) {
			$label        = New-UiLabel $client.Value
			$label.Margin = [Windows.Forms.Padding]::new(0, 0, 0, 4)
			Add-UiLine $fields $label
			$box                = [Windows.Forms.ComboBox]::new()
			$box.Name           = 'Workspace_' + $client.Key
			$box.AccessibleName = $client.Value + ' Linux folder'
			$box.Dock           = 'Fill'
			$box.Margin         = [Windows.Forms.Padding]::new(0, 0, 0, 12)
			$box.DropDownStyle  = 'DropDown'
			$default            = Get-AgentsRemoteWorkspace @{} $client.Key
			$current            = if ( $saved -is [Collections.IDictionary] -and $saved.Contains($client.Key) ) { [string]$saved[$client.Key] } else { $default }

			foreach ( $path in @($current, $default) + @($config.Folders | ForEach-Object { $_.Mount }) ) {
				if ( $path -and -not $box.Items.Contains($path) ) {
					[void]$box.Items.Add($path)
				}
			}
			$box.Tag = $box.Text = $current
			$choices[$client.Key] = $box
			Add-UiLine $fields $box
		}
		# Reserve space for validation. A long error can scroll without moving Save.
		$errorArea               = [Windows.Forms.Panel]::new()
		$errorArea.Height        = 2 * $dialog.Font.Height + 4
		$errorArea.Anchor        = 'Left,Right'
		$errorArea.Margin        = [Windows.Forms.Padding]::new(0, 4, 0, 0)
		$feedback                = [Windows.Forms.RichTextBox]::new()
		$feedback.Name           = 'WorkspaceFeedback'
		$feedback.AccessibleName = 'Workspace error'
		$feedback.ReadOnly       = $feedback.Multiline = $feedback.WordWrap = $true
		$feedback.DetectUrls     = $false
		$feedback.BorderStyle    = 'None'
		$feedback.ScrollBars     = 'Vertical'
		$feedback.Dock           = 'Fill'
		$feedback.Visible        = $false
		$errorArea.Controls.Add($feedback)
		Add-UiLine $layout $errorArea
		$actions               = New-UiHomeDialogActions
		$cancel                = New-UiButton 'Cancel' 'CancelWorkspaces'
		$cancel.DialogResult   = 'Cancel'
		$save                  = New-UiButton 'Save' 'SaveWorkspaces'
		$save.Add_Click({
			param($sender, $eventArgs)
			$owner         = $sender.FindForm()
			$fields        = $owner.Tag
			$invalidChoice = $null

			try {
				$next    = @{}
				$changed = $false

				foreach ( $id in $fields.Choices.Keys ) {
					$choice = $fields.Choices[$id]

					try {
						$next[$id] = Get-AgentsWorkspacePath $choice.Text
					} catch {
						$choice.AccessibleDescription = $_.Exception.Message
						$invalidChoice                = $choice
						throw
					}
					$choice.AccessibleDescription = ''

					if ( $next[$id] -cne $choice.Tag ) {
						$changed = $true
					}
				}

				if ( -not $changed ) {
					$owner.DialogResult = 'OK'
					return
				}

				$config = $fields.Config
				$config['EditorWorkspaces'] = $next
				Save-SandboxConfig $config $script:configPath -ExpectedHash $config.AgentsUiRevision
				$script:config = $config
			} catch {
				$fields.Feedback.Text    = $_.Exception.Message
				$fields.Feedback.Visible = $true

				if ( $invalidChoice ) {
					[void]$invalidChoice.Focus()
				} else {
					[void]$fields.Feedback.Focus()
				}

				return
			}
			$owner.DialogResult = 'OK'
		})

		Set-UiHomeDialogActionStyle $cancel -Trailing
		Set-UiHomeDialogActionStyle $save
		# The footer lays out from right to left. Tab follows the visible order.
		$save.TabIndex   = 0
		$cancel.TabIndex = 1
		$actions.Controls.AddRange(@($cancel, $save))
		Add-UiLine $layout $actions
		$dialog.Tag   = @{ Choices = $choices; Config = $config; Feedback = $feedback; Fields = $fields }
		$fitWorkspace = {
			param($owner, $eventArgs)
			$area        = [Windows.Forms.Screen]::GetWorkingArea($owner)
			$owner.Width = [Math]::Min($owner.Width, $area.Width)
			$layout      = $owner.Controls['WorkspaceLayout']
			$space       = [Drawing.Size]::new([Math]::Max(1, $owner.ClientSize.Width - $layout.Padding.Horizontal), 0)
			$fields      = $owner.Tag.Fields

			foreach ( $box in $owner.Tag.Choices.Values ) {
				# The native combo box fixes its edit height when its handle and font are ready.
				$row          = $fields.RowStyles[$fields.GetRow($box)]
				$row.SizeType = 'Absolute'
				$row.Height   = $box.PreferredHeight + $box.Margin.Vertical
			}
			$fieldsHeight = $fields.GetPreferredSize($space).Height
			$errorArea    = $owner.Tag.Feedback.Parent
			$actions      = $owner.AcceptButton.Parent
			$footer       = $errorArea.Height + $errorArea.Margin.Vertical + $actions.GetPreferredSize($space).Height + $actions.Margin.Vertical
			$chrome       = $owner.Size - $owner.ClientSize
			$height       = $fieldsHeight + $layout.Padding.Vertical + $footer + $chrome.Height
			# Keep both footer actions and one editable row reachable when resizing by hand.
			$minWidth     = $actions.GetPreferredSize([Drawing.Size]::Empty).Width + $layout.Padding.Horizontal + $chrome.Width
			$minHeight    = 3 * $owner.Font.Height + $layout.Padding.Vertical + $footer + $chrome.Height
			$owner.MinimumSize = [Drawing.Size]::new([Math]::Min($minWidth, $area.Width), [Math]::Min($minHeight, $area.Height))
			$owner.Height = [Math]::Min($height, $area.Height)
			$owner.Left   = [Math]::Max($area.Left, [Math]::Min($owner.Left, $area.Right - $owner.Width))
			$owner.Top    = [Math]::Max($area.Top, [Math]::Min($owner.Top, $area.Bottom - $owner.Height))
		}
		$dialog.Add_Load($fitWorkspace)
		$dialog.Add_MonitorMetricsChanged($fitWorkspace)
		$clearInactiveSelection = {
			param($owner, $eventArgs)

			# Windows selects all text in editable combos on creation and interactive resize.
			foreach ( $box in $owner.Tag.Choices.Values ) {
				if ( $box -ne $owner.ActiveControl -and -not $box.ContainsFocus ) { $box.Select(0, 0) }
			}
		}
		$dialog.Add_Shown($clearInactiveSelection)
		$dialog.Add_ResizeEnd($clearInactiveSelection)
		$dialog.AcceptButton  = $save
		$dialog.CancelButton  = $cancel
		$dialog.ActiveControl = $choices['grok-build']
		Set-UiHomeDialogTheme ((Get-UiThemeMode) -eq 'Dark')
		[void]$dialog.ShowDialog($script:form)
	} finally {
		$script:workspaceDialog = $null
		$dialog.Dispose()
	}
}

function Update-UiWorkspacePowerMenu ($Menu) {

	$state = Get-UiWorkspacePowerState
	$menu.Items['Start'].Available   = $state -ceq 'Offline'
	$menu.Items['Stop'].Available    = $state -ceq 'Online'
	$menu.Items['Restart'].Available = $state -ceq 'Online'
	$status = $menu.Items['Status']
	$status.Text      = if ( $state -ceq 'Busy' ) { 'Workspace is busy' } else { 'Workspace status unavailable' }
	$status.Available = $state -cnotin @('Online', 'Offline')
}

function New-UiWorkspacePowerButton ( $HeightReference ) {

	$button      = [AgentsWSL.HomeToolbarButton]::new( $HeightReference, $true )
	$button.Name = 'HomePower'
	$menu                  = [Windows.Forms.ContextMenuStrip]::new()
	$menu.Name             = 'WorkspacePowerMenu'
	$menu.AccessibleName   = 'Workspace power options'
	$menu.ShowImageMargin  = $false

	foreach ( $entry in ([ordered]@{ Start = '&Start agents'; Stop = 'Shut &down agents'; Restart = '&Restart agents' }).GetEnumerator() ) {
		$item      = $menu.Items.Add($entry.Value)
		$item.Name = $entry.Key
		$item.Add_Click({
			param($sender, $eventArgs)
			try {
				Invoke-UiWorkspacePower $sender.Name
			} catch {
				Show-UiError $_.Exception.Message -Failure $_
			}
		})
	}
	$status         = $menu.Items.Add('Workspace status unavailable')
	$status.Name    = 'Status'
	$status.Enabled = $false
	$menu.Add_Opening({
		param($sender, $eventArgs)
		try {
			[AgentsWSL.AppTheme]::ApplyMenu($sender, ((Get-UiThemeMode) -ceq 'Dark'))
			Update-UiWorkspacePowerMenu $sender
			$eventArgs.Cancel = $false
		} catch {
			$eventArgs.Cancel = $true
			Show-UiError $_.Exception.Message -Failure $_
		}
	})
	$button.ContextMenuStrip = $menu
	$open = {
		param($sender, $eventArgs)
		$sender.ContextMenuStrip.Show($sender, [Drawing.Point]::new($sender.Width, $sender.Height), 'BelowLeft')
	}
	$button.Add_Click($open)
	$button.Add_PreviewKeyDown({
		param($sender, $eventArgs)
		if ( $eventArgs.KeyCode -eq 'Down' ) { $eventArgs.IsInputKey = $true }
	})
	$button.Add_KeyDown({
		param($sender, $eventArgs)
		if ( $eventArgs.KeyCode -eq 'Down' ) {
			$eventArgs.SuppressKeyPress = $true
			$sender.PerformClick()
		}
	})
	$button.Add_Disposed({
		param($sender, $eventArgs)
		$menu.Dispose()
	}.GetNewClosure())

	return $button
}

function New-UiHomeToolbar {

	$bar             = New-Object AgentsWSL.HomeToolbar
	$bar.Name        = 'HomeToolbar'
	$bar.ColumnCount = 3
	$bar.AutoSize    = $true
	$bar.Dock        = 'Fill'
	[void]$bar.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 100))
	[void]$bar.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('AutoSize'))
	[void]$bar.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('AutoSize'))
	# Keep Refresh and power together on the right while the named actions wrap.
	$actions              = New-Object Windows.Forms.FlowLayoutPanel
	$actions.Name         = 'HomeToolbarActions'
	$actions.AutoSize     = $true
	$actions.AutoSizeMode = 'GrowAndShrink'
	$actions.Dock         = 'Fill'
	$actions.Margin       = [Windows.Forms.Padding]::Empty
	$bar.Controls.Add($actions, 0, 0)
	$script:showMissingApps                       = [Windows.Forms.CheckBox]::new()
	$script:showMissingApps.Name                  = 'ShowMissingApps'
	$script:showMissingApps.Text                  = 'Show missing apps'
	$script:showMissingApps.AccessibleDescription = 'Include apps that still need installation.'
	$script:showMissingApps.AutoSize              = $true
	$script:showMissingApps.Anchor                = 'Left'
	$script:showMissingApps.Add_Click({
		param($sender, $eventArgs)
		try {
			$next = Read-UiConfig
			$next['ShowMissingApps'] = $sender.Checked
			$written = Save-SandboxConfig $next $script:configPath -ExpectedHash $next.AgentsUiRevision -PassThru

			# A local display preference is already reflected on Home. A pending
			# external edit or a changed mount receipt still needs reconciliation.
			if ( $script:settingsRevision -ceq $next.AgentsUiRevision ) {
				$script:settingsRevision = $written
			}
			$next.AgentsUiRevision = $written
			$script:config         = $next
		} catch {
			$sender.Checked = $script:config['ShowMissingApps'] -ne $false
			Show-UiError $_.Exception.Message -Failure $_

			return
		}
		Refresh-UiHomeApps
	})
	$actions.Controls.Add($script:showMissingApps)
	$contextMenu = New-UiButton 'Folder menu...' 'EditExplorerMenu'
	$contextMenu.AccessibleDescription = 'Choose apps for the File Explorer folder context menu.'
	$contextMenu.Add_Click({
		try {
			Show-UiExplorerMenu
		} catch {
			Show-UiError $_.Exception.GetBaseException().Message -Failure $_
		}
	})
	$actions.Controls.Add($contextMenu)
	$restrictions = New-UiButton 'Restrictions...' 'EditRestrictions'
	$restrictions.AccessibleDescription = 'Choose whether to block a predefined set of Git commands.'
	$restrictions.Add_Click({
		try {
			Show-UiRestrictionsDialog
		} catch {
			Show-UiError $_.Exception.Message -Failure $_ -Operation 'Open restrictions'
		}
	})
	$actions.Controls.Add($restrictions)
	$workspace = New-UiButton 'SSH workspaces...' 'EditSshWorkspaces'
	$workspace.Add_Click({
		try {
			Show-UiWorkspaceDialog
		} catch {
			Show-UiError $_.Exception.Message -Failure $_
		}
	})
	$actions.Controls.Add($workspace)
	$refresh                  = [AgentsWSL.HomeToolbarButton]::new( $workspace, $false )
	$refresh.Name             = 'RefreshHomeApps'
	$script:homeRefreshButton = $refresh
	$refresh.Add_Click({
		if ( $script:homeRefreshButton.CancelPending ) {
			Cancel-UiPendingLaunch
			return
		}

		if ( $script:homeProbe ) { return }

		if ( Test-UiCanLaunch ) {
			$script:explicitAppRefresh = $true
			$script:homeCheckKey       = $null
			Begin-UiProtectionMonitor -Retry
		} else {
			# Windows installation discovery is independent of permission to launch guest processes.
			$script:claudeDesktopState = $null
			Refresh-UiHomeApps -RefreshIcons
		}
		Start-UiAppCheck
	})
	$bar.Controls.Add($refresh, 1, 0)
	$bar.Controls.Add((New-UiWorkspacePowerButton $workspace), 2, 0)

	return $bar
}

function New-UiHomePage {

	$page = New-UiPage 'Home'
	Add-UiLine $page (New-UiHomeToolbar)
	$scroll              = New-Object Windows.Forms.Panel
	$scroll.Dock         = 'Fill'
	$scroll.AutoScroll   = $true
	$grid                = New-Object AgentsWSL.HomeLauncherGrid
	$grid.ColumnCount    = 1
	$grid.Dock           = 'Top'
	$grid.AutoSize       = $true
	$grid.AutoSizeMode   = 'GrowAndShrink'
	$grid.AccessibleName = 'Sandbox app launchers'
	[void]$grid.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 100))
	$script:homeSections = @{}

	foreach ( $kind in 'IDE over SSH', 'IDE', 'CLI' ) {
		$section                = New-Object AgentsWSL.HomeLauncherSection
		$section.Name           = 'HomeSection' + $kind.Replace(' ', '')
		$section.Visible        = $false
		$section.AccessibleName = $kind
		$section.AccessibleRole = 'Grouping'
		$section.TabIndex       = $script:homeSections.Count
		$section.Dock           = 'Fill'
		$section.AutoSize       = $true
		$section.AutoSizeMode   = 'GrowAndShrink'
		$section.Margin         = [Windows.Forms.Padding]::Empty
		$section.ColumnCount    = 2

		foreach ( $column in 0, 1 ) {
			[void]$section.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 50))
		}
		$heading      = New-UiLabel $kind
		$heading.Font = [Drawing.Font]::new($script:uiFont, [Drawing.FontStyle]::Bold)
		$heading.Add_Disposed({ param($sender, $eventArgs) $sender.Font.Dispose() })
		$heading.Margin = [Windows.Forms.Padding]::new(6, 10, 6, 2)
		$section.Controls.Add($heading, 0, 0)
		$section.SetColumnSpan($heading, 2)
		Add-UiLine $grid $section
		$script:homeSections[$kind] = $section
	}
	$scroll.Controls.Add($grid)
	Add-UiLine $page $scroll -Fill
	$script:homeAppGrid  = $grid
	$script:homeAppTiles = @()
	Refresh-UiHomeApps
}
