# No elevation, WSL instance, live cache, watcher or desktop required.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

if ( -not ( 'AgentsWSLExclusionCache' -as [type] ) ) {
	$sources = @(
		( Join-Path $PSScriptRoot '..\windows\AgentsWSL.ExclusionIndex.cs' )
		( Join-Path $PSScriptRoot '..\windows\AgentsWSL.ExclusionCache.cs' )
	)
	Add-Type -Path $sources
}

function Assert-Discovery ( $Value, [string] $Message ) {
	if ( -not $Value ) { throw "Exclusion cache: $Message" }
}

function Assert-Rejected ( [scriptblock] $Action, [type] $Expected, [string] $Message ) {
	try {
		& $Action
	} catch {
		if ( $Expected.IsInstanceOfType( $_.Exception.GetBaseException() ) ) { return }
		throw
	}

	throw "Exclusion cache: $Message"
}

# Verify USN replay even on a runner without a journal. Records carry no names.
$flags   = [Reflection.BindingFlags]'Static, NonPublic'
$collect = [AgentsWSLExclusionCache].GetMethod( 'Collect', $flags )
$index   = [AgentsWSLExclusionIndex]::new()
$dirty   = [Collections.Generic.HashSet[uint64]]::new()
$index.RootId = 11
$index.Directories.Add( 11, [AgentsWSLExclusionIndex+Node]::new( 0, '' ) )
$index.Directories.Add( 12, [AgentsWSLExclusionIndex+Node]::new( 11, 'old' ) )
$index.Directories.Add( 13, [AgentsWSLExclusionIndex+Node]::new( 11, 'new' ) )
$index.Directories.Add( 14, [AgentsWSLExclusionIndex+Node]::new( 12, 'child' ) )

function New-JournalBlock ( [uint64] $FileId, [uint64] $ParentId, [uint32] $Reason ) {

	$block = [byte[]]::new( 72 )
	[BitConverter]::GetBytes( [int64] 192 ).CopyTo( $block, 0 )
	[BitConverter]::GetBytes( [int] 64 ).CopyTo( $block, 8 )
	[BitConverter]::GetBytes( [int16] 2 ).CopyTo( $block, 12 )
	[BitConverter]::GetBytes( $FileId ).CopyTo( $block, 16 )
	[BitConverter]::GetBytes( $ParentId ).CopyTo( $block, 24 )
	[BitConverter]::GetBytes( [int64] 128 ).CopyTo( $block, 32 )
	[BitConverter]::GetBytes( $Reason ).CopyTo( $block, 48 )

	return ,$block
}

function Read-JournalBlock ( [byte[]] $Block, [int64] $Until = 192 ) {
	return $collect.Invoke( $null, @( $index, $dirty, $Block, $Block.Length, [int64] 64, $Until ) )
}

$move = New-JournalBlock 14 13 0x2000
Assert-Discovery ( ( Read-JournalBlock $move 128 ) -eq 128 -and $dirty.Count -eq 0 ) 'Replay consumed a later change.'
Assert-Discovery ( ( Read-JournalBlock $move ) -eq 192 -and $dirty.SetEquals( [uint64[]]@( 12, 13 ) ) ) 'A move lost one parent.'
[void]( Read-JournalBlock ( New-JournalBlock 88 12 0x100 ) )
[void]( Read-JournalBlock ( New-JournalBlock 99 91 0x200 ) )
Assert-Discovery ( $dirty.Count -eq 2 ) 'Duplicate or unrelated parents were scheduled.'
$dirty.Clear()
[void]( Read-JournalBlock ( New-JournalBlock 14 12 0x100000 ) )
Assert-Discovery ( $dirty.SetEquals( [uint64[]]@( 12, 14 ) ) ) 'A changed reparse tag did not refresh the folder itself.'

foreach ( $reason in 0x100, 0x200, 0x1000, 0x2000, 0x100000 ) {
	$dirty.Clear()
	[void]( Read-JournalBlock ( New-JournalBlock 88 13 $reason ) )
	Assert-Discovery ( $dirty.SetEquals( [uint64[]]@( 13 ) ) ) "Reason $reason did not refresh its parent."
}

Assert-Rejected { Read-JournalBlock ( New-JournalBlock 31 91 0x10000 ) } ([IO.IOException]) 'An ambiguous hard link was ignored.'
Assert-Rejected { Read-JournalBlock ( New-JournalBlock 11 91 0x1000 ) } ([IO.IOException]) 'A root replacement was ignored.'
Assert-Rejected { Read-JournalBlock ( New-JournalBlock 31 0 0x200 ) } ([IO.IOException]) 'A missing parent was accepted.'
Assert-Rejected { Read-JournalBlock $move[0..66] } ([IO.IOException]) 'A truncated record was accepted.'
$move[12] = 3
Assert-Rejected { Read-JournalBlock $move } ([IO.IOException]) 'An unsupported record was accepted.'
$move[0] = 64
Assert-Rejected { Read-JournalBlock $move } ([IO.IOException]) 'An idle cursor would have looped forever.'

$position = [Activator]::CreateInstance( [AgentsWSLExclusionCache].GetNestedType( 'Position', 'NonPublic' ) )
$position.Id = 5
$position.First = 100
$position.Next = 200
$position.RequireContinuous( 5, 100 )
$position.RequireContinuous( 5, 200 )
Assert-Rejected { $position.RequireContinuous( 4, 150 ) } ([IO.IOException]) 'A different journal was reused.'
Assert-Rejected { $position.RequireContinuous( 5, 99 ) } ([IO.IOException]) 'A gap after wraparound was ignored.'
Assert-Rejected { $position.RequireContinuous( 5, 201 ) } ([IO.IOException]) 'A future cursor was accepted.'
Write-Output 'PASS  Redacted journal records, snapshot bounds, moves, hard links and journal continuity.'

$parent   = & "$PSScriptRoot\Get-FixtureRoot.ps1"
$fixture  = Join-Path $parent ( 'agentswsl-cache-' + [guid]::NewGuid().ToString( 'N' ) )
$shared   = Join-Path $fixture 'share'
$cache    = Join-Path $fixture 'cache'
$outside  = Join-Path $fixture 'outside'
$token    = [Threading.CancellationToken]::None
$patterns = [string[]]@( '*.key', '.env' )

function Get-Discovery ( [switch] $Force ) {
	return [AgentsWSLExclusionCache]::Discover( $cache, $shared, $patterns, 2, $Force.IsPresent, $token )
}

function Compare-Discovery {

	$result    = Get-Discovery
	$reference = [AgentsWSLExclusionIndex]::Scan( $shared, $patterns, 1, $token )
	Assert-Discovery ( $reference.Matches.SetEquals( $result.Matches ) ) 'Incremental matches differed from a full scan.'
	Assert-Discovery ( $reference.Probes.SetEquals( $result.Probes ) ) 'Incremental link checks differed from a full scan.'
	Assert-Discovery ( $reference.Entries -eq $result.Entries ) 'Incremental entry counts differed from a full scan.'

	return $result
}

function Read-TestCheckpoint {
	return $load.Invoke( $null, @( $checkpoint, $key, [uint64] 11, $position, [int64] 0, $token ) )
}

try {
	[void][IO.Directory]::CreateDirectory( ( Join-Path $shared 'one' ) )
	[void][IO.Directory]::CreateDirectory( ( Join-Path $shared 'two' ) )
	[void][IO.Directory]::CreateDirectory( ( Join-Path $outside 'tree\leaf' ) )

	# Exercise the binary format without relying on a provisioned USN journal.
	$load       = [AgentsWSLExclusionCache].GetMethod( 'Load', $flags )
	$save       = [AgentsWSLExclusionCache].GetMethod( 'Save', $flags )
	$checkpoint = [IO.Path]::Combine( $outside, 'checkpoint' )
	$key        = [byte[]]::new( 32 )
	[void]$index.Matches.Add( 'old/child/test.key' )
	$write = @( $checkpoint, $key, $index, $position, $token )
	$save.Invoke( $null, $write )
	$restored = Read-TestCheckpoint
	Assert-Discovery ( $restored.Directories.Count -eq 4 -and $restored.Matches.SetEquals( $index.Matches ) ) 'Checkpoint did not round-trip.'
	Assert-Discovery ( $restored.Probes.Count -eq 0 ) 'An older checkpoint acquired link probes.'
	[void]$index.Probes.Add( 'old/link' )
	$save.Invoke( $null, $write )
	Assert-Discovery ( (Read-TestCheckpoint).Probes.SetEquals( $index.Probes ) ) 'A cache hit lost a required link check.'
	[void]$index.Probes.Add( '../outside' )
	$save.Invoke( $null, $write )
	Assert-Rejected { Read-TestCheckpoint } ([IO.InvalidDataException]) 'An invalid probe was accepted.'
	$index.Probes.Clear()
	$save.Invoke( $null, $write )
	$key[1] = 1
	Assert-Rejected { Read-TestCheckpoint } ([IO.InvalidDataException]) 'A different volume or policy reused the index.'
	$key[1] = 0
	$position.Id = 6
	Assert-Rejected { Read-TestCheckpoint } ([IO.IOException]) 'The index survived journal replacement.'
	$position.Id = 5
	$index.Directories[[uint64] 12].Parent = 14
	$save.Invoke( $null, $write )
	Assert-Rejected { Read-TestCheckpoint } ([IO.InvalidDataException]) 'A parent cycle was accepted.'
	$index.Directories[[uint64] 12].Parent = 11
	[void]$index.Matches.Add( '../outside' )
	$save.Invoke( $null, $write )
	Assert-Rejected { Read-TestCheckpoint } ([IO.InvalidDataException]) 'A match outside the share was accepted.'
	$index.Matches.Clear()
	$index.Directories[[uint64] 12].Name = 'x' * 1025
	$save.Invoke( $null, $write )
	Assert-Rejected { Read-TestCheckpoint } ([IO.InvalidDataException]) 'An oversized name was accepted.'
	Write-Output 'PASS  Checkpoint round-trip, policy binding, journal replacement, parent cycles and name validation.'

	$file = Join-Path $shared 'one\.env'
	[IO.File]::WriteAllText( $file, 'fixture' )
	[IO.File]::WriteAllText( ( Join-Path $outside 'tree\leaf\test.key' ), 'fixture' )
	Assert-Discovery ( ( Compare-Discovery ).Method -eq 'scan' ) 'A new root did not receive a full scan.'
	$files = @( Get-ChildItem -LiteralPath $cache -File -Filter '*.index' )
	$warm = Compare-Discovery

	if ( $files.Count ) {
		Assert-Discovery ( $files.Count -eq 1 -and $warm.Method -eq 'cache' ) 'The second discovery did not reuse the index.'
	}

	[IO.File]::WriteAllText( $file, 'a content edit' )
	[IO.File]::WriteAllText( ( Join-Path $outside 'outside.key' ), 'unrelated' )
	$unchanged = Compare-Discovery
	Assert-Discovery ( $unchanged.ChangedDirectories -eq 0 ) 'A content edit or unrelated file refreshed the share.'

	$new = Join-Path $shared ( 'two\' + [char]0x03A9 + '.KEY' )
	[IO.File]::WriteAllText( $new, 'fixture' )
	$changed = Compare-Discovery

	if ( $files.Count ) {
		Assert-Discovery ( $changed.Method -eq 'journal' -and $changed.ChangedDirectories -eq 1 ) 'An addition rescanned unrelated parents.'
	}

	[IO.Directory]::Move( ( Join-Path $outside 'tree' ), ( Join-Path $shared 'one\tree' ) )
	[void]( Compare-Discovery )
	[IO.Directory]::Move( ( Join-Path $shared 'one\tree' ), ( Join-Path $shared 'two\renamed' ) )
	[IO.File]::Move( $file, ( Join-Path $shared 'one\visible' ) )
	[IO.File]::Delete( $new )
	[void]( Compare-Discovery )
	[IO.Directory]::Move( ( Join-Path $shared 'two\renamed' ), ( Join-Path $outside 'out' ) )
	[void]( Compare-Discovery )
	$patterns = [string[]]@( 'visible' )
	Assert-Discovery ( ( Compare-Discovery ).Method -eq 'scan' ) 'A new pattern inherited previous matches.'
	Assert-Discovery ( ( Get-Discovery -Force ).Method -eq 'scan' ) 'A forced audit reused the index.'
	[IO.Directory]::Move( $shared, ( Join-Path $outside 'old' ) )
	[void][IO.Directory]::CreateDirectory( $shared )
	Assert-Discovery ( ( Compare-Discovery ).Method -eq 'scan' ) 'The cache followed a replaced folder.'

	if ( $files.Count ) {
		$path = $files[0].FullName
		$held = [IO.File]::Open( $path, 'Open', 'Read', 'Read' )

		try {
			# Another reader temporarily denies atomic replacement. Keep the
			# previous checkpoint intact and return the freshly computed result.
			[IO.File]::WriteAllText( ( Join-Path $shared 'visible' ), 'fixture' )
			[void]( Compare-Discovery )
		} finally {
			$held.Dispose()
		}

		Assert-Discovery ( ( Compare-Discovery ).Method -eq 'journal' ) 'An interrupted save lost its previous checkpoint.'
		$bytes = [IO.File]::ReadAllBytes( $path )
		$bytes[0] = $bytes[0] -bxor 1
		[IO.File]::WriteAllBytes( $path, $bytes )
		Assert-Discovery ( ( Compare-Discovery ).Method -eq 'scan' ) 'Corrupt data was reused.'
		[IO.File]::WriteAllBytes( $path, [byte[]]@( 1, 2, 3 ) )
		Assert-Discovery ( ( Compare-Discovery ).Method -eq 'scan' ) 'A truncated checkpoint was accepted.'
		Assert-Discovery ( ( Compare-Discovery ).Method -eq 'cache' ) 'A rejected checkpoint was not replaced.'
		Assert-Discovery ( @( Get-ChildItem -LiteralPath $cache -File ).Count -eq 1 ) 'Unexpected cache files remained.'
		Write-Output 'PASS  Unprivileged NTFS scan, cache hit, scoped replay, root replacement and corrupt checkpoint recovery.'
	} else {
		Assert-Discovery ( $changed.Method -eq 'scan' ) 'Discovery used an unavailable journal.'
		Write-Output 'SKIP  No writable NTFS journal cache on the test volume. Native fallback matched full discovery.'
	}

	$cancelled = [Threading.CancellationToken]::new( $true )
	Assert-Rejected {
		[AgentsWSLExclusionCache]::Discover( $cache, $shared, $patterns, 2, $false, $cancelled )
	} ([OperationCanceledException]) 'Cancellation returned a cached result.'
	Assert-Rejected {
		[AgentsWSLExclusionCache]::Discover( $cache, $shared, [string[]]@( 'file?.key' ), 2, $false, $token )
	} ([NotSupportedException]) 'A pattern requiring guest matching returned a cached result.'
	$blocked = Join-Path $outside 'file'
	[IO.File]::WriteAllText( $blocked, 'file instead of cache directory' )
	[IO.File]::WriteAllText( ( Join-Path $shared 'visible' ), 'fixture' )
	$result = [AgentsWSLExclusionCache]::Discover( $blocked, $shared, $patterns, 2, $false, $token )
	Assert-Discovery ( $result.Method -eq 'scan' -and $result.Matches[0] -eq 'visible' ) 'Unavailable cache prevented discovery.'
	$result = [AgentsWSLExclusionCache]::Discover( $null, $shared, $patterns, 2, $false, $token )
	Assert-Discovery ( $result.Method -eq 'scan' -and $result.Matches[0] -eq 'visible' ) 'Disabled cache reused a checkpoint.'
	Write-Output 'PASS  Cold and forced discovery, moving subtrees, deletes, policy changes, cancellation and unavailable storage.'
} finally {
	if ( [IO.Directory]::Exists( $fixture ) ) {
		Assert-Discovery ( [IO.Path]::GetDirectoryName( $fixture ) -eq $parent.TrimEnd( '\' ) ) 'Unexpected fixture path.'
		[IO.Directory]::Delete( $fixture, $true )
	}
}
