# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

. ( Join-Path $PSScriptRoot 'AgentsWSL.UiControls.ps1' )

function Show-AgentsExplorerShareDialog( [string] $App, [string] $Folder ) {

	Initialize-AgentsForms
	$windows = Join-Path $PSScriptRoot '../windows'

	if ( -not ('AgentsWSL.MonitorAwareForm' -as [type]) ) {
		$files = @( 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs' ) | ForEach-Object { Join-Path $windows $_ }
		Add-Type -Path $files -ReferencedAssemblies 'System.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', 'Accessibility.dll'
	}

	if ( -not ('AgentsWSL.ExplorerMenus' -as [type]) ) {
		Add-Type -Path ( Join-Path $windows 'AgentsWSL.ExplorerMenus.cs' )
	}
	$appName = [AgentsWSL.ExplorerMenus]::GetAppName( $App )
	$dialog  = [AgentsWSL.MonitorAwareForm]::new()
	$mode    = Get-UiThemeMode

	try {
		$dialog.Text                = 'Open with AgentSubSystem'
		$dialog.Name                = 'ExplorerShare'
		$dialog.Icon                = New-UiIcon $dialog ( Get-UiIconMode $mode )
		$dialog.Font                = [Drawing.SystemFonts]::MessageBoxFont
		$dialog.AutoScaleDimensions = [Drawing.SizeF]::new( 96, 96 )
		$dialog.AutoScaleMode       = 'Dpi'
		$dialog.StartPosition       = 'CenterScreen'
		$dialog.FormBorderStyle     = 'FixedDialog'
		$dialog.MinimizeBox         = $false
		$dialog.MaximizeBox         = $false
		$dialog.ClientSize          = [Drawing.Size]::new( 472, 310 )
		$dialog.Padding             = [Windows.Forms.Padding]::new( 24, 20, 24, 20 )

		$viewport            = [Windows.Forms.Panel]::new()
		$viewport.Dock       = 'Fill'
		$viewport.AutoScroll = $true
		$fields              = [Windows.Forms.TableLayoutPanel]::new()
		$fields.Dock         = 'Top'
		$fields.AutoSize     = $true
		$fields.AutoSizeMode = 'GrowAndShrink'
		$fields.ColumnCount  = 1
		[void] $fields.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
		$viewport.Controls.Add( $fields )

		$heading      = New-UiLabel ( 'Share this folder and open it in {0}?' -f $appName )
		$heading.Font = [Drawing.Font]::new( $dialog.Font, [Drawing.FontStyle]::Bold )
		$heading.Add_Disposed({ param( $sender, $eventArgs ) $sender.Font.Dispose() })
		$heading.Dock   = 'Top'
		$heading.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 6 )
		$fields.Controls.Add( $heading )

		$path          = New-UiLabel $Folder
		$path.Name     = 'SelectedFolder'
		$path.Dock     = 'Top'
		$path.Margin   = [Windows.Forms.Padding]::new( 0, 0, 0, 14 )
		$fields.Controls.Add( $path )

		$readOnly         = [Windows.Forms.RadioButton]::new()
		$readOnly.Name    = 'ReadOnlyAccess'
		$readOnly.Text    = 'Read-&only (view files)'
		$readOnly.Checked = $true
		$readWrite        = [Windows.Forms.RadioButton]::new()
		$readWrite.Name   = 'ReadWriteAccess'
		$readWrite.Text   = 'Read-&write (create, change, and delete files)'

		foreach ( $choice in $readOnly, $readWrite ) {
			$choice.AutoSize       = $true
			$choice.Dock           = 'Top'
			$choice.AccessibleName = $choice.Text.Replace( '&', '' )
			$choice.Margin         = [Windows.Forms.Padding]::new( 0, 2, 0, 4 )
			$fields.Controls.Add( $choice )
		}

		$notice = New-UiLabel 'All apps in agents will have this access until you change it on Folder access. Adding this folder keeps running sessions open.'
		$notice.Dock   = 'Top'
		$notice.Margin = [Windows.Forms.Padding]::new( 0, 10, 0, 0 )
		$fields.Controls.Add( $notice )

		$actions               = [Windows.Forms.FlowLayoutPanel]::new()
		$actions.Dock          = 'Bottom'
		$actions.AutoSize      = $true
		$actions.AutoSizeMode  = 'GrowAndShrink'
		$actions.FlowDirection = 'RightToLeft'
		$actions.WrapContents  = $false
		$actions.Padding       = [Windows.Forms.Padding]::new( 0, 16, 0, 0 )
		$share                 = New-UiButton '&Share and open' 'ShareAndOpen'
		$cancel                = New-UiButton 'Cancel' 'CancelShare'

		foreach ( $button in $share, $cancel ) {
			$button.MinimumSize = [Drawing.Size]::new( 80, 0 )
			$button.Padding     = [Windows.Forms.Padding]::new( 10, 4, 10, 4 )
		}
		$share.Margin        = [Windows.Forms.Padding]::new( 0, 0, 8, 0 )
		$cancel.Margin       = [Windows.Forms.Padding]::Empty
		$share.DialogResult  = 'OK'
		$cancel.DialogResult = 'Cancel'
		$share.TabIndex      = 0
		$cancel.TabIndex     = 1
		$actions.TabIndex    = 1
		$actions.Controls.AddRange( @($cancel, $share) )
		$dialog.Controls.AddRange( @($viewport, $actions) )
		$dialog.AcceptButton = $share
		$dialog.CancelButton = $cancel
		$dialog.DarkTitleBar = $mode -eq 'Dark'
		[AgentsWSL.AppTheme]::Apply( $dialog, $dialog.DarkTitleBar )

		$dialog.Add_Load({
			$area               = [Windows.Forms.Screen]::GetWorkingArea( $dialog )
			$dialog.Width       = [Math]::Min( $dialog.Width, $area.Width )
			$width              = $dialog.ClientSize.Width - $dialog.Padding.Horizontal
			$height             = $fields.GetPreferredSize( [Drawing.Size]::new( $width, 0 ) ).Height
			$frame              = $dialog.Height - $dialog.ClientSize.Height
			$dialog.Height      = [Math]::Min( $area.Height, $frame + $height + $actions.PreferredSize.Height + $dialog.Padding.Vertical )
			$dialog.ActiveControl = $readOnly
		})

		if ( $dialog.ShowDialog() -eq 'OK' ) {
			if ( $readWrite.Checked ) { return 'read-write' }
			return 'read-only'
		}
	} finally {
		$dialog.Dispose()
	}
}

function Start-AgentsExplorerShareProgress( [string] $Folder, [switch] $Waiting ) {

	if ( -not [Environment]::UserInteractive ) { return }

	if ( -not ('AgentsWSL.ExplorerProgress' -as [type]) ) {
		Add-Type -Path ( Join-Path $PSScriptRoot '../windows/AgentsWSL.ExplorerProgress.cs' )
	}
	return [AgentsWSL.ExplorerProgress]::new( $Folder, [bool] $Waiting )
}
