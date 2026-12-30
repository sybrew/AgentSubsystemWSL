# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Folder commands are a per-user Explorer preference, separate from WSL folder permissions.
$script:explorerDialog       = $null
$script:explorerAccount      = $null
$script:explorerRegistration = @()
$script:explorerDirectory    = Split-Path -Parent $PSScriptRoot

function Initialize-AgentsExplorerMenus {
	if ( -not ('AgentsWSL.ExplorerMenus' -as [type]) ) {
		Add-Type -Path ( Join-Path $PSScriptRoot '../windows/AgentsWSL.ExplorerMenus.cs' )
	}
}

function Test-AgentsModernExplorerShell {
	param( [Microsoft.Win32.RegistryKey] $Account, [Microsoft.Win32.RegistryKey] $Machine )

	$version = $Machine.OpenSubKey( 'SOFTWARE\Microsoft\Windows NT\CurrentVersion' )

	try {
		if ( -not $version -or [int] $version.GetValue( 'CurrentBuildNumber', 0 ) -lt 22000 ) { return $false }
	} finally {
		if ( $version ) { $version.Dispose() }
	}

	foreach ( $hive in $Account, $Machine ) {
		$policy = $hive.OpenSubKey( 'Software\Microsoft\Windows\CurrentVersion\Policies\Explorer' )

		try {
			if ( $policy -and ($policy.GetValue( 'NoViewContextMenu', 0 ) -eq 1 -or $policy.GetValue( 'ClassicShell', 0 ) -eq 1) ) { return $false }
		} finally {
			if ( $policy ) { $policy.Dispose() }
		}
	}

	$override = $Account.OpenSubKey( 'Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32' )

	try {
		return -not ($override -and $override.GetValueNames() -contains '' -and $override.GetValue( '' ) -ceq '')
	} finally {
		if ( $override ) { $override.Dispose() }
	}
}

function Get-UiExplorerApps ( $Apps ) {

	foreach ( $app in $Apps ) {
		if ( $app.Section -cnotin 'IDE over SSH', 'CLI' ) { continue }
		$id        = [string] $app.Command
		$available = $app.Available

		if ( -not $id ) {
			$id = 'bash'
		} elseif ( $app.Section -ceq 'IDE over SSH' ) {
			# SSH enrollment can outlive an uninstalled Windows client.
			switch -CaseSensitive ( $id ) {
				'antigravity' {
					$id = 'ssh:antigravity'

					if ( $available ) { $available = [bool] ( Get-UiAntigravityIconPath ) }
				}
				'ssh:grok-build' { if ( $available ) { $available = Test-AgentsSshEditorAvailable 'grok-build' } }
				'ssh:vscode'     { if ( $available ) { $available = Test-AgentsSshEditorAvailable 'vscode' } }
				'ssh:codex'      { if ( $available ) { $available = Test-Path -LiteralPath 'Registry::HKEY_CLASSES_ROOT\codex' } }
				'ssh:claude'     { if ( $script:claudeDesktopState -ceq 'Unknown' ) { $available = $null } }
			}
		}

		if ( $id -cin [AgentsWSL.ExplorerMenus]::AppIds ) {
			[pscustomobject] @{ Id = $id; Name = $app.Name; Section = $app.Section; Available = $available }
		}
	}
}

function Update-UiExplorerDiscoveryStatus {

	if ( -not $script:explorerDialog ) { return }
	$model = $script:explorerDialog.Tag
	$hint = if ( $model.Unknown -and $script:protectionState -ne 'Failed' -and
		($script:homeProbe -or $script:explicitAppRefresh -or $script:protectionState -eq 'Checking') ) {
		'Checking installed apps...'
	} elseif ( $model.Unknown ) {
		'Some apps could not be checked. Use Refresh on Home to try again.'
	} elseif ( -not $model.Installed ) {
		'No installed apps are available for the folder menu.'
	} else { '' }

	if ( $model.Status.Text -cne $hint ) {
		$model.Status.Text    = $hint
		$model.Status.Visible = [bool] $hint
	}
}

function Set-UiExplorerGroupSpacing ( $Dialog ) {

	$heading = $Dialog.Tag.Headers['CLI']
	$scale   = [Math]::Max( 1.0, $Dialog.MonitorDpi / 96.0 )
	$top     = if ( $Dialog.Tag.BothSections ) { [int] [Math]::Round( 24 * $scale ) } else { 0 }
	$heading.Margin = [Windows.Forms.Padding]::new( 0, $top, 0, $heading.Margin.Bottom )
}

function Set-UiExplorerMenuSize ( $Dialog ) {

	Set-UiExplorerGroupSpacing $Dialog

	$model = $Dialog.Tag
	$area  = [Windows.Forms.Screen]::GetWorkingArea( $Dialog )
	$scale = [Math]::Max( 1.0, $Dialog.MonitorDpi / 96.0 )
	$frame = $Dialog.Size - $Dialog.ClientSize
	$bar   = $model.Clear.Parent
	$outer = $frame.Width + $model.Layout.Padding.Horizontal
	$minWidth = [Math]::Max( [int] (240 * $scale), $bar.GetPreferredSize( [Drawing.Size]::Empty ).Width + $outer )

	foreach ( $item in $model.List.Controls ) {
		if ( $item -is [Windows.Forms.CheckBox] -and $item.Visible ) {
			$minWidth = [Math]::Max( $minWidth, $item.PreferredSize.Width + $item.Margin.Horizontal + $outer )
		}
	}
	$width = [Math]::Min( $area.Width, [Math]::Max( [int] (256 * $scale), $minWidth ) )
	$space = [Drawing.Size]::new( [Math]::Max( 1, $width - $outer ), 0 )
	$body  = $model.List.GetPreferredSize( $space ).Height
	$fixed = $bar.GetPreferredSize( $space ).Height + $bar.Margin.Vertical + $model.Layout.Padding.Vertical + $frame.Height

	# Include the frame in the 3:4 portrait. Only the body scrolls when the monitor is
	# too short for the rows or the operator chooses a smaller window.
	$height = [Math]::Min( $area.Height, $body + $fixed )

	if ( $model.Installed -ge 3 ) {
		$height = [Math]::Min( $area.Height, [Math]::Max( [int] [Math]::Ceiling( $width * 4 / 3.0 ), $height ) )
		$width  = [Math]::Min( $area.Width, [Math]::Max( $width, [int] [Math]::Ceiling( $height * 3 / 4.0 ) ) )
	}
	$Dialog.MinimumSize = [Drawing.Size]::new(
		[Math]::Min( $area.Width, $minWidth ),
		[Math]::Min( $area.Height, $fixed + [int] (96 * $scale) )
	)

	if ( -not $model.AutoFit ) {
		$width  = [Math]::Min( $area.Width, $Dialog.Width )
		$height = [Math]::Min( $area.Height, $Dialog.Height )
	}
	$Dialog.Size = [Drawing.Size]::new( $width, $height )
	$Dialog.Left = [Math]::Max( $area.Left, [Math]::Min( $Dialog.Left, $area.Right - $Dialog.Width ) )
	$Dialog.Top  = [Math]::Max( $area.Top, [Math]::Min( $Dialog.Top, $area.Bottom - $Dialog.Height ) )
}

function Update-UiExplorerMenu ( $Apps ) {

	if ( -not $script:explorerAccount -or (-not $script:explorerRegistration.Count -and -not $script:explorerDialog) ) { return }
	$items   = @( Get-UiExplorerApps $Apps )
	$exe     = Join-Path $script:explorerDirectory 'AgentsWSL.exe'
	$changed = $false

	foreach ( $id in $script:explorerRegistration ) {
		$item = $items | Where-Object Id -CEQ $id | Select-Object -First 1

		# An offline or failed inventory is inconclusive. Keep the last known state.
		if ( $item -and $null -eq $item.Available ) { continue }

		if ( [AgentsWSL.ExplorerMenus]::SetAvailable( $script:explorerAccount, $exe, $id, [bool] ($item -and $item.Available) ) ) {
			$changed = $true
		}
	}

	if ( $changed ) { [AgentsWSL.ExplorerMenus]::NotifyChanged( $script:explorerAccount ) }
	$dialog = $script:explorerDialog

	if ( -not $dialog ) { return }
	$model   = $dialog.Tag
	$visible = @( $items | Where-Object { $true -eq $_.Available } )
	$unknown = @( $items | Where-Object { $null -eq $_.Available } )
	$visibleIds      = @( $visible | ForEach-Object Id )
	$visibleSections = @( $visible | ForEach-Object Section )
	$previousCount   = $model.Installed
	$model.List.SuspendLayout()

	try {
		$model.Clear.Enabled = $script:explorerRegistration.Count -gt 0

		foreach ( $section in 'IDE over SSH', 'CLI' ) {
			$model.Headers[$section].Visible = $visibleSections -ccontains $section
		}

		# Add a group gap only when the IDE section precedes the CLI section.
		$model.BothSections = $visibleSections -ccontains 'IDE over SSH' -and $visibleSections -ccontains 'CLI'
		Set-UiExplorerGroupSpacing $dialog

		foreach ( $id in $model.Choices.Keys ) {
			$choice         = $model.Choices[$id]
			$choice.Visible = $visibleIds -ccontains $id
			$choice.Checked = $script:explorerRegistration -ccontains $id
		}
		$model.Unknown   = $unknown.Count
		$model.Installed = $visible.Count
		Update-UiExplorerDiscoveryStatus
	} finally {
		$model.List.ResumeLayout( $true )
	}

	if ( $model.FitReady -and $model.AutoFit -and $model.Installed -gt $previousCount -and
		$model.List.Height -gt $model.List.Parent.ClientSize.Height ) {
		Set-UiExplorerMenuSize $dialog
	}
}

function Set-UiExplorerChoice( [string] $Id, [bool] $Enabled, [bool] $Modern ) {

	# Earlier main-menu packages have no OpenCode verb. Check for an upgrade
	# only when the operator adds that command to an enabled main menu.
	if ( $Enabled -and $Modern -and $Id -ceq 'opencode' ) {
		Set-AgentsModernExplorerMenu -Enabled $true -Directory $script:explorerDirectory
	}

	$exe = Join-Path $script:explorerDirectory 'AgentsWSL.exe'
	[AgentsWSL.ExplorerMenus]::SetEnabled( $script:explorerAccount, $exe, $Id, $Enabled )
	[AgentsWSL.ExplorerMenus]::NotifyChanged( $script:explorerAccount )
}

function Show-UiExplorerMenu {

	$exe = Join-Path $script:explorerDirectory 'AgentsWSL.exe'
	$script:explorerRegistration = @( [AgentsWSL.ExplorerMenus]::Registered( $script:explorerAccount, $exe ) )
	$dialog = [AgentsWSL.MonitorAwareForm]::new()

	try {
		$dialog.SuspendLayout()
		Initialize-UiHomeDialog $dialog 'Folder context menu'
		$dialog.ClientSize = [Drawing.Size]::new( 336, 400 )
		$layout            = New-UiHomeDialogLayout
		$dialog.Controls.Add( $layout )
		$scroll            = [Windows.Forms.Panel]::new()
		$scroll.AutoScroll = $true
		$scroll.Dock       = 'Fill'
		$scroll.Margin     = [Windows.Forms.Padding]::Empty
		Add-UiLine $layout $scroll -Fill
		$list              = [Windows.Forms.TableLayoutPanel]::new()
		$list.ColumnCount  = 1
		$list.Dock         = 'Top'
		$list.AutoSize     = $true
		$list.AutoSizeMode = 'GrowAndShrink'
		[void] $list.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
		$scroll.Controls.Add( $list )
		$intro        = New-UiLabel 'Choose which apps appear when you right-click a folder or empty space inside it.'
		$intro.Dock   = 'Fill'
		$intro.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 16 )
		Add-UiLine $list $intro
		$choices = @{}
		$headers = @{}
		$apps    = @( Get-UiHomeApps )

		foreach ( $section in 'IDE over SSH', 'CLI' ) {
			$heading        = [AgentsWSL.SectionHeading]::new()
			$heading.Text   = $section
			$heading.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 6 )
			$headers[$section] = $heading
			Add-UiLine $list $heading

			foreach ( $id in [AgentsWSL.ExplorerMenus]::AppIds ) {
				if ( $id.StartsWith( 'ssh:' ) -ne ($section -ceq 'IDE over SSH') ) { continue }
				$choice                = [AgentsWSL.ThemeCheckBox]::new()
				$choice.Name           = 'Explorer_' + $id
				$choice.Tag            = $id
				$choice.Text           = [AgentsWSL.ExplorerMenus]::GetAppName( $id )
				$choice.AccessibleName = $choice.Text
				$choice.AutoSize       = $true
				$choice.Margin         = [Windows.Forms.Padding]::new( 0, 2, 0, 2 )
				$choice.Add_Click({
					param( $s, $e )
					$menu = $s.FindForm().Tag

					try {
						Set-UiExplorerChoice $s.Tag $s.Checked ( $menu.Modern -and $menu.Modern.Checked )
					} catch {
						$s.Checked = -not $s.Checked
						Show-UiError $_.Exception.GetBaseException().Message -Failure $_
					}
					$exe = Join-Path $script:explorerDirectory 'AgentsWSL.exe'
					$script:explorerRegistration = @( [AgentsWSL.ExplorerMenus]::Registered( $script:explorerAccount, $exe ) )
					$menu.Clear.Enabled = $script:explorerRegistration.Count -gt 0
				})
				$choices[$id] = $choice
				Add-UiLine $list $choice
			}
		}
		$status      = New-UiLabel ''
		$status.Name = 'ExplorerInventoryStatus'
		$status.Dock = 'Fill'
		$status.Margin = [Windows.Forms.Padding]::Empty
		$status.Visible = $false
		Add-UiLine $list $status

		$modern = $null
		if ( Test-AgentsModernExplorerShell $script:explorerAccount ([Microsoft.Win32.Registry]::LocalMachine) ) {
			if ( -not (Get-Command -Name Test-AgentsModernExplorerMenuEnabled -CommandType Function -ErrorAction SilentlyContinue) ) {
				. (Join-Path $PSScriptRoot 'AgentsWSL.ModernMenu.ps1')
			}
			$modern          = [AgentsWSL.ThemeCheckBox]::new()
			$modern.Name     = 'ExplorerModernMenu'
			$modern.Text     = 'Show in the main Windows 11 menu'
			$modern.AutoSize = $true
			$modern.Margin   = [Windows.Forms.Padding]::new( 0, 16, 0, 0 )

			try {
				$modern.Checked = Test-AgentsModernExplorerMenuEnabled -Directory $script:explorerDirectory
			} catch {
				$modern.Enabled = $false
				$issue = New-UiLabel ('Windows could not read the main menu registration. ' + $_.Exception.GetBaseException().Message)
				$issue.Dock = 'Fill'
				Add-UiLine $list $issue
			}
			$modern.Add_Click({
				param( $s, $e )

				try {
					Set-AgentsModernExplorerMenu -Enabled $s.Checked -Directory $script:explorerDirectory
				} catch {
					$s.Checked = -not $s.Checked
					Show-UiError $_.Exception.GetBaseException().Message -Failure $_
				}
			})
			Add-UiLine $list $modern
		}
		$actions = New-UiHomeDialogActions
		$clear                 = New-UiButton 'Clear selections' 'ClearExplorerMenu'
		$clear.AccessibleDescription = 'Remove all selected folder commands, including apps that are no longer installed.'
		$clear.Add_Click({
			try {
				$exe = Join-Path $script:explorerDirectory 'AgentsWSL.exe'
				[AgentsWSL.ExplorerMenus]::Uninstall( $script:explorerAccount, $exe )
			} catch {
				Show-UiError $_.Exception.GetBaseException().Message -Failure $_
			}
			$script:explorerRegistration = @( [AgentsWSL.ExplorerMenus]::Registered( $script:explorerAccount, $exe ) )
			Update-UiExplorerMenu @(Get-UiHomeApps)
		})
		$close               = New-UiButton 'Close' 'CloseExplorerMenu'
		Set-UiHomeDialogActionStyle $close -Trailing
		Set-UiHomeDialogActionStyle $clear
		$close.DialogResult = 'Cancel'
		$dialog.CancelButton = $close
		$actions.Controls.AddRange( @($close, $clear) )
		Add-UiLine $layout $actions
		$dialog.Tag             = @{
			Choices = $choices; Headers = $headers; Status = $status; List = $list; Clear = $clear; Layout = $layout; Modern = $modern
			Unknown = 0; Installed = 0; BothSections = $false; FitReady = $false; AutoFit = $true; BeginSize = [Drawing.Size]::Empty
		}
		$dialog.Add_Load({
			param( $sender, $eventArgs )
			Set-UiExplorerMenuSize $sender
			$sender.Tag.FitReady = $true
		})
		$dialog.Add_MonitorMetricsChanged({
			param( $sender, $eventArgs )
			Set-UiExplorerMenuSize $sender
		})
		$dialog.Add_ResizeBegin({
			param( $sender, $eventArgs )
			$sender.Tag.BeginSize = $sender.Size
		})
		$dialog.Add_ResizeEnd({
			param( $sender, $eventArgs )
			if ( $sender.Size -ne $sender.Tag.BeginSize ) { $sender.Tag.AutoFit = $false }
		})
		$script:explorerDialog  = $dialog
		$hasUnknown             = @( $apps | Where-Object { $_.Section -ceq 'CLI' -and $null -eq $_.Available } ).Count -gt 0

		if ( $hasUnknown -and -not $script:homeProbe -and (Test-UiCanLaunch) ) {
			$script:explicitAppRefresh = $true
			Begin-UiProtectionMonitor -Retry
			Start-UiAppCheck
		}
		Update-UiExplorerMenu $apps
		Set-UiHomeDialogTheme ((Get-UiThemeMode) -eq 'Dark')
		$dialog.ResumeLayout( $true )
		[void] $dialog.ShowDialog( $script:form )
	} finally {
		$script:explorerDialog = $null
		$dialog.Dispose()
	}
}
