# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Home and the notification area use the same verified Linux launch path.
. (Join-Path $PSScriptRoot 'AgentsWSL.ExplorerMenu.ps1')
$script:homeAppTiles          = @()
$script:homeReady             = $false
$script:addingLaunchConfig    = $null
$script:homeRefreshButton     = $null
$script:workspaceDialog       = $null
$script:namedWorkspacesDialog = $null
$script:workspaceSelector     = $null

function Update-UiHomeAvailability {
	param([bool]$Ready)

	$script:homeReady = $Ready

	if ( $script:homeRefreshButton ) {
		$cancel = $script:pendingSshLaunches.Count -gt 0 -and ($script:protectionState -eq 'Checking' -or $script:bootScan)
		$script:homeRefreshButton.CancelPending = $cancel
		$script:homeRefreshButton.Enabled       = $cancel -or -not $script:homeProbe
	}
	$protected = $Ready -and (Test-UiProtectionReady)
	$idle      = $Ready -and $script:protectionState -eq 'Idle'
	$checking  = -not $Ready -and $script:mountBusy -and -not ($script:wslShutdownJob -or $script:workspacePowerJob)
	$canOpen   = $checking -and $script:addingLaunchConfig -and -not $script:mountChangeQueued
	$waitingForGroup = $false
	if ( $canOpen -and $script:config['ActiveWorkspace'] ) {
		# An active workspace must be available in full before opening.
		try {
			$group = Get-AgentsActiveWorkspace $script:config
			$plan  = Get-AgentsWorkspacePlan $script:addingLaunchConfig $group
			$waitingForGroup = [bool]($plan.folders | Where-Object { $_.root -cin $script:pendingFolderMounts })
		} catch { $waitingForGroup = $true }
		if ( $waitingForGroup ) { $canOpen = $false }
	}

	foreach ( $tile in $script:homeAppTiles ) {
		$app                     = $tile.Launch.Tag
		$profileIssue            = $script:homeProfileIssues[[string]$app.Command]

		if ( $app.Section -ceq 'IDE over SSH' -and -not (Test-AgentsSshAllowed $script:config ($app.Command -creplace '^ssh:', '')) ) {
			$tile.Launch.Enabled               = $false
			$tile.Launch.IsLaunching           = $false
			$tile.Launch.AccessibleDescription = 'SSH access is off in Restrictions.'
			$tile.Card.SetContent( 'Off in Restrictions', $false )
			$tile.Card.SetDetail( '' )
			continue
		}
		$waitable                = $idle -or ($Ready -and $app.Section -eq 'IDE over SSH' -and $script:protectionState -eq 'Checking')
		$optionalCli             = $app.Command -cin 'claude', 'opencode'
		$available               = $true -eq $app.Available -or (($idle -or $optionalCli) -and $null -eq $app.Available)
		$pending                 = $script:pendingSshLaunches.ContainsKey([string]$app.Command) -or $script:editorLaunchJobs.ContainsKey([string]$app.Command)
		$hadLaunchFocus          = $tile.Launch.Focused
		$tile.Launch.IsLaunching = $pending
		# IsLaunching prevents repeat activation while the button keeps keyboard focus.
		$enabled                 = ($pending -and ($Ready -or $canOpen)) -or
			($Ready -and ($protected -or $waitable) -and $available -and -not $profileIssue)
		$caption                 = [string]$app.Description
		$waiting                 = $checking -and -not $pending

		if ( $app.Section -ceq 'IDE' -and (Test-AgentsHeadless $script:config) ) {
			$enabled = $false
			$caption = 'Linux GUI apps are off in WSL resources.'
			$profileIssue = $null
			$waiting = $false
		} elseif ( $profileIssue ) {
			$caption = 'Profile needs repair'
			$waiting = $false
		} elseif ( -not $tile.Setup -and $false -eq $app.Available ) {
			$caption = 'Not installed in WSL'
		}

		if ( $tile.Setup ) {
			$action = $app.SetupAction
			$status = [string]$app.SetupStatus

			if ( $action -cin 'CliGuide', 'OpenCodeGuide' -and $false -ne $app.Available ) {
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
				'EnrollT3' { 'EnrollT3' }
				'T3Guide' { 'T3Install' }
				'OpenCodeGuide' { 'OpenCodeInstall' }
			}
			$hadSetupFocus                    = $tile.Setup.Focused -or $tile.Info.Focused
			$tile.Setup.Tag                   = $primary
			$tile.Setup.Text                  = if ( $primary -cin 'EnrollDesktop', 'EnrollT3' ) { 'Set up SSH' } else { 'Install' }
			$tile.Setup.AccessibleName        = $app.Name + ' - ' + $tile.Setup.Text
			$help = if ( $status ) {
				$status
			} elseif ( $primary -cin 'DesktopInstall', 'T3Install' ) {
				'Install the Windows app to enable SSH launch.'
			} elseif ( $primary -cin 'CliInstall', 'OpenCodeInstall' ) {
				'Install ' + $app.Name + ' in the agents workspace.'
			}
			$tile.Setup.AccessibleDescription = $help
			$tile.Setup.Enabled               = [bool]$primary -and ($primary -cin 'DesktopInstall', 'T3Install' -or $protected -or $idle)
			$tile.Info.Tag = switch -CaseSensitive ($action) {
				'EnrollDesktop' { 'DesktopGuide' }
				'EnrollT3'      { 'T3Guide' }
				default         { $action }
			}
			$tile.Info.AccessibleDescription  = $help
			$tile.Info.Enabled                = [bool]$primary
		}

		if ( $caption -cin @('Command line', 'Desktop editor', 'Linux terminal') ) {
			$caption = ''
		}

		$waiting             = $waiting -and $false -ne $app.Available -and -not ($tile.Setup -and ($primary -or $status))
		$useVerified         = $waiting -and $canOpen -and ($available -or -not $app.Command)
		$tile.Launch.Enabled = $enabled -or $useVerified

		if ( $waiting ) {
			$caption = if ( $useVerified ) { '' } else { 'Checking folders' }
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
		} elseif ( $useVerified ) {
			'Opens with verified folders while new folders are checked.'
		} elseif ( $waiting ) {
			$caption
		} elseif ( $tile.Setup ) {
			$tile.Setup.AccessibleDescription
		} else {
			$tile.Caption.Text
		}
	}
	$message = [string]$script:homeCheckMessage
	$kind    = 'Info'

	if ( -not $Ready ) {
		$message = if ( $waitingForGroup ) {
			'This workspace needs a pending folder. Wait or choose another workspace.'
		} elseif ( $canOpen ) {
			'Verifying folders. New folders appear when ready.'
		} elseif ( $checking ) {
			'Launch paused. See progress in Folder access.'
		} elseif ( $script:wslShutdownJob -or $script:workspacePowerJob ) {
			''
		} else {
			'Review folder access before launching apps.'
		}
	} elseif ( $script:protectionState -in @('Checking', 'Failed') ) {
		$message = $script:protectionMessage
		$kind    = if ( $script:protectionState -eq 'Failed' ) { 'Error' } else { 'Busy' }
	} elseif ( $script:bootScan -and $script:protectionMessage ) {
		$message = $script:protectionMessage
		$kind    = 'Busy'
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

function Get-UiOpenCodeIconSource {
	param([string[]] $Roots = @((Join-Path $env:LOCALAPPDATA 'Programs'), $env:LOCALAPPDATA, $env:ProgramFiles))

	# Look only for desktop installations. A CLI shim on PATH may carry the
	# generic console icon, and says nothing about the Linux installation.
	foreach ( $root in $Roots ) {
		foreach ( $directory in '@opencode-aidesktop', '@opencodedesktop', 'OpenCode', 'OpenCode Desktop' ) {
			$path = [IO.Path]::Combine($root, $directory, 'OpenCode.exe')
			if ( [IO.File]::Exists($path) ) { return $path }
		}
	}
}

function Get-UiClaudeIconSource {
	param([string] $Local = $env:LOCALAPPDATA)

	$legacy = Join-Path $Local 'AnthropicClaude\claude.exe'
	if ( [IO.File]::Exists($legacy) ) { return $legacy }

	# Home already checked desktop availability. Get the actual application
	# ID from the package instead of hard-coding an edition or version.
	if ( (Get-UiClaudeDesktopState) -notin 'Installed', 'Incompatible' ) { return }
	$packages = Get-AppxPackage -Name '*Claude*' -ErrorAction Stop

	foreach ( $package in $packages ) {
		if ( $package.Name -notin 'Claude', 'Anthropic.Claude' -or $package.Status -ne 'Ok' ) { continue }
		$manifest = Get-AppxPackageManifest -Package $package.PackageFullName -ErrorAction Stop

		foreach ( $app in $manifest.Package.Applications.Application ) {
			if ( $app.Id -and $app.Executable -match '(^|[\\/])claude\.exe$' ) {
				return 'shell:AppsFolder\' + $package.PackageFamilyName + '!' + $app.Id
			}
		}
	}
}

function Get-UiHomeIconSource ( [string] $Command ) {

	try {
		switch -CaseSensitive ( $Command ) {
			{ $_ -in 'grok-build', 'ssh:grok-build' } { return Get-AgentsSshEditorExecutable -App 'grok-build' }
			'ssh:t3'                                  { return Get-AgentsSshEditorExecutable -App 't3' }
			'ssh:vscode'                              { return Get-AgentsSshEditorExecutable -App 'vscode' }
			{ $_ -in 'antigravity', 'agy' }           { return Get-UiAntigravityIconPath }
			{ $_ -in 'codex', 'ssh:codex' }           { return 'shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App' }
			{ $_ -in 'claude', 'ssh:claude' }         { return Get-UiClaudeIconSource }
			'opencode'                                { return Get-UiOpenCodeIconSource }
			'grok' {
				$editor = Get-AgentsSshEditorExecutable -App 'grok-build'
				if ( $editor ) { return $editor }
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

	$initials = switch ( $App.Command ) {
		'claude'   { 'CC' }
		'opencode' { 'OC' }
	}
	if ( $initials -and $true -ne $App.Available ) {
		$Button.Configure($App.Kind, $null)
		return
	}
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
	$Button.Configure( $App.Kind, $source, $logo, $initials )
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
	$button.Add_Click({ param($sender, $eventArgs) Start-UiAgent ([string]$sender.Tag.Command) -FromHome })
	$setup        = $info = $null
	$widestAction = ''

	if ( $App.Command -cin @('claude', 'opencode', 'ssh:claude', 'ssh:t3') -and
		(($App -is [Collections.IDictionary] -and $App.Contains('SetupAction')) -or $App.PSObject.Properties['SetupAction']) ) {
		$widestAction        = if ( $App.Command -cin 'ssh:claude', 'ssh:t3' ) { 'Set up SSH' } else { 'Install' }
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

	$viewport = $script:homeAppGrid.Parent
	$viewport.BeginUpdate()

	try {
		$catalog = @(Get-UiHomeApps)
		Set-UiHomeTiles $catalog -RefreshIcons:$RefreshIcons
		Update-UiHomeAvailability $script:homeReady
	} finally {
		$viewport.EndUpdate()
	}
	Update-UiExplorerMenu $catalog
}

function Set-UiHomeTiles ( $Catalog, [switch] $RefreshIcons ) {

	Update-UiWorkspaceSelector
	$showMissing                    = $script:config['ShowMissingApps'] -ne $false
	$script:showMissingApps.Checked = $showMissing
	# The built-in Shell uses an empty command. Keep it last as new launchers are added.
	$apps = @($Catalog | Sort-Object { -not $_.Command }, { $_.Name }, { $_.Command })
	$existing = $script:homeTileCache.Clone()
	$next = @{}
	$groups = @{}

	foreach ( $key in $script:homeSections.Keys ) {
		$groups[$key] = [Collections.Generic.List[AgentsWSL.HomeActionTile]]::new()
	}
	$tiles = @(foreach ( $app in $apps ) {
		$key  = [string]$app.Command
		$tile = $existing[$key]
		$show = $showMissing -or -not $app.Missing

		if ( $tile -and $tile.Launch.Tag.Kind -ceq $app.Kind -and $tile.Launch.Tag.Name -ceq $app.Name ) {
			$existing.Remove($key)

			if ( $RefreshIcons -or ($key -cin 'claude', 'opencode' -and [bool]$tile.Launch.Tag.Available -ne [bool]$app.Available) ) {
				Set-UiHomeIcon $tile.Launch $app
			}
		} elseif ( $show ) {
			$tile = New-UiHomeTile $app

			if ( $script:uiThemeMode ) {
				[AgentsWSL.AppTheme]::Apply($tile.Container, ($script:uiThemeMode -eq 'Dark'))
			}
		} else { continue }
		$tile.Launch.Tag = $app
		$next[$key] = $tile
		if ( -not $show ) { continue }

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

		foreach ( $key in $changed ) {
			$section = $script:homeSections[$key]
			$section.SetTiles($groups[$key].ToArray())
			$section.Visible = $groups[$key].Count -gt 0
		}

		if ( $focused -and -not $focused.Focused ) {
			if ( -not $focused.CanFocus ) {
				[void]$script:showMissingApps.Focus()
			} else {
				[void]$focused.Focus()
			}
		}
	}
	# Only retire a control if its app actually left the catalog. Filtered
	# launchers stay in the viewport, hidden and excluded from layout.
	foreach ( $old in $existing.Values ) { $old.Container.Dispose() }
	$script:homeTileCache = $next
	$script:homeAppTiles = $tiles
}

function Set-UiHomeDialogTheme ([bool]$Dark) {
	foreach ( $dialog in $script:workspaceDialog, $script:namedWorkspacesDialog, $script:explorerDialog, $script:restrictionsDialog, $script:instructionsDialog ) {
		if ( $dialog -and -not $dialog.IsDisposed ) {
			Set-UiDialogTheme $dialog $Dark
		}
	}
}

function Show-UiWorkspaceDialog {
	param($OwnerWindow = $script:form)

	$dialog                 = New-Object AgentsWSL.MonitorAwareForm
	$script:workspaceDialog = $dialog

	try {
		$dialog.SuspendLayout()
		Initialize-UiHomeDialog $dialog 'Editor defaults'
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
		$clients      = [ordered]@{ 'grok-build' = 'Grok Build'; antigravity = 'Antigravity'; vscode = 'VS Code'; codex = 'Codex desktop'; claude = 'Claude desktop'; t3 = 'T3 Code (copy path)' }
		$choices      = [ordered]@{}
		$saved        = $config['EditorWorkspaces']
		$intro        = New-UiLabel 'Choose a Linux folder for each app. T3 Code offers the path to copy.'
		$intro.Name   = 'WorkspaceHint'
		$intro.Dock   = 'Top'
		$intro.Margin = [Windows.Forms.Padding]::new(0, 0, 0, 16)
		Add-UiLine $fields $intro

		foreach ( $client in $clients.GetEnumerator() ) {
			$label        = New-UiLabel $client.Value
			$label.Margin = [Windows.Forms.Padding]::new(0, 0, 0, 4)
			Add-UiLine $fields $label
			$box                = [AgentsWSL.ThemeChoiceBox]::new()
			$box.AutoSize       = $true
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

		$localFiles                       = [AgentsWSL.ResourceCheckBox]::new()
		$localFiles.Name                  = 'OpenCodexFilesLocally'
		$localFiles.Text                  = 'Open Codex file links in Windows VS Code'
		$localFiles.AutoSize              = $true
		$localFiles.Dock                  = 'Top'
		$localFiles.Margin                = [Windows.Forms.Padding]::new(0, 8, 0, 4)
		$localFiles.Checked               = $config['OpenCodexFilesLocally'] -is [bool] -and $config['OpenCodexFilesLocally']
		$localFiles.Tag                   = $localFiles.Checked
		$localFiles.AccessibleDescription = 'In Codex, choose Open > VS Code (AgentSubSystem) once. Workspaces still open over SSH.'
		Add-UiLine $fields $localFiles
		$fileHint        = New-UiLabel $localFiles.AccessibleDescription
		$fileHint.Name   = 'CodexFileHint'
		$fileHint.Dock   = 'Top'
		$fileHint.Margin = [Windows.Forms.Padding]::new([AgentsWSL.ResourceCheckBox]::CaptionInset, 0, 0, 0)
		Add-UiLine $fields $fileHint

		# Reserve space for validation. A long error can scroll without moving Save.
		$errorArea               = [Windows.Forms.Panel]::new()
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
				$changed = @{}
				$links   = $fields.LocalFiles

				foreach ( $id in $fields.Choices.Keys ) {
					$choice = $fields.Choices[$id]

					try {
						$path = Get-AgentsWorkspacePath $choice.Text
					} catch {
						$choice.AccessibleDescription = $_.Exception.Message
						$invalidChoice                = $choice
						throw
					}
					$choice.AccessibleDescription = ''

					if ( $path -cne $choice.Tag ) {
						$changed[$id] = $path
					}
				}

				if ( -not $changed.Count -and $links.Checked -eq $links.Tag ) {
					$owner.DialogResult = 'OK'
					return
				}

				# Keep unrelated edits made while this dialog was open.
				$config = Read-UiConfig

				foreach ( $id in $changed.Keys ) {
					$current = Get-AgentsRemoteWorkspace $config $id
					if ( $current -cne $fields.Choices[$id].Tag -and $current -cne $changed[$id] ) {
						throw 'An editor folder changed. Reopen Editor defaults to load the latest settings.'
					}
					if ( -not $config['EditorWorkspaces'] ) { $config['EditorWorkspaces'] = @{} }
					$config['EditorWorkspaces'][$id] = $changed[$id]
				}

				if ( $links.Checked -ne $links.Tag ) {
					$config['OpenCodexFilesLocally'] = $links.Checked
				}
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
		$dialog.Tag   = @{ Choices = $choices; LocalFiles = $localFiles; Feedback = $feedback; Fields = $fields }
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
			$errorArea.Height = 2 * $owner.Font.Height + [int]( 4 * $owner.MonitorDpi / 96.0 )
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
		$dialog.ResumeLayout( $true )
		[void]$dialog.ShowDialog($OwnerWindow)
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

	$button      = [AgentsWSL.ToolbarButton]::new( $HeightReference, 'Power', 'Workspace power' )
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
	Register-UiButtonMenu $button $menu

	return $button
}

function Update-UiWorkspaceSelector {

	$box = $script:workspaceSelector
	if ( -not $box -or $box.IsDisposed ) { return }

	$groups = @($script:config['NamedWorkspaces'] | Where-Object { $_ -and $_.Name })
	$active = [string]$script:config['ActiveWorkspace']
	$names  = @('App defaults') + @($groups | ForEach-Object Name)
	$box.Parent.Visible = $groups.Count -gt 0 -or $active.Length -gt 0
	$signature = $names -join [char]0

	if ( $box.Tag -cne $signature ) {
		$box.BeginUpdate()
		try {
			$box.Items.Clear()
			$box.Items.AddRange([object[]]$names)
			$box.Tag = $signature
		} finally { $box.EndUpdate() }
	}
	$box.SelectedIndex = if ( $active ) { $box.Items.IndexOf($active) } else { 0 }
	$selection = $box.SelectedIndex
	$hint = $box.Parent.Controls['WorkspaceSummary']
	if ( $selection -gt 0 ) {
		$count = $groups[$selection - 1].Folders.Count
		$hint.Text = if ( $count -eq 1 ) { '1 folder' } else { "$count folders" }
	} else {
		$hint.Text = if ( $active ) { 'Choose a workspace' } else { '' }
	}
}

function Set-UiActiveWorkspace ($Box) {

	try {
		$next = Read-UiConfig
		if ( (ConvertTo-AgentsDataLiteral $next['NamedWorkspaces']) -cne
			(ConvertTo-AgentsDataLiteral $script:config['NamedWorkspaces']) ) {
			$script:config = $next
			throw 'Workspaces changed. Choose a workspace again.'
		}
		$choice = if ( $Box.SelectedIndex -gt 0 ) { [string]$Box.SelectedItem } else { '' }
		if ( $choice -ceq [string]$next['ActiveWorkspace'] ) { return }
		$next['ActiveWorkspace'] = $choice
		$revision = Save-SandboxConfig $next $script:configPath -ExpectedHash $next.AgentsUiRevision -PassThru

		if ( $script:settingsRevision -ceq $next.AgentsUiRevision ) {
			$script:settingsRevision = $revision
		}
		$next.AgentsUiRevision = $revision
		$script:config = $next
	} catch {
		Show-UiError $_.Exception.Message -Failure $_
	} finally {
		Update-UiWorkspaceSelector
		Update-UiHomeAvailability $script:homeReady
	}
}

function Request-UiPermissionSync ($Config, [string[]] $PendingMounts, [switch] $Automatic) {

	# All clients share Folder access. Keep the default SSH folder in the
	# queue even when Home has a named workspace selected, or none exist.
	$groups = @(
		@{ Key = ''; Name = 'App defaults' }
		foreach ( $entry in $Config['NamedWorkspaces'] ) {
			if ( -not $entry ) { continue }
			try {
				$group = New-AgentsNamedWorkspace $Config $entry.Name $entry.Folders -Original $entry
				$plan  = Get-AgentsWorkspacePlan $Config $group
				if ( $PendingMounts -and @($plan.folders | Where-Object { $_.root -cin $PendingMounts }).Count ) {
					continue
				}
				$group
			} catch {
				# Invalidated groups are reviewed on launch or in Workspaces.
				continue
			}
		}
	)
	Request-UiWorkspaceSync $groups -Automatic:$Automatic
}

function Update-UiPermissionSync {

	if ( -not $script:homeReady -or $script:mountBusy -or $script:mountChangeQueued -or
		$script:workspacePowerJob -or $script:wslShutdownJob -or $script:mountState.Status -ne 'Verified' -or
		$script:protectionState -in 'Checking', 'Failed' ) { return }

	# Reuse the verified receipt and the existing guest heartbeat. A drive
	# can return after boot without changing any saved folder setting.
	$stamp = $script:receiptStamp + '|' + ($script:pendingFolderMounts -join [char]10)
	if ( $script:permissionSyncStamp -ceq $stamp ) { return }
	$script:permissionSyncStamp = $stamp
	Request-UiPermissionSync $script:config -PendingMounts $script:pendingFolderMounts -Automatic
}

function Set-UiAgentPermissions {
	param($Config, [ValidateSet('Application', 'Inherit')] [string] $Mode, [bool] $Network)

	# Merge concurrent folder edits, but never overwrite an intervening
	# change to the same settings from another window.
	$guard = Enter-AgentsSettingsLock $script:configPath
	try {
		$next = Read-UiConfig
		if ( (Get-AgentsPermissionRevision $next) -cne (Get-AgentsPermissionRevision $Config) ) {
			throw 'Permissions changed. Reopen Restrictions to review the current settings.'
		}

		$next.AgentPermissionMode = $Mode
		$next.AgentNetwork = $Network
		foreach ( $entry in $next['NamedWorkspaces'] ) {
			if ( $entry -isnot [Collections.IDictionary] ) { continue }
			foreach ( $field in 'PermissionMode', 'CodexNetwork', 'CodexWrite', 'AgentNetwork', 'AgentWrite' ) {
				$entry.Remove($field)
			}
		}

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

	Request-UiPermissionSync $next
	return $next
}

function New-UiWorkspaceSelector {

	$row = [Windows.Forms.TableLayoutPanel]::new()
	$row.Name        = 'HomeWorkspace'
	$row.Dock        = 'Fill'
	$row.AutoSize    = $true
	$row.ColumnCount = 3
	$row.Margin      = [Windows.Forms.Padding]::new(4, 6, 4, 0)
	[void]$row.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('AutoSize'))
	[void]$row.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 100))
	[void]$row.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('AutoSize'))
	$label = New-UiLabel 'Workspace'
	$label.Margin = [Windows.Forms.Padding]::Empty
	$row.Controls.Add($label, 0, 0)
	$box = [AgentsWSL.ThemeChoiceBox]::new()
	$box.Name           = 'ActiveWorkspace'
	$box.AccessibleName = 'Workspace for Home and tray apps'
	$box.DropDownStyle  = 'DropDownList'
	# Let the native combo choose its height, including its non-client border.
	$box.AutoSize       = $true
	$box.Anchor         = 'Left, Right'
	$box.Margin         = [Windows.Forms.Padding]::new(12, 4, 12, 4)
	$box.Add_SelectionChangeCommitted({ param($sender, $eventArgs) Set-UiActiveWorkspace $sender })
	Set-UiSettingHelp $box 'Applies to new launches from Home and the tray. App defaults restores your usual starting folders.'
	$row.Controls.Add($box, 1, 0)
	$summary = New-UiLabel ''
	$summary.Name = 'WorkspaceSummary'
	$summary.TextAlign = 'MiddleRight'
	$summary.Margin = [Windows.Forms.Padding]::Empty
	$summary.Anchor = 'Right'
	$fitCount = {
		param($sender, $eventArgs)
		$width = [Windows.Forms.TextRenderer]::MeasureText('999 folders', $sender.Font).Width
		$sender.MinimumSize = [Drawing.Size]::new($width, 0)
	}
	$summary.Add_HandleCreated($fitCount)
	$summary.Add_FontChanged($fitCount)
	$row.Controls.Add($summary, 2, 0)
	$script:workspaceSelector = $box
	$row.Visible = $false
	return $row
}

function New-UiHomeToolbar {

	$bar = New-UiCommandToolbar 'HomeToolbar'
	$bar.SuspendLayout()
	# Keep Refresh, power and the display preference together when the actions wrap.
	$actions              = New-Object Windows.Forms.FlowLayoutPanel
	$actions.Name         = 'HomeToolbarActions'
	$actions.AutoSize     = $true
	$actions.AutoSizeMode = 'GrowAndShrink'
	$actions.Dock         = 'Fill'
	$actions.Margin       = [Windows.Forms.Padding]::Empty
	$bar.Controls.Add($actions, 0, 0)
	$script:showMissingApps                       = [AgentsWSL.ThemeToggle]::new()
	$script:showMissingApps.Name                  = 'ShowMissingApps'
	$script:showMissingApps.Text                  = 'Show missing apps'
	$script:showMissingApps.AccessibleDescription = 'Include apps that still need installation.'
	$script:showMissingApps.AutoSize              = $true
	$script:showMissingApps.Anchor                = 'Right'
	$script:showMissingApps.Margin                = [Windows.Forms.Padding]::new(14, 3, 0, 3)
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
	$workspace = New-UiButton 'Workspaces...' 'EditWorkspaces'
	Set-UiSettingHelp $workspace 'Group shared folders for editors and terminals, or set a starting folder for each SSH editor.'
	$workspace.Add_Click({
		try {
			$updates = @(Show-UiNamedWorkspaces)
			$script:config = Read-UiConfig
			Update-UiWorkspaceSelector
			Update-UiHomeAvailability $script:homeReady
			if ( $updates.Count ) { Request-UiWorkspaceSync $updates }
		} catch {
			Show-UiError $_.Exception.Message -Failure $_
		}
	})
	$actions.Controls.Add($workspace)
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
	$restrictions.AccessibleDescription = 'Set Git restrictions and agent permissions for all workspaces.'
	$restrictions.Add_Click({
		try {
			Show-UiRestrictionsDialog
		} catch {
			Show-UiError $_.Exception.Message -Failure $_ -Operation 'Open restrictions'
		}
	})
	$actions.Controls.Add($restrictions)
	$instructions = New-UiButton 'Instructions...' 'EditInstructions'
	$instructions.AccessibleDescription = 'Choose and edit the instructions agents receive in new chats.'
	$instructions.Add_Click({
		try {
			Show-UiInstructionsDialog
		} catch {
			Show-UiError $_.Exception.Message -Failure $_ -Operation 'Open instructions'
		}
	})
	$actions.Controls.Add($instructions)
	$refresh                  = [AgentsWSL.ToolbarButton]::new( $workspace, 'Refresh', 'Refresh available apps' )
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
			$script:t3DesktopState     = $null
			Refresh-UiHomeApps -RefreshIcons
		}
		Start-UiAppCheck
	})
	$bar.Controls.Add($refresh, 1, 0)
	$bar.Controls.Add((New-UiWorkspacePowerButton $workspace), 2, 0)
	$bar.Controls.Add($script:showMissingApps, 3, 0)
	$bar.ResumeLayout( $true )

	return $bar
}

function New-UiHomePage {

	$page = New-UiPage 'Home'
	Add-UiLine $page (New-UiHomeToolbar)
	Add-UiLine $page (New-UiWorkspaceSelector)
	$scroll              = New-Object AgentsWSL.HomeLauncherViewport
	$scroll.Dock         = 'Fill'
	$grid                = $scroll.Grid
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
		$heading        = [AgentsWSL.SectionHeading]::new()
		$heading.Text   = $kind
		$heading.Margin = [Windows.Forms.Padding]::new(4, 14, 4, 3)
		$section.Controls.Add($heading, 0, 0)
		$section.SetColumnSpan($heading, 2)
		Add-UiLine $grid $section
		$script:homeSections[$kind] = $section
	}
	Add-UiLine $page $scroll -Fill
	$script:homeAppGrid  = $grid
	$script:homeAppTiles = @()
	$script:homeTileCache = @{}
	Refresh-UiHomeApps
}
