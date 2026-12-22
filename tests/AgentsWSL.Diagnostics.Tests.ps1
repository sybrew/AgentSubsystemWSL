$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$package       = Split-Path -Parent $PSScriptRoot
$fixture       = Join-Path ([IO.Path]::GetTempPath()) ('agentswsl-diagnostics-' + [Guid]::NewGuid().ToString('N'))
$app           = Join-Path $fixture 'app'
$script:LogDir = Join-Path $fixture 'logs'

function Assert-Diagnostic ($Value, $Message) { if ( -not $Value ) { throw $Message } }

function Invoke-DiagnosticLauncher ([string] $Program, [int] $Expected) {

	$options = [Diagnostics.ProcessStartInfo]::new($Program, '--startup')
	$options.UseShellExecute = $false
	$options.CreateNoWindow = $true
	$options.EnvironmentVariables['LOCALAPPDATA'] = $fixture
	$process = [Diagnostics.Process]::Start($options)

	try {
		Assert-Diagnostic ($process.WaitForExit(30000) -and $process.ExitCode -eq $Expected) 'The test launcher did not return the expected exit code.'
	} finally {
		$process.Dispose()
	}
}

function Get-WorkerStartupError ($Start, $Launcher, $Worker) {

	$Start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $Launcher, $Worker
	$process         = [Diagnostics.Process]::Start($Start)

	try {
		$failure = $process.StandardError.ReadToEnd()
		$process.WaitForExit()
		Assert-Diagnostic ($process.ExitCode -ne 0) "Expected the $Worker worker to report a startup failure."

		return $failure
	} finally {
		$process.Dispose()
	}
}

function Test-WorkerStartupError ([string] $Failure) {

	# Windows PowerShell can wrap a long source path in the middle of the filename.
	$text = $Failure -replace '\r?\n', ''
	return $Failure -cmatch '(?m)^Fixture module load failed\r?$' -and
		$text -cmatch ', IOException\b' -and
		$text -cmatch '\\AgentsWSL\.Portable\.ps1:1(?!\d)'
}

try {
	[void][IO.Directory]::CreateDirectory($app)
	$module = Join-Path $app 'AgentsWSL.Diagnostics.ps1'
	[IO.File]::Copy((Join-Path $package 'app\AgentsWSL.Diagnostics.ps1'), $module)
	. $module
	$secret = 'private-content-483194'
	$action = Join-Path $app 'AgentsWSL.Sample.ps1'
	[IO.File]::WriteAllText($action, @'
function Invoke-UiSample ($Text) {
    try { throw [IO.IOException]::new($Text) }
    catch { Write-AgentsDiagnostic -Operation 'App action' -Failure $_ -Message $Text }
}
'@)
	. $action
	$reference = Invoke-UiSample $secret
	Assert-Diagnostic ($reference -match '^[0-9a-f]{12}$') 'The action must return a reference to a saved record.'
	$log    = Join-Path $script:LogDir 'diagnostics.jsonl'
	$raw    = [IO.File]::ReadAllText($log)
	$record = $raw | ConvertFrom-Json
	Assert-Diagnostic ($record.id -ceq $reference -and $record.operation -eq 'App action' -and
		$record.exception -eq 'System.IO.IOException' -and $record.hresult -match '^0x[0-9A-F]{8}$' -and
		([DateTimeOffset]::Parse($record.time)).Date -eq [DateTimeOffset]::Now.Date) 'The incident metadata is incomplete.'
	Assert-Diagnostic (@($record.frames | Where-Object { $_.file -eq 'AgentsWSL.Sample.ps1' -and $_.line -eq 2 }).Count -gt 0) 'The action must record the failing package file and line.'
	Assert-Diagnostic (-not $raw.Contains($secret) -and -not $raw.Contains($fixture) -and -not $raw.Contains('throw ')) 'The log included an argument, a full path or command text.'
	Assert-Diagnostic ((Format-AgentsDiagnosticMessage 'message' $reference).Contains($reference)) 'The dialog must identify the saved record.'
	foreach ( $label in 'Change Git restriction', $secret ) {
		$id = Write-AgentsDiagnostic -Operation $label -Message $secret
		$last = ([IO.File]::ReadAllLines($log))[-1]
		$saved = $last | ConvertFrom-Json
		$expected = if ( $label -ceq $secret ) { 'App action' } else { $label }
		Assert-Diagnostic ($id -match '^[0-9a-f]{12}$' -and $saved.id -ceq $id -and $saved.operation -ceq $expected -and
			-not $last.Contains($secret)) 'A UI action label must neither mask the original failure nor leak private text.'
	}

	$archive = Join-Path $script:LogDir 'diagnostics.1.jsonl'
	[IO.File]::WriteAllText($log, ('x' * 256KB))
	[IO.File]::WriteAllText($archive, 'old history')
	Add-Type -TypeDefinition 'namespace AgentsWSL { public class DiagnosticFixture { public static void Callback(string input) { throw new System.InvalidOperationException(input); } } }'

	try {
		[AgentsWSL.DiagnosticFixture]::Callback($secret)
	} catch {
		$reference = Write-AgentsDiagnostic -Operation 'Window callback' -Exception $_.Exception.GetBaseException() -Message 'System error.'
	}
	$current = ([IO.File]::ReadAllText($log) | ConvertFrom-Json)
	Assert-Diagnostic ($current.id -ceq $reference -and $current.summary -ceq 'System error.' -and
		$current.exception -eq 'System.InvalidOperationException' -and $current.methods -contains 'AgentsWSL.DiagnosticFixture.Callback' -and
		(Get-Item -LiteralPath $archive).Length -eq 256KB -and
		(Get-Item -LiteralPath $log).Length -lt 256KB) 'Rotation must retain one previous file and correctly record the callback.'
	$reference = Write-AgentsDiagnostic -Operation Startup -Exception ([IO.IOException]::new($secret)) -Directory $archive
	Assert-Diagnostic (-not $reference -and (Format-AgentsDiagnosticMessage 'visible error' $reference) -ceq 'visible error') 'A log failure must preserve the original error without claiming a saved reference.'
	$launcher = Join-Path $fixture 'AgentsWSL.ps1'
	[IO.File]::Copy((Join-Path $package 'AgentsWSL.ps1'), $launcher)
	[IO.File]::WriteAllText((Join-Path $app 'AgentsWSL.Portable.ps1'), "throw [IO.IOException]::new('Fixture module load failed')")
	$start                       = [Diagnostics.ProcessStartInfo]::new()
	$start.FileName              = Join-Path $PSHOME 'powershell.exe'
	$start.UseShellExecute       = $false
	$start.CreateNoWindow        = $true
	$start.RedirectStandardError = $true

	$failure = Get-WorkerStartupError $start $launcher '-SelfTest'
	Assert-Diagnostic ($failure.Contains('Run the self-tests from the AgentSubSystem source distribution.')) 'A runtime-only installation must direct self-tests to the source distribution.'

	$fixtureTests = [IO.Directory]::CreateDirectory((Join-Path $fixture 'tests'))
	[IO.File]::Copy((Join-Path $PSScriptRoot 'AgentsWSL.HomeVisibility.Tests.ps1'), (Join-Path $fixtureTests.FullName 'AgentsWSL.HomeVisibility.Tests.ps1'))

	$wrapped = @(
		'Fixture module load failed'
		'At app\AgentsWSL.Portable.p'
		's1:1 char:1'
		"+ throw [IO.IOException]::new('Fixture module load failed')"
		'    + CategoryInfo : OperationStopped: (:) [], IOException'
	) -join "`r`n"
	Assert-Diagnostic (Test-WorkerStartupError $wrapped) 'A wrapped source filename must still identify the failure.'
	Assert-Diagnostic (-not (Test-WorkerStartupError $wrapped.Replace('s1:1 ', 's1:10 '))) 'Line 10 must not match line 1.'
	Assert-Diagnostic (-not (Test-WorkerStartupError $wrapped.Replace(', IOException', ', RuntimeException'))) 'The source excerpt must not mask a changed exception type.'
	Assert-Diagnostic (-not (Test-WorkerStartupError $wrapped.Replace("failed`r`n", "changed`r`n"))) 'The source excerpt must not mask a changed message.'

	foreach ( $worker in '-SelfTest', '-Mounts', '-Apply' ) {
		$failure = Get-WorkerStartupError $start $launcher $worker
		Assert-Diagnostic (Test-WorkerStartupError $failure) "The $worker worker lost the original startup exception or source line."
	}
	'PASS  Local error references, safe stack frames, bounded rotation, logging failure and noninteractive startup errors.'

	# Run the real launcher and logger with isolated failures in place of WSL.
	$start.EnvironmentVariables['LOCALAPPDATA']      = $fixture
	$start.EnvironmentVariables['AGENTS_TEST_APPLY'] = Join-Path $package 'app\AgentsWSL.Apply.ps1'
	[IO.File]::WriteAllText( ( Join-Path $app 'AgentsWSL.Portable.ps1' ), '' )
	[IO.File]::WriteAllText( ( Join-Path $app 'AgentsWSL.Apply.ps1' ), @'
. $env:AGENTS_TEST_APPLY

function Invoke-AgentsApply {
	throw [IO.IOException]::new( "private-content-483194 at $PSScriptRoot" )
}

function Invoke-AgentsMounts {

	$failure = [InvalidOperationException]::new( "WSL failed at $PSScriptRoot`r`nprivate-content-483194" )
	$failure.Data['WslExitCode'] = 77
	throw $failure
}
'@ )

	foreach ( $worker in '-Apply', '-Mounts' ) {
		[void](Get-WorkerStartupError $start $launcher $worker)
	}
	$entries = [IO.File]::ReadAllLines( ( Join-Path $fixture 'AgentsWSL\apply.log' ) )
	Assert-Diagnostic ($entries.Count -eq 2 -and
		$entries[0] -cmatch 'Sandbox setup failed\. HRESULT 0x[0-9A-F]{8}\.$' -and
		$entries[1] -cmatch 'Folder update failed\. HRESULT 0x[0-9A-F]{8}\. WSL exit code 77\.$') 'Worker logs lost the operation or numeric failure codes.'
	$raw = $entries -join [char]10
	Assert-Diagnostic (-not $raw.Contains( $secret ) -and -not $raw.Contains( $fixture )) 'A worker saved guest output or a user path in apply.log.'
	'PASS  Setup and mount workers log only safe failure details.'

	# Run the real Windows launcher against a private UI fixture. No live mutex,
	# WSL instance, desktop profile or tray window is involved.
	$bin     = [IO.Directory]::CreateDirectory((Join-Path $fixture 'launcher')).FullName
	$program = Join-Path $bin 'AgentsWSL.exe'
	$build   = Join-Path $package 'build\Build-Launcher.ps1'

	if ( [IO.File]::Exists($build) ) {
		& $build -OutputPath $program
	} else {
		[IO.File]::Copy((Join-Path $package 'AgentsWSL.exe'), $program)
	}
	Invoke-DiagnosticLauncher $program 1
	$sample = Join-Path $bin 'AgentsWSL.ps1'
	$sampleLog = Join-Path $fixture 'AgentsWSL\diagnostics.jsonl'
	$sampleScript = @'
param([switch] $Startup)
$script:LogDir = Join-Path $env:LOCALAPPDATA 'AgentsWSL'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Diagnostics.ps1')
'@
	[IO.File]::WriteAllText($sample, $sampleScript + [Environment]::NewLine + '[void](Start-AgentsUiSession -Startup); exit 37')
	Invoke-DiagnosticLauncher $program 37
	$initial = [IO.File]::ReadAllText($sampleLog)

	# A second launcher that signals the existing window exits successfully.
	[IO.File]::WriteAllText($sample, 'exit 0')
	Invoke-DiagnosticLauncher $program 0
	Assert-Diagnostic ([IO.File]::ReadAllText($sampleLog) -ceq $initial) 'A secondary launch recorded a false exit.'

	[IO.File]::WriteAllText($sample, $sampleScript + [Environment]::NewLine + 'Stop-AgentsUiSession (Start-AgentsUiSession) "Setup close"')
	Invoke-DiagnosticLauncher $program 0
	Invoke-DiagnosticLauncher $program 0
	$raw = [IO.File]::ReadAllText($sampleLog)
	$events = @([IO.File]::ReadAllLines($sampleLog) | ForEach-Object { $_ | ConvertFrom-Json })
	Assert-Diagnostic (($events.operation -join ',') -ceq (
		'Launcher failed,Tray started,Window process failed,Previous session interrupted,' +
		'Window started,Setup close,Window started,Setup close'
	)) 'Failed startup, abrupt exit, or clean restart was recorded incorrectly.'
	Assert-Diagnostic ($events[0].hresult -cmatch '^0x[0-9A-F]{8}$' -and $events[2].exitCode -ceq '0x00000025' -and
		$events[1].pid -eq $events[2].pid -and -not $raw.Contains($fixture) -and -not $raw.Contains($secret)) 'The launcher failed to correlate safe diagnostic codes.'
	'PASS  Launcher failure, interrupted tray detection, secondary launch and clean setup handoff.'
} finally {
	$parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')

	if ( [IO.Directory]::Exists($fixture) -and [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ieq $parent -and
		[IO.Path]::GetFileName($fixture) -match '^agentswsl-diagnostics-[0-9a-f]{32}$' ) {
		Remove-Item -LiteralPath $fixture -Recurse -Force
	}
}
