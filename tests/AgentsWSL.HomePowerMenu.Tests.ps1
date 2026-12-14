# Off-screen WinForms menu. All workspace state and commands come from this fixture.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$root = Split-Path -Parent $PSScriptRoot
$sources = @(foreach ( $file in 'AgentsWSL.Theme.cs', 'AgentsWSL.FolderGrid.cs' ) { Join-Path $root "windows/$file" })
Add-Type -Path $sources -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $root 'app/AgentsWSL.Window.ps1')

function Assert-PowerMenu ($Condition, $Message) { if ( -not $Condition ) { throw $Message } }
function Get-UiWorkspacePowerState { $script:state }
function Invoke-UiWorkspacePower ($Action) { $script:calls.Add($Action) }
function Get-UiThemeMode { 'Dark' }
function Show-UiError ($Message) { throw $Message }
function Get-MenuCommands ($Menu) { @($Menu.Items | Where-Object Available | ForEach-Object Name) -join ',' }

function Get-ToolbarInkColumns ( $Button ) {

	$bitmap = [Drawing.Bitmap]::new( $Button.Width, $Button.Height )

	try {
		$Button.DrawToBitmap( $bitmap, $Button.ClientRectangle )
		$background = $bitmap.GetPixel( [int]($Button.Width / 2), 3 )

		for ( $x = 4; $x -lt $Button.Width - 4; ++$x ) {
			# Exclude the native border and focus cues. Only sample the symbol area.
			for ( $y = [int]($Button.Height * 0.22); $y -lt $Button.Height * 0.78; ++$y ) {
				$pixel = $bitmap.GetPixel( $x, $y )
				if ( [Math]::Abs($pixel.GetBrightness() - $background.GetBrightness()) -gt 0.20 ) {
					$x
					break
				}
			}
		}
	} finally {
		$bitmap.Dispose()
	}
}

$form = [Windows.Forms.Form]::new()
$script:calls = [Collections.Generic.List[string]]::new()

try {
	$form.ShowInTaskbar = $false
	$form.Opacity = 0
	$form.Font = [Drawing.SystemFonts]::MessageBoxFont
	$form.ClientSize = [Drawing.Size]::new(610, 300)
	$page = [Windows.Forms.TableLayoutPanel]::new()
	$page.ColumnCount = 1
	[void]$page.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 100))
	$page.Dock = 'Fill'
	$form.Controls.Add($page)
	$bar = New-UiHomeToolbar
	Add-UiLine $page $bar
	Add-UiLine $page ([Windows.Forms.Panel]::new()) -Fill
	$form.Show()
	$power   = $bar.Controls['HomePower']
	$refresh = $bar.Controls['RefreshHomeApps']
	$actions = $bar.Controls['HomeToolbarActions']
	$peer    = $actions.Controls['EditWorkspaces']
	$menu = $power.ContextMenuStrip
	Assert-PowerMenu ($power.TabStop -and $power.AccessibleName -ceq 'Workspace power' -and
		$power.AccessibleRole -eq 'ButtonMenu' -and -not $power.Text) 'Power needs a named, keyboard-accessible native menu button.'


	Assert-PowerMenu ($refresh.TabStop -and -not $refresh.Text -and $refresh.AccessibilityObject.Name -ceq 'Refresh available apps' -and
		$refresh.AccessibleDescription -like '*Refresh*') 'The icon-only refresh button must still explain its purpose.'
	Assert-PowerMenu ($bar.GetNextControl($refresh, $true) -eq $power) 'Tab must advance directly from Refresh to the power menu.'

	$bounds = $refresh.Bounds
	[void]$refresh.Focus()
	$refresh.CancelPending = $true
	Assert-PowerMenu ($refresh.Focused -and $refresh.Bounds -eq $bounds -and $refresh.AccessibilityObject.Name -ceq 'Cancel pending launch' -and
		$refresh.AccessibleDescription -like '*Cancel*') 'Cancel must preserve focus and size and expose its new action.'
	$refresh.CancelPending = $false
	Assert-PowerMenu ($refresh.Focused -and $refresh.Bounds -eq $bounds -and $refresh.AccessibilityObject.Name -ceq 'Refresh available apps') 'Refresh must restore its accessible name.'

	foreach ( $state in 'Online', 'Offline', 'Busy', 'Unknown' ) {
		$script:state = $state
		$power.PerformClick()
		[Windows.Forms.Application]::DoEvents()
		$expected = switch ( $state ) { Online { 'Stop,Restart' } Offline { 'Start' } default { 'Status' } }
		Assert-PowerMenu ($menu.Visible -and (Get-MenuCommands $menu) -ceq $expected) "Unexpected menu in $state."
		Assert-PowerMenu ($script:calls.Count -eq 0) 'Opening a power menu must never change workspace state.'
		if ( $expected -ceq 'Status' ) {
			Assert-PowerMenu (-not $menu.Items['Status'].Enabled -and $menu.Items['Status'].Text) 'A busy or unknown state requires a reason.'
		}
		$menu.Close()
	}

	# WinForms routes both Shift+F10 and right-click to WM_CONTEXTMENU.
	$flags = [Reflection.BindingFlags]'Instance,NonPublic'
	$script:state = 'Online'
	$point = $power.PointToScreen([Drawing.Point]::new(5, 5))
	$position = [IntPtr]::new((($point.Y -band 0xffff) -shl 16) -bor ($point.X -band 0xffff))
	$message = [Windows.Forms.Message]::Create($power.Handle, 0x7b, $power.Handle, $position)
	$power.GetType().GetMethod('WndProc', $flags).Invoke($power, @($message))
	Assert-PowerMenu ($menu.Visible -and (Get-MenuCommands $menu) -ceq 'Stop,Restart') 'Right-click must offer the same power menu.'
	$menu.Close()
	$key = [Windows.Forms.KeyEventArgs]::new([Windows.Forms.Keys]::Down)
	$power.GetType().GetMethod('OnKeyDown', $flags).Invoke($power, @($key))
	Assert-PowerMenu ($menu.Visible -and $key.SuppressKeyPress) 'The Down key must open the power choices.'
	$menu.Items['Restart'].PerformClick()
	$menu.Close()
	Assert-PowerMenu (($script:calls -join ',') -ceq 'Restart') 'One activation must dispatch exactly the chosen action.'


	# Native border and focus are still drawn by WinForms. Check that the
	# custom symbol layer is visible in both palettes.
	foreach ( $dark in $false, $true ) {
		[AgentsWSL.AppTheme]::Apply( $form, $dark )
		$ink = @(Get-ToolbarInkColumns $power)
		$refreshInk = @(Get-ToolbarInkColumns $refresh)
		Assert-PowerMenu ($ink.Count -ge 7 -and $refreshInk.Count -ge 6) 'The toolbar icons must be visible in each theme.'
		$widestGap = 0

		for ( $i = 1; $i -lt $ink.Count; ++$i ) {
			$widestGap = [Math]::Max( $widestGap, $ink[$i] - $ink[$i-1] - 1 )
		}
		Assert-PowerMenu ($widestGap -ge [Math]::Max(2, [int]($power.Height / 12))) 'The icon and menu chevron must have visible space between them.'
		Assert-PowerMenu ([Math]::Abs($ink[0] - ($power.Width - 1 - $ink[-1])) -le 3) 'Center the two power glyphs together.'
	}

	$baseFont = $form.Font
	foreach ( $scale in 1.0, 1.25, 1.5, 2.0 ) {
		$font = [Drawing.Font]::new($baseFont.FontFamily, [single]($scale * $baseFont.SizeInPoints))
		try {
			$form.Font = $font
			[Windows.Forms.Application]::DoEvents()
			$actions = $bar.Controls['HomeToolbarActions']
			Assert-PowerMenu ($refresh.Height -eq $peer.Height -and $power.Height -eq $peer.Height -and $refresh.Height -eq $refresh.Width) "Both trailing actions must match a standard toolbar button's height at scale $scale."
			Assert-PowerMenu ($refresh.Top -eq $power.Top -and $refresh.Right + $refresh.Margin.Right + $power.Margin.Left -eq $power.Left -and
				($actions.Right -le $refresh.Left -or $actions.Bottom -le $refresh.Top)) "Refresh and power must stay adjacent at scale $scale."
			$toggle = $bar.Controls['ShowMissingApps']
			Assert-PowerMenu ($bar.ClientRectangle.Contains($toggle.Bounds) -and $toggle.Left -gt $power.Right -and
				$toggle.Width -ge $toggle.PreferredSize.Width -and $toggle.Right -eq $bar.ClientSize.Width) "Show missing apps must fit to the right of Power at scale $scale."
			foreach ( $action in $actions.Controls ) {
				Assert-PowerMenu ($actions.ClientRectangle.Contains($action.Bounds) -and $action.Width -ge $action.PreferredSize.Width) "A toolbar label was clipped at scale $scale."
			}
			$lastAction = ($actions.Controls | ForEach-Object { $_.Bottom + $_.Margin.Bottom } | Measure-Object -Maximum).Maximum
			$requiredHeight = [Math]::Max($lastAction + $actions.Top, $power.Bottom + $power.Margin.Bottom)
			Assert-PowerMenu ([Math]::Abs($bar.Height - $requiredHeight) -le 1) "The toolbar reserved space below its final row at scale $scale."
		} finally {
			$form.Font = $baseFont
			$font.Dispose()
		}
	}
	'PASS  Home power menu state, right-click, keyboard access, Refresh/Cancel focus, equal button heights and minimum-width toolbar at 100-200% text size.'
} finally {
	$form.Dispose()
}
