# The default fixture uses inert Windows children. Only the disposable distro test opts into WSL.
param([switch] $Fixture, [ValidatePattern('^AgentsWSL-Test-[0-9a-f]{32}$')][string] $TestDistro)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

function Assert-Environment( $Condition, [string] $Message ) {
	if ( -not $Condition ) { throw $Message }
}

function Assert-ChildExit( [Diagnostics.ProcessStartInfo] $Info ) {

	$process = [Diagnostics.Process]::Start( $Info )

	try {
		if ( -not $process.WaitForExit( 20000 ) ) {
			$process.Kill()
			throw 'The environment fixture timed out.'
		}
		Assert-Environment ( $process.ExitCode -eq 0 ) "Unexpected environment in the child process (exit $($process.ExitCode))."
	} finally {
		$process.Dispose()
	}
}

$canary = 'ASS_TEST_CANARY/u:ASS_TEST_PATH/p'

if ( -not $Fixture ) {
	$original = $env:WSLENV
	$engine   = Join-Path ( [Environment]::SystemDirectory ) 'WindowsPowerShell\v1.0\powershell.exe'
	$info     = [Diagnostics.ProcessStartInfo]::new( $engine, ( '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Fixture' -f $PSCommandPath ) )
	$info.UseShellExecute = $false
	if ( $TestDistro ) { $info.Arguments += ' -TestDistro ' + $TestDistro }
	# Windows treats names case-insensitively. WSL imports only the uppercase spelling.
	# Keep mixed case in the inert test to cover the child filter itself.
	$key = if ( $TestDistro ) { 'WSLENV' } else { 'wSlEnV' }
	[void] $info.EnvironmentVariables.Remove( 'WSLENV' )
	$info.EnvironmentVariables[$key] = $canary
	$info.EnvironmentVariables['ASS_TEST_CANARY'] = 'present'
	Assert-ChildExit $info
	Assert-Environment ( $env:WSLENV -ceq $original ) 'The calling environment changed.'
	Write-Output 'PASS WSL exports are isolated per managed launch.'

	return
}

$app = Join-Path $PSScriptRoot '..\app'
. ( Join-Path $app 'AgentsWSL.WorkspacePower.ps1' )
. ( Join-Path $app 'AgentsWSL.SshKeys.ps1' )

$cmd = Join-Path ( [Environment]::SystemDirectory ) 'cmd.exe'
$wsl = Join-Path ( [Environment]::SystemDirectory ) 'wsl.exe'

function Assert-Isolated( [Diagnostics.ProcessStartInfo] $Info ) {

	Assert-Environment ( $Info.FileName -ieq $wsl -and -not $Info.UseShellExecute ) 'A managed child bypassed the system WSL client.'
	Assert-Environment ( -not $Info.EnvironmentVariables.ContainsKey( 'WSLENV' ) ) 'A managed launch retained WSLENV.'
	Assert-Environment ( $Info.EnvironmentVariables['ASS_TEST_CANARY'] -ceq 'present' ) 'An unrelated Windows variable was removed.'

	# Substitute an inert executable AFTER building the actual environment.
	$Info.FileName = $cmd
	$Info.Arguments = '/d /c if defined WSLENV exit /b 17'
	$Info.CreateNoWindow = $true
	Assert-ChildExit $Info
}

Assert-Environment ( $env:WSLENV -ceq $canary ) 'The fixture did not inherit the export list.'
Assert-Isolated ( New-AgentsProcessStartInfo )
Assert-Isolated ( New-AgentsProcessStartInfo -Program $wsl.ToUpperInvariant() -Arguments '--list --quiet' )
Assert-Isolated ( New-AgentsWorkspaceCommand Agent ( [guid]::NewGuid() ) )

if ( $TestDistro ) {
	$arguments = "-d $TestDistro -u agent --cd /tmp --exec /usr/bin/printenv ASS_TEST_CANARY"

	foreach ( $managed in $false, $true, $false ) {
		$probe = if ( $managed ) {
			New-AgentsProcessStartInfo -Arguments $arguments
		} else {
			[Diagnostics.ProcessStartInfo]::new( $wsl, $arguments )
		}
		$probe.UseShellExecute        = $false
		$probe.CreateNoWindow         = $true
		$probe.RedirectStandardOutput = $true
		$child = [Diagnostics.Process]::Start( $probe )

		try {
			if ( -not $child.WaitForExit( 20000 ) ) {
				$child.Kill()
				throw 'The disposable WSL environment probe timed out.'
			}
			$value = $child.StandardOutput.ReadToEnd().Trim()

			if ( $managed ) {
				Assert-Environment ( $child.ExitCode -eq 1 -and -not $value ) 'WSL received a Windows export through a managed launch.'
			} else {
				Assert-Environment ( $child.ExitCode -eq 0 -and $value -ceq 'present' ) 'An ordinary WSL launch lost the Windows export.'
			}
		} finally {
			$child.Dispose()
		}
	}
}

& {
	function Get-Command( $Name, $CommandType, $ErrorAction ) {
		if ( $Name -eq 'wt.exe' ) { return @{ Source = 'fixture-terminal.exe' } }
	}

	function Start-Process( $FilePath, $ArgumentList, $WindowStyle ) {

		Assert-Environment ( ( $FilePath -eq 'fixture-terminal.exe' ) -eq $expectTerminal ) 'Unexpected terminal route.'
		if ( $expectedClient ) {
			Assert-Environment ($ArgumentList.EndsWith(' ' + $expectedClient)) 'Direct terminal client was lost.'
			$ArgumentList = $ArgumentList.Substring(0, $ArgumentList.Length - $expectedClient.Length - 1)
		}
		if ( $expectedPolicy ) {
			Assert-Environment ( $ArgumentList.EndsWith(' ' + $expectedPolicy) ) 'The terminal worker lost the pending policy hash.'
			$ArgumentList = $ArgumentList.Substring(0, $ArgumentList.Length - 65)
		}
		Assert-Environment ( $ArgumentList -match ' -File "[^"]+\\AgentsWSL\.Wsl\.ps1" ([a-zA-Z0-9+/=]+)$' ) 'A terminal command bypassed the worker or exposed raw arguments.'
		$launch = New-AgentsTerminalStartInfo $Matches[1]
		Assert-Environment ( $launch.Arguments -ceq $command -and -not $launch.CreateNoWindow ) 'Interactive launch arguments or console changed.'
		Assert-Isolated $launch
		++$script:launchCount
	}

	$script:launchCount = 0
	$expectedClient = ''
	$expectedPolicy = ''
	$command = '-d agents -u agent --cd /home/agent -- /usr/local/bin/agentswsl-launch'
	$expectTerminal = $app -notmatch ';'
	Start-AgentsWslTerminal $command -PreferTerminal
	$expectedPolicy = 'a' * 64
	Start-AgentsWslTerminal $command -PreferTerminal -AddingPolicyHash $expectedPolicy
	$command += ' codex'
	$expectedClient = 'codex'
	Start-AgentsWslTerminal $command -PreferTerminal -DirectClient codex -AddingPolicyHash $expectedPolicy
	$expectedPolicy = ''
	$expectedClient = ''
	$command = '--distribution-id {0:B} -u agent --cd / --exec /usr/local/bin/agentswsl-launch /usr/bin/env --chdir "/work/{1} & ; %path%" /bin/bash -l' -f [guid]::NewGuid(), [char]0x03a9
	$expectTerminal = $false
	Start-AgentsWslTerminal $command
	$baseCommand = $command
	foreach ( $expectedClient in 'grok', 'agy', 'claude' ) {
		$command = $baseCommand.Replace('/bin/bash -l', $expectedClient)
		Start-AgentsWslTerminal $command -DirectClient $expectedClient
	}
	Assert-Environment ( $script:launchCount -eq 7 ) 'Missing terminal launch.'
}

& {
	$hash = 'b' * 64
	$ownerId = [guid]::NewGuid()
	function Get-AgentsConfigPath { Join-Path (Split-Path -Parent $app) 'config/sandbox.psd1' }
	function Get-AgentsPolicyHash { return $hash }
	function Get-AgentsOwner { return @{ Id = $ownerId } }
	function Repair-AgentsGitGate {}
	function Test-AgentsLaunchPolicy { return $ready }
	function Get-AgentsAddingLaunchConfig { if ( $pending ) { return @{ Folders = @() } } }
	$ready = $pending = $false
	$start = [Diagnostics.ProcessStartInfo]::new('unused', '-d agents -u agent')
	foreach ( $pending in $false, $true ) {
		$stale = if ( $pending ) { 'c' * 64 } else { $hash }
		try { Initialize-AgentsTerminalWorkspace $start $stale; throw 'A stale override reached the terminal.' }
		catch { if ( $_.Exception.Message -notlike 'Folder access changed*' ) { throw } }
	}
	$pending = $true
	Initialize-AgentsTerminalWorkspace $start $hash
	Assert-Environment ($start.Arguments -ceq ('--distribution-id {0:B} -u agent' -f $ownerId)) 'The pending terminal did not bind to its owned distro.'
	$pending = $false
	$ready = $true
	Initialize-AgentsTerminalWorkspace $start $hash
}

# Unrelated Windows children and a subsequent ordinary WSL launch still inherit
# the operator's exports. Check the latter before substituting the inert probe.
$other = [Diagnostics.ProcessStartInfo]::new( $wsl, '-d other' )
$other.UseShellExecute = $false
$other.CreateNoWindow = $true
Assert-Environment ( $other.EnvironmentVariables['WSLENV'] -ceq $canary ) 'Another distro lost the export list.'
$other.FileName = $cmd
$other.Arguments = '/d /c if not defined WSLENV exit /b 18'
Assert-ChildExit $other
$observed = Invoke-AgentsSshTool $cmd '/d /c echo %WSLENV%'
Assert-Environment ( $observed -ceq $canary -and $env:WSLENV -ceq $canary ) 'The Windows tool or the parent process lost WSLENV.'
