# Opt-in integration test. Only use an already-running, verified AgentSubSystem distro.
param( [switch] $MeasureIdle )

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'app\AgentsWSL.Portable.ps1')
. (Join-Path $root 'app\AgentsWSL.Apply.ps1')
$script:DistroName = 'agents'
$running = Invoke-AgentsWslText '--list --running --quiet' 'Unable to list running WSL distributions.'

if ( $script:DistroName -notin ($running -split '\r?\n') ) {
	throw 'Start the managed distro before running the exclusion integration test.'
}
$owner = Get-AgentsOwner (Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath))
$id    = [guid]$owner.Id
Invoke-AgentsGuest ownership @($owner.Token) -RegistrationId $id -TimeoutSeconds 30

if ( -not ('AgentsWSLExclusionWatcher' -as [type]) ) {
	Add-Type -Path (Join-Path $root 'windows\AgentsWSL.ExclusionWatcher.cs')
}

function Wait-FixtureMessage ( [string] $Expected ) {

	$message = $shell.StandardOutput.ReadLineAsync()

	if ( -not $message.Wait( 20000 ) ) { throw "Timed out waiting for '$Expected'." }

	if ( $Expected -ceq 'counts' -and $message.Result -cmatch '^counts ([1-9][0-9]*) ([1-9][0-9]*) ([1-9][0-9]*) ([0-9]+)$' ) {
		Write-Output ("Recorded $($Matches[1]) find calls at baseline, $($Matches[2]) after missed events, $($Matches[3]) after expiry, " +
			"0 across 5 idle checks ($($Matches[4]) ms total).")

		return
	}

	if ( $message.Result -cne $Expected -or $Expected -ceq 'counts' ) {
		if ( $errors.Wait( 2000 ) ) { throw "Expected '$Expected'. $($errors.Result)" }
		throw "Expected '$Expected', received '$($message.Result)'."
	}
}

function Send-FixtureChanges ( [string[]] $Expected = @() ) {

	$changes  = [Collections.Generic.List[string[]]]::new()
	$received = @()
	$timeout  = [Diagnostics.Stopwatch]::StartNew()

	do {
		$batch = $watcher.Snapshot()

		if ( $null -eq $batch ) { throw 'The Windows change stream was lost.' }

		foreach ( $item in $batch ) {
			if ( $item[0] -cne $share ) { throw 'Unexpected Windows watch root.' }
			$received += $item[1]
			$changes.Add( [string[]]@('/tmp/share', $item[1]) )
		}
		$missing = @($Expected | Where-Object { $_ -cnotin $received })

		if ( $timeout.ElapsedMilliseconds -gt 10000 ) { throw "Missing notifications for $missing." }

		if ( $missing.Count ) { Start-Sleep -Milliseconds 50 }
	} while ( $missing.Count )

	$request = @{ session = $session; roots = @('/tmp/share'); changes = $changes.ToArray() }
	$payload = ConvertTo-Json -InputObject $request -Compress -Depth 6
	Send-FixtureData $payload
}

function Send-FixtureData ( [string] $Text ) {
	$shell.StandardInput.WriteLine( [Convert]::ToBase64String( [Text.Encoding]::UTF8.GetBytes( $Text ) ) )
}

$name    = 'agentswsl-events-' + [guid]::NewGuid().ToString( 'N' )
$session = [guid]::NewGuid().ToString( 'N' )
$temp    = ( & "$PSScriptRoot\Get-FixtureRoot.ps1" ).TrimEnd( '\' )
$fixture = Join-Path $temp $name
$shell   = $watcher = $null

if ( Test-Path -LiteralPath $fixture ) { throw 'The temporary test directory already exists.' }

try {
	$share = [IO.Directory]::CreateDirectory( (Join-Path $fixture 'share') ).FullName
	$tree  = [IO.Directory]::CreateDirectory( (Join-Path $fixture 'incoming tree') ).FullName
	$other = [IO.Directory]::CreateDirectory( (Join-Path $fixture 'outside') ).FullName
	[IO.File]::WriteAllText( (Join-Path $other 'outside.hidden'), 'outside' )
	Initialize-AgentsFolderPath
	$junction = Join-Path $share 'junction'
	$volume = [AgentsWSL.FolderPath]::VolumeRoot( [IO.Path]::GetPathRoot( $other ) )
	[AgentsWSL.FolderPath]::EnsureJunction( $junction, $volume + $other.Substring(3) )

	foreach ( $file in 'baseline.hidden', 'original.txt', 'guest.txt', 'allowed.txt' ) {
		[IO.File]::WriteAllText( (Join-Path $share $file), 'sample' )
	}
	[IO.File]::WriteAllText( (Join-Path $tree 'nested.hidden'), 'nested' )
	$watcher = [AgentsWSLExclusionWatcher]::new( [string[]]@($share) )

	$arguments = '--distribution-id ' + $id.ToString( 'B' ) + ' -u root --cd / --exec /usr/bin/timeout -k 3s 180s ' +
		'/usr/bin/unshare --mount --pid --fork --mount-proc --propagation private /bin/bash -s'
	$start = New-AgentsProcessStartInfo -Arguments $arguments
	$start.RedirectStandardOutput = $start.RedirectStandardError = $true
	$shell  = Start-AgentsPipeProcess $start
	$errors = $shell.StandardError.ReadToEndAsync()
	$shell.StandardInput.NewLine   = [char]10
	$shell.StandardInput.AutoFlush = $true

	# Run the driver from stdin. Keep the fixture path and event names out of shell syntax.
	$driver  = [IO.File]::ReadAllText( (Join-Path $PSScriptRoot 'Test-ExclusionEvents.sh') ).Replace( [string][char]13, '' )
	$encoded = [Convert]::ToBase64String( [Text.Encoding]::UTF8.GetBytes( $driver ) )
	$shell.StandardInput.WriteLine( 'exec /bin/bash -c "$(printf %s ' + $encoded + ' | base64 -d)"' )
	Wait-FixtureMessage 'private'
	Send-FixtureData $share

	foreach ( $file in 'guest\hide-secrets.sh', 'guest\watch-exclusions.py' ) {
		Send-FixtureData ( [IO.File]::ReadAllText( (Join-Path $root $file) ).Replace( [string][char]13, '' ) )
	}
	Send-FixtureChanges
	Wait-FixtureMessage 'baseline'
	[IO.File]::WriteAllText( (Join-Path $share 'host.hidden'), 'host' )
	[IO.File]::Move( (Join-Path $share 'original.txt'), (Join-Path $share 'renamed.HIDDEN') )
	[IO.Directory]::Move( $tree, (Join-Path $share 'incoming tree') )
	Send-FixtureChanges @('host.hidden', 'renamed.HIDDEN', 'incoming tree')
	Wait-FixtureMessage 'guest'
	Send-FixtureChanges @('guest.hidden', 'guest-renamed.hidden')
	Wait-FixtureMessage 'readonly'
	$hidden = [IO.Directory]::CreateDirectory( (Join-Path $share 'folder.hidden') )
	[IO.File]::WriteAllText( (Join-Path $hidden.FullName 'inside.txt'), 'private' )
	[IO.File]::WriteAllText( (Join-Path $share 'readonly.hidden'), 'readonly' )
	Send-FixtureChanges @('folder.hidden', 'readonly.hidden')
	Wait-FixtureMessage 'idle'

	if ( $MeasureIdle ) {
		$before = [Diagnostics.Process]::GetCurrentProcess().TotalProcessorTime
		Start-Sleep -Seconds 70
		$used = [Diagnostics.Process]::GetCurrentProcess().TotalProcessorTime - $before
		if ( $watcher.Pending ) { throw 'Unexpected Windows events during the idle interval.' }
		Write-Output ('Idle listener process CPU time across 70 s: {0:N0} ms.' -f $used.TotalMilliseconds)
	}

	Send-FixtureChanges
	Wait-FixtureMessage 'gap'

	# Reproduce an event lost between disposing an old listener and arming its replacement.
	$watcher.Dispose()
	[IO.File]::WriteAllText( (Join-Path $share 'missed.hidden'), 'missed' )
	$session = [guid]::NewGuid().ToString( 'N' )
	$watcher = [AgentsWSLExclusionWatcher]::new( [string[]]@($share) )
	Send-FixtureChanges
	Wait-FixtureMessage 'counts'

	Initialize-AgentsIndex
	$cache = Join-Path $fixture 'index'
	$token = [Threading.CancellationToken]::None

	foreach ( $pass in 'initial', 'duplicate', 'remount', 'after guest edit', 'reconnect', 'audit' ) {
		$line = $shell.StandardOutput.ReadLineAsync()
		if ( -not $line.Wait( 15000 ) -or -not $line.Result ) {
			if ( $errors.Wait( 1000 ) ) { throw "Guest discovery failed. $($errors.Result)" }
			throw 'Missing index request.'
		}
		$request = ConvertFrom-Json -InputObject $line.Result
		$force   = $pass -eq 'audit'
		$workers = if ( $pass -in 'reconnect', 'audit' ) { 0 } else { 2 }
		if ( $request.source -ne $share -or $request.leaf -cne 'share' -or
			($request.globs -join ',') -cne '*.hidden' -or $request.force -ne $force -or $request.workers -ne $workers ) {
			throw 'Unexpected native scan request.'
		}
		$result = [AgentsWSLExclusionCache]::Discover( $cache, $share, @('*.hidden'), 2, $force, $token )
		if ( $force -and $result.Method -ne 'scan' ) { throw 'An audit reused a cached index.' }
		$reply = New-AgentsIndexReply $request $result
		if ( ($reply.probes -join ',') -cne 'guest-link,junction' -or
			$reply.matches -like 'junction/*' -or $reply.matches -like 'guest-link/*' ) {
			throw 'Expected two link checks without following their targets.'
		}
		Send-AgentsIndexLine $shell.StandardInput.BaseStream (ConvertTo-Json -InputObject $reply -Compress) $token
		Write-Output "Private discovery pass $pass used $($result.Method)."
	}

	$shell.StandardInput.Close()
	Wait-FixtureMessage 'indexed'

	if ( -not $shell.WaitForExit( 5000 ) -or $shell.ExitCode -ne 0 ) { throw 'The private namespace failed to exit cleanly.' }

	if ( [IO.File]::ReadAllText( (Join-Path $share 'guest.hidden') ) -cne 'guest' ) {
		throw 'The masked guest write did not preserve the original file on Windows.'
	}
	foreach ( $group in 0..3 ) {
		foreach ( $leaf in 0..7 ) {
			$original = Join-Path $share "batch-$group\$leaf.hidden"
			if ( [IO.File]::ReadAllText( $original ) -cne 'private' ) {
				throw 'A staged mask changed a Windows file.'
			}
		}
	}
	Write-Output 'PASS  Initial protection, Windows and WSL edits, subtree moves, links, batch replay, idle checks and recovery.'
} finally {
	if ( $watcher ) { $watcher.Dispose() }

	if ( $shell ) {
		$shell.StandardInput.Close()

		if ( -not $shell.WaitForExit( 5000 ) ) { $shell.Kill() }
		$shell.Dispose()
	}

	if ( [IO.Directory]::Exists( $fixture ) -and (Resolve-Path -LiteralPath $fixture).Path -ceq (Join-Path $temp $name) -and
		-not ((Get-Item -LiteralPath $fixture).Attributes -band [IO.FileAttributes]::ReparsePoint) ) {
		if ( $junction -and [IO.Directory]::Exists( $junction ) ) {
			[IO.Directory]::Delete( $junction, $false )
		}
		Remove-Item -LiteralPath $fixture -Force -Recurse
	}
}
