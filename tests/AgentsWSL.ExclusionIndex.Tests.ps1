# NTFS enumeration and journal replay with synthetic local trees only.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

if ( -not ( 'AgentsWSLExclusionIndex' -as [type] ) ) {
	Add-Type -Path ( Join-Path $PSScriptRoot '..\windows\AgentsWSL.ExclusionIndex.cs' )
}

if ( -not ( 'AgentsWSL.FolderPath' -as [type] ) ) {
	Add-Type -Path ( Join-Path $PSScriptRoot '..\windows\AgentsWSL.FolderPath.cs' )
}

function Assert-IndexResult ( $Condition, [string] $Message ) {
	if ( -not $Condition ) { throw $Message }
}

function Assert-IndexFailure ( [scriptblock] $Action, [type] $Expected ) {

	try {
		$null = & $Action
	} catch {
		if ( $Expected.IsInstanceOfType( $_.Exception.GetBaseException() ) ) { return }
		throw
	}

	throw "Expected an indexing failure of type $Expected."
}

function Assert-IndexReplay ( [uint64[]] $Parents, [int] $Workers = 1 ) {

	$dirty = [Collections.Generic.HashSet[uint64]]::new( $Parents )
	$index.ApplyChanges( $root, $patterns, $dirty, $Workers, $token )
	$fresh = [AgentsWSLExclusionIndex]::Scan( $root, $patterns, 1, $token )
	Assert-IndexResult ( $index.Entries -eq $fresh.Entries ) 'Replay counted the wrong number of entries.'
	Assert-IndexResult ( $index.Matches.SetEquals( $fresh.Matches ) ) 'Replay disagrees with a full scan.'
	Assert-IndexResult ( $index.Probes.SetEquals( $fresh.Probes ) ) 'Replay left incorrect links for the guest.'
	Assert-IndexResult ( $index.Directories.Count -eq $fresh.Directories.Count ) 'A stale directory survived.'

	foreach ( $item in $fresh.Directories.GetEnumerator() ) {
		$node = $index.Directories[$item.Key]
		Assert-IndexResult ( $node.Parent -eq $item.Value.Parent -and $node.Name -ceq $item.Value.Name -and
			$node.Entries -eq $item.Value.Entries ) 'Replay lost the directory identity or direct entry count.'
	}
}

# Exercise the exact tag decision without a real sync provider or developer mode.
$probe = [AgentsWSLExclusionIndex].GetMethod( 'NeedsProbe', [Reflection.BindingFlags]'Static, NonPublic' )
$base  = [Convert]::ToUInt32( '9000001A', 16 )

foreach ( $variant in 0..15 ) {
	$tag = [uint32]( $base + $variant * 4096 )

	foreach ( $excluded in $false, $true ) {
		Assert-IndexResult ( -not $probe.Invoke( $null, @( $tag, $excluded ) ) ) 'A cloud placeholder was treated as a link.'
	}
}

foreach ( $hex in 'A0000003', 'A000000C', 'A000001D' ) {
	$tag = [Convert]::ToUInt32( $hex, 16 )
	Assert-IndexResult ( $probe.Invoke( $null, @( $tag, $false ) ) ) 'A known link was not sent to the guest.'
	Assert-IndexFailure { $probe.Invoke( $null, @( $tag, $true ) ) } ([NotSupportedException])
}

foreach ( $hex in '00000000', '9001001A', '9000001B', 'A000001A' ) {
	$tag = [Convert]::ToUInt32( $hex, 16 )
	Assert-IndexFailure { $probe.Invoke( $null, @( $tag, $false ) ) } ([NotSupportedException])
}

$parent   = & "$PSScriptRoot\Get-FixtureRoot.ps1"
$fixture  = Join-Path $parent ( 'agentswsl-index-' + [guid]::NewGuid().ToString( 'N' ) )
$root     = Join-Path $fixture 'shared tree'
$first    = Join-Path $root 'first'
$nested   = Join-Path $first 'nested'
$other    = Join-Path $root 'other'
$stage    = Join-Path $fixture 'stage'
$junction = Join-Path $first 'junction'
$patterns = [string[]]@( '*.key', '.env', 'a*a', 'pre*Mid**end', '*secret*' )
$token    = [Threading.CancellationToken]::None
$stopped  = [Threading.CancellationToken]::new( $true )

try {
	[void][IO.Directory]::CreateDirectory( $nested )
	[void][IO.Directory]::CreateDirectory( $other )
	[void][IO.Directory]::CreateDirectory( ( Join-Path $root 'pruned.key' ) )
	[void][IO.Directory]::CreateDirectory( ( Join-Path $stage 'incoming' ) )
	[IO.File]::WriteAllText( ( Join-Path $stage 'incoming\new.key' ), 'fixture' )
	$name = 'first/nested/' + [char]0x03A9 + '.KEY'

	foreach ( $entry in @( '.ENV', 'pruned.key/skip.key', 'a', 'aa', 'prefixMIDdleEnd', 'preENDmid',
		'first/.env.txt', 'other/noSecretHere', 'other/post.key.txt', $name ) ) {
		[IO.File]::WriteAllText( ( Join-Path $root $entry ), 'fixture' )
	}

	$index = [AgentsWSLExclusionIndex]::Scan( $root, $patterns, 4, $token )
	$expected = [string[]]@( '.ENV', 'pruned.key', 'aa', 'prefixMIDdleEnd', 'other/noSecretHere', $name )
	Assert-IndexResult ( $index.Matches.SetEquals( $expected ) ) 'Names, casing, pruning or wildcard matching changed.'
	Assert-IndexResult ( $index.Entries -eq 13 -and $index.Directories.Count -eq 4 ) 'Incorrect initial counts.'
	Assert-IndexResult ( $index.RootId -eq [AgentsWSLExclusionIndex]::GetRootId( $root ) ) 'Missing root ID.'
	$firstId  = [AgentsWSLExclusionIndex]::GetRootId( $first )
	$otherId  = [AgentsWSLExclusionIndex]::GetRootId( $other )
	$nestedId = [AgentsWSLExclusionIndex]::GetRootId( $nested )
	$stageId  = [AgentsWSLExclusionIndex]::GetRootId( $stage )

	# An unreported change in an unrelated branch must not trigger a full walk.
	[IO.File]::WriteAllText( ( Join-Path $other '.env' ), 'fixture' )
	[IO.File]::Move( ( Join-Path $first '.env.txt' ), ( Join-Path $first '.env' ) )
	$dirty = [Collections.Generic.HashSet[uint64]]::new( [uint64[]]@( $firstId, $stageId ) )
	$index.ApplyChanges( $root, $patterns, $dirty, $token )
	Assert-IndexResult ( $index.Matches.Contains( 'first/.env' ) -and
		-not $index.Matches.Contains( 'other/.env' ) ) 'Unrelated branch rescanned or renamed file missed.'
	Assert-IndexReplay @( $otherId )

	# Cross-parent move, dirty descendants of retired directories, renames
	# across a pattern boundary, and a replacement at the same path.
	[IO.Directory]::Move( $nested, ( Join-Path $other 'renamed' ) )
	Assert-IndexReplay @( $nestedId, $otherId, $firstId )
	[IO.Directory]::Move( ( Join-Path $other 'renamed' ), ( Join-Path $other 'hidden.key' ) )
	Assert-IndexReplay @( $nestedId, $otherId )
	[IO.Directory]::Move( ( Join-Path $other 'hidden.key' ), $nested )
	Assert-IndexReplay @( $firstId, $otherId )
	[IO.Directory]::Move( $nested, ( Join-Path $fixture 'removed' ) )
	# One moved-in root can fan out into many independent subtrees.
	for ( $i = 0; $i -lt 24; ++$i ) {
		$branch = [IO.Directory]::CreateDirectory( ( Join-Path $stage "incoming\branch-$i" ) )
		[IO.File]::WriteAllText( ( Join-Path $branch.FullName 'extra.key' ), 'fixture' )
	}
	[IO.Directory]::Move( $stage, $nested )
	$moved = [Collections.Generic.HashSet[uint64]]::new( [uint64[]]@( $nestedId, $firstId, $stageId ) )

	foreach ( $budget in 0, 17 ) {
		Assert-IndexFailure { $index.ApplyChanges( $root, $patterns, $moved, $budget, $token ) } ([ArgumentOutOfRangeException])
	}
	Assert-IndexFailure { $index.ApplyChanges( $root, $patterns, $moved, 4, $stopped ) } ([OperationCanceledException])
	Assert-IndexReplay @( $nestedId, $firstId, $stageId ) -Workers 4
	Assert-IndexResult ( $index.Matches.Contains( 'first/nested/incoming/new.key' ) ) 'Moved-in subtree missed.'

	# Enough entries for multiple native buffers and multiple worker threads.
	for ( $i = 0; $i -lt 600; ++$i ) {
		[IO.File]::WriteAllText( ( Join-Path $other "long-filename-for-multiple-directory-records-$i.key" ), '' )
	}

	for ( $i = 0; $i -lt 32; ++$i ) {
		[void][IO.Directory]::CreateDirectory( ( Join-Path $first "$i\folder" ) )
	}

	Assert-IndexReplay @( $firstId, $otherId )
	$parallel = [AgentsWSLExclusionIndex]::Scan( $root, $patterns, 16, $token )
	Assert-IndexResult ( $parallel.Matches.Count -ge 600 -and $index.Matches.SetEquals( $parallel.Matches ) -and
		$index.Entries -eq $parallel.Entries ) 'Parallel enumeration lost records.'
	$all = [AgentsWSLExclusionIndex]::Scan( $root, @( '*' ), 2, $token )
	Assert-IndexResult ( $all.Directories.Count -eq 1 -and $all.Entries -eq $all.Matches.Count ) 'Wildcard did not prune.'

	foreach ( $glob in @( '?.key', '[ab]', 'a/b', 'a\b', '' ) ) {
		Assert-IndexFailure { [AgentsWSLExclusionIndex]::Scan( $root, @( $glob ), 1, $token ) } ([NotSupportedException])
	}

	Assert-IndexFailure { [AgentsWSLExclusionIndex]::Scan( $root, $patterns, 2, $stopped ) } ([OperationCanceledException])
	Assert-IndexFailure { $index.ApplyChanges( $root, $patterns, $dirty, $stopped ) } ([OperationCanceledException])
	Assert-IndexFailure { $index.ApplyChanges( $other, $patterns, $dirty, $token ) } ([IO.IOException])
	Assert-IndexFailure { [AgentsWSLExclusionIndex]::Scan( $stage, $patterns, 4, $token ) } ([ComponentModel.Win32Exception])

	$volume = [AgentsWSL.FolderPath]::VolumeRoot( [IO.Path]::GetPathRoot( $other ) )
	[void][IO.Directory]::CreateDirectory( ( Join-Path $stage 'below' ) )
	[IO.File]::WriteAllText( ( Join-Path $stage 'below\outside.key' ), 'fixture' )
	[AgentsWSL.FolderPath]::EnsureJunction( $junction, ( $volume + $stage.Substring( 3 ) ) )
	Assert-IndexFailure { [AgentsWSLExclusionIndex]::GetRootId( $junction ) } ([IO.IOException])
	Assert-IndexFailure { [AgentsWSLExclusionIndex]::GetRootId( ( Join-Path $junction 'below' ) ) } ([IO.IOException])
	Assert-IndexReplay @( $firstId )
	Assert-IndexResult ( $index.Probes.SetEquals( [string[]]@( 'first/junction' ) ) -and
		$index.Matches.SetEquals( $parallel.Matches ) ) 'A junction was followed or hidden from the guest.'
	$excludedLink = [string[]]@( $patterns + 'junction' )
	Assert-IndexFailure { [AgentsWSLExclusionIndex]::Scan( $root, $excludedLink, 4, $token ) } ([NotSupportedException])
	Assert-IndexFailure { $index.ApplyChanges( $root, $excludedLink, $dirty, $token ) } ([NotSupportedException])

	# The same path may turn into a real directory or back into a link.
	[IO.Directory]::Delete( $junction, $false )
	[void][IO.Directory]::CreateDirectory( $junction )
	[IO.File]::WriteAllText( ( Join-Path $junction 'real.key' ), 'fixture' )
	Assert-IndexReplay @( $firstId )
	Assert-IndexResult ( $index.Probes.Count -eq 0 -and $index.Matches.Contains( 'first/junction/real.key' ) ) 'Stale junction metadata.'
	$replacedId = [AgentsWSLExclusionIndex]::GetRootId( $junction )
	[IO.Directory]::Move( $junction, ( Join-Path $fixture 'retired' ) )
	[AgentsWSL.FolderPath]::EnsureJunction( $junction, ( $volume + $stage.Substring( 3 ) ) )
	Assert-IndexReplay @( $firstId, $replacedId )
	Assert-IndexResult ( $index.Probes.Contains( 'first/junction' ) -and
		-not $index.Matches.Contains( 'first/junction/real.key' ) ) 'A replaced directory retained stale matches.'
	[IO.Directory]::Delete( $junction, $false )
	Assert-IndexReplay @( $firstId )
	Assert-IndexResult ( $index.Probes.Count -eq 0 ) 'A removed junction survived replay.'
	Write-Output 'PASS  Native exclusion scan, cloud tags, link probes, pruning, parallel batches, journal replay and cancellation.'
} finally {
	if ( [AgentsWSL.FolderPath]::Inspect( $junction ) -eq 'UnsupportedReparsePoint' ) {
		[IO.Directory]::Delete( $junction, $false )
	}

	if ( [IO.Directory]::Exists( $fixture ) ) {
		Assert-IndexResult ( [IO.Path]::GetDirectoryName( $fixture ) -eq $parent.TrimEnd( '\' ) ) 'Unexpected temporary path.'
		[IO.Directory]::Delete( $fixture, $true )
	}
}
