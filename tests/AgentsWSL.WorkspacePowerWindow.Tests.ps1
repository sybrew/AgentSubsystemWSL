# Exercise Home power dispatch, completion and the regular Home/tray readiness timer.
# Only worker transport, UI presentation and guest probes are replaced.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Policy.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')

function Assert-PowerWindow ([bool]$Condition, [string]$Message) {
	if ( -not $Condition ) { throw $Message }
}

function Test-UiExternalWorker { return $script:externalWorker }
function Test-UiCanLaunch { return -not $script:workspacePowerJob }
function Test-UiProtectionReady { return $false }
function Set-UiLaunchAvailability ([bool]$Ready) {}
function Update-UiAvailability {}
function Update-UiProtectionMonitor {}
function Stop-UiVmInventory {}
function Stop-AgentsTelemetry { param([switch]$KeepHistory) }
function Stop-UiAppProbe { $script:homeProbe = $null }
function Stop-UiProtectionMonitor {
	$script:protectionProcess = $null
	$script:protectionState = 'Idle'
}
function Begin-UiProtectionMonitor {
	param([switch]$Retry, [guid]$RegistrationId = [guid]::Empty)
	$script:checks.Add($RegistrationId)
	if ( $script:monitorUnavailable ) { return }
	$script:protectionProcess = @{ Fixture = $true }
	$script:protectionState = 'Checking'
}
function Confirm-UiAction ($Message, $Title) {
	$script:prompts.Add([string]$Title)
	if ( $script:startExternalDuringPrompt ) { $script:externalWorker = $true }
	return $script:confirmPower
}
function Set-UiStatus ($Message, $Kind) {
	$script:lastFeedback = @{ Message = $Message; Kind = $Kind }
}
function Show-UiError ($Message, $Failure, $Operation) {
	Set-UiStatus $Message 'Error'
}
function Close-UiEditorLaunchJob ($Job) { $script:closedWorkers++ }
function Start-UiBackgroundProcess ($Program, $Arguments) {
	Assert-PowerWindow ($Program.EndsWith('\powershell.exe') -and $Arguments -match '-WorkspacePower (Start|Stop|Restart)$') 'The UI tried to run an unexpected process.'
	$script:actions.Add($Matches[1])
	$script:standardOutput = [Threading.Tasks.TaskCompletionSource[string]]::new()
	$script:standardError = [Threading.Tasks.TaskCompletionSource[string]]::new()
	return @{
		Process = [pscustomobject]@{ HasExited = $false; ExitCode = 0 }
		Output  = $script:standardOutput.Task
		Errors  = $script:standardError.Task
	}
}
function Complete-PowerWorker ([int]$ExitCode, [string]$OutputText = '', [string]$ErrorText = '') {
	$script:workspacePowerJob.Process.ExitCode = $ExitCode
	$script:workspacePowerJob.Process.HasExited = $true
	$script:standardOutput.SetResult($OutputText)
	# Even an exited process must finish draining both redirected streams.
	Update-UiWorkspacePower
	Assert-PowerWindow ($null -ne $script:workspacePowerJob) 'Power worker completed before stderr was drained.'
	$script:standardError.SetResult($ErrorText)
	Update-UiWorkspacePower
	Assert-PowerWindow ($null -eq $script:workspacePowerJob) 'Completed power worker was not released.'
}

$script:actions = [Collections.Generic.List[string]]::new()
$script:prompts = [Collections.Generic.List[string]]::new()
$script:checks = [Collections.Generic.List[guid]]::new()
$script:closedWorkers = 0
$script:config = @{ KeepWarm = $true }
$script:form = @{ Visible = $true; WindowState = 'Normal' }
$script:tabs = @{ SelectedTab = @{ Name = 'Home' } }
$script:tray = @{ ContextMenuStrip = @{ Visible = $false } }
$script:lastFeedback = @{}
$script:homeReady = $true
$script:protectionState = 'Idle'
$script:protectionProcess = $null
$script:externalWorker = $script:startExternalDuringPrompt = $script:confirmPower = $false
$script:monitorUnavailable = $false
$script:vmObserved = 'Unknown'
$script:pendingFolderMounts = @()
$script:displayedPendingMounts = ''
$script:pendingSshLaunches = $script:editorLaunchJobs = @{}
$script:wslShutdownJob = $script:mountBusy = $script:mountProcess = $null
$script:waitingForExplorer = $script:mountChangeQueued = $false
$script:softwareBatch = $script:softwareDeferredAction = $script:softwareJob = $null
$script:displayModeJob = $script:pendingAppSetup = $script:desktopEnrollment = $script:claudeCliInstall = $null
$script:homeProbe = $null

Invoke-UiWorkspacePower Restart
Assert-PowerWindow ($script:actions.Count -eq 0 -and $script:prompts.Count -eq 0) 'Unknown state allowed an action.'
$script:vmObserved = 'Online'
Invoke-UiWorkspacePower Stop
Assert-PowerWindow ($script:actions.Count -eq 0 -and $script:prompts.Count -eq 1 -and -not $script:workspaceAutoStartPaused) 'Cancel changed the running workspace.'
$script:confirmPower = $true
$script:startExternalDuringPrompt = $true
Invoke-UiWorkspacePower Restart
Assert-PowerWindow ($script:actions.Count -eq 0 -and (Get-UiWorkspacePowerState) -ceq 'Busy') 'A worker arriving during confirmation was ignored.'
$script:startExternalDuringPrompt = $script:externalWorker = $false
$script:softwareJob = @{ Action = 'Install' }
Invoke-UiWorkspacePower Stop
Assert-PowerWindow ($script:actions.Count -eq 0 -and $script:prompts.Count -eq 2) 'Power may not interrupt the package worker.'
$passive = [pscustomobject]@{ HasExited = $false; Disposed = $false }
$passive | Add-Member ScriptMethod Kill { $this.HasExited = $true }
$passive | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
$script:softwareJob = @{ Action = 'Check'; Background = $true; Process = $passive }
function Set-UiUpdateSelection {}
Assert-PowerWindow ((Get-UiWorkspacePowerState) -ceq 'Busy') 'Guest inventory and migration must finish before the worker can be canceled.'
$script:softwareJob.PublishersOnly = $true
$script:softwareJob.QueuedRestriction = 'GitOn'
Assert-PowerWindow ((Get-UiWorkspacePowerState) -ceq 'Busy') 'A restriction requested during a scheduled check must be allowed to finish.'
$script:softwareJob.Remove('QueuedRestriction')

Invoke-UiWorkspacePower Stop
Assert-PowerWindow ($passive.HasExited -and $passive.Disposed -and -not $script:softwareJob) 'Explicit shutdown must cancel a publisher-only read before sending the power command.'
Invoke-UiWorkspacePower Stop
Assert-PowerWindow (($script:actions -join ',') -ceq 'Stop' -and (Get-UiWorkspacePowerState) -ceq 'Busy') 'Repeated clicks started multiple workers.'
Complete-PowerWorker 0
Assert-PowerWindow ($script:vmObserved -ceq 'Offline' -and $script:workspaceAutoStartPaused -and $script:lastFeedback.Kind -ceq 'Ready') 'The completed shutdown did not suspend automatic starts.'
Update-UiProtectionSession
$script:form.Visible = $false
$script:tray.ContextMenuStrip.Visible = $true
Update-UiProtectionSession
Assert-PowerWindow ($script:checks.Count -eq 0 -and $script:config.KeepWarm) 'Opening Home or the tray restarted a deliberately stopped workspace or changed preferences.'
$script:form.Visible = $true
$script:tray.ContextMenuStrip.Visible = $false

$id = [guid]::NewGuid()
$beforePrompts = $script:prompts.Count
Invoke-UiWorkspacePower Start
Complete-PowerWorker 0 ($id.ToString('B'))
Assert-PowerWindow ($script:checks.Count -eq 1 -and $script:checks[0] -eq $id -and -not $script:workspaceAutoStartPaused -and
	$script:vmObserved -ceq 'Online' -and $script:prompts.Count -eq $beforePrompts) 'Start should resume checks for the exact registration without a destructive-action prompt.'
Invoke-UiWorkspacePower Restart
Complete-PowerWorker 0 ($id.ToString('B'))
Assert-PowerWindow ($script:checks.Count -eq 2 -and $script:checks[1] -eq $id -and $script:prompts.Count -eq $beforePrompts + 1) 'Restart must confirm once and reconnect the same registration.'
Invoke-UiWorkspacePower Restart
Complete-PowerWorker 1 '' 'Fixture worker failed.'
Assert-PowerWindow ($script:lastFeedback.Kind -ceq 'Error' -and $script:lastFeedback.Message -match 'Fixture worker failed' -and
	$script:checks.Count -eq 2 -and $script:vmObserved -ceq 'Unknown') 'A failed restart was reported as ready or started a new monitor.'

foreach ( $invalid in @('unexpected output', [guid]::Empty.ToString('B')) ) {
	$script:vmObserved = 'Offline'
	Invoke-UiWorkspacePower Start
	Complete-PowerWorker 0 $invalid
	Assert-PowerWindow ($script:lastFeedback.Kind -ceq 'Error' -and $script:checks.Count -eq 2) 'Invalid worker identity must never launch a monitor by distro name.'
}
$script:vmObserved = 'Offline'
$script:monitorUnavailable = $true
Invoke-UiWorkspacePower Start
Complete-PowerWorker 0 ($id.ToString('B'))
Assert-PowerWindow ($script:lastFeedback.Kind -ceq 'Error' -and $script:workspaceAutoStartPaused -and
	-not $script:workspacePowerHold -and $script:checks.Count -eq 3) 'A successful boot with unavailable readiness monitoring must remain explicit and retryable.'
Assert-PowerWindow ($script:closedWorkers -eq $script:actions.Count) 'A completed worker leaked its handles.'
'PASS  Workspace power cancellation, contention, duplicate clicks, failures, registration handoff and stopped-state prewarm suppression.'

# Run the same completion path used by tray Exit and a deferred software exit.
$script:tray.ContextMenuStrip.Items = @{ ExitAgentsWSL = @{ Text = ''; Enabled = $true } }
$script:exitCount = $script:reopened = 0
Add-Member -InputObject $script:form -MemberType ScriptMethod -Name Close -Value { $script:exitCount++ }
function Show-UiMainWindow { $script:reopened++ }
$before = $script:actions.Count
$script:confirmPower = $false
Close-UiAfterSoftware
Assert-PowerWindow ($script:exitCount -eq 1 -and $script:actions.Count -eq $before -and
	$script:uiExitReason -ceq 'Tray exit') 'Tray exit must record its reason and honor an unset stop preference.'
$script:config.StopAgentsOnExit = 'false'
Close-UiAfterSoftware
Assert-PowerWindow ($script:exitCount -eq 2 -and $script:actions.Count -eq $before) 'An invalid exit preference stopped the distro.'
$script:config.StopAgentsOnExit = $true
$script:vmObserved = 'Unknown'
$script:exitAfterSoftware = $true
$promptsBefore = $script:prompts.Count
Close-UiAfterSoftware
Close-UiAfterSoftware
Assert-PowerWindow ($script:actions.Count -eq ($before + 1) -and $script:actions[-1] -eq 'Stop' -and
	$script:prompts.Count -eq $promptsBefore -and -not $script:exitAfterSoftware -and $script:exitCount -eq 2 -and
	-not $script:tray.ContextMenuStrip.Items.ExitAgentsWSL.Enabled) 'Opt-in exit must dispatch one worker and wait for confirmation.'
Complete-PowerWorker 0
Assert-PowerWindow ($script:exitCount -eq 3 -and $script:workspaceAutoStartPaused) 'Successful shutdown did not close the launcher once.'

$script:externalWorker = $true
Close-UiAfterSoftware
Assert-PowerWindow ($script:reopened -eq 1 -and $script:actions.Count -eq ($before + 1)) 'A busy workspace was interrupted.'
$script:externalWorker = $false
Close-UiAfterSoftware
Complete-PowerWorker 1 '' 'A fixture blocked shutdown.'
Assert-PowerWindow ($script:exitCount -eq 3 -and $script:reopened -eq 2 -and
	$script:tray.ContextMenuStrip.Items.ExitAgentsWSL.Enabled) 'A failed stop silently closed the launcher or prevented a retry.'
$script:confirmPower = $true
$script:vmObserved = 'Online'
Invoke-UiWorkspacePower Stop
Close-UiAfterSoftware
Assert-PowerWindow ($script:actions.Count -eq ($before + 3)) 'Exit started another worker during manual shutdown.'
Complete-PowerWorker 0
Assert-PowerWindow ($script:exitCount -eq 4 -and $script:closedWorkers -eq $script:actions.Count) 'A pending stop did not complete the exit.'
'PASS  Opt-in tray shutdown, deferred exit, busy workspace, failure and retry.'

# The installer targets this GUI process. It may retry while the UI finishes work.
$script:form.HasModalDialog = $false
$script:softwareConfirming = $false
$script:setupClose = New-UiSetupCloseEvent
$sender = [Threading.EventWaitHandle]::OpenExisting(
	"Local\AgentSubSystem.Setup.Close.$PID", [Security.AccessControl.EventWaitHandleRights]::Modify
)
try {
	$beforeActions = $script:actions.Count
	$beforeExit    = $script:exitCount
	foreach ( $reason in 'dialog', 'mount', 'software', 'external' ) {
		$script:form.HasModalDialog = $reason -eq 'dialog'
		$script:mountBusy           = $reason -eq 'mount'
		$script:softwareConfirming  = $reason -eq 'software'
		$script:externalWorker      = $reason -eq 'external'
		[void]$sender.Set()
		Update-UiSetupClose
		Assert-PowerWindow ($script:exitCount -eq $beforeExit) "Setup interrupted a pending $reason operation."
	}
	$script:externalWorker = $false
	Update-UiSetupClose
	Assert-PowerWindow ($script:exitCount -eq $beforeExit) 'A canceled setup request closed the app after the worker finished.'
	$script:softwareDeferredAction = 'Inventory'
	[void]$sender.Set()
	Update-UiSetupClose
	Assert-PowerWindow ($script:exitCount -eq ($beforeExit + 1) -and $script:actions.Count -eq $beforeActions -and
		$script:config.StopAgentsOnExit -eq $true -and $script:uiExitReason -ceq 'Setup close') 'Installer handoff must identify setup without changing the saved preference or dispatching a WSL power action.'
} finally {
	$sender.Dispose()
	$script:setupClose.Dispose()
}
'PASS  Process-scoped installer exit, busy retry, and session preservation with Stop agents on exit enabled.'
