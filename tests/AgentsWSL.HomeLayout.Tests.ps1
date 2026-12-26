# Exercise the launcher inside an unparented child form, without desktop activation.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$windows = Join-Path $PSScriptRoot '..\windows'
$sources = @(foreach ( $file in 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs' ) { Join-Path $windows $file })
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestMonitor.cs'
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestForm.cs'
Add-Type -Path $sources -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')

function Get-UiHomeApps { $script:catalog }
function Test-UiProtectionReady { return $true }
function Test-AgentsSshAllowed { return $true }
function Set-UiSettingHelp {}
function Update-UiExplorerMenu {}
function Update-UiExplorerDiscoveryStatus {}
function Update-UiHomeStatus {}
function Get-UiHomeIconSource { $script:iconLookups++; return $null }

$script:catalog = @(foreach ( $kind in 'IDE', 'CLI' ) {
	foreach ( $name in 'Alpha', 'Claude', 'Delta', 'Epsilon', 'Zeta' ) {
		$missing = $name -eq 'Claude'
		$id = if ( $missing ) { if ( $kind -eq 'IDE' ) { 'ssh:claude' } else { 'claude' } } else { "$kind-$name" }
		@{
			Kind = $kind; Command = $id; Name = "$name $kind"; Description = ''
			Section = if ( $kind -eq 'IDE' ) { 'IDE over SSH' } else { 'CLI' }
			Missing = $missing; Available = -not $missing; SetupStatus = ''
			SetupAction = if ( $missing ) { if ( $kind -eq 'IDE' ) { 'DesktopGuide' } else { 'CliGuide' } }
		}
	}
})
$script:config = @{ ShowMissingApps = $true }
$script:uiFont = [Drawing.SystemFonts]::MessageBoxFont
$script:homeProfileIssues = $script:editorLaunchJobs = $script:pendingSshLaunches = @{}
$script:homeReady = $true
$script:protectionState = 'Ready'
$script:iconLookups = 0
$script:tabs = [AgentsWSL.ThemeTabControl]::new()
$script:tabs.Dock = 'Fill'
$form = [AgentsTestForm]::new()

function Get-HomeLayout {

	return ($script:homeAppTiles | ForEach-Object {
		$_.Card.RectangleToScreen( $_.Card.ClientRectangle ).ToString()
	}) -join '|'
}

try {
	$form.TopLevel = $false
	$form.FormBorderStyle = 'None'
	$form.Font = $script:uiFont
	$form.ClientSize = [Drawing.Size]::new( 900, 720 )
	$form.Controls.Add( $script:tabs )
	New-UiHomePage
	[void](New-UiPage 'Other')
	$form.Visible = $true
	[Windows.Forms.Application]::DoEvents()
	$grid = $script:homeAppGrid
	$viewport = $grid.Parent

	if ( $form.TopLevel -or -not $viewport.IsHandleCreated ) { throw 'Expected an off-screen Home page.' }
	$viewport.Add_Layout({ $script:passes++ })
	$viewport.Add_ClientSizeChanged({
		param( $sender, $eventArgs )
		if ( $sender.ClientSize.Width -lt $sender.Width ) { $script:narrowed = $true }
	})
	$claude = $script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -eq 'ssh:claude' }
	foreach ( $dpi in 96, 120, 144, 192, 96 ) {
		$target = [Drawing.Size]::new( 900 * $dpi / 96, 720 * $dpi / 96 )
		[AgentsTestMonitor]::Change( $form.Handle, $dpi, 0, 0, $target.Width, $target.Height )
		[Windows.Forms.Application]::DoEvents()
		if ( $form.ClientSize -ne $target ) {
			throw "Expected Home to occupy $target at $dpi DPI. Got $($form.ClientSize)."
		}
		[AgentsWSL.AppTheme]::Apply( $form, ($dpi -in 120, 192) )
		[Windows.Forms.Application]::DoEvents()
		$handle = $claude.Launch.Handle
		$script:narrowed = $false
		$before = Get-HomeLayout
		$script:passes = 0
		$script:config.ShowMissingApps = $false
		Refresh-UiHomeApps
		[Windows.Forms.Application]::DoEvents()
		$hidePasses = $script:passes
		$hidden = -not $claude.Card.Visible -and -not $claude.Card.CanFocus -and $script:homeAppTiles.Count -eq 8
		$first = $script:homeSections['IDE over SSH'].GetControlFromPosition( 1, 1 )
		if ( $first.AccessibleName -ne 'Delta IDE' ) { throw 'A hidden launcher kept its cell.' }
		$script:passes = 0
		$script:config.ShowMissingApps = $true
		Refresh-UiHomeApps
		[Windows.Forms.Application]::DoEvents()
		$showPasses = $script:passes
		$script:tabs.SelectTab( 'Other' )
		$script:passes = 0
		$script:tabs.SelectTab( 'Home' )
		[Windows.Forms.Application]::DoEvents()
		$backPasses = $script:passes
		$script:passes = 0
		$image = [Drawing.Bitmap]::new( $grid.Width, $grid.Height )

		try {
			$grid.DrawToBitmap( $image, $grid.ClientRectangle )
		} finally {
			$image.Dispose()
		}
		Write-Output "Home at $dpi DPI. Viewport layouts hide $hidePasses, show $showPasses, return $backPasses, paint $script:passes. Lookups $script:iconLookups."
		if ( $hidePasses -gt 3 -or $showPasses -gt 3 -or $backPasses -gt 3 ) { throw 'The viewport measured individual launcher transitions.' }
		if ( -not $hidden -or $claude.Card.IsDisposed -or $claude.Launch.Handle -ne $handle -or -not $claude.Info.Visible -or
			$script:iconLookups -ne $script:catalog.Count ) { throw 'Filtering recreated the launcher or failed to restore its actions.' }
		if ( $script:narrowed -or $viewport.VerticalScroll.Visible -or $viewport.HorizontalScroll.Visible -or
			(Get-HomeLayout) -cne $before ) { throw "Home moved or briefly needed a scrollbar at $dpi DPI." }
		if ( $script:passes ) { throw 'Painting Home caused another layout.' }
	}

	# Width probes from AutoScroll must not reposition real controls.
	$section = $script:homeSections['IDE over SSH']
	$script:passes = 0
	$narrow = $grid.GetPreferredSize( [Drawing.Size]::new( 350, 0 ) )
	$wide = $grid.GetPreferredSize( [Drawing.Size]::new( 850, 0 ) )
	if ( $script:passes -or $section.LayoutColumns -ne 2 -or $narrow.Height -le $wide.Height ) {
		throw 'Measuring a proposed width changed the live grid or returned the wrong height.'
	}

	$form.ClientSize = [Drawing.Size]::new( 500, 395 )
	[Windows.Forms.Application]::DoEvents()
	if ( $section.LayoutColumns -ne 1 -or -not $viewport.VerticalScroll.Visible -or $viewport.HorizontalScroll.Visible -or
		$viewport.DisplayRectangle.Height -lt $grid.Height -or $grid.Height -lt $narrow.Height ) {
		throw "Narrow Home did not scroll through its last row. $($section.LayoutColumns) / $($grid.Height) / $($narrow.Height) / $($viewport.DisplayRectangle)."
	}
	$script:config.ShowMissingApps = $false
	Refresh-UiHomeApps
	$script:config.ShowMissingApps = $true
	Refresh-UiHomeApps
	if ( $claude.Info.Right -gt $claude.Card.Width -or $claude.Setup.Right -gt $claude.Info.Left ) {
		throw 'Narrow Home clipped a restored action.'
	}
	$form.ClientSize = [Drawing.Size]::new( 900, 720 )
	[Windows.Forms.Application]::DoEvents()
	if ( $section.LayoutColumns -ne 2 -or $viewport.VerticalScroll.Visible ) { throw 'A stale scrollbar survived restoring the window.' }

	# A refresh can complete while the user is on a different tab.
	$script:tabs.SelectTab( 'Other' )
	$script:config.ShowMissingApps = $false

	foreach ( $app in $script:catalog ) {
		if ( $app.Kind -eq 'IDE' ) { $app.Missing = $true }
	}
	Refresh-UiHomeApps
	$script:tabs.SelectTab( 'Home' )
	[Windows.Forms.Application]::DoEvents()
	if ( $section.Visible -or $script:homeSections['CLI'].Top -ne 0 -or $script:homeAppTiles.Count -ne 4 ) {
		throw 'An empty section occupied space after an inventory update on another tab.'
	}

	# A catalog removal differs from a visibility change and must release its controls.
	$script:catalog = @($script:catalog | Where-Object { $_.Command -ne 'ssh:claude' })
	Refresh-UiHomeApps
	if ( -not $claude.Card.IsDisposed ) { throw 'A removed app leaked its cached controls.' }
	Write-Output 'PASS  Home filter, tab return, icon reuse and paint at multiple DPIs.'
} finally {
	$form.Dispose()
}
