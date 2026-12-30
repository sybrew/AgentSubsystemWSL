# Invoked by the WinForms self-test after showing its isolated settings form.
function Assert-UiDialogStartupDpi {

	# A dialog opened on the other display can be born at that DPI without
	# receiving a move message. Substitute only the handle's first DPI reading.
	$dialog = [AgentsWSL.MonitorAwareForm]::new()

	try {
		$dialog.SuspendLayout()
		Initialize-UiHomeDialog $dialog 'Display fixture'
		$dialog.StartPosition = 'Manual'
		$dialog.Opacity = 0
		$layout = New-UiHomeDialogLayout
		$dialog.Controls.Add($layout)
		$dialog.ResumeLayout($true)
		$systemDpi = [int]$dialog.CurrentAutoScaleDimensions.Width
		$otherDpi  = if ( $systemDpi -eq 96 ) { 144 } else { 96 }
		$original  = $dialog.Font.SizeInPoints
		[void]$dialog.Handle
		$dialog.GetType().GetProperty('MonitorDpi').SetValue($dialog, $otherDpi, $null)
		$dialog.Show($script:form)
		$expected = $original * $otherDpi / $systemDpi
		Assert-Ui ([Math]::Abs($dialog.Font.SizeInPoints - $expected) -lt 0.01 -and
			[Math]::Abs($layout.Padding.Left - 24 * $otherDpi / 96.0) -le 1) 'A popup starts with the font and padding of its own display'
		[AgentsTestMonitor]::MoveDialog($dialog, $otherDpi, $systemDpi)
		Assert-Ui ([Math]::Abs($dialog.Font.SizeInPoints - $original) -lt 0.01) 'A popup returns to the original font without compounding scale'
	} finally {
		$dialog.Dispose()
	}
}

function Assert-UiHomeMonitorChanges {

	$form    = $script:form
	$bounds  = $form.Bounds
	$start   = $form.MonitorDpi
	$config  = $script:config
	$box     = $script:workspaceSelector
	$toolbar = $script:showMissingApps.Parent
	$active  = 'Example workspace'

	try {
		$script:config = @{} + $config
		$script:config['NamedWorkspaces'] = @(@{ Name = $active; Folders = @('first', 'second') })
		$script:config['ActiveWorkspace'] = $active
		Update-UiWorkspaceSelector
		$script:tabs.SelectTab('Home')
		Assert-UiDialogStartupDpi

		foreach ( $dpi in 96, 144, 96, 144 ) {
			$scale = $dpi / 96.0
			[AgentsTestMonitor]::Change($form.Handle, $dpi, $bounds.X, $bounds.Y, [int](820 * $scale), [int](570 * $scale))
			[Windows.Forms.Application]::DoEvents()
			$row = $box.Parent
			Assert-Ui ($box.Visible -and $box.Text -ceq $active -and $row.ClientRectangle.Contains($box.Bounds) -and
				$box.Height -eq $box.PreferredHeight -and $row.Height -eq $box.Height + $box.Margin.Vertical) "Workspace fits its current native height at $dpi DPI"
			Assert-Ui ($toolbar.Bottom -le $row.Top -and $row.Bottom -le $script:homeAppGrid.Parent.Top) "Home groups do not overlap at $dpi DPI"
			$toggle = $script:showMissingApps
			$power  = $toolbar.Controls['HomePower']
			Assert-Ui ($toggle.Left -gt $power.Right -and $toolbar.ClientRectangle.Contains($toggle.Bounds) -and
				[Math]::Abs(($toggle.Top + $toggle.Bottom) - ($power.Top + $power.Bottom)) -le 2) "Home switch aligns with Power at $dpi DPI"

			foreach ( $kind in 'IDE over SSH', 'CLI' ) {
				$heading = $script:homeSections[$kind].GetControlFromPosition(0, 0)
				$ratio   = $heading.Font.SizeInPoints / $form.Font.SizeInPoints
				Assert-Ui ($heading.Font.Bold -and [Math]::Abs($ratio - 1.10) -lt 0.01 -and
					$heading.Height -ge $heading.PreferredHeight) "$kind heading follows the body font at $dpi DPI"
			}
		}
	} finally {
		$script:config = $config
		Update-UiWorkspaceSelector
		[AgentsTestMonitor]::Change($form.Handle, $start, $bounds.X, $bounds.Y, $bounds.Width, $bounds.Height)
		[Windows.Forms.Application]::DoEvents()
	}
}

function Invoke-UiHomeChecks {

	$previousApps = @(Get-UiHomeApps)
	$previousTab  = $script:tabs.SelectedTab
	$script:tabs.SelectTab('Home')
	# These are the controls created before initial form autoscaling, just like
	# Start from the Windows shortcut. Rebuilt fixture controls skip that transition.
	$startupTile = @($script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -ceq 'ssh:claude' })[0]
	$toolbar = $script:form.Controls.Find('HomeToolbar', $true)[0]
	$viewport = $script:homeAppGrid.Parent
	$actions = $toolbar.Controls['HomeToolbarActions']
	$lastAction = ($actions.Controls | ForEach-Object { $_.Bottom + $_.Margin.Bottom } | Measure-Object -Maximum).Maximum
	$lastBottom = [Math]::Max($actions.Top + $lastAction, $toolbar.Controls['HomePower'].Bottom + $toolbar.Controls['HomePower'].Margin.Bottom)
	if ( [Math]::Abs($viewport.Top - ($toolbar.Top + $lastBottom + $toolbar.Margin.Bottom + $viewport.Margin.Top)) -gt 1 ) {
		throw 'The Home launcher list must start immediately below the last visible toolbar row.'
	}

	foreach ( $mode in @('Light', 'Dark', $script:uiThemeMode) ) {
		Set-UiTheme -Mode $mode
		$script:form.PerformLayout()
		[Windows.Forms.Application]::DoEvents()
		$install = $startupTile.Setup.Bounds
		$info    = $startupTile.Info.Bounds
		$unit    = $startupTile.Card.Font.Height
		$frame   = $startupTile.Card.ClientRectangle

		if ( $startupTile.Setup.Visible -and ($install.Height -gt 3 * $unit -or $install.Width -gt 8 * $unit -or
			-not $frame.Contains($info) -or -not $frame.Contains($install) -or $info.IntersectsWith($install)) ) {
			throw "Startup Claude tile layout at $mode failed. Frame $frame, Install $install, Info $info, font height $unit, padding $($startupTile.Setup.Padding)."
		}
	}
	$previousReady       = $script:homeReady
	$previousMessage     = $script:homeCheckMessage
	$previousFailure     = $script:homeCheckFailed
	$script:testHomeApps = @(
		@{ Name = 'Grok'; Command = 'grok'; Kind = 'CLI'; Description = 'Terminal'; Available = $true }
		@{ Name = 'Grok Build'; Command = 'grok-build'; Kind = 'IDE'; Description = 'Desktop'; Available = $false }
		@{ Name = 'Codex'; Command = 'codex'; Kind = 'CLI'; Description = 'Terminal'; Available = $null }
		@{ Name = 'Antigravity'; Command = 'antigravity'; Kind = 'IDE'; Description = 'Desktop'; Available = $true }
		@{ Name = 'Antigravity CLI'; Command = 'agy'; Kind = 'CLI'; Description = 'Terminal'; Available = $true }
		@{ Name = 'Shell'; Command = ''; Kind = 'CLI'; Description = 'Terminal'; Available = $true }
	)
	$script:testHomeLaunches  = New-Object 'Collections.Generic.List[string]'
	$script:testHomeSetup     = New-Object 'Collections.Generic.List[string]'
	$script:testHomeRefreshes = 0

	function Assert-Home ([bool]$Pass, [string]$Message) { if ( -not $Pass ) { throw "Home regression: $Message" } }

	function Get-TestHomeTile ([string]$Command) {
		$script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -ceq $Command }
	}

	function Assert-CenteredHomeIcon ($Button) {

		$image = [Drawing.Bitmap]::new($Button.Width, $Button.Height)

		try {
			$Button.DrawToBitmap($image, $Button.ClientRectangle)
			$xs = [Collections.Generic.List[int]]::new()
			$ys = [Collections.Generic.List[int]]::new()

			for ( $y = 3; $y -lt $image.Height-3; $y++ ) {
				$background = $image.GetPixel(2, $y)

				for ( $x = 4; $x -lt $Button.Padding.Left-2; $x++ ) {
					if ( [Math]::Abs($image.GetPixel($x, $y).R-$background.R) -gt 38 ) {
						$xs.Add($x)
						$ys.Add($y)
					}
				}
			}
			Assert-Home ($xs.Count -gt 0) 'the fallback symbol was not painted'
			$xBounds = $xs | Measure-Object -Minimum -Maximum
			$yBounds = $ys | Measure-Object -Minimum -Maximum
			Assert-Home ([Math]::Abs($xBounds.Minimum+$xBounds.Maximum-$Button.Padding.Left) -le 3 -and
				[Math]::Abs($yBounds.Minimum+$yBounds.Maximum-$Button.Height) -le 3) 'the fallback symbol is off-center in its tile gutter'
		} finally {
			$image.Dispose()
		}
	}

	function Get-UiHomeApps { foreach ( $app in $script:testHomeApps ) { $app.Section = $app.Kind; $app } }

	function Start-UiAgent ([string]$Command) { $script:testHomeLaunches.Add($Command) }

	function Invoke-UiAppSetup ([string]$Action) { $script:testHomeSetup.Add($Action) }

	function Start-UiAppCheck { $script:testHomeRefreshes++ }

	function Save-SandboxConfig ($Data, $Path, $ExpectedHash) {
		& $script:testRealSave $Data $Path -ExpectedHash $ExpectedHash
	}

	function Assert-HomeSection ($Kind, [string[]]$Names) {

		$section = $script:form.Controls.Find(('HomeSection' + $Kind), $true)[0]
		Assert-Home ($section -is [Windows.Forms.TableLayoutPanel] -and $section.ColumnCount -eq 2) "$Kind needs two columns"
		$title = $section.GetControlFromPosition(0, 0)
		Assert-Home ($title -is [Windows.Forms.Label] -and $title.Text -ceq $Kind -and $section.GetColumnSpan($title) -eq 2) "$Kind heading must span both columns"

		for ( $index = 0; $index -lt $Names.Count; $index++ ) {
			$container = $section.GetControlFromPosition(($index % 2), (1 + [Math]::Floor($index / 2)))
			$tile      = @($script:homeAppTiles | Where-Object { [object]::ReferenceEquals($_.Container, $container) })
			Assert-Home ($tile.Count -eq 1 -and $tile[0].Launch.Tag.Name -ceq $Names[$index] -and $tile[0].Launch.Tag.Kind -ceq $Kind) "incorrect tile in $Kind at position $index"
			$button = $tile[0].Launch
			Assert-Home ($button.AccessibleName -ceq ('Launch ' + $Names[$index]) -and $button.TabStop) "$($Names[$index]) lost its accessible launch name or keyboard tab stop"
			$expectedIcon = $button.Tag.Command -cin @('grok-build', 'codex', 'antigravity', 'agy')
			Assert-Home ($button.HasInstalledIcon -eq $expectedIcon) "unexpected installed icon state on $($Names[$index])"
		}
	}

	try {
		# Check the production mapping independently of the apps present on the test machine.
		& {
			function Get-AgentsSshEditorExecutable ( $App ) { return "$App.exe" }
			function Get-Command { return [pscustomobject] @{ Source = 'grok.exe' } }
			Assert-Home ((& $script:testRealHomeIconSource 'ssh:grok-build') -ceq 'grok-build.exe') 'Grok Build SSH artwork must come from the installed editor'
			Assert-Home ((& $script:testRealHomeIconSource 'grok-build') -ceq 'grok-build.exe') 'Grok Build artwork must match in both launch modes'
			Assert-Home ((& $script:testRealHomeIconSource 'grok') -ceq 'grok-build.exe') 'Grok CLI should share the installed Grok Build icon'
			function Get-AgentsSshEditorExecutable ( $App ) { return $null }
			Assert-Home ((& $script:testRealHomeIconSource 'grok') -ceq 'grok.exe') 'Use the CLI icon when Grok Build is absent'
			Assert-Home ((& $script:testRealHomeIconSource 'codex') -ceq 'shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App') 'Codex must use its registered Windows app icon'
			Assert-Home ((& $script:testRealHomeIconSource 'ssh:codex') -ceq (& $script:testRealHomeIconSource 'codex')) 'Codex desktop and CLI must use the same local artwork'
		}

		$iconFile   = Join-Path $fixture 'Editor fixture.exe'
		$iconButton = New-Object AgentsWSL.HomeAppButton

		try {
			[IO.File]::Copy((Join-Path $PSScriptRoot '..\AgentsWSL.exe'), $iconFile)
			$iconButton.Configure('IDE', $iconFile)
			Assert-Home $iconButton.HasInstalledIcon 'a local executable with an icon should supply the IDE artwork'
			$iconButton.Text    = 'Example editor'
			$iconButton.Size    = [Drawing.Size]::new(220, 48)
			$iconButton.Enabled = $false
			$idleImage          = [Drawing.Bitmap]::new($iconButton.Width, $iconButton.Height)
			$busyImage          = [Drawing.Bitmap]::new($iconButton.Width, $iconButton.Height)

			try {
				$iconButton.DrawToBitmap($idleImage, $iconButton.ClientRectangle)
				$iconButton.IsLaunching = $true
				$iconButton.DrawToBitmap($busyImage, $iconButton.ClientRectangle)
				$changed = $false

				for ( $y = 0; $y -lt $idleImage.Height; $y++ ) {
					for ( $x = 0; $x -lt $idleImage.Width; $x++ ) {
						if ( $idleImage.GetPixel($x, $y).ToArgb() -eq $busyImage.GetPixel($x, $y).ToArgb() ) {
							continue
						}

						Assert-Home ($x -gt $idleImage.Width / 2) 'the progress indicator changed the existing title or logo'
						$changed = $true
					}
				}
				Assert-Home ($changed -and ($iconButton.AccessibilityObject.State -band [Windows.Forms.AccessibleStates]::Busy)) 'the busy glyph must be painted and accessible even when launch is disabled'
			} finally {
				$iconButton.IsLaunching = $false
				$idleImage.Dispose()
				$busyImage.Dispose()
			}
			[IO.File]::WriteAllText($iconFile, 'fixture with no icon')
			$iconButton.Configure('CLI', $iconFile)
			Assert-Home (-not $iconButton.HasInstalledIcon) 'an unreadable icon needs the terminal fallback'
			[IO.File]::Delete($iconFile)
			$iconButton.Configure('IDE', $iconFile)
			Assert-Home (-not $iconButton.HasInstalledIcon) 'a missing IDE needs the editor fallback'
			$iconButton.Configure('IDE', 'shell:AppsFolder\AgentSubSystem.Test.Missing!App')
			Assert-Home (-not $iconButton.HasInstalledIcon) 'a missing packaged app needs the editor fallback'

			$logo = Join-Path $fixture 'Tile.png'
			$variants = @{
				'64_altform-lightunplated'  = [Drawing.Color]::Navy
				'64_altform-unplated'       = [Drawing.Color]::Yellow
				'12_altform-lightunplated'  = [Drawing.Color]::Red
				'256_altform-lightunplated' = [Drawing.Color]::Red
			}
			$sample = [Drawing.Bitmap]::new(220, 48)
			$brush  = [Drawing.Graphics]::FromImage($sample)

			try {
				foreach ( $variant in $variants.Keys ) {
					$brush.Clear($variants[$variant])
					$sample.Save((Join-Path $fixture "Tile.targetsize-$variant.png"), [Drawing.Imaging.ImageFormat]::Png)
				}
				$iconButton.Configure('CLI', '', $logo)

				foreach ( $dark in $false, $true, $false ) {
					[AgentsWSL.AppTheme]::Apply($iconButton, $dark)
					$lightSurface = [Drawing.SystemColors]::Control.GetBrightness() -gt 0.5 -and
						(-not $dark -or [Windows.Forms.SystemInformation]::HighContrast)
					$expected = if ( $lightSurface ) { [Drawing.Color]::Navy } else { [Drawing.Color]::Yellow }

					foreach ( $state in 'Ready', 'Opening', 'Disabled', 'Restored' ) {
						$iconButton.Enabled     = $state -ne 'Disabled'
						$iconButton.IsLaunching = $state -eq 'Opening'
						$iconButton.DrawToBitmap($sample, $iconButton.ClientRectangle)
						$matches = @(foreach ( $x in 1..60 ) {
							if ( $sample.GetPixel($x, 24).ToArgb() -eq $expected.ToArgb() ) { $x }
						})

						# Compare the strongest text stroke with the button face. Avoid
						# the logo, progress ring and antialiased edge of the button.
						$contrast = 0

						if ( -not [Windows.Forms.SystemInformation]::HighContrast ) {
							foreach ( $y in 8..39 ) {
								$face = $sample.GetPixel(4, $y).G

								foreach ( $x in 84..148 ) {
									$contrast = [Math]::Max($contrast, [Math]::Abs($sample.GetPixel($x, $y).G - $face))
								}
							}
						}

						if ( $state -in 'Ready', 'Restored' ) {
							Assert-Home ($matches.Count -gt 8) "wrong package frame after theme or launch change (dark=$dark, state=$state)"
							if ( $state -eq 'Ready' ) { $readyContrast = $contrast }
							Assert-Home ($contrast -eq $readyContrast) 'the enabled caption should return to full contrast after launch'
							$center = $matches[[int]($matches.Count / 2)]
							continue
						}

						if ( -not [Windows.Forms.SystemInformation]::HighContrast ) {
							Assert-Home ($contrast -gt 0 -and $contrast -lt $readyContrast) "unavailable caption should be muted and visible (dark=$dark, state=$state)"
						}
						$pixel = $sample.GetPixel($center, 24)
						Assert-Home ($matches.Count -eq 0 -and $pixel.R -eq $pixel.G -and $pixel.G -eq $pixel.B -and
							$pixel.ToArgb() -ne $sample.GetPixel(2, 24).ToArgb()) "unavailable logo should remain visible in gray (dark=$dark, state=$state)"
					}
				}
			} finally {
				$brush.Dispose()
				$sample.Dispose()

				foreach ( $variant in $variants.Keys ) {
					[IO.File]::Delete((Join-Path $fixture "Tile.targetsize-$variant.png"))
				}
			}
			$iconButton.Configure('IDE', (Join-Path $PSScriptRoot '..\AgentsWSL.exe'), $logo)
			Assert-Home $iconButton.HasInstalledIcon 'missing package frames should fall back to the installed icon'
		} finally {
			$iconButton.Dispose()

			if ( [IO.File]::Exists($iconFile) ) {
				[IO.File]::Delete($iconFile)
			}
		}
		Assert-Home ($script:tabs.TabPages[0].Text -ceq 'Home') 'Home must be the first tab'
		$script:tabs.SelectedIndex = 0
		$script:homeCheckMessage   = ''
		Refresh-UiHomeApps
		Update-UiHomeAvailability -Ready $false
		$tiles    = $script:homeAppTiles
		$grok     = Get-TestHomeTile 'grok'
		$build    = Get-TestHomeTile 'grok-build'
		$codex    = Get-TestHomeTile 'codex'
		$firstCli = Get-TestHomeTile 'agy'
		Assert-Home ($tiles.Count -eq 6) 'expected six fixture apps'
		Assert-HomeSection 'IDE' @('Antigravity', 'Grok Build')
		Assert-HomeSection 'CLI' @('Antigravity CLI', 'Codex', 'Grok', 'Shell')
		Assert-Home (-not $script:homeSections['IDE over SSH'].Visible) 'a machine with no managed SSH editor must hide the empty SSH group'
		$ide = $script:form.Controls.Find('HomeSectionIDE', $true)[0]
		$cli = $script:form.Controls.Find('HomeSectionCLI', $true)[0]
		Assert-Home ($ide.PointToScreen([Drawing.Point]::Empty).Y + $ide.Height -le $cli.PointToScreen([Drawing.Point]::Empty).Y) 'IDE and CLI must be stacked vertically without overlap'
		Assert-Home (@($tiles | Where-Object { $_.Launch.Enabled }).Count -eq 0) 'unverified policy enabled a launch'
		Assert-Home ($script:statusRow.ActionText -like '*folder access*') 'unverified policy missing explanation'
		Update-UiHomeAvailability -Ready $true
		Assert-Home ($grok.Launch.Enabled -and -not $build.Launch.Enabled -and -not $codex.Launch.Enabled) 'available, absent and unknown apps were not distinguished'
		Assert-Home ($build.Caption.Text -like '*Not installed*') 'missing app has no visible explanation'
		$grok.Launch.PerformClick()
		$build.Launch.PerformClick()
		(Get-TestHomeTile '').Launch.PerformClick()
		Assert-Home ($script:testHomeLaunches.Count -eq 2 -and $script:testHomeLaunches[0] -ceq 'grok' -and $script:testHomeLaunches[1] -ceq '') 'home did not dispatch the correct WSL commands'
		Assert-Home ((Get-TestHomeTile 'antigravity').Launch.Focus()) 'the last enabled IDE launcher should take keyboard focus'
		Assert-Home ($script:form.SelectNextControl((Get-TestHomeTile 'antigravity').Launch, $true, $true, $true, $false) -and $firstCli.Launch.Focused) 'Tab must move from the last IDE to the first CLI launcher'
		$script:testHomeApps[2].Available = $true
		$viewport                = $script:homeAppGrid.Parent
		$before                  = $viewport.Bounds
		$scrolling               = $viewport.VerticalScroll.Visible
		$script:homeCheckMessage = 'Checking installed apps in WSL...'
		$script:homeProbe = @{ Commands = @('bash') }
		Refresh-UiHomeApps
		[Windows.Forms.Application]::DoEvents()
		Assert-Home (-not $script:homeRefreshButton.Enabled) 'Refresh must indicate that the app list is already being checked'
		Assert-Home ($script:statusRow.ActionText -ceq $script:homeCheckMessage -and
			$viewport.Bounds -eq $before -and $viewport.VerticalScroll.Visible -eq $scrolling) 'Checking must use the footer and preserve the Home viewport.'
		$script:homeProbe = $null
		$script:homeCheckMessage = ''
		Refresh-UiHomeApps
		Assert-Home ([object]::ReferenceEquals($codex.Launch, (Get-TestHomeTile 'codex').Launch) -and $codex.Launch.Enabled) 'availability refresh replaced the button or retained stale state'
		Assert-Home ($firstCli.Launch.Focused) 'updating app availability must preserve the focused button'
		$script:testNewGrokIcon = $true
		try {
			Refresh-UiHomeApps -RefreshIcons
			Assert-Home ($grok.Launch.HasInstalledIcon -and [object]::ReferenceEquals($grok.Launch, (Get-TestHomeTile 'grok').Launch)) 'Refresh should pick up a newly installed icon in the existing tile'
		} finally {
			$script:testNewGrokIcon = $false
			Refresh-UiHomeApps -RefreshIcons
		}
		$script:form.Controls.Find('RefreshHomeApps', $true)[0].PerformClick()
		Assert-Home ($script:testHomeRefreshes -eq 1) 'Refresh did not request a new check'
		$script:testHomeDialogIssue = ''
		$clock                      = New-Object Windows.Forms.Timer

		try {
			$clock.Interval = 50
			$clock.Add_Tick({
				param($sender, $eventArgs)
				$dialog = $script:workspaceDialog

				if ( -not $dialog -and $script:namedWorkspacesDialog -and $script:namedWorkspacesDialog.Visible ) {
					$manager = $script:namedWorkspacesDialog
					$manager.Controls.Find('EditorDefaults', $true)[0].PerformClick()
					$manager.DialogResult = 'Cancel'
					return
				}
				if ( -not $dialog -or -not $dialog.Visible ) { return }

				$sender.Stop()

				try {
					$box      = $dialog.Tag.Choices['vscode']
					$box.Text = 'local-folder'
					$save     = $dialog.Controls.Find('SaveWorkspaces', $true)[0]
					$save.PerformClick()
					Assert-Home ($dialog.Visible -and $dialog.Tag.Feedback.Text -like '*absolute Linux folder*') 'Invalid workspace closed the editor.'
					$box.Text = '/work/project two'
					Set-UiHomeDialogTheme $true
					Assert-Home ($box.Text -ceq '/work/project two') 'Theme change lost the workspace selection.'
					$save.PerformClick()

					if ( $dialog.DialogResult -ne 'OK' ) {
						throw 'A valid workspace did not save.'
					}
				} catch {
					$script:testHomeDialogIssue = $_.Exception.Message
					$dialog.DialogResult        = 'Cancel'
				}
			})
			$clock.Start()
			$script:form.Controls.Find('EditWorkspaces', $true)[0].PerformClick()
		} finally {
			$clock.Dispose()
		}
		Assert-Home (-not $script:testHomeDialogIssue) $script:testHomeDialogIssue
		Assert-Home ((Get-AgentsRemoteWorkspace (Read-UiConfig) 'vscode') -ceq '/work/project two') 'The workspace selection did not persist.'
		$cliApp = @{ Name = 'Claude Code'; Command = 'claude'; Kind = 'CLI'; Description = 'Command line'; Available = $false
					SetupStatus = ''; SetupAction = 'CliGuide' }
		$desktopApp = @{ Name = 'Claude desktop'; Command = 'ssh:claude'; Kind = 'IDE'; Description = 'Desktop editor'; Available = $false
						SetupStatus = ''; SetupAction = 'DesktopGuide' }
		$script:testHomeApps += @($cliApp, $desktopApp)
		Refresh-UiHomeApps
		$cliTile     = Get-TestHomeTile 'claude'
		$desktopTile = Get-TestHomeTile 'ssh:claude'
		Update-UiHomeAvailability -Ready $false

		foreach ( $tile in $cliTile, $desktopTile ) {
			$app = $tile.Launch.Tag
			Assert-Home (-not $tile.Launch.Enabled -and $tile.Launch.Text -ceq $app.Name -and $tile.Caption.Visible -eq [bool]$app.SetupStatus -and $tile.Caption.Text -ceq $app.SetupStatus) 'a missing app shows its name and only the applicable setup caption'
			Assert-Home ($tile.Setup.Visible -and $tile.Setup.TabStop -and $tile.Setup.Text -ceq 'Install' -and $tile.Setup.AccessibleName.Contains($app.Name)) 'the primary action must name the affected app'
			Assert-Home ($tile.Info.Visible -and $tile.Info.Enabled -and $tile.Info.Focus() -and $tile.Info.Text -ceq 'Info' -and $tile.Info.AccessibleDescription -and $tile.Launch.AccessibleDescription) 'setup guidance must remain available by keyboard and screen reader'
			Assert-Home ($tile.Card.ClientRectangle.Contains($tile.Info.Bounds) -and $tile.Card.ClientRectangle.Contains($tile.Setup.Bounds) -and -not $tile.Info.Bounds.IntersectsWith($tile.Setup.Bounds) -and -not $tile.Caption.Bounds.IntersectsWith($tile.Setup.Bounds)) 'both action hit targets and the status must fit separately inside the launch tile'
			Assert-Home ($tile.Card.GetChildAtPoint($tile.Setup.Location) -eq $tile.Setup -and $tile.Card.GetChildAtPoint($tile.Info.Location) -eq $tile.Info) 'the launch surface must not intercept clicks on Install or Info'
			$tile.Launch.PerformClick()
			$tile.Setup.PerformClick()
			$tile.Info.PerformClick()
		}
		Assert-Home (($script:testHomeSetup -join ',') -ceq 'CliGuide,DesktopInstall,DesktopGuide' -and $script:testHomeLaunches.Count -eq 2) 'guest install requires verified access, while the Windows installer and both guides remain available'

		$previousSize          = $script:form.Size
		$previousDesktopStatus = $desktopApp.SetupStatus
		$oldPosition           = $viewport.AutoScrollPosition

		function Get-HomeBounds {

			$bounds = @($viewport.ClientSize, $viewport.DisplayRectangle, $viewport.VerticalScroll.Visible, $viewport.HorizontalScroll.Visible)

			foreach ( $tile in $script:homeAppTiles ) {
				$bounds += $tile.Launch.RectangleToScreen($tile.Launch.ClientRectangle)

				if ( $tile.Setup ) {
					$bounds += $tile.Setup.Bounds
					$bounds += $tile.Info.Bounds
				}
			}

			return $bounds -join '|'
		}

		try {
			$script:form.Size = $script:form.MinimumSize
			[void]$script:homeRefreshButton.Focus()
			$toolbarTop = $script:homeRefreshButton.PointToScreen([Drawing.Point]::Empty).Y
			$viewport.AutoScrollPosition = [Drawing.Point]::new(0, 40)
			[Windows.Forms.Application]::DoEvents()
			Assert-Home (-not $viewport.Parent.VerticalScroll.Visible -and
				$toolbarTop -eq $script:homeRefreshButton.PointToScreen([Drawing.Point]::Empty).Y) 'only the launcher list may scroll at minimum width'

			foreach ( $section in $script:homeSections.Values ) {
				if ( -not $section.Visible ) { continue }

				$heights = $section.GetRowHeights()

				for ( $row = 1; $row -lt $section.RowCount; $row++ ) {
					$needed = 0

					for ( $column = 0; $column -lt 2; $column++ ) {
						$card = $section.GetControlFromPosition($column, $row)

						if ( -not $card ) { continue }

						$measured = $card.GetPreferredSize([Drawing.Size]::new($card.Width, 0)).Height + $card.Margin.Vertical
						$needed   = [Math]::Max($needed, $measured)
					}
					Assert-Home ([Math]::Abs($heights[$row]-$needed) -le 1) 'a Home row was measured at a different width than its visible cards'
				}
			}
			$before = Get-HomeBounds
			Assert-Home ($viewport.DisplayRectangle.Height -ge $script:homeAppGrid.Height) 'the scroll range must reach the last row immediately after switching columns'

			foreach ( $available in @($true, $null, $false) ) {
				$script:testHomeApps[1].Available = $available
				$desktopApp.Available   = $available
				$desktopApp.SetupStatus = if ( $available -eq $false ) { $previousDesktopStatus } else { '' }
				$desktopApp.SetupAction = if ( $available -eq $false ) { 'DesktopGuide' }
				Refresh-UiHomeApps
				[Windows.Forms.Application]::DoEvents()
				Assert-Home ((Get-HomeBounds) -ceq $before) 'missing, unknown and installed states must preserve every Home tile, action slot and scrollbar at minimum width'
			}
		} finally {
			$script:form.Size            = $previousSize
			$viewport.AutoScrollPosition = [Drawing.Point]::new(-$oldPosition.X, -$oldPosition.Y)
		}

		$sizing = New-UiHomeTile $desktopApp
		# Compare two detached controls at the same DPI. The visible form may be on a scaled monitor.
		$ordinary = New-UiHomeTile $script:testHomeApps[0]
		$larger = [Drawing.Font]::new($script:uiFont.FontFamily, ([single]($script:uiFont.Size * 1.5)), $script:uiFont.Style)

		try {
			# At large text sizes, both action targets and the app name still fit on one row.
			try {
				$script:form.Size        = $script:form.MinimumSize
				$script:homeAppGrid.Font = $larger
				$script:homeAppGrid.PerformLayout()
				Assert-Home ($desktopTile.Card.Parent.LayoutColumns -eq 1 -and $cliTile.Card.Parent.LayoutColumns -eq 1) 'narrow Home uses one column for every section when actions cannot fit'
				Assert-Home ($desktopTile.Card.Height -eq $script:homeAppTiles[0].Card.Height -and
					$desktopTile.Launch.Width -gt $desktopTile.Setup.Width + $desktopTile.Info.Width) 'single-column launchers have equal heights and room for both actions'
			} finally {
				$script:homeAppGrid.ResetFont()
				$script:form.Size = $previousSize
			}
			# Setup actions use their label width within the same height as an ordinary launcher.
			$sizing.Card.AutoSize = $false
			$sizing.Card.Dock     = 'None'
			[AgentsWSL.AppTheme]::Apply($sizing.Card, $true)
			$sizing.Launch.Enabled = $false

			foreach ( $font in $script:uiFont, $larger ) {
				$sizing.Card.Font = $font
				$ordinary.Card.Font = $font

				foreach ( $logicalWidth in 220, 260, 540 ) {
					$width = [int][Math]::Round($logicalWidth * $script:form.MonitorDpi / 96.0)
					$sizing.Card.Width = $width
					$compatibility     = 'Requires the direct-download Claude app and Windows OpenSSH 9.4 or newer.'
					$sizing.Card.SetContent($compatibility, $true)
					$sizing.Card.Height = $sizing.Card.GetPreferredSize([Drawing.Size]::new($width, 0)).Height
					$sizing.Card.PerformLayout()
					Assert-CenteredHomeIcon $sizing.Launch
					Assert-Home ($sizing.Card.ClientRectangle.Contains($sizing.Setup.Bounds) -and $sizing.Card.ClientRectangle.Contains($sizing.Info.Bounds) -and $sizing.Card.ClientRectangle.Contains($sizing.Caption.Bounds)) "tile $($sizing.Card.ClientRectangle) at $font needs to contain install $($sizing.Setup.Bounds), info $($sizing.Info.Bounds), status $($sizing.Caption.Bounds)"
					Assert-Home (-not $sizing.Caption.Bounds.IntersectsWith($sizing.Setup.Bounds) -and -not $sizing.Caption.Bounds.IntersectsWith($sizing.Info.Bounds) -and -not $sizing.Setup.Bounds.IntersectsWith($sizing.Info.Bounds)) 'status and actions overlap'
					Assert-Home ($sizing.Caption.AutoEllipsis -and $sizing.Caption.AccessibilityObject.Name -ceq $compatibility) 'the complete truncated status must remain available through the native label tooltip and accessibility tree'
					$before       = $sizing.Launch.Bounds
					$installWidth = $sizing.Setup.Width
					$peerHeight   = $ordinary.Card.GetPreferredSize([Drawing.Size]::new($width, 0)).Height
					Assert-Home ($peerHeight -eq $sizing.Card.Height) 'Claude and ordinary launchers must have equal heights'

					foreach ( $state in @(
						@{ Text = ''; Buttons = $true; Action = 'Install' },
						@{ Text = 'SSH connection needs setup'; Buttons = $true; Action = 'Set up SSH' },
						@{ Text = 'Setting up the SSH connection...'; Buttons = $false; Action = 'Install' },
						@{ Text = ''; Buttons = $false; Action = 'Install' }
					) ) {
						$sizing.Setup.Text = $state.Action
						$sizing.Card.SetContent($state.Text, $state.Buttons)
						Assert-Home ($sizing.Card.GetPreferredSize([Drawing.Size]::new($width, 0)).Height -eq $sizing.Card.Height -and
							$sizing.Launch.Bounds -eq $before) "Home tile shifted at width $width, font $font"

						if ( $state.Action -ceq 'Set up SSH' ) {
							Assert-Home ($sizing.Setup.Width -gt $installWidth) 'short Install text must not reserve the longer SSH label width'
						}
						Assert-Home ($sizing.Setup.Visible -eq $state.Buttons -and $sizing.Info.Visible -eq $state.Buttons) 'both setup actions must reflect the current state'
					}
				}
			}
		} finally {
			$sizing.Card.Dispose()
			$ordinary.Card.Dispose()
			$larger.Dispose()
		}

		Update-UiHomeAvailability -Ready $true
		$cliTile.Setup.PerformClick()
		Assert-Home ($script:testHomeSetup[-1] -ceq 'CliInstall' -and $cliTile.Setup.Focus() -and $script:form.SelectNextControl($cliTile.Setup, $true, $true, $true, $false) -and $cliTile.Info.Focused) 'Tab should move from the verified Linux installer action to Info'
		[void]$cliTile.Setup.Focus()
		Refresh-UiHomeApps
		Assert-Home $cliTile.Setup.Focused 'refresh discarded keyboard focus on an available setup action'
		$cliApp.Available   = $true
		$cliApp.SetupStatus = $cliApp.SetupAction = $null
		Refresh-UiHomeApps
		Assert-Home ($cliTile.Launch.Enabled -and $cliTile.Launch.Focused -and -not $cliTile.Setup.Visible -and -not $cliTile.Caption.Visible) 'successful installation should replace setup with a focused working launch'
		$cliApp.Available = $null
		Set-UiAppCheckFailure 'WSL inventory check failed.'
		Refresh-UiHomeApps
		Assert-Home ($cliTile.Launch.Enabled -and -not $cliTile.Setup.Visible -and -not $cliTile.Caption.Visible) 'a failed inventory check should allow a retry without offering installation'
		Assert-Home ($script:statusRow.ActionText -match 'failed' -and $script:homeStatusKind -eq 'Error') 'a failed inventory check needs a visible error'

		$desktopApp.SetupStatus = 'SSH connection needs setup'
		$desktopApp.SetupAction = 'EnrollDesktop'
		Refresh-UiHomeApps
		Update-UiHomeAvailability -Ready $false
		Assert-Home ($desktopTile.Setup.Visible -and -not $desktopTile.Setup.Enabled -and $desktopTile.Setup.Text -ceq 'Set up SSH') 'enrollment must wait for verified access'
		$desktopTile.Setup.PerformClick()
		$guardBeforeSetup = $script:protectionState

		try {
			$script:protectionState = 'Failed'
			Update-UiHomeAvailability -Ready $true
			Assert-Home (-not $desktopTile.Setup.Enabled -and -not $desktopTile.Launch.Enabled) 'failed protection must block enrollment and launch'
			$desktopTile.Setup.PerformClick()
		} finally {
			$script:protectionState = $guardBeforeSetup
		}
		Update-UiHomeAvailability -Ready $true
		$desktopTile.Setup.PerformClick()
		Assert-Home (($script:testHomeSetup -join ',') -ceq 'CliGuide,DesktopInstall,DesktopGuide,CliInstall,EnrollDesktop') 'only an explicitly clicked, verified enrollment should run'
		$desktopApp.SetupStatus = 'Setting up the SSH connection...'
		$desktopApp.SetupAction = $null
		Refresh-UiHomeApps
		Assert-Home ($desktopTile.Caption.Text -ceq $desktopApp.SetupStatus -and -not $desktopTile.Setup.Visible -and -not $desktopTile.Launch.Enabled) 'pending enrollment needs a status and cannot be submitted twice'
		$desktopApp.SetupStatus = 'SSH setup failed. You can try again.'
		$desktopApp.SetupAction = 'EnrollDesktop'
		Refresh-UiHomeApps
		Assert-Home ($desktopTile.Caption.Text -ceq $desktopApp.SetupStatus -and $desktopTile.Setup.Enabled -and -not $desktopTile.Launch.Enabled) 'failed enrollment should leave a retry action and explain the failure'

		# Check both ends of the alphabet with lowercase names and keep Shell last.
		$script:testHomeApps += @{ Name = 'zeta'; Command = 'fixture-z'; Kind = 'CLI'; Description = 'Terminal'; Available = $true }
		$script:testHomeApps += @{ Name = 'alpha'; Command = 'fixture-a'; Kind = 'CLI'; Description = 'Terminal'; Available = $true }
		Refresh-UiHomeApps
		Assert-HomeSection 'CLI' @('alpha', 'Antigravity CLI', 'Claude Code', 'Codex', 'Grok', 'zeta', 'Shell')

	} finally {
		$script:testHomeApps     = $previousApps
		$script:homeCheckMessage = $previousMessage
		$script:homeCheckFailed  = $previousFailure
		Refresh-UiHomeApps
		Update-UiHomeAvailability -Ready $previousReady
		$script:tabs.SelectedTab = $previousTab
	}
}

function Invoke-UiSignInChecks {

	# Run the real tray action against a private pipe substitute. A cold scan
	# can outlast the normal five-minute timeout before the first launch.
	$before         = $script:config
	$previousState  = $script:protectionState
	$previousPause  = $script:workspaceAutoStartPaused
	$oldClock       = $script:lastLaunchSurface
	$visible        = $script:form.Visible
	$action         = $script:traySignInAction
	$script:config  = $before.Clone()

	function Read-UiConfig { return $script:config }

	function Begin-UiProtectionMonitor {
		$script:protectionState   = 'Checking'
		$script:protectionProcess = @{ Received = $false; Input = [IO.StringWriter]::new() }
	}

	function Stop-UiProtectionMonitor {
		$script:protectionProcess.Input.Dispose()
		$script:protectionProcess = $null
		$script:protectionState   = 'Idle'
	}

	function Start-AgentsWslTerminal { }

	try {
		$script:form.Hide()
		$script:protectionState    = 'Idle'
		$script:config['KeepWarm'] = $false
		Start-UiSignInPreparation
		Assert-Ui (-not $script:protectionProcess -and -not $action.Available) 'sign-in defaults to the tray without starting WSL'
		$script:config['KeepWarm']       = $true
		$script:workspaceAutoStartPaused = $true
		Start-UiSignInPreparation
		Assert-Ui (-not $script:protectionProcess) 'a manual pause overrides background preparation'
		$script:workspaceAutoStartPaused = $false
		Start-UiSignInPreparation
		$pipe = $script:protectionProcess.Input
		Start-UiSignInPreparation
		Assert-Ui ($action.Available -and $action.Text -ceq 'Cancel background start' -and
			$pipe.ToString().Trim() -ceq 'background' -and -not $script:form.Visible) 'start one quiet check at sign-in and offer cancellation'
		$script:lastLaunchSurface = [pscustomobject]@{ Elapsed = [TimeSpan]::FromMinutes(10) }
		$script:lastLaunchSurface | Add-Member ScriptMethod Restart {}
		Update-UiProtectionSession
		Assert-Ui ($script:protectionProcess.Input -eq $pipe) 'a long scan must not time out before first use'
		$script:explicitAppRefresh = $true
		$action.PerformClick()
		Assert-Ui ($script:protectionProcess.Input -eq $pipe -and $pipe.ToString().Trim() -ceq 'background') 'do not cancel an active refresh'
		$script:explicitAppRefresh = $false
		Update-UiProtectionSession
		Assert-Ui (-not $script:protectionProcess -and $script:workspaceAutoStartPaused -and
			$pipe.ToString().Trim().EndsWith('cancel') -and $script:config.KeepWarm) 'cancel only this sign-in after the refresh finishes'
		$script:form.Show()
		Update-UiProtectionSession
		Assert-Ui (-not $script:protectionProcess) 'opening Home after cancellation must not start another scan'
		$script:form.Hide()
		$script:workspaceAutoStartPaused = $false
		Start-UiSignInPreparation
		$pipe = $script:protectionProcess.Input
		$script:protectionState = 'Ready'
		Update-UiProtectionSession
		Assert-Ui ($action.Available -and $action.Text -ceq 'Let agents go idle') 'a prepared workspace can still be released from the tray'
		Start-UiAgent ''
		Update-UiProtectionSession
		Assert-Ui (-not $script:protectionProcess -and -not $action.Available -and
			$pipe.ToString().Trim().EndsWith('active')) 'first launch restores normal scheduling and the five-minute idle timeout'
		Start-UiSignInPreparation
		$script:protectionProcess.Input.Dispose()
		$action.PerformClick()
		Assert-Ui (-not $script:protectionProcess) 'an already closed startup pipe should not prevent cancellation'
	} finally {
		if ( $script:protectionProcess ) { Stop-UiProtectionMonitor }
		$script:lastLaunchSurface       = $oldClock
		$script:workspaceAutoStartPaused = $previousPause
		$script:config                  = $before
		$script:protectionState         = $previousState
		$script:explicitAppRefresh      = $false
		$script:form.Visible            = $visible
		Update-UiAvailability
	}
}

# The saved Windows grants remain verified for every step. Only the guest
# readiness changes. Capture terminal requests at the final process boundary.
function Invoke-UiProtectionGateChecks {

	$previousState                = $script:testState
	$previousItems                = $script:launchItems
	$previousTab                  = $script:tabs.SelectedTab
	$previousMessage              = $script:protectionMessage
	$previousProtection           = $script:protectionState
	$script:testGateDispatch      = @()
	$script:testGateRetries       = 0
	$script:testNativeAntigravity = $false
	$script:testNativeCalls       = 0
	$script:testSshApps           = @()
	$script:testSshCalls          = @()
	$script:testLaunchError       = ''

	function Show-UiError ($Message, $Failure) { $script:testLaunchError = $Message }

	function Start-UiEditorWorker ($App, $PolicyHash) {

		$config = Read-UiConfig
		Assert-Ui ($PolicyHash -ceq (Get-AgentsPolicyHash $config)) 'the worker receives the exact approved policy'
		Invoke-AgentsEditorLaunch $App $config
		$process = [pscustomobject]@{ HasExited = $false; ExitCode = 0; Disposed = $false }
		$process | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
		$stream = [Threading.Tasks.TaskCompletionSource[string]]::new()
		$stream.SetResult('')

		return @{ Process = $process; Errors = $stream.Task; Output = $stream.Task }
	}

	function Complete-TestEditorWorkers {

		$jobs = @($script:editorLaunchJobs.Values)
		Assert-Ui ($jobs.Count -gt 0) 'expected at least one editor handoff to complete'

		foreach ( $job in $jobs ) {
			$job.Process.HasExited = $true
		}
		Update-UiEditorLaunchJobs

		foreach ( $job in $jobs ) {
			Assert-Ui $job.Process.Disposed 'finished editor worker is released'
		}
	}

	function Get-TestHomeGeometry {

		$viewport  = $script:homeAppGrid.Parent
		$positions = @($viewport.ClientSize, $viewport.AutoScrollPosition, $viewport.DisplayRectangle,
			$viewport.VerticalScroll.Visible, $viewport.HorizontalScroll.Visible)

		foreach ( $tile in $script:homeAppTiles ) {
			$positions += $tile.Launch.RectangleToScreen($tile.Launch.ClientRectangle)
			$positions += $tile.Caption.Visible
		}

		return $positions -join '|'
	}

	function Test-UiSshEnrolled ($App) { return $script:testSshApps -ccontains $App }

	function Get-UiT3DesktopState { return 'Missing' }

	function Get-UiClaudeDesktopState { if ( $script:testSshApps -ccontains 'claude' ) { 'Installed' } else { 'Missing' } }

	function Get-AgentsSshConfigPath ($App) { return "fixture-$App" }

	function Get-AgentsSshEditorExecutable ($App) { return (Join-Path $PSScriptRoot '..\AgentsWSL.exe') }

	function Start-AgentsSshEditor ($App, $SshConfigPath, $RemoteFolder) {

		Assert-Ui ($SshConfigPath -ceq "fixture-$App" -and $RemoteFolder -ceq (Get-AgentsRemoteWorkspace (Read-UiConfig) $App)) 'Editor uses its own SSH configuration and saved Linux workspace'
		$script:testSshCalls += $App
	}

	function Start-AgentsSshCodex ($SshConfigPath, $RemoteFolder) {

		Assert-Ui ($SshConfigPath -ceq 'fixture-codex') 'Codex desktop uses its own client configuration'
		$script:testSshCalls += 'codex'
	}

	function Start-AgentsSshClaude ($SshConfigPath, $RemoteFolder) {

		Assert-Ui ($SshConfigPath -ceq 'fixture-claude') 'Claude desktop uses its own client configuration'
		$script:testSshCalls += 'claude'
	}

	function Test-UiNativeAntigravity { return $script:testNativeAntigravity }

	function Get-AgentsAntigravitySshConfigPath { 'fixture-config' }

	function Start-AgentsNativeAntigravity ($SshConfigPath, $HostAlias, $RemoteFolder) {

		Assert-Ui ($SshConfigPath -ceq 'fixture-config' -and $HostAlias -ceq 'agentswsl-antigravity' -and $RemoteFolder -ceq '/home/agent/Antigravity') 'native IDE opens the managed host and Linux folder'
		$script:testNativeCalls++
	}

	function Begin-UiProtectionMonitor { param([switch]$Retry) if ( $Retry ) { $script:testGateRetries++ } }

	function Start-UiAppCheck {}

	function Start-AgentsWslTerminal {
		param([string] $Arguments, [switch] $PreferTerminal)
		Assert-Ui $PreferTerminal.IsPresent 'Home prefers Windows Terminal for CLI sessions'
		$script:testGateDispatch += $Arguments
	}
	$script:testState  = [pscustomobject]@{ Status = 'Verified'; Folders = (Read-UiConfig).Folders; Message = 'Folder permissions verified.' }
	$script:mountState = $script:testState
	[void]$script:homeChecked.Add('bash')
	[void]$script:homeAvailable.Add('bash')
	New-UiTray -Hidden

	try {
		Refresh-UiHomeApps
		$shell     = @($script:homeAppTiles | Where-Object { $_.Launch.Tag.Name -ceq 'Shell' })[0].Launch
		$trayShell = @($script:launchItems | Where-Object Text -ceq 'Shell')[0]
		Assert-Ui (Test-UiCanLaunch) 'the folder receipt alone is verified'
		$script:protectionState   = 'Checking'
		$script:protectionMessage = 'Checking protected files in approved folders.'
		Update-UiAvailability
		Assert-Ui (-not $shell.Enabled -and -not $trayShell.Enabled) 'Home and tray wait for the guest protection check'
		Assert-Ui ($script:statusRow.ActionText -like '*protect*') 'Home explains why a verified app cannot launch yet'
		Assert-Ui ($script:trayProtectionAction.Available -and $script:trayProtectionAction.Text -like '*open Home*') 'tray offers an explicit way to inspect the protected-file check'
		$script:tabs.SelectTab('Folder access')
		$script:form.Hide()
		Start-UiAgent ''
		Assert-Ui ($script:testGateDispatch.Count -eq 0 -and $script:testGateRetries -eq 1 -and $script:form.Visible -and $script:tabs.SelectedTab.Name -ceq 'Home') 'a stale launch attempt shows Home without opening a waiting terminal'

		$script:protectionState   = 'Failed'
		$script:protectionMessage = 'Protected-file check failed. Select Refresh to try again.'
		Update-UiAvailability
		Assert-Ui (-not $shell.Enabled -and -not $trayShell.Enabled -and $script:statusRow.ActionText -match 'fail') 'failure blocks both launch surfaces and shows the reason'
		$script:form.Controls.Find('RefreshHomeApps', $true)[0].PerformClick()
		Assert-Ui ($script:testGateRetries -eq 2 -and $script:testGateDispatch.Count -eq 0) 'Refresh retries a failed protected-file check without launching an app'
		$script:protectionState   = 'Ready'
		$script:protectionMessage = ''
		Update-UiAvailability
		Assert-Ui ($shell.Enabled -and $trayShell.Enabled -and -not $script:trayProtectionAction.Available -and $script:testGateDispatch.Count -eq 0) 'completion enables launch without replaying a blocked click'
		$shell.PerformClick()
		Assert-Ui ($script:testGateDispatch.Count -eq 1 -and $script:testGateDispatch[0] -match 'agentswsl-launch$') 'one explicit click opens the guarded guest shell'

		[void]$script:homeAvailable.Add('grok-build')
		[void]$script:homeChecked.Add('grok-build')
		$script:homeProfileIssues['grok-build'] = 'Cannot write /home/agent/.config/Cursor.'
		Refresh-UiHomeApps
		Update-UiAvailability
		$editor     = @($script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -ceq 'grok-build' })[0]
		$trayEditor = @($script:launchItems | Where-Object Tag -ceq 'grok-build')[0]
		Assert-Ui (-not $editor.Launch.Enabled -and $editor.Caption.Text -ceq 'Profile needs repair' -and $shell.Enabled -and $editor.Launch.AccessibleDescription -match '/home/agent/.config/Cursor') 'The affected editor explains which profile needs repair while Shell stays available'
		Assert-Ui (-not $trayEditor.Enabled -and $trayEditor.Text -like '*Profile needs repair*' -and $trayShell.Enabled) 'the tray blocks only the affected editor'
		Assert-Ui ($editor.Caption.AccessibleDescription -ceq $script:homeProfileIssues['grok-build'] -and $editor.Card.TabStop -and
			$trayEditor.ToolTipText -ceq $editor.Caption.AccessibleDescription) 'repair details must be available on the affected Home tile and tray command'
		foreach ( $cli in 'grok', 'agy' ) {
			Assert-Ui (@($script:launchItems | Where-Object Tag -ceq $cli).Count -eq 1) 'each supported CLI needs one tray command'
		}
		Start-UiAgent 'grok-build'
		Assert-Ui ($script:testGateDispatch.Count -eq 1) 'direct dispatch cannot bypass a known profile failure'
		$script:homeProfileIssues.Clear()
		Refresh-UiHomeApps
		Update-UiAvailability
		Assert-Ui ($editor.Launch.Enabled -and $trayEditor.Enabled -and $trayEditor.Text -ceq 'Grok Build') 'repair and refresh restore both editor actions'

		$script:testNativeAntigravity = $true
		Refresh-UiHomeApps
		Update-UiAvailability
		$native     = @($script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -ceq 'antigravity' })[0]
		$nativeTray = @($script:launchItems | Where-Object Tag -ceq 'antigravity')[0]
		$claude     = @($script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -ceq 'ssh:claude' })[0]
		$ssh        = $script:homeSections['IDE over SSH']
		Assert-Ui ($native.Launch.Enabled -and $nativeTray.Enabled -and -not $native.Caption.Text -and -not $native.Caption.Visible) 'an enrolled Windows editor launches without a redundant caption when the Linux desktop app is missing'
		& {
			$verified     = $script:testState
			$before       = $native.Launch.RectangleToScreen($native.Launch.ClientRectangle)
			$approval     = (Get-AgentsPolicyHash $script:config)
			$script:testVerifiedLaunches = @()
			$script:testCanOpen = $true
			function Get-AgentsAddingLaunchConfig ($Requested) {
				if ( $script:testCanOpen ) { return $Requested }
			}
			function Start-AgentsWslTerminal ($Arguments, [switch]$PreferTerminal, $AddingPolicyHash) {
				Assert-Ui ($PreferTerminal -and $Arguments -like '*agentswsl-launch' -and $AddingPolicyHash -ceq $approval) 'the terminal receives the guarded launcher and pending policy'
				$script:testVerifiedLaunches += 'shell'
			}
			function Start-UiEditorWorker ($App, $PolicyHash, [switch]$OpenAnyway) {
				Assert-Ui ($OpenAnyway -and $PolicyHash -ceq $approval) 'the SSH worker must revalidate this exact pending policy'
				$script:testVerifiedLaunches += $App
				return @{ Process = [pscustomobject]@{ HasExited = $false } }
			}
			function Get-AgentsStatePath { return $script:configPath }
			$script:testState = [pscustomobject]@{
				Status = 'Pending'; Phase = 'Checking'; Folders = @(); Progress = @()
				WorkerPid = $PID; PolicyHash = $approval; Message = 'Checking'
			}
			$script:mountBusy = $true
			$script:mountState = $script:testState
			$script:phaseStamp = 0L
			try {
				Update-UiAvailability
				Update-UiWorkerPhase
				Assert-Ui (-not $native.Launch.Enabled -and -not $shell.Enabled -and
					$native.Caption.Text -eq 'Checking folders' -and $script:homeStatusText -match 'Folder access') 'the initial check explains paused launches'
				$script:testState.Phase = 'NewExclusions'
				$script:phaseStamp = 0L
				Update-UiWorkerPhase
				Assert-Ui ($script:homeStatusText -ceq 'Verifying folders. New folders appear when ready.' -and
					$native.Launch.Enabled -and $native.Launch.CanFocus -and -not $native.Caption.Visible -and
					$native.Launch.AccessibleDescription -match 'verified folders' -and
					@($native.Card.Controls | Where-Object { $_ -is [Windows.Forms.Button] }).Count -eq 1 -and
					$native.Launch.RectangleToScreen($native.Launch.ClientRectangle) -eq $before) 'the normal editor button stays in place and the footer explains the pending verification'
				Assert-Ui ($shell.Enabled -and -not $trayShell.Enabled -and -not $claude.Launch.Enabled -and
					$claude.Setup.Visible) 'only available Home apps open with verified folders and Install stays visible'
				[void]$shell.Focus()
				Update-UiHomeAvailability $false
				Assert-Ui ($shell.Focused) 'a verification status update preserves launch button focus'
				$shell.PerformClick()
				[void]$native.Launch.Focus()
				$native.Launch.PerformClick()
				$native.Launch.PerformClick()
				Assert-Ui (($script:testVerifiedLaunches -join ',') -ceq 'shell,antigravity' -and $native.Launch.IsLaunching -and $native.Launch.Focused -and
					-not $script:pendingSshLaunches.Count -and -not $script:homeReady) 'the normal Shell and SSH buttons each dispatch once during a private scan'
				$script:testCanOpen = $false
				$shell.PerformClick()
				Assert-Ui ($script:testVerifiedLaunches.Count -eq 2 -and -not $shell.Enabled) 'a stale launch rechecks access and stops'
			} finally {
				$script:editorLaunchJobs.Remove('antigravity')
				$script:mountBusy = $false
				$script:addingLaunchConfig = $null
				$script:mountPhase = ''
				$script:phaseStamp = 0L
				$script:mountState = $script:testState = $verified
				Set-UiStatus ''
				Update-UiAvailability
			}
			Assert-Ui ($native.Launch.Enabled -and -not $native.Launch.IsLaunching -and -not $native.Caption.Visible) 'ordinary launch returns after verification'
		}
		Assert-Ui ($ssh.Visible -and $ssh.AccessibleName -ceq 'IDE over SSH' -and $ssh.GetControlFromPosition(0, 0).Text -ceq 'IDE over SSH' -and $native.Container.Parent -eq $ssh) 'the native launcher must be under the accessible IDE over SSH heading'
		$firstEditor = @($script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -ceq 'grok-build' })[0]
		Assert-Ui ($firstEditor.Container.Parent -eq $script:homeSections['IDE'] -and $shell.Parent.Parent -eq $script:homeSections['CLI']) 'WSL editors and terminal apps stay outside the SSH group'
		Assert-Ui ([Math]::Abs($native.Launch.Width - $firstEditor.Launch.Width) -le 1) 'launch buttons in separate editor sections should be equally wide'
		Assert-Ui ($native.Launch.Focus() -and $script:form.SelectNextControl($native.Launch, $true, $true, $true, $false) -and $claude.Setup.Focused) 'Tab reaches setup for the missing Windows app in the SSH group'
		Assert-Ui ($script:form.SelectNextControl($claude.Setup, $true, $true, $true, $false) -and $claude.Info.Focused) 'Tab reaches Info within the same tile'
		$t3 = @($script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -ceq 'ssh:t3' })[0]
		Assert-Ui ($script:form.SelectNextControl($claude.Info, $true, $true, $true, $false) -and $t3.Setup.Focused) 'Tab reaches the T3 installer'
		Assert-Ui ($script:form.SelectNextControl($t3.Setup, $true, $true, $true, $false) -and $t3.Info.Focused) 'Tab reaches T3 connection help'
		Assert-Ui ($script:form.SelectNextControl($t3.Info, $true, $true, $true, $false) -and $firstEditor.Launch.Focused) 'Tab then reaches the WSL editor group'
		$script:testNativeAntigravity = $false
		Refresh-UiHomeApps
		Assert-Ui ($ssh.Visible -and $claude.Container.Parent -eq $ssh -and $native.Container.Parent -eq $script:homeSections['IDE'] -and $firstEditor.Launch.Focused) 'removing SSH enrollment returns Antigravity to IDE and preserves the setup tile and keyboard focus'
		$script:testNativeAntigravity = $true
		Refresh-UiHomeApps
		$native.Launch.PerformClick()
		Assert-Ui $native.Launch.IsLaunching 'Antigravity signals the active editor handoff'
		Complete-TestEditorWorkers
		$nativeTray.PerformClick()
		Complete-TestEditorWorkers
		Assert-Ui ($script:testNativeCalls -eq 2 -and $script:testGateDispatch.Count -eq 1) 'Home and tray launch the isolated Windows profile'

		$script:testSshApps = @('grok-build', 'vscode', 'codex', 'claude')
		Refresh-UiHomeApps
		Update-UiAvailability
		& {
			function Get-AgentsRemoteWorkspace { return '/work/project-2/src' }
			try {
				$script:pendingFolderMounts = @('/work/project-2')
				Start-UiAgent 'ssh:vscode'
				Assert-Ui ($script:testLaunchError -like '*waiting*' -and
					-not $script:editorLaunchJobs.ContainsKey('ssh:vscode')) 'an editor cannot open a saved workspace on a deferred drive'
			} finally {
				$script:pendingFolderMounts = @()
				$script:testLaunchError = ''
			}
		}
		$shell = @($script:homeAppTiles | Where-Object { $_.Launch.Tag.Name -ceq 'Shell' })[0].Launch

		foreach ( $id in $script:testSshApps ) {
			$appTile  = @($script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -ceq "ssh:$id" })[0]
			$button   = $appTile.Launch
			$menuItem = @($script:launchItems | Where-Object Tag -ceq "ssh:$id")[0]
			Assert-Ui ($button.Enabled -and $menuItem.Enabled -and $menuItem.Available -and $appTile.Container.Parent -eq $ssh) "native routes visible in Home and tray for $id"
			Assert-Ui ($button.Focus()) "ready $id launch button can receive focus"
			$geometry = Get-TestHomeGeometry
			$title    = $button.AccessibilityObject.Name
			$button.PerformClick()
			$button.PerformClick()
			$blocked = [Windows.Forms.AccessibleStates]::Busy -bor [Windows.Forms.AccessibleStates]::Unavailable
			Assert-Ui ($button.IsLaunching -and $button.Focused -and $button.AccessibilityObject.Name -ceq $title -and
				($button.AccessibilityObject.State -band $blocked) -eq $blocked) "$id signals a busy, unavailable handoff on the focused, named button"
			Assert-Ui ($shell.Enabled -and -not $shell.IsLaunching) "opening $id should leave a ready Shell available"
			Assert-Ui ((Get-TestHomeGeometry) -ceq $geometry) "$id warm launch shifts a tile, caption or scroll viewport"
			Complete-TestEditorWorkers
			Assert-Ui (-not $button.IsLaunching -and -not ($button.AccessibilityObject.State -band $blocked)) "$id clears its busy and unavailable states after handoff"
			$menuItem.PerformClick()
			Assert-Ui $button.IsLaunching "$id tray launch updates its Home button"
			Complete-TestEditorWorkers
		}
		Assert-Ui (($script:testSshCalls -join ',') -ceq 'grok-build,grok-build,vscode,vscode,codex,codex,claude,claude') 'Home and tray launch each SSH client using its distinct route'
		$script:protectionState   = 'Checking'
		$script:protectionMessage = 'Checking protected files in approved folders.'
		# The menu was enabled at the previous paint. Launch must recheck the
		# live guard even if the click arrives before the next timer update.
		$trayShell.PerformClick()
		Assert-Ui ($script:testGateDispatch.Count -eq 1 -and -not $shell.Enabled -and -not $trayShell.Enabled) 'losing readiness before the next UI tick blocks the stale tray click'
		$vscode = $script:form.Controls.Find('LaunchApp_ssh:vscode', $true)[0]
		Assert-Ui ($vscode.Focus()) 'a launch that can wait for readiness remains keyboard accessible'
		$geometry = Get-TestHomeGeometry
		$vscode.PerformClick()
		Assert-Ui ($vscode.IsLaunching -and $vscode.Focused -and
			@($script:homeAppTiles | Where-Object { $_.Launch.IsLaunching }).Count -eq 1) 'only the requested editor shows progress while waiting'
		Assert-Ui ((Get-TestHomeGeometry) -ceq $geometry) 'queuing an editor moved Home controls or changed the scrollbar'
		Start-UiAgent 'antigravity'

		foreach ( $id in $script:testSshApps ) {
			Start-UiAgent "ssh:$id"
		}
		Assert-Ui ($script:testSshCalls.Count -eq 8) 'a closed protection gate prevents all four native SSH launches'
		Assert-Ui ($script:testNativeCalls -eq 2 -and -not $nativeTray.Enabled) 'a stale native launch cannot bypass the protection check'
		Start-UiAgent 'ssh:vscode'
		Assert-Ui ($script:pendingSshLaunches.Count -eq 5) 'a repeated pending request is deduplicated across five editors'
		$script:protectionState = 'Ready'
		Update-UiProtectionSession
		Update-UiProtectionSession
		Assert-Ui ($script:pendingSshLaunches.Count -eq 0 -and $script:testSshCalls.Count -eq 12 -and $script:testNativeCalls -eq 3) 'each requested SSH window launches once the guard opens without a second click'
		Assert-Ui ($vscode.IsLaunching -and (Get-TestHomeGeometry) -ceq $geometry) 'progress stays on the button through the transition from queued to dispatched'
		$job                    = $script:editorLaunchJobs['ssh:vscode']
		$script:testLaunchError = ''
		$job.Process.ExitCode   = 1
		$errorOutput            = [Threading.Tasks.TaskCompletionSource[string]]::new()
		$errorOutput.SetResult('Fixture editor failed to start.')
		$job.Errors = $errorOutput.Task
		Complete-TestEditorWorkers
		Assert-Ui ($script:testLaunchError -and -not $vscode.IsLaunching -and $vscode.Enabled -and
			(Get-TestHomeGeometry) -ceq $geometry) 'an editor failure reports the error, clears progress and leaves a stable, retryable launch button'
		$script:protectionState = 'Checking'
		$vscode.PerformClick()
		$script:homeRefreshButton.PerformClick()
		Assert-Ui (-not $vscode.IsLaunching -and $script:pendingSshLaunches.Count -eq 0 -and
			(Get-TestHomeGeometry) -ceq $geometry) 'canceling a queued editor clears the throbber without moving another button'
		Start-UiAgent 'ssh:codex'
		Set-UiLaunchAvailability $false
		Assert-Ui ($script:pendingSshLaunches.Count -eq 0 -and
			@($script:homeAppTiles | Where-Object { $_.Launch.IsLaunching }).Count -eq 0) 'losing verified folder access clears a pending SSH launch and its indicator'
		$script:protectionState    = 'Idle'
		$script:explicitAppRefresh = $false
		$script:testColdStarts     = 0

		function Begin-UiProtectionMonitor { param([switch]$Retry) $script:testColdStarts++; $script:protectionState = 'Checking' }
		Update-UiAvailability
		Update-UiProtectionSession
		Assert-Ui ($script:protectionState -eq 'Idle' -and $script:testColdStarts -eq 0) 'Home leaves a cold distro alone by default'
		$script:config['KeepWarm'] = $true
		Update-UiProtectionSession
		Assert-Ui ($script:testColdStarts -eq 1) 'opt-in prewarming starts a check on Home'
		$script:config['KeepWarm'] = $false
		$script:protectionState = 'Idle'
		Update-UiAvailability
		$trayShell.PerformClick()
		Assert-Ui ($script:testColdStarts -eq 2 -and $script:pendingSshLaunches.ContainsKey('')) 'cold Shell queues once behind verification'
		$cancel = $script:form.Controls.Find('RefreshHomeApps', $true)[0]
		Assert-Ui ($cancel.CancelPending -and $cancel.AccessibleName -ceq 'Cancel pending launch') 'pending launch can be canceled on Home'
		$cancel.PerformClick()
		$script:protectionState = 'Ready'
		Update-UiProtectionSession
		Assert-Ui ($script:pendingSshLaunches.Count -eq 0 -and $script:testGateDispatch.Count -eq 1) 'a canceled launch is never replayed'
		$script:protectionState = 'Idle'
		Start-UiAgent ''
		$script:protectionState = 'Ready'
		Update-UiProtectionSession
		Assert-Ui ($script:pendingSshLaunches.Count -eq 0 -and $script:testGateDispatch.Count -eq 2) 'cold Shell opens exactly once after readiness'
		Invoke-UiSignInChecks
		& {
			$original = $script:config
			$verified = $script:testState
			$script:workspaceFixture = $original.Clone()
			$script:workspaceFixture.Folders = @(@{ Windows = 'C:\Examples'; Mount = '/work/web'; Access = 'read-only' })
			$script:workspaceFixture.NamedWorkspaces = @(@{
				Name = 'Client libraries'
				Folders = @(
					@{ Windows = 'C:\Examples\Alpha'; Mount = '/work/web/Alpha' }
					@{ Windows = 'C:\Examples\Beta'; Mount = '/work/web/Beta' }
				)
			})
			$script:workspaceFixture.ActiveWorkspace = ''
			$script:workspaceCalls = @()
			function Read-UiConfig {
				$copy = $script:workspaceFixture.Clone()
				Add-Member -InputObject $copy -NotePropertyName AgentsUiRevision -NotePropertyValue 'fixture'
				return $copy
			}
			function Save-SandboxConfig ($Data, $Path, $ExpectedHash, [switch]$PassThru) {
				Assert-Ui ($ExpectedHash -ceq 'fixture' -and $PassThru) 'workspace selection must use revision-checked settings'
				$script:workspaceFixture = $Data.Clone()
				return 'fixture'
			}
			function Start-UiEditorWorker ($App, $PolicyHash, $WorkspaceKey, $WorkspaceRevision, [switch]$Terminal, [switch]$OpenAnyway) {
				if ( $App -ceq 'sync' ) {
					$script:syncCalls += $WorkspaceRevision
					$process = [pscustomobject]@{ HasExited = $false; ExitCode = 0; Disposed = $false }
					$process | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
					$script:syncOutput = [Threading.Tasks.TaskCompletionSource[string]]::new()
					$script:syncErrors = [Threading.Tasks.TaskCompletionSource[string]]::new()
					return @{ Process = $process; Output = $script:syncOutput.Task; Errors = $script:syncErrors.Task }
				}
				Assert-Ui ($WorkspaceKey -cmatch '^Client-libraries-[a-f0-9]{16}$' -and
					$WorkspaceRevision -ceq (Get-AgentsWorkspaceRevision (Get-AgentsActiveWorkspace $script:workspaceFixture)) -and
					$PolicyHash -ceq (Get-AgentsPolicyHash $script:workspaceFixture)) 'Home passes a stable key without changing the mount policy'
				$script:workspaceCalls += "$App/$Terminal"
				return @{ Process = [pscustomobject]@{ HasExited = $false } }
			}
			function Show-UiNamedWorkspaces { return $script:workspaceFixture.NamedWorkspaces }
			function Complete-TestWorkspaceSync ([int] $Code = 0, [string] $Output = '', [string] $Detail = '') {
				$process = $script:workspaceSyncJob.Process
				$process.ExitCode = $Code
				$process.HasExited = $true
				$script:syncOutput.SetResult($Output)
				Update-UiWorkspaceSync
				Assert-Ui (-not $process.Disposed) 'workspace updates drain both streams before reporting completion'
				$script:syncErrors.SetResult($Detail)
				Update-UiWorkspaceSync
				Assert-Ui $process.Disposed 'finished workspace updates release the worker'
			}

			try {
				$script:config = Read-UiConfig
				$script:testState = [pscustomobject]@{ Status = 'Verified'; Folders = $script:config.Folders; Message = 'Verified' }
				$script:mountState = $script:testState
				$box = $script:workspaceSelector
				Update-UiWorkspaceSelector
				Assert-Ui ($box.Visible -and $box.Items.Count -eq 2 -and $box.SelectedIndex -eq 0) 'named groups make the Home selector available alongside App defaults'
				$box.SelectedIndex = 1
				Set-UiActiveWorkspace $box
				Assert-Ui ($script:workspaceFixture.ActiveWorkspace -ceq 'Client libraries' -and
					$box.Parent.Controls['WorkspaceSummary'].Text -ceq '2 folders') 'selecting a group updates the folder count and stored choice'
				Update-UiAvailability
				$trayShell.PerformClick()
				$vscode.PerformClick()
				Assert-Ui (($script:workspaceCalls -join ',') -ceq 'shell/True,vscode/False') 'the tray terminal and the SSH tile launch the selected group'
				$script:editorLaunchJobs.Clear()
				$script:bootScan = @{ mount = '/work/web'; items = 130; waiting = @('/work/web', '/work/archive') }
				$script:pendingFolderMounts = @('/work/web', '/work/archive')
				Start-UiAgent 'ssh:vscode'
				Update-UiProtectionSession
				Assert-Ui ($script:pendingSshLaunches.Count -eq 1 -and $script:workspaceCalls.Count -eq 2) 'a partial boot receipt cannot release a pending workspace'
				$script:bootScan = @{ mount = '/work/archive'; items = 10; waiting = @('/work/archive') }
				$script:pendingFolderMounts = @('/work/archive')
				Update-UiProtectionSession
				Assert-Ui (-not $script:pendingSshLaunches.Count -and $script:workspaceCalls.Count -eq 3) 'a ready workspace opens while an unrelated tree is still scanning'
				$script:bootScan = $null
				$script:pendingFolderMounts = @()
				$script:workspaceCalls = @($script:workspaceCalls[0], $script:workspaceCalls[1])
				$script:editorLaunchJobs.Clear()
				Update-UiProtectionSession
				$script:protectionState = 'Idle'
				Start-UiAgent ''
				$identity = Get-AgentsActiveWorkspace $script:workspaceFixture
				$script:workspaceFixture.NamedWorkspaces = @(
					New-AgentsNamedWorkspace $script:workspaceFixture $identity.Name @($identity.Folders[0]) -Original $identity
				)
				$script:config = Read-UiConfig
				$script:protectionState = 'Ready'
				Update-UiProtectionSession
				Assert-Ui ($script:workspaceCalls.Count -eq 2 -and -not $script:pendingSshLaunches.Count -and
					$script:testGateDispatch.Count -eq 2) 'a queued launch never opens a changed list of folders under the same key'
				$script:protectionState = 'Idle'
				Start-UiAgent ''
				$box.SelectedIndex = 0
				Set-UiActiveWorkspace $box
				$script:protectionState = 'Ready'
				Update-UiProtectionSession
				Assert-Ui (-not $script:workspaceFixture.ActiveWorkspace -and $script:testGateDispatch.Count -eq 2 -and
					$script:workspaceCalls.Count -eq 2 -and -not $script:pendingSshLaunches.Count) 'a queued launch never opens a different workspace after switching'

				$edit = $script:form.Controls.Find('EditWorkspaces', $true)[0]
				$script:syncCalls = @()
				$script:protectionState = 'Idle'
				$coldStarts = $script:testColdStarts
				$edit.PerformClick()
				Update-UiProtectionSession
				Assert-Ui ($script:workspaceSyncJob -and $script:syncCalls.Count -eq 1 -and -not $script:editorLaunchJobs.Count -and
					$script:testColdStarts -eq $coldStarts -and (Get-UiWorkspacePowerState) -eq 'Busy') 'saving publishes an inactive workspace without waking WSL or launching a client'
				$script:workspaceFixture.NamedWorkspaces = @($identity)
				$edit.PerformClick()
				$edit.PerformClick()
				Assert-Ui ($script:workspaceSyncPending.Count -eq 1 -and $script:syncCalls.Count -eq 1) 'rapid workspace edits coalesce per group'
				Complete-TestWorkspaceSync 1 '' 'Old request'
				Assert-Ui ($script:syncCalls.Count -eq 2 -and $script:syncCalls[1] -ceq (Get-AgentsWorkspaceRevision $identity) -and
					-not $script:workspaceSyncError) 'a superseded failure leaves only the latest folder list to publish'
				Complete-TestWorkspaceSync
				Assert-Ui (-not $script:workspaceSyncJob -and $script:actionText -like '*updated in WSL*') 'a confirmed live refresh reaches the status row'
				$edit.PerformClick()
				Complete-TestWorkspaceSync 0 'Deferred'
				Assert-Ui ($script:actionText -like '*next launch*') 'offline saves do not promise a live refresh'
				$edit.PerformClick()
				Complete-TestWorkspaceSync 1 '' 'Example conflict'
				Assert-Ui ($script:actionText -like 'Saved.*Example conflict*' -and $script:workspaceCalls.Count -eq 2) 'failed live updates are distinct from failed saves'
				$script:mountBusy = $true
				$edit.PerformClick()
				Assert-Ui (-not $script:workspaceSyncJob -and $script:workspaceSyncPending.Count -eq 1) 'a workspace update waits for the folder transaction'
				$script:mountBusy = $false
				Update-UiWorkspaceSync
				Complete-TestWorkspaceSync
				Assert-Ui (-not $script:workspaceSyncJob -and -not $script:workspaceSyncPending.Count) 'saved edits resume after the mount transaction'
			} finally {
				$script:editorLaunchJobs.Clear()
				$script:mountState = $script:testState = $verified
				$script:config = $original
				$script:bootScan = $null
				$script:pendingFolderMounts = @()
				Sync-UiFolderRows
				Update-UiWorkspaceSelector
				Set-UiStatus ''
			}
		}
	} finally {
		$script:tray.ContextMenuStrip.Dispose()
		$script:tray.Dispose()
		$script:tray              = $null
		$script:launchItems       = $previousItems
		$script:testState         = $previousState
		$script:mountState        = $previousState
		$script:protectionState   = $previousProtection
		$script:protectionMessage = $previousMessage
		$script:homeChecked.Clear()
		$script:homeAvailable.Clear()
		$script:homeProfileIssues.Clear()
		Refresh-UiHomeApps
		Update-UiAvailability
		$script:tabs.SelectedTab = $previousTab
	}
}
