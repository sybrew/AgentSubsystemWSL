# Exercise the real per-user registration code under a private key, outside Explorer's classes.
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'app/AgentsWSL.ExplorerMenu.ps1')
. (Join-Path $root 'app/AgentsWSL.Policy.ps1')
Initialize-AgentsExplorerMenus
Add-Type -Path (Join-Path $PSScriptRoot 'AgentsWSL.TestMonitor.cs') -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll'
Add-Type -Name FolderCommandLine -Namespace AgentsMenuTests -MemberDefinition @'
	[System.Runtime.InteropServices.DllImport( "shell32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode )]
	private static extern System.IntPtr CommandLineToArgvW( string line, out int count );

	[System.Runtime.InteropServices.DllImport( "kernel32.dll" )]
	private static extern System.IntPtr LocalFree( System.IntPtr memory );

	public static string ReadFolder( string command ) {

		int count;
		var args = CommandLineToArgvW( command, out count );

		try {
			if ( args == System.IntPtr.Zero || count != 4 )
				throw new System.ArgumentException( "Expected a single folder argument." );
			var last = System.Runtime.InteropServices.Marshal.ReadIntPtr( args, 3 * System.IntPtr.Size );

			return System.Runtime.InteropServices.Marshal.PtrToStringUni( last );
		} finally { LocalFree( args ); }
	}
'@

function Assert-Menu ( $Condition, $Message ) {
	if ( -not $Condition ) { throw "Folder menu: $Message" }
}

$fixture = 'Software\AgentsSubsystem-FolderMenuTest-' + [guid]::NewGuid().ToString( 'N' )
$account = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey( $fixture )
$machine = $account.CreateSubKey( 'Machine' )
$exe     = Join-Path ( [IO.Path]::GetTempPath() ) 'Folder commands\AgentsWSL.exe'
$moved   = Join-Path ( [IO.Path]::GetTempPath() ) 'Moved commands\AgentsWSL.exe'
$shell   = 'Software\Classes\Directory\shell\AgentsSubsystem.'
$back    = 'Software\Classes\Directory\Background\shell\AgentsSubsystem.'

try {
	$version = $machine.CreateSubKey( 'SOFTWARE\Microsoft\Windows NT\CurrentVersion' )
	$version.SetValue( 'CurrentBuildNumber', '22000' )
	$version.Dispose()
	Assert-Menu (Test-AgentsModernExplorerShell $account $machine) 'the standard Windows 11 shell supports the modern toggle'
	$overridePath = 'Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32'
	$override     = $account.CreateSubKey( $overridePath )
	$override.SetValue( '', '' )
	$override.Dispose()
	Assert-Menu (-not (Test-AgentsModernExplorerShell $account $machine)) 'the classic-only override hides the modern toggle'
	$account.DeleteSubKeyTree( $overridePath )
	$policyPath = 'Software\Microsoft\Windows\CurrentVersion\Policies\Explorer'
	$policy     = $machine.CreateSubKey( $policyPath )
	$policy.SetValue( 'NoViewContextMenu', 1 )
	$policy.Dispose()
	Assert-Menu (-not (Test-AgentsModernExplorerShell $account $machine)) 'the Explorer context menu policy is honored'
	[AgentsWSL.ExplorerMenus]::SetEnabled( $account, $exe, 'ssh:vscode', $true )
	[AgentsWSL.ExplorerMenus]::SetEnabled( $account, $exe, 'bash', $true )
	Assert-Menu ([AgentsWSL.ExplorerMenus]::Registered( $account, $exe ).Count -eq 2) 'two independent choices are persisted'
	$folder = $account.OpenSubKey( $shell + 'ssh.vscode' )
	$verb   = $folder.OpenSubKey( 'command' )

	try {
		Assert-Menu ($folder.GetValue( '' ) -ceq 'Open with AgentSubSystem - VS Code') 'the menu names the selected app'
		Assert-Menu ($verb.GetValue( '' ) -ceq ('"{0}" --explorer ssh:vscode "%1"' -f $exe)) 'the executable and selected folder are quoted separately'
		Assert-Menu ($folder.GetValue( 'MultiSelectModel' ) -ceq 'Single' -and $null -eq $folder.GetValue( 'LegacyDisable' )) 'a new entry is available on one selected folder'
	} finally {
		$verb.Dispose()
		$folder.Dispose()
	}

	foreach ( $excluded in '*', 'AllFilesystemObjects', 'Drive', 'DesktopBackground' ) {
		Assert-Menu ($null -eq $account.OpenSubKey( 'Software\Classes\' + $excluded )) 'files, desktop and drives have no verbs'
	}
	$folder = $account.OpenSubKey( $back + 'ssh.vscode' )
	$verb   = $folder.OpenSubKey( 'command' )

	try {
		Assert-Menu ($folder.GetValue( '' ) -ceq 'Open with AgentSubSystem - VS Code') 'the folder background uses the same label'
		Assert-Menu ($null -eq $folder.GetValue( 'MultiSelectModel' )) 'background verbs allow zero selected items'
		Assert-Menu ($verb.GetValue( '' ) -ceq ('"{0}" --explorer ssh:vscode "%V/"' -f $exe)) 'the folder background passes the current directory and tolerates a trailing backslash'

		foreach ( $example in 'C:\', 'C:\Example folder', 'C:\Folder & 100%\' ) {
			$arg = [AgentsMenuTests.FolderCommandLine]::ReadFolder( $verb.GetValue( '' ).Replace( '%V', $example ) )
			Assert-Menu ((Get-FullPathSafe $arg) -ceq (Get-FullPathSafe $example)) 'Windows command-line parsing preserves the folder'
		}
	} finally {
		$verb.Dispose()
		$folder.Dispose()
	}
	[void][AgentsWSL.ExplorerMenus]::SetAvailable( $account, $exe, 'ssh:vscode', $false )
	foreach ( $prefix in $shell, $back ) {
		$folder = $account.OpenSubKey( $prefix + 'ssh.vscode', $true )
		$folder.SetValue( '', 'Old menu label' )
		$folder.Dispose()
	}
	[AgentsWSL.ExplorerMenus]::Upgrade( $account, $exe )
	foreach ( $prefix in $shell, $back ) {
		$folder = $account.OpenSubKey( $prefix + 'ssh.vscode' )
		Assert-Menu ($folder.GetValue( '' ) -ceq 'Open with AgentSubSystem - VS Code') 'startup refreshes previously registered menu labels'
		Assert-Menu ($folder.GetValueNames() -contains 'LegacyDisable') 'updating a label keeps an unavailable app hidden'
		$folder.Dispose()
	}
	[void][AgentsWSL.ExplorerMenus]::SetAvailable( $account, $exe, 'ssh:vscode', $true )
	$folder = $account.OpenSubKey( $back + 'ssh.vscode', $true )
	$folder.SetValue( 'MultiSelectModel', 'Single' )
	$folder.Dispose()
	$account.DeleteSubKeyTree( $back + 'bash' )
	Assert-Menu ([AgentsWSL.ExplorerMenus]::SetAvailable( $account, $exe, 'bash', $false )) 'confirmed removal hides a checked app'
	[AgentsWSL.ExplorerMenus]::Upgrade( $account, $moved )
	Assert-Menu ($null -eq $account.OpenSubKey( $back + 'bash' )) 'startup leaves another installation alone'
	[AgentsWSL.ExplorerMenus]::Upgrade( $account, $exe )
	$folder = $account.OpenSubKey( $back + 'ssh.vscode' )
	Assert-Menu ($null -eq $folder.GetValue( 'MultiSelectModel' )) 'startup repairs previously registered backgrounds that required a selection'
	$folder.Dispose()
	$folder = $account.OpenSubKey( $back + 'bash' )
	Assert-Menu ($folder.GetValueNames() -contains 'LegacyDisable') 'an upgraded selection preserves known unavailability on the folder background'
	$folder.Dispose()
	Assert-Menu (-not [AgentsWSL.ExplorerMenus]::SetAvailable( $account, $exe, 'bash', $false )) 'unchanged inventory performs no writes'
	Assert-Menu ([AgentsWSL.ExplorerMenus]::SetAvailable( $account, $exe, 'bash', $true )) 'reinstalling an app restores the operator selection'
	$folder = $account.OpenSubKey( $back + 'bash' )
	Assert-Menu ($folder.GetValueNames() -notcontains 'LegacyDisable') 'reinstalling restores the folder background'
	$folder.Dispose()
	$foreign = $account.CreateSubKey( $back + 'grok' )
	$foreign.SetValue( 'Owner', 'fixture' )
	$foreign.Dispose()
	$conflict = $false

	try {
		[AgentsWSL.ExplorerMenus]::SetEnabled( $account, $exe, 'grok', $true )
	} catch { $conflict = $true }
	Assert-Menu ($conflict -and $null -eq $account.OpenSubKey( $shell + 'grok' )) 'a foreign background key cannot leave a partial new selection'

	[AgentsWSL.ExplorerMenus]::Repair( $account, $moved )
	[AgentsWSL.ExplorerMenus]::Uninstall( $account, $exe )
	Assert-Menu ([AgentsWSL.ExplorerMenus]::Registered( $account, $moved ).Count -eq 2) 'removing the old installation preserves the new registration'
	$folder = $account.OpenSubKey( $back + 'ssh.vscode' )
	Assert-Menu ($folder.GetValue( 'Launcher' ) -ceq $moved) 'repair updates the background target'
	$folder.Dispose()
	$account.DeleteSubKeyTree( $shell + 'bash' )
	$foreign = $account.CreateSubKey( $shell + 'grok' )
	$foreign.SetValue( 'Owner', 'fixture' )
	$foreign.Dispose()
	[AgentsWSL.ExplorerMenus]::Uninstall( $account, $moved )
	Assert-Menu ([AgentsWSL.ExplorerMenus]::Registered( $account, $null ).Count -eq 0) 'uninstall removes the current selections'
	Assert-Menu ($null -eq $account.OpenSubKey( $back + 'bash' ) -and $null -eq $account.OpenSubKey( $back + 'ssh.vscode' )) 'uninstall cleans background commands even if their primary was removed'
	$foreign = $account.OpenSubKey( $back + 'grok' )
	Assert-Menu ($foreign.GetValue( 'Owner' ) -ceq 'fixture') 'a foreign background command survives uninstall'
	$foreign.Dispose()
	$foreign = $account.OpenSubKey( $shell + 'grok' )
	Assert-Menu ($foreign.GetValue( 'Owner' ) -ceq 'fixture') 'uninstall preserves another owner'
	$foreign.Dispose()

	# All controls and events are real. The inventory, Explorer hive and modern package calls are fixtures.
	. (Join-Path $root 'app/AgentsWSL.UiControls.ps1')
	Initialize-AgentsForms
	$controls = @(Get-ChildItem -LiteralPath (Join-Path $root 'windows') -Filter 'AgentsWSL.*.cs' -File | Where-Object Name -ne 'AgentsWSL.ExplorerMenus.cs')
	Add-Type -Path $controls.FullName -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
	. (Join-Path $root 'app/AgentsWSL.Window.ps1')
	$script:explorerAccount     = $account
	$script:explorerDirectory   = Split-Path -Parent $exe
	$script:modernShellFixture  = $false
	$script:modernChoiceFixture = $false
	$script:form                = [AgentsWSL.MonitorAwareForm]::new()
	$script:uiFont              = [Drawing.SystemFonts]::MessageBoxFont
	$script:protectionState     = 'Idle'
	$script:menuFailure         = $null

	function Test-AgentsModernExplorerShell { return $script:modernShellFixture }
	function Test-AgentsModernExplorerMenuEnabled { return $script:modernChoiceFixture }
	function Set-AgentsModernExplorerMenu ( $Enabled ) { $script:modernChoiceFixture = $Enabled }
	function Get-UiHomeApps { $script:testMenuApps }
	function Get-UiThemeMode { return 'Light' }
	function Test-UiCanLaunch { return $false }
	function Show-UiError ( $message, $Failure ) { throw $message }

	foreach ( $state in 'Installed', 'Offline', 'Checking', 'Empty' ) {
		$script:menuState = $state
		$script:modernShellFixture = $state -ceq 'Installed'
		$script:homeProbe = if ( $state -ceq 'Checking' ) { @{ Job = 'fixture' } }
		$available = if ( $state -ceq 'Installed' ) { $true } elseif ( $state -ceq 'Empty' ) { $false }
		$script:testMenuApps = @(
			@{ Section = 'IDE over SSH'; Command = 'ssh:claude'; Name = 'Claude desktop'; Available = $false }
			@{ Section = 'CLI'; Command = 'codex'; Name = 'Codex'; Available = $available }
		)
		$timer          = [Windows.Forms.Timer]::new()
		$timer.Interval = 80
		$timer.Add_Tick({
			$timer.Stop()

			try {
				$dialog = $script:explorerDialog
				$model  = $dialog.Tag
				Assert-Menu (-not $model.Choices['ssh:claude'].Visible) 'unavailable apps stay hidden'
				Assert-Menu ($model.Choices['codex'].Visible -eq ($script:menuState -ceq 'Installed')) 'only a confirmed installed app is offered'
				$modern = $dialog.Controls.Find( 'ExplorerModernMenu', $true )
				Assert-Menu (($modern.Count -eq 1) -eq $script:modernShellFixture) 'the modern checkbox follows the current shell'

				switch ( $script:menuState ) {
					'Installed' {
						Assert-Menu (-not $model.Status.Visible -and $model.Headers['CLI'].Visible) 'the installed section is labelled'
						$model.Choices['codex'].AccessibilityObject.DoDefaultAction()
						Assert-Menu ($script:explorerRegistration -ccontains 'codex') 'checking a dialog item registers its command'
						$modern[0].AccessibilityObject.DoDefaultAction()
						Assert-Menu $script:modernChoiceFixture 'the modern choice is independent of classic selections'
					}
					'Offline'  { Assert-Menu ($model.Status.Text -like '*could not be checked*') 'offline has distinct feedback' }
					'Checking' { Assert-Menu ($model.Status.Text -like 'Checking*') 'a pending inventory is identified' }
					'Empty' {
						Assert-Menu ($model.Status.Text -like 'No installed apps*') 'an empty inventory has its own message'
						Assert-Menu $model.Clear.Enabled 'remembered missing items can still be removed'
						$model.Clear.PerformClick()
						Assert-Menu (-not $script:explorerRegistration.Count) 'clearing selections removes hidden registrations'
					}
				}
			} catch {
				$script:menuFailure = $_
			} finally {
				$script:explorerDialog.Close()
			}
		})

		try {
			$timer.Start()
			Show-UiExplorerMenu
		} finally {
			$timer.Dispose()
		}

		if ( $script:menuFailure ) { throw $script:menuFailure }
	}
	# Isolate app discovery so layout tests can display every supported app on any machine.
	function Get-UiExplorerApps ( $Apps ) { return $Apps }
	$catalog = @( foreach ( $id in [AgentsWSL.ExplorerMenus]::AppIds ) {
		$section = if ( $id.StartsWith( 'ssh:' ) ) { 'IDE over SSH' } else { 'CLI' }
		@{ Id = $id; Name = [AgentsWSL.ExplorerMenus]::GetAppName( $id ); Section = $section; Available = $true }
	} )
	$script:homeProbe = $null
	$large = [Drawing.Font]::new( $script:uiFont.FontFamily, 18 )

	try {
		foreach ( $case in 'Eight choices', 'Full catalog', 'Large text', 'Discovery while open' ) {
			$script:menuCase           = $case
			$script:modernShellFixture = $case -ne 'Eight choices'
			$script:testMenuApps       = if ( $case -eq 'Eight choices' ) {
				@( $catalog | Where-Object { $_.Id -cnotin 'ssh:claude', 'claude', 'opencode' } )
			} elseif ( $case -eq 'Discovery while open' ) {
				@( $catalog | Where-Object { $_.Id -ceq 'bash' } )
			} else { $catalog }
			if ( $case -eq 'Large text' ) { $script:uiFont = $large }
			$timer          = [Windows.Forms.Timer]::new()
			$timer.Interval = 80
			$timer.Add_Tick({
				$timer.Stop()

				try {
					$dialog = $script:explorerDialog
					$model  = $dialog.Tag
					if ( $script:menuCase -eq 'Discovery while open' ) {
						Update-UiExplorerMenu $catalog
					}
					$scroll = $model.List.Parent
					$bounds = [Windows.Forms.Screen]::GetWorkingArea( $dialog )
					$close  = $dialog.CancelButton
					$ratio  = $dialog.Width / [double] $dialog.Height
					$constrained = $dialog.Height -ge $bounds.Height - 1 -or $dialog.Width -ge $bounds.Width - 1
					Assert-Menu ($constrained -or ($ratio -ge 0.74 -and $ratio -le 0.76)) "The default window should be 3:4 including the system frame ($ratio)."
					Assert-Menu ($bounds.Contains($dialog.Bounds)) 'the dialog must fit within its monitor work area'
					Assert-Menu (-not $scroll.HorizontalScroll.Visible) 'the folder menu must never need a horizontal scrollbar'
					Assert-Menu ($constrained -or -not $scroll.VerticalScroll.Visible) "the full list should fit on a tall display ($($script:menuCase))"
					if ( $script:menuCase -eq 'Eight choices' ) {
						$free = $scroll.ClientSize.Height - $model.List.Height
						Assert-Menu ($free -lt 3 * $dialog.Font.Height) 'DPI rounding must not leave a large blank area below the list'
						$start = $dialog.MonitorDpi

						foreach ( $dpi in 96, 144, 96, $start ) {
							[AgentsTestMonitor]::MoveDialog( $dialog, $dialog.MonitorDpi, $dpi )
							$heading = $model.Headers['IDE over SSH']
							$ratio   = $heading.Font.SizeInPoints / $dialog.Font.SizeInPoints
							Assert-Menu ($dialog.MonitorDpi -eq $dpi -and [Math]::Abs($ratio - 1.10) -lt 0.01) "Heading scale at $dpi DPI."
							Assert-Menu (-not $scroll.HorizontalScroll.Visible -and $dialog.ClientRectangle.Contains($close.Parent.Bounds)) "Folder menu layout at $dpi DPI."
						}
					}
					$last = ($model.Choices.Values | Where-Object { $_.Visible -and $_.Tag.StartsWith('ssh:') } | Sort-Object Bottom)[-1]
					$gap = $model.Headers['CLI'].Top - $last.Bottom
					Assert-Menu ($gap -ge 24 * $dialog.MonitorDpi / 96.0) 'IDE and CLI need a distinct group gap'
					Assert-Menu ($model.Headers['CLI'].Left -eq $model.Headers['IDE over SSH'].Left) 'section headings should align'
					foreach ( $control in $model.List.Controls ) {
						if ( -not $control.Visible ) { continue }
						Assert-Menu ($control.Left -ge 0 -and $control.Right -le $scroll.ClientSize.Width -and
							($constrained -or $control.Bottom -le $scroll.ClientSize.Height)) "a visible control must fit without clipping: $($control.Name)"
					}
					$events = [Reflection.BindingFlags]'Instance,NonPublic'
					[void] $dialog.GetType().GetMethod( 'OnResizeBegin', $events ).Invoke( $dialog, @([EventArgs]::Empty) )
					$dialog.Height = $dialog.MinimumSize.Height
					[void] $dialog.GetType().GetMethod( 'OnResizeEnd', $events ).Invoke( $dialog, @([EventArgs]::Empty) )
					$operatorSize = $dialog.Size
					$dialog.PerformLayout()
					Assert-Menu ($scroll.VerticalScroll.Visible -and -not $scroll.HorizontalScroll.Visible) 'deliberately reducing the height must allow vertical scrolling'
					Assert-Menu ($dialog.ClientRectangle.Contains($close.Parent.Bounds)) 'the action bar must remain inside the dialog'
					Assert-Menu ($close.Parent.Enabled -and $close.CanSelect) 'Close must remain available while the list scrolls'
					Update-UiExplorerMenu @( $catalog | Where-Object { $_.Id -ceq 'bash' } )
					Update-UiExplorerMenu $catalog
					Assert-Menu ($dialog.Size -eq $operatorSize) 'inventory changes must preserve a manual resize'
				} catch {
					$script:menuFailure = $_
				} finally {
					$script:explorerDialog.Close()
				}
			})
			try {
				$timer.Start()
				Show-UiExplorerMenu
			} finally {
				$timer.Dispose()
				$script:uiFont = [Drawing.SystemFonts]::MessageBoxFont
			}
			if ( $script:menuFailure ) { throw $script:menuFailure }
		}
	} finally {
		$large.Dispose()
	}
	$script:form.Dispose()
	Write-Output 'PASS  Folder-only Explorer commands, repair and removal, installed-only Home choices, classic/modern shell, offline and empty inventories, portrait layout, group spacing, discovery, large text and constrained scrolling.'
} finally {
	$machine.Dispose()
	$account.Dispose()
	[Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree( $fixture, $false )
}
