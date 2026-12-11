# Exercise the packaged SSH proxy and adapter without contacting a server.
param([switch] $Fixture)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$engine = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

if ( -not $Fixture ) {
	# A private console keeps the test code pages out of the operator's terminal.
	$info = [Diagnostics.ProcessStartInfo]::new( $engine, ( '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Fixture' -f $PSCommandPath ) )
	$info.UseShellExecute       = $false
	$info.CreateNoWindow        = $true
	$info.RedirectStandardError = $info.RedirectStandardOutput = $true
	$fixtureProcess             = [Diagnostics.Process]::Start( $info )

	try {
		$output = $fixtureProcess.StandardOutput.ReadToEndAsync()
		$errors = $fixtureProcess.StandardError.ReadToEndAsync()

		if ( -not $fixtureProcess.WaitForExit( 90000 ) ) {
			$fixtureProcess.Kill()
			throw 'SSH pipe fixture timed out.'
		}
		Write-Output $output.Result.TrimEnd()

		if ( $fixtureProcess.ExitCode -ne 0 ) {
			throw $errors.Result
		}
	} finally {
		$fixtureProcess.Dispose()
	}

	return
}

. ( Join-Path $PSScriptRoot '..\app\AgentsWSL.SshKeys.ps1' )
$proxy       = ( Join-Path $PSScriptRoot '..\AgentsWSL.SshProxy.ps1' ).Replace( "'", "''" )
$adapterPath = ( Join-Path $PSScriptRoot '..\AgentsWSL-OpenSSH.exe' ).Replace( "'", "''" )

function Get-FixtureArguments( [string] $Code ) {
	$payload = [Convert]::ToBase64String( [Text.Encoding]::Unicode.GetBytes( $Code ) )

	return '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + $payload
}

function Assert-InputEncoding( [Text.Encoding] $Expected ) {
	$current = [Console]::InputEncoding

	if ( $current.CodePage -ne $Expected.CodePage -or
		[BitConverter]::ToString( $current.GetPreamble() ) -cne [BitConverter]::ToString( $Expected.GetPreamble() ) ) {
		throw 'Starting a child changed the caller input encoding.'
	}
}

function Test-SshToolInput {
	$read = Get-FixtureArguments @'
$bytes = [IO.MemoryStream]::new()
[Console]::OpenStandardInput().CopyTo( $bytes )
[Console]::Write( 'bytes=' + [Convert]::ToBase64String( $bytes.ToArray() ) )
'@

	foreach ( $source in '', ( "first`r`n" + [char]0x03a9 + "`n" ), ( [string][char]0xfeff + 'intentional' ) ) {
		$expected = [Text.Encoding]::UTF8.GetBytes( $source.Replace( "`r`n", "`n" ) )
		$actual   = Invoke-AgentsSshTool $engine $read $source

		if ( $actual -cne ( 'bytes=' + [Convert]::ToBase64String( $expected ) ) ) {
			throw 'The SSH helper inserted, removed or changed bytes.'
		}
	}
}

function Test-SshTransport( [switch] $Adapter ) {
	$echoArgs    = Get-FixtureArguments '[Console]::OpenStandardInput().CopyTo( [Console]::OpenStandardOutput() )'
	$childEngine = $engine.Replace( "'", "''" )

	if ( $Adapter ) {
		# Exercise the entire compiled transport, using an inert byte echo as the child.
		$encoding = [Console]::InputEncoding
		$codePage = $encoding.CodePage
		$preamble = $encoding.GetPreamble().Length
		$command  = @"
`$ErrorActionPreference = 'Stop'
if ( $codePage -eq 65001 ) {
	[Console]::InputEncoding = [Text.UTF8Encoding]::new( $preamble -gt 0 )
} else {
	[Console]::InputEncoding = [Text.Encoding]::GetEncoding( $codePage )
}
`$binary = [Reflection.Assembly]::Load( [IO.File]::ReadAllBytes( '$adapterPath' ) )
`$run = `$binary.GetType( 'AgentsOpenSsh', `$true ).GetMethod( 'RunSsh', [Reflection.BindingFlags]'Static,NonPublic' )
`$result = `$run.Invoke( `$null, @( '$childEngine', '$echoArgs' ) )
if ( [Console]::InputEncoding.CodePage -ne $codePage -or [Console]::InputEncoding.GetPreamble().Length -ne $preamble ) { exit 1 }
exit `$result
"@
	} else {
		$command = @"
. '$proxy'
`$s = [Diagnostics.ProcessStartInfo]::new( '$childEngine', '$echoArgs' )
exit (Invoke-AgentsSshByteStream `$s)
"@
	}
	$info = New-AgentsProcessStartInfo -Program $engine -Arguments ( Get-FixtureArguments $command )
	$info.RedirectStandardOutput = $info.RedirectStandardError = $true
	$child   = Start-AgentsPipeProcess $info
	$capture = [IO.MemoryStream]::new()

	try {
		$errors = $child.StandardError.ReadToEndAsync()
		$stdin  = $child.StandardInput.BaseStream
		$stdout = $child.StandardOutput.BaseStream
		$header = [Text.Encoding]::ASCII.GetBytes( "SSH-2.0-fixture`r`n" )
		$reply  = [byte[]]::new( $header.Length )
		# Wait for the first byte to come back before sending any more or closing stdin.
		$sent     = 1
		$received = 0
		$clock    = [Diagnostics.Stopwatch]::StartNew()
		$stdin.Write( $header, 0, $sent )
		$stdin.Flush()

		while ( $received -lt $reply.Length ) {
			$read = $stdout.ReadAsync( $reply, $received, $reply.Length - $received )
			$left = 8000 - [int]$clock.ElapsedMilliseconds

			if ( $left -le 0 -or -not $read.Wait( $left ) ) {
				throw "Interactive SSH banner timed out after $received bytes."
			}

			if ( -not $read.Result ) {
				throw "Unexpected EOF after $received SSH banner bytes (adapter: $Adapter). $($errors.Result)"
			}
			$received += $read.Result

			if ( $sent -lt $header.Length ) {
				$stdin.Write( $header, $sent, $header.Length - $sent )
				$stdin.Flush()
				$sent = $header.Length
			}
		}

		if ( [BitConverter]::ToString( $reply ) -cne [BitConverter]::ToString( $header ) ) {
			throw ( 'Wrong SSH fixture banner. Received ' + [BitConverter]::ToString( $reply ) )
		}
		$bytes = [byte[]]::new( 262144 )
		[Random]::new( 17 ).NextBytes( $bytes )
		$copy  = $stdout.CopyToAsync( $capture )
		$write = $stdin.WriteAsync( $bytes, 0, $bytes.Length )

		if ( -not $write.Wait( 15000 ) ) { throw 'The binary SSH input stalled.' }
		$stdin.Close()

		if ( -not $child.WaitForExit( 15000 ) -or -not $copy.Wait( 15000 ) ) {
			throw 'The managed SSH stream did not close after EOF.'
		}

		if ( $child.ExitCode -ne 0 ) { throw ( 'SSH transport failed. ' + $errors.Result ) }

		if ( [Convert]::ToBase64String( $capture.ToArray() ) -cne [Convert]::ToBase64String( $bytes ) ) {
			throw 'The SSH stream changed binary data.'
		}
	} finally {
		if ( -not $child.HasExited ) { $child.Kill() }
		$child.Dispose()
		$capture.Dispose()
	}
}

$original = [Console]::InputEncoding

try {
	foreach ( $encoding in [Text.Encoding]::GetEncoding( 437 ), [Text.UTF8Encoding]::new( $true ), [Text.UTF8Encoding]::new( $false ) ) {
		[Console]::InputEncoding = $encoding
		Assert-InputEncoding $encoding
		Test-SshToolInput
		Assert-InputEncoding $encoding
		Test-SshTransport
		Assert-InputEncoding $encoding
		Test-SshTransport -Adapter
		Assert-InputEncoding $encoding

		$missing = Join-Path $PSScriptRoot ( [guid]::NewGuid().ToString( 'N' ) + '.exe' )
		$info    = New-AgentsProcessStartInfo -Program $missing
		$failed  = $false

		try {
			[void]( Start-AgentsPipeProcess $info )
		} catch [ComponentModel.Win32Exception] {
			$failed = $_.Exception.GetBaseException().NativeErrorCode -eq 2
		}

		if ( -not $failed ) { throw 'Expected a missing process start to fail.' }
		Assert-InputEncoding $encoding
		Write-Output "PASS  SSH helper, proxy and adapter, CP $($encoding.CodePage), preamble length $($encoding.GetPreamble().Length), fragmented banner and 256 KiB binary stream."
	}
} finally {
	[Console]::InputEncoding = $original
}
