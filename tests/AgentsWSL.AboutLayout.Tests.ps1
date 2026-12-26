# Create About while another page is selected, as the launcher does.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$windows = Join-Path $PSScriptRoot '..\windows'
$sources = @(foreach ( $file in 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs' ) { Join-Path $windows $file })
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestMonitor.cs'
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestForm.cs'
Add-Type -Path $sources -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')

$script:form = [AgentsTestForm]::new()
$script:tabs = [AgentsWSL.ThemeTabControl]::new()

try {
	$form.TopLevel = $false
	$form.FormBorderStyle = 'None'
	$form.Font = [Drawing.SystemFonts]::MessageBoxFont
	$form.ClientSize = [Drawing.Size]::new( 760, 460 )
	$tabs.Dock = 'Fill'
	$form.Controls.Add( $tabs )
	[void](New-UiPage 'Other')
	New-UiAboutPage
	$form.Visible = $true
	$about = $tabs.TabPages['About']
	$table = $about.Controls[0]
	$last = $about.Controls.Find( 'AboutSponsor', $true )[0]

	foreach ( $dpi in 96, 120, 144, 192, 96 ) {
		$tabs.SelectTab( 'Other' )
		[AgentsTestMonitor]::MoveDialog( $form, $form.MonitorDpi, $dpi )
		$tabs.SelectTab( 'About' )

		foreach ( $size in @(760, 460), @(600, 175), @(760, 460) ) {
			$form.ClientSize = [Drawing.Size]::new( $size[0] * $dpi / 96, $size[1] * $dpi / 96 )
			[Windows.Forms.Application]::DoEvents()
			$short = $size[1] -eq 175

			if ( $about.VerticalScroll.Visible -ne $short -or $about.HorizontalScroll.Visible -or
				$table.VerticalScroll.Visible -or $table.HorizontalScroll.Visible ) {
				throw "Unexpected About scrollbars at $dpi DPI. Viewport $($about.ClientSize), table $($table.Size)."
			}

			if ( $short ) {
				$about.AutoScrollPosition = [Drawing.Point]::new( 0, $table.Height )
				[Windows.Forms.Application]::DoEvents()
			}
			$bounds = $about.RectangleToClient( $last.Parent.RectangleToScreen( $last.Bounds ) )
			if ( -not $about.ClientRectangle.Contains( $bounds ) ) {
				throw "About clipped the last action at $dpi DPI. Bounds $bounds, viewport $($about.ClientSize)."
			}
		}
	}
	Write-Output 'PASS  About fits its content, scrolls through the last action and clears the scrollbar at 100-200%.'
} finally {
	$form.Dispose()
}
