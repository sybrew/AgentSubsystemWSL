# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

function Open-UiAboutLink ([string]$Address) {
	try {
		Start-Process -FilePath $Address -ErrorAction Stop
	} catch {
		Show-UiError 'Windows could not open this link in your browser.' -Failure $_ -Operation 'Open About link'
	}
}

function Set-UiAboutIcon ($Button, [string]$Asset, [int]$Dpi, [Drawing.Color]$Color) {

	# WinForms measures the whole image for ImageBeforeText. Leave clear space
	# on the text-facing side so the native button sizes and draws both pieces.
	$size       = [int][Math]::Round(16 * $Dpi / 96.0)
	$gap        = [AgentsWSL.ThemeButton]::IconTextGap($Dpi)
	$left       = if ( $Button.RightToLeft -eq 'Yes' ) { $gap } else { 0 }
	$path       = Join-Path (Split-Path -Parent $PSScriptRoot) ('assets\' + $Asset)
	$source     = [Drawing.Image]::FromFile($path)
	$bitmap     = [Drawing.Bitmap]::new(($size + $gap), $size)
	$graphics   = [Drawing.Graphics]::FromImage($bitmap)
	$attributes = [Drawing.Imaging.ImageAttributes]::new()

	try {
		$matrix          = [Drawing.Imaging.ColorMatrix]::new()
		$matrix.Matrix40 = $Color.R / 255.0
		$matrix.Matrix41 = $Color.G / 255.0
		$matrix.Matrix42 = $Color.B / 255.0
		$attributes.SetColorMatrix($matrix)
		$graphics.InterpolationMode = 'HighQualityBicubic'
		$graphics.PixelOffsetMode   = 'HighQuality'
		$graphics.DrawImage($source, [Drawing.Rectangle]::new($left, 0, $size, $size), 0, 0, $source.Width, $source.Height, 'Pixel', $attributes)
		$old          = $Button.Image
		$Button.Image = $bitmap
		$bitmap       = $null

		if ( $old ) {
			$old.Dispose()
		}
	} finally {
		$attributes.Dispose()
		$graphics.Dispose()
		$source.Dispose()

		if ( $bitmap ) {
			$bitmap.Dispose()
		}
	}
}

function Set-UiAboutTheme ([bool]$Dark) {

	$about = $script:tabs.TabPages['About']

	if ( -not $about ) { return }

	$author           = $about.Controls.Find('AboutAuthor', $true)[0]
	$project          = $about.Controls.Find('AboutProject', $true)[0]
	$sponsor          = $about.Controls.Find('AboutSponsor', $true)[0]
	$link             = if ( $Dark ) { [AgentsWSL.AppTheme]::Accent } else { [Drawing.SystemColors]::HotTrack }
	$author.LinkColor = $author.ActiveLinkColor = $author.VisitedLinkColor = $link
	$mark             = if ( $Dark ) { [Drawing.Color]::White } else { [Drawing.Color]::Black }
	$heart            = if ( $Dark ) { [Drawing.ColorTranslator]::FromHtml('#f778ba') } else { [Drawing.ColorTranslator]::FromHtml('#bf3989') }

	if ( [Windows.Forms.SystemInformation]::HighContrast ) {
		$mark = $heart = [Drawing.SystemColors]::ControlText
	}
	$dpi = [Math]::Max(96, $script:form.MonitorDpi)
	Set-UiAboutIcon $project 'GitHub.png' $dpi $mark
	Set-UiAboutIcon $sponsor 'GitHubSponsors.png' $dpi $heart
}

function New-UiAboutPage {

	# A scrolling table can keep the height measured while the tab was hidden.
	# Let the tab scroll a content-sized table, including its bottom padding.
	$page              = New-UiPage 'About'
	$tab               = $page.Parent
	$page.Padding      = $tab.Padding
	$tab.Padding       = [Windows.Forms.Padding]::Empty
	$tab.AutoScroll    = $true
	$page.AutoScroll   = $false
	$page.AutoSize     = $true
	$page.AutoSizeMode = 'GrowAndShrink'
	$page.Dock         = 'Top'
	$tab.Add_SizeChanged({
		param($sender, $eventArgs)

		# Adding a scrollbar can wrap a line after WinForms measured the extent.
		if ( $sender.VerticalScroll.Visible -and $sender.DisplayRectangle.Height -ne $sender.Controls[0].Height ) {
			$sender.PerformLayout()
		}
	})

	$exe     = Join-Path (Split-Path -Parent $PSScriptRoot) 'AgentsWSL.exe'
	$version = if ( [IO.File]::Exists($exe) ) {
		[Diagnostics.FileVersionInfo]::GetVersionInfo($exe).ProductVersion
	} else { 'source build' }
	$title       = New-UiLabel "AgentSubSystem $version"
	$title.Name  = 'AboutVersion'
	$headingFont = [Drawing.Font]::new($script:form.Font.FontFamily, 15, [Drawing.FontStyle]::Bold)
	$title.Font  = $headingFont
	$title.Add_Disposed({ $headingFont.Dispose() }.GetNewClosure())
	$title.Margin = [Windows.Forms.Padding]::new(3, 6, 3, 6)
	Add-UiLine $page $title

	foreach ( $text in @(
		'Launch Linux tools and connect Windows editors to a WSL workspace over SSH.'
		'Choose which Windows folders to share and whether each one is writable.'
		'Folder permissions apply inside WSL. Windows apps run with your Windows account.'
		'Runs on Windows 11 x64 with WSL 2, Windows PowerShell, .NET Framework and Windows OpenSSH.'
		'The package includes the launcher and an SSH adapter. Setup installs Ubuntu and Linux tools.'
	) ) {
		$label        = New-UiLabel $text
		$label.Dock   = 'Fill'
		$label.Margin = [Windows.Forms.Padding]::new(3, 2, 3, 2)
		Add-UiLine $page $label
	}

	$author      = [Windows.Forms.LinkLabel]::new()
	$author.Name = 'AboutAuthor'
	$author.Text = 'By Sybre Waaijer'
	$author.Links.Add(3, $author.Text.Length - 3, 'https://github.com/sybrew') | Out-Null
	$author.AutoSize              = $true
	$author.Anchor                = 'Left'
	$author.LinkBehavior          = 'AlwaysUnderline'
	$author.AccessibleDescription = 'Open the author profile on GitHub.'
	$author.Add_LinkClicked({ param($sender, $eventArgs) Open-UiAboutLink $eventArgs.Link.LinkData })
	$author.Margin = [Windows.Forms.Padding]::new(3, 12, 3, 3)
	Add-UiLine $page $author
	$actions      = New-UiLine
	$homepage     = New-UiButton 'Homepage' 'AboutHomepage'
	$homepage.Tag = 'https://agentsubsystem.com/'
	$project      = New-UiButton 'Project on GitHub' 'AboutProject'
	$project.Tag  = 'https://github.com/sybrew/AgentSubsystemWSL'
	$sponsor      = New-UiButton 'Sponsor' 'AboutSponsor'
	$sponsor.Tag  = 'https://github.com/sponsors/sybrew'

	foreach ( $button in $homepage, $project, $sponsor ) {
		$button.TextImageRelation = 'ImageBeforeText'
		$button.Add_Click({ param($sender, $eventArgs) Open-UiAboutLink $sender.Tag })
		$button.Add_Disposed({ param($sender, $eventArgs) if ( $sender.Image ) { $sender.Image.Dispose() } })
		$actions.Controls.Add($button)
	}
	Add-UiLine $page $actions
	$updateArt = { Set-UiAboutTheme ($script:uiThemeMode -eq 'Dark') }
	$script:form.Add_Shown($updateArt)
	$script:form.Add_MonitorMetricsChanged($updateArt)
}
