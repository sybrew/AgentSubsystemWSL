# Exercise the real editor as a child window without touching live settings or the clipboard.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
[Windows.Forms.Application]::SetUnhandledExceptionMode( 'ThrowException' )
[Windows.Forms.Application]::EnableVisualStyles()
$windows = Join-Path $PSScriptRoot '..\windows'
$sources = @(foreach ( $file in 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs' ) { Join-Path $windows $file })
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestMonitor.cs'
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestForm.cs'
Add-Type -Path $sources -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')

function Get-UiThemeMode { 'Dark' }
function Save-UiMountChange { throw 'A layout test must never update the live policy.' }

$script:layout = ${function:Set-UiSettingsLayout}
function Set-UiSettingsLayout ( $Dialog, $WorkingArea ) {

	& $script:layout $Dialog ( [Drawing.Rectangle]::new( 0, 0, 3200, 2400 ) )
}

$script:uiFont = [Drawing.SystemFonts]::MessageBoxFont
$script:form   = [AgentsTestForm]::new()
$dialog        = [AgentsTestForm]::new()

try {
	$dialog.TopLevel = $false
	Initialize-UiExclusionsDialog $dialog @( '*.key', '*.example' )
	$dialog.FormBorderStyle = 'None'
	$dialog.Visible = $true
	[Windows.Forms.Application]::DoEvents()
	$box      = $dialog.Tag.Patterns
	$body     = $dialog.Tag.List.Parent
	$feedback = $dialog.Tag.Feedback
	$notice   = $dialog.Controls.Find( 'ExclusionRestartNotice', $true )[0]
	$save     = $dialog.AcceptButton

	if ( $dialog.TopLevel -or $box.DetectUrls -or -not $box.WordWrap -or $box.Lines.Count -ne 2 -or
		$box.ScrollBars -ne 'Vertical' -or $save.TabIndex -ge $dialog.CancelButton.TabIndex ) {
		throw 'Incorrect plain-text, wrapping or keyboard defaults.'
	}

	$inputKey = $box.GetType().GetMethod( 'IsInputKey', [Reflection.BindingFlags]'Instance,NonPublic' )
	if ( -not $inputKey.Invoke( $box, @( [Windows.Forms.Keys]::Enter ) ) ) {
		throw 'Enter in the editor must start a new pattern instead of saving changes.'
	}

	foreach ( $dpi in 96, 120, 144, 192, 96 ) {
		[AgentsTestMonitor]::MoveDialog( $dialog, $dialog.MonitorDpi, $dpi )
		Set-UiDialogTheme $dialog ( $dpi -in 120, 192 )
		[Windows.Forms.Application]::DoEvents()

		if ( $box.ClientSize.Height -lt 12 * $box.Font.Height -or $body.VerticalScroll.Visible -or
			$body.HorizontalScroll.Visible -or [AgentsTestMonitor]::HasScrollBar( $box.Handle, $false ) -or
			[AgentsTestMonitor]::HasScrollBar( $box.Handle, $true ) ) {
			throw "Unexpected scrolling or cramped editor at $dpi DPI. Editor $($box.ClientSize), dialog $($dialog.Size)."
		}
		if ( ( $box.Lines -join '|' ) -cne '*.key|*.example' ) { throw 'DPI changes altered the saved patterns.' }
	}

	$dialog.Tag.Resized = $true
	$dialog.Size = $dialog.MinimumSize
	[Windows.Forms.Application]::DoEvents()
	$bounds = $box.Bounds
	$bar    = $save.Parent.Bounds
	$long   = ( [string][char]0x03B1 ) * 255
	$box.Lines = [string[]] @( $long, '', 'bad/name' )
	$save.PerformClick()
	[Windows.Forms.Application]::DoEvents()

	if ( $box.SelectedText -cne 'bad/name' -or $dialog.DialogResult -ne 'None' -or $feedback.Text -notmatch '255 characters' ) {
		throw "Invalid pattern after a long, wrapped entry was not selected. Got '$($box.SelectedText)'."
	}
	if ( $bounds -ne $box.Bounds -or $bar -ne $save.Parent.Bounds -or $body.HorizontalScroll.Visible -or
		$notice.Bottom -gt $body.ClientSize.Height -or $save.Parent.Bottom -gt $dialog.ClientSize.Height ) {
		throw "Validation displaced controls at minimum size. Body $($body.ClientSize), notice $($notice.Bounds), editor $bounds -> $($box.Bounds)."
	}
	$box.Text = 'x' * 256
	$save.PerformClick()
	if ( $box.SelectionLength -ne 256 ) { throw 'A 256-character pattern was accepted.' }
	$box.Lines = [string[]] @( 1..100 | ForEach-Object { "example-$_" } )
	[Windows.Forms.Application]::DoEvents()

	if ( -not [AgentsTestMonitor]::HasScrollBar( $box.Handle, $true ) -or
		[AgentsTestMonitor]::HasScrollBar( $box.Handle, $false ) -or $feedback.Text -ne $dialog.Tag.Purpose ) {
		throw 'Long lists must scroll vertically and clear stale errors when edited.'
	}
	$box.Clear()
	[Windows.Forms.Application]::DoEvents()
	if ( [AgentsTestMonitor]::HasScrollBar( $box.Handle, $true ) ) { throw 'The empty editor retained a scrollbar.' }
	$box.Lines = [string[]] @( $long, '*.new' )
	$save.PerformClick()
	if ( $dialog.DialogResult -ne 'OK' -or $box.Lines.Count -ne 2 -or $box.Lines[0] -cne $long ) {
		throw 'Wrapping changed a valid pattern or prevented saving.'
	}
	Write-Host 'PASS  Exclusion editor sizing, optional scrollbars, validation and logical lines at 100-200%.'
} finally {
	$dialog.Dispose()
	$script:form.Dispose()
}
