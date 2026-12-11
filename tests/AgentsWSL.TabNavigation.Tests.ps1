# Observe the transition before the message loop settles. Native page windows
# must never be visible together, even when changing tabs rapidly.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
$windows = Join-Path $PSScriptRoot '..\windows'
Add-Type -Path @((Join-Path $windows 'AgentsWSL.Theme.cs'), (Join-Path $windows 'AgentsWSL.FolderGrid.cs')) -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TabTestInput {
	[DllImport( "user32.dll" )]
	public static extern IntPtr SendMessage( IntPtr window, int message, IntPtr wparam, IntPtr lparam );
}
'@
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')

function Assert-Navigation ($Condition, [string]$Message) { if ( -not $Condition ) { throw $Message } }

function Test-ResizeLayout {

	$initial = $script:form.ClientSize
	$script:layoutPasses = 0
	$script:minimizeEvents = 0
	$layout.Add_Layout({ ++$script:layoutPasses })
	$script:form.Add_MinimizedChanged({ ++$script:minimizeEvents })
	[void][TabTestInput]::SendMessage( $script:form.Handle, 0x0231, 0, 0 )

	try {
		$before = $script:layoutPasses

		for ( $i = 1; $i -le 40; $i++ ) {
			$script:form.ClientSize = [Drawing.Size]::new( $initial.Width + $i, $initial.Height + $i )
		}
		Assert-Navigation ($script:layoutPasses -eq $before) 'Every drag notification laid out the child controls.'
		$clock = [Diagnostics.Stopwatch]::StartNew()

		while ( $script:layoutPasses -eq $before -and $clock.ElapsedMilliseconds -lt 1500 ) {
			[Windows.Forms.Application]::DoEvents()
			Start-Sleep -Milliseconds 8
		}
		Assert-Navigation ($script:layoutPasses -gt $before) 'A long drag did not update its contents.'
		$width = $script:tabs.Width
		$script:form.Width += 12
	} finally {
		[void][TabTestInput]::SendMessage( $script:form.Handle, 0x0232, 0, 0 )
	}
	Assert-Navigation ($script:tabs.Width -eq $width + 12) 'The last drag position was not laid out immediately.'
	Assert-Navigation ($script:minimizeEvents -eq 0) 'Resizing invoked the minimize/restore observer.'
	$script:form.ClientSize = $initial
}

function Get-HeaderPixels {

	$tabs = $script:tabs
	$image = [Drawing.Bitmap]::new( $tabs.Width, $tabs.Height )

	try {
		$tabs.DrawToBitmap( $image, $tabs.ClientRectangle )
		$rect = $tabs.GetTabRect( $tabs.SelectedIndex )
		$bits = foreach ( $y in $rect.Top..($rect.Bottom - 1) ) {
			for ( $x = $rect.Left; $x -lt $rect.Right; $x++ ) { $image.GetPixel( $x, $y ).ToArgb() }
		}

		return ($bits -join ',')
	} finally {
		$image.Dispose()
	}
}

function Test-HeaderInput {

	if ( [Windows.Forms.SystemInformation]::HighContrast ) { return }
	$tabs = $script:tabs
	[void]$tabs.Focus()
	[void][TabTestInput]::SendMessage( $tabs.Handle, 0x0100, [int][Windows.Forms.Keys]::Right, 0 )
	Assert-Navigation $tabs.Focused 'Keyboard focus must remain on the tab strip.'
	$keyboard = Get-HeaderPixels
	$index = $tabs.SelectedIndex
	$rect = $tabs.GetTabRect( $index )
	$point = (($rect.Top + 5) -shl 16) -bor ($rect.Left + 5)
	[void][TabTestInput]::SendMessage( $tabs.Handle, 0x0201, 1, $point )
	[void][TabTestInput]::SendMessage( $tabs.Handle, 0x0202, 0, $point )
	$pointer = Get-HeaderPixels
	Assert-Navigation ($tabs.Focused -and $tabs.SelectedIndex -eq $index -and $pointer -cne $keyboard) 'Clicking should hide only the keyboard focus outline.'
	[void][TabTestInput]::SendMessage( $tabs.Handle, 0x0100, [int][Windows.Forms.Keys]::Left, 0 )
	[void][TabTestInput]::SendMessage( $tabs.Handle, 0x0100, [int][Windows.Forms.Keys]::Right, 0 )
	Assert-Navigation ($tabs.SelectedIndex -eq $index -and (Get-HeaderPixels) -ceq $keyboard) 'Keyboard navigation did not restore the tab focus outline.'
}

function Test-HeaderLayout {

	if ( [Windows.Forms.SystemInformation]::HighContrast ) { return }
	$originalSize = $script:form.ClientSize
	$tabs         = $script:tabs

	try {
		foreach ( $width in 720, 210 ) {
			$script:form.ClientSize = [Drawing.Size]::new( $width, 320 )
			$reference = $null

			foreach ( $dark in $true, $false, $true ) {
				$script:form.DarkTitleBar = $dark
				[AgentsWSL.AppTheme]::Apply( $script:form, $dark )
				[Windows.Forms.Application]::DoEvents()
				$strip  = if ( $dark ) { 'ff181818' } else { 'ffe6e6e6' }
				$accent = if ( $dark ) { 'ff8ecff9' } else { 'ff0067c0' }
				$layout = $tabs.Parent
				$image  = [Drawing.Bitmap]::new( $layout.Width, $layout.Height )

				try {
					$layout.DrawToBitmap( $image, $layout.ClientRectangle )
					$top = $tabs.Top
					Assert-Navigation ( $image.GetPixel( 1, 1 ).Name -eq $strip -and
						$image.GetPixel( 1, $top + 2 ).Name -eq $strip -and
						$image.GetPixel( $tabs.Left, $top ).Name -eq $strip ) 'The tab track and surrounding padding must match the caption palette.'

					$geometry = @( $tabs.Bounds, $tabs.DisplayRectangle, $tabs.Padding )

					for ( $i = 0; $i -lt $tabs.TabCount; $i++ ) {
						$geometry += $tabs.GetTabRect( $i )
					}

					$selected = $tabs.GetTabRect( $tabs.SelectedIndex )
					$x        = $tabs.Left + [int] ( $selected.Left + $selected.Width / 2 )
					$bar      = @(
						for ( $y = $selected.Top; $y -lt $selected.Bottom; $y++ ) {
							if ( $image.GetPixel( $x, $top + $y ).Name -eq $accent ) { $y }
						}
					)
					Assert-Navigation ( $bar.Count -ge 2 ) 'The active tab needs a centered selection indicator in both themes.'
					$signature = ( $geometry + $bar ) -join '|'

					if ( $reference ) {
						Assert-Navigation ( $signature -ceq $reference ) "Changing theme shifted the header or page at width $width."
					}
					$reference = $signature
				} finally {
					$image.Dispose()
				}
			}
		}
	} finally {
		$script:form.ClientSize = $originalSize
	}
}

function Update-AgentsTelemetry { $script:samples++; return @{} }

function Update-UiResourceCharts {}

function Stop-AgentsTelemetry { $script:stops++; $script:telemetryJob = $null }

function Test-UiExternalWorker { return $script:externalWorker }

function Set-UiResourceStatus {}
$script:samples            = 0
$script:stops              = 0
$script:externalWorker     = $false
$script:form               = [AgentsWSL.MonitorAwareForm]::new()
$script:form.ShowInTaskbar = $false
$script:form.Opacity       = 0
$script:tabs               = [AgentsWSL.ThemeTabControl]::new()
$script:tabs.Dock          = 'Fill'
$layout                    = [AgentsWSL.MainWindowLayout]::new( $script:tabs, $script:form )
$layout.Dock               = 'Fill'
$layout.Padding            = [Windows.Forms.Padding]::new( 8 )
$layout.Controls.Add( $script:tabs )
$script:form.Controls.Add( $layout )

foreach ( $name in 'Home', 'WSL resources', 'Folder access' ) {
	$page      = [Windows.Forms.TabPage]::new($name)
	$page.Name = $name
	$script:tabs.TabPages.Add($page)
}
$script:resourceTimer = [Windows.Forms.Timer]::new()

try {
	$script:form.Show()
	[Windows.Forms.Application]::DoEvents()
	Test-HeaderLayout
	Test-ResizeLayout
	Test-HeaderInput
	$script:tabs.SelectTab('Home')
	$script:overlap     = $false
	$script:transitions = 0

	foreach ( $page in $script:tabs.TabPages ) {
		$page.Add_VisibleChanged({
			$script:transitions++

			if ( @($script:tabs.TabPages | Where-Object Visible).Count -gt 1 ) {
				$script:overlap = $true
			}
		})
	}
	$script:tabs.Add_SelectedIndexChanged({ Sync-UiResourceSampling -VisibilityOnly })

	foreach ( $dark in $false, $true ) {
		[AgentsWSL.AppTheme]::Apply($script:tabs, $dark)

		foreach ( $target in 'WSL resources', 'Folder access', 'Home', 'WSL resources', 'Home' ) {
			$script:tabs.SelectTab($target)
			Assert-Navigation ($script:tabs.SelectedTab.Name -ceq $target -and $script:tabs.SelectedTab.Visible) 'The requested page did not take ownership of the display area.'
			Assert-Navigation ($script:resourceTimer.Enabled -eq ($target -ceq 'WSL resources')) 'The resource timer did not follow navigation.'
		}
	}
	Assert-Navigation ($script:transitions -ge 20 -and -not $script:overlap) 'Two page windows shared the display area during a transition.'
	Assert-Navigation ($script:samples -eq 0) 'Selecting or leaving Resources sampled telemetry inside the navigation handler.'
	$script:tabs.SelectTab('WSL resources')
	Sync-UiResourceSampling
	Assert-Navigation ($script:samples -eq 1) 'The first active sampling tick did not read telemetry.'
	$before = $script:stops

	foreach ( $external in $true, $false ) {
		$script:externalWorker = $external
		$script:mountBusy      = -not $external
		$script:telemetryJob   = @{ Phase = 'List' }
		Sync-UiResourceSampling
	}
	Assert-Navigation ($script:stops -eq $before + 2 -and $script:samples -eq 1) 'An owned or external folder update allowed a pending inventory to launch a guest sampler during restart.'
	$script:mountBusy = $false
	Sync-UiResourceSampling
	Assert-Navigation ($script:samples -eq 2) 'Resources did not resume after the worker completed.'
	$script:tabs.SelectTab('Home')
	$script:tabs.Add_Selecting({ param($sender, $eventArgs) $eventArgs.Cancel = $true })
	$script:tabs.SelectTab('Folder access')
	Assert-Navigation ($script:tabs.SelectedTab.Name -ceq 'Home' -and $script:tabs.SelectedTab.Visible) 'A cancelled selection hid the current page.'

	if ( -not [Windows.Forms.SystemInformation]::HighContrast ) {
		$script:dirty = [Collections.Generic.List[Drawing.Rectangle]]::new()
		$script:tabs.Add_Invalidated({ param($sender, $eventArgs) $script:dirty.Add($eventArgs.InvalidRect) })
		$flags = [Reflection.BindingFlags]'Instance,NonPublic'
		$move  = $script:tabs.GetType().GetMethod('OnMouseMove', $flags)

		foreach ( $index in 1, 2 ) {
			$rect  = $script:tabs.GetTabRect($index)
			$mouse = [Windows.Forms.MouseEventArgs]::new('None', 0, $rect.Left+4, $rect.Top+4, 0)
			$move.Invoke($script:tabs, @($mouse))
		}
		$content = $script:tabs.DisplayRectangle
		Assert-Navigation ($script:dirty.Count -gt 0 -and @($script:dirty | Where-Object { $_.IntersectsWith($content) }).Count -eq 0) 'Hovering a tab invalidated page content.'

		$image = [Drawing.Bitmap]::new($script:tabs.Width, $script:tabs.Height)

		try {
			$script:tabs.DrawToBitmap($image, $script:tabs.ClientRectangle)
			$surface = [AgentsWSL.AppTheme]::Surface.ToArgb()
			$midY    = $content.Top + [int]($content.Height / 2)
			$midX    = $content.Left + [int]($content.Width / 2)

			for ( $x = 0; $x -lt $image.Width; $x++ ) {
				if ( $x -ge $content.Left -and $x -lt $content.Right ) {
					continue
				}

				$pixel = $image.GetPixel($x, $midY)
				Assert-Navigation ($pixel.ToArgb() -eq $surface) "Unexpected dark tab side color at x=$x ($pixel)."
			}

			for ( $y = $content.Bottom; $y -lt $image.Height; $y++ ) {
				$pixel = $image.GetPixel($midX, $y)
				Assert-Navigation ($pixel.ToArgb() -eq $surface) "Unexpected dark tab bottom color at y=$y ($pixel)."
			}
		} finally {
			$image.Dispose()
		}
		$image    = [Drawing.Bitmap]::new($script:tabs.Width, $script:tabs.Height)
		$graphics = [Drawing.Graphics]::FromImage($image)
		$paint    = [Windows.Forms.PaintEventArgs]::new($graphics, $script:tabs.ClientRectangle)

		try {
			$marker = [Drawing.Color]::Fuchsia
			$graphics.Clear($marker)

			foreach ( $method in 'OnPaintBackground', 'OnPaint' ) {
				$script:tabs.GetType().GetMethod($method, $flags).Invoke($script:tabs, @($paint))
			}
			Assert-Navigation ($image.GetPixel($content.Left+1, $content.Top+1).ToArgb() -eq $marker.ToArgb()) 'Painting the header erased a page pixel.'
		} finally {
			$paint.Dispose()
			$graphics.Dispose()
			$image.Dispose()
		}
	}
	'PASS  Light and dark headers, pointer and keyboard focus, resize throttling and final layout, tab transitions, cancellation, header-only repaint and deferred resource sampling.'
} finally {
	$script:resourceTimer.Dispose()
	$script:form.Dispose()
}
