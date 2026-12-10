$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'app\AgentsWSL.Apply.ps1')
. (Join-Path $root 'app\AgentsWSL.Apps.ps1')
. (Join-Path $root 'app\AgentsWSL.Window.ps1')

function Assert-DisplayMode ($Condition, $Message) {
	if ( -not $Condition ) { throw $Message }
}

function Get-AgentsConfigPath { return $script:fixture }
function Get-AgentsOwner ($Config) { return @{ Id = $script:id; Token = $script:token } }
function Get-AgentsWorkerMutexName { return ('Local\AgentsWSL-Headless-' + $script:id) }
function Stop-AgentsDistro { throw 'Changing display mode must not stop WSL.' }
function Invoke-WslRoot { throw 'Tests must never access WSL.' }
function Invoke-AgentsGuest ($Action, $Values, $RegistrationId) {
	Assert-DisplayMode ($Action -ceq 'display-mode' -and $Values[0] -ceq $script:token -and $RegistrationId -eq $script:id) 'A guest update did not bind the owned registration and token.'
	$script:values.Add($Values[1])
	if ( $script:reject ) { throw 'Simulated guest error' }
}
function Test-UiSshEnrolled ($App) { return $script:enrolled }
function Test-UiNativeAntigravity { return $script:enrolled }
function Get-AgentsClaudeDesktopState { return 'Missing' }
function Read-UiConfig { return Import-PowerShellDataFile -LiteralPath $script:fixture }
function Get-AgentsMountState { return @{} }
function Test-UiProtectionReady { return $true }
function Update-UiHomeAvailability ($Ready) {}
function Set-UiStatus ($Message, $Kind) { $script:notice = $Message }
function Update-UiAvailability { throw 'A blocked launch must return before accessing WSL.' }

$script:id = [guid]::NewGuid()
$script:token = [guid]::NewGuid().ToString('N')
$script:fixture = Join-Path ([IO.Path]::GetTempPath()) ('agentswsl-display-' + $script:id + '.psd1')
$script:values = [Collections.Generic.List[string]]::new()
$script:enrolled = $false
try {
	Save-SandboxConfig @{ Preserved = 42 } $script:fixture
	$script:config = Import-PowerShellDataFile -LiteralPath $script:fixture
	Assert-DisplayMode (Test-AgentsHeadless $script:config) 'Older settings must migrate to headless.'
	$script:reject = $true
	try {
		Set-AgentsHeadlessSetting $true
		throw 'A rejected guest update was accepted.'
	} catch {
		if ( $_.Exception.Message -cne 'Simulated guest error' ) { throw }
	}
	Assert-DisplayMode (-not (Import-PowerShellDataFile -LiteralPath $script:fixture).Contains('Headless')) 'Failed migration must retain the old host settings.'
	$script:reject = $false
	Set-AgentsHeadlessSetting $true
	$script:config = Import-PowerShellDataFile -LiteralPath $script:fixture
	Assert-DisplayMode ($script:config.Headless -and $script:config.Preserved -eq 42) 'The mode must persist independently of other settings.'
	[void]$script:homeAvailable.Add('grok-build')
	[void]$script:homeChecked.Add('grok-build')
	[void]$script:homeAvailable.Add('codex')
	[void]$script:homeChecked.Add('codex')
	$apps = @(Get-UiHomeApps)
	Assert-DisplayMode (-not ($apps | Where-Object Command -CEQ 'grok-build').Available) 'Headless mode offered a Linux GUI launcher.'
	Assert-DisplayMode (($apps | Where-Object Command -CEQ 'codex').Available) 'Headless mode disabled a CLI.'
	$script:protectionState = 'Ready'
	$script:launchItems = @(
		@{ Name = 'Grok Build'; Enabled = $true }
		@{ Name = 'Shell'; Tag = ''; Enabled = $false }
	)
	Set-UiLaunchAvailability $true
	Assert-DisplayMode (-not $script:launchItems[0].Enabled -and $script:launchItems[1].Enabled) 'The tray must disable only the Linux GUI route.'
	$script:notice = ''
	Start-UiAgent 'grok-build'
	Assert-DisplayMode ($script:notice -match 'Linux GUI apps are off') 'A stale direct launch was not rejected.'
	$script:enrolled = $true
	Assert-DisplayMode ((Get-UiHomeApps | Where-Object Command -CEQ 'ssh:grok-build').Available) 'Headless mode disabled a native SSH editor.'
	Set-UiLaunchAvailability $true
	Assert-DisplayMode ($script:launchItems[0].Enabled -and $script:launchItems[0].Tag -ceq 'ssh:grok-build') 'The tray must keep native SSH enabled.'
	Set-AgentsHeadlessSetting $false
	$script:config = Import-PowerShellDataFile -LiteralPath $script:fixture
	$script:enrolled = $false
	Assert-DisplayMode ((Get-UiHomeApps | Where-Object Command -CEQ 'grok-build').Available) 'Re-enabling Linux GUI support did not restore its launch route.'
	Assert-DisplayMode (($script:values -join ',') -ceq 'false,false,true') 'Guest updates did not track the operator choice.'
} finally {
	[IO.File]::Delete($script:fixture)
}

$python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ( $python ) {
	& $python.Source -B (Join-Path $PSScriptRoot 'AgentsWSL.Headless.Tests.py')
	if ( $LASTEXITCODE -ne 0 ) { throw 'Guest display-mode fixture failed.' }
} else {
	Write-Output 'SKIP Guest configuration fixture requires Python.'
}
Write-Output 'PASS Headless preference, ownership, migration, rollback, CLI and SSH routing.'
