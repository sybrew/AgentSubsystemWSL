# Exercise the real popup layout as a child window without activating the desktop.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$windows = Join-Path $PSScriptRoot '..\windows'
$sources = @(foreach ( $file in 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs' ) { Join-Path $windows $file })
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestMonitor.cs'
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestForm.cs'
Add-Type -Path $sources -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.GitPolicy.ps1')

function Test-UiSoftwareGuestBusy { return $false }

function Get-AgentsInstructionSettings ( $ConfigPath ) {

	return @{ DependencyEnabled = $true; GitEnabled = $true; ServicesEnabled = $true; ServicesText = ''; DependencyText = ''; GitText = ''; CustomText = 'Draft' }
}

# Use the same available space on small laptops and large desktops.
$script:layout = ${function:Set-UiSettingsLayout}

function Set-UiSettingsLayout ( $Dialog, $WorkingArea ) {

	& $script:layout $Dialog ( [Drawing.Rectangle]::new( 0, 0, 3200, 2400 ) )
}

$script:uiFont = [Drawing.SystemFonts]::MessageBoxFont
$script:config = @{ RestrictGitCommands = $true }
$dialog        = [AgentsTestForm]::new()

try {
	$dialog.TopLevel = $false
	Initialize-UiInstructionsDialog $dialog
	$dialog.FormBorderStyle = 'None'
	$dialog.Visible = $true
	[Windows.Forms.Application]::DoEvents()
	$state    = $dialog.Tag
	$viewport = $state.List.Parent

	if ( $dialog.TopLevel -or -not $viewport.IsHandleCreated ) { throw 'Expected an off-screen native settings panel.' }
	$servers = $state.Rules | Where-Object { $_.Name -ceq 'Services' }
	if ( $servers.Toggle.AccessibleName -cne 'Development servers' -or
		$servers.Heading.Text -cne 'Development servers' -or $servers.Label.Text -notmatch 'environments' ) {
		throw 'The saved Services rule must use the same terminology as the Servers tab.'
	}

	# A final size assertion misses the brief scrollbar between showing the
	# editor and growing the window. Watch intermediate client widths too.
	$viewport.Add_ClientSizeChanged({
		param( $sender, $eventArgs )
		if ( $sender.ClientSize.Width -lt $sender.Width ) { $script:narrowed = $true }
	})

	foreach ( $dpi in 96, 120, 144, 192, 96 ) {
		[AgentsTestMonitor]::MoveDialog( $dialog, $dialog.MonitorDpi, $dpi )
		$script:narrowed = $false

		foreach ( $index in 0, 1, 2, 0, 1, 2 ) {
			$rule = $state.Rules[$index]
			$opening = -not $rule.Heading.Expanded
			$rule.Heading.PerformClick()
			[Windows.Forms.Application]::DoEvents()

			if ( $rule.Editor.Visible -ne $opening -or $rule.Hint.Visible -ne $opening ) {
				throw "The $($rule.Name) editor and hint did not toggle together at $dpi DPI."
			}

			if ( $script:narrowed -or $viewport.VerticalScroll.Visible -or $viewport.HorizontalScroll.Visible ) {
				throw "The $($rule.Name) disclosure needed a scrollbar at $dpi DPI. Dialog $($dialog.Size), viewport $($viewport.ClientSize), content $($viewport.DisplayRectangle)."
			}
		}
	}

	# A deliberately short window must still allow scrolling to the last field.
	$state.Resized = $true
	$dialog.Size = $dialog.MinimumSize
	$state.Rules[0].Heading.PerformClick()
	[Windows.Forms.Application]::DoEvents()

	if ( -not $viewport.VerticalScroll.Visible -or $state.Editor.Text -cne 'Draft' -or $state.Save.Enabled ) {
		throw 'A small window must scroll without changing the saved instructions.'
	}
	Write-Output 'PASS  Instructions expand without transient scrollbars at 100-200% and scroll in a short window.'
} finally {
	$script:instructionsDialog = $null
	$dialog.Dispose()
}
