# The monitor runs in its own runspace, with an inert owner, inventory and guest.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

function Assert-Exclusion ( $Condition, [string] $Message ) {
	if ( -not $Condition ) { throw $Message }
}

function Read-WatchRequests {
	foreach ( $line in [IO.File]::ReadAllLines( $log ) ) {
		[Text.Encoding]::UTF8.GetString( [Convert]::FromBase64String( $line ) ) | ConvertFrom-Json
	}
}

function Wait-WatchRequest ( [int] $Count ) {

	$timeout = [Diagnostics.Stopwatch]::StartNew()

	while ( $timeout.Elapsed.TotalSeconds -lt 12 ) {
		if ( $script:exclusionMonitor.Pending.IsCompleted ) {
			$pipeline = $script:exclusionMonitor.Pipeline
			[void] $pipeline.EndInvoke( $script:exclusionMonitor.Pending )
			throw "Exclusion monitor stopped. $($pipeline.Streams.Error)"
		}

		try { $requests = @( Read-WatchRequests ) } catch [IO.IOException] { $requests = @() }

		if ( $requests.Count -ge $Count ) { return $requests[-1] }
		Start-Sleep -Milliseconds 50
	}
	throw "Timed out waiting for watch request $Count."
}

$temp    = ( & "$PSScriptRoot\Get-FixtureRoot.ps1" ).TrimEnd( '\' )
$fixture = Join-Path $temp ('agents-exclusions-' + [guid]::NewGuid().ToString( 'N' ))
$worker  = Join-Path $fixture 'AgentsWSL.Exclusions.ps1'
$stubs   = Join-Path $fixture 'AgentsWSL.WorkspacePower.ps1'
$log     = Join-Path $fixture 'watch.log'
$stop    = [Threading.CancellationTokenSource]::new()
[void] [IO.Directory]::CreateDirectory( $fixture )

try {
	if ( -not ('AgentsWSLExclusionWatcher' -as [type]) ) {
		Add-Type -Path (Join-Path $PSScriptRoot '..\windows\AgentsWSL.ExclusionWatcher.cs')
	}
	[IO.File]::Copy( (Join-Path $PSScriptRoot '..\app\AgentsWSL.Exclusions.ps1'), $worker )
	[IO.File]::WriteAllText( (Join-Path $fixture 'AgentsWSL.Portable.ps1'), '' )
	[IO.File]::WriteAllText( (Join-Path $fixture 'AgentsWSL.Apply.ps1'), '' )
	[IO.File]::WriteAllText( $log, '' )
	[IO.File]::WriteAllText( $stubs, @'
function Get-AgentsConfigPath { Join-Path $PSScriptRoot 'settings.psd1' }
function Test-AgentsWorkerActive { [IO.File]::Exists( (Join-Path $PSScriptRoot 'busy') ) }
function Test-AgentsWorkspaceRunning { -not [IO.File]::Exists( (Join-Path $PSScriptRoot 'offline') ) }
function Get-AgentsWorkspaceOwner ( $Path, [switch] $RequireVerified ) {
	if ( -not $RequireVerified ) { throw 'Unverified workspace.' }
	return @{ Token = 'test-owner'; Id = 'd2da8823-16b5-4358-90d9-0866d00c5761' }
}
function Get-AgentsPolicyHash ( $Config ) { $Config.Revision }
function Get-AgentsInboxEntry ( $Config ) { @{ Mount = '/inbox' } }
function Test-AgentsVolumeMatch ( $Entry ) { $Entry.Mount -ne '/work/replaced' }
function Get-AgentsMountSource ( $Entry ) { Join-Path $PSScriptRoot ($Entry.Mount.Split('/')[-1]) }
function Get-AgentsGuestPolicyArguments ( $Config ) { @{ Fstab = 'table'; Globs = 'globs'; Roots = 'roots' } }
function Start-AgentsIndexBridge {
	[IO.File]::WriteAllText( (Join-Path $PSScriptRoot 'attached'), 'on' )
	return @{ Pending = @{ IsCompleted = $false } }
}
function Stop-AgentsIndexBridge ( $Job ) {
	[IO.File]::Delete( (Join-Path $PSScriptRoot 'attached') )
}
function Invoke-AgentsGuest ( $Action, $Values, $RegistrationId, $TimeoutSeconds, $CancellationToken ) {
	if ( $Action -cne 'watch' -or ($Values[0..3] -join ',') -cne 'test-owner,table,globs,roots' -or
		$RegistrationId -ne [guid]'d2da8823-16b5-4358-90d9-0866d00c5761' -or $TimeoutSeconds -ne 90 -or
		-not $CancellationToken.CanBeCanceled ) {
		throw 'Unexpected guest invocation.'
	}
	if ( [IO.File]::Exists( (Join-Path $PSScriptRoot 'legacy') ) ) {
		$missing = [InvalidOperationException]::new( 'Missing guest helper.' )
		$missing.Data['WslExitCode'] = 76
		throw $missing
	}

	$failing = [IO.File]::Exists( (Join-Path $PSScriptRoot 'fail') )
	[IO.File]::AppendAllText( (Join-Path $PSScriptRoot 'watch.log'), $Values[4] + [Environment]::NewLine )

	if ( $failing ) { throw 'Unacknowledged request.' }
	if ( [IO.File]::Exists( (Join-Path $PSScriptRoot 'audit') ) ) { return 'index' }
}
'@ )
	. $worker
	. $stubs
	$settings = @'
@{
	Revision = 'one'
	HiddenGlobs = @('*.key')
	Folders = @(@{ Mount = '/work/project' }, @{ Mount = '/work/late' }, @{ Mount = '/work/replaced' })
}
'@
	[IO.File]::WriteAllText( (Get-AgentsConfigPath), $settings )

	foreach ( $name in 'inbox', 'project', 'replaced' ) {
		[void] [IO.Directory]::CreateDirectory( (Join-Path $fixture $name) )
	}

	$state   = @{ Watcher = $null; Identity = ''; Session = '' }
	$control = @{ Paused = $false; Stop = $stop }

	try {
		foreach ( $marker in 'offline', 'busy' ) {
			$file = Join-Path $fixture $marker
			[IO.File]::WriteAllText( $file, '' )
			[void] (Sync-AgentsExclusionWatch $state $control)
			[IO.File]::Delete( $file )
		}
		Assert-Exclusion ( @(Read-WatchRequests).Count -eq 0 ) 'A stopped or busy workspace received a watch request.'
		$delay = Sync-AgentsExclusionWatch $state $control
		$first = Read-WatchRequests
		Assert-Exclusion ( $delay -eq 70 -and $first.session -cmatch '^[0-9a-f]{32}$' ) 'Invalid lease or session.'
		Assert-Exclusion ( ($first.roots -join ',') -ceq '/inbox,/work/project' ) 'Wrong watched roots.'
		Assert-Exclusion ( $first.changes.Count -eq 0 ) 'Unexpected changes on the initial request.'
		[void] (Sync-AgentsExclusionWatch $state $control)
		Assert-Exclusion ( $first.session -ceq $state.Session ) 'Heartbeat replaced a healthy watcher.'
		$state.Watcher.Dispose()
		[void] (Sync-AgentsExclusionWatch $state $control)
		Assert-Exclusion ( -not $state.Watcher -and @(Read-WatchRequests).Count -eq 2 ) 'Lost events renewed a lease.'
		[void] (Sync-AgentsExclusionWatch $state $control)
		Assert-Exclusion ( $first.session -cne $state.Session ) 'Recovery reused the previous session.'
		$previous = $state.Session
		[void] [IO.Directory]::CreateDirectory( (Join-Path $fixture 'late') )
		[void] (Sync-AgentsExclusionWatch $state $control)
		$latest = @( Read-WatchRequests )[-1]
		Assert-Exclusion ( $latest.session -cne $previous -and $latest.roots -ccontains '/work/late' ) 'Late share was ignored.'
		[IO.File]::WriteAllText( (Get-AgentsConfigPath), $settings.Replace( "'one'", "'two'" ) )
		[void] (Sync-AgentsExclusionWatch $state $control)
		Assert-Exclusion ( $latest.session -cne $state.Session ) 'A policy change reused a stale session.'
		$legacy = Join-Path $fixture 'legacy'
		[IO.File]::WriteAllText( $legacy, '' )
		$delay = Sync-AgentsExclusionWatch $state $control
		Assert-Exclusion ( $delay -eq 600 -and -not $state.Watcher ) 'An older installation should use its existing scanner.'
		[IO.File]::Delete( $legacy )
	} finally {
		Close-AgentsExclusionWatch $state
	}

	[IO.File]::WriteAllText( $log, '' )
	$script:workspacePowerJob = $script:wslShutdownJob = $null
	$script:protectionProcess = $null
	$script:mountChangeQueued = $script:mountBusy = $false
	$script:settingsRevision  = 'current'
	$script:config            = @{ HiddenGlobs = @() }
	Update-UiExclusionMonitor
	Assert-Exclusion ( -not $script:exclusionMonitor ) 'Unused exclusions started a monitor.'
	$script:config.HiddenGlobs = @('*.key')
	Update-UiExclusionMonitor
	$ready = Wait-WatchRequest 1
	Start-Sleep -Milliseconds 1850
	Assert-Exclusion ( @(Read-WatchRequests).Count -eq 1 ) 'The idle monitor called WSL again immediately.'
	$attached = Join-Path $fixture 'attached'
	Assert-Exclusion ( -not [IO.File]::Exists($attached) ) 'Idle monitoring pinned a guest process.'
	[IO.File]::WriteAllText( (Join-Path $fixture 'audit'), '' )
	$relative = "a space ' " + [char]0x03a9 + '.key'
	[IO.File]::WriteAllText( (Join-Path $fixture "project\$relative"), 'fixture' )
	$change = Wait-WatchRequest 2
	$wait = [Diagnostics.Stopwatch]::StartNew()
	while ( -not [IO.File]::Exists($attached) -and $wait.Elapsed.TotalSeconds -lt 6 ) {
		Start-Sleep -Milliseconds 100
	}
	Assert-Exclusion ( [IO.File]::Exists($attached) ) 'The requested audit did not start a relay.'
	[IO.File]::Delete( (Join-Path $fixture 'audit') )
	Assert-Exclusion ( $change.session -ceq $ready.session -and $change.changes.Count -eq 1 -and
		$change.changes[0][0] -ceq '/work/project' -and $change.changes[0][1] -ceq $relative ) 'Wrong change payload.'
	$failure = Join-Path $fixture 'fail'
	[IO.File]::WriteAllText( $failure, '' )
	[IO.File]::WriteAllText( (Join-Path $fixture 'inbox\new.key'), 'fixture' )
	$failed = Wait-WatchRequest 3
	Assert-Exclusion ( $failed.changes[0][0] -ceq '/inbox' ) 'Inbox event did not reach the guest.'
	[IO.File]::Delete( $failure )
	$script:settingsRevision = 'retry'
	Update-UiExclusionMonitor
	$retry = Wait-WatchRequest 4
	Assert-Exclusion ( $retry.session -cne $failed.session ) 'An unacknowledged batch did not force reconciliation.'
	$script:config.HiddenGlobs = @()
	Update-UiExclusionMonitor

	# A blocked pipe or slow guest must not hold Windows PowerShell open
	# after tray exit. Replace the client before starting any process.
	& {
		. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Apply.ps1')
		$script:DistroName = 'agents'

		function Start-AgentsPipeProcess ( $Info ) {
			$Info.FileName              = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
			$Info.Arguments             = '-NoProfile -NonInteractive -Command "Start-Sleep -Seconds 8"'
			$Info.RedirectStandardInput = $true
			$child = [Diagnostics.Process]::Start( $Info )
			$cancellation.CancelAfter( 200 )

			return $child
		}

		foreach ( $size in 8, 262144 ) {
			$cancellation = [Threading.CancellationTokenSource]::new()
			$cancelled    = $false
			$clock        = [Diagnostics.Stopwatch]::StartNew()

			try {
				Invoke-WslRoot ('x' * $size) -TimeoutSeconds 5 -CancellationToken $cancellation.Token
			} catch [OperationCanceledException] {
				$cancelled = $true
			} finally {
				$cancellation.Dispose()
			}
			Assert-Exclusion ( $cancelled -and $clock.Elapsed.TotalSeconds -lt 4 ) 'A stalled notification delayed exit.'
		}
	}

	Write-Output 'PASS Exclusion watcher lifecycle, background delivery, idle, policy and loss recovery.'
} finally {
	if ( (Get-Variable exclusionMonitor -Scope Script -ErrorAction SilentlyContinue) -and $script:exclusionMonitor ) {
		$script:exclusionMonitor.Control.Stop.Cancel()
		[void] $script:exclusionMonitor.Pending.AsyncWaitHandle.WaitOne( 5000 )
		Stop-UiExclusionMonitor
	}
	$stop.Dispose()
	$target = [IO.Path]::GetFullPath( $fixture )

	if ( [IO.Path]::GetDirectoryName( $target ) -eq $temp -and [IO.Path]::GetFileName( $target ) -cmatch '^agents-exclusions-[a-f0-9]{32}$' ) {
		Remove-Item -LiteralPath $target -Recurse -Force
	}
}
