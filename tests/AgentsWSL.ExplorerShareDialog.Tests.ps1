$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. ( Join-Path $PSScriptRoot '../app/AgentsWSL.ExplorerShareDialog.ps1' )
Initialize-AgentsForms

function Assert-Dialog( $Condition, [string] $Message ) {
	if ( -not $Condition ) { throw $Message }
}

$flags = [Reflection.BindingFlags]'Instance,NonPublic'

foreach ( $action in 'Read-only', 'Read-write', 'Escape', 'Close' ) {
	$folder = 'C:\Example\R&D\' + [char]0x03a9
	if ( $action -eq 'Read-write' ) { $folder += '\Long folder name' * 18 }
	if ( $action -eq 'Close' ) { $folder += '\' + ('x' * 200) }
	$script:failure = $null
	$timer          = [Windows.Forms.Timer]::new()

	try {
		$timer.Interval = 40
		$timer.Add_Tick({
			$dialog = [Windows.Forms.Application]::OpenForms | Where-Object Modal | Select-Object -First 1
			if ( -not $dialog -or -not $dialog.Modal ) { return }
			$timer.Stop()

			try {
				$dialog.Opacity = 0
				$ro = $dialog.Controls.Find( 'ReadOnlyAccess', $true )[0]
				$rw = $dialog.Controls.Find( 'ReadWriteAccess', $true )[0]
				$shownPath = $dialog.Controls.Find( 'SelectedFolder', $true )[0]
				Assert-Dialog ($ro.Checked -and -not $rw.Checked) 'Read-only must be selected initially.'
				Assert-Dialog ($ro.Focused -or $dialog.ActiveControl -eq $ro) 'Keyboard focus must start on the access choices.'
				Assert-Dialog ($shownPath.Text -ceq $folder -and -not $shownPath.UseMnemonic) 'The complete literal Windows path must be shown.'
				Assert-Dialog ($ro.Parent.Controls[0].Text -like '*VS Code?') 'The heading must name the selected Explorer app.'
				Assert-Dialog ($dialog.AcceptButton.AccessibleName -ceq 'Share and open') 'Missing accessible confirmation action.'
				Assert-Dialog ($dialog.CancelButton.AccessibleName -ceq 'Cancel') 'Missing accessible Cancel action.'
				$area = $dialog.RectangleToScreen( $dialog.ClientRectangle )
				$viewport = $ro.Parent.Parent
				$footer = $dialog.AcceptButton.Parent
				Assert-Dialog ($viewport.Bottom -le $footer.Top) 'The footer must remain clear of the scrollable choices.'
				Assert-Dialog (-not $viewport.HorizontalScroll.Visible) 'Long paths must wrap within the dialog.'
				if ( $action -eq 'Read-only' ) {
					Assert-Dialog (-not $viewport.VerticalScroll.Visible) 'Ordinary paths should fit without scrolling.'
				}

				foreach ( $control in $dialog.AcceptButton, $dialog.CancelButton, $ro, $rw ) {
					Assert-Dialog ($area.Contains($control.RectangleToScreen($control.ClientRectangle))) 'A choice or action falls outside the dialog.'
				}

				switch ( $action ) {
					'Read-write' {
						$mnemonic = $rw.GetType().GetMethod( 'ProcessMnemonic', $flags )
						Assert-Dialog ($rw.UseMnemonic -and -not [Windows.Forms.Control]::IsMnemonic( [char]'w', $ro.Text ) -and
							$mnemonic.Invoke( $rw, @([char]'w') ) -and $rw.Focused) 'The write access key must focus the correct radio button.'
						# Windows can suppress an implicit click on focus while a mouse button is down.
						# Test mnemonic activation with focus already established and a known starting choice.
						$ro.Checked = $true
						Assert-Dialog ($rw.Focused -and -not $rw.Checked -and $mnemonic.Invoke( $rw, @([char]'w') )) 'The focused radio must handle its own access key.'
						Assert-Dialog ($rw.Checked -and -not $ro.Checked) 'Access keys must select exactly one mode.'
					}
					'Close' { $dialog.Close(); return }
				}
				$key = if ( $action -eq 'Escape' ) { [Windows.Forms.Keys]::Escape } else { [Windows.Forms.Keys]::Enter }
				[void] $dialog.GetType().GetMethod( 'ProcessDialogKey', $flags ).Invoke( $dialog, @($key) )
			} catch {
				$script:failure = $_
				$dialog.Close()
			}
		})
		$timer.Start()
		$result = Show-AgentsExplorerShareDialog 'ssh:vscode' $folder
		if ( $script:failure ) { throw $script:failure }
		if ( $action -in 'Escape', 'Close' ) {
			Assert-Dialog ($null -eq $result) 'Dismissal must return no grant.'
		} else {
			Assert-Dialog ($result -ceq $action.ToLowerInvariant()) 'Confirmation returned the wrong access.'
		}
	} finally {
		$timer.Dispose()
	}
}

$progress = Start-AgentsExplorerShareProgress $folder
if ( [Environment]::UserInteractive ) {
	Assert-Dialog ($progress -is [IDisposable]) 'The Shell must supply a progress window.'
	$progress.SetStatus( 'Applying filename exclusions to new folders.' )
	$progress.SetStatus( 'Opening the app...' )
	$progress.Dispose()
	$progress.Dispose()
	$waiting = Start-AgentsExplorerShareProgress $folder -Waiting
	try {
		Assert-Dialog (-not $waiting.IsCancelled) 'A new wait must allow the user to cancel it.'
	} finally {
		$waiting.Dispose()
	}
}
Write-Output 'PASS  Explorer folder share choices, keyboard confirmation and dismissal, path display, and progress cleanup.'
