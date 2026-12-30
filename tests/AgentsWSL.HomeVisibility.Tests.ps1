# Uses the self-test's visible form and a separate, test-owned settings file.
function Invoke-UiHomeVisibilityChecks {

	$previousTab                 = $script:tabs.SelectedTab
	$shellCard                   = $null
	$previousConfig              = $script:config
	$previousPath                = $script:configPath
	$previousRevision            = $script:settingsRevision
	$previousReceipt             = $script:receiptStamp
	$previousReady               = $script:homeReady
	$previousChecked             = $script:homeChecked
	$previousAvailable           = $script:homeAvailable
	$previousDesktop             = $script:claudeDesktopState
	$previousInstall             = $script:claudeCliInstall
	$previousEnrollment          = $script:desktopEnrollment
	$syncs                       = $script:testSyncs
	$script:testVisibilityProbes = 0
	$script:testVisibilityWrites = 0
	$script:testReceiptReads     = 0

	function Get-AgentsMountState { $script:testReceiptReads++; return $script:mountState }

	function Start-AgentsAppProbe { $script:testVisibilityProbes++; throw 'Unexpected app probe.' }

	function Begin-UiProtectionMonitor { $script:testVisibilityProbes++; throw 'Unexpected WSL check.' }

	function Save-SandboxConfig ($Data, $Path, $ExpectedHash, [switch]$PassThru) {

		& $script:testRealSave $Data $Path -ExpectedHash $ExpectedHash -PassThru:$PassThru
		$script:testVisibilityWrites++
	}

	function Get-VisibleHomeCommands { foreach ( $tile in $script:homeAppTiles ) { $tile.Launch.Tag.Command } }
	$script:config = Read-UiConfig
	$script:config.Remove('ShowMissingApps')
	$script:configPath = Join-Path $fixture 'home-visibility.psd1'

	try {
		& $script:testRealSave $script:config $script:configPath
		$script:settingsRevision = Get-AgentsConfigRevision $script:configPath
		$script:receiptStamp     = Get-UiMountReceiptStamp
		$policy                  = Get-AgentsPolicyHash (Read-UiConfig)
		$script:homeChecked      = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
		$script:homeAvailable    = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)

		foreach ( $command in 'bash', 'grok', 'grok-build', 'antigravity', 'claude', 'opencode' ) {
			[void]$script:homeChecked.Add($command)
		}
		[void]$script:homeAvailable.Add('bash')
		$script:claudeDesktopState = 'Missing'
		$script:tabs.SelectTab('Home')
		Refresh-UiHomeApps
		Update-UiHomeAvailability $true
		$switches = @($script:form.Controls.Find('ShowMissingApps', $true))
		Assert-Ui ($switches.Count -eq 1 -and $switches[0] -is [AgentsWSL.ThemeToggle]) 'Home exposes one accessible missing-apps switch'
		$toggle = $switches[0]
		Assert-Ui ($toggle.Checked -and $toggle.Visible -and $toggle.TabStop -and $toggle.AccessibilityObject.Name -ceq 'Show missing apps') 'existing settings default to showing missing apps'
		$size = $script:form.Size

		try {
			$script:form.Size = $script:form.MinimumSize
			$bar              = $toggle.Parent
			$actions = $bar.Controls['HomeToolbarActions']
			$names = @($actions.Controls | ForEach-Object Name)
			Assert-Ui (($names -join '|') -ceq 'EditWorkspaces|EditExplorerMenu|EditRestrictions|EditInstructions') 'Home commands follow the visible workspace, folder, restrictions and instructions order'
			Assert-Ui ($bar.GetNextControl($bar.Controls['HomePower'], $true) -eq $toggle) 'Show missing apps follows the two icons in keyboard order'
			$previous = $null

			foreach ( $control in $actions.Controls ) {
				Assert-Ui ($actions.ClientRectangle.Contains($control.Bounds) -and $control.Width -ge $control.PreferredSize.Width) 'Each Home toolbar action fits at minimum width'

				if ( $previous ) {
					Assert-Ui ($control.Top -ge $previous.Bottom -or $control.Left -ge $previous.Right) 'Home toolbar actions wrap in reading order without overlap'
				}
				$previous = $control
			}
		} finally {
			$script:form.Size = $size
		}
		$catalog = @(Get-UiHomeApps)
		$missing = @($catalog | Where-Object { $_.Missing })
		$displayOrder = 'antigravity|agy|claude|ssh:claude|codex|grok|grok-build|opencode|ssh:t3|'
		Assert-Ui ($displayOrder -ceq ((Get-VisibleHomeCommands) -join '|')) 'the default Home view alphabetizes every display name and puts Shell last'
		Assert-Ui ((($missing.Command | Sort-Object) -join '|') -ceq 'antigravity|claude|grok|grok-build|opencode|ssh:claude|ssh:t3') 'the catalog marks only confirmed missing apps'

		$shellCard                     = $script:form.Controls.Find('LaunchApp_', $true)[0].Parent
		$script:testShellParentChanges = 0
		$watchParent                   = [EventHandler]{ $script:testShellParentChanges++ }
		$shellCard.add_ParentChanged($watchParent)
		$toggle.AccessibilityObject.DoDefaultAction()
		$saved = Read-UiConfig
		Update-UiSyncState
		Assert-Ui ($script:testReceiptReads -eq 0) 'the poll following a local filter change skips folder and Home reconciliation'
		Assert-Ui (-not $toggle.Checked -and $false -eq $saved.ShowMissingApps -and $script:testVisibilityWrites -eq 1) 'unchecking the checkbox persists the choice once'
		Assert-Ui ((Get-AgentsPolicyHash $saved) -ceq $policy) 'changing Home visibility preserves the verified mount policy'
		$script:config = $saved
		Refresh-UiHomeApps
		$cli = $script:homeSections['CLI']
		Assert-Ui (-not $script:homeSections['IDE over SSH'].Visible -and -not $script:homeSections['IDE'].Visible -and
			$cli.Visible -and $cli.Top -eq 0) 'empty sections collapse without leaving space above CLI'
		Assert-Ui (((Get-VisibleHomeCommands) -join '|') -ceq 'agy|codex|') 'unchecked Home retains unknown apps and the installed shell after reloading settings'
		Assert-Ui ($cli.GetControlFromPosition(0, 1) -eq $script:homeAppTiles[0].Container -and
			$cli.GetControlFromPosition(1, 1) -eq $script:homeAppTiles[1].Container) 'surviving tiles fill both columns from the first row'
		Assert-Ui ((Get-UiAppCommands) -ccontains 'claude') 'the installation probe still includes hidden apps'

		$shell = $script:form.Controls.Find('LaunchApp_', $true)[0]
		Assert-Ui ($shell.Focus()) 'the installed shell can take keyboard focus'
		[void]$script:homeAvailable.Add('grok')
		Refresh-UiHomeApps
		Assert-Ui ($shell.Focused -and $shell -eq $script:form.Controls.Find('LaunchApp_', $true)[0] -and
			((Get-VisibleHomeCommands) -join '|') -ceq 'agy|codex|grok|') 'a newly installed app reappears without replacing or moving keyboard focus from Shell'
		$grok = $script:form.Controls.Find('LaunchApp_grok', $true)[0]
		Assert-Ui ($grok.Focus()) 'a newly installed launcher can take keyboard focus'
		[void]$script:homeAvailable.Remove('grok')
		Refresh-UiHomeApps
		Assert-Ui ($toggle.Focused -and -not $grok.IsDisposed -and -not $grok.CanFocus -and -not $grok.Visible) 'focus returns to the checkbox if a refreshed launcher disappears'

		foreach ( $desktop in 'Unknown', 'Incompatible', 'Installed' ) {
			$script:claudeDesktopState = $desktop
			Refresh-UiHomeApps
			Assert-Ui ((Get-VisibleHomeCommands) -ccontains 'ssh:claude') "Home keeps a $desktop desktop installation visible without SSH enrollment"
		}
		$script:claudeDesktopState = 'Missing'
		$script:claudeCliInstall   = @{ Process = @{ HasExited = $false } }
		$script:desktopEnrollment  = @{ Client = 'claude'; Process = @{ HasExited = $false } }
		Refresh-UiHomeApps
		$visible = @(Get-VisibleHomeCommands)
		Assert-Ui ($visible -ccontains 'claude' -and $visible -ccontains 'ssh:claude') 'active installation and SSH setup remain visible'
		$script:claudeCliInstall = $script:desktopEnrollment = $null
		Refresh-UiHomeApps
		$toggle.AccessibilityObject.DoDefaultAction()
		Assert-Ui ($toggle.Checked -and $true -eq (Read-UiConfig).ShowMissingApps -and
			((Get-VisibleHomeCommands) -join '|') -ceq $displayOrder) 'checking the checkbox restores the complete catalog and persists the choice'
		[Windows.Forms.Application]::DoEvents()

		# The shell survived the filter. Restored cards must use its scaled margins.
		foreach ( $tile in $script:homeAppTiles ) {
			$card = $tile.Card
			Assert-Ui ( $card.Margin -eq $shellCard.Margin -and $card.Height -eq $shellCard.Height ) "Restoring $($card.AccessibleName) preserves the launcher spacing"

			foreach ( $button in $tile.Setup, $tile.Info ) {
				if ( $button -and $button.Visible ) {
					Assert-Ui ( [Math]::Abs( $button.Top + $button.Bottom - $card.Height ) -le 1 ) "$($button.Name) is vertically centered"
				}
			}
		}

		Assert-Ui ($script:testVisibilityWrites -eq 2 -and $script:testVisibilityProbes -eq 0 -and
			$script:testSyncs -eq $syncs) 'only the two explicit choices write settings, without probing or restarting WSL'
		# A concurrent settings writer may finish between the last poll and our click.
		$external = Read-UiConfig
		$external['KeepWarm'] = -not $external['KeepWarm']
		& $script:testRealSave $external $script:configPath -ExpectedHash $external.AgentsUiRevision
		$toggle.AccessibilityObject.DoDefaultAction()
		Update-UiSyncState
		Assert-Ui ($script:testReceiptReads -eq 1) 'an unprocessed external settings edit survives a local filter change'
		$script:receiptStamp = 'older receipt'
		$toggle.AccessibilityObject.DoDefaultAction()
		Update-UiSyncState
		Assert-Ui ($script:testReceiptReads -eq 2) 'a changed receipt is processed even after a local filter change'
		Assert-Ui ($script:testShellParentChanges -eq 0) 'filtering or updating other apps never detaches a surviving launcher'
		& {
			function Test-UiNativeAntigravity { $true }
			function Test-UiSshEnrolled ([string]$App) { $true }

			Refresh-UiHomeApps
			$editors = $script:homeSections['IDE over SSH'].Controls |
				Where-Object { $_ -is [AgentsWSL.HomeActionTile] } | Sort-Object TabIndex
			Assert-Ui (($editors.AccessibleName -join '|') -ceq 'Antigravity|Claude desktop|Codex desktop|Grok Build|T3 Code|VS Code') 'all SSH editors use alphabetical keyboard order, including a missing app'
		}
	} finally {
		if ( $shellCard ) {
			$shellCard.remove_ParentChanged($watchParent)
		}
		$script:settingsRevision = $previousRevision
		$script:receiptStamp     = $previousReceipt
		[IO.File]::Delete($script:configPath)
		$script:configPath         = $previousPath
		$script:config             = $previousConfig
		$script:claudeDesktopState = $previousDesktop
		$script:claudeCliInstall   = $previousInstall
		$script:desktopEnrollment   = $previousEnrollment
		$script:homeAvailable      = $previousAvailable
		$script:homeChecked        = $previousChecked
		Refresh-UiHomeApps
		Update-UiHomeAvailability $previousReady
		$script:tabs.SelectedTab = $previousTab
	}
}
