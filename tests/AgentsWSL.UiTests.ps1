# Entry via AgentsWSL.ps1 -SelfTest using the same form, handlers, and WinForms grid.
function Invoke-AgentsUiTests {
	param([string] $PreviewPath)

	function Test-UiNativeAntigravity { return $false }

	function Get-AgentsSignInState { return @{ Enabled = $false; Blocked = $false; Task = $null } }

	function Set-AgentsSignInState { throw 'The general UI fixture must not change Windows startup.' }

	function Test-UiSshEnrolled ([string]$App) { return $false }

	function Get-AgentsClaudeDesktopState { return 'Missing' }
	function Get-UiT3DesktopState { return 'Missing' }
	$script:testSoftwareInventory = @{ Installed = @('codex', 'grok', 'grok-build', 'agy', 'antigravity', 'curl', 'VS Code (Windows)')
		GuestOwner = [guid]::NewGuid().ToString('B'); GuestState = 'Running'; Message = '' }

	function Start-UiSoftwareInventory {
		if ( $script:softwareList.Visible -and -not $script:softwareJob -and -not $script:softwareBatch ) {
			Sync-UiSoftwareInventory ([pscustomobject]$script:testSoftwareInventory)
		}
	}

	function Get-UiAntigravityIconPath { return (Join-Path $PSScriptRoot '..\AgentsWSL.exe') }
	$script:testRealHomeIconSource = ${function:Get-UiHomeIconSource}
	$script:testNewGrokIcon        = $false

	function Get-UiHomeIconSource ( $Command ) {
		if ( ($Command -ceq 'grok' -and $script:testNewGrokIcon) -or
			$Command -in 'grok-build', 'ssh:grok-build', 'codex', 'ssh:codex', 'antigravity', 'agy', 'ssh:vscode' ) {
			return Join-Path $PSScriptRoot '..\AgentsWSL.exe'
		}
	}
	$script:testHostMemoryBytes = 12GB
	$script:testHostProcessors  = 5

	function Get-UiHostMemoryBytes { return $script:testHostMemoryBytes }

	function Get-UiProcessorCount { return $script:testHostProcessors }
	$parent  = & "$PSScriptRoot\Get-FixtureRoot.ps1"
	$fixture = Join-Path $parent ('agentswsl-ui-' + [guid]::NewGuid().ToString('N'))
	[void][IO.Directory]::CreateDirectory($fixture)
	$script:configPath               = Join-Path $fixture 'fixture.psd1'
	$script:testRealSave             = ${function:Save-SandboxConfig}
	$script:testWorkerProbe          = ${function:Test-UiExternalWorker}
	$script:testWrites               = 0
	$script:testSyncs                = 0
	$script:testConfirm              = $true
	$script:testExternalWorker       = $false
	$script:testClipboard            = ''
	$script:protectionState          = 'Ready'
	$script:protectionMessage        = ''
	$script:protectionElapsedSeconds = 0
	$filesToClean                    = New-Object 'Collections.Generic.List[string]'
	$filesToClean.Add((Join-Path $fixture 'folder-edit-order.txt'))
	$fontsToDispose                  = New-Object 'Collections.Generic.List[Drawing.Font]'
	$inboxDay                        = $null

	# Only external effects are replaced. Layout, key handling, data entry and event wiring are real.
	function Save-SandboxConfig {
		param($Data, $Path, $ExpectedHash, [switch] $RequestFolderUpdate)

		& $script:testRealSave $Data $Path -ExpectedHash $ExpectedHash -RequestFolderUpdate:$RequestFolderUpdate
		$script:testWrites++
	}

	function Test-SandboxConfig { param($Data) return @{ Errors = @() } }

	function Confirm-UiAction { param($Message, $Title) return $script:testConfirm }

	function Show-UiError { param($Message) throw $Message }

	function Test-AgentsLaunchPolicy { param($Data) return $true }

	# Model the guest monitor separately from the verified Windows mount receipt.
	# The standalone monitor tests exercise its real process/receipt handling.
	function Test-UiProtectionReady { return $script:protectionState -ceq 'Ready' }

	function Begin-UiProtectionMonitor { param([switch]$Retry) }

	function Update-UiProtectionMonitor {}

	function Stop-UiProtectionMonitor {}

	function Get-AgentsWorkerMutexName { return ('Local\AgentsWSL-Fixture-' + [IO.Path]::GetFileName($fixture)) }

	function Test-UiExternalWorker { return $script:testExternalWorker }

	function Set-AgentClipboard { param([string]$Text) $script:testClipboard = $Text }

	function Update-WslResourceConfig {
		param($Data, [switch]$PreserveUnspecifiedOptions)

		Assert-Ui $PreserveUnspecifiedOptions.IsPresent 'the Resources page preserves options managed outside the launcher'
		$script:testResourceUpdates++
	}

	function Start-UiWslShutdown {

		if ( $script:testShutdownStartFails ) {
			throw 'Fixture cannot start.'
		}
		$process = [pscustomobject]@{ HasExited = $false; ExitCode = 0; Disposed = $false; Killed = $false }
		$process | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
		$process | Add-Member ScriptMethod Kill { $this.Killed = $true }

		return $process
	}

	function Get-AgentsMountState { return $script:testState }

	function Start-UiMountWorker {
		param($ExpectedPolicyHash, [switch] $AllowRecoveryRestart)

		$script:testRecoveryRestart = [bool]$AllowRecoveryRestart
		Assert-Ui ($ExpectedPolicyHash -eq (Get-AgentsPolicyHash (Read-UiConfig))) 'mount worker receives the exact approved policy'
		$script:testSyncs++
		$proc = [pscustomobject]@{ HasExited = $false; ExitCode = 0 }
		$proc | Add-Member -MemberType ScriptMethod -Name Dispose -Value {}

		return $proc
	}

	function Assert-Ui {
		param([bool] $Condition, [string] $Label)
		if ( -not $Condition ) {
			throw "UI regression: $Label"
		}
	}

	function Assert-UiStatusTransitions {

		$original             = $script:mountState
		$script:quitting      = $false
		$script:resourceTimer = [Windows.Forms.Timer]::new()

		try {
			$script:tabs.SelectTab('WSL resources')
			$script:mountState = [pscustomobject]@{ Status = 'Verified'; Folders = @(@{ Windows = 'C:\Example'; Access = 'read-only' }); CheckedUtc = '2026-03-04T15:00:00Z' }
			Update-UiFolderStatus $true
			$row    = $script:statusRow
			$detail = $row.Controls['FolderStatus'].AccessibleDescription
			Assert-Ui ($row.FolderText -ceq 'Folder access checked' -and $detail.Contains('Verified access') -and
				$detail -notmatch 'Example|read-only|writable') 'the footer points to the results without listing folders or access levels'
			$script:mountState.Folders += @{ Windows = 'D:\Another'; Access = 'read-write' }
			Update-UiFolderStatus $true
			Assert-Ui ($row.FolderText -ceq 'Folder access checked' -and $row.Controls['FolderStatus'].AccessibleDescription -ceq $detail) 'one and multiple folders have the same general status'
			$script:mountState.Folders[0].Mount = '/work/project'
			$script:mountState.Folders[1].Mount = '/work/project-2'
			$script:pendingFolderMounts = @('/work/project')
			Update-UiFolderStatus $true
			Assert-Ui ($row.FolderText -ceq 'Folders pending' -and
				(Get-UiAccess $script:mountState.Folders[0]) -ceq 'Waiting to mount' -and
				(Get-UiAccess $script:mountState.Folders[0] -SavedPolicy) -ceq 'read-only' -and
				(Get-UiAccess $script:mountState.Folders[1]) -ceq 'read-write') 'only the unavailable share is marked as waiting'
			$script:pendingFolderMounts = @()
			Update-UiFolderStatus $true
			Assert-Ui ((Get-UiAccess $script:mountState.Folders[0]) -ceq 'read-only') 'reattachment restores the verified access for the original row'
			$stamp     = [DateTimeOffset]::Parse('2026-03-04T15:00:00Z')
			$localTime = $stamp.ToLocalTime().ToString('g')
			Assert-Ui ($row.Controls['FolderStatus'].AccessibleDescription.Contains($localTime)) 'ISO receipt shows local check time'
			$script:mountState.CheckedUtc = $stamp.UtcDateTime
			Update-UiFolderStatus $true
			Assert-Ui ($row.Controls['FolderStatus'].AccessibleDescription.Contains($localTime)) 'JSON date conversion preserves the check time zone'
			$height      = $row.Height
			$chartBounds = $script:resourceCharts.Bounds
			Update-UiResourceCharts @{ Now = 10; State = 'Starting'; Message = 'Reading Linux counters...'; Samples = @() }
			Assert-Ui ($row.Controls['ResourceStatus'].AccessibleDescription.Contains('Reading Linux counters')) 'sampling startup detail is in the footer'
			Set-UiStatus 'Copied the inbox path' 'Ready'
			Update-UiResourceCharts @{ Now = 11; State = 'Running'; Message = ''; Samples = @() }
			Assert-Ui ($row.ActionText -ceq 'Copied the inbox path' -and $row.ResourceText -ceq 'Monitoring resources') 'sampling does not overwrite action feedback'
			Set-UiStatus ''
			Assert-Ui ($row.Controls['FolderStatus'].Visible -and $row.Controls['ResourceStatus'].Visible -and
				$row.Height -eq $height -and $script:resourceCharts.Bounds -eq $chartBounds) 'steady footer returns without resizing the page'
			$script:tabs.SelectTab('Home')
			Sync-UiResourceSampling
			Assert-Ui (-not $row.ResourceText -and $row.FolderText) 'sampling status clears on other tabs'
		} finally {
			$script:pendingFolderMounts = @()
			$script:resourceTimer.Dispose()
			$script:mountState = $original
			Update-UiAvailability
		}
	}

	function Assert-UiFolderFailureFeedback {

		$original = $script:mountState
		$row      = $script:statusRow

		function Start-UiMountWorker { throw 'Fixture failure at C:\Example' }

		function Show-UiError {
			param($Message, $Failure, $Caption)

			Assert-Ui ($Message.Contains('C:\Example') -and $Failure -and $Caption -ceq 'Folder check could not start') 'the full worker failure reaches the error dialog'
			Set-UiStatus $Caption 'Error'
		}

		function Get-AgentsMountState { return [pscustomobject]@{ Status = 'Pending'; Folders = @(); Message = 'Fixture failure at C:\Example' } }

		try {
			Start-UiSync
			Assert-Ui ($row.ActionText -ceq 'Folder check could not start' -and
				$row.Controls['FolderStatus'].AccessibleDescription -notmatch 'Example') 'worker startup details stay outside the footer'
			$worker = [pscustomobject]@{ HasExited = $true; ExitCode = 1 }
			$worker | Add-Member -MemberType ScriptMethod -Name Dispose -Value {}
			$script:mountProcess = $worker
			$script:mountBusy    = $true
			Update-UiSyncState
			Assert-Ui ($row.ActionText -like 'Folder update did not finish*apply.log*' -and
				($row.ActionText + $row.Controls['FolderStatus'].AccessibleDescription) -notmatch 'Example') 'an interrupted worker points to the log without echoing its paths'
		} finally {
			$script:mountState = $original
			Set-UiStatus ''
			Update-UiAvailability
		}
	}

	function Assert-UiResourceGeometry ([string]$Context, [switch]$CheckKeyboard) {

		$previousTab = $script:tabs.SelectedTab

		try {
			$script:tabs.SelectTab('WSL resources')
			[Windows.Forms.Application]::DoEvents()
			$tab        = $script:tabs.SelectedTab
			$page       = $tab.RectangleToScreen($tab.ClientRectangle)
			$limits     = $script:processors.Parent
			$processors = $script:processors.Bounds
			$memory     = $script:memory.Bounds
			$apply      = $script:shutdown.Bounds
			$charts     = $script:resourceCharts.Bounds
			Assert-Ui ($charts.Left -eq $limits.Left -and $charts.Bottom -lt $limits.Top) "$Context limits start below the charts on the same left edge"
			Assert-Ui ($processors.Bottom -lt $memory.Top -and $processors.Left -eq $memory.Left -and $processors.Width -eq $memory.Width) "$Context resource inputs follow one vertical reading path (Processors $processors, Memory $memory)"
			Assert-Ui ($memory.Left -eq $apply.Left -and $apply.Top -gt $memory.Bottom -and $limits.ClientRectangle.Contains($apply)) "$Context Apply follows Memory on the same left edge"
			$preferences = $limits.Parent.Controls['WorkspacePreferences']
			$heading     = $limits.Controls['ResourceLimitsTitle'].Font
			Assert-Ui ( $heading.Bold -and $heading.SizeInPoints -ge $limits.Font.SizeInPoints -and
				$heading.Equals( $preferences.Controls['WorkspacePreferencesTitle'].Font ) ) "$Context headings follow the page text size"
			if ( $script:resourceCharts.Memory.Top -eq $script:resourceCharts.Throughput.Top ) {
				Assert-Ui ( $preferences.Top -eq $limits.Top -and $preferences.Bottom -eq $limits.Bottom -and
					[Math]::Abs($script:resourceCharts.Memory.Width - $limits.Width) -le 1 -and
					$preferences.Left -gt $limits.Right -and $preferences.Right -eq $charts.Right ) "$Context app preferences and limits align with the two charts"
			} else {
				Assert-Ui ( $preferences.Left -eq $limits.Left -and $preferences.Right -eq $charts.Right -and
					$preferences.Top -gt $limits.Bottom ) "$Context app preferences stack below limits"
			}
			Assert-Ui ( $processors.Height -eq $memory.Height ) "$Context resource selections have equal heights"
			Assert-Ui (-not $tab.HorizontalScroll.Visible) "$Context resource page must not scroll horizontally"

			$scale = $script:form.MonitorDpi / 96.0
			$rows  = $preferences.Controls

			foreach ( $name in 'StartAtSignIn', 'KeepWarm', 'StopAgentsOnExit', 'Headless' ) {
				$box   = $rows[$name]
				$hint  = if ( $name -eq 'StartAtSignIn' ) { $rows['SignInHint'] } else { $rows[$name + 'Hint'] }
				$inset = $hint.Left - $box.Left
				$glyph = [AgentsTestMonitor]::MeasureCheckBox( $box, $inset )
				$text  = [Windows.Forms.TextRenderer]::MeasureText( $box.Text, $box.Font )
				Assert-Ui ( [Math]::Abs( $inset - 16 * $scale ) -le 1 ) "$Context $name hint aligns with the caption ($inset px)"
				Assert-Ui ( [Math]::Abs( $glyph.Width - 13 * $scale ) -le 1 -and
					[Math]::Abs( $glyph.Height - 13 * $scale ) -le 1 ) "$Context $name glyph follows the monitor ($glyph)"
				Assert-Ui ( [Math]::Abs( $glyph.Top - ( $box.Height - $glyph.Bottom ) ) -le 2 -and
					$glyph.Right -lt $inset ) "$Context $name glyph is centered and clear of the caption"
				Assert-Ui ( $box.Width -ge $text.Width + $inset -and $box.Height -ge $text.Height -and
					$box.Bottom -lt $hint.Top -and $hint.Height -ge $hint.GetPreferredSize( $hint.Size ).Height ) "$Context $name caption and hint fit"
			}

			foreach ( $inputBox in $script:processors, $script:memory ) {
				$row   = $limits.GetRow( $inputBox )
				$label = $limits.GetControlFromPosition( 0, $row - 1 )
				$hint  = $limits.GetControlFromPosition( 0, $row + 1 )
				Assert-Ui ( [Math]::Abs( $inputBox.Top - $label.Bottom - 4 * $scale ) -le 1 -and
					[Math]::Abs( $hint.Top - $inputBox.Bottom - 4 * $scale ) -le 1 ) "$Context $($inputBox.Name) spacing follows the monitor"
				Assert-Ui ( $inputBox.Height -ge $inputBox.Font.Height ) "$Context $($inputBox.Name) shows the whole caption"
				$captionWidth   = [Windows.Forms.TextRenderer]::MeasureText([string]$inputBox.Items[0], $inputBox.Font).Width
				$availableWidth = $inputBox.ClientSize.Width - [Windows.Forms.SystemInformation]::VerticalScrollBarWidth - 4
				Assert-Ui ($captionWidth -le $availableWidth) "$Context $($inputBox.Name) must fit its default caption beside the dropdown arrow ($captionWidth px in $availableWidth px)"
			}

			if ( $tab.VerticalScroll.Visible ) {
				$tab.ScrollControlIntoView($script:shutdown)
				[Windows.Forms.Application]::DoEvents()
			}
			Assert-Ui ($page.Contains($limits.RectangleToScreen($apply))) "$Context can reach the complete Apply action"
			$tab.AutoScrollPosition = [Drawing.Point]::Empty

			if ( $CheckKeyboard ) {
				$mnemonic = [Windows.Forms.Label].GetMethod('ProcessMnemonic', [Reflection.BindingFlags]'Instance,NonPublic')

				foreach ( $entry in @(@('p', $script:processors), @('m', $script:memory)) ) {
					$label = $limits.GetControlFromPosition(0, ($limits.GetRow($entry[1]) - 1))
					Assert-Ui ($mnemonic.Invoke($label, @([char]$entry[0])) -and $entry[1].ContainsFocus) "$Context keyboard shortcut for $($label.Text)"
					Assert-Ui ($entry[1].AccessibleDescription -like '*default*') "$Context defaults announced with the input"
					[AgentsTestMonitor]::PressKey($entry[1].Handle, [int][Windows.Forms.Keys]::Down)
					Assert-Ui ($entry[1].SelectedIndex -eq 1) "$Context Down selects the first explicit limit"
					[AgentsTestMonitor]::PressKey($entry[1].Handle, [int][Windows.Forms.Keys]::Up)
					Assert-Ui ($entry[1].SelectedIndex -eq 0) "$Context Up restores Default"
				}
				Assert-Ui ($limits.SelectNextControl($script:memory, $true, $true, $false, $false) -and $script:shutdown.Focused) "$Context Tab moves from Memory to Apply"
			}
		} finally {
			$script:tabs.SelectedTab = $previousTab
		}
	}

	function Send-GridKey {
		param([Windows.Forms.Keys]$Key)

		$message = [Windows.Forms.Message]::Create($script:folders.Handle, 256, [IntPtr]::Zero, [IntPtr]::Zero)
		$method  = $script:folders.GetType().GetMethod('ProcessCmdKey', [Reflection.BindingFlags]'Instance,NonPublic')

		return $method.Invoke($script:folders, [object[]]@($message, $Key))
	}

	function Invoke-GridEvent {
		param([string]$Name, [int]$Column, [int]$Row)

		$method = $script:folders.GetType().GetMethod($Name, [Reflection.BindingFlags]'Instance,NonPublic')
		$method.Invoke($script:folders, @([Windows.Forms.DataGridViewCellEventArgs]::new($Column, $Row)))
	}

	function Open-AccessChoices ([int]$Row) {

		$grid   = $script:folders
		$bounds = $grid.GetCellDisplayRectangle($grid.Columns['Requested'].Index, $Row, $true)
		[AgentsTestMonitor]::Click($grid.Handle, $bounds.Right-8, ($bounds.Top + [int]($bounds.Height / 2)))
		Assert-Ui $grid.AccessEditor.DroppedDown 'mouse opens the Requested access selector'
	}

	function Select-AccessChoice ([string]$Choice) {

		$selector = $script:folders.AccessEditor
		[AgentsTestMonitor]::ClickChoice($selector.Handle, $selector.Items.IndexOf($Choice))
	}

	function Assert-GridActions {
		param([int]$Row, [string]$Context)

		$grid = $script:folders

		foreach ( $name in @('Requested', 'Remove') ) {
			$col     = $grid.Columns[$name].Index
			$bounds  = $grid.GetCellDisplayRectangle($col, $Row, $false)
			$clipped = $grid.GetCellDisplayRectangle($col, $Row, $true)
			Assert-Ui ($bounds.Equals($clipped) -and $grid.ClientRectangle.Contains($bounds)) "$Context full $name hit target"
			$extent = [Windows.Forms.TextRenderer]::MeasureText([string]$grid.Rows[$Row].Cells[$name].Value, $grid.Font)
			Assert-Ui ($bounds.Width -ge $extent.Width + 4 -and $bounds.Height -ge $extent.Height + 4) "$Context $name text fits (cell $bounds, text $extent, grid $($grid.Size), first $($grid.FirstDisplayedScrollingRowIndex), shown $($grid.DisplayedRowCount($false)))"
			$hit = $grid.HitTest($bounds.Left + [int]($bounds.Width / 2), $bounds.Top + [int]($bounds.Height / 2))
			Assert-Ui ($hit.RowIndex -eq $Row -and $hit.ColumnIndex -eq $col) "$Context $name hit test"
		}
	}

	function Assert-FolderScrollRecovery ( $Grid, $Entries ) {

		$form   = $script:form
		$tabs   = $script:tabs
		$dpi    = $form.MonitorDpi
		$limit  = $Grid.MaximumSize
		$writes = $script:testWrites
		$syncs  = $script:testSyncs

		# Collapse the viewport after the app captures the scroll position,
		# as can happen while Windows rescales a hidden window.
		$collapse = [EventHandler] {
			$script:folders.MaximumSize = [Drawing.Size]::new( 0, 1 )
		}
		$Grid.CurrentCell = $Grid.Rows[10].Cells['Requested']
		$Grid.FirstDisplayedScrollingRowIndex = 9
		$tabs.SelectTab( 'Home' )
		$form.Hide()
		$form.Add_MonitorMetricsChanging( $collapse )

		try {
			foreach ( $next in 144, 96, $dpi ) {
				[AgentsTestMonitor]::Change( $form.Handle, $next, $form.Left, $form.Top, $form.Width, $form.Height )
				Assert-Ui ( $Grid.DisplayedRowCount( $true ) -eq 0 ) "Hidden folder list has no row space at $next DPI"
			}

			$script:config.Folders = $Entries[0..36]
			Sync-UiFolderRows
			Show-UiMainWindow
			[Windows.Forms.Application]::DoEvents()
			Assert-Ui ( $tabs.SelectedTab.Name -ceq 'Home' -and -not $Grid.Visible ) 'Reopening stays on Home while a folder scroll is pending'
			$tabs.SelectTab( 'Folder access' )
			$Grid.MaximumSize = $limit
			$Grid.Parent.PerformLayout()
			[Windows.Forms.Application]::DoEvents()
			Assert-Ui ( $Grid.FirstDisplayedScrollingRowIndex -eq 9 -and $Grid.CurrentRow.Index -eq 10 ) 'A hidden refresh preserves the folder position until rows fit again'

			$tabs.SelectTab( 'Home' )
			$script:config.Folders = $Entries[0..1]
			Sync-UiFolderRows
			$tabs.SelectTab( 'Folder access' )
			[Windows.Forms.Application]::DoEvents()
			Assert-Ui ( $Grid.FirstDisplayedScrollingRowIndex -eq 0 ) 'A shorter list restores within its new range'

			$tabs.SelectTab( 'Home' )
			$script:config.Folders = @()
			Sync-UiFolderRows
			Assert-Ui ( $Grid.Rows.Count -eq 0 ) 'Clearing a hidden list discards its pending position'
		} finally {
			$form.Remove_MonitorMetricsChanging( $collapse )
			$Grid.MaximumSize = $limit
			$script:config.Folders = $Entries
			Sync-UiFolderRows
			$tabs.SelectTab( 'Folder access' )
			[Windows.Forms.Application]::DoEvents()
		}
		Assert-Ui ( $Grid.FirstDisplayedScrollingRowIndex -eq 0 -and $script:testWrites -eq $writes -and
			$script:testSyncs -eq $syncs ) 'Reopening and restoring position never save or sync folder access'
	}

	function Assert-FolderProgress ($Grid, $Entries, [int] $Row) {

		$before = $script:mountState
		$wasBusy = $script:mountBusy
		$waiting = $script:pendingFolderMounts
		$existing = $Grid.Rows[$Row - 1].Cells['Effective']
		$first = $Grid.Rows[$Row].Cells['Effective']
		$second = $Grid.Rows[$Row + 1].Cells['Effective']
		$scan = $Entries[$Row].Clone()
		$other = $Entries[$Row + 1].Clone()
		$scan.Phase = $other.Phase = 'Checking'
		$scan.StartedUtc = [DateTime]::UtcNow.AddSeconds(-72).ToString('o')
		$other.StartedUtc = [DateTime]::UtcNow.AddSeconds(-4)
		$prior = @($Entries | Where-Object { $_.Mount -cnotin $scan.Mount, $other.Mount })

		try {
			$script:mountBusy = $true
			$script:mountState = [pscustomobject]@{
				Status = 'Pending'; Phase = 'Checking'; CheckedUtc = $scan.StartedUtc
				Folders = $prior; Progress = @($other, $scan)
			}
			Update-UiFolderProgress
			Assert-Ui ($existing.Value -like 'Checking 1:*' -and $existing.ToolTipText.Contains('read-only') -and
				$first.Value -ceq 'Queued' -and $second.Value -ceq 'Queued') 'baseline checks and queued additions have distinct statuses'
			$script:mountState.Phase = 'NewExclusions'
			$scan.Phase = 'Scanning'
			$other.Phase = 'Mounting'
			$script:pendingFolderMounts = @($Entries[0].Mount)
			$scroll = $Grid.FirstDisplayedScrollingRowIndex
			Open-AccessChoices $Row
			Update-UiFolderProgress
			Assert-Ui ($existing.Value -ceq 'read-only' -and $Grid.Rows[0].Cells['Effective'].Value -ceq 'Waiting to mount' -and
				(Get-UiAccess $Entries[$Row - 1] -SavedPolicy) -ceq 'Unknown') 'existing shares keep their displayed access without approving pending changes'
			Assert-Ui ($first.Value -like 'Scanning 1:*' -and $second.Value -like 'Mounting 0:*') 'each addition shows its own stage and elapsed time by mount'
			$scan.Items = 12398
			$other.Phase = 'Staged'
			Update-UiFolderProgress
			Assert-Ui ($first.Value -ceq ('Scanned {0:0.#}k' -f 12.4) -and $first.ToolTipText.Contains(('{0:N0}' -f $scan.Items)) -and
				$first.ToolTipText.Contains('1:') -and $second.Value -ceq 'Waiting to share') 'the compact count has an exact elapsed scan tooltip while a sibling waits for publication'
			Assert-Ui ($Grid.AccessEditor.DroppedDown -and $Grid.EditingMount -ceq $scan.Mount -and
				$Grid.FirstDisplayedScrollingRowIndex -eq $scroll -and $Grid.Rows[$Row].Cells['Effective'] -eq $first) 'progress updates preserve the open editor, scroll position and cells'
			[void](Send-GridKey Escape)
			$scan.Phase = 'Verifying'
			$other.Phase = 'Offline'
			Update-UiFolderProgress
			Assert-Ui ($first.Value -like 'Verifying *' -and $second.Value -ceq 'Waiting to mount') 'offline folders are distinguished from ongoing verification'
			$scan.Phase = 'Publishing'
			$other.Windows = 'D:\Replacement'
			Update-UiFolderProgress
			Assert-Ui ($first.Value -like 'Sharing *' -and $second.Value -ceq 'Queued') 'publication and stale progress never imply verified access'
			$scan.Access = 'read-write'
			$other.Windows = $Entries[$Row + 1].Windows
			$other.VolumeRoot = 'different-volume'
			Update-UiFolderProgress
			Assert-Ui ($first.Value -ceq 'Queued') 'a subsequent access edit invalidates the previous progress'
			Assert-Ui ($second.Value -ceq 'Queued') 'progress for a different volume at the same path is ignored'
			$script:mountBusy = $false
			$script:mountState = [pscustomobject]@{ Status = 'Verified'; Folders = $Entries }
			Sync-UiFolderRows
			Assert-Ui ($first.Value -ceq 'read-only' -and -not $first.ToolTipText -and -not $existing.ToolTipText) 'a completed check clears the progress and its tooltips'
			$script:bootScan = @{ mount = $scan.Mount; items = 18005; waiting = @($scan.Mount, $other.Mount) }
			Update-UiFolderProgress -Refresh
			Assert-Ui ($first.Value -like 'Scanned 18*k' -and $first.ToolTipText -like 'Checked * entries*' -and
				$second.Value -ceq 'Queued' -and $existing.Value -ceq 'read-only') 'boot progress is shown only on unpublished shares'
			$script:bootScan = $null
			Update-UiFolderProgress -Refresh
			Assert-Ui ($first.Value -ceq 'read-only' -and -not $first.ToolTipText) 'a verified boot mount loses its progress caption'
		} finally {
			$script:bootScan = $null
			$Grid.CancelAccessEdit()
			$script:mountBusy = $wasBusy
			$script:mountState = $before
			$script:pendingFolderMounts = $waiting
			Sync-UiFolderRows
		}
	}

	function Assert-FolderPathCommands ($grid, $entries) {

		$menu                                 = $grid.GetType().GetField('pathMenu', [Reflection.BindingFlags]'Instance,NonPublic').GetValue($grid)
		$grid.FirstDisplayedScrollingRowIndex = 0
		$windows                              = $grid.Rows[0].Cells['Windows']
		$bounds                               = $grid.GetCellDisplayRectangle($windows.ColumnIndex, 0, $true)
		[AgentsTestMonitor]::Click($grid.Handle, $bounds.Left+4, $bounds.Top+4)
		Assert-Ui ($grid.CurrentCell -eq $windows -and $grid.SelectedCells.Count -eq 0 -and $grid.SelectedRows.Count -eq 0) 'a path click focuses the cell without selecting any data'
		$grid.CurrentCell = $grid.Rows[1].Cells['Mount']
		[AgentsTestMonitor]::RightClick($grid.Handle, $bounds.Left+4, $bounds.Top+4)
		Assert-Ui ($menu.Visible -and $menu.Items[0].Text -ceq 'Copy Windows path') 'right-click on a Windows path offers a Windows copy action'
		# A refresh while the popup is open must preserve the value it was opened for.
		$windows.Value = 'C:\Replacement'
		$menu.Items[0].PerformClick()
		$menu.Close()
		$windows.Value = $entries[0].Windows
		Assert-Ui ($script:testClipboard -ceq $entries[0].Windows -and $grid.SelectedCells.Count -eq 0) 'right-click copies the entire original Unicode Windows path even when another cell has focus'
		$mount  = $grid.Rows[2].Cells['Mount']
		$bounds = $grid.GetCellDisplayRectangle($mount.ColumnIndex, 2, $true)
		[AgentsTestMonitor]::RightClick($grid.Handle, $bounds.Left+4, $bounds.Top+4)
		Assert-Ui ($menu.Visible -and $menu.Items[0].Text -ceq 'Copy WSL path') 'right-click on a WSL path offers a WSL copy action'
		$menu.Items[0].PerformClick()
		$menu.Close()
		Assert-Ui ($script:testClipboard -ceq $entries[2].Mount) 'the menu copies the clicked mount'
		$grid.CurrentCell = $grid.Rows[1].Cells['Mount']

		foreach ( $key in ([Windows.Forms.Keys]'Shift,F10'), [Windows.Forms.Keys]::Apps ) {
			Assert-Ui ((Send-GridKey $key) -and $menu.Visible -and $menu.Items[0].Selected -and $menu.Items[0].Text -ceq 'Copy WSL path') 'the keyboard menu focuses the copy action for the current path'
			$menu.Items[0].PerformClick()
			$menu.Close()
			Assert-Ui ($script:testClipboard -ceq $entries[1].Mount) 'keyboard menu copies the focused mount'
		}
		$grid.CurrentCell = $windows
		Assert-Ui ((Send-GridKey ([Windows.Forms.Keys]'Control,C')) -and $script:testClipboard -ceq $entries[0].Windows) 'Ctrl+C copies the current Windows path'
		$bounds = $grid.GetCellDisplayRectangle($grid.Columns['Effective'].Index, 1, $true)
		[AgentsTestMonitor]::RightClick($grid.Handle, $bounds.Left+4, $bounds.Top+4)
		Assert-Ui (-not $menu.Visible -and $script:testWrites -eq 0 -and $script:testSyncs -eq 0) 'non-path cells have no copy menu and path commands never change folder settings'
	}
	Add-Type -Path (Join-Path $PSScriptRoot 'AgentsWSL.TestMonitor.cs') -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll'

	try {
		Assert-Ui (-not (& $script:testWorkerProbe)) 'idle worker probe uses a test-owned name'
		$fixtureMutex = [Threading.Mutex]::new($true, (Get-AgentsWorkerMutexName))

		try {
			Assert-Ui (& $script:testWorkerProbe) 'worker probe detects an existing worker without taking its lock'
		} finally {
			$fixtureMutex.ReleaseMutex()
			$fixtureMutex.Dispose()
		}
		Assert-Ui (-not (& $script:testWorkerProbe)) 'observation does not leave a worker mutex behind'
		$script:config          = @{ Folders = @(); InboxWindows = $fixture; InboxMount = '/inbox'; BrowseStart = $fixture; Memory = ''; Processors = 0; Swap = ''; AutoMemoryReclaim = ''; Software = @(); HiddenGlobs = @(); ProtectedWindowsPaths = @(); Headless = $false }
		$script:config.Software = @(foreach ( $name in @('codex', 'grok', 'grok-build', 'agy', 'antigravity', 'curl') ) { @{ Name = $name; Version = '1.0.0'; Path = ('/fixture/' + $name) } })
		& $script:testRealSave $script:config $script:configPath
		$script:mountState = [pscustomobject]@{ Status = 'Unknown'; Folders = @(); Message = 'No policy has been verified.' }
		$script:testState  = $script:mountState
		New-AgentsMainForm
		$script:form.Opacity       = 0
		$script:form.ShowInTaskbar = $false
		$script:form.Show()
		[Windows.Forms.Application]::DoEvents()
		Assert-Ui ($script:tabs.SelectedTab.Name -ceq 'Home') 'Home opens first'
		$serversTab = $script:tabs.TabPages['Servers']
		Assert-Ui ($serversTab -and $serversTab.Text -ceq 'Servers' -and
			$serversTab.Contains($script:servicesView.Page)) 'The Servers tab opens the environment manager'
		$serverSwitch = $script:servicesView.Availability
		$homeSwitch   = $script:showMissingApps
		Assert-Ui ( $serverSwitch.GetType() -eq $homeSwitch.GetType() -and $serverSwitch.Padding -eq $homeSwitch.Padding -and
			$serverSwitch.PreferredSize.Height -eq $homeSwitch.PreferredSize.Height ) 'Home and Servers use the same size switch'

		foreach ( $inputBox in $script:processors, $script:memory ) {
			Assert-Ui ($inputBox.SelectedIndex -eq 0 -and $inputBox.Text -ceq $inputBox.Items[0] -and $inputBox.Text -match '^Default \(.+\)$') "$($inputBox.Name) opens with the named default selected"
		}
		Assert-Ui ($script:statusRow.FolderText -ceq 'Folder access needs a check') 'first paint explains an unverified setup'
		Assert-UiStatusTransitions
		Assert-UiFolderFailureFeedback
		Invoke-UiTabPaintChecks
		Assert-UiResourceGeometry 'initial whole-form DPI' -CheckKeyboard
		$initialSize = $script:form.Size

		try {
			$script:form.Size = $script:form.MinimumSize
			Assert-UiResourceGeometry 'minimum window size'
		} finally {
			$script:form.Size = $initialSize
		}
		Invoke-UiHomeChecks
		Invoke-UiHomeVisibilityChecks
		Assert-UiHomeMonitorChanges
		Invoke-UiProtectionGateChecks
		$script:tabs.SelectTab('Folder access')
		[Windows.Forms.Application]::DoEvents()
		Assert-Ui ($script:emptyFolders.Visible -and $script:folders.Rows.Count -eq 0) 'empty folder list'
		Assert-Ui ($script:addFolder.Text -ceq '+ Add folder' -and ($script:addFolder.FlatStyle -ne 'Flat' -or $script:addFolder.FlatAppearance.BorderSize -gt 0)) 'standard labeled Add folder button has a visible border'
		$exclusions = $script:addFolder.Parent.Controls['EditExclusions']
		Assert-Ui ($exclusions.Visible -and $exclusions.Right -le $script:addFolder.Left -and $exclusions.AccessibleDescription -like '*inbox*' -and
			$script:tabs.TabPages['WSL resources'].Controls.Find('EditExclusions', $true).Count -eq 0) 'exclusions appear beside Add folder and explain which folders are scanned'
		Invoke-UiTrayInboxChecks
		Invoke-UiSoftwareChecks
		Test-HomeIconSpacing

		if ( $PreviewPath ) {
			# A deliberately generic design fixture. No Windows account or machine paths enter the image.
			$script:config.Folders = @(
				@{ Windows = 'D:\Projects\Example'; Mount = '/work/example'; Access = 'read-only' },
				@{ Windows = 'D:\Projects\Notes'; Mount = '/work/notes'; Access = 'read-write' }
			)
			$script:mountState = [pscustomobject]@{ Status = 'Verified'; Folders = $script:config.Folders; Message = 'Folder access verified.' }
			Set-UiStatus ''
			Update-UiFolderStatus $true
			Sync-UiFolderRows
			[Windows.Forms.Application]::DoEvents()
			$bitmap = [Drawing.Bitmap]::new($script:form.Width, $script:form.Height)

			try {
				$script:form.DrawToBitmap($bitmap, [Drawing.Rectangle]::new(0, 0, $bitmap.Width, $bitmap.Height))
				$bitmap.Save($PreviewPath, [Drawing.Imaging.ImageFormat]::Png)
			} finally {
				$bitmap.Dispose()
			}
		}
		$long                  = ([string][char]0x03A9) + ('-long-folder-name' * 8)
		$fixtureRows           = @(for ( $n = 0; $n -lt 40; $n++ ) { @{ Windows = (Join-Path $fixture "$long-$n"); Mount = "/work/folder-$n"; Access = 'read-only' } })
		$script:config.Folders = $fixtureRows
		& $script:testRealSave $script:config $script:configPath
		Sync-UiFolderRows
		Assert-Ui ($script:folders.Rows.Count -eq 40 -and -not $script:emptyFolders.Visible) 'scrollable long Unicode folder list'
		Assert-Ui ($script:folders.Rows[0].Cells['Windows'].ToolTipText -ceq $fixtureRows[0].Windows) 'complete path available'
		Assert-Ui (-not $script:folders.Columns.Contains('Edit')) 'no redundant Edit or Save action'
		$accessible = $script:folders.Rows[0].Cells['Requested'].AccessibilityObject
		Assert-Ui ($accessible.Role -eq 'ComboBox' -and $accessible.Name -ceq ('Requested access for ' + $fixtureRows[0].Windows)) 'accessible selector identifies its folder'
		$grid = $script:folders
		Assert-FolderScrollRecovery $grid $fixtureRows
		Assert-FolderPathCommands $grid $fixtureRows
		$selectorColumn = $grid.Columns['Requested'].Index
		# Keep the current cell visible on either side of a DPI transition.
		# Near the end of the grid, WinForms clamps the scroll position to fill the viewport.
		$row              = 20
		$grid.CurrentCell = $grid.Rows[$row].Cells['Requested']
		Assert-Ui ($grid.SelectedCells.Count -eq 0 -and $grid.SelectedRows.Count -eq 0 -and
			$grid.CurrentCell.AccessibilityObject.Role -eq 'ComboBox') 'moving to an access selector does not select the folder row'
		$grid.FirstDisplayedScrollingRowIndex = $row - 1
		[void]$grid.Focus()
		Invoke-UiThemeChecks
		Assert-FolderProgress $grid $fixtureRows $row
		$script:observedTestDpi = 0
		$script:form.Add_MonitorMetricsChanged({ param($sender, $eventArgs) $script:observedTestDpi = $sender.MonitorDpi })
		$originalDpi = $script:form.MonitorDpi

		foreach ( $targetDpi in @(120, 144, 96, 144, $originalDpi) ) {
			[AgentsTestMonitor]::Change($script:form.Handle, $targetDpi, $script:form.Left, $script:form.Top, $script:form.Width, $script:form.Height)
			[Windows.Forms.Application]::DoEvents()
			Assert-Ui ($script:observedTestDpi -eq $targetDpi) "native monitor DPI transition to $targetDpi"
			$projectIcon = $script:tabs.TabPages['About'].Controls.Find('AboutProject', $true)[0].Image
			Assert-Ui ($projectIcon.Height -eq [Math]::Round(16 * $targetDpi / 96.0) -and
				$projectIcon.Width -eq $projectIcon.Height + [Math]::Round(9 * $targetDpi / 96.0)) 'About rescales the icon and its label gap together on monitor changes'
			Assert-GridActions $row "after monitor DPI message $targetDpi"
			Assert-UiResourceGeometry "after whole-form monitor transition to $targetDpi"
		}

		# Exercise the actual DPI metric calculation at each scale and again on the way back.
		# The earlier messages verify native event dispatch. Physical moves need two displays.
		foreach ( $dpi in @(96, 120, 144, 192, 96) ) {
			$scale  = $dpi / 96.0
			$scaled = [Drawing.Font]::new('Segoe UI', ([single](9 * $scale)))
			$fontsToDispose.Add($scaled)
				$grid.Font              = $scaled
				$script:form.ClientSize = [Drawing.Size]::new([int](620 * $scale), [int](410 * $scale))
				$grid.UpdateMetrics($dpi)
				[Windows.Forms.Application]::DoEvents()
				$grid.CurrentCell                     = $grid.Rows[$row].Cells['Requested']
				$grid.FirstDisplayedScrollingRowIndex = $row
				$scroll                               = $grid.FirstDisplayedScrollingRowIndex
				$cell                                 = $grid.GetCellDisplayRectangle($selectorColumn, $row, $true)
				$resting                              = $grid.Rows[$row].Cells['Requested'].GetContentBounds($row)
				$resting.Offset($cell.Location)
				Assert-Ui ([Math]::Abs(($resting.Top - $cell.Top) - ($cell.Bottom - $resting.Bottom)) -le 1 -and $resting.Height -ge $grid.Font.Height) "DPI $dpi closed selector is vertically centered"
				Invoke-GridEvent 'OnCellMouseEnter' $selectorColumn $row
				Assert-GridActions $row "DPI $dpi hover"
				Open-AccessChoices $row
				Assert-Ui ($grid.EditingMount -ceq $fixtureRows[$row].Mount -and $grid.AccessEditor.Visible) "DPI $dpi inline access editor"
				Assert-Ui ($grid.AccessEditor.Bounds.Equals($resting) -and $grid.AccessEditor.ItemHeight -ge $grid.Font.Height) "DPI $dpi native open selector matches the centered resting control"
				Assert-Ui ($grid.GetCellDisplayRectangle($selectorColumn, $row, $true).Equals($cell)) "DPI $dpi anchored access selector"
				Assert-GridActions $row "DPI $dpi editing"
				$grid.AccessEditor.SelectedItem = 'read-write'
				Assert-Ui (Send-GridKey Escape) "DPI $dpi Escape handled"
				Assert-Ui ($null -eq $grid.EditingMount -and $grid.CurrentRow.Index -eq $row -and $grid.CurrentCell.ColumnIndex -eq $selectorColumn -and $grid.FirstDisplayedScrollingRowIndex -eq $scroll) "DPI $dpi selection, focus and scroll restored"
		}
		Assert-Ui ($script:testWrites -eq 0 -and $script:testSyncs -eq 0) 'Escape at every scale leaves the saved access untouched'
		Assert-Ui (Send-GridKey F2) 'F2 starts editing'
		Assert-Ui ($grid.AccessEditor.SelectedItem -ceq 'read-only' -and (Send-GridKey Enter)) 'Enter accepts the currently selected access'
		Assert-Ui ($script:testWrites -eq 0 -and $script:testSyncs -eq 0) 'accepting unchanged access performs zero writes and restarts'
		$script:testConfirm = $false
		Invoke-GridEvent 'OnCellMouseLeave' $selectorColumn $row
		Invoke-GridEvent 'OnCellContentClick' $grid.Columns['Remove'].Index $row
		Assert-Ui (@($script:config.Folders).Count -eq $fixtureRows.Count -and $script:testWrites -eq 0) 'focusing a row does not activate its hidden Remove action'
		Open-AccessChoices $row
		$remapped = Read-UiConfig
		$remapped.Folders[$row].Windows = Join-Path $fixture 'replacement'
		& $script:testRealSave $remapped $script:configPath
		Select-AccessChoice 'read-write'
		Assert-Ui ($script:testWrites -eq 0 -and $script:testSyncs -eq 0 -and (Read-UiConfig).Folders[$row].Access -eq 'read-only' -and $grid.Rows[$row].Cells['Windows'].Value -eq $remapped.Folders[$row].Windows) 'a stale selection cannot grant write access to a replacement folder'

		# The scrolling, DPI and stale-edit checks above need the long list.
		# Subsequent policy saves only need the edited folder and two neighbors.
		$fixtureRows           = @($fixtureRows[0], $fixtureRows[$row], $fixtureRows[-1])
		$row                   = 1
		$script:config.Folders = $fixtureRows
		& $script:testRealSave $script:config $script:configPath
		Sync-UiFolderRows
		Open-AccessChoices $row
		Select-AccessChoice 'read-write'
		Assert-Ui ($script:testWrites -eq 1 -and $script:testSyncs -eq 1 -and $script:mountBusy -and $null -eq $grid.EditingMount) 'choosing access immediately starts one sync without confirmation or Save'
		$script:testConfirm = $true
		$firstWorkerFolders = (Read-UiConfig).Folders
		Assert-Ui ($grid.Rows[$row].Cells['Effective'].Value -eq 'Unknown' -and $grid.Enabled -and -not (Test-UiCanLaunch)) 'pending access remains editable with launches paused'
		Open-AccessChoices $row
		Assert-Ui ($grid.EditingMount -ceq $fixtureRows[$row].Mount -and $grid.AccessEditor.SelectedItem -eq 'read-write') 'reopens the same row on its new requested access'
		Select-AccessChoice 'read-only'
		Assert-Ui ($script:testWrites -eq 2 -and $script:testSyncs -eq 1 -and $script:mountChangeQueued -and (Read-UiConfig).Folders[$row].Access -eq 'read-only') 'second edit persists without starting overlapping workers'
		Update-UiSyncState
		Assert-Ui ($script:statusRow.FolderText -ceq 'Latest change queued' -and $script:statusRow.Controls['FolderStatus'].AccessibleDescription.Contains('safe to switch')) 'queued changes show priority while the current worker is active'
		Assert-Ui ([IO.File]::ReadAllText($script:queuedPolicyPath) -eq (Get-AgentsPolicyHash (Read-UiConfig))) 'queued approval identifies the exact saved permissions'
		$script:testState              = [pscustomobject]@{ Status = 'Verified'; Folders = $firstWorkerFolders; Message = 'Verified first edit' }
		$script:mountProcess.HasExited = $true
		Update-UiSyncState
		Assert-Ui ($script:testSyncs -eq 2 -and $script:mountBusy -and -not $script:mountChangeQueued -and -not [IO.File]::Exists($script:queuedPolicyPath) -and -not (Test-UiCanLaunch)) 'one follow-up applies the latest request'
		$script:testState              = [pscustomobject]@{ Status = 'Verified'; Folders = (Read-UiConfig).Folders; Message = 'Verified second edit' }
		$script:mountProcess.HasExited = $true
		Update-UiSyncState
		Assert-Ui ($grid.Rows[$row].Cells['Effective'].Value -eq 'read-only' -and $grid.Enabled -and (Test-UiCanLaunch)) 'second edit becomes verified and launches resume'
		Assert-Ui (-not $script:folderRecovery.Visible -and $script:form.Controls.Find('RetryMounts', $true).Count -eq 0) 'verified settings have no manual apply or retry action'
		$script:testExternalWorker = $true
		Assert-Ui (-not (Test-UiCanLaunch)) 'tray notices external worker before next timer tick'
		Update-UiSyncState
		Assert-Ui ($script:statusRow.FolderText -ceq 'Sandbox update in progress') 'a shared worker lock alone does not report a folder check'
		Assert-Ui ($script:mountBusy -and $grid.Enabled -and -not $script:folderRecovery.Visible) 'external worker still permits editing and hides recovery'
		[void](Send-GridKey F2)
		$grid.AccessEditor.SelectedItem = 'read-write'
		[void](Send-GridKey Enter)
		[void](Send-GridKey F2)
		$grid.AccessEditor.SelectedItem = 'read-only'
		[void](Send-GridKey Enter)
		Assert-Ui ($script:statusRow.FolderText -ceq 'Latest change queued') 'edits queued during an external operation retain priority'
		$script:testExternalWorker = $false
		Update-UiSyncState
		Assert-Ui ($script:testWrites -eq 4 -and $script:testSyncs -eq 2 -and -not $script:mountBusy -and (Test-UiCanLaunch)) 'returning to verified policy coalesces queued edits without another restart'
		[void](Send-GridKey F2)
		$grid.AccessEditor.SelectedItem = 'read-write'
		[void](Send-GridKey Enter)
		$script:testState              = [pscustomobject]@{ Status = 'Failed'; Folders = @(); Message = 'Fixture verification failure' }
		$script:mountProcess.ExitCode  = 1
		$script:mountProcess.HasExited = $true
		Update-UiSyncState
		Assert-Ui ($grid.Enabled -and -not (Test-UiCanLaunch) -and $script:statusRow.FolderText -ceq 'Folder check failed' -and
			$script:folderRecovery.CanSelect -and $script:folderRecovery.AccessibleName -ceq 'Retry folder check' -and
			$script:statusRow.Controls['FolderStatus'].AccessibleDescription.Contains('Retry folder check')) 'failed worker offers keyboard-accessible recovery'
		$script:testConfirm = $false
		$script:folderRecovery.PerformClick()
		Assert-Ui ($script:testSyncs -eq 3 -and -not $script:mountProcess) 'declining recovery preserves running sessions'
		$script:testConfirm = $true
		$script:folderRecovery.PerformClick()
		Assert-Ui ($script:testSyncs -eq 4 -and $script:testWrites -eq 5 -and $script:testRecoveryRestart -and -not $script:folderRecovery.Visible) 'confirmed retry authorizes recovery in one worker without rewriting settings'
		$script:mountProcess.ExitCode  = 1
		$script:mountProcess.HasExited = $true
		Update-UiSyncState
		Update-UiSyncState
		Assert-Ui ($script:testSyncs -eq 4 -and -not $script:mountProcess) 'repeated failure never starts an automatic restart loop'
		[void](Send-GridKey F2)
		$grid.AccessEditor.SelectedItem = 'read-only'
		[void](Send-GridKey Enter)
		$script:testState              = [pscustomobject]@{ Status = 'Verified'; Folders = (Read-UiConfig).Folders; Message = 'Verified' }
		$script:mountProcess.HasExited = $true
		Update-UiSyncState
		Assert-Ui ($script:testWrites -eq 6 -and $script:testSyncs -eq 5 -and -not $script:testRecoveryRestart -and (Test-UiCanLaunch)) 'successful permission reversal after failure without carrying forward restart consent'
		$external = Read-UiConfig
		$external.Folders[$row].Access = 'read-write'
		& $script:testRealSave $external $script:configPath
		Update-UiSyncState
		Assert-Ui ($grid.Rows[$row].Cells['Requested'].Value -eq 'read-write' -and $grid.Rows[$row].Cells['Effective'].Value -eq 'read-only' -and -not (Test-UiCanLaunch)) 'external settings changes refresh the grid and pause launches'
		Assert-Ui ($script:folderRecovery.Visible -and $script:folderRecovery.AccessibleName -ceq 'Verify changes' -and $script:testSyncs -eq 5) 'unverified external changes require operator review before restarting'
		$script:tabs.SelectTab('Inbox')
		[Windows.Forms.Application]::DoEvents()
		$copy = $script:form.Controls.Find('CopyYesterday', $true)[0]
		Assert-Ui ($copy.AccessibleName -eq "Copy yesterday's path") 'meaningful accessible copy name'
		$copy.PerformClick()
		Assert-Ui ($script:testClipboard -eq (Get-InboxAgentPath (Get-Date).AddDays(-1)) -and
			$script:statusRow.ActionText -ceq 'Copied the inbox path') 'yesterday button copies the path without echoing it in the footer'
		$inboxDay  = Get-InboxWindowsPath (Get-Date)
		$dropPanel = $script:form.Controls.Find('PasteIntoInbox', $true)[0].Parent
		$dropGroup = $dropPanel.Parent
		Assert-Ui ($dropGroup.Text -ceq 'Files and screenshots' -and $dropGroup.Visible -and $dropGroup.AllowDrop -and $dropPanel.AllowDrop) 'the selected Inbox page exposes its drop area'
		$dragSource = Join-Path $fixture 'photo.bin'
		$dragCopy   = Join-Path $inboxDay 'photo.bin'
		$filesToClean.Add($dragSource)
		$filesToClean.Add($dragCopy)
		[IO.File]::WriteAllBytes($dragSource, [byte[]]@(0, 128, 255, 42, 10))
		$beforeDrop = (Get-FileHash -LiteralPath $dragSource).Hash
		$fileData   = [Windows.Forms.DataObject]::new()
		$fileData.SetData([Windows.Forms.DataFormats]::FileDrop, $false, [string[]]@($dragSource))
		$drag = [Windows.Forms.DragEventArgs]::new($fileData, 1, 0, 0, 'Copy', 'None')
		Send-InboxEvent $dropPanel 'OnDragEnter' $drag
		Assert-Ui ($drag.Effect -eq 'Copy' -and -not [IO.File]::Exists($dragCopy)) 'main Inbox accepts the drag and waits for the drop'
		Send-InboxEvent $dropPanel 'OnDragDrop' $drag
		Assert-Ui ((Get-FileHash -LiteralPath $dragCopy).Hash -ceq $beforeDrop -and (Get-FileHash -LiteralPath $dragSource).Hash -ceq $beforeDrop -and
			$script:statusRow.ActionText -ceq 'Copied one item to the inbox') 'dropping on the main Inbox copies the bytes to today, preserves the source and confirms success'
		Set-UiDropResult @('one', 'two')
		Assert-Ui ($script:statusRow.ActionText -ceq 'Copied 2 items to the inbox') 'a multi-item drop reports the count'
		Set-UiDropResult @()
		Assert-Ui ($script:statusRow.ActionText -ceq 'No files or image were available to copy.') 'empty drops do not report success'
		$inputFile = Join-Path $fixture 'drawing.txt'
		$filesToClean.Add($inputFile)
		[IO.File]::WriteAllText($inputFile, 'first copy')
		$firstCopy = Copy-DumpItem $inputFile
		$filesToClean.Add($firstCopy)
		[IO.File]::WriteAllText($inputFile, 'second copy')
		$nextCopy = Copy-DumpItem $inputFile
		$filesToClean.Add($nextCopy)
		Assert-Ui ($firstCopy -ne $nextCopy -and [IO.File]::ReadAllText($firstCopy) -eq 'first copy' -and [IO.File]::ReadAllText($nextCopy) -eq 'second copy') 'inbox copies preserve duplicate filenames'
		$script:testResourceUpdates      = 0
		$script:testConfirm              = $false
		$defaultProcessors               = $script:testHostProcessors
		$script:processors.SelectedIndex = $defaultProcessors
		$script:memory.SelectedIndex     = $script:memory.FindStringExact('6 GiB')
		Assert-Ui ($script:processors.Text -ceq [string]$defaultProcessors -and $script:memory.Text -ceq '6 GiB') 'the calculated defaults can also be chosen as explicit limits'
		Assert-Ui ($script:testResourceUpdates -eq 0 -and $script:testWrites -eq 6 -and -not $script:wslShutdownJob) 'changing selections alone never saves limits or starts a shutdown'
		Apply-UiLimits
		$saved = Read-UiConfig
		Assert-Ui ($script:testResourceUpdates -eq 0 -and $script:testWrites -eq 6 -and $saved.Processors -eq 0 -and $saved.Memory -ceq '') 'cancelling preserves both inherited limits and skips shutdown'
		$script:testConfirm            = $true
		$script:testShutdownStartFails = $false
		Apply-UiLimits
		$saved = Read-UiConfig
		Assert-Ui ($script:memory.Items[0] -ceq 'Default (6 GiB)' -and $saved.Processors -eq $defaultProcessors -and $saved.Memory -ceq '6GB') 'explicit limits equal to the displayed CPU and memory defaults are still saved as overrides'
		$pending = $script:wslShutdownJob.Process
		Update-UiWslShutdown
		Apply-UiLimits
		Assert-Ui ($script:wslShutdownJob.Process -eq $pending -and -not $script:shutdown.Enabled -and $script:testResourceUpdates -eq 1 -and -not $pending.Disposed) 'pending shutdown returns immediately and prevents a duplicate apply'
		$pending.ExitCode  = 7
		$pending.HasExited = $true
		Update-UiWslShutdown
		Assert-Ui ($pending.Disposed -and -not $pending.Killed -and $script:shutdown.Enabled -and $script:statusRow.ActionText -like '*exit 7*') 'shutdown failure is reported and releases its handle'
		$script:processors.SelectedIndex = 0
		$script:memory.SelectedIndex     = 0
		Apply-UiLimits
		$saved = Read-UiConfig
		Assert-Ui ($saved.Processors -eq 0 -and $saved.Memory -ceq '') 'selecting Default removes both overrides'
		$pending                     = $script:wslShutdownJob.Process
		$script:wslShutdownJob.Clock = @{ Elapsed = [TimeSpan]::FromSeconds(61) }
		Update-UiWslShutdown
		Assert-Ui ($pending.Killed -and $pending.Disposed -and $script:shutdown.Enabled -and $script:statusRow.ActionText -like '*did not confirm shutdown*') 'timed-out Windows client is cleaned up and permits an explicit retry'
		$script:processors.SelectedIndex = 1
		$script:memory.SelectedIndex     = 2
		Apply-UiLimits
		$saved = Read-UiConfig
		Assert-Ui ($saved.Processors -eq 1 -and $saved.Memory -ceq '2560MB') 'the first CPU and the first half-GiB step save exact WSL limits'
		$pending           = $script:wslShutdownJob.Process
		$pending.HasExited = $true
		Update-UiWslShutdown
		Assert-Ui ($pending.Disposed -and $script:statusRow.ActionText -like 'WSL shut down.*') 'successful shutdown status'
		$script:processors.SelectedIndex = 0
		$script:testShutdownStartFails   = $true
		$failed                          = $false

		try {
			Apply-UiLimits
		} catch {
			$failed = $_.Exception.Message -like 'Limits were saved. Could not start WSL shutdown.*'
		}
		Assert-Ui ($failed -and -not $script:wslShutdownJob -and $script:shutdown.Enabled) 'failure to start preserves the saved limits and permits retry'
		Assert-Ui ((Read-UiConfig).Processors -eq 0 -and (Read-UiConfig).Memory -ceq '2560MB') 'CPU and memory can be reset independently'
		$script:testShutdownStartFails   = $false
		$script:processors.SelectedIndex = $defaultProcessors
		$script:memory.SelectedIndex     = $script:memory.Items.Count - 1
		Apply-UiLimits
		Assert-Ui ((Read-UiConfig).Memory -ceq '12GB') 'the last memory choice saves the host limit'
		$pending = $script:wslShutdownJob.Process
		Close-UiWslShutdownJob
		Assert-Ui ($pending.Disposed -and -not $pending.Killed -and -not $script:wslShutdownJob) 'exiting the launcher lets the confirmed shutdown finish independently'
		Update-UiAvailability
		$script:config.Folders = @()
		Sync-UiFolderRows
		Assert-Ui ($grid.Rows.Count -eq 0) 'refresh to empty'
		# Reopen the real form with an outstanding approval after its original worker exited.
		$script:config             = Read-UiConfig
		$script:testExternalWorker = $true
		Start-UiSync
		New-UiTray -Hidden

		try {
			$script:form.Dispose()
			$handle = $script:tray.Icon.Handle
			Assert-Ui ( $null -ne $handle -and $handle -ne [IntPtr]::Zero ) 'the tray retains a valid native icon after the main form closes'
			$script:tray.Visible = $false
		} finally {
			$script:tray.ContextMenuStrip.Dispose()
			$script:tray.Dispose()
			$script:tray = $null
		}
		$script:testExternalWorker = $false
		$script:mountBusy          = $false
		# Reopen the same profile on a smaller fixture host.
		$script:testHostMemoryBytes = 3GB
		$script:testHostProcessors  = 2
		New-AgentsMainForm
		Assert-Ui ($script:processors.Text -ceq "$defaultProcessors (saved)" -and $script:memory.Text -ceq '12GB (saved)') 'reopening on a smaller host retains the explicit saved choices'
		Update-UiSyncState
		Assert-Ui ($script:mountBusy -and $script:testSyncs -eq 6) 'reopening the app resumes a confirmed queued request'
		$script:testState              = [pscustomobject]@{ Status = 'Verified'; Folders = (Read-UiConfig).Folders; Message = 'Verified' }
		$script:mountProcess.HasExited = $true
		Update-UiSyncState
		$script:testExternalWorker = $true
		Start-UiSync
		$external = Read-UiConfig
		$external.Folders[$row].Access = 'read-only'
		& $script:testRealSave $external $script:configPath
		$script:testExternalWorker = $false
		Update-UiSyncState
		Assert-Ui ($script:testSyncs -eq 6 -and -not $script:mountBusy -and -not $script:mountChangeQueued -and -not (Test-UiCanLaunch)) 'queued approval never starts a worker for a different external policy'
		$script:tabs.SelectTab('Folder access')
		$script:testConfirm = $false
		$baselineCount      = @((Read-UiConfig).Folders).Count
		$writes             = $script:testWrites
		$syncs              = $script:testSyncs
		$first              = Join-Path $fixture 'Batch One'
		$second             = Join-Path $fixture 'Batch Two'
		$beforeBatchHash    = Get-AgentsPolicyHash (Read-UiConfig)
		Add-UiFolder @($first, $second)
		$firstBatch = (Read-UiConfig).Folders
		Assert-Ui ($firstBatch.Count -eq $baselineCount + 2 -and $script:testWrites -eq $writes + 1 -and $script:testSyncs -eq $syncs + 1) 'one multi-selection saves and starts one check'
		Assert-Ui (-not (Get-AgentsFolderEditOrder $script:configPath (Get-AgentsPolicyHash (Read-UiConfig)) $beforeBatchHash)) 'one picker submission from the verified baseline can apply together'
		Assert-Ui ($script:mountBusy -and $script:addFolder.Enabled) 'Add folder remains available during verification'
		Add-UiFolder (Join-Path $fixture 'Batch Three')
		$grid             = $script:folders
		$grid.CurrentCell = $grid.Rows[$baselineCount].Cells['Windows']
		Assert-Ui (Send-GridKey Delete) 'Delete removes a single selected folder without a prompt'
		$latest = Read-UiConfig
		Assert-Ui ($latest.Folders.Count -eq $baselineCount + 2 -and $latest.Folders.Windows -notcontains $first -and
			$latest.Folders.Windows -contains $second -and $script:testSyncs -eq $syncs + 1 -and $script:mountChangeQueued) 'edits during a check retain the latest batch without overlapping workers'
		$script:testState              = [pscustomobject]@{ Status = 'Verified'; Folders = $firstBatch; Message = 'Checked' }
		$script:mountProcess.HasExited = $true
		Update-UiSyncState
		Assert-Ui ($script:testSyncs -eq $syncs + 2 -and -not $script:mountChangeQueued) 'latest folder batch starts exactly one follow-up check'
		$script:testState              = [pscustomobject]@{ Status = 'Verified'; Folders = $latest.Folders; Message = 'Checked' }
		$script:mountProcess.HasExited = $true
		Update-UiSyncState
		Assert-Ui (-not $script:mountBusy -and (Test-UiCanLaunch)) 'the latest batch becomes verified'
		& {
			$before = Read-UiConfig
			$a = @($before.Folders | Where-Object Windows -eq $second)[0]
			$b = @($before.Folders | Where-Object Windows -eq (Join-Path $fixture 'Batch Three'))[0]
			$starts = $script:testSyncs
			Add-UiFolder (Join-Path $fixture 'Older addition')
			$addition = (Read-UiConfig).Folders[-1].Mount
			Set-UiFolderAccess $a.Mount 'read-write' $a.Windows
			$oldHash = Get-AgentsPolicyHash (Read-UiConfig)
			Set-UiFolderAccess $b.Mount 'read-write' $b.Windows
			Remove-UiFolder $a.Mount $a.Windows
			Add-UiFolder $a.Windows
			Set-UiFolderAccess $a.Mount 'read-write' $a.Windows

			$current = Read-UiConfig
			$hash    = Get-AgentsPolicyHash $current
			$wanted  = @($a.Mount, $b.Mount, $addition) -join '|'
			Clear-AgentsFolderEditOrder $script:configPath $oldHash
			Assert-Ui ($script:testSyncs -eq $starts + 1 -and $script:folders.Enabled -and
				((Get-AgentsFolderEditOrder $script:configPath $hash) -join '|') -ceq $wanted -and
				(Test-AgentsQueuedPolicy $script:queuedPolicyPath $hash)) 'edits and re-adding the same mount move it to the front once, alongside the exact approved request'

			$script:testState = [pscustomobject]@{ Status = 'Verified'; Folders = $before.Folders; Message = 'Checked' }
			$script:mountProcess.HasExited = $true
			Update-UiSyncState
			Assert-Ui ($script:testSyncs -eq $starts + 2 -and -not [IO.File]::Exists($script:queuedPolicyPath) -and
				((Get-AgentsFolderEditOrder $script:configPath $hash) -join '|') -ceq $wanted) 'starting the latest request preserves the on-disk order for its worker'

			$script:testState = [pscustomobject]@{ Status = 'Verified'; Folders = @($current.Folders | Where-Object Mount -cne $addition); Message = 'Checked' }
			[void](Set-AgentsQueuedPolicy $script:configPath $hash)
			$script:mountProcess.HasExited = $true
			Update-UiSyncState
			Update-UiSyncState
			Assert-Ui ($script:testSyncs -eq $starts + 3 -and $script:mountBusy -and -not (Test-UiCanLaunch)) 'a partially verified edit schedules remaining work exactly once'

			$script:testState = [pscustomobject]@{ Status = 'Verified'; Folders = $current.Folders; Message = 'Checked' }
			$script:mountProcess.HasExited = $true
			Update-UiSyncState
			Assert-Ui ((Test-UiCanLaunch) -and -not (Get-AgentsFolderEditOrder $script:configPath $hash)) 'completed folder edits leave no outstanding priority'
		}
		& {
			# Model the verified host receipt while exercising the real queue,
			# named Explorer reservation, UI timer and worker-start handler.
			$before = Read-UiConfig
			$baseline = Get-AgentsPolicyHash $before
			function Get-AgentsConfigPath { return $script:configPath }
			function Test-AgentsLaunchPolicy ($Data) { return (Get-AgentsPolicyHash $Data) -ceq $baseline }
			function Get-AgentsOwner { [pscustomobject]@{ Id = 'fixture' } }
			$last = Join-Path $fixture 'last-verified.psd1'
			& $script:testRealSave $before $last
			$filesToClean.Add($last)
			$starts = $script:testSyncs
			$priority = New-AgentsExplorerPriority
			try {
				Add-UiFolder (Join-Path $fixture 'Background')
				Update-UiSyncState
				Update-UiSyncState
				Assert-Ui ($script:testSyncs -eq $starts -and $script:waitingForExplorer -and -not $script:mountProcess -and
					(Test-AgentsQueuedPolicy $script:queuedPolicyPath (Get-AgentsPolicyHash (Read-UiConfig)))) 'an Explorer reservation holds a pending background addition across repeated timer ticks'
			} finally { $priority.Dispose() }
			Update-UiSyncState
			Update-UiSyncState
			Assert-Ui ($script:testSyncs -eq $starts + 1 -and $script:mountProcess -and -not $script:waitingForExplorer -and
				-not [IO.File]::Exists($script:queuedPolicyPath)) 'releasing the Explorer reservation resumes and consumes the pending addition exactly once'
			$script:testState = [pscustomobject]@{ Status = 'Verified'; Folders = (Read-UiConfig).Folders; Message = 'Checked' }
			$script:mountProcess.HasExited = $true
			Update-UiSyncState
		}
		$script:testConfirm = $true
		Apply-UiLimits
		$saved = Read-UiConfig
		Assert-Ui ($saved.Processors -eq $defaultProcessors -and $saved.Memory -ceq '12GB') 'applying an existing profile preserves its out-of-range choices'
		Close-UiWslShutdownJob
		$script:processors.SelectedIndex = 0
		$script:memory.SelectedIndex     = 1
		$script:testConfirm              = $false
		Apply-UiLimits
		Assert-Ui ($script:processors.Items.Contains("$defaultProcessors (saved)") -and $script:memory.Items.Contains('12GB (saved)')) 'cancelling replacement keeps the saved limits available'
		$script:testConfirm = $true
		Apply-UiLimits
		$saved = Read-UiConfig
		Assert-Ui ($saved.Processors -eq 0 -and $saved.Memory -ceq '2GB' -and -not $script:processors.Items.Contains("$defaultProcessors (saved)") -and -not $script:memory.Items.Contains('12GB (saved)')) 'applying replacement limits removes the obsolete choices'
		Close-UiWslShutdownJob
		$validMemory   = $script:memory
		$script:memory = New-UiMemoryLimitEditor $script:testHostMemoryBytes '6G8'

		try {
			$writes   = $script:testWrites
			$rejected = $false

			try {
				Apply-UiLimits
			} catch {
				$rejected = $_.Exception.Message -like '*saved memory limit is invalid*'
			}
			Assert-Ui ($rejected -and $script:testWrites -eq $writes -and -not $script:wslShutdownJob) 'an invalid legacy memory value can be opened safely and must be replaced before saving'
		} finally {
			$script:memory.Dispose()
			$script:memory = $validMemory
		}
		$exitBox = $script:tabs.Controls.Find('StopAgentsOnExit', $true)[0]
		Assert-Ui (-not $exitBox.Checked -and $exitBox.TabStop -and $exitBox.AccessibleDescription -like '*tray*SSH*Closing the window*') 'stop on exit starts unchecked for legacy profiles and explains the tray action'

		foreach ( $invalid in $null, 'false', 'true', 1 ) {
			Assert-Ui (-not (Test-AgentsStopOnExit @{ StopAgentsOnExit = $invalid })) 'malformed preferences cannot authorize stopping agents'
		}
		$click = [Windows.Forms.CheckBox].GetMethod('OnClick', [Reflection.BindingFlags]'NonPublic,Instance')
		$syncs = $script:testSyncs
		$hash  = Get-AgentsPolicyHash (Read-UiConfig)

		foreach ( $enabled in $true, $false ) {
			[void]$click.Invoke($exitBox, @([EventArgs]::Empty))
			$saved = Read-UiConfig
			Assert-Ui ($exitBox.Checked -eq $enabled -and (Test-AgentsStopOnExit $saved) -eq $enabled -and
				(Test-AgentsStopOnExit $script:config) -eq $enabled) 'the tray exit preference persists in both directions'
			Assert-Ui ($syncs -eq $script:testSyncs -and (Get-AgentsPolicyHash $saved) -ceq $hash -and -not $script:wslShutdownJob) 'changing the preference leaves running sessions and folder grants alone'
		}
		Write-Output 'PASS Windows Forms: IDE and CLI layout, app icons, keyboard focus, Home and tray protection gates, geometry, automatic themes, folder access, inbox, exit preference and software updates.'
	} finally {
		if ( Get-Variable form -Scope Script -ErrorAction SilentlyContinue ) {
			$script:form.Dispose()
		}

		foreach ( $font in $fontsToDispose ) {
			$font.Dispose()
		}

		foreach ( $created in $filesToClean ) {
			[IO.File]::Delete($created)
		}

		if ( $inboxDay -and [IO.Directory]::Exists($inboxDay) ) {
			[IO.Directory]::Delete($inboxDay, $false)
			[IO.Directory]::Delete([IO.Path]::GetDirectoryName($inboxDay), $false)
		}
		$file = $script:configPath

		if ( [IO.File]::Exists($file) ) {
			[IO.File]::Delete($file)
		}
		$queued = Join-Path $fixture 'queued-folder-policy.sha256'

		if ( [IO.File]::Exists($queued) ) {
			[IO.File]::Delete($queued)
		}
		[IO.Directory]::Delete($fixture, $false)
	}
}

function Send-InboxEvent($Target, [string]$Event, $Argument) {

	$method = $Target.GetType().GetMethod($Event, [Reflection.BindingFlags]'Instance,NonPublic')
	[void]$method.Invoke($Target, [object[]]@($Argument))
}

# Exercise the rendered layout, including future labels and footer buttons.
function Assert-UiDialogLayout {
	param( $Dialog, $Viewport, [int] $Dpi, $Headings = @() )

	$name   = "$($Dialog.Name) at $Dpi DPI"
	$area   = [Windows.Forms.Screen]::GetWorkingArea( $Dialog )
	$client = $Dialog.RectangleToScreen( $Dialog.ClientRectangle )
	$footer = $Dialog.CancelButton.Parent
	$body   = $Viewport.RectangleToScreen( $Viewport.ClientRectangle )

	Assert-Ui ( $Dialog.MonitorDpi -eq $Dpi -and $area.Contains( $Dialog.Bounds ) ) "$name fits the working area"
	Assert-Ui ( $body.Height -gt 0 -and -not $Viewport.HorizontalScroll.Visible ) "$name wraps the body without horizontal scrolling"

	$previous = $null

	foreach ( $button in $footer.Controls | Where-Object { $_.Visible -and $_ -is [Windows.Forms.Button] } | Sort-Object Left ) {
		$bounds = $footer.RectangleToScreen( $button.Bounds )
		Assert-Ui ( $client.Contains( $bounds ) -and $footer.ClientRectangle.Contains( $button.Bounds ) -and
			$bounds.Top -ge $body.Bottom ) "$name keeps $($button.Name) visible below the scrolling body"

		if ( $previous ) {
			Assert-Ui ( $button.Left -gt $previous.Right -and $button.Top -eq $previous.Top ) "$name aligns and separates footer actions"
		}
		$previous = $button
	}

	# For a single-column section, compare the rendered gaps on either side
	# of the heading. Font metrics can differ between displays and themes.
	foreach ( $heading in $Headings ) {
		$table = $heading.Parent
		$row   = $table.GetRow( $heading )
		$ratio = $heading.Font.SizeInPoints / $Dialog.Font.SizeInPoints
		Assert-Ui ( $heading.Font.Bold -and [Math]::Abs( $ratio - 1.10 ) -lt 0.01 ) "$name preserves the relative size of $($heading.Text)"

		if ( $row -eq 0 ) { continue }
		Assert-Ui ( [Math]::Abs( $heading.Margin.Top - 24 * $Dpi / 96.0 ) -le 1 ) "$name scales the space above $($heading.Text)"
		# Collapsed instruction editors leave empty rows in the layout.
		for ( $index = $row - 1; $index -ge 0; --$index ) {
			$before = $table.GetControlFromPosition( 0, $index )
			if ( $before -and $before.Visible ) { break }
		}
		$after = $table.GetControlFromPosition( 0, $row + 1 )
		Assert-Ui ( $before -and $before.Visible -and $after -and $after.Visible ) "$name has visible fields around $($heading.Text)"
		$gap = $heading.Top - $before.Bottom
		Assert-Ui ( $gap -ge $Dialog.Font.Height -and $gap -gt ( $after.Top - $heading.Bottom ) ) "$name groups $($heading.Text) with its own fields"
	}

	$pending = [Collections.Generic.Stack[Windows.Forms.Control]]::new()
	$pending.Push( $Viewport )

	while ( $pending.Count ) {
		$parent = $pending.Pop()

		foreach ( $child in $parent.Controls ) {
			if ( -not $child.Visible ) { continue }
			if ( $child.HasChildren ) { $pending.Push( $child ) }
			if ( $child -isnot [Windows.Forms.Label] -or -not $child.Text ) { continue }

			$space = [Drawing.Size]::new( $child.ClientSize.Width - $child.Padding.Horizontal, 0 )
			$flags = [Windows.Forms.TextFormatFlags]::WordBreak

			if ( -not $child.UseMnemonic ) { $flags = $flags -bor [Windows.Forms.TextFormatFlags]::NoPrefix }
			$text = [Windows.Forms.TextRenderer]::MeasureText( $child.Text, $child.Font, $space, $flags )
			Assert-Ui ( $space.Width -gt 0 -and $text.Height + $child.Padding.Vertical -le $child.ClientSize.Height ) "$name shows the complete label in $($parent.Name) row $($child.Top)"
		}
	}
}

function Assert-UiDarkColors([Drawing.Color]$Background, [Drawing.Color]$Foreground, [string]$Name) {

	function Get-Luminance([Drawing.Color]$Color) {

		$linear = @(foreach ( $channel in @($Color.R, $Color.G, $Color.B) ) {
			$s = $channel / 255.0

			if ( $s -le 0.04045 ) {
				$s / 12.92
			} else {
				[Math]::Pow(($s + 0.055) / 1.055, 2.4)
			}
		})

		return 0.2126*$linear[0] + 0.7152*$linear[1] + 0.0722*$linear[2]
	}
	$dark     = Get-Luminance $Background
	$contrast = ((Get-Luminance $Foreground) + 0.05) / ($dark + 0.05)
	Assert-Ui ($dark -lt 0.2 -and $contrast -ge 4.5) "$Name uses a dark surface with readable foreground text"
}

function Test-HomeIconSpacing {

	$window               = [AgentsWSL.MonitorAwareForm]::new()
	$window.ShowInTaskbar = $false
	$window.Opacity       = 0
	$window.Font          = $script:uiFont
	$window.Size          = [Drawing.Size]::new(380, 180)

	try {
		$reference                   = New-UiButton 'Grok Build' 'SpacingReference'
		$reference.TextImageRelation = 'ImageBeforeText'
		$launch                      = [AgentsWSL.HomeAppButton]::new()
		$launch.Text                 = $reference.Text
		$indicator                   = $launch.GetType().GetProperty('IndicatorBounds', [Reflection.BindingFlags]'Instance,NonPublic')
		$tile                        = [AgentsWSL.HomeActionTile]::new($launch, $null, $null, '')
		$tile.AutoSize               = $false
		$tile.Bounds                 = [Drawing.Rectangle]::new(4, 50, 270, 40)
		$window.Controls.AddRange(@($reference, $tile))
		$window.Show()

		foreach ( $dark in $false, $true ) {
			[AgentsWSL.AppTheme]::Apply($window, $dark)

			foreach ( $dpi in 96, 120, 144, 192, 96 ) {
				[AgentsTestMonitor]::Change($window.Handle, $dpi, $window.Left, $window.Top, 380, 180)
				Set-UiAboutIcon $reference 'GitHub.png' $dpi $reference.ForeColor
				$aboutGap = [AgentsTestMonitor]::MeasureIconTextGap($reference)

				# Check the full circle. A rotating arc need not touch every edge in a given frame.
				$launch.IsLaunching = $true
				$ring = $indicator.GetValue($launch, $null)
				Assert-Ui ($ring.Width -gt 0 -and $ring.Top -gt 0 -and $ring.Top -eq $launch.ClientSize.Width - $ring.Right -and
					[Math]::Abs($ring.Top - ($launch.ClientSize.Height - $ring.Bottom)) -le 1) "Home spinner has equal top and end padding at $dpi DPI, dark=$dark"
				$launch.IsLaunching = $false

				# The fallback glyph fills its slot. Installed icons can include transparent margins.
				$labelStart = $null

				foreach ( $icon in '', (Join-Path $PSScriptRoot '..\AgentsWSL.exe') ) {
					$launch.Configure('IDE', $icon)
					$launch.Enabled = $true
					$enabled        = [AgentsTestMonitor]::MeasureHomeInk($launch)
					$launch.Enabled = $false
					$disabled       = [AgentsTestMonitor]::MeasureHomeInk($launch)

					foreach ( $ink in $enabled, $disabled ) {
						if ( $icon ) {
							Assert-Ui ($ink[0] -lt $ink[1] -and [Math]::Abs($ink[1] - $labelStart) -le 2) 'Installed artwork uses the same label position as the fallback'
						} else {
							Assert-Ui ([Math]::Abs($ink[1] - $ink[0] - 1 - $aboutGap) -le 3) "Home and About rendered spacing at $dpi DPI, dark=$dark"
							$labelStart = $ink[1]
						}
					}

					Assert-Ui ([Math]::Abs($enabled[0] - $disabled[0]) -le 2 -and [Math]::Abs($enabled[1] - $disabled[1]) -le 2) 'Home reserves the same leading slot for available and missing apps'
				}
			}
		}
	} finally {
		if ( $reference -and $reference.Image ) {
			$reference.Image.Dispose()
		}
		$window.Dispose()
	}
}

function Invoke-UiTabPaintChecks {

	if ( [Windows.Forms.SystemInformation]::HighContrast ) { return }

	$tabs         = $script:tabs
	$previousTab  = $tabs.SelectedTab
	$previousMode = $script:uiThemeMode
	$activeFace   = [Drawing.Color]::FromArgb(56, 56, 56)
	$inactiveFace = [Drawing.Color]::FromArgb(38, 38, 38)
	$hoverFace    = [Drawing.Color]::FromArgb(48, 48, 48)
	$accent       = [AgentsWSL.AppTheme]::Accent.ToArgb()

	try {
		Set-UiTheme -Mode Dark

		foreach ( $page in $tabs.TabPages ) {
			$tabs.SelectedTab = $page
			[Windows.Forms.Application]::DoEvents()
			$header = [Drawing.Rectangle]::new(0, 0, $tabs.ClientSize.Width, $tabs.DisplayRectangle.Top)
			$bitmap = [Drawing.Bitmap]::new($header.Width, $header.Height, [Drawing.Imaging.PixelFormat]::Format24bppRgb)

			try {
				$tabs.DrawToBitmap($bitmap, $header)
				Assert-Ui ($bitmap.GetPixel(0, 0).ToArgb() -eq [Drawing.Color]::FromArgb(24, 24, 24).ToArgb()) 'dark tabs paint the strip outside the buttons'

				for ( $i = 0; $i -lt $tabs.TabCount; $i++ ) {
					$rect = $tabs.GetTabRect($i)
					Assert-Ui ($header.Contains($rect)) "the entire $($tabs.TabPages[$i].Text) tab header fits"
					$selected = $i -eq $tabs.SelectedIndex
					$centerX  = $rect.Left + [int]($rect.Width/2)
					$centerY  = $rect.Top + [int]($rect.Height/2)
					# The margin is outside the centered label. Scan the center band
					# separately to measure the actual text ink and avoid the underline.
					$face     = $bitmap.GetPixel(($rect.Left + [int]($tabs.Padding.X/2)), $centerY)
					$expected = if ( $selected ) { @($activeFace) } else { @($inactiveFace, $hoverFace) }
					Assert-Ui (@($expected | Where-Object { $_.ToArgb() -eq $face.ToArgb() }).Count -gt 0) "the $($tabs.TabPages[$i].Text) tab paints its selected or inactive face"
					$ink = $face

					for ( $y = $centerY - [int]($rect.Height/5); $y -le $centerY + [int]($rect.Height/5); $y++ ) {
						for ( $x = $rect.Left + $tabs.Padding.X; $x -lt $rect.Right - $tabs.Padding.X; $x++ ) {
							$pixel = $bitmap.GetPixel($x, $y)

							if ( $pixel.G -gt $ink.G ) {
								$ink = $pixel
							}
						}
					}
					Assert-UiDarkColors $face $ink "painted $($tabs.TabPages[$i].Text) tab label"
					$longest = 0

					for ( $y = $rect.Top + [int]($rect.Height*0.7); $y -lt $rect.Bottom; $y++ ) {
						$width = 0

						for ( $x = $rect.Left; $x -lt $rect.Right; $x++ ) {
							if ( $bitmap.GetPixel($x, $y).ToArgb() -eq $accent ) {
								$width++
							}
						}

						if ( $width ) {
							Assert-Ui ($bitmap.GetPixel($centerX, $y).ToArgb() -eq $accent) 'the tab underline is centered'
							$longest = [Math]::Max($longest, $width)
						}
					}

					if ( $selected ) {
						Assert-Ui ($longest -ge 8 -and $longest -lt $rect.Width) "selecting $($page.Text) paints a distinct underline"
					} else {
						Assert-Ui ($longest -eq 0) 'inactive tab has no selection underline'
					}
				}
			} finally {
				$bitmap.Dispose()
			}
		}
	} finally {
		$tabs.SelectedTab = $previousTab
		Set-UiTheme -Mode $previousMode
		[Windows.Forms.Application]::DoEvents()
	}
}

function Invoke-UiThemeChecks {

	# Simulate the Windows preference returned to the ordinary UI timer.
	# This leaves the actual Windows light/dark and accessibility settings alone.
	$originalMode  = $script:uiThemeMode
	foreach ( $field in $script:inboxBox, $script:softwareNote ) {
		Assert-Ui ( $field.Parent -is [AgentsWSL.TextEditorFrame] -and $field.BorderStyle -eq 'None' ) 'Inbox and Software share the focus outline'
	}
	$inputText     = $script:inboxBox.Text
	$softwareCount = $script:softwareList.Items.Count
	$tab           = $script:tabs.SelectedTab
	$grid          = $script:folders
	$currentRow    = $grid.CurrentRow.Index
	$scroll        = $grid.FirstDisplayedScrollingRowIndex
	$mount         = $grid.Rows[$currentRow].Cells['Mount'].Value

	function Get-UiThemeMode { return $script:testThemePreference }

	try {
		Set-UiTheme -Mode Light
		$lightForm  = $script:form.BackColor
		$lightInput = $script:inboxBox.BackColor
		$grid.BeginAccessEdit($currentRow)
		$grid.AccessEditor.SelectedItem = 'read-write'

		foreach ( $mode in @('Dark', 'HighContrast', 'Dark', 'Light', 'Light') ) {
			$script:testThemePreference = $mode
			Update-UiTheme
			[Windows.Forms.Application]::DoEvents()
			Assert-Ui ($script:uiThemeMode -ceq $mode) "the theme follows the $mode preference at runtime"
			Assert-Ui ( $grid.BorderStyle -eq $script:softwareList.BorderStyle -and
				$grid.CellBorderStyle -eq 'None' -and -not $script:softwareList.GridLines -and
				$grid.Columns['Windows'].DefaultCellStyle.Padding.Left -gt 0 ) "folder and software tables use the same frame and unruled rows in $mode"

			if ( $mode -eq 'Dark' -and -not [Windows.Forms.SystemInformation]::HighContrast ) {
				Assert-UiDarkColors $script:form.BackColor $script:form.ForeColor 'main form'
				Assert-UiDarkColors $script:inboxBox.BackColor $script:inboxBox.ForeColor 'inbox path'
				Assert-UiDarkColors $script:processors.BackColor $script:processors.ForeColor 'virtual CPU editor'
				Assert-UiDarkColors $script:memory.BackColor $script:memory.ForeColor 'memory editor'
				Assert-UiDarkColors $script:softwareList.BackColor $script:softwareList.ForeColor 'software list'
				$rowStyle = $grid.Rows[$currentRow].Cells['Windows'].InheritedStyle
				Assert-Ui ( $rowStyle.BackColor.ToArgb() -eq $script:softwareList.BackColor.ToArgb() -and
					$grid.BackgroundColor.ToArgb() -eq $rowStyle.BackColor.ToArgb() ) 'folder rows and empty space share the Software list surface'
				Assert-UiDarkColors $rowStyle.BackColor $rowStyle.ForeColor 'folder row'
				Assert-UiDarkColors $rowStyle.SelectionBackColor $rowStyle.SelectionForeColor 'selected folder'
				Assert-UiDarkColors $grid.AccessEditor.BackColor $grid.AccessEditor.ForeColor 'active access editor'
			} elseif ( $mode -eq 'HighContrast' ) {
				Assert-Ui ($grid.EnableHeadersVisualStyles -and $grid.DefaultCellStyle.SelectionBackColor.ToArgb() -eq [Drawing.SystemColors]::Highlight.ToArgb() -and $grid.DefaultCellStyle.SelectionForeColor.ToArgb() -eq [Drawing.SystemColors]::HighlightText.ToArgb()) 'contrast mode uses the Windows selection colors'
			} elseif ( $mode -eq 'Light' ) {
				Assert-Ui ($script:form.BackColor -eq $lightForm -and $script:inboxBox.BackColor -eq $lightInput -and $grid.EnableHeadersVisualStyles) 'switching back restores the original light surfaces'
			}
			Assert-Ui ($grid.EditingMount -ceq $mount -and $grid.AccessEditor.SelectedItem -ceq 'read-write' -and $grid.FirstDisplayedScrollingRowIndex -eq $scroll) "changing to $mode preserves the open editor, draft and scroll"
			Assert-Ui ($script:tabs.SelectedTab -eq $tab -and $script:inboxBox.Text -ceq $inputText -and $script:softwareList.Items.Count -eq $softwareCount) "changing to $mode preserves the selected tab, inbox path and software inventory"
		}
	} finally {
		$grid.CancelAccessEdit()
		Set-UiTheme -Mode $originalMode
	}
}

function Invoke-UiTrayInboxChecks {

	$previousItems = $script:launchItems
	$originalTab   = $script:tabs.SelectedTab
	$originalMode  = $script:uiThemeMode
	$appMode       = 'Light'
	$systemMode    = 'Dark'

	function Get-UiThemeMode { return $appMode }
	function Get-UiSystemThemeMode { return $systemMode }

	New-UiTray -Hidden

	try {
		$dark  = $script:trayIcons.Dark
		$light = $script:trayIcons.Light
		Assert-Ui ( $script:tray.Icon -eq $dark ) 'the tray starts with the Windows theme'
		Update-UiTheme
		Assert-Ui ( $script:form.Icon -eq $script:appIcons.Light -and $script:tray.Icon -eq $dark ) 'a light app can have a dark taskbar'
		$systemMode = 'Light'
		Update-UiTheme
		Assert-Ui ( $script:form.Icon -eq $script:appIcons.Light -and $script:tray.Icon -eq $light ) 'the tray follows a system-only change'
		$appMode = 'Dark'
		Update-UiTheme
		Assert-Ui ( $script:form.Icon -eq $script:appIcons.Dark -and $script:tray.Icon -eq $light ) 'a dark app can have a light taskbar'
		$systemMode = 'Unknown'
		Update-UiTheme
		Assert-Ui ( $script:tray.Icon -eq $dark ) 'an unknown taskbar color uses the white ring'

		if ( -not [Windows.Forms.SystemInformation]::HighContrast ) {
			Assert-UiDarkColors $script:tray.ContextMenuStrip.BackColor $script:tray.ContextMenuStrip.Items[0].ForeColor 'tray menu'
		}
		Set-UiTheme -Mode HighContrast
		Assert-Ui $script:tray.ContextMenuStrip.Items[0].ForeColor.IsSystemColor 'tray menu releases custom colors for contrast themes'

		$script:form.Hide()
		$openForms = [Windows.Forms.Application]::OpenForms.Count
		$mouse     = [Windows.Forms.MouseEventArgs]::new('None', 0, 0, 0, 0)
		Send-InboxEvent $script:tray 'OnMouseMove' $mouse
		[Windows.Forms.Application]::DoEvents()
		Assert-Ui (-not $script:form.Visible -and [Windows.Forms.Application]::OpenForms.Count -eq $openForms) 'tray hover leaves the settings hidden and opens no inbox window'
		$open = @($script:tray.ContextMenuStrip.Items | Where-Object Text -ceq 'Open inbox')
		Assert-Ui ($open.Count -eq 1) 'tray offers one explicit inbox command'
		$open[0].PerformClick()
		Assert-Ui ($script:form.Visible -and $script:tabs.SelectedTab.Name -ceq 'Inbox') 'Open inbox reveals the main window on its Inbox tab'
		$openForms = [Windows.Forms.Application]::OpenForms.Count
		Send-InboxEvent $script:tray 'OnMouseMove' $mouse
		$open[0].PerformClick()
		Assert-Ui ([Windows.Forms.Application]::OpenForms.Count -eq $openForms -and $script:tabs.SelectedTab.Name -ceq 'Inbox') 'repeated inbox actions reuse the same window'
	} finally {
		Set-UiTheme -Mode $originalMode
		$script:tabs.SelectedTab = $originalTab
		$script:tray.ContextMenuStrip.Dispose()
		$script:tray.Dispose()
		$script:tray        = $null
		$script:launchItems = $previousItems
	}
}

function Invoke-UiSoftwareChecks {

	# Exercise the native list, command buttons, JSON handling and polling.
	# Confirmation and process creation stay inside the fixture.
	$script:testSoftwareStarts        = 0
	$script:testSoftwareStartFailure  = $false
	$script:testSoftwareConfirmations = New-Object 'Collections.Generic.List[string]'

	function Confirm-UiAction {
		param($Message, $Title)

		$script:testSoftwareConfirmations.Add($Message)

		return $script:testConfirm
	}

	$realSoftwareProcess = (Get-Command Start-UiSoftwareProcess).ScriptBlock
	$echoLine = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('[Console]::WriteLine([Console]::ReadLine())'))
	foreach ( $line in ('YWJj' * 8192), '' ) {
		$probe = & $realSoftwareProcess "-NoProfile -NonInteractive -EncodedCommand $echoLine" -InstructionLine $line
		try {
			Assert-Ui ($probe.Process.WaitForExit(10000) -and $probe.Process.ExitCode -eq 0 -and
				$probe.Output.Result.TrimEnd() -ceq $line) 'Private worker input handles large and empty notes before EOF'
		} finally {
			if ( -not $probe.Process.HasExited ) { $probe.Process.Kill() }
			$probe.Process.Dispose()
		}
	}
	function Start-UiSoftwareProcess {
		param($Arguments, [switch]$StreamProgress, [string]$InstructionLine)

		if ( $script:testSoftwareStartFailure ) {
			throw 'Fixture launch failure.'
		}
		$script:testSoftwareStarts++
		$script:testSoftwareArgs = $Arguments
		$script:testInstructionLine = $InstructionLine
		$process                 = [pscustomobject]@{ HasExited = $false; ExitCode = 0; Disposed = $false }
		$process | Add-Member -MemberType ScriptMethod -Name Dispose -Value { $this.Disposed = $true }
		$unread = [pscustomobject]@{ IsCompleted = $false }
		$unread | Add-Member -MemberType ScriptMethod -Name GetAwaiter -Value { throw 'Tried to read an unfinished stream on the UI thread.' }

		return @{ Process = $process; Output = $unread; Error = $unread }
	}

	function Get-UpdateCheckboxBounds ($Item) {

		$Item.EnsureVisible()
		$bounds  = $Item.Bounds
		$y       = $bounds.Top + [int]($bounds.Height / 2)
		$columns = @(foreach ( $x in 0..($list.Columns[0].Width - 1) ) {
			$hit = $list.HitTest($x, $y)

			if ( $hit.Item -eq $Item -and ($hit.Location -band [Windows.Forms.ListViewHitTestLocations]::StateImage) ) {
				$x
			}
		})
		Assert-Ui ($columns.Count -gt 0) "the $($Item.Name) checkbox has a native hit target"

		return [Drawing.Rectangle]::FromLTRB($columns[0], $bounds.Top, ($columns[-1] + 1), $bounds.Bottom)
	}

	function Click-UpdateCheckbox ($Item) {

		$box = Get-UpdateCheckboxBounds $Item
		[AgentsTestMonitor]::Click($list.Handle, ($box.X + [int]($box.Width/2)), ($box.Y + [int]($box.Height/2)))
		[Windows.Forms.Application]::DoEvents()
	}

	function Assert-UpdateCheckboxPaint {

		# Compare three native hit areas on identical, unhighlighted row backgrounds.
		$mode = $script:uiThemeMode
		$list.SelectedItems.Clear()

		try {
			foreach ( $theme in 'Dark', 'Light' ) {
				Set-UiTheme -Mode $theme
				# Keep all three comparison rows in view before capturing the list.
				$list.Items[0].EnsureVisible()
				$list.Refresh()
				[Windows.Forms.Application]::DoEvents()
				$image = [Drawing.Bitmap]::new($list.Width, $list.Height)

				try {
					$g  = [Drawing.Graphics]::FromImage($image)
					$dc = $g.GetHdc()

					try {
						Assert-Ui ([AgentsTestMonitor]::PrintWindow($list.Handle, $dc, 3)) 'Windows painted the software list'
					} finally {
						$g.ReleaseHdc($dc)
						$g.Dispose()
					}
					$patterns = @(foreach ( $item in $codex, $agy, $list.Items[2] ) {
						$box    = Get-UpdateCheckboxBounds $item
						$pixels = foreach ( $y in $box.Top..($box.Bottom-1) ) {
							foreach ( $x in $box.Left..($box.Right-1) ) {
								$image.GetPixel($x, $y).ToArgb()
							}
						}
						$pixels -join ' '
					})
					Assert-Ui (@($patterns | Select-Object -Unique).Count -eq 3) "$theme visually distinguishes checked, eligible and unavailable boxes inside their mouse targets"
				} finally {
					$image.Dispose()
				}
			}
		} finally {
			Set-UiTheme -Mode $mode
		}
	}

	function Press-UpdateSpace ($Item) {

		$Item.EnsureVisible()
		[void]$list.Focus()
		$Item.Selected = $true
		$Item.Focused  = $true
		[AgentsTestMonitor]::PressKey($list.Handle, [int][Windows.Forms.Keys]::Space)
		[Windows.Forms.Application]::DoEvents()
	}

	function Invoke-RecentInstallChoice ([string]$Choice, [switch]$PublisherTrust) {

		$script:testRecentChoice = $Choice
		$script:testTrustChoice  = $PublisherTrust.IsPresent
		$script:testRecentError  = ''
		$script:testRecentPrompt = ''
		$timer                   = New-Object Windows.Forms.Timer

		try {
			$timer.Interval = 50
			$timer.Add_Tick({
				param($sender, $eventArgs)
				$dialog = $script:recentUpdateDialog

				if ( -not $dialog -or -not $dialog.Visible ) { return }

				$sender.Stop()

				try {
					$script:testRecentPrompt = $dialog.AccessibleDescription
					Assert-Ui $script:form.HasModalDialog 'setup must wait while a publisher confirmation owns the main window'
					$anyway                  = $dialog.Controls.Find('ConfirmRecentSoftware', $true)[0]
					$cancel                  = $dialog.Controls.Find('CancelRecentSoftware', $true)[0]
					Assert-Ui ($cancel.Focused -and $dialog.AcceptButton -eq $cancel -and $dialog.CancelButton -eq $cancel) 'recent-update warning defaults to Cancel'
					$action = if ( $script:testTrustChoice ) { 'Trust and install' } else { 'Install anyway' }
					Assert-Ui ($anyway.AccessibleName -ceq $action -and $anyway.TabStop) 'the confirmation action is explicit and keyboard accessible'

					if ( $script:testTrustChoice ) {
						$files = $dialog.Controls.Find('PublisherFileDetails', $true)[0]
						Assert-Ui ($files.ReadOnly -and $files.TabStop -and $files.Text.Contains('https://storage.googleapis.com/') -and $files.Text.Contains('ETag "fixture-v2"') -and $files.Text.Contains('bytes')) 'the operator can inspect and copy the exact publisher file identity'
						Assert-Ui ($dialog.AccessibleDescription.Contains('without a SHA-256 or SHA-512 checksum')) 'limited publisher integrity metadata needs clear disclosure'

						$viewport = $dialog.Controls['UpdateLayout'].Controls['UpdateViewport']

						foreach ( $dpi in @( 96, 120, 144, 192, 96, $dialog.MonitorDpi ) ) {
							[AgentsTestMonitor]::Change( $dialog.Handle, $dpi, $dialog.Left, $dialog.Top, $dialog.Width, $dialog.Height )
							[Windows.Forms.Application]::DoEvents()
							Assert-UiDialogLayout $dialog $viewport $dpi
							Assert-Ui ( $files.ClientSize.Height -ge 4 * $files.Font.Height ) "publisher details reflow at $dpi DPI"
						}
					}

					if ( $script:testRecentChoice -eq 'Install' ) {
						[AgentsTestMonitor]::ClickButton($anyway.Handle)
					} else {
						$method = $dialog.GetType().GetMethod('ProcessDialogKey', [Reflection.BindingFlags]'Instance,NonPublic')
						$key    = $script:testRecentChoice

						if ( $key -eq 'KeyboardInstall' ) {
							[void]$anyway.Focus()
							$key = 'Enter'
						}
						[void]$method.Invoke($dialog, @([Windows.Forms.Keys]$key))
					}

					if ( $dialog.DialogResult -eq 'None' ) {
						throw "Recent update confirmation did not close after $script:testRecentChoice."
					}
				} catch {
					$script:testRecentError = $_.Exception.Message
					$dialog.DialogResult = 'Cancel'
				}
			})
			$timer.Start()
			$script:installUpdate.PerformClick()
		} finally {
			$timer.Dispose()
		}
		Assert-Ui (-not $script:testRecentError) $script:testRecentError
		Assert-Ui (-not $script:form.HasModalDialog) 'closing the confirmation releases the main window for setup'

		if ( -not $PublisherTrust ) {
			Assert-Ui ($script:testRecentPrompt.Contains('72 hours')) 'recent-update dialog gives the waiting recommendation'
		}
	}

	function Assert-UpdateColumnWidths {
		param([string]$Context, [switch]$FullValues)

		$g = $list.CreateGraphics()

		try {
			$pad      = 2 * [Math]::Max(3, [int][Math]::Round($g.DpiX / 24))
			$flags    = [Windows.Forms.TextFormatFlags]'SingleLine,NoPrefix,NoPadding'
			$proposed = [Drawing.Size]::new(32767, 32767)

			for ( $n = 0; $n -le 3; $n++ ) {
				$column = $list.Columns[$n]
				$width  = [Windows.Forms.TextRenderer]::MeasureText($g, $column.Text, $list.Font, $proposed, $flags).Width + $pad
				Assert-Ui ($column.Width -ge $width) "$Context fits the full $($column.Text) header"

				if ( -not $FullValues ) { continue }

				foreach ( $row in $list.Items ) {
					$value = $row.SubItems[$n].Text
					$width = [Windows.Forms.TextRenderer]::MeasureText($g, $value, $list.Font, $proposed, $flags).Width + $pad

					if ( $n -eq 0 ) {
						$width += $row.GetBounds('Label').Left - $row.Bounds.Left
					}
					Assert-Ui ($column.Width -ge $width) "$Context fits the full '$value' value in $($column.Text) ($($column.Width) pixels available, $width required)"
				}
			}
		} finally {
			$g.Dispose()
		}
	}

	function Test-SoftwareColumnLayout {

		# Resize the actual window and font. The path column absorbs spare space,
		# while the row labels and instructions stay readable on narrow displays.
		$previousSize = $script:form.ClientSize
		$previousFont = $list.Font
		$largerFont   = [Drawing.Font]::new($previousFont.FontFamily, ([single]($previousFont.Size*1.25)), $previousFont.Style)
		$dpiScale     = $script:form.MonitorDpi / 96.0

		try {
			foreach ( $logicalWidth in 800, 1000, 640 ) {
				$script:form.ClientSize = [Drawing.Size]::new([int]($logicalWidth*$dpiScale), $previousSize.Height)
				$script:form.PerformLayout()
				[Windows.Forms.Application]::DoEvents()
				Assert-UpdateColumnWidths "$logicalWidth logical pixels" -FullValues:($logicalWidth -ge 800)
				$total = ($list.Columns | Measure-Object Width -Sum).Sum
				Assert-Ui ($total -eq $list.ViewportWidth -and -not [AgentsTestMonitor]::HasScrollBar($list.Handle, $false)) "$logicalWidth logical pixels fits the native list viewport"

				if ( $logicalWidth -eq 800 ) {
					$normalPath = $list.Columns[4].Width
					$normalWidth = $list.ClientSize.Width
				}

				if ( $logicalWidth -eq 1000 ) {
					$extra = $list.ClientSize.Width - $normalWidth
					Assert-Ui (($list.Columns[4].Width - $normalPath) -ge ($extra * 0.8)) 'enlarging the window gives the additional width to WSL executable paths'
				}
			}
			$list.Font = $largerFont
			[Windows.Forms.Application]::DoEvents()
			Assert-UpdateColumnWidths 'enlarged text at minimum window width'
			$total = ($list.Columns | Measure-Object Width -Sum).Sum
			Assert-Ui ($total -le $list.ViewportWidth -and -not [AgentsTestMonitor]::HasScrollBar($list.Handle, $false)) 'enlarged text at minimum width keeps all columns inside the viewport'
		} finally {
			$list.Font              = $previousFont
			$script:form.ClientSize = $previousSize
			[Windows.Forms.Application]::DoEvents()
			$largerFont.Dispose()
		}
	}

	function Get-TestSoftwareLayout {

		[Windows.Forms.Application]::DoEvents()
		$bounds = foreach ( $control in $script:checkUpdates, $script:installUpdate, $script:softwareGuide, $list, $script:softwareNote ) {
			$control.RectangleToScreen($control.ClientRectangle)
		}

		return (@($bounds) + @($list.Columns | ForEach-Object Width)) -join '|'
	}

	function Test-SoftwareProgressLayout ($Offers) {

		$previousSize   = $script:form.ClientSize
		$previousWidths = $script:softwareManualWidths.Clone()
		$entries        = @($Offers | ForEach-Object { $_.Clone() })
		$entries[0].Message = ('Detailed release information. ' * 36).TrimEnd()
		$entries[0].AgeText = '12345 days 23 hours'
		$entries[0].Latest = '999999.999999.999999'
		$report = @{ Message = 'Checked.'; Rows = $entries } | ConvertTo-Json -Depth 6

		function Confirm-UiSoftwareUpdates { return $true }

		try {
			$dpiScale               = $script:form.MonitorDpi / 96.0
			$script:form.ClientSize = [Drawing.Size]::new([int](640*$dpiScale), [int](460*$dpiScale))
			[Windows.Forms.Application]::DoEvents()
			$width  = $list.Columns[1].Width + 18
			$change = [Windows.Forms.ColumnWidthChangingEventArgs]::new(1, $width)
			$event  = [Windows.Forms.ListView].GetMethod('OnColumnWidthChanging', [Reflection.BindingFlags]'Instance,NonPublic')
			[void]$event.Invoke($list, @($change))
			$list.Columns[1].Width = $width
			$layout = Get-TestSoftwareLayout
			$script:checkUpdates.PerformClick()
			Assert-Ui ((Get-TestSoftwareLayout) -ceq $layout) 'checking releases keeps the Software controls and dividers stationary'
			Complete-TestSoftwareJob $report
			Assert-Ui ((Get-TestSoftwareLayout) -ceq $layout) 'publisher results and the available count preserve the list viewport'
			Assert-Ui (-not [AgentsTestMonitor]::HasScrollBar($list.Handle, $false)) 'long publisher versions and a resized column fit after checking'

			foreach ( $offer in $entries ) {
				$item          = $list.Items[$offer.Id]
				$item.Selected = $item.Checked = $true
				Assert-Ui ((Get-TestSoftwareLayout) -ceq $layout) 'selecting an update leaves the list and columns in place'
			}
			$item          = $list.Items[$entries[0].Id]
			$item.Selected = $true
			[Windows.Forms.Application]::DoEvents()
			$details = $script:softwareNote

			foreach ( $value in $item.SubItems ) {
				Assert-Ui ($details.Text.Contains($value.Text)) 'selection exposes each complete column value at narrow width'
			}
			Assert-Ui ($details.Text.Contains($entries[0].Latest) -and $details.Text.Contains($entries[0].Message) -and
				$details.AccessibleName -ceq 'Software update details') 'full version and publisher information are available from the keyboard'
			$script:installUpdate.PerformClick()
			Assert-Ui ($script:softwareBatch.Total -eq 5) 'the layout fixture queues all five update routes'

			foreach ( $offer in $entries ) {
				Assert-Ui ((Get-TestSoftwareLayout) -ceq $layout) 'install progress leaves the package list in place'
				Complete-TestSoftwareJob '{"Message":"Installed.","Rows":[]}'
			}
			Assert-Ui ((Get-TestSoftwareLayout) -ceq $layout) 'post-install refresh preserves all Software bounds'
			Complete-TestSoftwareJob $report
			Assert-Ui ((Get-TestSoftwareLayout) -ceq $layout) 'five install results leave all Software controls and dividers in place'
			$details = $script:softwareNote
			Assert-Ui ($details.ReadOnly -and $details.TabStop -and $details.WordWrap -and $details.ScrollBars -eq 'Vertical') 'lengthy results are scrollable and copyable from the keyboard'

			foreach ( $offer in $entries ) {
				Assert-Ui ($details.Text.Contains("Installed $($offer.Name) $($offer.Latest).")) 'every package result is retained in the details viewport'
			}
			$details.Select($details.TextLength, 0)
			$details.ScrollToCaret()
			Assert-Ui ((Get-TestSoftwareLayout) -ceq $layout) 'reading the end of a long result does not move adjacent controls'
			Assert-Ui ($list.Columns[1].Width -eq $width) 'an operator-sized column survives the full update cycle'
		} finally {
			$script:softwareManualWidths = $previousWidths
			$script:form.ClientSize      = $previousSize
			Update-UiSoftwareColumns -Measure
		}
	}

	function Complete-TestSoftwareJob {
		param([string] $Result, [int] $Code = 0, [string] $ErrorText = '')

		$job = $script:softwareJob

		if ( $Code -eq 0 -and $job.Action -eq 'Check' -and $Result.StartsWith('{') ) {
			$reply = $Result | ConvertFrom-Json
			$reply | Add-Member -NotePropertyName Inventory -NotePropertyValue $script:testSoftwareInventory
			$Result = $reply | ConvertTo-Json -Depth 8
		}
		$stdOut = [Threading.Tasks.TaskCompletionSource[string]]::new()
		$stdErr = [Threading.Tasks.TaskCompletionSource[string]]::new()
		$stdOut.SetResult($Result)
		$stdErr.SetResult($ErrorText)
		$job.Output            = $stdOut.Task
		$job.Error             = $stdErr.Task
		$job.Process.ExitCode  = $Code
		$job.Process.HasExited = $true
		Update-UiSoftwareJob
		Assert-Ui $job.Process.Disposed 'completed software worker is released'
	}
	$script:tabs.SelectTab('About')
	[Windows.Forms.Application]::DoEvents()
	$about    = $script:tabs.SelectedTab
	$launcher = Join-Path (Split-Path -Parent $PSScriptRoot) 'AgentsWSL.exe'
	$version  = if ( [IO.File]::Exists($launcher) ) { [Diagnostics.FileVersionInfo]::GetVersionInfo($launcher).ProductVersion } else { 'source build' }
	Assert-Ui ($about.Controls.Find('AboutVersion', $true)[0].Text -ceq "AgentSubSystem $version") 'About identifies the running build'
	$author   = $about.Controls.Find('AboutAuthor', $true)[0]
	$homepage = $about.Controls.Find('AboutHomepage', $true)[0]
	$project  = $about.Controls.Find('AboutProject', $true)[0]
	$sponsor  = $about.Controls.Find('AboutSponsor', $true)[0]
	Assert-Ui ($homepage.Visible -and $homepage.TabStop -and $homepage.AccessibleName -ceq 'Homepage') 'Homepage is visible and keyboard accessible'
	Assert-Ui ($author -is [Windows.Forms.LinkLabel] -and $author.TabStop -and $author.Links.Count -eq 1 -and
		$author.Links[0].Start -eq 3 -and $author.Links[0].Length -eq $author.Text.Length-3) 'only the author name is a keyboard-accessible link'
	$profile = [uri]$author.Links[0].LinkData
	Assert-Ui ($profile.Scheme -ceq 'https' -and $profile.Host -ceq 'github.com' -and $profile.Segments.Count -eq 2) 'author link targets a GitHub profile'
	$script:testAboutLinks = [Collections.Generic.List[string]]::new()

	function Open-UiAboutLink ([string]$Address) { $script:testAboutLinks.Add($Address) }
	[Windows.Forms.IButtonControl].GetMethod('PerformClick').Invoke($author, @())
	$homepage.PerformClick()
	$project.PerformClick()
	$sponsor.PerformClick()
	Assert-Ui (($script:testAboutLinks -join '|') -ceq (@(
		$profile.AbsoluteUri
		'https://agentsubsystem.com/'
		($profile.AbsoluteUri + '/AgentSubsystemWSL')
		('https://github.com/sponsors/' + $profile.Segments[1])
	) -join '|')) 'author, homepage, project and sponsor controls open the corresponding destinations'
	Assert-Ui ($script:tabs.SelectedTab.Name -ceq 'About' -and $project.Image.Width -ge 16 -and
		$sponsor.Image.Size -eq $project.Image.Size -and $project.TextImageRelation -eq 'ImageBeforeText' -and
		$sponsor.TextImageRelation -eq 'ImageBeforeText') 'About buttons keep their labels beside the GitHub mark and sponsor heart'
	$aboutMode = $script:uiThemeMode

	try {
		foreach ( $mode in 'Light', 'Dark' ) {
			Set-UiTheme -Mode $mode

			foreach ( $dpi in 96, 144, 192, 96 ) {
				foreach ( $button in $project, $sponsor ) {
					$asset = if ( $button -eq $project ) { 'GitHub.png' } else { 'GitHubSponsors.png' }
					Set-UiAboutIcon $button $asset $dpi $button.ForeColor
					$minimum = [int][Math]::Round(9 * $dpi / 96.0)
					$gap     = [AgentsTestMonitor]::MeasureIconTextGap($button)
					Assert-Ui ($gap -ge $minimum -and $gap -le $minimum + 8) "$($button.Name) rendered icon-to-label gap at $dpi DPI in $mode"
				}
			}
		}
	} finally {
		Set-UiTheme -Mode $aboutMode
	}
	$script:tabs.SelectTab('Home')
	[Windows.Forms.Application]::DoEvents()
	$launcherButton = $script:tabs.SelectedTab.Controls.Find('EditRestrictions', $true)[0]
	& {
		$beforePolicyProbe = $script:testSoftwareStarts
		$originalConfig = $script:config
		$originalVmState = $script:vmObserved
		$script:vmObserved = 'Online'
		$script:config = $originalConfig.Clone()
		$script:testOwnerId = [guid]::NewGuid()
		function Get-AgentsOwner { [pscustomobject]@{ Id = $script:testOwnerId } }
		function Get-AgentsCachedGitRestriction { return $script:testLegacyValue }
		function Read-UiConfig { return $script:config }
		function Get-AgentsInstructionSettings {
			return @{
				DependencyEnabled = $true; DependencyText = ''
				GitEnabled = $true; GitText = 'Custom Git note'
				ServicesEnabled = $true; ServicesText = ''
				CustomText = "Operator fixture`nSecond line"
			}
		}
		$script:testLegacyValue = $true
		$script:config.Remove('ActiveWorkspace')
		$script:config.Remove('AgentPermissionMode')
		$script:config.Remove('AgentNetwork')
		$script:testPermissionChanges  = 0
		$script:testPermissionConflict = $false
		function Set-UiAgentPermissions ($Config, $Mode, $Network) {
			Assert-Ui ($Config -eq $script:config) 'Each change uses the latest settings snapshot'
			if ( $script:testPermissionConflict ) { throw 'Fixture permissions changed elsewhere.' }
			++$script:testPermissionChanges
			$next = $Config.Clone()
			$next.AgentPermissionMode = $Mode
			$next.AgentNetwork = $Network
			$script:config = $next
			return $next
		}

		try {
			foreach ( $scenario in 'Saved', 'Snapshot', 'ReadAndClose', 'Reopen', 'Queue', 'AfterWrite', 'DirectOn', 'DirectOff',
				'Stopped', 'FailedRead', 'Permissions', 'PermissionsReopen', 'OldCustom', 'OldAllowed', 'Scaling' ) {
				$script:testRestrictionScenario = $scenario
				$script:testRestrictionError = $null

				switch ($scenario) {
					Saved        { $script:config.RestrictGitCommands = $false }
					Permissions { $script:config.RestrictGitCommands = $false }
					PermissionsReopen {
						$script:config.ActiveWorkspace = 'Sample'
						$script:config.NamedWorkspaces = @(@{ Name = 'Sample'; PermissionMode = 'Application' })
					}
					{ $_ -in 'OldCustom', 'OldAllowed' } {
						$script:config.AgentPermissionMode = 'Custom'
						$script:config.AgentNetwork = $scenario -eq 'OldAllowed'
					}
					Snapshot     { $script:config.Remove('RestrictGitCommands') }
					ReadAndClose { $script:testLegacyValue = $null }
					Queue        { Start-UiSoftwareWorker Inventory }
					Stopped      { $script:config.Remove('RestrictGitCommands'); $script:gitRestrictionObserved = $null }
				}
				$timer = [Windows.Forms.Timer]::new()

				try {
					$timer.Interval = 50
					$timer.Add_Tick({
						param($sender, $eventArgs)
						$dialog = $script:restrictionsDialog

						if ( -not $dialog -or -not $dialog.Visible ) { return }
						$sender.Stop()

						try {
							$box = $dialog.Controls.Find('RestrictGitCommands', $true)[0]
							Assert-Ui ($box -is [AgentsWSL.ThemeCheckBox]) 'Restrictions uses the legible themed checkbox'
							$bounds = $dialog.Bounds
							$state  = $dialog.Tag
							Assert-Ui ( $state.Commands.Visible -and $state.Commands.Text -like '*commit, merge, rebase, cherry-pick, revert, am and push*' -and
								$box.AccessibleDescription -ceq $state.Commands.Text ) 'The full command list is visible and accessible when Restrictions opens'
							$commandBounds = $state.Commands.Bounds
							Update-UiRestrictionsDialog

							switch ($script:testRestrictionScenario) {
								{ $_ -in 'Saved', 'Snapshot', 'Reopen', 'AfterWrite' } {
									$expected = $_ -in 'Snapshot', 'Reopen'
									Assert-Ui (-not $script:softwareJob -and $box.Enabled -and $box.Checked -eq $expected) 'Opening a known preference must not start a check or change its value'
									Assert-Ui ($state.Feedback.Text -like '*Read-only checks still work.*Instructions.*') 'The switch explains its effect on agent instructions and read-only checks'
								}
								Saved {
									Assert-Ui ($dialog.Controls.Find('AgentInstructions', $true).Length -eq 0) 'Restrictions no longer embeds the instruction editor'
									Assert-Ui ($state.Permissions.Choices.Inherit.Checked -and $state.Permissions.Network.Enabled -and
										-not $script:config['ActiveWorkspace']) 'Permissions are available without a named workspace'
									$list = $state.List
									$viewport = $list.Parent
									Assert-Ui ( $dialog.FormBorderStyle -eq 'Sizable' -and $box.Parent.Controls.Count -eq 3 -and
										$state.Commands.Top -eq $box.Bottom + $state.Commands.Margin.Top -and
										-not $list.Contains($dialog.CancelButton) -and ( -not $viewport.VerticalScroll.Visible -or
											$dialog.Height -ge [Windows.Forms.Screen]::GetWorkingArea($dialog).Height ) ) 'The complete setting fits directly below its checkbox without an extra button'
									$dialog.Size = $dialog.MinimumSize
									[Windows.Forms.Application]::DoEvents()
									Assert-UiDialogLayout $dialog $viewport $dialog.MonitorDpi $state.Headings
									$top = $state.Permissions.Heading.Top
									$state.Feedback.Text = 'Checking Git restriction...'
									[Windows.Forms.Application]::DoEvents()
									Assert-Ui ($top -eq $state.Permissions.Heading.Top) 'Short progress text leaves the next section in place at minimum width'
									Update-UiRestrictionsDialog
									$added = @()

									try {
										foreach ( $number in 1..8 ) {
											$item = if ( $number -eq 1 ) {
												New-UiRestrictionRow 'Fixture1' 'Simple fixture setting' 'A test setting without details.'
											} else {
												New-UiRestrictionRow "Fixture$number" "Fixture setting $number" 'A description for this test setting.' 'Details for this test setting.'
											}
											Add-UiLine $list $item
											$added += $item
										}
										[Windows.Forms.Application]::DoEvents()
										Assert-Ui ( -not $added[0].Tag.Commands -and $added[0].Controls.Count -eq 2 -and
											$added[0].Tag.Box.AccessibleDescription ) 'A setting without extra help has no empty row'
										$last = $added[-1]
										$footer = $dialog.CancelButton.PointToScreen([Drawing.Point]::Empty)
										$last.Tag.Box.Enabled = $true
										[void]$last.Tag.Box.Focus()
										$viewport.ScrollControlIntoView( $last )
										[Windows.Forms.Application]::DoEvents()
										Assert-Ui ( $viewport.VerticalScroll.Visible -and -not $viewport.HorizontalScroll.Visible -and $last.Tag.Box.Focused -and
											$last.Tag.Commands.Visible -and $state.Commands.Visible -and
											$viewport.RectangleToScreen( $viewport.ClientRectangle ).Contains( $last.Tag.Commands.RectangleToScreen( $last.Tag.Commands.ClientRectangle ) ) ) 'Scrolling keeps each explanation visible with its setting'
										Assert-Ui ($footer -eq $dialog.CancelButton.PointToScreen([Drawing.Point]::Empty) -and
											$dialog.RectangleToScreen($dialog.ClientRectangle).Contains($dialog.CancelButton.RectangleToScreen($dialog.CancelButton.ClientRectangle))) 'Scrolling settings must leave Close in place and fully visible'
									} finally {
										foreach ( $item in $added ) { $item.Dispose() }
										$dialog.Bounds = $bounds
										[Windows.Forms.Application]::DoEvents()
									}
								}
								Permissions {
									$permissions = $state.Permissions
									$choices = $permissions.Choices
									$network = $permissions.Network
									$position = $box.Bounds
									Assert-Ui ($permissions.Scope.Text -like '*all workspaces*Folder access.*' -and
										$dialog.Controls.Find('AgentWrite', $true).Length -eq 0 -and
										$dialog.Controls.Find('AgentNetwork', $true).Length -eq 1 -and $network.TabStop -and
										$network.AutoCheck -and $network.Enabled -and $network.Parent -ne $permissions.Group -and
										$network.AccessibleDescription -like '*uploads*local previews*unchecked*' -and
										$network.AccessibleDescription -ceq $permissions.NetworkHelp.Text) 'Network access is a separate, accessible override'
									Assert-Ui ($permissions.Group.AccessibleName -ceq 'Permission source' -and $choices.Count -eq 2) 'Two settings sources share one native radio group'
									foreach ( $choice in $choices.Values ) {
										Assert-Ui ($choice -is [Windows.Forms.RadioButton] -and $choice.Enabled -and $choice.Visible -and
											$choice.Parent -eq $permissions.Group -and $choice.AccessibleName -ceq $choice.Text -and
											$choice.AccessibleDescription -ceq $permissions.Group.Controls[$choice.Name + 'Help'].Text) 'Each option has its own visible and accessible explanation'
									}
									Assert-Ui ($choices.Inherit.Checked -and $choices.Inherit.TabStop -and -not $network.Checked -and
										$script:testPermissionChanges -eq 0) 'Inheriting settings does not write or claim specific grants'
									[AgentsTestMonitor]::ClickButton($network.Handle)
									Assert-Ui ($script:config.AgentPermissionMode -eq 'Inherit' -and $choices.Inherit.Checked -and
										$script:config.AgentNetwork -and $script:testPermissionChanges -eq 1) 'Allowing network access preserves Windows inheritance'
									$choices.Inherit.PerformClick()
									Assert-Ui ($script:testPermissionChanges -eq 1) 'Reselecting the current policy does not save again'
									$script:testPermissionError = ''
									function Show-UiError ($Message) { $script:testPermissionError = $Message }
									$script:testPermissionConflict = $true
									$choices.Application.PerformClick()
									Assert-Ui ($choices.Inherit.Checked -and -not $choices.Application.Checked -and
										$script:testPermissionError -eq 'Fixture permissions changed elsewhere.' -and
										$script:testPermissionChanges -eq 1) 'A conflict restores the saved radio choice without another write'
									$script:testPermissionError = ''
									$network.Checked = $false
									$script:testPermissionConflict = $false
									Assert-Ui ($network.Checked -and $script:testPermissionError -eq 'Fixture permissions changed elsewhere.' -and
										$script:testPermissionChanges -eq 1) 'A conflict restores the saved network override without another write'
									Assert-Ui (-not $box.Checked -and $box.Bounds -eq $position) 'Permission changes leave the Git switch in place'
								}
								PermissionsReopen {
									$choices = $state.Permissions.Choices
									Assert-Ui ($choices.Inherit.Checked -and $state.Permissions.Network.Checked -and
										$script:testPermissionChanges -eq 1) 'Selecting a workspace does not override the global setting'
									$choices.Application.PerformClick()
									Assert-Ui ($script:config.AgentPermissionMode -eq 'Application' -and $choices.Application.Checked -and
										$script:config.AgentNetwork -and $script:testPermissionChanges -eq 2) 'Linux app settings preserve the network override'
									[void] $choices.Application.Focus()
									$method = $choices.Application.GetType().GetMethod('ProcessDialogKey', [Reflection.BindingFlags]'Instance,NonPublic')
									[void] $method.Invoke($choices.Application, @([Windows.Forms.Keys]::Up))
									Assert-Ui ($script:config.AgentPermissionMode -eq 'Inherit' -and $choices.Inherit.Checked -and
										$script:config.AgentNetwork -and $script:testPermissionChanges -eq 3) 'Arrow keys can change sources without resetting the override'
									[AgentsTestMonitor]::ClickButton($state.Permissions.Network.Handle)
									Assert-Ui ($script:config.AgentPermissionMode -eq 'Inherit' -and -not $script:config.AgentNetwork -and
										$script:testPermissionChanges -eq 4) 'Removing the override restores the selected source'
								}
								{ $_ -in 'OldCustom', 'OldAllowed' } {
									Assert-Ui ($state.Permissions.Choices.Application.Checked -and $script:testPermissionChanges -eq 4 -and
										$script:config.AgentPermissionMode -ceq 'Custom' -and
										$state.Permissions.Network.Checked -eq ($script:testRestrictionScenario -eq 'OldAllowed')) 'Old Custom options display as Linux settings with their saved override and no write'
								}
								Scaling {
									$viewport = $state.List.Parent
									$initialDpi = $dialog.MonitorDpi

									# Refit at an unchanged DPI before moving between displays.
									foreach ( $dpi in @( $initialDpi, 96, 120, 144, 192, 96, $initialDpi ) ) {
										[AgentsTestMonitor]::Change($dialog.Handle, $dpi, $dialog.Left, $dialog.Top, $dialog.Width, $dialog.Height)
										[Windows.Forms.Application]::DoEvents()
										Assert-UiDialogLayout $dialog $viewport $dpi $state.Headings
										$area = [Windows.Forms.Screen]::GetWorkingArea($dialog)
										Assert-Ui ( -not $viewport.VerticalScroll.Visible -or $dialog.Height -ge $area.Height ) "Restrictions uses available height before scrolling at $dpi DPI"
									}
									$bounds = $dialog.Bounds
									$commandBounds = $state.Commands.Bounds
								}
								ReadAndClose {
									Assert-Ui ($script:softwareJob.Action -ceq 'GitStatus' -and -not $box.Enabled -and $box.CheckState -eq 'Indeterminate') 'No saved setting or observation starts one read'
								}
								Queue {
									Assert-Ui ($box.Checked -and $box.Enabled -and $script:softwareJob.Action -ceq 'Inventory') 'Background inventory must leave a known choice editable'
									[AgentsTestMonitor]::ClickButton($box.Handle)
									Assert-Ui (-not $box.Enabled -and $box.Checked -and $script:softwareJob.QueuedRestriction -ceq 'GitOff' -and (Test-UiInstallInProgress)) 'A change during inventory is retained exactly once and stays pending after closing'
									Assert-Ui ($state.Feedback.Text -like 'Change queued*close this window*') 'The queued state explains that work continues after closing'
								}
								{ $_ -in 'DirectOn', 'DirectOff' } {
									$off = $_ -eq 'DirectOff'
									Assert-Ui ($box.Checked -eq $off -and $box.Enabled) 'The confirmed preference is available before a direct change'
									[AgentsTestMonitor]::ClickButton($box.Handle)
									$action = if ( $off ) { 'GitOff' } else { 'GitOn' }
									$verb   = if ( $off ) { 'Restoring' } else { 'Restricting' }
									Assert-Ui ($script:softwareJob.Action -ceq $action -and -not $box.Enabled -and $box.Checked -eq $off) 'A pending change must not claim success'
									Assert-Ui ($state.Feedback.Text -like "$verb*close this window*" -and $dialog.CancelButton.Enabled) 'The current change names its direction and leaves Close and Escape available'
								}
								Stopped {
									Complete-TestSoftwareJob '{"Message":"Choose Start agents on Home.","Rows":[],"Restricted":null,"GuestState":"Stopped"}'
									Update-UiRestrictionsDialog
									Assert-Ui (-not $box.Enabled -and $box.CheckState -eq 'Indeterminate' -and $dialog.Tag.Feedback.Text -like '*Start agents*') 'An unknown offline state must not be guessed'
								}
								FailedRead {
									Complete-TestSoftwareJob '' 1 'Fixture status unavailable.'
									Update-UiRestrictionsDialog
									Assert-Ui (-not $box.Enabled -and $box.CheckState -eq 'Indeterminate' -and $dialog.Tag.Feedback.Text -like '*retry*') 'A failed check offers recovery'
								}
							}
							Assert-Ui ($dialog.Bounds -eq $bounds) 'Progress must not move the dialog'
							Assert-Ui ( $state.Commands.Visible -and $state.Commands.Bounds -eq $commandBounds ) 'Status changes leave the command list in place'
							$feedback = $state.Feedback
							$textSize = [Windows.Forms.TextRenderer]::MeasureText($feedback.Text, $feedback.Font, [Drawing.Size]::new($feedback.ClientSize.Width, 0), [Windows.Forms.TextFormatFlags]::WordBreak)
							Assert-Ui ($textSize.Height -le $feedback.ClientSize.Height) 'Progress and recovery messages fit in the reserved space'
							$dialog.CancelButton.PerformClick()
						} catch { $script:testRestrictionError = $_ } finally { $dialog.Close() }
					})
					$timer.Start()
					$launcherButton.PerformClick()

					if ( $script:testRestrictionError ) { throw $script:testRestrictionError }
					Assert-Ui ($null -eq $script:restrictionsDialog) 'Closing releases the native controls'

					if ( $scenario -eq 'ReadAndClose' ) {
						Complete-TestSoftwareJob (@{ Message = ''; Rows = @(); GuestOwner = $script:testOwnerId; GuestState = 'Running'; Restricted = $true } | ConvertTo-Json)
					} elseif ( $scenario -eq 'Queue' ) {
						Complete-TestSoftwareJob (@{ Message = ''; Rows = @(); Inventory = $script:testSoftwareInventory } | ConvertTo-Json -Depth 4)
						Assert-Ui ($script:softwareJob.Action -ceq 'GitOff') 'Completing inventory dispatches the requested change after closing'
						$script:config.RestrictGitCommands = $false
						Complete-TestSoftwareJob '{"Message":"Applied.","Rows":[]}'
						Assert-Ui (-not (Test-UiInstallInProgress)) 'Successful changes release the worker'
					} elseif ( $scenario -in 'DirectOn', 'DirectOff' ) {
						Assert-Ui (Test-UiInstallInProgress) 'A pending change survives closing the dialog'
						$script:config.RestrictGitCommands = $scenario -eq 'DirectOn'
						Complete-TestSoftwareJob '{"Message":"Applied.","Rows":[]}'
						$result = if ( $scenario -eq 'DirectOn' ) { 'Git commands restricted.' } else { 'Git commands restored.' }
						Assert-Ui ($script:actionText -ceq $result -and -not (Test-UiInstallInProgress)) 'The main window reports the completed change after the dialog closes'
					}
				} finally { $timer.Dispose() }
			}
			Assert-Ui ($script:testSoftwareStarts -eq $beforePolicyProbe + 7) 'Opening Restrictions performs reads only for unknown Git states and writes only on request'

			$editInstructions = $script:tabs.SelectedTab.Controls.Find('EditInstructions', $true)[0]

			foreach ( $scenario in 'Inactive', 'Reopen', 'Edit', 'Scaling' ) {
				$script:testInstructionScenario = $scenario
				$script:testInstructionError    = $null
				$script:config.RestrictGitCommands = $scenario -notin 'Inactive', 'Reopen'
				$timer = [Windows.Forms.Timer]::new()

				try {
					$timer.Interval = 50
					$timer.Add_Tick({
						param( $sender, $eventArgs )
						$dialog = $script:instructionsDialog
						if ( -not $dialog -or -not $dialog.Visible ) { return }
						$sender.Stop()

						try {
							$state      = $dialog.Tag
							$dependency = $state.Rules[0]
							$git        = $state.Rules[1]
							$viewport   = $state.List.Parent
							if ( $script:testInstructionScenario -eq 'Reopen' ) {
								Assert-Ui ( -not $state.Save.Enabled -and $state.Editor.ReadOnly -and
									$state.Editor.Text -ceq 'Draft in progress' -and -not $git.Toggle.Checked ) 'Reopening shows the pending save'
								function Show-UiError {}
								Complete-TestSoftwareJob '' 1 'Fixture save unavailable.'
								Assert-Ui ( $state.Save.Enabled -and -not $state.Editor.ReadOnly -and
									$state.Editor.Text -ceq 'Draft in progress' ) 'A failed save can be retried after reopening'
								return
							}
							Assert-Ui ( $state.Editor.Text -ceq "Operator fixture`r`nSecond line" -and -not $state.Save.Enabled -and
								$state.Editor.AccessibleName -ceq 'Custom instructions' ) 'Custom instructions open as Windows text with no pending writes'
							Assert-Ui ( $dependency.Toggle -is [AgentsWSL.ThemeToggle] -and $dependency.Toggle.Checked -and
								$dependency.Toggle.TabStop -and $dependency.Heading.TabStop -and $dependency.Heading.AccessibleName -like 'Expand *' -and
								-not $dependency.Editor.Visible -and -not $git.Editor.Visible -and $git.Heading.Text -like '*Modified*' ) 'Separate controls toggle and disclose each instruction'
							$dependency.Heading.PerformClick()
							[Windows.Forms.Application]::DoEvents()
							Assert-Ui ( $dependency.Editor.Visible -and $dependency.Hint.Visible -and $dependency.Editor.Text -ceq $dependency.Default -and
								$dependency.Toggle.Checked -and -not $state.Save.Enabled -and $dependency.Heading.AccessibleName -like 'Collapse *' ) 'Expansion reveals the default without changing it'
							$git.Heading.PerformClick()
							[Windows.Forms.Application]::DoEvents()

							if ( $script:testInstructionScenario -eq 'Inactive' ) {
								Assert-Ui ( -not $git.Toggle.Enabled -and -not $git.Toggle.Checked -and $git.Label.Text -like '*Inactive*Restrictions*' -and
									$git.Editor.Text -ceq 'Custom Git note' -and $git.Editor.Visible -and -not $state.Save.Enabled ) 'An inactive Git instruction retains the saved choice and text'
								$state.Editor.Text = 'Draft in progress'
								$state.Save.PerformClick()
								Assert-Ui ( ($script:softwareJob.Entry | ConvertFrom-Json).GitEnabled ) 'Saving while inactive preserves the Git preference'
								return
							}
							Assert-Ui ( $git.Toggle.Enabled -and $git.Toggle.Checked ) 'Git guidance is independent when enforcement is on'

							if ( $script:testInstructionScenario -eq 'Scaling' ) {
								$initialDpi = $dialog.MonitorDpi
								Assert-Ui ( $state.Editor.Parent -is [AgentsWSL.TextEditorFrame] ) 'Custom instructions use the shared focus outline'
								foreach ( $rule in $state.Rules ) {
									Assert-Ui ( $rule.Editor.Parent -is [AgentsWSL.TextEditorFrame] ) 'Instruction rules use the shared focus outline'
								}
								$state.Editor.Text = 'Preserve this draft'
								$dependency.Editor.Text = 'Test custom instruction.'

								foreach ( $dpi in @( $initialDpi, 96, 120, 144, 192, 96, $initialDpi ) ) {
									[AgentsTestMonitor]::Change($dialog.Handle, $dpi, $dialog.Left, $dialog.Top, $dialog.Width, $dialog.Height)
									[Windows.Forms.Application]::DoEvents()
									Assert-UiDialogLayout $dialog $viewport $dpi $state.Headings
									Assert-Ui ( $state.Editor.Height -ge 5 * $dialog.Font.Height -and $state.Editor.Text -ceq 'Preserve this draft' -and
										$dependency.Editor.Height -ge 5 * $dialog.Font.Height -and $git.Editor.Height -ge 5 * $dialog.Font.Height ) "Editors keep their text and useful heights at $dpi DPI"
								}
								$dialog.Size = $dialog.MinimumSize
								[Windows.Forms.Application]::DoEvents()
								Assert-UiDialogLayout $dialog $viewport $dialog.MonitorDpi $state.Headings
								Assert-Ui ( $dependency.Heading.Width -ge $dependency.Heading.PreferredSize.Width -and
									$git.Heading.Width -ge $git.Heading.PreferredSize.Width ) 'Both modified headings fit beside the switches at minimum width'
								$editorHeight = $state.Editor.Height
								$dialog.Height += 60
								[Windows.Forms.Application]::DoEvents()
								Assert-Ui ( $state.Editor.Height -gt $editorHeight -or $viewport.VerticalScroll.Visible ) 'The custom editor uses spare space'
								return
							}

							$note = "Leave edits for review.`r`n" + [char]0x03BB
							$state.Editor.Text = $note
							$dependency.Editor.Text = 'Local dependencies only.'
							$git.Editor.Text = '   '
							[AgentsTestMonitor]::ClickButton( $dependency.Toggle.Handle )
							[AgentsTestMonitor]::ClickButton( $git.Toggle.Handle )
							Assert-Ui ( $state.Save.Enabled -and $dependency.Heading.Text -like '*Modified*' -and
								$dependency.Editor.Visible -and $dependency.Editor.Text -ceq 'Local dependencies only.' -and
								-not $git.Toggle.Checked -and $script:config.RestrictGitCommands ) 'Switching off guidance preserves drafts and enforcement'
							$dependency.Heading.PerformClick()
							Assert-Ui ( -not $dependency.Editor.Visible -and -not $dependency.Hint.Visible -and
								-not $dependency.Toggle.Checked ) 'Collapsing keeps the choice'
							$state.Save.PerformClick()
							Assert-Ui ( $script:softwareJob.Action -eq 'Instructions' -and -not $state.Save.Enabled -and
								$state.Editor.ReadOnly -and $git.Editor.ReadOnly -and -not $git.Toggle.Enabled ) 'Saving prevents duplicate writes'
							$submitted = [Text.Encoding]::UTF8.GetString( [Convert]::FromBase64String( $script:testInstructionLine ) )
							$payload   = $submitted | ConvertFrom-Json
							Assert-Ui ( $script:testSoftwareArgs -notlike '*Leave edits*' -and $payload.CustomText -ceq $note -and
								$payload.DependencyText -ceq 'Local dependencies only.' -and -not $payload.DependencyEnabled -and
								$payload.ServicesEnabled -and $payload.ServicesText -ceq '' -and
								$payload.GitText -ceq '' -and -not $payload.GitEnabled ) 'An empty override resets only the saved prompt over stdin'
							function Show-UiError {}
							Complete-TestSoftwareJob '' 1 'Fixture save unavailable.'
							Assert-Ui ( $state.Save.Enabled -and $state.Editor.Text -ceq $note -and $git.Editor.Text -ceq '   ' ) 'Failure preserves all draft text for retry'
							$state.Save.PerformClick()
							Complete-TestSoftwareJob '{"Message":"Agent instructions saved.","Rows":[]}'
							Assert-Ui ( -not $state.Save.Enabled -and -not $state.Editor.ReadOnly -and $state.CustomText -ceq $note -and
								$git.Editor.Text -ceq $git.Default -and $git.Heading.Text -notlike '*Modified*' -and
								$dependency.Editor.Text -ceq 'Local dependencies only.' -and -not $dependency.Toggle.Checked ) 'A saved empty prompt restores its default without erasing a disabled override'
							$state.Editor.Text = ''
							$state.Save.PerformClick()
						} catch { $script:testInstructionError = $_ } finally { $dialog.Close() }
					})
					$timer.Start()
					$editInstructions.PerformClick()

					if ( $script:testInstructionError ) { throw $script:testInstructionError }
					Assert-Ui ( $null -eq $script:instructionsDialog ) 'Closing releases the instruction dialog'

					if ( $scenario -eq 'Edit' ) {
						Assert-Ui ( ($script:softwareJob.Entry | ConvertFrom-Json).CustomText -ceq '' ) 'Custom instructions can be deliberately cleared'
						Complete-TestSoftwareJob '{"Message":"Agent instructions saved.","Rows":[]}'
						Assert-Ui ( $script:actionText -ceq 'Agent instructions saved.' -and -not (Test-UiInstallInProgress) ) 'A save can finish after the dialog closes'
					}
				} finally { $timer.Dispose() }
			}

			# An ambiguous change must ignore the old saved preference and any old snapshot.
			function Show-UiError {}
			$script:config.RestrictGitCommands = $true
			$script:testLegacyValue = $true
			Complete-UiRestrictionWorker GitOff $null 'Could not verify the attempted change.'
			$state = @{ Value = $null; Owner = [guid]::Empty }
			Initialize-UiRestrictionState $state
			Assert-Ui ($state.NeedsRead -and $null -eq $state.Value) 'A failed change cannot be satisfied by an older observation or preference'
			Complete-UiRestrictionWorker GitStatus ([pscustomobject]@{ GuestOwner = $script:testOwnerId; GuestState = 'Running'; Restricted = $false }) ''
			Initialize-UiRestrictionState $state
			Assert-Ui (-not $state.NeedsRead -and $state.Value -eq $false) 'A fresh verified state recovers from an ambiguous write'
		} finally {
			$script:config = $originalConfig
			$script:vmObserved = $originalVmState
			$script:gitRestrictionObserved = $null
			$script:gitRestrictionUncertain = $false
		}
	}
	$script:tabs.SelectTab('Software')
	[Windows.Forms.Application]::DoEvents()
	Assert-Ui ($script:tabs.SelectedTab.Controls.Find('RestrictGitCommands', $true).Length -eq 0) 'The Git preference only appears in Restrictions'
	$list = $script:softwareList
	Assert-Ui ($list.Items.ContainsKey('VS Code (Windows)') -and -not $list.Items.ContainsKey('Claude Code') -and
		-not $list.Items.ContainsKey('Claude desktop (Windows)')) 'Software lists only positively identified installed apps regardless of Home visibility'
	$codexRow  = $list.Items['codex']
	$installed = $script:testSoftwareInventory.Installed

	# Force a vertical scrollbar to appear as a check expands the inventory.
	$oldMaximum = $list.MaximumSize

	try {
		$list.MaximumSize = [Drawing.Size]::new(0, $list.Items[0].Bounds.Height * 4)
		$script:testSoftwareInventory.Installed = @('codex')
		Start-UiSoftwareInventory
		$codexRow.Selected = $true
		[Windows.Forms.Application]::DoEvents()
		Assert-Ui (-not [AgentsTestMonitor]::HasScrollBar($list.Handle, $true)) 'a single Software row fits without a vertical scrollbar'
		$script:testSoftwareInventory.Installed = $installed
		$script:checkUpdates.PerformClick()
		Complete-TestSoftwareJob '{"Message":"Checked.","Rows":[]}'
		[Windows.Forms.Application]::DoEvents()
		$hasVertical = [AgentsTestMonitor]::HasScrollBar($list.Handle, $true)
		$hasHorizontal = [AgentsTestMonitor]::HasScrollBar($list.Handle, $false)
		$total = ($list.Columns | Measure-Object Width -Sum).Sum
		Assert-Ui ($hasVertical -and -not $hasHorizontal) "adding $($list.Items.Count) rows after a check fits columns beside the vertical scrollbar (vertical $hasVertical, horizontal $hasHorizontal, columns $total, viewport $($list.ViewportWidth), $([AgentsTestMonitor]::DescribeScroll($list.Handle)), height $($list.Height))"
		Assert-Ui ($codexRow.Selected -and $list.Items['codex'] -eq $codexRow) 'an inventory change preserves selection'
	} finally {
		$script:testSoftwareInventory.Installed = $installed
		$list.MaximumSize = $oldMaximum
		$script:testSoftwareStarts = 0
		Start-UiSoftwareInventory
	}

	try {
		foreach ( $guestState in 'Busy', 'Stopped', 'Unavailable' ) {
			$script:testSoftwareInventory.GuestState = $guestState
			$script:testSoftwareInventory.Installed  = @('Grok Build (Windows)')
			Start-UiSoftwareInventory
			Assert-Ui ($list.Items['codex'] -eq $codexRow -and $list.Items.ContainsKey('curl') -and
				-not $list.Items.ContainsKey('Claude Code')) "a $guestState guest keeps only previously confirmed Linux packages"
			Assert-Ui ($list.Items.ContainsKey('Grok Build (Windows)') -and -not $list.Items.ContainsKey('VS Code (Windows)')) 'partial Linux inventory still reconciles Windows apps'
		}
		$script:testSoftwareInventory.GuestState = 'Running'
		$script:testSoftwareInventory.Installed  = @($installed | Where-Object { $_ -notin 'curl', 'VS Code (Windows)' }) + @('Claude Code')
		Start-UiSoftwareInventory
		Assert-Ui ($list.Items.ContainsKey('Claude Code') -and -not $list.Items.ContainsKey('curl') -and
			-not $list.Items.ContainsKey('VS Code (Windows)') -and $list.Items['codex'] -eq $codexRow) 'a refreshed inventory adds and removes Linux and Windows programs while preserving existing rows'
	} finally {
		$script:testSoftwareInventory.GuestState = 'Running'
		$script:testSoftwareInventory.Installed  = $installed
		Start-UiSoftwareInventory
	}
	Assert-Ui (-not $list.OwnerDraw -and -not $list.ShowItemToolTips) 'Software uses native rows without automatic full-row information popups'
	$list.Items[0].Focused = $list.Items[0].Selected = $true
	[void]$list.Focus()
	[AgentsTestMonitor]::PressKey($list.Handle, [int][Windows.Forms.Keys]::Down)
	[Windows.Forms.Application]::DoEvents()
	Assert-Ui ($list.SelectedItems.Count -eq 1 -and $list.SelectedItems[0] -eq $list.Items[1] -and
		$script:softwareNote.Text.Contains($list.Items[1].SubItems[4].Text)) 'keyboard navigation reveals the complete location in the details field'

	foreach ( $entry in $list.Items ) {
		Assert-Ui ([string]::IsNullOrEmpty($entry.ToolTipText)) 'update information remains in the details field'
		$entry.Selected = $true
		Assert-Ui ($entry.PackageSource -and $script:softwareNote.Text.Contains($entry.PackageSource)) 'every selected package identifies its source'

		if ( $entry.Name -in $script:softwareAgentIds ) { continue }

		Assert-Ui (-not [string]::IsNullOrWhiteSpace($entry.UpdateInstructions) -and
			$script:softwareNote.Text.Contains($entry.UpdateInstructions)) 'selecting an externally updated tool exposes its update route'
	}
	$codex          = $list.Items['codex']
	$agy            = $list.Items['agy']
	Assert-Ui ($codex.PackageSource -like '*https://registry.npmjs.org/@openai/codex/*' -and $list.Items['curl'].PackageSource -like '*Ubuntu package curl*' -and
		$list.Items['VS Code (Windows)'].PackageSource -like '*Original package source unknown*') 'setup artifacts, APT and separately installed software have distinct sources'
	$codex.Selected = $true
	Assert-Ui ($list.CheckBoxes -and $list.CheckedItems.Count -eq 0) 'updates begin with explicit, unchecked Windows checkboxes'
	Click-UpdateCheckbox $codex
	$script:installUpdate.PerformClick()
	Assert-Ui (-not $script:installUpdate.Enabled -and -not $codex.Checked -and $script:testSoftwareStarts -eq 0) 'unexamined software cannot be checked or installed'
	$script:checkUpdates.PerformClick()
	$job = $script:softwareJob
	Assert-Ui ($job.Action -eq 'Check' -and -not $script:checkUpdates.Enabled -and -not $script:installUpdate.Enabled) 'Check dispatches one noninteractive worker'
	Start-UiSoftwareJob Check
	$script:testUiPulse = $false
	[void]$script:form.BeginInvoke([Action]{ $script:testUiPulse = $true })
	Update-UiSoftwareJob
	[Windows.Forms.Application]::DoEvents()
	$job.Process.HasExited = $true
	Update-UiSoftwareJob
	Assert-Ui ($script:testUiPulse -and $job -eq $script:softwareJob -and -not $job.Process.Disposed -and $script:testSoftwareStarts -eq 1) 'UI handles messages without blocking on unfinished software output'
	$checkedAt      = [datetime]::UtcNow
	$available      = @{ Id = 'codex'; Name = 'Codex CLI'; Current = '1.0.0'; Latest = '1.1.0'; Status = 'Available'; Message = 'Ready to install.'
		PublishedUtc = $checkedAt.AddDays(-4).ToString('o'); AgeText = '4 days'; IsRecent = $false; ReleaseToken = ('a'*64) }
	$unavailableAgy = @{ Id = 'agy'; Name = 'Antigravity CLI'; Current = '1.0.0'; Latest = '2.0.0'; Status = 'Unavailable'; Message = 'Publisher metadata is unavailable.' }
	$unsupported    = @{ Id = 'grok'; Name = 'Grok CLI'; Current = '1.0.0'; Latest = '1.2.0'; Status = 'Review'; Message = 'The publisher has not made this release available for Linux x64.' }
	$offer          = @{ Message = 'Checked.'; Rows = @($available, $unavailableAgy, $unsupported) } | ConvertTo-Json -Compress -Depth 4
	Complete-TestSoftwareJob $offer
	$others = @($list.Items | Select-Object -Skip 1 -ExpandProperty Text)
	Assert-Ui ($list.Items[0] -eq $codex -and ($others -join '|') -ceq (($others | Sort-Object) -join '|')) 'the available release leads the list and remaining software sorts by display name'
	Assert-Ui ($codex.SubItems[0].Text -eq 'Codex CLI' -and $codex.SubItems[2].Text -eq '1.1.0' -and $codex.SubItems[3].Text -eq 'Available (4 days old)' -and -not $script:installUpdate.Enabled) 'an asynchronous report shows package age without selecting an update'

	foreach ( $id in @('agy', 'grok', 'curl') ) {
		Press-UpdateSpace $list.Items[$id]
		Assert-Ui (-not $list.Items[$id].Checked -and -not $script:installUpdate.Enabled) "$id cannot check an unavailable, unsupported or pinned entry"
	}
	Click-UpdateCheckbox $codex
	Assert-Ui ($codex.Checked -and $script:installUpdate.Enabled) 'clicking the checkbox enables Install'
	Press-UpdateSpace $codex
	Assert-Ui (-not $codex.Checked -and -not $script:installUpdate.Enabled) 'Space clears the last checked entry'
	Press-UpdateSpace $codex
	$agy.Selected = $true
	Assert-Ui ($codex.Checked -and $script:installUpdate.Enabled) 'highlighting another row preserves the checked update'
	$script:testConfirm = $false
	$script:installUpdate.PerformClick()
	Assert-Ui ($script:testSoftwareStarts -eq 1 -and $script:installUpdate.Enabled -and $codex.Checked) 'declining install preserves the checkbox without launching'
	$script:testConfirm = $true
	$script:installUpdate.PerformClick()
	Assert-Ui ($script:testSoftwareArgs -match '-Action Install -Id codex -Version 1\.1\.0 -ExpectedRelease a{64}$' -and -not $script:installUpdate.Enabled) 'mature install dispatches the exact selected release without an age override'
	Press-UpdateSpace $agy
	Assert-Ui (-not $agy.Checked) 'a busy worker cannot acquire a new install request'
	Complete-TestSoftwareJob '' 1 'Release changed. Check again.'
	Assert-Ui ($script:softwareNote.Text.Contains('Release changed')) 'an installation error stays visible when selection changed during installation'
	$codex.Selected = $true
	Assert-Ui (-not $script:installUpdate.Enabled -and $script:checkUpdates.Enabled -and $script:softwareNote.Text.Contains('Release changed')) 'failed install retains the error and invalidates the stale selection'
	$script:checkUpdates.PerformClick()
	Complete-TestSoftwareJob $offer
	Click-UpdateCheckbox $codex
	$script:checkUpdates.PerformClick()
	Assert-Ui (-not $codex.Checked -and -not $script:installUpdate.Enabled) 'starting another check clears the previous selection'
	Complete-TestSoftwareJob (@{ Message = 'Partial report.'; Rows = @($unavailableAgy) } | ConvertTo-Json -Depth 4)
	Assert-Ui (-not $script:installUpdate.Enabled -and $null -eq $codex.Tag -and $codex.SubItems[2].Text -eq '') 'recheck with a missing candidate revokes its previous offer'
	$script:checkUpdates.PerformClick()
	Complete-TestSoftwareJob (@{ Message = 'Incomplete row.'; Rows = @($available, @{ Id = 'agy' }) } | ConvertTo-Json -Depth 4)
	Assert-Ui (-not $script:installUpdate.Enabled -and $script:softwareNote.Text.Contains('incomplete version entry')) 'invalid response cannot publish a partially validated report'
	$script:checkUpdates.PerformClick()
	Complete-TestSoftwareJob (@{ Message = 'Duplicate.'; Rows = @($available, $available) } | ConvertTo-Json -Depth 4)
	Click-UpdateCheckbox $codex
	Assert-Ui (-not $codex.Checked -and $null -eq $codex.Tag -and -not $script:installUpdate.Enabled) 'duplicate report IDs cannot publish an ambiguous install candidate'
	$unbound              = $available.Clone()
	$unbound.ReleaseToken = 'invalid'
	$script:checkUpdates.PerformClick()
	Complete-TestSoftwareJob (@{ Message = 'Bad release offer.'; Rows = @($unbound) } | ConvertTo-Json -Depth 4)
	Assert-Ui (-not $codex.CanCheck -and $script:softwareNote.Text -like '*incomplete release offer*') 'the user cannot confirm a release without a valid approval token'
	$script:testSoftwareStartFailure = $true
	$script:checkUpdates.PerformClick()
	Assert-Ui ($null -eq $script:softwareJob -and $script:checkUpdates.Enabled -and $script:softwareNote.Text.Contains('Fixture launch failure')) 'start failure allows a fresh check'
	$script:testSoftwareStartFailure = $false
	$script:testSoftwareInventory.GuestState = 'Stopped'
	$script:testSoftwareInventory.Cached = $true
	$script:checkUpdates.PerformClick()
	Complete-TestSoftwareJob (@{ Message = 'Checked using the last Linux inventory.'; Rows = @($available) } | ConvertTo-Json -Depth 4)
	Assert-Ui ($codex.SubItems[2].Text -ceq $available.Latest -and -not $codex.CanCheck -and -not $script:installUpdate.Enabled -and
		$script:softwareGuide.Text -match 'last Linux inventory') 'offline checks display publisher versions and require a live inventory to install'
	$offlineRow = $codex.Tag
	$script:tabs.SelectTab('About')
	$script:tabs.SelectTab('Software')
	[Windows.Forms.Application]::DoEvents()
	Assert-Ui ($codex.Tag -eq $offlineRow -and $codex.SubItems[2].Text -ceq $available.Latest -and -not $codex.CanCheck) 'reopening Software preserves offline publisher details'
	$beforeOfflineInstall = $script:testSoftwareStarts
	Click-UpdateCheckbox $codex
	Start-UiSoftwareJob Install
	Assert-Ui (-not $codex.Checked -and $beforeOfflineInstall -eq $script:testSoftwareStarts) 'offline results cannot start an install'
	$script:testSoftwareInventory.GuestState = 'Running'
	$script:testSoftwareInventory.Cached = $false
	Start-UiSoftwareWorker Inventory
	Complete-TestSoftwareJob (@{ Message = ''; Rows = @(); Inventory = $script:testSoftwareInventory } | ConvertTo-Json -Depth 4)
	Assert-Ui ($codex.Tag -eq $offlineRow -and -not $codex.CanCheck -and $script:softwareGuide.Text -like 'Verifying*') 'a returning workspace keeps offline offers read-only until revalidation'
	$beforeLiveCheck = $script:testSoftwareStarts
	Update-UiScheduledSoftwareCheck
	Update-UiScheduledSoftwareCheck
	Assert-Ui ($script:testSoftwareStarts -eq ($beforeLiveCheck + 1) -and $script:testSoftwareArgs -match '-Action Check -Background') 'the first live inventory must revalidate offline offers exactly once'
	Complete-TestSoftwareJob $offer
	Update-UiScheduledSoftwareCheck
	Assert-Ui ($script:testSoftwareStarts -eq ($beforeLiveCheck + 1) -and $codex.CanCheck) 'the revalidated offer stays eligible without another publisher request'
	Click-UpdateCheckbox $codex
	Assert-Ui ($codex.Checked -and $codex.CanCheck) 'a fresh live publisher check enables the current offer'
	Update-UiScheduledSoftwareCheck $script:softwareNextCheckUtc
	Complete-TestSoftwareJob $offer
	Assert-Ui ($codex.Checked -and $codex.CanCheck) 'the daily refresh must preserve a checked offer for the same owner and identical publisher files'
	$changedOffer = $available.Clone()
	$changedOffer.ReleaseToken = 'c' * 64
	Update-UiScheduledSoftwareCheck $script:softwareNextCheckUtc
	Complete-TestSoftwareJob (@{ Message = 'Publisher replaced a file.'; Rows = @($changedOffer) } | ConvertTo-Json -Depth 4)
	Assert-Ui (-not $codex.Checked -and $codex.CanCheck) 'a replaced release must require a new selection'
	Click-UpdateCheckbox $codex
	$script:testSoftwareInventory.GuestState = 'Stopped'
	$script:testSoftwareInventory.Cached = $true
	Start-UiSoftwareWorker Inventory
	Complete-TestSoftwareJob (@{ Message = ''; Rows = @(); Inventory = $script:testSoftwareInventory } | ConvertTo-Json -Depth 4)
	Assert-Ui ($codex.Tag.Latest -ceq $available.Latest -and -not $codex.Checked -and -not $codex.CanCheck -and -not $script:installUpdate.Enabled) 'stopping the guest withdraws a checked offer while keeping its details'
	$firstOwner = $script:testSoftwareInventory.GuestOwner
	$script:testSoftwareInventory.GuestOwner = [guid]::NewGuid().ToString('B')
	$script:testSoftwareInventory.GuestState = 'Running'
	$script:testSoftwareInventory.Cached = $false
	Start-UiSoftwareWorker Inventory
	Complete-TestSoftwareJob (@{ Message = ''; Rows = @(); Inventory = $script:testSoftwareInventory } | ConvertTo-Json -Depth 4)
	Assert-Ui (-not $codex.Tag -and -not $codex.SubItems[2].Text -and -not $codex.CanCheck) 'a different distro registration cannot inherit an old publisher result'
	$script:testSoftwareInventory.GuestOwner = $firstOwner
	$eligibleAgy                     = $unavailableAgy.Clone()
	$eligibleAgy.Status              = 'Available'
	$eligibleAgy.Message             = 'Ready to install.'
	$eligibleAgy.PublishedUtc        = $checkedAt.AddDays(-5).ToString('o')
	$eligibleAgy.AgeText             = '5 days'
	$eligibleAgy.IsRecent            = $false
	$eligibleAgy.ReleaseToken        = 'b'*64
	$script:checkUpdates.PerformClick()
	Complete-TestSoftwareJob (@{ Message = 'Two available.'; Rows = @($available, $eligibleAgy) } | ConvertTo-Json -Depth 4)
	Click-UpdateCheckbox $codex
	Start-UiSoftwareWorker Inventory
	Complete-TestSoftwareJob '{"Message":"Invalid inventory.","Rows":[]}'
	Assert-Ui ($list.Items['codex'] -eq $codex -and $list.Items.ContainsKey('curl') -and $list.Items.ContainsKey('VS Code (Windows)') -and
		-not $codex.CanCheck -and -not $codex.Checked -and -not $script:installUpdate.Enabled -and
		$script:softwareGuide.Text -match 'retry|again') 'a failed inventory keeps confirmed rows, explains retry and invalidates stale offers'

	$script:testExternalWorker = $true
	try {
		$script:testSoftwareInventory.GuestState = 'Busy'
		$script:testSoftwareInventory.Message = 'Waiting for WSL.'
		$script:checkUpdates.PerformClick()
		if ( $script:softwareJob ) {
			Complete-TestSoftwareJob '{"Message":"Waiting for WSL.","Rows":[]}'
		}
		$blockedStarts = $script:testSoftwareStarts
		Update-UiSoftwareJob
		Update-UiSoftwareJob
		Assert-Ui ($script:testSoftwareStarts -eq $blockedStarts -and -not $script:softwareJob -and
			-not $script:installUpdate.Enabled -and $script:softwareGuide.Text -match 'WSL|folder') 'the waiting check explains the blocker and repeated timer ticks cannot start workers'
	} finally {
		$script:testExternalWorker = $false
		$script:testSoftwareInventory.GuestState = 'Running'
		$script:testSoftwareInventory.Message = ''
	}
	Update-UiSoftwareJob
	Update-UiSoftwareJob
	Assert-Ui ($script:softwareJob.Action -ceq 'Check' -and $script:testSoftwareStarts -eq ($blockedStarts + 1) -and
		$script:testSoftwareArgs -notmatch '-SkipGuest') 'an explicit version check resumes once when WSL finishes'
	Complete-TestSoftwareJob (@{ Message = 'Publisher unavailable.'; Rows = @($unavailableAgy) } | ConvertTo-Json -Depth 4)
	Assert-Ui ($list.Items['agy'].SubItems[3].Text -like 'Check failed*' -and $list.Items.ContainsKey('curl') -and
		-not $script:installUpdate.Enabled) 'a publisher failure leaves installed dependencies visible and advertises no update'
	$script:checkUpdates.PerformClick()
	Complete-TestSoftwareJob (@{ Message = 'Two available.'; Rows = @($available, $eligibleAgy) } | ConvertTo-Json -Depth 4)
	Assert-Ui ($list.Items[0] -eq $agy -and $list.Items[1] -eq $codex) 'an older release appears first regardless of publisher response order'
	Click-UpdateCheckbox $codex
	Assert-UpdateCheckboxPaint
	Press-UpdateSpace $agy
	Assert-Ui ($list.CheckedItems.Count -eq 2 -and $script:installUpdate.Enabled) 'mouse and keyboard can select two independent updates'
	$beforeBatch        = $script:testSoftwareStarts
	$beforeConfirm      = $script:testSoftwareConfirmations.Count
	$script:testConfirm = $false
	$script:installUpdate.PerformClick()
	Assert-Ui ($list.CheckedItems.Count -eq 2 -and $script:testSoftwareStarts -eq $beforeBatch) 'cancel retains both checked versions'
	$script:testConfirm = $true
	$script:installUpdate.PerformClick()
	$prompt = $script:testSoftwareConfirmations[$beforeConfirm+1]
	Assert-Ui ($prompt -match 'Codex CLI' -and $prompt.Contains('1.1.0') -and $prompt -match 'Antigravity CLI' -and $prompt.Contains('2.0.0')) 'confirmation identifies both packages and exact versions'
	Assert-Ui ($script:testSoftwareArgs -match '-Action Install -Id agy -Version 2\.0\.0 -ExpectedRelease b{64}$' -and -not $script:installUpdate.Enabled -and -not $script:checkUpdates.Enabled) 'batch starts with the first checked row in display order'
	Assert-Ui ($script:softwareNote.Text -match 'Antigravity CLI.*1 of 2') 'the batch identifies its first package and progress'
	Set-UiStatus ''
	$widths = @($list.Columns | ForEach-Object Width) -join ','
	$fixture = "'download 878592 1048576'; [Console]::WriteLine('fixture result')"
	$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($fixture))
	$stream = & $realSoftwareProcess "-NoProfile -NonInteractive -EncodedCommand $encoded" -StreamProgress
	try {
		$timer = [Diagnostics.Stopwatch]::StartNew()
		while ( -not $stream.Reader.Closed -and $timer.Elapsed.TotalSeconds -lt 8 ) {
			[Threading.Thread]::Sleep(10)
		}
		Assert-Ui $stream.Reader.Closed 'The private update stream reaches EOF.'
		$script:softwareJob.Reader = $stream.Reader
		Update-UiSoftwareJob
		Assert-Ui ($script:statusRow.ActionText -ceq '858 KiB of 1 MiB downloaded' -and
			$agy.SubItems[3].Text -ceq 'Downloading (83%)' -and $script:softwareJob.Report -ceq 'fixture result') 'Streamed bytes update the footer and release percentage before the install result.'
		$script:softwareJob.Remove('Reader')
	} finally {
		$stream.Process.Dispose()
	}
	Set-UiDownloadProgress $script:softwareJob 'download 1024 1024'
	Assert-Ui ($agy.SubItems[3].Text -ceq 'Downloaded (100%)') 'Completed downloads use the same parenthesized percentage.'
	Set-UiDownloadProgress $script:softwareJob 'download 1024 0'
	Assert-Ui ($script:statusRow.ActionText -ceq '1 KiB downloaded' -and $agy.SubItems[3].Text -ceq 'Downloading') 'An unknown size displays actual downloaded bytes.'
	Set-UiDownloadProgress $script:softwareJob 'download 1234567890 100'
	Assert-Ui ($script:statusRow.ActionText -ceq '1 KiB downloaded') 'Invalid byte reports cannot overwrite the footer.'
	foreach ( $size in 0, 9, 999, 1000, 1024, 10239, 102399, 1023488, 999999, 1073741824 ) {
		$digits = (Format-UiDownloadSize $size) -replace '\D', ''
		Assert-Ui ($digits.Length -ge 1 -and $digits.Length -le 3) 'A byte figure exceeds the three-digit budget.'
	}
	Assert-Ui ((@($list.Columns | ForEach-Object Width) -join ',') -ceq $widths) 'Download progress moved a column divider.'
	Start-UiSoftwareJob Install
	Start-UiSoftwareJob Check
	Update-UiSoftwareJob
	Assert-Ui ($script:testSoftwareStarts -eq ($beforeBatch+1)) 'duplicate clicks and timer ticks leave only one worker in flight'
	Complete-TestSoftwareJob '' 1 'AGY fixture rejected by publisher.'
	Assert-Ui ($script:testSoftwareArgs -match '-Action Install -Id codex -Version 1\.1\.0 -ExpectedRelease a{64}$' -and $script:testSoftwareStarts -eq ($beforeBatch+2)) 'an independent checked update still runs exactly once after a failed package'
	Assert-Ui ($script:softwareNote.Text -match 'Codex CLI.*2 of 2') 'progress advances to the second package'
	Assert-Ui ($script:statusRow.ActionText -cne '1 KiB downloaded' -and $agy.SubItems[3].Text -ceq 'Failed') 'A failed transfer cannot leave stale progress on the next package.'
	Complete-TestSoftwareJob '{"Message":"Installed.","Rows":[]}'
	Assert-Ui ($script:softwareJob.Action -eq 'Check' -and -not $script:installUpdate.Enabled -and $script:testSoftwareStarts -eq ($beforeBatch+3) -and $script:testSoftwareConfirmations.Count -eq ($beforeConfirm+2)) 'a mixed batch performs one post-install check without additional confirmations'
	$current         = $available.Clone()
	$current.Current = $current.Latest
	$current.Status  = 'Current'
	$current.Message = 'Already installed.'
	Complete-TestSoftwareJob (@{ Message = 'Checked.'; Rows = @($current, $eligibleAgy) } | ConvertTo-Json -Depth 4)
	Assert-Ui (-not $script:installUpdate.Enabled -and $list.CheckedItems.Count -eq 0 -and $codex.SubItems[1].Text -eq '1.1.0') 'refresh reports the installed version and does not silently select the failed update for retry'
	$codex.Selected = $true
	Assert-Ui ($script:softwareNote.Text.Contains('AGY fixture rejected')) 'the batch failure remains visible after a successful refresh and a focus change'
	Click-UpdateCheckbox $codex
	Assert-Ui (-not $codex.Checked) 'current versions cannot be reinstalled'
	Click-UpdateCheckbox $agy
	Assert-Ui ($agy.Checked -and $script:installUpdate.Enabled) 'the user can explicitly retry a still-eligible release after refresh'
	$script:installUpdate.PerformClick()
	Complete-TestSoftwareJob '{"Message":"Installed.","Rows":[]}'
	Complete-TestSoftwareJob (@{ Message = 'Checked.'; Rows = @($current) } | ConvertTo-Json -Depth 4)
	Assert-Ui (-not $script:softwareJob -and -not $script:installUpdate.Enabled -and -not $script:softwareNote.Text.Contains('AGY fixture rejected')) 'a successful retry replaces the previous batch result'
	$review                              = $unsupported.Clone()
	$review.Status                       = 'Review'
	$review.Message                      = 'The publisher has not made this release available for Linux x64.'
	$reviewIde                           = $review.Clone()
	$reviewIde.Id                        = 'antigravity'
	$reviewIde.Name                      = 'Antigravity IDE'
	$young                               = $eligibleAgy.Clone()
	$young.PublishedUtc                  = $checkedAt.AddHours(-52).ToString('o')
	$young.AgeText                       = '2 days 4 hours'
	$young.IsRecent                      = $true
	$young.ReleaseToken                  = 'c'*64
	$young.Message                       = 'We recommend waiting 72 hours after publication.'
	$grokBuild                           = $available.Clone()
	$grokBuild.Id                        = 'grok-build'
	$grokBuild.Name                      = 'Grok Build desktop'
	$grokBuild.ReleaseToken              = 'd'*64
	$trustOffer                          = $review.Clone()
	$trustOffer.Status                   = 'Available'
	$trustOffer.PublishedUtc             = $checkedAt.AddDays(-4).AddMinutes(-10).ToString('o')
	$trustOffer.AgeText                  = '4 days'
	$trustOffer.IsRecent                 = $false
	$trustOffer.ReleaseToken             = 'e'*64
	$trustOffer.IsPublisherTrustRequired = $true
	$trustOffer.Artifacts                = @(@{ Url = 'https://storage.googleapis.com/fixture/grok?generation=104'; Size = 1048576; ETag = '"fixture-v2"'; Hash = '' })
	$trustOffer.Message                  = 'Review the publisher download before installing.'
	$trustIde                            = $trustOffer.Clone()
	$trustIde.Id                         = $reviewIde.Id
	$trustIde.Name                       = $reviewIde.Name
	$trustIde.IsRecent                   = $true
	$trustIde.PublishedUtc               = $checkedAt.AddHours(-6).ToString('o')
	$trustIde.AgeText                    = '6 hours'
	Test-SoftwareProgressLayout @($available, $eligibleAgy, $grokBuild, $trustOffer, $trustIde)
	$trustIde.ReleaseToken = 'f'*64
	$script:checkUpdates.PerformClick()
	Complete-TestSoftwareJob (@{ Message = 'Checked.'; Rows = @($grokBuild, $trustOffer, $trustIde) } | ConvertTo-Json -Depth 6)

	foreach ( $id in 'grok', 'grok-build', 'antigravity' ) {
		Assert-Ui $list.Items[$id].CanCheck "direct update available for $id"
	}
	Press-UpdateSpace $list.Items['antigravity']
	Assert-Ui ($script:softwareNote.Text -like '*Linux IDE in agents*Windows SSH client*') 'the scope of desktop updates is visible in the selected row'
	$beforeTrust = $script:testSoftwareStarts
	Invoke-RecentInstallChoice Escape -PublisherTrust
	Assert-Ui ($script:testSoftwareStarts -eq $beforeTrust -and $list.Items['antigravity'].Checked) 'cancel retains the selected release and starts no download'
	Invoke-RecentInstallChoice Install -PublisherTrust
	Assert-Ui ($script:testRecentPrompt.Contains('72 hours') -and $script:testSoftwareArgs -match '-Id antigravity -Version 1\.2\.0 -ExpectedRelease f{64} -AllowRecent -AllowPublisherTrust$') 'a new HTTPS-only release requires both named decisions for this exact offer'
	Complete-TestSoftwareJob '' 1 'Fixture abort.'
	$script:checkUpdates.PerformClick()
	Complete-TestSoftwareJob (@{ Message = 'Checked.'; Rows = @($grokBuild, $trustOffer) } | ConvertTo-Json -Depth 6)
	Assert-Ui ($list.Items[0].Name -ceq 'grok' -and $list.Items[1].Name -ceq 'grok-build') 'publication times distinguish two releases with the same displayed age'
	Press-UpdateSpace $list.Items['grok']
	Press-UpdateSpace $list.Items['grok-build']
	Invoke-RecentInstallChoice Install -PublisherTrust
	Assert-Ui (-not $script:testRecentPrompt.Contains('72 hours') -and $script:testSoftwareArgs -match '-Id grok -Version 1\.2\.0 -ExpectedRelease e{64} -AllowPublisherTrust$') 'an older HTTPS-only release still requires explicit trust'
	Complete-TestSoftwareJob '' 1 'Fixture abort.'
	Assert-Ui ($script:testSoftwareArgs -match '-Id grok-build -Version 1\.1\.0 -ExpectedRelease d{64}$') 'publisher trust never carries over to another package in the same batch'
	Complete-TestSoftwareJob '' 1 'Fixture abort.'
	$invalidTrust           = $trustOffer.Clone()
	$invalidTrust.Artifacts = @()
	$script:checkUpdates.PerformClick()
	Complete-TestSoftwareJob (@{ Message = 'Checked.'; Rows = @($invalidTrust) } | ConvertTo-Json -Depth 6)
	Assert-Ui (-not $list.Items['grok'].CanCheck -and $script:softwareNote.Text -like '*incomplete release offer*') 'incomplete identities cannot be approved'
	$script:checkUpdates.PerformClick()
	Complete-TestSoftwareJob (@{ Message = 'Checked.'; Rows = @($available, $review, $reviewIde, $young) } | ConvertTo-Json -Depth 4)
	Assert-Ui ($list.Items[0] -eq $codex -and $list.Items[1] -eq $agy) 'a newer release moves behind an older release on refresh'
	Assert-Ui ($agy.CanCheck -and $agy.SubItems[3].Text -ceq 'Available (2 days 4 hours old)' -and $list.Items['grok'].SubItems[3].Text -ceq 'Direct update unavailable') 'recent verified releases are available with their age visible and unsupported releases have an explicit status'
	Test-SoftwareColumnLayout
	Click-UpdateCheckbox $agy
	Press-UpdateSpace $codex
	$beforeRecent = $script:testSoftwareStarts

	foreach ( $key in 'Enter', 'Escape' ) {
		Invoke-RecentInstallChoice $key
		Assert-Ui ($script:testSoftwareStarts -eq $beforeRecent -and $list.CheckedItems.Count -eq 2) "$key cancels without losing checked updates"
	}
	Invoke-RecentInstallChoice 'Install'
	Assert-Ui ($script:testRecentPrompt.Contains('Antigravity CLI 2.0.0 (2 days 4 hours old)') -and $script:testRecentPrompt.Contains('Codex CLI 1.1.0 (4 days old)')) 'the recent warning includes all chosen versions and ages'
	Assert-Ui ($script:testSoftwareArgs -match '-Id codex -Version 1\.1\.0 -ExpectedRelease a{64}$') 'an ordinary package in a mixed batch gets no age override'
	Complete-TestSoftwareJob '{"Message":"Installed.","Rows":[]}'
	Assert-Ui ($script:testSoftwareArgs -match '-Id agy -Version 2\.0\.0 -ExpectedRelease c{64} -AllowRecent$') 'Install anyway authorizes only the young checked release'
	Complete-TestSoftwareJob '{"Message":"Installed.","Rows":[]}'
	Complete-TestSoftwareJob (@{ Message = 'Checked.'; Rows = @($young) } | ConvertTo-Json -Depth 4)
	Press-UpdateSpace $agy
	Invoke-RecentInstallChoice 'KeyboardInstall'
	Assert-Ui ($script:softwareJob.Action -eq 'Install' -and $script:testSoftwareArgs -match '-ExpectedRelease c{64} -AllowRecent$') 'Enter on Install anyway explicitly approves the focused release'
	Complete-TestSoftwareJob '{"Message":"Installed.","Rows":[]}'
	Complete-TestSoftwareJob (@{ Message = 'Could not check 1 of 4 releases. Select a tool for details.'; Rows = @($current, $review, $reviewIde, $unavailableAgy) } | ConvertTo-Json -Depth 4)

	foreach ( $item in $codex, $agy, $list.Items['grok'] ) {
		Click-UpdateCheckbox $item
	}
	Assert-Ui (-not $script:installUpdate.Enabled -and $list.CheckedItems.Count -eq 0 -and
		$script:softwareGuide.Text -like 'Could not check 1 of 4 releases*') 'a partial version check reports unavailable publishers and leaves Install disabled when no offers are ready'
	# Keep the shared fixture alive and record the precise moment the launcher
	# would close. Invoke the real tray menu events and update completion path.
	$script:testSoftwareExits = 0

	function Close-UiAfterSoftware {

		Assert-Ui (-not $script:softwareBatch -and -not $script:softwareJob) 'a deferred exit waits for all installs and the publisher refresh'
		$script:testSoftwareExits++
		$script:exitAfterSoftware = $false
	}
	$previousTray             = $script:tray
	$previousLaunchItems      = $script:launchItems
	$previousProtectionAction = $script:trayProtectionAction
	New-UiTray -Hidden

	try {
		$exitAction = $script:tray.ContextMenuStrip.Items['ExitAgentsWSL']
		$openAction = $script:tray.ContextMenuStrip.Items[0]
		Assert-Ui ($exitAction.Text -ceq 'Exit') 'idle tray still offers immediate Exit'
		$script:checkUpdates.PerformClick()
		Complete-TestSoftwareJob (@{ Message = 'Two available.'; Rows = @($available, $eligibleAgy) } | ConvertTo-Json -Depth 4)
		Click-UpdateCheckbox $codex
		Click-UpdateCheckbox $agy
		$script:installUpdate.PerformClick()
		$firstWorker = $script:softwareJob
		Assert-Ui ($exitAction.Enabled -and $exitAction.Text -ceq 'Exit after updates finish') 'the tray explains when Exit will take effect'
		$exitAction.PerformClick()
		Assert-Ui ($script:exitAfterSoftware -and -not $script:form.Visible -and -not $exitAction.Enabled -and $script:softwareJob -eq $firstWorker) 'Exit hides the window while the first worker stays active'
		$openAction.PerformClick()
		Assert-Ui ($script:form.Visible -and -not $script:exitAfterSoftware -and $exitAction.Enabled -and $script:softwareJob -eq $firstWorker) 'explicitly reopening cancels the planned exit and preserves the queue'
		$exitAction.PerformClick()
		Complete-TestSoftwareJob '{"Message":"Installed.","Rows":[]}'
		Assert-Ui ($script:exitAfterSoftware -and $script:testSoftwareExits -eq 0 -and $script:softwareJob.Entry.Id -ceq 'codex') 'the second approved install runs while the launcher is hidden'
		Complete-TestSoftwareJob '{"Message":"Installed.","Rows":[]}'
		Assert-Ui ($script:exitAfterSoftware -and $script:testSoftwareExits -eq 0 -and $script:softwareJob.Action -ceq 'Check') 'exit remains deferred during the post-install publisher check'
		Complete-TestSoftwareJob (@{ Message = 'Checked.'; Rows = @($current) } | ConvertTo-Json -Depth 4)
		Update-UiSoftwareJob
		Assert-Ui (-not $script:exitAfterSoftware -and $script:testSoftwareExits -eq 1) 'the launcher closes exactly once after the completed batch refresh'
	} finally {
		$script:tray.ContextMenuStrip.Dispose()
		$script:tray.Dispose()
		$script:tray                 = $previousTray
		$script:trayProtectionAction = $previousProtectionAction
		$script:launchItems          = $previousLaunchItems
		$script:exitAfterSoftware    = $false
		$script:form.Show()
	}
	$script:tabs.SelectTab('Folder access')
	[Windows.Forms.Application]::DoEvents()
}
