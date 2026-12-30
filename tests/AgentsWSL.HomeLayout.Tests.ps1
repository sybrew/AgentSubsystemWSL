# Exercise the launcher inside an unparented child form, without desktop activation.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$windows = Join-Path $PSScriptRoot '..\windows'
$sources = @(foreach ( $file in 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs' ) { Join-Path $windows $file })
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestMonitor.cs'
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestForm.cs'
Add-Type -Path $sources -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')

# Exercise the real resolvers without consulting Windows profiles or installed clients.
& {
	$root = Join-Path (& "$PSScriptRoot\Get-FixtureRoot.ps1") ('home-icons-' + [guid]::NewGuid().ToString('N'))
	$desktop = Join-Path $root '@opencode-aidesktop\OpenCode.exe'
	$button = [AgentsWSL.HomeAppButton]::new()
	$openCodePath = ${function:Get-UiOpenCodeIconSource}
	$claudePath = ${function:Get-UiClaudeIconSource}

	function Get-UiOpenCodeIconSource { & $openCodePath -Roots @($root) }
	function Get-UiClaudeIconSource { & $claudePath -Local $root }
	function Get-UiClaudeDesktopState { 'Installed' }
	function Get-AppxPackage {
		@{ Name = 'Claude'; Status = 'Ok'; PackageFamilyName = 'Claude_example'; PackageFullName = 'Claude_fixture' }
	}
	function Get-AppxPackageManifest ( $Package ) {
		if ( $Package -cne 'Claude_fixture' ) { throw 'Unexpected Claude package.' }
		[xml]'<Package><Applications><Application Id="Updater" Executable="Helper.exe"/><Application Id="Desktop" Executable="app\Claude.exe"/></Applications></Package>'
	}
	try {
		[void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($desktop))
		[IO.File]::WriteAllText((Join-Path $root 'opencode.exe'), 'command shim')
		if ( Get-UiHomeIconSource 'opencode' ) { throw 'A CLI shim supplied a desktop icon.' }
		$app = @{ Kind = 'CLI'; Command = 'opencode'; Available = $true }
		[IO.File]::WriteAllText($desktop, 'no icon')
		Set-UiHomeIcon $button $app
		if ( $button.HasInstalledIcon ) { throw 'A file without icon resources replaced the CLI initials.' }
		[IO.File]::Copy((Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'), $desktop, $true)
		Set-UiHomeIcon $button $app
		if ( -not $button.HasInstalledIcon ) { throw 'OpenCode missed its installed desktop icon.' }
		$app.Available = $false
		Set-UiHomeIcon $button $app
		if ( $button.HasInstalledIcon ) { throw 'Desktop artwork implied an absent CLI was installed.' }
		foreach ( $command in 'claude', 'ssh:claude' ) {
			if ( (Get-UiHomeIconSource $command) -cne 'shell:AppsFolder\Claude_example!Desktop' ) {
				throw 'Claude Code and Claude desktop must share the installed package artwork.'
			}
		}
	} finally {
		$button.Dispose()
		if ( [IO.Directory]::Exists($root) ) {
			[IO.File]::Delete($desktop)
			[IO.File]::Delete((Join-Path $root 'opencode.exe'))
			[IO.Directory]::Delete([IO.Path]::GetDirectoryName($desktop))
			[IO.Directory]::Delete($root)
		}
	}
}

function Get-UiHomeApps { $script:catalog }
function Test-UiProtectionReady { return $true }
function Test-AgentsSshAllowed { return $true }
function Set-UiSettingHelp {}
function Update-UiExplorerMenu {}
function Update-UiExplorerDiscoveryStatus {}
function Update-UiHomeStatus {}
function Get-UiHomeIconSource { $script:iconLookups++; return $null }

$script:catalog = @(foreach ( $kind in 'IDE', 'CLI' ) {
	$optional = if ( $kind -eq 'IDE' ) { 'T3 Code' } else { 'OpenCode' }
	foreach ( $name in 'Alpha', 'Claude', 'Delta', 'Epsilon', $optional, 'Zeta' ) {
		$id = if ( $name -eq 'Claude' ) {
			if ( $kind -eq 'IDE' ) { 'ssh:claude' } else { 'claude' }
		} elseif ( $name -eq $optional ) {
			if ( $kind -eq 'IDE' ) { 'ssh:t3' } else { 'opencode' }
		} else { "$kind-$name" }
		$action = @{ 'ssh:claude' = 'DesktopGuide'; claude = 'CliGuide'; 'ssh:t3' = 'T3Guide'; opencode = 'OpenCodeGuide' }[$id]
		@{
			Kind = $kind; Command = $id; Name = "$name $kind"; Description = ''
			Section = if ( $kind -eq 'IDE' ) { 'IDE over SSH' } else { 'CLI' }
			Missing = [bool]$action; Available = -not $action; SetupStatus = ''; SetupAction = $action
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
	$t3 = $script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -eq 'ssh:t3' }
	$openCode = $script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -eq 'opencode' }
	$initialLookups = $script:iconLookups
	if ( $initialLookups -ne ($script:catalog.Count - 2) ) { throw 'Unexpected icon lookup for a missing CLI.' }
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
		if ( $t3.Setup.Tag -cne 'T3Install' -or $t3.Info.Tag -cne 'T3Guide' -or
			$openCode.Setup.Tag -cne 'OpenCodeInstall' -or $openCode.Info.Tag -cne 'OpenCodeGuide' ) {
			throw 'Restoring missing apps changed their Install or Info actions.'
		}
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
			$script:iconLookups -ne $initialLookups ) { throw 'Filtering recreated the launcher or failed to restore its actions.' }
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
	foreach ( $tile in $claude, $t3, $openCode ) {
		if ( $tile.Info.Right -gt $tile.Card.Width -or $tile.Setup.Right -gt $tile.Info.Left ) {
			throw 'Narrow Home clipped a restored action.'
		}
	}
	$form.ClientSize = [Drawing.Size]::new( 900, 720 )
	[Windows.Forms.Application]::DoEvents()
	if ( $section.LayoutColumns -ne 2 -or $viewport.VerticalScroll.Visible ) { throw 'A stale scrollbar survived restoring the window.' }

	# A completed Linux inventory updates existing controls without a logo refresh.
	$claudeCode = $script:homeAppTiles | Where-Object { $_.Launch.Tag.Command -eq 'claude' }
	$previous = $script:catalog
	$script:catalog = @(foreach ( $old in $previous ) {
		$app = $old.Clone()
		if ( $app.Command -in 'claude', 'opencode' ) {
			$app.Available = $true
			$app.Missing = $false
			$app.SetupAction = $null
		}
		$app
	})
	Refresh-UiHomeApps
	[Windows.Forms.Application]::DoEvents()
	foreach ( $dark in $true, $false ) {
		[AgentsWSL.AppTheme]::Apply( $form, $dark )
		$images = foreach ( $tile in $openCode, $claudeCode ) {
			if ( $tile.Launch.HasInstalledIcon ) { throw 'Initials are not installed vendor artwork.' }
			$stream = [IO.MemoryStream]::new()
			try {
				$tile.Launch.Image.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
				[Convert]::ToBase64String($stream.ToArray())
			} finally {
				$stream.Dispose()
			}
		}
		if ( $images[0] -ceq $images[1] ) { throw 'OpenCode and Claude Code reused the same generic terminal icon.' }
	}
	$script:catalog = $previous
	Refresh-UiHomeApps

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
