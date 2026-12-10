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
	function Install-GitGate { throw 'A live setting change must not invoke software setup.' }
	function Invoke-WslRoot ($Bash, $RegistrationId, $TimeoutSeconds, [switch]$PassThru) {
		++$script:guestCalls
		Assert-Policy ($PassThru -and $TimeoutSeconds -eq 150 -and $RegistrationId -eq $owner.Id) 'The live check must be bounded and target the exact registration.'
		$header = [regex]::Match($Bash, "^set -- 'git-policy' '($($owner.Token))' '(on|off)' '[0-9]{8}T[0-9]{6}Z' '[a-zA-Z0-9+/=]+' '[a-zA-Z0-9+/=]+'; ")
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
	if ( [IO.File]::Exists($script:settings) ) { [IO.File]::Delete($script:settings) }
	[IO.Directory]::Delete($temp)
}
'Optional Git restriction checks passed.'
