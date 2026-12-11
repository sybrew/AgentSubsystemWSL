# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

function Start-UiWorkspaceSetup {

	$directory = Split-Path -Parent $PSScriptRoot
	$engine = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
	$setup = Join-Path $directory 'Setup.ps1'
	Start-Process -FilePath $engine -WorkingDirectory $directory -ArgumentList ('-NoLogo -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $setup)
}

function Show-UiFirstRun {

	$window = [AgentsWSL.MonitorAwareForm]::new()
	$timer = [Windows.Forms.Timer]::new()

	try {
		$window.Name = 'WorkspaceSetup'
		$window.Text = 'AgentSubSystem'
		$window.Font = $script:uiFont
		$window.StartPosition = 'CenterScreen'
		$window.FormBorderStyle = 'FixedDialog'
		$window.MaximizeBox = $false
		$window.AutoScaleDimensions = [Drawing.SizeF]::new(96, 96)
		$window.AutoScaleMode = 'Dpi'
		$window.AutoSize = $true
		$window.AutoSizeMode = 'GrowAndShrink'
		$mode = Get-UiThemeMode
		$window.Icon = New-UiIcon $window (Get-UiIconMode $mode)
		$window.DarkTitleBar = $mode -eq 'Dark'
		$layout = [Windows.Forms.FlowLayoutPanel]::new()
		$layout.FlowDirection = 'TopDown'
		$layout.WrapContents = $false
		$layout.AutoSize = $true
		$layout.AutoSizeMode = 'GrowAndShrink'
		$layout.Padding = [Windows.Forms.Padding]::new(18)
		$description = New-UiLabel 'Set up the Linux workspace to start using your coding tools.'
		$description.MaximumSize = [Drawing.Size]::new(340, 0)
		$description.Margin = [Windows.Forms.Padding]::new(3, 3, 3, 14)
		$button = New-UiButton '&Set up workspace' 'SetUpWorkspace'
		$button.DialogResult = 'OK'
		$layout.Controls.Add($description)
		$layout.Controls.Add($button)
		$window.Controls.Add($layout)
		$window.AcceptButton = $button
		[AgentsWSL.AppTheme]::Apply($window, $window.DarkTitleBar)

		$timer.Interval = 250
		$timer.Add_Tick({
			if ( $script:setupClose.WaitOne(0) ) { $window.Close() }
			elseif ( $script:showWindow.WaitOne(0) ) { $window.WindowState = 'Normal'; $window.Activate() }
		})
		$timer.Start()
		if ( $window.ShowDialog() -eq 'OK' ) { Start-UiWorkspaceSetup }
	} finally {
		$timer.Dispose()
		$window.Dispose()
	}
}
