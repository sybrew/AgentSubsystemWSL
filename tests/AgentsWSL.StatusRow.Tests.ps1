# Exercise the same AutoSize row that hosts the footer in the launcher.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
Add-Type -Path (Join-Path $PSScriptRoot '..\windows\AgentsWSL.StatusRow.cs') -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Status.ps1')

function Test-UiExternalWorker { return $false }

function Assert-Status ($Condition, [string]$Message) { if ( -not $Condition ) { throw $Message } }

function Get-IconPixels ($Control, [Drawing.Color]$Color) {

	$bitmap = [Drawing.Bitmap]::new($Control.Width, $Control.Height)

	try {
		$Control.DrawToBitmap($bitmap, $Control.ClientRectangle)
		$pixels = foreach ( $x in 0..([Math]::Min($Control.Height, $Control.Width)-1) ) {
			for ( $y = 0; $y -lt $Control.Height; $y++ ) {
				if ( $bitmap.GetPixel($x, $y).ToArgb() -eq $Color.ToArgb() ) {
					"$x,$y"
				}
			}
		}

		return ($pixels -join ' ')
	} finally {
		$bitmap.Dispose()
	}
}

$form      = [Windows.Forms.Form]::new()
$largeFont = $null

try {
	$form.Opacity       = 0
	$form.ShowInTaskbar = $false
	$form.Font          = [Drawing.SystemFonts]::MessageBoxFont
	$form.ClientSize    = [Drawing.Size]::new(760, 460)
	$layout             = [Windows.Forms.TableLayoutPanel]::new()
	$layout.Dock        = 'Fill'
	$layout.RowCount    = 2
	$layout.ColumnCount = 1
	[void]$layout.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 100))
	[void]$layout.RowStyles.Add([Windows.Forms.RowStyle]::new('Percent', 100))
	[void]$layout.RowStyles.Add([Windows.Forms.RowStyle]::new('AutoSize'))
	$page      = [Windows.Forms.Panel]::new()
	$page.Dock = 'Fill'
	$row       = [AgentsWSL.StatusRow]::new()
	$row.Dock  = 'Fill'
	$layout.Controls.Add($page, 0, 0)
	$layout.Controls.Add($row, 0, 1)
	$form.Controls.Add($layout)
	$form.Show()
	[Windows.Forms.Application]::DoEvents()
	$folder                   = $row.Controls['FolderStatus']
	$tips                     = $row.GetType().GetField( 'tips', [Reflection.BindingFlags]'Instance,NonPublic' ).GetValue( $row )
	$resource                 = $row.Controls['ResourceStatus']
	$action                   = $row.Controls['ActionStatus']
	$script:statusRow         = $row
	$script:mountChangeQueued = $true

	foreach ( $case in @(
		@{ Shutdown = $true;  Local = $false; External = $false; Caption = 'After WSL shutdown'; Detail = 'finishes shutting down' },
		@{ Shutdown = $false; Local = $true;  External = $false; Caption = 'Latest change queued'; Detail = 'safe to switch' },
		@{ Shutdown = $false; Local = $false; External = $true;  Caption = 'Latest change queued'; Detail = 'safe to switch' },
		@{ Shutdown = $false; Local = $false; External = $false; Caption = 'Folder changes pending'; Detail = 'next status update' }
	) ) {
		$script:wslShutdownJob = $case.Shutdown
		$script:mountProcess   = $case.Local
		Update-UiFolderStatus $false -ExternalWorker:$case.External
		Assert-Status ($row.FolderText -ceq $case.Caption -and $row.FolderText.Split(' ').Count -le 3 -and
			$folder.AccessibleDescription.Contains($case.Detail)) 'A queued check must identify its blocker and explain when it will proceed.'
	}
	$script:mountChangeQueued = $false
	$script:mountBusy         = $true
	$script:mountPhase        = 'Exclusions'
	Update-UiFolderStatus $false -ExternalWorker
	Assert-Status ($row.FolderText -ceq 'Applying filename exclusions' -and $folder.AccessibleDescription -like '*shared folders and the inbox*') 'The footer must explain where the worker applies filename exclusions.'
	$script:mountPhase = 'NewExclusions'
	Update-UiFolderStatus $false -ExternalWorker
	Assert-Status ($row.FolderText -ceq 'Checking new folders' -and $folder.AccessibleDescription -like '*only the new folders*') 'A live addition must distinguish its smaller scan from a full boot scan.'
	$script:mountPhase = 'Adding'
	Update-UiFolderStatus $false -ExternalWorker
	Assert-Status ($row.FolderText -ceq 'Adding folders' -and $folder.AccessibleDescription -like '*sessions stay open*') 'A live addition without exclusions must identify the mount operation.'
	$script:mountPhase = 'ChangingAccess'
	Update-UiFolderStatus $false -ExternalWorker
	Assert-Status ($row.FolderText -ceq 'Changing folder access' -and $folder.AccessibleDescription -like '*running distro*') 'An access edit in the current session must have its own progress message.'
	$script:mountPhase = 'Checking'
	Update-UiFolderStatus $false -ExternalWorker
	Assert-Status ($row.FolderText -ceq 'Checking folder access') 'An ordinary mount check must keep its own status.'
	$script:mountBusy  = $false
	$script:mountPhase = ''
	$script:mountState = [pscustomobject]@{ Status = 'Verified'; RestartedDistro = $true }
	Update-UiFolderStatus $true
	Assert-Status ($row.FolderText -ceq 'Verified after restart' -and $folder.AccessibleDescription -like '*Grok Build*Ctrl+Shift+P*Developer: Reload Window*') 'A verified restart should explain how to reopen missing remote files in place.'
	$script:mountState = [pscustomobject]@{ Status = 'Verified' }
	Update-UiFolderStatus $true
	Assert-Status ($row.FolderText -ceq 'Folder access checked' -and $folder.AccessibleDescription -notlike '*Reload Window*') 'A live check or older receipt should clear the restart guidance.'
	$stamp = [DateTimeOffset]::Parse( '2026-03-04T15:00:00Z' )
	$last  = 'Checked ' + $stamp.ToLocalTime().ToString( 'g' ) + '.'

	foreach ( $restart in $false, $true ) {
		$script:mountState = [pscustomobject]@{ Status = 'Verified'; RestartedDistro = $restart; CheckedUtc = $stamp.UtcDateTime }
		Update-UiFolderStatus $true
		$lines = $tips.GetToolTip( $folder ) -split [Environment]::NewLine
		Assert-Status ( $lines.Count -eq 3 -and $lines[2] -ceq $last -and
			$folder.AccessibleDescription.EndsWith( [Environment]::NewLine + $last ) ) 'The verified tooltip and accessible details must end with the local check time on its own line.'
	}

	$script:mountState.CheckedUtc = 'invalid'
	Update-UiFolderStatus $true
	Assert-Status ( $folder.AccessibleDescription -notmatch '[\r\n]' ) 'An invalid timestamp must not add an empty line.'
	$row.SetFolder('', '', 'Info')
	$body   = $page.Bounds
	$footer = $row.Bounds
	Assert-Status ($footer.Height -ge $row.Font.Height -and $footer.Width -eq $form.ClientSize.Width) 'Empty footer must reserve one complete line.'
	$row.SetFolder('Folder access checked', 'Details from the last permissions test.', 'Ready')
	$row.SetResource('Reading Linux counters', 'Waiting for the first sample.', 'Busy')
	$row.PerformLayout()
	$resourceLeft = $resource.Left
	Assert-Status ($folder.Visible -and $resource.Visible -and -not $action.Visible -and $folder.Right -lt $resource.Left) 'Independent states must be visible and have distinct targets.'
	Assert-Status ($folder.Left -gt 0 -and $resource.Left - $folder.Right -le $row.Font.Height / 2) 'Adjacent indicators must have a consistent inset and a small gap.'
	$paint = [Drawing.Bitmap]::new($resource.Width, $resource.Height)

	try {
		$resource.DrawToBitmap($paint, $resource.ClientRectangle)
		$slot      = $resource.Height
		$gap       = [Math]::Floor($slot / 4)
		$empty     = $paint.GetPixel($slot, 0).ToArgb()
		$foundText = $false

		for ( $x = $slot; $x -lt $paint.Width; $x++ ) {
			for ( $y = 1; $y -lt $paint.Height - 1; $y++ ) {
				if ( $paint.GetPixel($x, $y).ToArgb() -eq $empty ) { continue }

				Assert-Status ($x -ge $slot + $gap) 'The caption must leave the measured space after the icon.'
				$foundText = $true
			}
		}
		Assert-Status $foundText 'The caption must still paint after the gap.'
	} finally {
		$paint.Dispose()
	}
	Assert-Status ($tips.GetToolTip($folder).Contains($folder.AccessibleDescription) -and $tips.GetToolTip($resource).Contains('first sample')) 'Hover must expose the details for each status.'
	Assert-Status ($row.AccessibleRole -eq 'StatusBar' -and $resource.AccessibilityObject.Name -ceq $resource.Text -and
		$resource.AccessibilityObject.Description -ceq 'Waiting for the first sample.') 'Native accessibility must expose the full text.'
	Assert-Status ($folder.Focus() -and $row.SelectNextControl($folder, $true, $true, $false, $false) -and $resource.Focused) 'Keyboard users must be able to focus both statuses.'
	$key    = [Windows.Forms.KeyEventArgs]::new([Windows.Forms.Keys]::F1)
	$method = $resource.GetType().GetMethod('OnKeyDown', [Reflection.BindingFlags]'Instance,NonPublic')
	$method.Invoke($resource, @($key))
	Assert-Status $key.Handled 'F1 on a focused status must open its explanation.'
	$row.SetResource('Live', 'Receiving Linux counters.', 'Ready')
	Assert-Status ($resource.Left -eq $resourceLeft -and $page.Bounds -eq $body -and $row.Bounds -eq $footer) 'Starting and receiving counters must keep the graph indicator and page in place.'

	if ( -not [Windows.Forms.SystemInformation]::HighContrast ) {
		Assert-Status ($folder.Width -eq $folder.Height -and $resource.Width -eq $resource.Height) 'Healthy states should use compact icon targets.'

		foreach ( $theme in @(
			@{ Background = 'White'; Foreground = 'Black'; Good = 0x188038; Waiting = 0x185abc; Bad = 0xb3261e },
			@{ Background = '#202020'; Foreground = 'White'; Good = 0x34a853; Waiting = 0x4285f4; Bad = 0xea4335 }
		) ) {
			$row.BackColor = [Drawing.ColorTranslator]::FromHtml($theme.Background)
			$row.ForeColor = [Drawing.ColorTranslator]::FromHtml($theme.Foreground)
			$good          = [Drawing.Color]::FromArgb(-16777216 -bor $theme.Good)
			$eye           = Get-IconPixels $folder $good
			$chart         = Get-IconPixels $resource $good
			Assert-Status ($eye -and $chart -and $eye -cne $chart) 'The two healthy indicators must paint distinct glyphs in the theme green.'

			foreach ( $state in 'Info', 'Busy', 'Warning', 'Error' ) {
				$row.SetResource('Status details', 'Inspect the resources tab.', $state)
				$color = if ( $state -in 'Warning', 'Error' ) { $theme.Bad } else { $theme.Waiting }
				Assert-Status ((Get-IconPixels $resource ([Drawing.Color]::FromArgb(-16777216 -bor $color))) -and
					$resource.Width -gt $resource.Height) "$state must draw its status color and show a text caption."
			}
			$row.SetResource('Live', 'Receiving Linux counters.', 'Ready')
		}
	}
	$row.SetAction('Copied inbox path', 'Full path was copied.', 'Info')
	Assert-Status ($action.Visible -and -not $folder.Visible -and -not $resource.Visible -and
		$action.Left -eq $row.Width - $action.Right -and $action.Width -gt $row.Width * 0.9) 'Action feedback should fill the line between equal insets.'
	$row.SetResource('Distro stopped', 'Waiting for WSL to start.', 'Warning')
	$row.SetAction('', '', 'Info')
	Assert-Status ($resource.Visible -and $resource.Text -ceq 'Distro stopped' -and $folder.Visible -and -not $action.Visible) 'Ending action feedback must restore the latest independent states.'
	$row.SetResource('', '', 'Info')
	Assert-Status ($folder.Right -lt $row.Width -and -not $resource.Visible -and $page.Bounds -eq $body) 'Leaving Resources must retain a compact folder target without moving the page.'

	# Pump real WinForms timers for two receipts on the same UI thread.
	$other = [AgentsWSL.StatusRow]::new()
	$transfer = [AgentsWSL.StatusRow]::new()

	try {
		$row.SetAction( 'Checking updates', 'Waiting for the catalog.', 'Busy' )
		$row.ShowCopyFeedback( 'Copied the folder path' )
		$other.ShowCopyFeedback( 'Copied the folder path' )
		$other.SetAction( 'Update failed', 'Read the error details.', 'Error' )
		$other.SetDownloadProgress( '42 MiB downloaded' )
		$transfer.SetDownloadProgress( '1 MiB downloaded' )
		$transfer.ShowCopyFeedback( 'Copied the folder path' )
		$transfer.SetDownloadProgress( '2 MiB downloaded' )
		Assert-Status ( $transfer.ActionText -ceq 'Copied the folder path' ) 'Download samples must preserve the active copy receipt.'
		$row.SetAction( 'Checking updates', 'Waiting for the catalog.', 'Busy' )
		Assert-Status ( $row.ActionText -ceq 'Copied the folder path' ) 'An unchanged background action must preserve copy feedback.'
		$clock = [Diagnostics.Stopwatch]::StartNew()

		while ( ($row.ActionText -ceq 'Copied the folder path' -or $transfer.ActionText -ceq 'Copied the folder path') -and $clock.ElapsedMilliseconds -lt 6000 ) {
			[Windows.Forms.Application]::DoEvents()
			Start-Sleep -Milliseconds 15
		}
		Assert-Status ( $clock.ElapsedMilliseconds -ge 2900 -and $row.ActionText -ceq 'Checking updates' -and
			$action.AccessibleDescription -ceq 'Waiting for the catalog.' ) 'The three-second copy receipt must restore the preceding action and its details.'
		Assert-Status ( $other.ActionText -ceq 'Update failed' ) 'An older copy receipt must never erase a newer action.'
		Assert-Status ( $transfer.ActionText -ceq '2 MiB downloaded' ) 'When a receipt expires the footer must show the latest download sample.'
		$other.SetAction( '', '', 'Info' )
		Assert-Status ( $other.ActionText -ceq '42 MiB downloaded' ) 'An error must retain priority until dismissed or expired.'
		$other.ShowCopyFeedback( 'Copied again' )
		$other.SetDownloadProgress( '' )
		Assert-Status ( $other.ActionText -ceq 'Copied again' ) 'Finishing a transfer must preserve newer operator feedback.'
		Assert-Status ( $page.Bounds -eq $body ) 'A copy receipt must preserve page geometry.'
	} finally {
		$other.Dispose()
		$transfer.Dispose()
		$row.SetAction( '', '', 'Info' )
	}

	$vm            = $row.Controls['VmStatus']
	$row.BackColor = [Drawing.Color]::White

	foreach ( $case in @(
		@{ State = 'Online'; Text = 'VM online'; Color = 0x188038 },
		@{ State = 'Booting'; Text = 'Booting VM'; Color = 0x185abc },
		@{ State = 'Offline'; Text = 'VM offline'; Color = 0xb3261e }
	) ) {
		Set-UiVmIndicator $case.State
		Assert-Status ($vm.Visible -and $vm.Right -lt $folder.Left -and $vm.AccessibilityObject.Name -ceq $case.Text -and
			$tips.GetToolTip($vm).Contains($vm.AccessibleDescription)) 'The VM must precede the eye and expose its state through both accessibility and hover.'

		if ( -not [Windows.Forms.SystemInformation]::HighContrast ) {
			Assert-Status (Get-IconPixels $vm ([Drawing.Color]::FromArgb(-16777216 -bor $case.Color))) 'The VM glyph has the wrong state color.'
		}
		$row.SetAction('Copied inbox path', 'Full path was copied.', 'Info')
		Assert-Status ($vm.Visible -and $vm.Right -lt $action.Left -and $page.Bounds -eq $body) 'Action feedback covered the VM status or shifted the page.'
		$row.SetAction('', '', 'Info')
	}

	$largeFont       = [Drawing.Font]::new($form.Font.FontFamily, 2 * $form.Font.SizeInPoints)
	$form.Font       = $largeFont
	$form.ClientSize = [Drawing.Size]::new(240, 360)
	$long            = 'A long action or explanation that cannot fit on a single line at this width.'
	$row.SetResource($long, 'Complete explanation.', 'Error')
	[Windows.Forms.Application]::DoEvents()
	$row.PerformLayout()
	Assert-Status ($row.Height -ge $row.Font.Height -and $row.ClientRectangle.Contains($folder.Bounds) -and
		$row.ClientRectangle.Contains($resource.Bounds) -and $folder.Right -lt $resource.Left) 'Large fonts and narrow windows must fit both status regions.'
	$height = $row.Height
	$row.SetResource('1', 'Short.', 'Info')
	$row.SetResource($long, 'Complete explanation.', 'Error')
	Assert-Status ($row.Height -eq $height -and $resource.AccessibilityObject.Name -ceq $long -and $tips.GetToolTip($resource).Contains($long)) 'Truncating visible text must preserve geometry and the full accessible and hover text.'
	$row.BackColor = [Drawing.Color]::FromArgb(32, 32, 32)
	$row.ForeColor = [Drawing.Color]::White
	$bitmap        = [Drawing.Bitmap]::new($row.Width, $row.Height)

	try {
		$row.DrawToBitmap($bitmap, $row.ClientRectangle)
	} finally {
		$bitmap.Dispose()
	}
	'PASS  Footer layout, distinct status glyphs and colors, action feedback, tooltips, keyboard, accessibility and large text.'
} finally {
	$form.Dispose()

	if ( $largeFont ) {
		$largeFont.Dispose()
	}
}
