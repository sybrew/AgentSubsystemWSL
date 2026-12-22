$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$package = Split-Path -Parent $PSScriptRoot
Add-Type -Path ( Join-Path $package 'windows\AgentsWSL.CodexPreferences.cs' )

function Assert-Preference ( [bool] $Value, [string] $Reason ) {
	if ( -not $Value ) { throw $Reason }
}

function Set-FixtureText ( [string] $Text ) {
	[IO.File]::WriteAllText( $file, $Text, $utf8 )
}

function Sync-Fixture ( [switch] $Remove ) {
	return [AgentsWSL.CodexPreferences]::Sync( $file, $launcher, $Remove.IsPresent )
}

$base = [IO.Path]::GetFullPath( [IO.Path]::GetTempPath() ).TrimEnd( '\' )
$dir  = [IO.Directory]::CreateDirectory( ( Join-Path $base ( 'agents-editor ' + [guid]::NewGuid().ToString( 'N' ) ) ) )
$file = Join-Path $dir.FullName 'config.toml'
$launcher = Join-Path $dir.FullName 'AgentsWSL.exe'
$utf8 = [Text.UTF8Encoding]::new( $false )
$root = '/home/agent/Workspaces/Example-0123456789abcdef'
$target = 'custom:agentswsl_vscode'
$section = '[desktop.open-in-target-preferences]'
$perPath = '[desktop.open-in-target-preferences.perPath]'
$pref = 'global = "vscode"'
$native = '"C:\\Projects\\Example" = "vscode"'
$other = '"/work/Personal" = "other"'
$initial = $section + [char]10 + $pref
$crlf = [Environment]::NewLine

try {
	Assert-Preference ( -not ( Sync-Fixture ) -and -not [IO.File]::Exists( $file ) ) 'Created a missing user configuration.'

	foreach ( $text in @(
		'[unrelated]'
		( $initial.Replace( 'vscode', 'other' ) )
		$initial
		( $initial + [char]10 )
		( [string][char]0xfeff + ( ( '# Unrelated settings', $section, $pref, $perPath, $native, $other, '' ) -join $crlf ) )
	) ) {
		Set-FixtureText $text
		$bytes = [IO.File]::ReadAllBytes( $file )
		Assert-Preference ( Sync-Fixture ) 'Did not register the editor.'
		$content = [IO.File]::ReadAllText( $file )
		Assert-Preference ( $content.StartsWith( $text.TrimStart( [char]0xfeff ) ) ) 'Registration changed a preference.'
		Assert-Preference ( $content.Contains( 'input = "json_stdin"' ) -and $content.Contains( 'supports_ssh = true' ) ) 'Missing editor transport.'
		Assert-Preference ( -not $content.Contains( $target ) ) 'Registration chose the editor for the user.'
		Assert-Preference ( -not ( Sync-Fixture ) ) 'Re-registration should be a no-op.'
		Assert-Preference ( -not [AgentsWSL.CodexPreferences]::Sync( $file, $launcher + '.other', $true ) ) 'Foreign installation removed the handler.'
		Assert-Preference ( Sync-Fixture -Remove ) 'Uninstall did not remove the integration.'
		Assert-Preference ( [Convert]::ToBase64String( $bytes ) -ceq [Convert]::ToBase64String( [IO.File]::ReadAllBytes( $file ) ) ) 'Uninstall changed unrelated settings or formatting.'
	}

	$original = ( $initial, $perPath, $native, $other, '[unrelated]', 'key = "value"' ) -join [char]10
	Set-FixtureText $original
	[void] ( Sync-Fixture )
	$registered = [IO.File]::ReadAllText( $file )
	Set-FixtureText ( $registered.Substring( 0, $registered.IndexOf( '[desktop.custom_file_handlers.' ) ) )
	Assert-Preference ( Sync-Fixture ) 'Did not repair an orphaned integration.'
	Assert-Preference ( [IO.File]::ReadAllText( $file ).TrimEnd() -ceq $registered.TrimEnd() ) 'Repair changed existing preferences.'
	$manual = $registered.Replace( $pref, 'global = "other"' ).Replace( $other, '"' + $root + '" = "cursor"' )
	Set-FixtureText $manual
	Assert-Preference ( -not ( Sync-Fixture ) ) 'Overrode a subsequent project choice.'

	# Earlier installations or a manual choice may already reference our handler.
	$mapped = $registered.Replace( $pref, 'global = "' + $target + '"' ).Replace(
		$perPath, $perPath + [char]10 + '"' + $root + '" = "' + $target + '"' )
	Set-FixtureText $mapped
	Assert-Preference ( -not ( Sync-Fixture ) ) 'Rewrote a previously registered editor choice.'
	Assert-Preference ( Sync-Fixture -Remove ) 'Uninstall left the selected handler behind.'
	Assert-Preference ( [IO.File]::ReadAllText( $file ) -ceq $original ) 'Uninstall changed unrelated editor preferences.'

	foreach ( $text in @(
		'desktop = { other = "value" }'
		'[[desktop]]'
		( $registered.Replace( '--codex-vscode', '--user-choice' ) )
		( $initial + [char]10 + '[desktop.custom_file_handlers.agentswsl_vscode]' )
		( 'desktop . custom_file_handlers = {}' + [char]10 + $initial )
		( '[desktop]' + [char]10 + '"custom_file_handlers" = {}' + [char]10 + $initial )
		( '["desktop"]' + [char]10 + 'custom_file_handlers = {}' + [char]10 + $initial )
		( $section + $crlf + $pref + $crlf + '[other]' + $crlf + 'key = 1' + [char]10 + $perPath )
		( 'notes = """' + [char]10 + $initial + [char]10 + '"""' )
	) ) {
		Set-FixtureText $text
		Assert-Preference ( -not ( Sync-Fixture ) -and -not ( Sync-Fixture -Remove ) ) 'Changed an ambiguous or unrelated configuration.'
		Assert-Preference ( [IO.File]::ReadAllText( $file ) -ceq $text ) 'User settings changed.'
	}
	'PASS  Codex editor registration, idempotency, scope, user changes, uninstallation and preserved settings.'

	# Use the actual GUI launcher with a disposable worker to verify UTF-8 stdin.
	$build = Join-Path $package 'build\Build-Launcher.ps1'

	if ( [IO.File]::Exists( $build ) ) {
		& $build -OutputPath $launcher
	} else {
		[IO.File]::Copy( ( Join-Path $package 'AgentsWSL.exe' ), $launcher )
	}
	$app = [IO.Directory]::CreateDirectory( ( Join-Path $dir.FullName 'app' ) ).FullName
	$worker = Join-Path $app 'AgentsWSL.OpenEditor.ps1'
	[IO.File]::WriteAllText( $worker, @'
$reader = [IO.StreamReader]::new( [Console]::OpenStandardInput(), [Text.Encoding]::UTF8 )
[IO.File]::WriteAllText( ( Join-Path $PSScriptRoot 'observed.json' ), $reader.ReadToEnd() )
'@ )
	$payload = @{ target = $target; remotePath = ( '/tmp/A # ' + [char]0x3a9 + '.php' ) } | ConvertTo-Json -Compress
	$start = [Diagnostics.ProcessStartInfo]::new( $launcher, '--codex-vscode' )
	$start.UseShellExecute = $false
	$start.RedirectStandardInput = $true
	$process = [Diagnostics.Process]::Start( $start )

	try {
		$bytes = $utf8.GetBytes( $payload )
		$process.StandardInput.BaseStream.Write( $bytes, 0, $bytes.Length )
		$process.StandardInput.Close()
		Assert-Preference ( $process.WaitForExit( 15000 ) -and $process.ExitCode -eq 0 ) 'The editor worker failed.'
	} finally {
		$process.Dispose()
	}
	Assert-Preference ( [IO.File]::ReadAllText( ( Join-Path $app 'observed.json' ) ) -ceq $payload ) 'The launcher changed the JSON or lost stdin.'
	'PASS  Codex JSON crosses the native launcher boundary intact.'
} finally {
	if ( $dir.Parent.FullName.TrimEnd( '\' ) -ne $base -or $dir.Name -cnotmatch '^agents-editor [a-f0-9]{32}$' -or
		( $dir.Attributes -band [IO.FileAttributes]::ReparsePoint ) ) { throw 'Unexpected editor fixture directory.' }
	Remove-Item -LiteralPath $dir.FullName -Recurse -Force
}
