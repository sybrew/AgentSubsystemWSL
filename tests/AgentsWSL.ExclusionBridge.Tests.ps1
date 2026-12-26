# Exercise the real Windows request path with a private mapping and no WSL access.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Portable.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Apply.ps1')

function Assert-Bridge ( $Condition, [string] $Message ) {
	if ( -not $Condition ) { throw $Message }
}

function Assert-BridgeRefusal ( $Message ) {
	try { $null = Get-AgentsIndexResult $identity $Message $token }
	catch { return }
	throw 'Accepted an invalid or unauthorized index request.'
}

function Get-AgentsOwner ( $Config ) { return $registered }
function Get-AgentsConfigPath { return $settings }
function Test-AgentsSystemDrive ( $Path ) { return $true }
function Test-AgentsWorkspaceRunning { return $false }
function Start-AgentsPipeProcess { throw 'Tried to wake a stopped workspace.' }

$temp     = ( & "$PSScriptRoot\Get-FixtureRoot.ps1" ).TrimEnd( '\' )
$name     = 'agents-bridge-' + [guid]::NewGuid().ToString( 'N' )
$fixture  = [IO.Directory]::CreateDirectory( (Join-Path $temp $name) ).FullName
$settings = Join-Path $fixture 'settings.psd1'
$identity = @{ Id = [guid]::NewGuid(); Token = [guid]::NewGuid().ToString('N') }
$registered = $identity.Clone()
$token = [Threading.CancellationToken]::None

try {
	$share = [IO.Directory]::CreateDirectory( (Join-Path $fixture 'share') ).FullName
	$inbox = [IO.Directory]::CreateDirectory( (Join-Path $fixture 'inbox') ).FullName
	$text = @'
@{
	HiddenGlobs = @('*.key')
	InboxWindows = 'INBOX'
	InboxMount = '/inbox'
	Folders = @(@{ Windows = 'SHARE'; Mount = '/work/project' })
}
'@
	$text = $text.Replace( 'INBOX', $inbox.Replace("'", "''") ).Replace( 'SHARE', $share.Replace("'", "''") )
	[IO.File]::WriteAllText( $settings, $text, [Text.Encoding]::UTF8 )
	$file = 'test ' + [char]0x03b1 + '.KEY'
	[IO.File]::WriteAllText( (Join-Path $share $file), 'sample' )
	[IO.File]::WriteAllText( (Join-Path $share 'ordinary.txt'), 'sample' )
	$request = @{
		id = [guid]::NewGuid().ToString('N'); leaf = 'project'; source = $share
		globs = @('*.key'); force = $false; workers = 2
	}
	$message = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $request -Compress)
	$result = Get-AgentsIndexResult $identity $message $token
	Assert-Bridge ( $result.Entries -eq 2 -and $result.Matches.Length -eq 1 -and $result.Matches[0] -ceq $file ) 'Wrong matches.'
	Assert-Bridge ( -not (New-AgentsIndexReply $message $result).ContainsKey('probes') ) 'Unexpected checks on a link-free share.'
	$links = @{ Matches = @(); Entries = 1; Probes = [string[]] @('link') }
	foreach ( $flag in $null, $false, 'true', 1 ) {
		$peer = [pscustomobject] $request.Clone()
		if ( $null -ne $flag ) { Add-Member -InputObject $peer -NotePropertyName probes -NotePropertyValue $flag }
		$refused = $false
		try { $null = New-AgentsIndexReply $peer $links } catch { $refused = $true }
		Assert-Bridge $refused 'The host trusted a guest without link verification.'
	}
	$peer = [pscustomobject] $request.Clone()
	Add-Member -InputObject $peer -NotePropertyName probes -NotePropertyValue $true
	$checked = New-AgentsIndexReply $peer $links
	Assert-Bridge ( $checked.probes.Length -eq 1 -and $checked.probes[0] -ceq 'link' ) 'Link verification was omitted.'

	# Substitute a private pipe peer. Exercise the asynchronous read, owner
	# handshake, JSON array shape, UTF-8 output and process-exit cancellation.
	& {
		function Start-AgentsPipeProcess ( $Info ) {
			$peer = @'
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Text.UTF8Encoding]::new( $false )
if ( [Console]::ReadLine() -cne $env:FIXTURE_TOKEN ) { exit 1 }
[Console]::WriteLine( $env:FIXTURE_REQUEST )
$reply = [Console]::ReadLine() | ConvertFrom-Json
if ( $reply.id -cne ($env:FIXTURE_REQUEST | ConvertFrom-Json).id -or $reply.entries -ne 2 -or
	$reply.matches -isnot [array] -or $reply.matches[0] -cne $env:FIXTURE_MATCH ) { exit 2 }
[IO.File]::WriteAllText( $env:FIXTURE_STATUS, 'ok' )
'@
			$Info.FileName = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
			$Info.Arguments = '-NonInteractive -NoProfile -EncodedCommand ' + [Convert]::ToBase64String( [Text.Encoding]::Unicode.GetBytes( $peer ) )
			$Info.RedirectStandardInput = $true
			$Info.EnvironmentVariables['FIXTURE_TOKEN']   = $identity.Token
			$Info.EnvironmentVariables['FIXTURE_REQUEST'] = ConvertTo-Json -InputObject $request -Compress
			$Info.EnvironmentVariables['FIXTURE_MATCH']   = $file
			$Info.EnvironmentVariables['FIXTURE_STATUS']  = $status
			return [Diagnostics.Process]::Start( $Info )
		}

		$status = Join-Path $fixture 'pipe.txt'
		$source = [Threading.CancellationTokenSource]::new( 10000 )
		try {
			Invoke-AgentsIndexBridge @{ Id = $identity.Id; Starting = $true; Stop = $source }
			Assert-Bridge ( [IO.File]::Exists($status) ) 'The simulated guest did not receive the index.'
		} finally { $source.Dispose() }
	}

	$pipe = [IO.MemoryStream]::new()
	try {
		Send-AgentsIndexLine $pipe (ConvertTo-Json -InputObject @{ matches = $result.Matches } -Compress) $token
		$json = [Text.Encoding]::UTF8.GetString( $pipe.ToArray() )
		Assert-Bridge ( $json.EndsWith([char]10) -and ($json | ConvertFrom-Json).matches[0] -ceq $file ) 'Invalid UTF-8 reply.'
	} finally { $pipe.Dispose() }

	foreach ( $field in @{
		source = $fixture; leaf = 'other'; globs = @('*'); force = 'yes'; workers = 17; id = 'bad'
	}.GetEnumerator() ) {
		$changed = $request.Clone()
		$changed[$field.Key] = $field.Value
		Assert-BridgeRefusal $changed
	}
	$registered.Token = 'replaced'
	Assert-BridgeRefusal $message
	$registered = $identity.Clone()
	$message.leaf = 'inbox'
	$message.source = $inbox
	$result = Get-AgentsIndexResult $identity $message $token
	Assert-Bridge ( $result.Matches.Length -eq 0 ) 'An empty inbox needs an empty array.'

	[IO.File]::WriteAllText( $settings, $text.Replace( $share, $fixture ), [Text.Encoding]::UTF8 )
	$mapping = Resolve-AgentsIndexRequest $identity $message
	Assert-Bridge ( -not $mapping.Directory ) 'A shared cache must not be trusted.'
	Assert-BridgeRefusal $request
	Invoke-AgentsIndexBridge @{ Id = $identity.Id; Starting = $false }

	$control = [Threading.CancellationTokenSource]::new()
	try {
		$control.Cancel()
		$cancelled = $false
		try { Invoke-AgentsIndexBridge @{ Id = $identity.Id; Starting = $true; Stop = $control } }
		catch [OperationCanceledException] { $cancelled = $true }
		Assert-Bridge $cancelled 'Cancellation should precede WSL startup.'
	} finally { $control.Dispose() }

	Write-Output 'PASS Windows exclusion bridge mapping, UTF-8 frames, revoked access, owner checks and cancellation.'
} finally {
	if ( [IO.Path]::GetDirectoryName( $fixture ) -eq $temp -and [IO.Path]::GetFileName( $fixture ) -ceq $name ) {
		Remove-Item -LiteralPath $fixture -Recurse -Force
	}
}
