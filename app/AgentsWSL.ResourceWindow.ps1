# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot 'AgentsWSL.Policy.ps1')
$script:displayModeJob = $null

function Start-UiDisplayModeChange ( $Control ) {
	try {
		$mode = if ( $Control.Checked ) { 'Headless' } else { 'Gui' }
		$entry = Join-Path (Split-Path -Parent $PSScriptRoot) 'AgentsWSL.ps1'
		$arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -DisplayMode {1}' -f $entry, $mode
		$script:displayModeJob = Start-UiBackgroundProcess (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe') $arguments
		$Control.Enabled = $false
	} catch {
		$Control.Checked = Test-AgentsHeadless (Read-UiConfig)
		Show-UiError $_.Exception.Message -Failure $_
	}
}

function Update-UiDisplayModeChange {
	$job = $script:displayModeJob
	if ( -not $job -or -not $job.Process.HasExited -or -not $job.Errors.IsCompleted ) { return }

	try {
		$script:config = Read-UiConfig
		$script:headlessControl.Checked = Test-AgentsHeadless $script:config
		if ( $job.Process.ExitCode -ne 0 ) {
			throw ('Could not change Linux GUI mode. ' + $job.Errors.GetAwaiter().GetResult().Trim())
		}
		if ( $script:headlessControl.Checked ) {
			$script:homeProfileIssues.Clear()
		}
		Refresh-UiHomeApps
		Set-UiLaunchAvailability $script:homeReady
		Set-UiStatus 'Linux GUI setting saved for the next agents start.' 'Info'
	} catch {
		Show-UiError $_.Exception.Message -Failure $_
	} finally {
		$script:displayModeJob = $null
		$script:headlessControl.Enabled = $true
		Close-UiEditorLaunchJob $job
	}
}

function Set-UiSettingHelp ($Control, [string]$Text) {

	$Control.AccessibleDescription = $Text
	$tip                           = [Windows.Forms.ToolTip]::new()
	$tip.AutoPopDelay              = 15000
	$tip.SetToolTip($Control, $Text)
	$Control.Add_HelpRequested({
		param($sender, $eventArgs)
		$tip.Show($sender.AccessibleDescription, $sender, 0, $sender.Height, $tip.AutoPopDelay)
		$eventArgs.Handled = $true
	}.GetNewClosure())
	$Control.Add_Disposed({ $tip.Dispose() }.GetNewClosure())
}

function Get-UiProcessorCount {

	$count = [AgentsWSL.WindowsProcessors]::Count

	if ( $count -gt 0 ) {
		return $count
	}

	return [Environment]::ProcessorCount
}

function Get-UiHostMemoryBytes {
	try {
		Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop

		return [Microsoft.VisualBasic.Devices.ComputerInfo]::new().TotalPhysicalMemory
	} catch {
		return 0
	}
}

function Edit-UiFilenameExclusions {

	$current = Read-UiConfig
	$dialog  = [AgentsWSL.MonitorAwareForm]::new()

	try {
		$dialog.Text                = 'Filename exclusions'
		$dialog.StartPosition       = 'CenterParent'
		$dialog.ShowInTaskbar       = $false
		$dialog.MinimizeBox         = $false
		$dialog.Icon                = $script:form.Icon
		$dialog.Font                = $script:uiFont
		$dialog.AutoScaleDimensions = [Drawing.SizeF]::new(96, 96)
		$dialog.AutoScaleMode       = 'Dpi'
		$dialog.ClientSize          = [Drawing.Size]::new(430, 245)
		$dialog.MinimumSize         = [Drawing.Size]::new(320, 220)
		$layout                     = [Windows.Forms.TableLayoutPanel]::new()
		$layout.Dock                = 'Fill'
		$layout.Padding             = [Windows.Forms.Padding]::new(12)
		$layout.ColumnCount         = 1
		[void]$layout.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 100))
		$guide               = 'Enter one name pattern per line, such as *.key. Scans block agent access to the contents of matching files and folders in all shared folders and the inbox. Leave blank to turn off scanning.'
		$invalid             = 'Use a filename pattern of up to 255 characters per line, without directory separators or control characters.'
		$hint                = New-UiLabel $guide
		$hint.Name           = 'ExclusionFeedback'
		$hint.AccessibleName = 'Filename pattern guidance and validation'
		$hint.Tag            = @($guide, $invalid)
		$hint.AutoSize       = $false
		$hint.Dock           = 'Fill'
		# Reserve enough space for either message at the current width and font.
		$measureHint = {
			param($sender, $eventArgs)
			$label  = $sender.Controls['ExclusionFeedback']
			$width  = $sender.ClientSize.Width - $sender.Padding.Horizontal - $label.Margin.Horizontal
			$space  = [Drawing.Size]::new([Math]::Max(1, $width), 32767)
			$flags  = [Windows.Forms.TextFormatFlags]'WordBreak,NoPrefix,TextBoxControl'
			$height = 0

			foreach ( $message in $label.Tag ) {
				$measured = [Windows.Forms.TextRenderer]::MeasureText($message, $label.Font, $space, $flags)
				$height   = [Math]::Max($height, $measured.Height)
			}
			$row = $sender.RowStyles[0]
			$height += $label.Margin.Vertical

			if ( $row.Height -ne $height ) {
				$row.Height = $height
			}

			# At narrow widths larger text wraps above and below the editor.
			# Keep two lines editable even with its horizontal scrollbar visible.
			$owner   = $sender.FindForm()
			$editor  = $sender.Controls['ExclusionPatterns']
			$notice  = $sender.Controls['ExclusionRestartNotice']
			$actions = $sender.Controls['ExclusionActions']
			$height += $sender.Padding.Vertical + $editor.Margin.Vertical + $editor.PreferredHeight +
				$editor.Font.Height + [Windows.Forms.SystemInformation]::HorizontalScrollBarHeight

			foreach ( $control in $notice, $actions ) {
				$available = $sender.ClientSize.Width - $sender.Padding.Horizontal - $control.Margin.Horizontal
				$height += $control.GetPreferredSize([Drawing.Size]::new([Math]::Max(1, $available), 0)).Height + $control.Margin.Vertical
			}
			$minimum = $height + $owner.Height - $owner.ClientSize.Height

			if ( $owner.MinimumSize.Height -ne $minimum ) {
				$owner.MinimumSize = [Drawing.Size]::new($owner.MinimumSize.Width, $minimum)
			}
		}
		Add-UiLine $layout $hint
		$layout.RowStyles[0].SizeType = 'Absolute'
		$patterns                       = [Windows.Forms.TextBox]::new()
		$patterns.Multiline             = $true
		$patterns.WordWrap              = $false
		$patterns.ScrollBars            = 'Both'
		$patterns.Dock                  = 'Fill'
		$patterns.Name                  = 'ExclusionPatterns'
		$patterns.AccessibleName        = 'Excluded filename patterns'
		$patterns.AccessibleDescription = $guide
		$patterns.Lines                 = [string[]]@($current.HiddenGlobs)
		Add-UiLine $layout $patterns -Fill
		$notice      = New-UiLabel 'Changing exclusions restarts the agents distro and closes its sessions.'
		$notice.Name = 'ExclusionRestartNotice'
		$notice.Dock = 'Fill'
		Add-UiLine $layout $notice
		$actions               = New-UiLine
		$actions.Name          = 'ExclusionActions'
		$actions.FlowDirection = 'RightToLeft'
		$cancel                = New-UiButton 'Cancel' 'CancelExclusions'
		$cancel.DialogResult   = 'Cancel'
		$save                  = New-UiButton 'Save' 'SaveExclusions'
		$save.Add_Click({
			param($sender, $eventArgs)
			$owner    = $sender.FindForm()
			$inputBox = $owner.Tag.Patterns
			$lines    = $inputBox.Lines

			for ( $line = 0; $line -lt $lines.Count; $line++ ) {
				if ( $lines[$line] -match '[/\\\x00-\x1f]' -or $lines[$line].Length -gt 255 ) {
					$feedback                       = $owner.Tag.Feedback
					$feedback.Text                  = $feedback.Tag[1]
					$inputBox.AccessibleDescription = $feedback.Text
					[void]$inputBox.Focus()
					$inputBox.Select($inputBox.GetFirstCharIndexFromLine($line), $lines[$line].Length)
					$inputBox.ScrollToCaret()

					return
				}
			}
			$owner.DialogResult = 'OK'
		})
		$actions.Controls.AddRange(@($cancel, $save))
		Add-UiLine $layout $actions
		$dialog.Controls.Add($layout)
		$layout.Add_ClientSizeChanged($measureHint)
		$layout.Add_FontChanged($measureHint)
		& $measureHint $layout
		$dialog.Tag           = @{ Patterns = $patterns; Feedback = $hint }
		$dialog.AcceptButton  = $save
		$dialog.CancelButton  = $cancel
		$dialog.ActiveControl = $patterns
		$dialog.DarkTitleBar  = (Get-UiThemeMode) -eq 'Dark'
		[AgentsWSL.AppTheme]::Apply($dialog, $dialog.DarkTitleBar)

		if ( $dialog.ShowDialog($script:form) -eq 'OK' ) {
			$nextPatterns = @($patterns.Lines | Where-Object { $_.Length -gt 0 })

			if ( ($nextPatterns -join [char]10) -ceq (@($current.HiddenGlobs) -join [char]10) ) {
				return
			}

			$current.HiddenGlobs = $nextPatterns
			Save-UiMountChange $current

			return
		}
	} finally {
		$dialog.Dispose()
	}
}

function New-UiResourceLimitEditor ([string]$Name, [string]$Label, $Choices, [string]$SavedValue, [string]$SavedLabel) {

	$editor                = [AgentsWSL.ThemeChoiceBox]::new()
	$editor.Name           = $Name
	$editor.AccessibleName = $Label
	$editor.DropDownStyle  = 'DropDownList'
	# Measure the native height at the current DPI instead of reusing the last row height.
	$editor.AutoSize       = $true
	$legacy                = $null

	if ( $SavedValue ) {
		# A profile can come from another PC or an older launcher. Keep its exact value until changed.
		if ( -not $Choices.Contains($SavedLabel) ) {
			$legacy     = "$SavedValue (saved)"
			$SavedLabel = $legacy
		}
		$Choices[$SavedLabel] = $SavedValue
	}
	$editor.Tag = @{ Values = $Choices; Legacy = $legacy }
	$editor.Items.AddRange([object[]]$Choices.Keys)

	if ( $SavedValue ) {
		$editor.SelectedItem = $SavedLabel
	} else {
		$editor.SelectedIndex = 0
	}

	return $editor
}

function New-UiCpuLimitEditor ([int]$Count, [int]$SavedCount) {

	$unit    = if ( $Count -eq 1 ) { 'virtual CPU' } else { 'virtual CPUs' }
	$choices = [ordered]@{}
	$choices["Default ($Count $unit)"] = 0

	for ( $i = 1; $i -le $Count; $i++ ) {
		$choices[[string]$i] = $i
	}
	$saved = if ( $SavedCount -gt 0 ) { [string]$SavedCount }

	return New-UiResourceLimitEditor 'ProcessorLimit' 'Virtual CPUs' $choices $saved $saved
}

function New-UiMemoryLimitEditor ([long]$HostBytes, [string]$SavedValue) {

	$stepMiB = 512
	# WSL takes half of usable physical memory and rounds the VM limit down to 2 MiB.
	$defaultMiB = 2 * [Math]::Floor($HostBytes / 4MB)

	$default = if ( $defaultMiB -le 0 ) {
		'50% of Windows RAM'
	} elseif ( $defaultMiB % 1024 -eq 0 ) {
		'{0} GiB' -f ($defaultMiB / 1024)
	} else {
		'{0} MiB' -f $defaultMiB
	}
	$choices = [ordered]@{}
	$choices["Default ($default)"] = ''

	$savedLabel = ''
	[long]$quantity = 0

	if ( $SavedValue -match '^([1-9][0-9]*)(KB|MB|GB|TB)$' -and [long]::TryParse($Matches[1], [ref]$quantity) ) {
		$units     = @{ KB = 1KB; MB = 1MB; GB = 1GB; TB = 1TB }
		$unitBytes = $units[$Matches[2]]

		if ( $quantity -le $HostBytes / $unitBytes ) {
			$savedBytes = $quantity * $unitBytes

			if ( $savedBytes % ($stepMiB * 1MB) -eq 0 ) {
				$savedLabel = '{0:0.#} GiB' -f ($savedBytes / 1GB)
			}
		}
	}
	$hostMiB = [Math]::Floor($HostBytes / 1MB)

	for ( $mib = 2048; $mib -le $hostMiB; $mib += $stepMiB ) {
		$gib     = $mib / 1024
		$caption = '{0:0.#} GiB' -f $gib
		$choices[$caption] = if ( $mib % 1024 -eq 0 ) { "${gib}GB" } else { "${mib}MB" }
	}

	return New-UiResourceLimitEditor 'MemoryLimit' 'Memory limit' $choices $SavedValue $savedLabel
}

function Update-UiSignIn {

	$control = $script:signInControl

	if ( $control.IsDisposed -or -not $control.Visible ) { return }

	try {
		$state = Get-AgentsSignInState
		$control.Checked = $state.Enabled
		$control.Enabled = $true
		$message = if ( $state.Blocked ) {
			'Disabled by Windows. Select this option to open Startup apps.'
		} elseif ( $state.Task ) {
			'An earlier version registered a Windows sign-in task.'
		} else {
			'Open in the system tray at Windows sign-in.'
		}
	} catch {
		$control.Checked = $false
		$control.Enabled = $false
		$message = 'Could not check Windows startup. ' + $_.Exception.Message
	}
	$script:signInHint.Text = $control.AccessibleDescription = $message
}

function Set-UiSignIn ( $Control ) {

	try {
		$state = Get-AgentsSignInState

		if ( $state.Blocked -and $Control.Checked ) {
			Start-Process 'ms-settings:startupapps'
		} else {
			Set-AgentsSignInState $state $Control.Checked
		}
	} catch {
		Show-UiError $_.Exception.Message -Failure $_
	} finally {
		Update-UiSignIn
	}
}

function Set-UiWorkspacePreference ( $Control, [ValidateSet('KeepWarm', 'StopAgentsOnExit')][string] $Name ) {

	try {
		$next = Read-UiConfig
		$next[$Name] = $Control.Checked
		Save-SandboxConfig $next $script:configPath -ExpectedHash $next.AgentsUiRevision
		$script:config = $next
	} catch {
		$failure = $_
		$saved   = try { Read-UiConfig } catch { $script:config }
		$Control.Checked = if ( $Name -eq 'StopAgentsOnExit' ) { Test-AgentsStopOnExit $saved } else { [bool]$saved[$Name] }
		Show-UiError $failure.Exception.Message -Failure $failure
	}
}

function New-UiResourceGroup ( $Page, [string] $Name, [string] $Title ) {

	$group                = [Windows.Forms.TableLayoutPanel]::new()
	$group.Name           = $Name
	$group.AccessibleRole = 'Grouping'
	$group.AccessibleName = $Title
	$group.BorderStyle    = 'FixedSingle'
	$group.Dock           = 'Fill'
	$group.AutoSize       = $true
	$group.AutoSizeMode   = 'GrowAndShrink'
	$group.ColumnCount    = 1
	[void] $group.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
	Add-UiLine $Page $group
	$heading      = [AgentsWSL.SectionHeading]::new()
	$heading.Name = $Name + 'Title'
	$heading.Text = $Title
	Add-UiLine $group $heading

	return $group
}

function Set-UiResourceColumns ( $Page ) {

	# Match the two chart columns. Stack both settings groups when text grows
	# or the window narrows, without moving focus or recreating the editors.
	$charts      = $Page.Controls['ResourceCharts']
	$limits      = $Page.Controls['ResourceLimits']
	$preferences = $Page.Controls['WorkspacePreferences']
	$paired      = $charts.SideBySide( $Page.ClientSize.Width )
	$gap         = if ( $paired ) { $charts.Gap } else { 0 }
	$column      = [int]$paired

	if ( $Page.GetColumn( $preferences ) -eq $column -and
		$limits.Margin.Right + $preferences.Margin.Left -eq $gap ) { return }

	$Page.SuspendLayout()
	try {
		$inset = [int][Math]::Floor( $gap / 2 )
		$limits.Margin      = [Windows.Forms.Padding]::new( 0, $limits.Margin.Top, $inset, 0 )
		$preferences.Margin = [Windows.Forms.Padding]::new( $gap - $inset, $preferences.Margin.Top, 0, 0 )
		$Page.SetColumnSpan( $limits, 2 - $column )
		$Page.SetColumnSpan( $preferences, 2 - $column )
		$Page.SetCellPosition( $preferences, [Windows.Forms.TableLayoutPanelCellPosition]::new( $column, 2 - $column ) )
	} finally {
		$Page.ResumeLayout( $true )
	}
}

function Set-UiResourceLayout ( $Page, [int] $Dpi ) {

	$scale       = [Math]::Max( 96, $Dpi ) / 96.0
	$limits      = $Page.Controls['ResourceLimits']
	$preferences = $Page.Controls['WorkspacePreferences']
	$outer       = [int]( 16 * $scale )
	$horizontal  = [int]( 20 * $scale )
	$gap         = [int]( 4 * $scale )
	$inset       = [int]( [AgentsWSL.ResourceCheckBox]::CaptionInset * $scale )

	# Rebuild from logical measurements. Repeatedly scaling the last monitor's
	# rounded margins gradually separates hints from their controls.
	$Page.SuspendLayout()
	$limits.SuspendLayout()
	$preferences.SuspendLayout()

	try {
		foreach ( $group in $limits, $preferences ) {
			$group.Padding  = [Windows.Forms.Padding]::new( $horizontal, $outer, $horizontal, $outer )
			$group.Margin   = [Windows.Forms.Padding]::new( 0, [int]( 24 * $scale ), 0, 0 )
			$heading        = $group.Controls[$group.Name + 'Title']
			$heading.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, [int]( 6 * $scale ) )
		}
		$limits.Controls['LimitsScope'].Margin = [Windows.Forms.Padding]::new( 0, 0, 0, $outer )
		$editors = @( $limits.Controls['ProcessorLimit'], $limits.Controls['MemoryLimit'] )
		$width   = [int]( 224 * $scale )

		foreach ( $editor in $editors ) {
			# Numeric choices are shorter than the default and any legacy entry.
			foreach ( $caption in $editor.Items[0], $editor.Tag.Legacy ) {
				if ( -not $caption ) { continue }
				$text  = [Windows.Forms.TextRenderer]::MeasureText( $caption, $editor.Font )
				$width = [Math]::Max( $width, $text.Width + 2 * $editor.Font.Height )
			}
		}

		foreach ( $editor in $editors ) {
			$row = $limits.GetRow( $editor )
			$limits.GetControlFromPosition( 0, $row - 1 ).Margin = [Windows.Forms.Padding]::new( 0, 0, 0, $gap )
			$editor.Width = $width
			$limits.GetControlFromPosition( 0, $row + 1 ).Margin = [Windows.Forms.Padding]::new( 0, $gap, 0, $outer )
		}

		foreach ( $control in $preferences.Controls ) {
			if ( $control -is [AgentsWSL.ResourceCheckBox] ) {
				$top = if ( $control.Name -eq 'StartAtSignIn' ) { 0 } else { [int]( 12 * $scale ) }
				$control.Margin = [Windows.Forms.Padding]::new( 0, $top, 0, 0 )
			} elseif ( $control.Name.EndsWith( 'Hint' ) ) {
				$control.Margin      = [Windows.Forms.Padding]::new( $inset, [int]( 2 * $scale ), 0, 0 )
				$control.MaximumSize = [Drawing.Size]::new( [int]( 560 * $scale ), 0 )
			}
		}
		Set-UiResourceColumns $Page
	} finally {
		$preferences.ResumeLayout( $true )
		$limits.ResumeLayout( $true )
		$Page.ResumeLayout( $true )
	}
}

function New-UiResourcePage {

	$page = New-UiPage 'WSL resources'
	$tab  = $page.Parent
	# Give extra height to the charts. When the charts stack, the tab can
	# scroll the whole page, including the limits and the Apply button.
	$tab.AutoScroll    = $true
	$page.AutoScroll   = $false
	$page.AutoSize     = $true
	$page.AutoSizeMode = 'GrowAndShrink'
	$page.Dock         = 'Top'
	$page.Name         = 'ResourceLayout'
	$fitViewport       = {
		param($sender, $eventArgs)
		$height = [Math]::Max(0, $sender.ClientSize.Height - $sender.Padding.Vertical)
		$sender.Controls['ResourceLayout'].MinimumSize = [Drawing.Size]::new(0, $height)
	}
	& $fitViewport $tab
	$tab.Add_SizeChanged($fitViewport)
	$page.SuspendLayout()

	try {
		$script:resourceCharts              = New-Object AgentsWSL.ResourceChartPair
		$script:resourceCharts.Name         = 'ResourceCharts'
		$script:resourceCharts.Dock         = 'Fill'
		$script:resourceCharts.AutoSize     = $true
		$script:resourceCharts.AutoSizeMode = 'GrowAndShrink'
		Add-UiLine $page $script:resourceCharts -Fill

		$limits           = New-UiResourceGroup $page 'ResourceLimits' 'WSL 2 resource limits'
		$description      = New-UiLabel 'Applies to all WSL 2 distros on this account.'
		$description.Name = 'LimitsScope'
		$description.Dock = 'Fill'
		Add-UiLine $limits $description

		$script:processors    = New-UiCpuLimitEditor (Get-UiProcessorCount) $script:config.Processors
		$script:memory        = New-UiMemoryLimitEditor (Get-UiHostMemoryBytes) $script:config.Memory
		$memoryRecommendation = 'We recommend 6 GiB or more for Playwright tests.'

		foreach ( $field in @(
			@{ Label = 'Virtual C&PUs'; Hint = 'Default uses all Windows logical processors.'; Control = $script:processors },
			@{ Label = '&Memory limit'; Hint = $memoryRecommendation; Control = $script:memory }
		) ) {
			$label             = New-UiLabel $field.Label
			$label.UseMnemonic = $true
			$label.TabIndex    = $limits.Controls.Count
			Add-UiLine $limits $label
			$field.Control.TabIndex = $limits.Controls.Count
			$field.Control.Margin   = [Windows.Forms.Padding]::Empty
			$field.Control.Anchor   = 'Left'
			Add-UiLine $limits $field.Control
			$hint        = New-UiLabel $field.Hint
			$hint.Dock   = 'Fill'
			Add-UiLine $limits $hint
		}
		Set-UiSettingHelp $script:processors 'The WSL default provides one virtual CPU per Windows logical processor (hardware thread). Choose a count to set a fixed limit.'
		Set-UiSettingHelp $script:memory "WSL takes memory as needed, up to this limit. Default is half of Windows RAM. $memoryRecommendation"
		$script:shutdown          = New-UiButton 'Apply limits and shut down WSL' 'ApplyResourceLimits'
		$script:shutdown.TabIndex = $limits.Controls.Count
		$script:shutdown.Anchor   = 'Top, Left'
		$script:shutdown.Margin   = [Windows.Forms.Padding]::Empty
		$script:shutdown.Add_Click({ Apply-UiLimits })
		Add-UiLine $limits $script:shutdown

		$preferences                   = New-UiResourceGroup $page 'WorkspacePreferences' 'App and workspace'
		$script:signInControl          = [AgentsWSL.ResourceCheckBox]::new()
		$script:signInControl.Name     = 'StartAtSignIn'
		$script:signInControl.Text     = 'Start AgentSubSystem when I sign in'
		$script:signInControl.AutoSize = $true
		$script:signInControl.Anchor   = 'Left'
		Set-UiSettingHelp $script:signInControl 'Windows starts the tray app for this account. You can also manage it in Settings > Apps > Startup.'
		$script:signInControl.Add_Click({ param($sender, $eventArgs) Set-UiSignIn $sender })
		Add-UiLine $preferences $script:signInControl
		$script:signInHint        = New-UiLabel 'Open in the system tray at Windows sign-in.'
		$script:signInHint.Name   = 'SignInHint'
		$script:signInHint.Dock   = 'Fill'
		Add-UiLine $preferences $script:signInHint
		# Re-read Windows changes after returning from Settings, without polling.
		$script:signInControl.Add_VisibleChanged({ Update-UiSignIn })
		$script:form.Add_Activated({ Update-UiSignIn })

		$keepWarm          = [AgentsWSL.ResourceCheckBox]::new()
		$keepWarm.Name     = 'KeepWarm'
		$keepWarm.AutoSize = $true
		$keepWarm.Anchor   = 'Left'
		$keepWarm.Text     = 'Start the agents distro in the background'
		Set-UiSettingHelp $keepWarm 'When the tray app starts at sign-in, it checks folder access and keeps agents ready until your first launch. You can cancel from the tray menu. After that first launch, the app releases its connection after five idle minutes away from Home and the tray menu.'
		$keepWarm.Checked = [bool]$script:config['KeepWarm']
		$keepWarm.Add_Click({ param($sender, $eventArgs) Set-UiWorkspacePreference $sender 'KeepWarm' })
		Add-UiLine $preferences $keepWarm
		$trigger        = New-UiLabel 'Prepare agents at sign-in with the tray app and when you open Home or the tray menu.'
		$trigger.Name   = 'KeepWarmHint'
		$trigger.Dock   = 'Fill'
		Add-UiLine $preferences $trigger

		$stopOnExit          = [AgentsWSL.ResourceCheckBox]::new()
		$stopOnExit.Name     = 'StopAgentsOnExit'
		$stopOnExit.Text     = 'Stop agents on exit'
		$stopOnExit.AutoSize = $true
		$stopOnExit.Anchor   = 'Left'
		$stopOnExit.Checked  = Test-AgentsStopOnExit $script:config
		Set-UiSettingHelp $stopOnExit 'Choosing Exit from the tray stops only the agents distro, ending its tasks and SSH sessions. Closing the window hides it and keeps sessions running.'
		$stopOnExit.Add_Click({ param($sender, $eventArgs) Set-UiWorkspacePreference $sender 'StopAgentsOnExit' })
		Add-UiLine $preferences $stopOnExit
		$exitHint        = New-UiLabel 'Exit from the tray ends tasks and SSH sessions in agents.'
		$exitHint.Name   = 'StopAgentsOnExitHint'
		$exitHint.Dock   = 'Fill'
		Add-UiLine $preferences $exitHint

		$sleepAdvice = 'Linux GUI apps can keep Windows and your monitor awake. Turn this on to save energy and reduce the risk of OLED burn-in.'
		$script:headlessControl          = [AgentsWSL.ResourceCheckBox]::new()
		$script:headlessControl.Name     = 'Headless'
		$script:headlessControl.Text     = 'Run agents without Linux GUI apps'
		$script:headlessControl.AutoSize = $true
		$script:headlessControl.Anchor   = 'Left'
		$script:headlessControl.Checked  = Test-AgentsHeadless $script:config
		Set-UiSettingHelp $script:headlessControl "$sleepAdvice Applies only to agents on its next start. Windows IDEs over SSH and command-line apps remain available."
		$script:headlessControl.Add_Click({ param($sender, $eventArgs) Start-UiDisplayModeChange $sender })
		Add-UiLine $preferences $script:headlessControl
		$headlessHint        = New-UiLabel $sleepAdvice
		$headlessHint.Name   = 'HeadlessHint'
		$headlessHint.Dock   = 'Fill'
		Add-UiLine $preferences $headlessHint

		$page.ColumnCount = 2
		$page.ColumnStyles[0].Width = 50
		[void]$page.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 50))
		$page.SetColumnSpan($script:resourceCharts, 2)
		$page.SetColumnSpan($limits, 2)
		$page.SetColumnSpan($preferences, 2)
		Set-UiResourceLayout $page 96
		$page.Add_SizeChanged({ param($sender, $eventArgs) Set-UiResourceColumns $sender })
		$page.Add_FontChanged({ param($sender, $eventArgs) Set-UiResourceColumns $sender })

		if ( $script:form -is [AgentsWSL.MonitorAwareForm] ) {
			$fit = {
				param( $sender, $eventArgs )
				Set-UiResourceLayout $script:resourceCharts.Parent $sender.MonitorDpi
			}
			$script:form.Add_Load( $fit )
			$script:form.Add_MonitorMetricsChanged( $fit )
		}
	} finally {
		$page.ResumeLayout($true)
	}
}

function Update-UiResourceCharts ($Snapshot) {

	if ( -not $Snapshot ) { return }

	$state       = [string]$Snapshot.State
	$detail      = [string]$Snapshot.Message
	$plotMessage = 'No samples'
	$text        = switch ( $state ) {
		'Starting' {
			$plotMessage = 'Waiting for samples'
			'Starting resource monitor'
		}
		'Running' {
			$plotMessage = ''
			$detail      = 'Collecting resource measurements once per second while this page is visible.'
			'Monitoring resources'
		}
		'Stopped' {
			$detail = 'The agents distro is stopped. Monitoring resumes when it runs again.'
			'Distro stopped'
		}
		'Stopping' { 'WSL shutdown pending' }
		'Paused' { 'Resource monitoring paused' }
		'Unavailable' { 'Retrying resource monitor' }
		'Idle' { '' }
		default { $state = 'Unavailable'; 'Resource status unavailable' }
	}
	Set-UiResourceStatus -State $state -Text $text -Detail $detail
	$samples = [AgentsWSL.ResourceSample[]]@($Snapshot.Samples)
	$script:resourceCharts.SetHistory([double]$Snapshot.Now, $samples, $plotMessage)
}
