$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'app\AgentsWSL.Portable.ps1')
. (Join-Path $root 'app\AgentsWSL.Apply.ps1')

function Assert-Policy ($Condition, $Message) {
	if ( -not $Condition ) { throw $Message }
}

$config = Import-PowerShellDataFile -LiteralPath (Join-Path $root 'config\sandbox.psd1')
Assert-Policy ($config.RestrictGitCommands -is [bool] -and -not $config.RestrictGitCommands) 'A fresh install must leave Git commands unrestricted.'
$owner = [pscustomobject]@{ Id = [guid]::NewGuid(); Token = [guid]::NewGuid().ToString('N') }
$guestDispatch = (Get-Command Invoke-AgentsGuest).ScriptBlock
$instructionReader = (Get-Command Get-AgentsInstructionSettings).ScriptBlock
function Get-AgentsInstructionSettings { return @{ CustomText = ''; GitEnabled = $true; DependencyEnabled = $true } }
function Invoke-AgentsGuest ($Action, $Values, $RegistrationId) {
	Assert-Policy ($Action -ceq 'ownership' -and $Values[0] -ceq $owner.Token -and $RegistrationId -eq $owner.Id) 'Missing ownership check.'
	$script:checkedOwner = $true
}
function Invoke-WslRoot ($Bash, $RegistrationId) {
	Assert-Policy ($script:checkedOwner -and $RegistrationId -eq $owner.Id) 'Guest mutation was not tied to the checked registration.'
	Assert-Policy ($Bash -notmatch 'wsl.exe|--terminate|--shutdown') 'Changing this preference must not restart WSL.'
	$script:program = $Bash
}

foreach ( $mode in 'off', 'on', 'preserve' ) {
	if ( $mode -ceq 'preserve' ) { $config.Remove('RestrictGitCommands') }
	else { $config.RestrictGitCommands = $mode -ceq 'on' }
	$script:checkedOwner = $false
	Install-GitGate $config $owner 'echo package-fixture'
	$first = $script:program.IndexOf("git-policy.py $mode ")
	$apt = $script:program.IndexOf('echo package-fixture')
	Assert-Policy ($first -ge 0 -and $first -lt $apt) 'Package installation could run before protecting existing entry points.'
	Assert-Policy ($script:program.LastIndexOf("git-policy.py $mode ") -gt $apt) 'First install skipped the requested policy.'
}

& {
	function Enter-AgentsWorker { return [Threading.Mutex]::new($true) }
	function Get-AgentsInstructionPath { return (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))) }
	function Invoke-AgentsGuest ($Action, $Values, $RegistrationId, $TimeoutSeconds) {
		Assert-Policy ($Action -ceq 'git-gate-version' -and $Values.Count -eq 1 -and $Values[0] -ceq $owner.Token) 'Repair must check the managed gate version and owner.'
		Assert-Policy ($RegistrationId -eq $owner.Id -and $TimeoutSeconds -eq 30) 'Repair must probe the selected registration with a timeout.'

		if ( $probeExit ) {
			$reason = [InvalidOperationException]::new('Fixture probe error.')
			$reason.Data['WslExitCode'] = $probeExit
			throw $reason
		}
	}
	function Invoke-AgentsGitRestrictionChange ($Target, $Enabled) {
		Assert-Policy ($Target.Id -eq $owner.Id -and $Enabled -eq $true) 'Repair must keep the existing enabled policy.'
		++$script:repairCalls
	}
	function Save-SandboxConfig { throw 'Repair unexpectedly wrote a preference.' }

	$script:repairCalls = 0
	$probeExit = 0
	Repair-AgentsGitGate $owner
	Assert-Policy ($script:repairCalls -eq 0) 'A healthy or disabled gate was unnecessarily changed.'
	$probeExit = 76
	Repair-AgentsGitGate $owner
	Assert-Policy ($script:repairCalls -eq 1) 'The legacy gate was not migrated exactly once.'
	$probeExit = 12
	try { Repair-AgentsGitGate $owner; throw 'Missing probe failure.' }
	catch { if ( $_.Exception.Data['WslExitCode'] -ne 12 ) { throw } }
	Assert-Policy ($script:repairCalls -eq 1) 'Repair attempted to change the guest after a failed check.'

	# Another client may complete the upgrade or turn off the setting while we wait.
	$probeExit = 0
	Repair-AgentsGitGate $owner -LegacyObserved
	Assert-Policy ($script:repairCalls -eq 1) 'A stale inventory re-enabled the gate after a concurrent change.'
	function Test-AgentsWorkspaceRunning { return $false }
	$probeExit = 76
	Repair-AgentsGitGate $owner -LegacyObserved -RunningOnly
	Assert-Policy ($script:repairCalls -eq 1) 'A passive migration woke the workspace after shutdown.'
}

& {
	. (Join-Path $root 'AgentsWSL.SshProxy.ps1')
	function Get-AgentsInstructionPath { return (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))) }
	$script:guestUpgradeCalls = 0
	function Repair-AgentsGitGate ($Target, [switch]$LegacyObserved) {
		Assert-Policy ($Target.Token -ceq $owner.Token -and $Target.Id -eq $owner.Id) 'Upgrade used the wrong registration.'
		$script:observedLegacy = $LegacyObserved.IsPresent
		++$script:guestUpgradeCalls
	}
	function Invoke-AgentsSshTool ($Program, $Arguments, $InputText) {
		Assert-Policy (-not $InputText.Contains($owner.Token)) 'An ownership check disclosed the token.'
		Assert-Policy ($InputText.Contains('legacy-gate') -and $InputText.Contains('$(<"$gate.revision") != 4')) 'The handshake omitted the current gate revision.'

		foreach ( $entry in '/usr/bin/git', '/usr/lib/git-core/git', '"$gate"' ) {
			Assert-Policy ($InputText.Contains("-u $entry") -and $InputText.Contains("-g $entry")) 'The handshake missed a privileged wrapper.'
		}
		return $response
	}
	$sha = [Security.Cryptography.SHA256]::Create()
	try {
		$digest = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($owner.Token))).Replace('-', '').ToLowerInvariant()
	} finally { $sha.Dispose() }
	$response = $digest + '  -'
	Assert-Policy (Test-AgentsSshGuestOwner 'unused' $owner.Id $owner.Token -UpgradeGitGate) 'A healthy handshake failed.'
	Assert-Policy ($script:guestUpgradeCalls -eq 0) 'SSH scheduled an unnecessary upgrade.'
	$response += "`nlegacy-gate"
	Assert-Policy (Test-AgentsSshGuestOwner 'unused' $owner.Id $owner.Token -UpgradeGitGate) 'SSH skipped an owned legacy guest.'
	Assert-Policy $script:observedLegacy 'SSH skipped the locked recheck of the legacy gate.'
	$response = 'foreign  -' + "`nlegacy-gate"
	Assert-Policy (-not (Test-AgentsSshGuestOwner 'unused' $owner.Id $owner.Token -UpgradeGitGate)) 'SSH trusted another guest.'
	Assert-Policy ($script:guestUpgradeCalls -eq 1) 'SSH migrated outside the authenticated connection.'

	function Get-AgentsConfigPath { return (Join-Path $root 'config/sandbox.psd1') }
	function Get-AgentsOwner { return $owner }
	$tail = ' -u agent --cd /home/agent -- /usr/local/bin/agentswsl-launch'
	$prefix = '--distribution-id ' + ([guid]$owner.Id).ToString('B')

	foreach ( $route in '-d agents', $prefix ) {
		$info = [Diagnostics.ProcessStartInfo]::new('unused', $route + $tail)
		Initialize-AgentsTerminalWorkspace $info
		Assert-Policy ($info.Arguments -ceq ($prefix + $tail)) 'The terminal did not bind to the checked registration.'
	}
	$info.Arguments = '--distribution-id ' + [guid]::NewGuid().ToString('B') + $tail
	try { Initialize-AgentsTerminalWorkspace $info; throw 'Missing owner error' }
	catch { if ( $_.Exception.Message -notlike 'Workspace ownership changed*' ) { throw } }
	Assert-Policy ($script:guestUpgradeCalls -eq 3) 'A terminal handoff skipped the upgrade or touched another guest.'
}

& {
	$script:inventoryUpgrades = 0
	function Test-AgentsWorkerActive { return $false }
	function New-AgentsTelemetryJob {
		$proc = [pscustomobject]@{}
		$proc | Add-Member ScriptMethod WaitForExit { return $true }
		return @{ Process = $proc }
	}
	function Test-AgentsRunningInventory { return $true }
	function Close-AgentsWslReader {}
	function Repair-AgentsGitGate ($Target, [switch]$LegacyObserved, [switch]$RunningOnly) {
		Assert-Policy ($Target.Id -eq $owner.Id -and $LegacyObserved -and $RunningOnly) 'A passive upgrade could wake or change the wrong guest.'
		++$script:inventoryUpgrades
		$script:inventoryRecord = @{ available = @(); legacyGitGate = $false; gitRestricted = $true } | ConvertTo-Json -Compress
	}
	function Start-AgentsAppProbe ($Commands, $RegistrationId) {
		$proc = [pscustomobject]@{ HasExited = $true; ExitCode = 0; StandardInput = [IO.StringWriter]::new() }
		$proc | Add-Member ScriptMethod WaitForExit { return $true }
		$proc | Add-Member ScriptMethod Dispose { $this.StandardInput.Dispose() }
		return @{ Process = $proc; Output = [Threading.Tasks.Task]::FromResult($script:inventoryRecord); InputTask = [Threading.Tasks.Task]::FromResult($true) }
	}
	foreach ( $legacy in $false, $true ) {
		$script:inventoryRecord = @{ available = @(); legacyGitGate = $legacy; gitRestricted = -not $legacy } | ConvertTo-Json -Compress
		$observed = Get-AgentsRunningSoftwarePaths @{} $owner -Commands @('/usr/bin/git') -StartGuest
		Assert-Policy ($observed.State -ceq 'Running' -and $observed.GitRestricted) 'Migration lost the live inventory.'
		Assert-Policy ($script:inventoryUpgrades -eq [int]$legacy) 'A live inventory failed to schedule the legacy gate upgrade.'
	}
}

$temp = Join-Path ([IO.Path]::GetTempPath()) ('agents-policy-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($temp)
try {
	$script:settings = Join-Path $temp 'settings.psd1'
	$snapshot = Join-Path $temp 'software-inventory.json'

	try {
		foreach ( $value in $false, $true ) {
			[IO.File]::WriteAllText($snapshot, (@{ Owner = $owner.Id; Paths = @(); GitRestricted = $value } | ConvertTo-Json -Compress))
			$result = Get-AgentsCachedGitRestriction $owner.Id $script:settings
			Assert-Policy ($result -is [bool] -and $result -eq $value) 'The matching last-observed state must retain either Boolean.'
			Assert-Policy ($null -eq (Get-AgentsCachedGitRestriction ([guid]::NewGuid()) $script:settings)) 'An observation for another distro was used.'
		}

		foreach ( $record in '{', (@{ Owner = $owner.Id; Paths = @() } | ConvertTo-Json),
			(@{ Owner = $owner.Id; Paths = @(); GitRestricted = 'false' } | ConvertTo-Json) ) {
			[IO.File]::WriteAllText($snapshot, $record)
			Assert-Policy ($null -eq (Get-AgentsCachedGitRestriction $owner.Id $script:settings)) 'An invalid observation was accepted.'
		}
	} finally { [IO.File]::Delete($snapshot) }

	Assert-Policy ($null -eq (Get-AgentsCachedGitRestriction $owner.Id $script:settings)) 'A missing observation was guessed.'
	function Get-AgentsConfigPath { $script:settings }
	function Enter-AgentsWorker { return [Threading.Mutex]::new($true) }
	function Get-AgentsOwner { return $script:testOwner }
	$script:testOwner = $owner
	Set-Item Function:\Invoke-AgentsGuest $guestDispatch
	Set-Item Function:\Get-AgentsInstructionSettings $instructionReader
	function Install-GitGate { throw 'A live setting change must not invoke software setup.' }
	function Invoke-WslRoot ($Bash, $RegistrationId, $TimeoutSeconds, [switch]$PassThru) {
		++$script:guestCalls
		Assert-Policy ($PassThru -and $TimeoutSeconds -eq 150 -and $RegistrationId -eq $owner.Id) 'The live check must be bounded and target the exact registration.'
		$header = [regex]::Match($Bash, "^set -- 'git-policy' '($($owner.Token))' '(on|off)' '[0-9]{8}T[0-9]{6}Z' '[a-zA-Z0-9+/=]+' '([a-zA-Z0-9+/=]*)' '[a-zA-Z0-9+/=]+'; ")
		Assert-Policy $header.Success 'The worker did not pass the owner, mode and packaged sources to the guest.'
		$case = [regex]::Match($Bash, '(?ms)^git-policy\)\s+validate_owner "\$@".*?^\s*;;').Value
		Assert-Policy ($case -and $case -match 'verify_mode "\$3" && sync_rules "\$3"' -and $case -match 'runuser -u agent') 'The guest changed policy without checking ownership, effective mode and agent rules.'
		Assert-Policy ($case -notmatch '--terminate|--shutdown|wsl.exe') 'A restriction change must leave WSL running.'
		if ( $script:failGate ) { throw 'Fixture failure' }
		if ( $script:badReceipt ) { return $script:badReceipt }
		$before = if ( $script:guestMode ) { 'on' } else { 'off' }
		$after = $header.Groups[2].Value
		$script:guestMode = $after -ceq 'on'
		if ( -not $script:failSave ) {
			$current = Import-PowerShellDataFile -LiteralPath $script:settings
			$current['ConcurrentSetting'] = 'kept'
			Save-SandboxConfig $current $script:settings
		}
		return "git-policy $before $after"
	}
	Save-SandboxConfig $config $script:settings
	& {
		$script:syncCount = 0
		$script:rejectInstructions = $false
		function Invoke-AgentsGuest ($Action, $Values, $RegistrationId, $TimeoutSeconds) {
			Assert-Policy ($Action -ceq 'agent-rules' -and $Values[0] -ceq $owner.Token -and $RegistrationId -eq $owner.Id) 'Instruction changes must verify ownership.'
			Assert-Policy ($Values.Count -eq 2 -and $TimeoutSeconds -eq 60) 'Instruction data was not isolated from executable code.'
			if ( $script:rejectInstructions ) { throw 'Fixture guest unavailable' }
			$script:sent = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Values[1])) | ConvertFrom-Json
			++$script:syncCount
		}
		$custom = 'Handle $literal and ` text' + [char]10 + [char]0x2605
		$settings = Get-AgentsInstructionSettings
		Assert-Policy ($settings.CustomText -ceq '' -and $settings.DependencyEnabled -and $settings.GitEnabled -and
			$settings.ServicesEnabled) 'Fresh instructions must use all defaults.'
		$older = ConvertFrom-AgentsInstructionSettingsJson '{"DependencyEnabled":false,"GitEnabled":false,"DependencyText":"","GitText":"","CustomText":"Keep me"}'
		Assert-Policy ($older.ServicesEnabled -and $older.CustomText -ceq 'Keep me' -and -not $older.GitEnabled) 'Existing preferences must survive an upgrade.'
		$legacy = Join-Path $temp 'agent-instructions.md'
		[IO.File]::WriteAllText($legacy, $custom)
		$settings = Get-AgentsInstructionSettings
		Assert-Policy ($settings.CustomText -ceq $custom -and -not [IO.File]::Exists((Get-AgentsInstructionPath))) 'Reading old guidance must preserve it without writing.'
		$settings.GitText = 'Custom Git guidance'
		$settings.GitEnabled = $false
		$settings.DependencyText = 'Separate the binaries'
		$settings.ServicesText = 'Separate sessions'
		Set-AgentsInstructionSettings (ConvertTo-AgentsInstructionSettingsJson $settings)
		$saved = Get-AgentsInstructionSettings
		Assert-Policy ($script:sent.services -ceq 'Separate sessions' -and $saved.ServicesText -ceq 'Separate sessions') 'Service instructions must be editable.'
		$settings.ServicesEnabled = $false
		Set-AgentsInstructionSettings (ConvertTo-AgentsInstructionSettingsJson $settings)
		Assert-Policy ($script:sent.services -ceq '' -and (Get-AgentsInstructionSettings).ServicesText -ceq 'Separate sessions') 'Disabling the service prompt must preserve its override.'
		$settings.ServicesEnabled = $true
		$settings.ServicesText = ''
		Assert-Policy ($script:sent.custom -ceq $custom -and $saved.CustomText -ceq $custom) 'Guest and host text diverged.'
		Assert-Policy ($script:sent.git -ceq '' -and $saved.GitText -ceq $settings.GitText -and
			$script:sent.dependency -ceq $settings.DependencyText) 'A disabled prompt leaked or lost its override.'
		$script:rejectInstructions = $true
		$settings.CustomText = 'blocked'
		try { Set-AgentsInstructionSettings (ConvertTo-AgentsInstructionSettingsJson $settings); throw 'Missing failure' }
		catch { if ( $_.Exception.Message -cne 'Fixture guest unavailable' ) { throw } }
		Assert-Policy ((Get-AgentsInstructionSettings).CustomText -ceq $custom) 'An unverified guest edit was saved on Windows.'
		$script:rejectInstructions = $false
		$pending = (Get-AgentsInstructionPath) + '.pending'
		Assert-Policy ([IO.File]::Exists($pending)) 'The recovery marker disappeared before the guest was available.'
		function Test-AgentsLegacyGitGate { return $false }
		Repair-AgentsGitGate $owner
		Assert-Policy ($script:sent.custom -ceq $custom -and -not [IO.File]::Exists($pending)) 'Failed to recover the prior instructions.'
		$settings.GitEnabled = $true
		$settings.GitText = '   '
		$settings.DependencyText = Get-AgentsDefaultInstruction Dependency
		$settings.CustomText = ''
		Set-AgentsInstructionSettings (ConvertTo-AgentsInstructionSettingsJson $settings)
		$saved = Get-AgentsInstructionSettings
		Assert-Policy ($script:sent.custom -ceq '' -and $saved.CustomText -ceq '' -and $script:syncCount -eq 4) 'Clear did not reach both systems.'
		Assert-Policy ($script:sent.services -ceq (Get-AgentsDefaultInstruction Services) -and $saved.ServicesText -ceq '' -and
			$script:sent.git -ceq (Get-AgentsDefaultInstruction Git) -and $saved.GitText -ceq '' -and
			$script:sent.dependency -ceq (Get-AgentsDefaultInstruction Dependency) -and $saved.DependencyText -ceq '') 'Defaults should follow upgrades.'
		Assert-Policy ([IO.File]::ReadAllText($legacy) -ceq $custom) 'Migration modified the previous Markdown file.'
		foreach ( $invalid in '{}', '[]', 'not json' ) {
			$failed = $false
			try { Set-AgentsInstructionSettings $invalid } catch { $failed = $true }
			Assert-Policy ($failed -and $script:syncCount -eq 4) 'Malformed settings reached the guest.'
		}
		[IO.File]::Delete($legacy)
		[IO.File]::Delete((Get-AgentsInstructionPath))
	}
	function Get-AgentsRunningSoftwarePaths ($Config, $Owner, [string[]]$Commands, [switch]$StartGuest) {
		Assert-Policy ($Owner.Id -eq $script:testOwner.Id -and -not $StartGuest -and ($Commands -join '|') -ceq '/usr/bin/git') 'Opening Restrictions should inspect just the managed Git binary without starting WSL.'
		return $script:testGuest
	}
	$script:testGuest = @{ State = 'Stopped' }
	$status = Get-AgentsGitRestrictionStatus
	Assert-Policy ($null -eq $status.Restricted -and $status.Message -like '*Start agents*') 'Legacy preferences need an explicit way to check a stopped distro.'

	foreach ( $value in $false, $true ) {
		$script:testGuest = @{ State = 'Running'; GitRestricted = $value }
		$status = Get-AgentsGitRestrictionStatus
		Assert-Policy ($status.Restricted -is [bool] -and $status.Restricted -eq $value) 'The live state must take precedence over a missing preference.'
	}
	$script:failGate = $false
	$script:failSave = $false
	$script:badReceipt = $null
	$script:guestCalls = 0
	$script:guestMode = $false
	Set-AgentsGitRestriction $true
	Assert-Policy ($script:guestCalls -eq 1) 'One ordinary toggle must use exactly one WSL invocation.'
	$result = Import-PowerShellDataFile -LiteralPath $script:settings
	Assert-Policy ($result.RestrictGitCommands -and $result.ConcurrentSetting -ceq 'kept') 'The switch lost a concurrent edit.'
	$script:testGuest = @{ State = 'Stopped' }
	$status = Get-AgentsGitRestrictionStatus
	Assert-Policy ($status.Restricted -eq $true -and $status.Message -like '*saved*starts agents*') 'An offline operator can change an explicitly saved preference.'
	$script:failGate = $true
	try { Set-AgentsGitRestriction $false; throw 'Missing failure' }
	catch { if ($_.Exception.Message -cne 'Fixture failure') { throw } }
	Assert-Policy ((Import-PowerShellDataFile -LiteralPath $script:settings).RestrictGitCommands) 'A failed switch was shown as saved.'
	$script:failGate = $false
	foreach ( $receipt in 'git-policy unknown off', 'git-policy on on', "extra output`ngit-policy on off" ) {
		$script:badReceipt = $receipt
		try { Set-AgentsGitRestriction $false; throw 'Missing receipt failure' }
		catch { if ($_.Exception.Message -notlike 'WSL did not confirm*') { throw } }
		Assert-Policy ((Import-PowerShellDataFile -LiteralPath $script:settings).RestrictGitCommands) 'An unverified or malformed receipt changed Windows settings.'
	}
	$script:badReceipt = $null
	$script:failSave = $true
	function Save-SandboxConfig { throw 'Config save unavailable' }
	$script:guestCalls = 0
	try { Set-AgentsGitRestriction $false; throw 'Missing failure' }
	catch { if ($_.Exception.Message -cne 'Config save unavailable') { throw } }
	Assert-Policy $script:guestMode 'A failed Windows save left a different policy active inside Linux.'
	Assert-Policy ($script:guestCalls -eq 2) 'A failed Windows save must issue one verified compensation request.'
} finally {
	foreach ( $file in 'agent-instructions.json', 'agent-instructions.md', 'agent-instructions.json.pending', 'settings.psd1' ) {
		[IO.File]::Delete((Join-Path $temp $file))
	}
	[IO.Directory]::Delete($temp)
}
'Optional Git restriction checks passed.'
