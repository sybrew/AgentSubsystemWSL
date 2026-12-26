# Windows notifications on disposable folders only, without the app, WSL or a desktop.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

if ( -not ( 'AgentsWSLExclusionWatcher' -as [type] ) ) {
	Add-Type -Path ( Join-Path $PSScriptRoot '..\windows\AgentsWSL.ExclusionWatcher.cs' )
}

if ( -not ( 'AgentsWSL.FolderPath' -as [type] ) ) {
	Add-Type -Path ( Join-Path $PSScriptRoot '..\windows\AgentsWSL.FolderPath.cs' )
}

function Assert-Watch ( $Value, [string] $Message ) {
	if ( -not $Value ) { throw $Message }
}

function Wait-WatchTarget ( [string] $Root, [string] $Relative ) {

	$clock = [Diagnostics.Stopwatch]::StartNew()

	while ( $clock.Elapsed.TotalSeconds -lt 5 ) {
		if ( $watch.Pending ) {
			$batch = $watch.Snapshot()
			Assert-Watch ( $null -ne $batch ) 'A Windows watcher unexpectedly lost its event stream.'

			foreach ( $item in $batch ) {
				if ( $item.Length -eq 2 -and $item[0] -ceq $Root -and $item[1] -ceq $Relative ) { return }
			}
		}
		Start-Sleep -Milliseconds 20
	}
	throw "Missing Windows notification for $Relative."
}

function Assert-WatchLost ( [string] $Reason ) {
	Assert-Watch ( $null -eq $watch.Snapshot() -and $watch.Pending -and $null -eq $watch.Snapshot() ) $Reason
}

$parent  = & "$PSScriptRoot\Get-FixtureRoot.ps1"
$fixture = Join-Path $parent ( 'agentswsl-watch-' + [guid]::NewGuid().ToString( 'N' ) )
$first   = Join-Path $fixture 'shared one'
$second  = Join-Path $fixture 'shared two'
$source  = Join-Path $fixture 'mount-source'
$staged  = Join-Path $fixture 'staged'
$watch   = $null

try {
	[void][IO.Directory]::CreateDirectory( ( Join-Path $first 'deeper' ) )
	[void][IO.Directory]::CreateDirectory( $second )
	[void][IO.Directory]::CreateDirectory( $staged )
	[IO.File]::WriteAllText( ( Join-Path $staged '.secret' ), 'fixture' )

	# Monitor the second directory through a real volume-bound mount source.
	$volume = [AgentsWSL.FolderPath]::VolumeRoot( [IO.Path]::GetPathRoot( $second ) )
	[AgentsWSL.FolderPath]::EnsureJunction( $source, ( $volume + $second.Substring( 3 ) ) )
	$watch = [AgentsWSLExclusionWatcher]::new( [string[]]@( $first, $source ) )
	Assert-Watch ( -not $watch.Pending -and $watch.Snapshot().Length -eq 0 ) 'An idle watcher scheduled work.'

	$name = 'deeper/.hidden ' + [char]0x03A9 + '.key'
	$file = Join-Path $first $name
	[IO.File]::WriteAllText( $file, 'initial' )
	Wait-WatchTarget $first $name
	$target = Join-Path $first '.new'
	[IO.File]::Move( $file, $target )
	Wait-WatchTarget $first '.new'
	[IO.Directory]::Move( $staged, ( Join-Path $second 'incoming' ) )
	Wait-WatchTarget $source 'incoming'
	[IO.Directory]::Move( ( Join-Path $second 'incoming' ), ( Join-Path $second 'renamed' ) )
	Wait-WatchTarget $source 'renamed'

	$replacement = Join-Path $fixture 'replacement'
	[IO.File]::WriteAllText( $replacement, 'new' )
	[IO.File]::Replace( $replacement, $target, ( Join-Path $fixture 'backup' ) )
	Wait-WatchTarget $first '.new'
	[IO.File]::AppendAllText( $target, 'same name' )
	Start-Sleep -Milliseconds 100
	Assert-Watch ( -not $watch.Pending ) 'A content-only change scheduled another filename check.'

	# Moving the old root and creating a new one at its path can leave the old handle alive.
	[IO.Directory]::Move( $second, ( Join-Path $fixture 'elsewhere' ) )
	[void][IO.Directory]::CreateDirectory( $second )
	Assert-WatchLost 'A replacement root was treated as a healthy watch.'
	$watch.Dispose()
	$watch = [AgentsWSLExclusionWatcher]::new( [string[]]@( $first ) )

	# Inject deterministic bursts and kernel buffer loss via the same callbacks
	# as real notifications, without creating thousands of temporary files.
	$flags  = [Reflection.BindingFlags]'NonPublic, Instance'
	$roots  = $watch.GetType().GetField( 'roots', $flags ).GetValue( $watch )
	$stream = $roots[0].Watcher
	$create = $stream.GetType().GetMethod( 'OnCreated', $flags )

	foreach ( $name in 'parent', 'parent', 'parent\child', 'Parent' ) {
		$eventArgs = [IO.FileSystemEventArgs]::new( 'Created', $first, $name )
		$create.Invoke( $stream, @( $eventArgs ) )
	}
	$batch = $watch.Snapshot()
	Assert-Watch ( $batch.Length -eq 2 -and -not $watch.Pending ) 'Duplicate events, subtrees or case changes were mishandled.'

	$overflow = [IO.ErrorEventArgs]::new( [IO.InternalBufferOverflowException]::new() )
	$stream.GetType().GetMethod( 'OnError', $flags ).Invoke( $stream, @( $overflow ) )
	Assert-WatchLost 'A buffer overflow did not require a new watcher and reconciliation.'
	$watch.Dispose()
	$watch = [AgentsWSLExclusionWatcher]::new( [string[]]@( $first ) )
	$roots = $watch.GetType().GetField( 'roots', $flags ).GetValue( $watch )

	for ( $i = 0; $i -lt 4097; ++$i ) {
		$eventArgs = [IO.FileSystemEventArgs]::new( 'Created', $first, "change$i" )
		$create.Invoke( $roots[0].Watcher, @( $eventArgs ) )
	}
	Assert-WatchLost 'A queue overflow returned an incomplete batch.'
	$watch.Dispose()
	$watch = [AgentsWSLExclusionWatcher]::new( [string[]]@( $first ) )
	Assert-Watch ( $watch.Snapshot().Length -eq 0 ) 'Reattachment inherited stale events.'
	$watch.Dispose()
	Assert-WatchLost 'A disposed watcher was reported healthy.'
	Write-Output 'PASS  Exclusion notifications, replacements, subtree moves, coalescing, idle and recovery.'
} finally {
	if ( $watch ) { $watch.Dispose() }

	if ( [AgentsWSL.FolderPath]::Inspect( $source ) -ne 'Missing' ) {
		[IO.Directory]::Delete( $source, $false )
	}

	if ( [IO.Directory]::Exists( $fixture ) ) {
		Assert-Watch ( [IO.Path]::GetDirectoryName( $fixture ) -eq $parent.TrimEnd( '\' ) ) 'Unexpected temporary path.'
		[IO.Directory]::Delete( $fixture, $true )
	}
}
