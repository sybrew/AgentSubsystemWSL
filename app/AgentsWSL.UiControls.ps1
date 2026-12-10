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
