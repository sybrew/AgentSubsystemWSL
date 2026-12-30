# Exercise Explorer dispatch without starting a guest, an editor, or an operator session.
$ErrorActionPreference = 'Stop'
$package               = Split-Path -Parent $PSScriptRoot
. ( Join-Path $package 'app/AgentsWSL.ExplorerLaunch.ps1' )

function Assert-Explorer( $Condition, $Message ) {
	if ( -not $Condition ) { throw $Message }
}

function Assert-Refused( [scriptblock] $Action, [string] $Reason ) {

	try { & $Action } catch {
		Assert-Explorer ( $_.Exception.Message -like $Reason ) $_.Exception.Message
		return
	}

	throw "Expected refusal: $Reason"
}

$parent  = & "$PSScriptRoot\Get-FixtureRoot.ps1"
$fixture = Join-Path $parent ( 'agents-explorer-' + [guid]::NewGuid().ToString( 'N' ) )
$share   = Join-Path $fixture 'Shared'
$nested  = Join-Path $share ( 'Project ' + [char]0x03a9 + ' & $stuff; %SystemRoot% [1]' )
$inbox   = Join-Path $fixture 'Inbox'
$other   = Join-Path $fixture 'Shared elsewhere'
$settings = Import-PowerShellDataFile -LiteralPath ( Join-Path $package 'config/sandbox.psd1' )
$settings.InboxWindows = $inbox
$settings.VhdxDirectory = Join-Path $fixture 'distro'
$settings.Folders = @( @{ Windows = $share; Mount = '/work/source'; Access = 'read-only' } )
$settings.EditorWorkspaces = @{ vscode = '/home/agent/remembered' }
$linux   = '/work/source/' + [IO.Path]::GetFileName( $nested )
$wslId   = [guid]::NewGuid()

try {
	foreach ( $dir in $nested, $other, $inbox, $settings.VhdxDirectory ) {
		[void][IO.Directory]::CreateDirectory( $dir )
	}
	$file = Join-Path $share 'document.txt'
	[IO.File]::WriteAllText( $file, 'example' )
	Assert-Explorer ( ( Get-AgentsExplorerWorkspace $settings $share ) -ceq '/work/source' ) 'Mount root mismatch.'
	Assert-Explorer ( ( Get-AgentsExplorerWorkspace $settings $nested ) -ceq $linux ) 'Subfolder punctuation changed.'
	Assert-Explorer ( ( Get-AgentsExplorerWorkspace $settings $inbox ) -ceq '/dump' ) 'Read-only inbox mismatch.'
	Assert-Refused { Get-AgentsExplorerWorkspace $settings $file } '*cannot be opened*'
	Assert-Refused { Get-AgentsExplorerWorkspace $settings $other } '*outside your shared folders*'
	Assert-Refused { Get-AgentsExplorerWorkspace $settings ( $share + '\..\other' ) } '*ambiguous*'
	# Explorer can dispatch a cached selection after its drive disappears.
	$offlineRoot = [IO.DriveInfo]::GetDrives() | ForEach-Object Name
	$absent = 90..65 | ForEach-Object { ([char]$_).ToString() + ':\' } |
		Where-Object { $_ -notin $offlineRoot } | Select-Object -First 1
	if ( $absent ) {
		$offline = $settings.Clone()
		$offline.Folders = @($settings.Folders) + @{ Windows = $absent + 'Project'; Mount = '/work/project'; Access = 'read-only' }
		Assert-Refused { Get-AgentsExplorerWorkspace $offline ($absent + 'Project\subfolder') } '*drive for this shared folder is offline*'
		Assert-Explorer ((Get-AgentsExplorerWorkspace $offline $nested) -ceq $linux) 'An offline share blocked an unrelated project.'
	}
	$overlap         = $settings.Clone()
	$overlap.Folders += @{ Windows = $nested; Mount = '/work/child'; Access = 'read-only' }
	Assert-Explorer ( ( Get-AgentsExplorerWorkspace $overlap $nested ) -ceq '/work/child' ) 'More specific share lost.'

	# Check the actual native argument boundary in a disposable copy with a recording worker.
	$launcher = Join-Path $fixture 'AgentsWSL.exe'
	$builder  = Join-Path $package 'build/Build-Launcher.ps1'

	if ( [IO.File]::Exists( $builder ) ) {
		& $builder -OutputPath $launcher
	} else {
		[IO.File]::Copy( ( Join-Path $package 'AgentsWSL.exe' ), $launcher )
	}
	[void][IO.Directory]::CreateDirectory( ( Join-Path $fixture 'app' ) )
	$record = Join-Path $fixture 'app/AgentsWSL.ExplorerLaunch.ps1'
	[IO.File]::WriteAllText( $record, @'
[IO.File]::WriteAllLines( ( Join-Path $PSScriptRoot 'observed.txt' ), [string[]]@( $env:AgentsWSL_ExplorerApp, $env:AgentsWSL_ExplorerFolder ) )
'@ )
	$invoked = Microsoft.PowerShell.Management\Start-Process -FilePath $launcher -ArgumentList ( '--explorer ssh:vscode "' + $nested + '"' ) -WindowStyle Hidden -PassThru

	try {
		Assert-Explorer ( $invoked.WaitForExit( 20000 ) -and $invoked.ExitCode -eq 0 ) 'Explorer handoff failed.'
	} finally {
		$invoked.Dispose()
	}
	$received = [IO.File]::ReadAllLines( ( Join-Path $fixture 'app/observed.txt' ) )
	Assert-Explorer ( $received.Count -eq 2 -and $received[0] -ceq 'ssh:vscode' -and $received[1] -ceq $nested ) 'Launcher changed the selected folder.'

	# Keep all launches and verification inside this fixture.
	$script:choice     = $null
	$script:onDialog   = $null
	$script:onMount    = $null
	$script:onProbe    = $null
	$script:onWait     = $null
	$script:cancelWait = $false
	$script:missing    = $false
	$script:expectedTarget = $linux
	$script:prompts    = $script:mounts = 0
	$script:checks     = $script:launches = 0
	$script:codePlans  = @()
	$script:lastTarget = $null
	$script:progressMessages = [Collections.Generic.List[string]]::new()
	$workerMounts = ${function:Invoke-AgentsMounts}

	function Get-AgentsConfigPath { return ( Join-Path $fixture 'settings.psd1' ) }
	function Get-AgentsWorkerMutexName { return ( 'Local\' + [IO.Path]::GetFileName( $fixture ) ) }
	function Get-AgentsOwner( $Config ) { return [pscustomobject]@{ Id = $wslId; Token = 'fixture' } }
	function Read-FixtureConfig { return Import-PowerShellDataFile -LiteralPath ( Get-AgentsConfigPath ) }
	function Initialize-AgentsDistro { throw 'Explorer tried to provision a distro.' }
	function Invoke-WslRoot { throw 'Unexpected call to the live WSL transport.' }
	function Get-AgentsDefaultUser { return 'agent' }
	function Stop-AgentsDistro { throw 'Unexpected restart outside the fixture.' }
	function Write-AgentIdentity {}
	function Write-AgentsLog {}
	function Invoke-AgentsGuest( $Action, $Values, $RegistrationId ) {
		Assert-Explorer ( $Action -cin @( 'ownership', 'effective', 'begin', 'live-add', 'commit' ) -and $Values[0] -ceq 'fixture' ) 'Unexpected guest command or owner.'
		if ( $Action -ceq 'live-add' ) {
			$selected = @( (Read-FixtureConfig).Folders | Where-Object Windows -eq $other )
			Assert-Explorer ( $RegistrationId -eq $wslId -and $selected.Count -eq 1 -and $selected[0].Access -ceq $script:choice ) 'The worker received a different owner or access level.'
			Assert-Explorer ( (Get-AgentsMountState).Status -ceq 'Pending' ) 'The worker applied mounts without marking verification pending.'
		}
	}
	function Set-AgentsGuestPolicy { throw 'Sharing a new folder tried to restart existing sessions.' }

	function Show-AgentsExplorerShareDialog( $App, $Folder ) {
		Assert-Explorer ( $Folder -ceq $other -and $App -cin @( 'ssh:vscode', 'bash' ) ) 'Shared, invalid or unexpected folder reached the dialog.'
		++$script:prompts

		if ( $script:onDialog ) { & $script:onDialog }
		return $script:choice
	}

	function Start-AgentsExplorerShareProgress( $Folder, [switch] $Waiting ) {
		Assert-Explorer ( ($Waiting -and $Folder -ceq $nested) -or ($Folder -ceq $other -and $script:choice) ) 'Progress appeared without a launch request.'
		$script:progressMessages.Clear()
		$progress = [pscustomobject]@{ IsCancelled = $script:cancelWait }
		$progress | Add-Member ScriptMethod SetStatus {
			param( [string] $Message )
			if ( $Message -ceq 'Opening the app...' ) {
				$effective = Get-AgentsVerifiedLaunchConfig ( Read-FixtureConfig )
				Assert-Explorer ( $effective -and (Get-AgentsExplorerWorkspace $effective $other -AllowUnshared) ) 'Explorer announced opening before verifying the new access.'
			}
			$script:progressMessages.Add( $Message )
		}
		$progress | Add-Member ScriptMethod Dispose { }
		return $progress
	}

	function Start-Sleep( $Milliseconds ) {
		Assert-Explorer ( $script:onWait -and $Milliseconds -gt 0 ) 'Unexpected wait for a folder operation.'
		$step = $script:onWait
		$script:onWait = $null
		& $step
	}

	function Invoke-AgentsMounts( $ExpectedPolicyHash, $ExpectedOwnerId, $PriorityMount ) {
		$current = Read-FixtureConfig
		Assert-Explorer ( ( Get-AgentsPolicyHash $current ) -ceq $ExpectedPolicyHash ) 'The apply request did not bind the saved policy.'
		Assert-Explorer ( $ExpectedOwnerId -eq $wslId ) 'The apply request did not bind the approved distro.'
		++$script:mounts

		if ( $script:onMount ) { & $script:onMount; return }
		$options = @{ExpectedPolicyHash = $ExpectedPolicyHash; ExpectedOwnerId = $ExpectedOwnerId}
		if ( $PriorityMount ) { $options.PriorityMount = $PriorityMount }
		& $workerMounts @options
	}

	function Reset-FixtureShare {
		Save-SandboxConfig $settings ( Get-AgentsConfigPath )
		Save-SandboxConfig $settings ( Join-Path $fixture 'last-verified.psd1' )
		Set-AgentsMountState Verified 'Fixture baseline.' $settings
		$script:onDialog = $script:onProbe = $script:onMount = $script:onPrepare = $null
	}

	Reset-FixtureShare
	function Test-AgentsSshClientReady( $App ) { return $true }
	function Get-AgentsSshConfigPath( $App ) { return 'example-ssh-config' }
	function Get-AgentsAntigravitySshConfigPath { return 'example-ssh-config' }
	function Start-AgentsSshEditor( $App, $SshConfigPath, $RemoteFolder ) { $script:lastTarget = $RemoteFolder; ++$script:launches }
	function Start-AgentsSshCodex( $SshConfigPath, $RemoteFolder ) { $script:lastTarget = $RemoteFolder; ++$script:launches }
	function Start-AgentsSshClaude( $SshConfigPath, $RemoteFolder ) { $script:lastTarget = $RemoteFolder; ++$script:launches }
	function Start-AgentsNativeAntigravity( $SshConfigPath, $HostAlias, $RemoteFolder ) { $script:lastTarget = $RemoteFolder; ++$script:launches }
	function Start-AgentsWslTerminal( [string] $Arguments, [switch] $PreferTerminal, [string] $DirectClient ) {
		Assert-Explorer ( -not $PreferTerminal ) 'Explorer must keep folder names out of the Terminal command parser.'
		$script:lastTarget     = $Arguments
		$script:terminalClient = $DirectClient
		++$script:launches
	}

	function Invoke-AgentsSshTool( $Executable, $Arguments, $InputText, $TimeoutSeconds ) {
		$effective = Get-AgentsVerifiedLaunchConfig ( Read-FixtureConfig )
		Assert-Explorer ( $effective -and (Test-AgentsLaunchPolicy $effective) ) 'The guest probe ran before folder access was verified.'
		if ( $InputText -and $InputText.StartsWith( '{' ) ) {
			$gate = '--distribution-id {0:B} -u agent --cd /home/agent --exec /usr/local/bin/agentswsl-launch ' -f $wslId
			Assert-Explorer ( $Arguments -ceq ( $gate + ( Get-AgentsWorkspaceHelper ) ) ) 'VS Code settings bypassed the guest protection gate.'
			$plan = $InputText | ConvertFrom-Json
			Assert-Explorer ( $plan.defaultEditor -and $plan.launcher -ceq 'vscode' -and
				$plan.writeRoots -is [array] -and -not @( $plan.permissions.PSObject.Properties ).Count -and
				@( $plan.PSObject.Properties ).Count -eq 4 ) 'Explorer must update only VS Code remote settings.'
			$script:codePlans += $plan
			if ( $script:onPrepare ) { & $script:onPrepare }
			return
		}
		$expected = '--distribution-id {0:B} -u agent --cd / --exec /usr/local/bin/agentswsl-launch /usr/bin/env --chdir "{1}" ' -f $wslId, $script:expectedTarget
		Assert-Explorer ( $Arguments.StartsWith( $expected, [StringComparison]::Ordinal ) ) 'The unprivileged protection gate or working directory changed.'
		++$script:checks
		if ( $script:onProbe ) { & $script:onProbe }

		if ( $InputText ) {
			Assert-Explorer ( $Arguments.Substring( $expected.Length ) -ceq ( Get-AgentsInventoryArguments ) ) 'Guest inventory was bypassed.'

			if ( $script:missing ) { return '{"available":[]}' }
			return '{"available":' + $InputText + '}'
		}
		Assert-Explorer ( $Arguments.EndsWith( ' /usr/bin/true' ) ) 'SSH directory check changed.'
	}

	$editors   = 'vscode', 'grok-build', 'antigravity', 'codex', 'claude'
	$terminals = 'grok', 'codex', 'agy', 'claude', 'opencode', 'bash'
	$routes    = $editors.Count + $terminals.Count

	foreach ( $id in $editors ) {
		Invoke-AgentsExplorerLaunch ( 'ssh:' + $id ) $nested
		Assert-Explorer ( $script:lastTarget -ceq $linux ) 'SSH opened a different folder.'
	}

	foreach ( $id in $terminals ) {
		Invoke-AgentsExplorerLaunch $id $nested
		Assert-Explorer ( $script:terminalClient -ceq $id ) 'Explorer did not preserve the direct client identity.'
		$tail = if ( $id -ceq 'bash' ) { ' /bin/bash -l' } else { Get-AgentsGuestAppArguments $id }
		Assert-Explorer ( $script:lastTarget.EndsWith( ( '"' + $linux + '"' + $tail ), [StringComparison]::Ordinal ) ) 'CLI working directory mismatch.'
	}
	Assert-Explorer ( $script:launches -eq $routes -and $script:checks -eq $routes ) 'Expected one gated launch for each app.'
	Assert-Explorer ( $script:codePlans.Count -eq 1 -and -not $script:codePlans[0].writeRoots.Count ) 'Only VS Code should refresh its remote settings, even when clearing the last writable share.'
	Assert-Explorer ( $settings.EditorWorkspaces.vscode -ceq '/home/agent/remembered' -and $settings.Folders[0].Access -ceq 'read-only' ) 'Folder access or saved workspace changed.'
	Assert-Refused { Invoke-AgentsExplorerLaunch 'calc.exe' $nested } '*Unknown Explorer*'
	Assert-Refused { Invoke-AgentsExplorerLaunch 'ssh:t3' $other } '*Unknown Explorer*'
	$script:missing = $true
	Assert-Refused { Invoke-AgentsExplorerLaunch 'claude' $nested } '*no longer available*'
	Assert-Refused { Invoke-AgentsExplorerLaunch 'opencode' $nested } '*no longer available*'
	$script:missing = $false
	Set-AgentsMountState Failed 'Fixture verification failed.' $null
	Assert-Refused { Invoke-AgentsExplorerLaunch 'ssh:codex' $nested } '*Retry folder check*'
	Reset-FixtureShare
	$script:onProbe = {
		$current = Read-FixtureConfig
		$current.Folders[0].Access = 'read-write'
		Save-SandboxConfig $current ( Get-AgentsConfigPath )
		Set-AgentsMountState Verified 'Verified competing change.' $current
	}
	Assert-Refused { Invoke-AgentsExplorerLaunch 'ssh:vscode' $nested } '*changed while*'
	Assert-Explorer ( $script:codePlans.Count -eq 1 ) 'A stale Explorer request updated VS Code permissions.'
	Assert-Explorer ( $script:launches -eq $routes -and $script:prompts -eq 0 -and $script:mounts -eq 0 ) 'A covered or stale selection prompted, changed access, or launched unexpectedly.'

	Reset-FixtureShare
	$configRevision = Get-AgentsConfigRevision ( Get-AgentsConfigPath )
	$stateRevision  = Get-AgentsConfigRevision ( Get-AgentsStatePath )
	$checksBefore   = $script:checks
	Assert-Refused { Invoke-AgentsExplorerLaunch 'bash' ( Join-Path $other 'missing' ) } '*no longer exists*'
	Assert-Refused { Invoke-AgentsExplorerLaunch 'bash' $settings.VhdxDirectory } '*virtual disk directory*'
	Invoke-AgentsExplorerLaunch 'ssh:vscode' $other
	Assert-Explorer ( $script:prompts -eq 1 -and $script:launches -eq $routes -and $script:checks -eq $checksBefore -and $script:mounts -eq 0 ) 'Cancel did not stop the share request.'
	Assert-Explorer ( ( Get-AgentsConfigRevision ( Get-AgentsConfigPath ) ) -ceq $configRevision -and
		( Get-AgentsConfigRevision ( Get-AgentsStatePath ) ) -ceq $stateRevision ) 'Cancel changed saved permissions or verification.'

	$script:expectedTarget = '/work/Shared-elsewhere'
	$script:choice = 'read-only'
	$script:onDialog = {
		$current = Read-FixtureConfig
		$current.ShowMissingApps = $false
		Save-SandboxConfig $current ( Get-AgentsConfigPath )
	}
	Invoke-AgentsExplorerLaunch 'ssh:vscode' $other
	$current = Read-FixtureConfig
	Assert-Explorer ( $script:lastTarget -ceq $script:expectedTarget -and $script:prompts -eq 2 -and $script:mounts -eq 1 -and $script:launches -eq $routes + 1 ) 'A read-only share did not open the selected IDE exactly once.'
	Assert-Explorer ( $script:progressMessages.Count -gt 0 -and $script:progressMessages[-1] -ceq 'Opening the app...' ) 'Explorer must switch from sharing progress to opening the app after verification succeeds.'
	Assert-Explorer ( $current.Folders.Count -eq 2 -and $current.Folders[1].Windows -ceq $other -and
		$current.Folders[1].Access -ceq 'read-only' -and $current.Folders[1].Mount -ceq $script:expectedTarget ) 'The new read-only mapping was not saved.'
	Assert-Explorer ( -not $current.ShowMissingApps -and $current.EditorWorkspaces.vscode -ceq '/home/agent/remembered' ) 'Sharing discarded another setting or replaced the remembered IDE workspace.'
	Invoke-AgentsExplorerLaunch 'bash' $other
	Assert-Explorer ( $script:prompts -eq 2 -and $script:mounts -eq 1 -and $script:launches -eq $routes + 2 ) 'Reopening an existing share prompted or reapplied permissions.'

	Reset-FixtureShare
	$script:choice = 'read-write'
	Invoke-AgentsExplorerLaunch 'bash' $other
	Assert-Explorer ( ( Read-FixtureConfig ).Folders[1].Access -ceq 'read-write' -and $script:mounts -eq 2 -and
		$script:launches -eq $routes + 3 -and $script:lastTarget.EndsWith( '"/work/Shared-elsewhere" /bin/bash -l' ) ) 'A read-write choice failed to open the shell in the selected share.'
	$beforeLaunches = $script:launches

	Reset-FixtureShare
	$script:onMount = { throw 'Fixture mount failed.' }
	Assert-Refused { Invoke-AgentsExplorerLaunch 'bash' $other } '*Fixture mount failed*'
	Assert-Explorer ( $script:launches -eq $beforeLaunches -and ( Get-AgentsConfigRevision ( Get-AgentsConfigPath ) ) -ceq $configRevision ) 'Failed verification launched an app or left a retriable grant in the requested settings.'

	Reset-FixtureShare
	$script:onMount = { Set-AgentsMountPhase NewExclusions }
	Assert-Refused { Invoke-AgentsExplorerLaunch 'ssh:vscode' $other } '*during verification*'
	Assert-Explorer ( $script:launches -eq $beforeLaunches ) 'A missing verification receipt allowed an app to launch.'
	Assert-Explorer ( $script:progressMessages -contains 'Applying filename exclusions to new folders.' -and $script:progressMessages -notcontains 'Opening the app...' ) 'An interrupted exclusion scan must remain visible and keep the opening phase gated.'

	Reset-FixtureShare
	$mountsBefore = $script:mounts
	$script:choice = 'read-only'
	$script:onDialog = {
		$current = Read-FixtureConfig
		$current.Folders += @{ Windows = $other; Mount = '/work/competing'; Access = 'read-write' }
		Save-SandboxConfig $current ( Get-AgentsConfigPath )
		Set-AgentsMountState Verified 'Verified competing share.' $current
	}
	Assert-Refused { Invoke-AgentsExplorerLaunch 'bash' $other } '*shared with different settings*'
	$current = Read-FixtureConfig
	Assert-Explorer ( $current.Folders.Count -eq 2 -and $current.Folders[1].Access -ceq 'read-write' -and
		$script:mounts -eq $mountsBefore -and $script:launches -eq $beforeLaunches ) 'The share dialog overrode or opened a conflicting grant.'

	foreach ( $field in 'Access', 'Mount' ) {
		Reset-FixtureShare
		$script:onProbe = {
			$current = Read-FixtureConfig
			$current.Folders[1][$field] = if ( $field -eq 'Access' ) { 'read-write' } else { '/work/changed' }
			Save-SandboxConfig $current ( Get-AgentsConfigPath )
			Set-AgentsMountState Verified 'Verified a change during launch.' $current
		}
		Assert-Refused { Invoke-AgentsExplorerLaunch 'ssh:vscode' $other } '*changed while*'
		Assert-Explorer ( $script:launches -eq $beforeLaunches ) "A competing $field change opened the original selection."
	}

	Reset-FixtureShare
	$script:missing = $true
	Assert-Refused { Invoke-AgentsExplorerLaunch 'bash' $other } '*shared as read-only*app*could not open*'
	$current = Read-FixtureConfig
	Assert-Explorer ( ( Test-AgentsLaunchPolicy $current ) -and $current.Folders[1].Access -ceq 'read-only' -and
		$script:launches -eq $beforeLaunches ) 'A missing CLI changed a verified grant or opened a shell.'
	# Explorer can be invoked between saving a removal and verifying it in WSL.
	function Start-FixtureRemoval {
		Reset-FixtureShare
		$before = Read-FixtureConfig
		$before.Folders = @( @{ Windows = $other; Mount = '/work/old'; Access = 'read-write' } )
		Save-SandboxConfig $before ( Join-Path $fixture 'last-verified.psd1' )
		$current = $before.Clone()
		$current.Folders = @()
		Save-SandboxConfig $current ( Get-AgentsConfigPath )
		Set-AgentsMountState Pending 'Applying filename exclusions to shared folders.' $null 'Exclusions'
		$script:fixtureWorker = Enter-AgentsWorker
	}

	function Stop-FixtureWorker {
		if ( $script:fixtureWorker ) {
			$script:fixtureWorker.ReleaseMutex()
			$script:fixtureWorker.Dispose()
			$script:fixtureWorker = $null
		}
	}

	$script:missing = $false
	$script:choice = $null
	$beforePrompts = $script:prompts
	$beforeMounts = $script:mounts
	$beforeLaunches = $script:launches
	Start-FixtureRemoval
	try {
		$revision = Get-AgentsConfigRevision ( Get-AgentsConfigPath )
		$receipt = Get-AgentsConfigRevision ( Get-AgentsStatePath )
		Invoke-AgentsExplorerLaunch 'bash' $other
		Assert-Explorer ( $script:prompts -eq $beforePrompts + 1 -and $script:launches -eq $beforeLaunches -and $script:mounts -eq $beforeMounts ) 'A just-removed folder must offer sharing before waiting.'
		Assert-Explorer ( ( Get-AgentsConfigRevision ( Get-AgentsConfigPath ) ) -ceq $revision -and ( Get-AgentsConfigRevision ( Get-AgentsStatePath ) ) -ceq $receipt ) 'Cancel changed the in-flight removal.'

		$script:choice = 'read-only'
		$script:cancelWait = $true
		$script:onWait = { }
		Invoke-AgentsExplorerLaunch 'bash' $other
		Assert-Explorer ( ( Get-AgentsConfigRevision ( Get-AgentsConfigPath ) ) -ceq $revision -and $script:mounts -eq $beforeMounts -and $script:launches -eq $beforeLaunches ) 'Canceling the wait must leave the removal alone.'

		$script:cancelWait = $false
		$script:onWait = {
			Assert-Explorer ( (Read-FixtureConfig).Folders.Count -eq 0 ) 'Sharing wrote a grant while the removal was running.'
			$removed = Read-FixtureConfig
			Save-SandboxConfig $removed ( Join-Path $fixture 'last-verified.psd1' )
			Set-AgentsMountState Verified 'Removal verified.' $removed
			Stop-FixtureWorker
		}
		Invoke-AgentsExplorerLaunch 'ssh:vscode' $other
		$after = Read-FixtureConfig
		Assert-Explorer ( $after.Folders.Count -eq 1 -and $after.Folders[0].Access -ceq 'read-only' -and $after.Folders[0].Windows -ceq $other ) 'Sharing after removal used the old grant or wrong access.'
		Assert-Explorer ( $script:prompts -eq $beforePrompts + 3 -and $script:mounts -eq $beforeMounts + 1 -and $script:launches -eq $beforeLaunches + 1 ) 'Deferred sharing must apply and open exactly once.'
	} finally {
		Stop-FixtureWorker
	}

	Reset-FixtureShare
	$beforePrompts = $script:prompts
	$beforeLaunches = $script:launches
	$beforeMounts = $script:mounts
	$script:fixtureWorker = Enter-AgentsWorker
	try {
		Set-AgentsMountState Pending 'Checking folder access.' $null 'Checking'
		$script:onWait = {
			$current = Read-FixtureConfig
			$current.Folders = @()
			Save-SandboxConfig $current ( Get-AgentsConfigPath )
			Save-SandboxConfig $current ( Join-Path $fixture 'last-verified.psd1' )
			Set-AgentsMountState Verified 'Folder removed.' $current
			Stop-FixtureWorker
		}
		Assert-Refused { Invoke-AgentsExplorerLaunch 'bash' $nested } '*removed from Folder access*'
		Assert-Explorer ( $script:prompts -eq $beforePrompts -and $script:mounts -eq $beforeMounts -and $script:launches -eq $beforeLaunches ) 'A covered folder removed during a wait was reopened or shared.'
	} finally {
		Stop-FixtureWorker
	}
	Reset-FixtureShare
	Set-AgentsMountState Failed 'Fixture verification interrupted.' $null
	$beforePrompts = $script:prompts
	$revision = Get-AgentsConfigRevision ( Get-AgentsConfigPath )
	Assert-Refused { Invoke-AgentsExplorerLaunch 'bash' $other } '*Retry folder check*'
	Assert-Explorer ( $script:prompts -eq $beforePrompts + 1 -and $script:launches -eq $beforeLaunches -and
		(Get-AgentsConfigRevision (Get-AgentsConfigPath)) -ceq $revision ) 'An interrupted check must give recovery instructions after consent without writing a grant.'
	Reset-FixtureShare
	$script:choice = 'read-only'
	$script:onMount = {
		$failure = [InvalidOperationException]::new('Incompatible folder helpers.')
		$failure.Data['WslExitCode'] = 76
		throw $failure
	}
	Assert-Refused { Invoke-AgentsExplorerLaunch 'bash' $other } '*Verify changes to restart agents*'
	Assert-Explorer ( (Read-FixtureConfig).Folders.Count -eq 2 -and (Test-AgentsLaunchPolicy $settings) -and -not (Test-AgentsLaunchPolicy (Read-FixtureConfig)) ) 'Explorer must preserve the approved request for explicit helper upgrade without granting access yet.'
	Reset-FixtureShare
	$queuedPath = Join-Path $fixture 'queued-folder-policy.sha256'
	$background = [IO.Directory]::CreateDirectory((Join-Path $fixture 'Background')).FullName
	$request = Read-FixtureConfig
	$request.Folders += @{ Windows = $background; Mount = '/work/background'; Access = 'read-only' }
	Save-SandboxConfig $request ( Get-AgentsConfigPath )
	Write-AgentsAtomicText $queuedPath ( Get-AgentsPolicyHash $request )
	$beforeMounts = $script:mounts
	$beforeLaunches = $script:launches
	$script:onProbe = {
		$probe = [PowerShell]::Create()
		try {
			# A second Explorer command runs on a different thread/process.
			[void]$probe.AddScript({
				param($name)
				$turn = [Threading.Mutex]::new($false, $name)
				try {
					$acquired = $turn.WaitOne(0)
					if ( $acquired ) { $turn.ReleaseMutex() }
					return $acquired
				} finally { $turn.Dispose() }
			}).AddArgument(((Get-AgentsWorkerMutexName) + '.ExplorerTurn'))
			Assert-Explorer (-not $probe.Invoke()[0]) 'A second foreground share could interrupt the first app handoff.'
		} finally { $probe.Dispose() }
	}
	$script:fixtureWorker = Enter-AgentsWorker
	try {
		$script:onWait = {
			Assert-Explorer (Test-AgentsExplorerPriority) 'The waiting Explorer request was invisible to the scheduler.'
			Stop-FixtureWorker
		}
		Invoke-AgentsExplorerLaunch 'ssh:vscode' $other
	} finally { Stop-FixtureWorker }
	$current = Read-FixtureConfig
	$effective = Get-AgentsVerifiedLaunchConfig $current
	Assert-Explorer ( $current.Folders.Count -eq 3 -and $effective.Folders.Count -eq 2 -and (Get-AgentsExplorerWorkspace $effective $other) -ceq $script:expectedTarget -and
		-not (Get-AgentsExplorerWorkspace $effective $background -AllowUnshared) -and (Test-AgentsQueuedPolicy $queuedPath (Get-AgentsPolicyHash $current)) ) 'Explorer should mount its selected folder first and preserve unrelated queued additions.'
	Assert-Explorer ( $script:mounts -eq ($beforeMounts + 1) -and $script:launches -eq ($beforeLaunches + 1) -and -not (Test-AgentsExplorerPriority) ) 'A priority request must launch once and clear its reservation.'

	# Clicking a folder already covered by an approved pending addition also
	# moves only that share forward. The same saved request remains on disk.
	Reset-FixtureShare
	$request.Folders += @{ Windows = $other; Mount = $script:expectedTarget; Access = 'read-only' }
	Save-SandboxConfig $request ( Get-AgentsConfigPath )
	Write-AgentsAtomicText $queuedPath ( Get-AgentsPolicyHash $request )
	$revision = Get-AgentsConfigRevision (Get-AgentsConfigPath)
	$beforePrompts = $script:prompts
	Invoke-AgentsExplorerLaunch 'bash' $other
	Assert-Explorer ( $script:prompts -eq $beforePrompts -and $revision -ceq (Get-AgentsConfigRevision (Get-AgentsConfigPath)) -and
		(Get-AgentsVerifiedLaunchConfig (Read-FixtureConfig)).Folders.Count -eq 2 ) 'Prioritizing a saved share should use the existing approval and skip the other queued directory.'

	$current = Read-FixtureConfig
	$current.Folders[0].Access = 'read-write'
	Save-SandboxConfig $current (Get-AgentsConfigPath)
	Write-AgentsAtomicText $queuedPath (Get-AgentsPolicyHash $current)
	Assert-Explorer (-not (Get-AgentsVerifiedLaunchConfig $current)) 'A queued permission change must never allow launching against a prior subset.'

	$leases = @((New-AgentsExplorerPriority), (New-AgentsExplorerPriority))
	$leases[0].Dispose()
	Assert-Explorer (Test-AgentsExplorerPriority) 'Closing one Explorer request released a concurrent reservation.'
	$leases[1].Dispose()
	Assert-Explorer (-not (Test-AgentsExplorerPriority)) 'The last completed request left a stale priority reservation.'

	$hash = Get-AgentsPolicyHash $current
	$stale = Get-AgentsPolicyHash $settings
	Assert-Explorer (-not (Set-AgentsQueuedPolicy (Get-AgentsConfigPath) $stale)) 'An old worker replaced a newer queue approval.'
	$markerRevision = Get-AgentsConfigRevision $queuedPath
	Write-AgentsAtomicText $queuedPath ($stale + [Environment]::NewLine + $hash)
	Assert-Explorer ((Test-AgentsQueuedPolicy $queuedPath $hash) -and (Test-AgentsQueuedPolicy $queuedPath $stale)) 'Both sides of an interrupted settings write must remain eligible to resume.'
	Assert-Explorer (-not (Clear-AgentsQueuedPolicy (Get-AgentsConfigPath) $hash -MarkerRevision $markerRevision)) 'An old window erased a newer queue marker.'
	Assert-Explorer ((Clear-AgentsQueuedPolicy (Get-AgentsConfigPath) $hash) -and -not [IO.File]::Exists($queuedPath)) 'The verified queue marker was not consumed.'
	# A more recent dropdown edit can interrupt even an Explorer-initiated scan.
	foreach ( $changeTarget in $false, $true ) {
		Reset-FixtureShare
		$beforeLaunches = $script:launches
		$beforePrompts = $script:prompts
		$script:onMount = {
			$updated = Read-FixtureConfig
			$index = if ( $changeTarget ) { 1 } else { 0 }
			$updated.Folders[$index].Access = 'read-write'
			Save-SandboxConfig $updated (Get-AgentsConfigPath) -RequestFolderUpdate
			$failure = [InvalidOperationException]::new('Private scan yielded.')
			$failure.Data['WslExitCode'] = 78
			throw $failure
		}
		if ( $changeTarget ) {
			Assert-Refused { Invoke-AgentsExplorerLaunch 'bash' $other } '*Access for this folder changed*'
			Assert-Explorer ($script:launches -eq $beforeLaunches) 'Explorer opened a share whose requested access had changed.'
		} else {
			$script:onWait = {
				Assert-Explorer (-not (Test-AgentsExplorerPriority) -and -not (Test-AgentsWorkerActive)) 'Deferred Explorer launch prevented the newer edit from running.'
				$updated = Read-FixtureConfig
				Assert-Explorer ($updated.Folders.Count -eq 2 -and $updated.Folders[0].Access -ceq 'read-write') 'Yield erased the newer request or the deferred share.'
				Save-SandboxConfig $updated (Join-Path $fixture 'last-verified.psd1')
				Set-AgentsMountState Verified 'Newer edit and deferred share verified.' $updated
			}
			Invoke-AgentsExplorerLaunch 'bash' $other
			Assert-Explorer ($script:launches -eq $beforeLaunches + 1 -and $script:prompts -eq $beforePrompts + 1) 'The resumed Explorer request should open once without asking twice.'
		}
	}
	# Explorer can launch VS Code before Home. Include a verified share outside
	# the selected folder, but never a read-only or still-queued addition.
	Reset-FixtureShare
	$script:expectedTarget = $linux
	$current = Read-FixtureConfig
	$current.Folders += @{ Windows = $other; Mount = '/work/other'; Access = 'read-write' }
	Save-SandboxConfig $current ( Join-Path $fixture 'last-verified.psd1' )
	Set-AgentsMountState Verified 'Verified writable share.' $current
	$current.Folders += @{ Windows = $background; Mount = '/work/background'; Access = 'read-write' }
	Save-SandboxConfig $current ( Get-AgentsConfigPath )
	Write-AgentsAtomicText $queuedPath ( Get-AgentsPolicyHash $current )
	$beforePlans = $script:codePlans.Count
	Invoke-AgentsExplorerLaunch 'ssh:vscode' $nested
	Assert-Explorer ( $script:codePlans.Count -eq $beforePlans + 1 -and $script:lastTarget -ceq $linux -and
		( $script:codePlans[-1].writeRoots -join '|' ) -ceq '/work/other' ) 'Explorer did not send exactly the verified writable roots.'

	$beforeLaunches = $script:launches
	$script:onPrepare = { Set-AgentsMountState Failed 'Receipt lost while preparing VS Code.' $null }
	Assert-Refused { Invoke-AgentsExplorerLaunch 'ssh:vscode' $nested } '*changed while*'
	Assert-Explorer ( $script:codePlans.Count -eq $beforePlans + 2 -and $script:launches -eq $beforeLaunches ) 'VS Code opened after the verification receipt was lost.'
	Write-Output "PASS  $routes Explorer routes, VS Code permissions, foreground folder priority, handoff, cancellation, queued permissions and concurrent settings changes."
} finally {
	if ( [IO.Directory]::Exists( $fixture ) -and [IO.Directory]::GetParent( $fixture ).FullName.TrimEnd( '\' ) -eq $parent.TrimEnd( '\' ) ) {
		[IO.Directory]::Delete( $fixture, $true )
	}
}
