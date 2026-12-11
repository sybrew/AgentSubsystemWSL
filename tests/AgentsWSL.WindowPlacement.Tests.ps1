# Windows-only fixture. All placement data lives under a unique temporary HKCU key.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$native = Join-Path $PSScriptRoot '..\windows'
Add-Type -Path @((Join-Path $native 'AgentsWSL.FolderGrid.cs'), (Join-Path $native 'AgentsWSL.Theme.cs'), (Join-Path $native 'AgentsWSL.WindowPlacement.cs')) -ReferencedAssemblies 'System.dll','System.Windows.Forms.dll','System.Drawing.dll','Accessibility.dll'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class PlacementTestDisplay {
	[DllImport( "user32.dll" )]
	public static extern IntPtr SetThreadDpiAwarenessContext( IntPtr context );

	[StructLayout( LayoutKind.Sequential )]
	public struct Rect {
		public int Left, Top, Right, Bottom;
	}

	[DllImport( "dwmapi.dll" )]
	public static extern int DwmGetWindowAttribute(
		IntPtr hwnd,
		int attribute,
		out Rect bounds,
		int size
	);
}
'@
[void][PlacementTestDisplay]::SetThreadDpiAwarenessContext([IntPtr](-4))
$keyName = 'Software\AgentsWSL-PlacementTest-' + [guid]::NewGuid().ToString('N')
$key     = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($keyName)
$form    = $null

function Assert-Placement ($Test, $Message) { if ( -not $Test ) { throw $Message } }

function Open-TestWindow {

	$script:form = [AgentsWSL.MonitorAwareForm]::new()
	$form.SuspendLayout()
	$form.AutoScaleDimensions = [Drawing.SizeF]::new(96, 96)
	$form.AutoScaleMode       = 'Dpi'
	$form.Font                = [Drawing.SystemFonts]::MessageBoxFont
	$form.StartPosition       = 'CenterScreen'
	$form.MinimumSize         = [Drawing.Size]::new(240, 150)
	$form.Size                = [Drawing.Size]::new(360, 220)
	$form.Opacity             = 0
	$form.ShowInTaskbar       = $false
	$form.ResumeLayout($true)
	[void][AgentsWSL.MainWindowPlacement]::new($form, $keyName)
	$form.Show()
	[Windows.Forms.Application]::DoEvents()
}

function Close-TestWindow {

	$form.Close()
	$form.Dispose()
	$script:form = $null
}

function Write-Fixture ($Values) { $key.SetValue('PlacementV1', [string[]]$Values, [Microsoft.Win32.RegistryValueKind]::MultiString) }

try {
	Open-TestWindow
	$defaultSize = $form.Size
	$frame       = [PlacementTestDisplay+Rect]::new()
	$result      = [PlacementTestDisplay]::DwmGetWindowAttribute($form.Handle, 9, [ref]$frame, 16)
	Assert-Placement ($result -eq 0) 'Could not measure the visible Windows title bar and frame.'
	$visibleWidth   = $frame.Right-$frame.Left
	$visibleHeight  = $frame.Bottom-$frame.Top
	$working        = [Windows.Forms.Screen]::FromHandle($form.Handle).WorkingArea
	$expectedWidth  = [Math]::Min([Math]::Round(796 * $form.MonitorDpi / 96.0), $working.Width - ($form.Width-$visibleWidth))
	$expectedHeight = [Math]::Min([Math]::Round(564 * $form.MonitorDpi / 96.0), $working.Height - ($form.Height-$visibleHeight))
	Assert-Placement ($visibleWidth -eq $expectedWidth -and $visibleHeight -eq $expectedHeight) "Fresh window has an incorrect visible frame: ${visibleWidth}x${visibleHeight} at $($form.MonitorDpi) DPI."
	Assert-Placement ($working.Contains($form.Bounds)) 'The fresh window extends outside its display work area.'
	Close-TestWindow
	Write-Fixture @('missing display', '240', '1', '2', '2147483647', '600', '0')
	Open-TestWindow
	Assert-Placement ($form.Size -eq $defaultSize) 'Corrupt placement should keep the default size.'
	$working     = [Windows.Forms.Screen]::FromHandle($form.Handle).WorkingArea
	$width       = [Math]::Min($working.Width-23, [Math]::Max(420, $form.MinimumSize.Width+30))
	$height      = [Math]::Min($working.Height-37, [Math]::Max(290, $form.MinimumSize.Height+30))
	$expected    = [Drawing.Rectangle]::new($working.Left+23, $working.Top+37, $width, $height)
	$form.Bounds = $expected
	$clock       = [Diagnostics.Stopwatch]::StartNew()

	do {
		[Windows.Forms.Application]::DoEvents()
		$stored = $key.GetValue('PlacementV1')

		if ( $stored[4] -eq [string]$width -and $stored[5] -eq [string]$height ) {
			break
		}

		Start-Sleep -Milliseconds 25
	} while ( $clock.Elapsed.TotalSeconds -lt 3 )
	Assert-Placement ($stored[4] -eq [string]$width -and $stored[5] -eq [string]$height) 'Resizing did not persist while the window remained open.'
	$flags = [Reflection.BindingFlags]'Instance,NonPublic'
	$begin = [Windows.Forms.Form].GetMethod('OnResizeBegin', $flags)
	$end   = [Windows.Forms.Form].GetMethod('OnResizeEnd', $flags)
	$begin.Invoke($form, @([EventArgs]::Empty))
	$form.Width += 12
	Start-Sleep -Milliseconds 450
	[Windows.Forms.Application]::DoEvents()
	Assert-Placement ($key.GetValue('PlacementV1')[4] -eq [string]$width) 'An intermediate drag size was saved.'
	$end.Invoke($form, @([EventArgs]::Empty))
	Assert-Placement ($key.GetValue('PlacementV1')[4] -eq [string]($width + 12)) 'Finishing the drag did not save its final size.'
	$form.Bounds = $expected
	$form.Hide()
	$stored = $key.GetValue('PlacementV1')
	Assert-Placement ($stored[4] -eq [string]$width -and $stored[5] -eq [string]$height) ("Hiding lost the last resized geometry: " + ($stored -join ', '))
	Close-TestWindow
	Open-TestWindow
	Assert-Placement ($form.Bounds -eq $expected) "Reopened at $($form.Bounds), expected $expected."
	$form.WindowState = 'Maximized'
	[Windows.Forms.Application]::DoEvents()
	$form.WindowState = 'Minimized'
	[Windows.Forms.Application]::DoEvents()
	[AgentsWSL.MainWindowPlacement]::RestoreIfMinimized($form)
	Assert-Placement ($form.WindowState -eq 'Maximized') 'Opening a minimized maximized window lost its maximized state.'
	$form.WindowState = 'Minimized'
	Close-TestWindow
	Assert-Placement ($key.GetValue('PlacementV1')[6] -eq '1') 'Minimizing overwrote the saved maximized state.'
	Open-TestWindow
	Assert-Placement ($form.WindowState -eq 'Maximized') 'Relaunch did not restore maximized state.'
	$form.WindowState = 'Normal'
	Assert-Placement ($form.Bounds -eq $expected) 'Restoring a maximized window lost the normal bounds.'
	Close-TestWindow
	$stored = $key.GetValue('PlacementV1')
	$stored[0] = 'a disconnected monitor'
	$stored[1] = [string]([int]$stored[1] * 2)
	$stored[2] = '70000'
	$stored[3] = '-70000'
	$stored[4] = [string]($width*2)
	$stored[5] = [string]($height*2)
	Write-Fixture $stored
	Open-TestWindow
	Assert-Placement ($form.Width -eq $width -and $form.Height -eq $height) 'Changing DPI lost the logical window size.'
	Assert-Placement ($working.Contains($form.Bounds)) 'A disconnected display restored the window offscreen.'
	Close-TestWindow

	$fit  = [AgentsWSL.MainWindowPlacement].GetMethod('Fit', [Reflection.BindingFlags]'Static,NonPublic')
	$area = [Drawing.Rectangle]::new(-2000, -120, 2000, 1100)
	$rect = $fit.Invoke($null, @([Drawing.Rectangle]::new(20, 30, 640, 420), 96, 144, $area, [Drawing.Size]::new(1950, 1000), [Drawing.Size]::new(300, 200)))
	Assert-Placement ($rect -eq [Drawing.Rectangle]::new(-1970, -75, 960, 630)) 'Negative monitor origins must remain in workspace coordinates at a different scale.'
	$center = [AgentsWSL.MainWindowPlacement].GetMethod('CenterDefault', [Reflection.BindingFlags]'Static,NonPublic')
	$bounds = $center.Invoke($null, @($area, 144, [Drawing.Size]::new(22, 11), [Drawing.Size]::new(640, 350)))
	Assert-Placement ($bounds -eq [Drawing.Rectangle]::new(-1608, 1, 1216, 857)) '150% default should scale only visible dimensions and stay centered on the target display.'
	$small  = [Drawing.Rectangle]::new(7, 13, 580, 420)
	$bounds = $center.Invoke($null, @($small, 192, [Drawing.Size]::new(28, 14), [Drawing.Size]::new(640, 350)))
	Assert-Placement ($bounds -eq $small) 'Small work areas must still contain the default window at 200%.'
	'PASS  Native visible-frame default, small displays, saved placement, maximized/minimized/tray state, changed DPI, disconnected display and invalid preferences.'
} finally {
	if ( $form ) {
		Close-TestWindow
	}
	$key.Dispose()
	[Microsoft.Win32.Registry]::CurrentUser.DeleteSubKey($keyName, $false)
}
