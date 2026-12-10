# No live registrations, WSL commands, or installed settings are used.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.WorkspacePower.ps1')

function Assert-PowerResult($Condition, [string] $Message) {
	if ( -not $Condition ) { throw $Message }
}

function Assert-PowerError([scriptblock] $Operation, [string] $Pattern) {
	$message = ''
	try { $null = & $Operation } catch { $message = $_.Exception.Message }
	Assert-PowerResult ($message -like "*$Pattern*") "Expected '$Pattern', received '$message'."
}

$id = [guid]::NewGuid()
$registration = $id.ToString('B')
$script:DistroName = 'agents'
Assert-PowerResult ((New-AgentsWorkspaceCommand List $id).Arguments -ceq '--list --running --quiet') 'Inventory must never start a distro.'
Assert-PowerResult ((New-AgentsWorkspaceCommand Stop $id).Arguments -ceq '--terminate agents') 'Stop exceeded the managed distro.'
Assert-PowerResult ((New-AgentsWorkspaceCommand Agent $id).Arguments -ceq "--distribution-id $registration -u agent --cd / --exec /usr/bin/id -un") 'Wrong start target or identity.'
Assert-PowerError { New-AgentsWorkspaceCommand Agent ([guid]::Empty) } 'registration is required'

# Exercise the real process/pipe handling against an inert local process.
& {
	function New-AgentsWorkspaceCommand($Command, $RegistrationId) {
		$info = New-Object Diagnostics.ProcessStartInfo
		$info.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
		$info.UseShellExecute = $false
		$info.CreateNoWindow = $true
		$info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
		$info.Arguments = switch ( $Command ) {
			'List'  { '-NoProfile -NonInteractive -Command "[Console]::WriteLine(''agents'')"' }
			'Error' { '-NoProfile -NonInteractive -Command "[Console]::Error.WriteLine(''fixture failure''); exit 7"' }
			'Wait'  { '-NoProfile -NonInteractive -Command "Start-Sleep -Seconds 30"' }
			default { throw 'Unexpected fixture command.' }
		}
		return $info
	}
	Assert-PowerResult (Test-AgentsWorkspaceRunning) 'Running inventory was lost.'
	Assert-PowerError { Invoke-AgentsWorkspaceCommand Error } 'fixture failure'
	Assert-PowerError { Invoke-AgentsWorkspaceCommand Wait -TimeoutSeconds 1 } 'timed out (1 s)'
}

$directory = Join-Path ([IO.Path]::GetTempPath()) ('agents-power-' + $id.ToString('N'))
[void][IO.Directory]::CreateDirectory($directory)
$config = Join-Path $directory 'settings.psd1'
[IO.File]::WriteAllText($config, '@{}')

function Reset-PowerScenario {
	$script:observed     = New-Object 'Collections.Generic.List[string]'
	$script:running      = $false
	$script:busy         = $false
	$script:verified     = $true
	$script:owner        = [pscustomobject]@{ Id = $registration; Token = [guid]::NewGuid().ToString('N') }
	$script:nextOwner    = $null
	$script:guestFailure = $false
	$script:user         = 'agent'
	$script:stopFailed   = $false
}

function Get-AgentsConfigPath { return $config }
function Get-AgentsOwner($Config) { return $script:owner }
function Test-AgentsLaunchPolicy($Config) { return $script:verified }
function Enter-AgentsWorker {
	if ( $script:busy ) { throw 'A sandbox update is already running.' }
	return (New-Object Threading.Mutex($true))
}
function Invoke-AgentsWorkspaceCommand($Command, [guid] $RegistrationId, $TimeoutSeconds) {
	$script:observed.Add($Command)
	Assert-PowerResult ($TimeoutSeconds -gt 0 -and $TimeoutSeconds -le 30) 'A native call has no time limit.'
	switch ( $Command ) {
		'List' {
			if ( $script:running ) { return ('unrelated' + [Environment]::NewLine + 'agents') }
			return 'unrelated-agents'
		}
		'Stop' {
			if ( $script:stopFailed ) { throw 'fixture stop failed' }
			$script:running = $false
		}
		'Agent' {
			Assert-PowerResult ($RegistrationId -eq $id) 'An unpinned launch was attempted.'
			$script:running = $true
			return $script:user
		}
		default { throw 'Unexpected WSL call.' }
	}
}
function Invoke-AgentsGuest($Action, $Values, [guid] $RegistrationId, $TimeoutSeconds) {
	$script:observed.Add($Action)
	Assert-PowerResult ($Action -ceq 'ownership' -and @($Values).Count -eq 1 -and $Values[0] -ceq $script:owner.Token) 'Wrong guest action or token.'
	Assert-PowerResult ($RegistrationId -eq $id -and $TimeoutSeconds -eq 20) 'Guest ownership was unpinned or unbounded.'
	if ( $script:guestFailure ) { throw 'Guest identity mismatch.' }
	if ( $script:nextOwner ) { $script:owner = $script:nextOwner }
}

try {
	Reset-PowerScenario
	Assert-PowerResult (@(Invoke-AgentsWorkspacePower Stop).Count -eq 0) 'Offline Stop returned unexpected output.'
	Assert-PowerResult (($script:observed -join ',') -ceq 'List') 'Offline Stop started a guest.'

	Reset-PowerScenario
	$script:verified = $false
	$script:running = $true
	Assert-PowerResult (@(Invoke-AgentsWorkspacePower Stop).Count -eq 0) 'Stop returned a registration.'
	Assert-PowerResult (($script:observed -join ',') -ceq 'List,ownership,Stop,List') 'Stop missed an ownership or offline check.'

	Reset-PowerScenario
	Assert-PowerResult ((Invoke-AgentsWorkspacePower Start) -ceq $registration) 'Cold start did not return the registration.'
	Assert-PowerResult (($script:observed -join ',') -ceq 'Agent,ownership') 'Unexpected cold start work.'

	Reset-PowerScenario
	Assert-PowerResult ((Invoke-AgentsWorkspacePower Restart) -ceq $registration) 'Offline restart failed.'
	Assert-PowerResult (($script:observed -join ',') -ceq 'List,Agent,ownership') 'Offline restart attempted a termination.'

	Reset-PowerScenario
	$script:running = $true
	Assert-PowerResult ((Invoke-AgentsWorkspacePower Restart) -ceq $registration) 'Running restart failed.'
	Assert-PowerResult (($script:observed -join ',') -ceq 'List,ownership,Stop,List,Agent,ownership') 'Restart did not observe offline before starting.'

	foreach ( $action in 'Start', 'Restart' ) {
		Reset-PowerScenario
		$script:verified = $false
		Assert-PowerError { Invoke-AgentsWorkspacePower $action } 'verify the current permissions'
		Assert-PowerResult ($script:observed.Count -eq 0) 'An unverified policy reached WSL.'
	}
	foreach ( $file in 'mount-transaction.json', 'queued-folder-policy.sha256' ) {
		Reset-PowerScenario
		$marker = Join-Path $directory $file
		[IO.File]::WriteAllText($marker, 'pending')
		Assert-PowerError { Invoke-AgentsWorkspacePower Stop } 'folder update is pending'
		Assert-PowerResult ($script:observed.Count -eq 0) 'A pending change was interrupted.'
		[IO.File]::Delete($marker)
	}
	Reset-PowerScenario
	$script:busy = $true
	Assert-PowerError { Invoke-AgentsWorkspacePower Restart } 'update is already running'
	Assert-PowerResult ($script:observed.Count -eq 0) 'Power interrupted a running update.'

	Reset-PowerScenario
	$script:owner = $null
	Assert-PowerError { Invoke-AgentsWorkspacePower Stop } 'ownership is unconfirmed'
	Assert-PowerResult ($script:observed.Count -eq 0) 'Unknown ownership was accepted.'

	Reset-PowerScenario
	$script:owner | Add-Member NoteProperty PendingAction 'claim'
	Assert-PowerError { Invoke-AgentsWorkspacePower Stop } 'ownership is unconfirmed'
	Assert-PowerResult ($script:observed.Count -eq 0) 'Pending ownership was accepted.'

	Reset-PowerScenario
	$script:running = $true
	$script:guestFailure = $true
	Assert-PowerError { Invoke-AgentsWorkspacePower Restart } 'identity mismatch'
	Assert-PowerResult (($script:observed -join ',') -ceq 'List,ownership') 'Guest failure was ignored.'

	Reset-PowerScenario
	$script:running = $true
	$script:nextOwner = [pscustomobject]@{ Id = [guid]::NewGuid().ToString('B'); Token = $script:owner.Token }
	Assert-PowerError { Invoke-AgentsWorkspacePower Stop } 'ownership changed'
	Assert-PowerResult (($script:observed -join ',') -ceq 'List,ownership') 'A replacement registration was stopped.'

	Reset-PowerScenario
	$script:running = $true
	$script:stopFailed = $true
	Assert-PowerError { Invoke-AgentsWorkspacePower Restart } 'fixture stop failed'
	Assert-PowerResult (($script:observed -join ',') -ceq 'List,ownership,Stop') 'Restart proceeded after a failed stop.'
	Assert-PowerError { Wait-AgentsWorkspaceStopped -TimeoutMilliseconds 0 } 'still reports agents running'

	Reset-PowerScenario
	$script:user = 'root'
	Assert-PowerError { Invoke-AgentsWorkspacePower Start } 'did not start as agent'
	Assert-PowerResult (($script:observed -join ',') -ceq 'Agent') 'An unexpected guest account was accepted.'
} finally {
	[IO.Directory]::Delete($directory, $true)
}
'PASS: workspace power commands, ownership, readiness, concurrency, timeouts and distro scope.'
