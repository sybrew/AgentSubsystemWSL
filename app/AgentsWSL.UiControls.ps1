# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Windows Forms initialization shared by the main window and Explorer dialogs.
$script:themeSettings = $null

function Initialize-AgentsForms {

	if ( 'AgentsDisplay' -as [type] ) { return }
	Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class AgentsDisplay {
	[DllImport( "user32.dll" )]
	public static extern bool SetProcessDpiAwarenessContext( IntPtr value );

	[DllImport( "user32.dll" )]
	public static extern IntPtr SetThreadDpiAwarenessContext( IntPtr value );
}
'@

	# This has to happen before the window toolkit loads. After that, Windows
	# has already decided to magnify the window, and the letters stay soft.
	if ( -not [AgentsDisplay]::SetProcessDpiAwarenessContext([IntPtr]::new(-4)) ) {
		[void][AgentsDisplay]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
	}
	Add-Type -AssemblyName System.Windows.Forms
	Add-Type -AssemblyName System.Drawing
	[System.Windows.Forms.Application]::EnableVisualStyles()
	[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)
}

function Get-UiThemeMode {

	if ( [Windows.Forms.SystemInformation]::HighContrast ) {
		return 'HighContrast'
	}

	try {
		if ( $null -eq $script:themeSettings ) {
			$script:themeSettings = [Windows.UI.ViewManagement.UISettings, Windows.UI.ViewManagement, ContentType = WindowsRuntime]::new()
		}
		$color = $script:themeSettings.GetColorValue([Windows.UI.ViewManagement.UIColorType, Windows.UI.ViewManagement, ContentType = WindowsRuntime]::Foreground)

		if ( (5 * $color.G + 2 * $color.R + $color.B) -gt (8 * 128) ) {
			return 'Dark'
		}
	} catch {
		$preference = [Microsoft.Win32.Registry]::GetValue('HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize', 'AppsUseLightTheme', 1)

		if ( $null -ne $preference -and $preference -eq 0 ) {
			return 'Dark'
		}
	}

	return 'Light'
}

function Get-UiIconMode ( [string] $Mode ) {
	if ( $Mode -eq 'Light' ) { return 'Light' }

	if ( $Mode -eq 'HighContrast' -and [Drawing.SystemColors]::Window.GetBrightness() -gt 0.5 ) {
		return 'Light'
	}

	return 'Dark'
}

function New-UiIcon ( $Owner, [string] $Mode ) {

	$assets = Join-Path $PSScriptRoot '../assets'
	$light  = Join-Path $assets 'AgentsWSL.Light.ico'
	$path   = Join-Path $assets 'AgentsWSL.ico'

	if ( $Mode -eq 'Light' -and [IO.File]::Exists( $light ) ) {
		$path = $light
	}

	# Each owner releases its own icons after the native control has finished using them.
	$icon = [Drawing.Icon]::new( $path )
	$Owner.Add_Disposed( { $icon.Dispose() }.GetNewClosure() )

	return $icon
}

# Named actions on the left. Keep the two utility groups and switch
# together on the right, wrapping them as a unit on narrower windows.
function New-UiCommandToolbar ( [string] $Name ) {

	$bar             = [AgentsWSL.CommandToolbar]::new()
	$bar.Name        = $Name
	$bar.ColumnCount = 4
	$bar.RowCount    = 2
	$bar.AutoSize    = $true
	$bar.Dock        = 'Fill'
	[void] $bar.RowStyles.Add( [Windows.Forms.RowStyle]::new( 'AutoSize' ) )
	[void] $bar.RowStyles.Add( [Windows.Forms.RowStyle]::new( 'AutoSize' ) )
	[void] $bar.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
	[void] $bar.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'AutoSize' ) )
	[void] $bar.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'AutoSize' ) )
	[void] $bar.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'AutoSize' ) )

	return $bar
}

function Register-UiButtonMenu ( $Button, $Menu ) {

	$Button.ContextMenuStrip = $Menu
	$Button.Add_Click({
		param( $sender, $eventArgs )
		$origin = [Drawing.Point]::new( $sender.Width, $sender.Height )
		$sender.ContextMenuStrip.Show( $sender, $origin, 'BelowLeft' )
	})
	$Button.Add_PreviewKeyDown({
		param( $sender, $eventArgs )
		if ( $eventArgs.KeyCode -eq 'Down' ) { $eventArgs.IsInputKey = $true }
	})
	$Button.Add_KeyDown({
		param( $sender, $eventArgs )
		if ( $eventArgs.KeyCode -eq 'Down' ) {
			$eventArgs.SuppressKeyPress = $true
			$sender.PerformClick()
		}
	})
	$Button.Add_Disposed({ $Menu.Dispose() }.GetNewClosure())
}

function New-UiButton {
	param([string] $Text, [string] $Name)

	$button                         = New-Object AgentsWSL.ThemeButton
	$button.Text                    = $Text
	$button.Name                    = $Name
	$button.AccessibleName          = $Text.Replace('&', '').TrimStart('+', ' ')
	$button.AutoSize                = $true
	$button.AutoSizeMode            = 'GrowAndShrink'
	$button.Padding                 = [System.Windows.Forms.Padding]::new(6, 2, 6, 2)
	$button.UseVisualStyleBackColor = $true

	return $button
}

function New-UiLabel {
	param([string] $Text)

	$label             = New-Object System.Windows.Forms.Label
	$label.Text        = $Text
	$label.AutoSize    = $true
	$label.Anchor      = 'Left'
	$label.UseMnemonic = $false

	return $label
}

function Initialize-UiHomeDialog ( $Dialog, [string] $Title ) {

	$Dialog.Text                = $Title
	$Dialog.StartPosition       = 'CenterParent'
	$Dialog.FormBorderStyle     = 'Sizable'
	$Dialog.MinimizeBox         = $false
	$Dialog.MaximizeBox         = $false
	$Dialog.ShowInTaskbar       = $false
	$Dialog.Icon                = $script:form.Icon
	$Dialog.Font                = $script:uiFont
	$Dialog.AutoScaleDimensions = [Drawing.SizeF]::new( 96, 96 )
	$Dialog.AutoScaleMode       = 'Dpi'
}

function New-UiHomeDialogLayout {

	$layout             = [Windows.Forms.TableLayoutPanel]::new()
	$layout.Dock        = 'Fill'
	$layout.Padding     = [Windows.Forms.Padding]::new( 24, 20, 24, 20 )
	$layout.ColumnCount = 1
	[void] $layout.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )

	return $layout
}

function New-UiHomeDialogActions {

	$actions               = New-UiLine
	$actions.FlowDirection = 'RightToLeft'
	$actions.WrapContents  = $false
	$actions.Margin        = [Windows.Forms.Padding]::new( 0, 12, 0, 0 )

	return $actions
}

function Set-UiHomeDialogActionStyle ( $Button, [switch] $Trailing ) {

	$Button.MinimumSize = [Drawing.Size]::new( 80, 0 )
	$Button.Padding     = [Windows.Forms.Padding]::new( 10, 4, 10, 4 )
	$Button.Margin      = if ( $Trailing ) {
		[Windows.Forms.Padding]::Empty
	} else {
		[Windows.Forms.Padding]::new( 0, 0, 8, 0 )
	}
}

function New-UiSettingsList ( $Layout ) {

	$viewport            = [Windows.Forms.Panel]::new()
	$viewport.Dock       = 'Fill'
	$viewport.AutoScroll = $true
	$viewport.Margin     = [Windows.Forms.Padding]::Empty
	Add-UiLine $Layout $viewport -Fill
	$list              = [Windows.Forms.TableLayoutPanel]::new()
	$list.Name         = 'RestrictionList'
	$list.Dock         = 'Top'
	$list.AutoSize     = $true
	$list.AutoSizeMode = 'GrowAndShrink'
	$list.ColumnCount  = 1
	[void] $list.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
	$viewport.Controls.Add($list)

	return $list
}

function Set-UiSettingsLayout ( $Dialog, [Drawing.Rectangle] $WorkingArea ) {

	$state    = $Dialog.Tag
	$list     = $state.List
	$layout   = $list.Parent.Parent
	$footer   = $Dialog.CancelButton.Parent
	$editor   = $state['Editor']
	$frame    = $Dialog.Size - $Dialog.ClientSize
	$outer    = $layout.Padding.Horizontal + $frame.Width
	$scale    = $Dialog.MonitorDpi / 96.0
	$line     = $Dialog.Font.Height
	$minWidth = [Math]::Max( $footer.PreferredSize.Width, [int]( 304 * $scale ) ) + $outer
	$width    = if ( $state.Resized ) { $Dialog.Width } else { [int]( 584 * $scale ) + $frame.Width }
	$width    = [Math]::Min( $WorkingArea.Width, [Math]::Max( $minWidth, $width ) )
	$space    = [Drawing.Size]::new( [Math]::Max( 1, $width - $outer ), 0 )
	$fixed    = $frame.Height + $layout.Padding.Vertical + $footer.PreferredSize.Height + $footer.Margin.Vertical

	# Use the new monitor's font metrics, never the previously scaled height.
	# The editor takes spare height and the body scrolls only below its minimum.
	$state.Fitting = $true
	try {
		$Dialog.MinimumSize = [Drawing.Size]::new(
			[Math]::Min( $WorkingArea.Width, $minWidth ),
			[Math]::Min( $WorkingArea.Height, $fixed + 4 * $line )
		)
		$Dialog.Width = $width
		$list.MinimumSize = [Drawing.Size]::Empty

		# Native single-line inputs keep their old row height when a monitor
		# scales down. Measure the current font before sizing the dialog.
		foreach ( $field in $state['SingleLineFields'] ) {
			$row          = $list.RowStyles[$list.GetRow( $field )]
			$row.SizeType = 'Absolute'
			$row.Height   = $field.PreferredHeight + $field.Margin.Vertical
		}

		if ( $state['Feedback'] -and -not $state['EditorFrame'] ) {
			Set-UiRestrictionStatusSize $state
		}
		$extra = if ( $editor ) { 2 * $line } else { 0 }

		if ( $state['EditorFrame'] ) {
			# Keep the editor usable at minimum width. The body only needs a
			# second scrollbar if the monitor cannot fit even five text lines.
			$panel = $state.EditorFrame
			$panel.MinimumSize = [Drawing.Size]::new( 0, $panel.PreferredHeight )
			$narrow = [Drawing.Size]::new( $minWidth - $outer, 0 )
			$minimum = $fixed + $list.GetPreferredSize( $narrow ).Height
			$list.Parent.AutoScroll = $minimum -gt $WorkingArea.Height
			$Dialog.MinimumSize = [Drawing.Size]::new( $Dialog.MinimumSize.Width, [Math]::Min( $WorkingArea.Height, $minimum ) )
			$extra = 10 * $line
		}

		$height = if ( $state.Resized ) {
			$Dialog.Height
		} else {
			$fixed + $list.GetPreferredSize( $space ).Height + $extra
		}
		$Dialog.Height = [Math]::Min( $WorkingArea.Height, $height )
		$Dialog.Left = [Math]::Max( $WorkingArea.Left, [Math]::Min( $Dialog.Left, $WorkingArea.Right - $Dialog.Width ) )
		$Dialog.Top  = [Math]::Max( $WorkingArea.Top, [Math]::Min( $Dialog.Top, $WorkingArea.Bottom - $Dialog.Height ) )
	} finally {
		$state.Fitting = $false
	}
	$list.MinimumSize = [Drawing.Size]::new( 0, $list.Parent.ClientSize.Height )
}

function Set-UiDialogTheme ( $Dialog, [bool] $Dark ) {

	$Dialog.DarkTitleBar = $Dark
	[AgentsWSL.AppTheme]::Apply( $Dialog, $Dark )
	$state = $Dialog.Tag
	if ( $state -isnot [hashtable] -or -not $state['FitSettings'] ) { return }

	if ( -not [Windows.Forms.SystemInformation]::HighContrast ) {
		$tone = if ( $Dark ) { 199 } else { 77 }

		foreach ( $label in $state['Descriptions'] ) {
			$label.ForeColor = [Drawing.Color]::FromArgb( $tone, $tone, $tone )
		}
	}

	# Flat and standard buttons have different preferred heights.
	if ( $Dialog.Visible -and -not $state.Fitting ) {
		& $state.FitSettings $Dialog
	}
}

function Register-UiSettingsLayout ( $Dialog ) {

	$viewport = $Dialog.Tag.List.Parent
	$fit = {
		param( $owner, $eventArgs )
		Set-UiSettingsLayout $owner ( [Windows.Forms.Screen]::GetWorkingArea( $owner ) )
	}
	$Dialog.Tag.FitSettings = $fit
	$Dialog.Add_Load( $fit )
	$Dialog.Add_MonitorMetricsChanging({ param( $owner, $eventArgs ) $owner.Tag.Fitting = $true })
	$Dialog.Add_MonitorMetricsChanged( $fit )
	$Dialog.Add_ResizeBegin({ param( $owner, $eventArgs ) $owner.Tag.ResizeStart = $owner.Size })
	$Dialog.Add_ResizeEnd({
		param( $owner, $eventArgs )
		if ( $owner.Size -ne $owner.Tag.ResizeStart ) { $owner.Tag.Resized = $true }
	})
	$viewport.Add_ClientSizeChanged({
		param( $sender, $eventArgs )
		$state = $sender.FindForm().Tag
		if ( $state -and -not $state.Fitting ) {
			$state.List.MinimumSize = [Drawing.Size]::new( 0, $sender.ClientSize.Height )
		}
	})
}
