# Built-in launch routes and availability checks use a private settings directory and an inert probe.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Apply.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Apps.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.AppLauncher.ps1')

function Assert-AppCheck ($Condition, [string]$Message) {
	if ( -not $Condition ) {
		throw $Message
	}
}

function Assert-AppError ([scriptblock]$Action, [string]$Pattern) {

	$failure = ''

	try {
		& $Action
	} catch {
		$failure = $_.Exception.Message
	}
	Assert-AppCheck ($failure -match $Pattern) "Expected an error matching '$Pattern'. Got '$failure'."
}

function Get-AgentsConfigPath { $script:configPath }

function Get-AgentsOwner ($Config) { @{ Id = '{79ac15f5-6401-4570-9256-f3106167a90f}' } }

function Test-UiNativeAntigravity { return $script:nativeEnabled }

function Test-UiSshEnrolled ([string]$App) { return $script:enrolledApps -ccontains $App }

function Get-AgentsClaudeDesktopState { 'Missing' }

function Test-UiCanLaunch { Test-AgentsLaunchPolicy $script:config }

function Refresh-UiHomeApps { $script:refreshCalls++ }

function Start-AgentsAppProbe ([string[]]$Commands) {

	$script:probeStarts++

	if ( $script:failProbeStart ) {
		throw 'Fixture unavailable.'
	}
	$process = [pscustomobject]@{ HasExited = $false; ExitCode = 0; Killed = $false; Disposed = $false }
	$process | Add-Member ScriptMethod Kill { $this.Killed = $true; $this.HasExited = $true }
	$process | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
	$script:stdout = [Threading.Tasks.TaskCompletionSource[string]]::new()
	$script:stderr = [Threading.Tasks.TaskCompletionSource[string]]::new()

	return @{
		Commands = $Commands; Process = $process; Output = $script:stdout.Task; Error = $script:stderr.Task
		Clock    = @{ Elapsed = [TimeSpan]::Zero }
	}
}

function Complete-AppProbe ([string]$Json, [int]$ExitCode = 0, [string]$ErrorText = '') {

	$process           = $script:homeProbe.Process
	$process.HasExited = $true
	$process.ExitCode  = $ExitCode
	$script:stdout.SetResult($Json)
	$script:stderr.SetResult($ErrorText)
	Update-UiAppProbe
	Assert-AppCheck ($process.Disposed -and -not $process.Killed) 'A completed process was not released normally.'
}

function Get-TestShortcut ([string]$Name) {
	Get-UiHomeApps | Where-Object Name -CEQ $Name
}

$tempParent  = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$fixtureName = 'agentswsl-apps-test-' + [guid]::NewGuid().ToString('N')
$fixturePath = Join-Path $tempParent $fixtureName
[void][IO.Directory]::CreateDirectory($fixturePath)

try {
	$script:nativeEnabled = $false
	$script:enrolledApps  = @()
	$script:configPath    = Join-Path $fixturePath 'settings.psd1'
	$script:config        = @{
		InboxWindows = (Join-Path $fixturePath 'inbox'); InboxMount = '/dump'
		Folders      = @(@{ Windows = (Join-Path $fixturePath 'project'); Mount = '/work/project'; Access = 'read-only' })
		Headless     = $false
		HiddenGlobs  = @('*.key'); ProtectedWindowsPaths = @(); ExtraSetting = 'preserved'
	}
	Save-SandboxConfig $script:config $script:configPath
	Set-AgentsMountState 'Verified' 'Fixture verified.' $script:config
	$policy          = Get-AgentsPolicyHash $script:config
	$receiptRevision = Get-AgentsConfigRevision (Get-AgentsStatePath)
	Assert-AppCheck (Test-UiCanLaunch) 'The verified fixture did not authorize launch.'
	$script:t3DesktopState = 'Missing'
	$names = (Get-UiHomeApps).Name | Sort-Object
	Assert-AppCheck (($names -join ',') -ceq 'Antigravity,Antigravity CLI,Claude Code,Claude desktop,Codex,Grok,Grok Build,OpenCode,Shell,T3 Code') 'Optional apps should be discoverable before setup.'
	$missingDesktop = Get-TestShortcut 'Claude desktop'
	Assert-AppCheck ((Get-TestShortcut 'T3 Code').SetupAction -ceq 'T3Guide') 'Missing T3 should offer its own download and help.'
	$script:t3DesktopState = 'Installed'
	Assert-AppCheck ((Get-TestShortcut 'T3 Code').SetupAction -ceq 'EnrollT3') 'T3 needs its own SSH identity.'
	$script:enrolledApps = @('t3')
	Assert-AppCheck ((Get-TestShortcut 'T3 Code').Available -and -not (Get-TestShortcut 'Claude desktop').Available) 'SSH enrollment must be per client.'
	$script:t3DesktopState = 'Missing'
	Assert-AppCheck (-not (Get-TestShortcut 'T3 Code').Available) 'An old SSH identity cannot launch a missing T3 desktop.'
	$script:enrolledApps = @()
	Assert-AppCheck ((Get-AgentsGuestAppArguments 'opencode') -ceq ' /usr/bin/env -S "PATH=${PATH}:${HOME}/.opencode/bin:${HOME}/.local/bin opencode"') 'OpenCode must resolve inside the guest, in discovery order.'
	Assert-AppCheck ($missingDesktop.Missing -and $missingDesktop.SetupAction -ceq 'DesktopGuide' -and -not $missingDesktop.Available -and -not $missingDesktop.SetupStatus) 'A missing Windows app offers setup without an extra caption.'
	$unknownCli = Get-TestShortcut 'Claude Code'
	Assert-AppCheck ($null -eq $unknownCli.Available -and -not $unknownCli.Missing -and -not $unknownCli.SetupAction) 'Unknown inventory must not report a missing CLI.'
	$script:claudeDesktopState = 'Unknown'
	$unknownDesktop            = Get-TestShortcut 'Claude desktop'
	Assert-AppCheck ($unknownDesktop.SetupStatus -match 'Could not check' -and -not $unknownDesktop.SetupAction -and -not $unknownDesktop.Missing) 'A Windows inventory failure should offer a retry.'
	$script:claudeDesktopState = 'Incompatible'
	$incompatibleDesktop       = Get-TestShortcut 'Claude desktop'
	Assert-AppCheck ($incompatibleDesktop.SetupStatus -match 'OpenSSH' -and -not $incompatibleDesktop.Missing) 'An incompatible Windows client should remain visible with its prerequisites.'
	$script:claudeDesktopState = 'Installed'
	$unenrolledDesktop         = Get-TestShortcut 'Claude desktop'
	Assert-AppCheck ($unenrolledDesktop.SetupAction -ceq 'EnrollDesktop' -and -not $unenrolledDesktop.Missing) 'An installed but unenrolled desktop client must offer SSH setup.'
	$script:enrolledApps = @('claude')
	Assert-AppCheck ((Get-TestShortcut 'Claude desktop').Available -and -not (Get-TestShortcut 'Claude desktop').SetupAction) 'Enrolled Claude should be launchable.'
	$script:claudeDesktopState = 'Missing'
	Assert-AppCheck (-not (Get-TestShortcut 'Claude desktop').Available) 'An old SSH identity cannot make an uninstalled desktop app available.'
	$script:enrolledApps = @()
	Assert-AppCheck ((Get-TestShortcut 'Antigravity').Section -ceq 'IDE') 'The Linux editor should start in the IDE section.'
	$script:nativeEnabled = $true
	Assert-AppCheck ((@(Get-UiHomeApps | Where-Object Section -CEQ 'IDE over SSH').Name -join ',') -ceq 'Antigravity,Claude desktop,T3 Code') 'The SSH section should include Claude and T3 setup alongside the enrolled Antigravity editor.'
	Assert-AppCheck ((Get-TestShortcut 'Codex').Section -ceq 'CLI') 'The managed Codex launcher opens the CLI.'
	$script:enrolledApps = @('grok-build', 'codex', 'vscode')
	$routes              = @((Get-UiHomeApps | Where-Object Section -ceq 'IDE over SSH').Command)

	foreach ( $route in 'ssh:grok-build', 'ssh:vscode', 'ssh:codex', 'antigravity' ) {
		Assert-AppCheck (@($routes | Where-Object { $_ -ceq $route }).Count -eq 1) "Missing or duplicate native route $route"
	}
	Assert-AppCheck ((Get-TestShortcut 'Codex').Command -ceq 'codex' -and @((Get-UiAppCommands) | Where-Object { $_ -clike 'ssh:*' }).Count -eq 0) 'SSH routes must stay separate from the Linux inventory'
	$script:enrolledApps  = @()
	$script:nativeEnabled = $false
	$builtIns             = @(Get-AgentsBuiltInApps)
	Assert-AppCheck (((($builtIns | Where-Object Kind -CEQ 'IDE').Name | Sort-Object) -join ',') -ceq 'Antigravity,Grok Build') 'The two editors belong in the IDE group.'
	Assert-AppCheck (((($builtIns | Where-Object Kind -CEQ 'CLI').Name | Sort-Object) -join ',') -ceq 'Antigravity CLI,Codex,Grok,OpenCode,Shell') 'Terminal apps belong in the CLI group.'
	$script:config.EditorWorkspaces = @{ vscode = '/work/project'; claude = '/home/agent/Project name' }
	Assert-AppCheck ((Get-AgentsRemoteWorkspace $script:config 'vscode') -ceq '/work/project' -and
		(Get-AgentsRemoteWorkspace $script:config 'antigravity') -ceq '/home/agent/Antigravity') 'Each editor must remember its own SSH workspace.'
	Assert-AppCheck ((Get-AgentsPolicyHash $script:config) -ceq $policy -and (Get-AgentsConfigRevision (Get-AgentsStatePath)) -ceq $receiptRevision) 'A workspace choice changed folder permissions.'

	foreach ( $path in @('relative', 'C:\fixture', '//host/folder', '/a/../b', '/a\b', "/path`nnext") ) {
		Assert-AppError { Get-AgentsWorkspacePath $path } 'absolute Linux folder'
	}

	$script:probeStarts    = $script:refreshCalls = 0
	$script:failProbeStart = $false
	$script:homeReady      = $true
	$script:form           = @{ Visible = $true }
	$script:tabs           = @{ SelectedTab = @{ Name = 'Home' } }
	$script:guideTargets   = @()
	$script:setupErrors    = @()

	function Start-Process ($FilePath) { $script:guideTargets += $FilePath }

	function Show-UiError ($Message) { $script:setupErrors += $Message }
	$script:protectionState = 'Checking'

	function Begin-UiProtectionMonitor { param([switch]$Retry) }
	$script:fixtureProtection = $false

	function Test-UiProtectionReady { return $script:fixtureProtection }

	function Start-UiBackgroundProcess ($Program, $Arguments) {

		$script:fixtureCliStarts++
		Assert-AppCheck ($Program -like '*\wsl.exe' -and $Arguments.StartsWith('--distribution-id {79ac15f5-6401-4570-9256-f3106167a90f} -u agent --cd /home/agent --exec /usr/local/bin/agentswsl-launch /usr/bin/python3 -I -B')) 'Install must use the owned distro, unprivileged user and protected launch wrapper.'

		return @{ Process = 'fixture worker' }
	}
	$script:fixtureCliStarts = 0
	Invoke-UiAppSetup 'T3Guide'
	Invoke-UiAppSetup 'T3Install'
	Invoke-UiAppSetup 'OpenCodeGuide'
	Assert-AppCheck (($script:guideTargets -join ',') -ceq 'https://t3.codes/docs/remote-access#desktop-managed-ssh,https://t3.codes/download,https://opencode.ai/docs/cli/') 'Optional setup must route to the correct vendor.'
	$script:guideTargets = @()
	Invoke-UiAppSetup 'OpenCodeInstall'
	Assert-AppCheck ($script:pendingAppSetup.Action -ceq 'OpenCodeInstall') 'OpenCode cannot install before protection is ready.'
	Invoke-UiAppSetup 'CliGuide'
	Invoke-UiAppSetup 'DesktopGuide'
	Invoke-UiAppSetup 'DesktopInstall'
	Invoke-UiAppSetup 'CliInstall'
	Invoke-UiAppSetup 'EnrollDesktop'
	Assert-AppCheck (($script:guideTargets -join ',') -ceq 'https://code.claude.com/docs/en/setup,https://code.claude.com/docs/en/desktop,https://claude.ai/api/desktop/win32/x64/setup/latest/redirect' -and $script:setupErrors.Count -eq 0 -and $script:pendingAppSetup.Action -ceq 'EnrollDesktop' -and $script:fixtureCliStarts -eq 0 -and $null -eq $script:desktopEnrollment) 'Info and Windows Install must use their distinct vendor destinations. Linux setup and enrollment wait for protection.'
	$script:pendingAppSetup   = $null
	$script:protectionState   = 'Ready'
	$script:fixtureProtection = $true
	function Start-UiOpenCodeInstall { $script:softwareJob = @{ Action = 'OpenCodeCheck' } }
	Invoke-UiAppSetup 'OpenCodeInstall'
	Assert-AppCheck ((Get-TestShortcut 'OpenCode').SetupStatus -match 'OpenCode' -and -not (Get-TestShortcut 'OpenCode').Available) 'Keep OpenCode disabled while checking the installer.'
	$script:softwareJob = $null
	Invoke-UiAppSetup 'CliInstall'
	Invoke-UiAppSetup 'CliInstall'
	Assert-AppCheck ($script:fixtureCliStarts -eq 1 -and (Get-TestShortcut 'Claude Code').SetupStatus -match 'Installing' -and -not (Get-TestShortcut 'Claude Code').SetupAction) 'Linux Install must start once and display progress.'
	$script:claudeCliInstall = $null
	$finished                = [Threading.Tasks.TaskCompletionSource[string]]::new()
	$finished.SetResult('')
	$worker = [pscustomobject]@{ HasExited = $true; ExitCode = 1; Disposed = $false }
	$worker | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
	$script:desktopEnrollment = @{ Client = 'claude'; Process = $worker; Errors = $finished.Task; Output = $finished.Task }
	Assert-AppCheck (-not (Get-TestShortcut 'Claude desktop').Missing) 'An active SSH setup must remain visible.'
	Update-UiDesktopEnrollment
	Assert-AppCheck ($worker.Disposed -and $null -eq $script:desktopEnrollment -and $script:desktopEnrollmentErrors.claude -match 'try again') 'A failed enrollment must free the worker and keep the setup action recoverable.'
	$script:desktopEnrollmentErrors.Clear()
	& {
		function Set-UiLaunchAvailability {}
		function Show-AgentsT3Connection ($Path) { $script:shownFolder = $Path }
		$script:shownFolder = ''
		$path = '/home/agent/Project ' + [char]0x03B1
		$reader = [Threading.Tasks.TaskCompletionSource[string]]::new()
		$process = [pscustomobject]@{ HasExited = $true; ExitCode = 0; Disposed = $false }
		$process | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
		$script:editorLaunchJobs['ssh:t3'] = @{ Process = $process; Output = $reader.Task; Readers = @() }
		Update-UiEditorLaunchJobs
		Assert-AppCheck (-not $process.Disposed -and -not $script:shownFolder) 'The UI discarded the handoff before the pipe reader finished.'
		$reader.SetResult('T3Path:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($path)))
		Update-UiEditorLaunchJobs
		Assert-AppCheck ($process.Disposed -and $script:shownFolder -ceq $path -and -not $script:editorLaunchJobs.Count) 'The T3 picker lost the selected Linux folder.'
	}
	Update-UiAppProbe
	Assert-AppCheck ($null -eq $script:homeProbe) 'Just opening Home started Linux inventory.'
	Assert-AppCheck (Wait-UiOptionalCliInventory 'opencode' 'fixture-revision') 'Opening a cold optional CLI must start inventory.'
	Assert-AppCheck (Wait-UiOptionalCliInventory 'claude' '') 'A second optional CLI should share the same probe.'
	Assert-AppCheck ($script:pendingSshLaunches.opencode.WorkspaceRevision -ceq 'fixture-revision' -and
		$script:pendingSshLaunches.opencode.PolicyHash -ceq $policy) 'Inventory must preserve the workspace and policy.'
	Update-UiAppProbe
	Assert-AppCheck ($script:homeProbe.Commands.Count -eq 8 -and $script:homeProbe.Commands -ccontains 'opencode' -and $script:homeProbe.Commands -ccontains 'claude' -and $script:homeProbe.Commands -ccontains 'bash' -and $script:homeProbe.Commands -cnotcontains 'cursor') 'Initial discovery did not resolve the eight Linux app commands.'
	Start-UiAppCheck
	Update-UiAppProbe
	Assert-AppCheck ($script:probeStarts -eq 1 -and $null -eq (Get-TestShortcut 'Codex').Available) 'An in-flight check ran twice or exposed premature availability.'
	Complete-AppProbe '{"profileIssues":{},"available":["grok-build","bash"]}'
	Assert-AppCheck (-not $script:pendingSshLaunches.Count) 'A missing CLI must not open a failed terminal or launch after a later install.'
	$missingCli = Get-TestShortcut 'Claude Code'
	Assert-AppCheck ((Get-TestShortcut 'OpenCode').SetupAction -ceq 'OpenCodeGuide' -and (Get-TestShortcut 'OpenCode').Missing) 'Only confirmed missing OpenCode should offer installation.'
	Assert-AppCheck ($missingCli.Missing -and $missingCli.SetupAction -ceq 'CliGuide' -and -not $missingCli.SetupStatus) 'Confirmed missing Claude Code offers installation and guidance without a caption.'
	Assert-AppCheck ((Get-TestShortcut 'Codex').Missing -and -not (Get-TestShortcut 'Shell').Missing -and (Get-TestShortcut 'Grok Build').Available) 'The completed inventory failed to distinguish missing and installed commands.'
	$script:pendingAppSetup = @{ Action = 'CliInstall' }
	Assert-AppCheck (-not (Get-TestShortcut 'Claude Code').Missing) 'A queued installation must remain visible.'
	$script:pendingAppSetup  = $null
	$script:claudeCliInstall = @{ Process = 'fixture worker' }
	Assert-AppCheck (-not (Get-TestShortcut 'Claude Code').Missing) 'An active installation must remain visible.'
	$script:claudeCliInstall      = $null
	$script:claudeCliInstallError = 'Install failed. Try again.'
	Assert-AppCheck (-not (Get-TestShortcut 'Claude Code').Missing) 'A failed installation must remain visible for retry.'
	$script:claudeCliInstallError = ''
	[void]$script:homeChecked.Remove('opencode')
	Assert-AppCheck (Wait-UiOptionalCliInventory 'opencode' 'second-revision') 'The first cold click should wait for a fresh inventory.'
	Complete-AppProbe '{"profileIssues":{},"available":"incomplete"}'
	Assert-AppCheck ($script:homeCheckFailed -and -not $script:pendingSshLaunches.Count) 'A failed check must cancel the pending launch.'
	Assert-AppCheck (Wait-UiOptionalCliInventory 'opencode' 'second-revision') 'Clicking again should retry inventory before launching.'
	Complete-AppProbe '{"profileIssues":{"grok-build":"Cannot write /home/agent/.config/Cursor."},"available":["grok-build","antigravity","codex","opencode"],"managedOpenCode":true}'
	Assert-AppCheck ($script:pendingSshLaunches.opencode.WorkspaceRevision -ceq 'second-revision' -and
		(Get-TestShortcut 'OpenCode').Available -and -not (Wait-UiOptionalCliInventory 'opencode' 'second-revision')) 'The installed CLI should resume without a second check.'
	$script:pendingSshLaunches.Clear()
	Assert-AppCheck ($script:homeProfileIssues['grok-build'] -match '/home/agent/.config/Cursor' -and -not (Get-TestShortcut 'Grok Build').Missing -and -not $script:homeProfileIssues.ContainsKey('antigravity') -and (Get-TestShortcut 'Codex').Available) 'An editor that needs repair must remain visible and keep its diagnostic.'
	Start-UiAppCheck
	Complete-AppProbe '{"profileIssues":{},"available":["grok-build","antigravity","codex"]}'
	Assert-AppCheck ($script:homeProfileIssues.Count -eq 0 -and (Get-TestShortcut 'Grok Build').Available) 'Refresh did not clear the repaired editor state.'
	Start-UiAppCheck
	Assert-AppCheck ((Get-TestShortcut 'Grok Build').Available) 'Checking cleared the previous inventory while refreshing.'
	$lastAvailable = $script:homeAvailable
	Complete-AppProbe '{"profileIssues":{},"available":["codex","unrequested"]}'
	Assert-AppCheck ($script:homeCheckFailed -and $script:homeCheckMessage -match 'last app list.*unexpected' -and
		[object]::ReferenceEquals($lastAvailable, $script:homeAvailable) -and (Get-TestShortcut 'Grok Build').Available) 'An invalid reply must retain the complete previous snapshot and label it stale.'
	Start-UiAppCheck
	Complete-AppProbe '{"profileIssues":{"claude":"invalid profile key"},"available":["bash"]}'
	Assert-AppCheck ([object]::ReferenceEquals($lastAvailable, $script:homeAvailable) -and -not (Get-TestShortcut 'Shell').Available) 'A partially validated list must never replace the previous inventory.'
	Start-UiAppCheck
	Complete-AppProbe '{"profileIssues":{},"available":"incomplete"}'
	Assert-AppCheck ($script:homeCheckMessage -match 'incomplete') 'Malformed response shape was accepted.'
	Start-UiAppCheck
	Complete-AppProbe '' 1 'fixture transport error'
	Assert-AppCheck ((Get-TestShortcut 'Claude Code').SetupAction -ceq 'CliGuide' -and $script:homeCheckFailed) 'Refresh failure lost the last confirmed setup action.'
	Assert-AppCheck ($script:homeCheckMessage -match 'fixture transport error') 'The lookup error disappeared before it could be displayed.'
	$script:failProbeStart = $true
	Start-UiAppCheck
	Assert-AppCheck ($null -eq $script:homeProbe -and $script:homeCheckMessage -match 'Fixture unavailable') 'Failed startup left a stale running state.'
	$script:failProbeStart = $false
	Start-UiAppCheck
	$expired                        = $script:homeProbe.Process
	$script:homeProbe.Clock.Elapsed = [TimeSpan]::FromSeconds(46)
	Update-UiAppProbe
	Assert-AppCheck ($expired.Killed -and $expired.Disposed -and $null -eq $script:homeProbe -and $script:homeCheckMessage -match 'timed out') 'Timeout did not cancel the stalled check.'
	Start-UiAppCheck
	Complete-AppProbe '{"profileIssues":{},"available":["codex"]}'
	Assert-AppCheck ((Get-TestShortcut 'Codex').Available -and -not $script:homeCheckMessage -and -not $script:homeCheckFailed) 'Refresh did not recover from lookup failures.'

	$script:enrolledApps = @('vscode')
	$script:config['KeepWarm'] = $true
	$startsBeforeEnrollment = $script:probeStarts
	Update-UiAppProbe
	Assert-AppCheck ($script:probeStarts -eq $startsBeforeEnrollment + 1 -and $script:homeCheckKey.Contains('ssh:vscode') -and $script:homeProbe.Commands -cnotcontains 'ssh:vscode') 'Enrolling a Windows client while Home is open must refresh the tiles without asking Linux to locate a Windows app.'
	Complete-AppProbe '{"profileIssues":{},"available":["codex"]}'

	Start-UiAppCheck
	$pending = $script:homeProbe.Process
	$script:config.Folders[0].Access = 'read-write'
	$script:homeReady = Test-UiCanLaunch
	$started          = $script:probeStarts
	Update-UiAppProbe
	Start-UiAppCheck
	Assert-AppCheck (-not $script:homeReady -and $pending.Killed -and $pending.Disposed -and $script:probeStarts -eq $started) 'Unverified folder access allowed a probe to continue or restart.'
	Write-Output 'PASS  Remote workspace selection, command validation, launch receipt, availability and probe recovery.'
} finally {
	Stop-UiAppProbe
	$resolved = (Resolve-Path -LiteralPath $fixturePath).ProviderPath

	if ( [IO.Path]::GetDirectoryName($resolved) -ne $tempParent -or [IO.Path]::GetFileName($resolved) -cne $fixtureName ) {
		throw 'Unexpected app test directory.'
	}
	Remove-Item -LiteralPath $resolved -Recurse -Force
}
