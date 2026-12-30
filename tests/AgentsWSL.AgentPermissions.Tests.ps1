# Windows-side permission projection. No client, WSL or real profile is opened.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.AgentPermissions.ps1')

function Assert-Permission ( [bool] $Pass, [string] $Message ) {
	if ( -not $Pass ) { throw "Windows permission regression. $Message" }
}

function Set-PermissionFixture ( [string] $Relative, [string] $Content ) {

	$file = Join-Path $fixture $Relative
	[void] [IO.Directory]::CreateDirectory( [IO.Path]::GetDirectoryName( $file ) )
	[IO.File]::WriteAllText( $file, $Content )
}

function Read-PermissionFixture {
	return Get-AgentsWindowsPermissions -UserDirectory $fixture
}

$base = ( & "$PSScriptRoot\Get-FixtureRoot.ps1" ).TrimEnd( '\' )
$fixture = Join-Path $base ( 'agentswsl-inheritance-' + [guid]::NewGuid().ToString( 'N' ) )

try {
	[void] [IO.Directory]::CreateDirectory( $fixture )
	Assert-Permission ( (Read-PermissionFixture).Count -eq 0 ) 'An empty profile granted access.'

	foreach ( $preset in ':workspace', ':read-only' ) {
		foreach ( $reviewer in 'user', 'auto_review' ) {
			Set-PermissionFixture '.codex\config.toml' @"
default_permissions = "$preset"
approval_policy = "on-request"
approvals_reviewer = "$reviewer"
"@
			$builtIn = (Read-PermissionFixture).codex
			Assert-Permission ( $builtIn.preset -ceq $preset -and $builtIn.reviewer -ceq $reviewer -and
				$builtIn.Count -eq 2 ) 'A built-in mode or reviewer changed during translation.'
		}
	}

	# Built-in presets are still meaningful without a compatible review mode.
	Set-PermissionFixture '.codex\config.toml' @'
default_permissions = ":workspace"
approval_policy = "never"
approvals_reviewer = "auto_review"
'@
	$builtIn = (Read-PermissionFixture).codex
	Assert-Permission ( $builtIn.Count -eq 1 -and $builtIn.preset -ceq ':workspace' ) 'An unattended approval policy was imported.'

	$codex = @'
default_permissions = "chosen" # reject accidental matches in comments
approval_policy = "never"
model = "example"
model_reasoning_effort = "high"
model_context_window = 200000
[features]
shell_snapshot = true
[projects.'C:\Example\A #1']
trust_level = "trusted"
[mcp_servers.example]
args = ["--host", "example.invalid"]
[mcp_servers.example.env]
TOKEN = "fixture-secret"
[permissions.unused]
extends = ":workspace"
network.enabled = true
[permissions.chosen]
extends = ':workspace'
network.enabled = true
[permissions.chosen.workspace_roots]
'C:\Example' = true
"c:\\EXAMPLE\\a #1" = true
'D:/Example/B/' = true
'C:\Outside' = true
'@
	Set-PermissionFixture '.codex\config.toml' $codex
	Set-PermissionFixture '.grok\config.toml' @'
[sandbox]
profile = "development"
'@
	$grok = @'
[profiles.development]
extends = "workspace"
restrict_network = false
read_write = [ 'C:\Example\C', 'C:\Example\A #1\child', "C:\\Example", ]
'@
	Set-PermissionFixture '.grok\sandbox.toml' $grok
	Set-PermissionFixture '.cursor\sandbox.json' @'
{"type":"workspace_readwrite","networkPolicy":{"default":"allow"},"additionalReadwritePaths":["c:/Example/C"]}
'@

	$grants = Read-PermissionFixture
	Assert-Permission ( $grants.Count -eq 3 ) "Expected three clients. Received $($grants.Keys -join ', ')."

	foreach ( $name in 'codex', 'grok', 'grok-build' ) {
		Assert-Permission ( $grants[$name].Count -eq 1 -and $grants[$name].network -is [bool] -and
			$grants[$name].network ) "$name inherited more than its network decision."
		$single = Get-AgentsWindowsPermissions -UserDirectory $fixture -ForApp $name
		Assert-Permission ( $single.Count -eq 1 -and $single[$name].network ) "Launching $name inherited another client's preferences."
	}

	foreach ( $other in 'agy', 'claude', 'vscode', 'shell' ) {
		$single = Get-AgentsWindowsPermissions -UserDirectory $fixture -ForApp $other
		Assert-Permission ( $single.Count -eq 0 ) "Launching $other received an unrelated permission."
	}
	Assert-Permission ( ($grants | ConvertTo-Json -Depth 6) -notmatch 'fixture-secret|[CD]:|PRIVATE|Outside|never' ) 'Raw profile data left Windows.'

	Set-PermissionFixture '.codex\config.toml' @'
sandbox_mode = "workspace-write"
[sandbox_workspace_write]
network_access = true
writable_roots = ["d:\\example\\b"]
'@
	$legacy = (Read-PermissionFixture).codex
	Assert-Permission ( $legacy.network -and $legacy.Count -eq 1 ) 'Legacy workspace-write inheritance failed.'
	Set-PermissionFixture '.codex\config.toml' @'
default_permissions = "network"
permissions.network.extends = ":workspace"
permissions.network.network.enabled = true
'@
	$network = (Read-PermissionFixture).codex
	Assert-Permission ( $network.network -and $network.Count -eq 1 ) 'Network access implied file access.'

	Set-PermissionFixture '.codex\config.toml' @'
default_permissions = "offline"
permissions.offline.extends = ":workspace"
permissions.offline.network.enabled = false
'@
	Set-PermissionFixture '.grok\sandbox.toml' 'profiles.development.restrict_network = true'
	Set-PermissionFixture '.cursor\sandbox.json' '{"networkPolicy":{"default":"deny"}}'
	$denied = Read-PermissionFixture

	foreach ( $name in 'codex', 'grok', 'grok-build' ) {
		Assert-Permission ( $denied[$name].network -is [bool] -and -not $denied[$name].network -and
			$denied[$name].Count -eq 1 ) "An explicit block was lost for $name."
	}

	Set-PermissionFixture '.codex\config.toml' @'
sandbox_mode = "workspace-write"
sandbox_workspace_write.network_access = false
'@
	$legacy = (Read-PermissionFixture).codex
	Assert-Permission ( $legacy.network -is [bool] -and -not $legacy.network ) 'A legacy block was lost.'

	Set-PermissionFixture '.codex\config.toml' $codex.Replace( 'network.enabled = true', '' )
	Set-PermissionFixture '.grok\sandbox.toml' $grok.Replace( 'restrict_network = false', '' )
	Set-PermissionFixture '.cursor\sandbox.json' '{"additionalReadwritePaths":["C:/Example/C"]}'
	Assert-Permission ( (Read-PermissionFixture).Count -eq 0 ) 'Explicit Windows file permissions were imported.'

	Set-PermissionFixture '.cursor\sandbox.json' '{"networkPolicy":{"default":"allow","deny":["example.invalid"]}}'

	Set-PermissionFixture '.grok\sandbox.toml' ( $grok + [Environment]::NewLine + 'deny = ["**/*.example"]' )

	foreach ( $source in 'sandbox_mode = "read-only"', $codex.Replace( 'extends = '':workspace''', 'extends = '':read-only''' ) ) {
		Set-PermissionFixture '.codex\config.toml' $source
		$readOnly = (Read-PermissionFixture).codex
		Assert-Permission ( $readOnly.preset -ceq ':read-only' -and -not $readOnly.ContainsKey('network') ) 'A read-only profile lost its restriction.'
	}

	$unsafe = @(
		'approval_policy = "never"'
		'default_permissions = ":danger-full-access"'
		'sandbox_mode = "workspace-write"'
		('sandbox_mode = "read-only"' + [Environment]::NewLine + $codex)
		$codex.Replace( 'network.enabled = true', 'network.enabled = true # invalid duplicate' + [Environment]::NewLine + 'network.enabled = false' )
		$codex.Replace( 'network.enabled = true', 'network.enabled = true' + [Environment]::NewLine + 'network.domains."example.invalid" = "deny"' )
		$codex.Replace( 'network.enabled = true', 'network.enabled = true' + [Environment]::NewLine + 'filesystem."/private" = "deny"' )
		$codex.Replace( '[permissions.chosen]', '[permissions.chosen' )
		( $codex + [Environment]::NewLine + '[permissions.chosen.network]' )
		( $codex.Replace( '[permissions.chosen]', '[permissions.chosen.network]' + [Environment]::NewLine + '[permissions.chosen]' ) )
		$codex.Replace( 'network.enabled = true', 'network.enabled = 1' )
		$codex.Replace( 'network.enabled = true', 'network.enabled = ["true"]' )
		$codex.Replace( 'extends = '':workspace''', 'extends = [":workspace"]' )
		$codex.Replace( 'chosen', '42' ).Replace( 'default_permissions = "42"', 'default_permissions = 42' )
		$codex.Replace( 'chosen', ':workspace' ).Replace( 'permissions.:workspace', 'permissions.":workspace"' )
		$codex.Replace( "'C:\Example' = true", "'C:\Example' = false" )
		('sandbox_mode = ["workspace-write"]' + [Environment]::NewLine + 'sandbox_workspace_write.network_access = true')
		('default_permissions = 0' + [Environment]::NewLine + 'sandbox_mode = "workspace-write"' +
			[Environment]::NewLine + 'sandbox_workspace_write.network_access = true')
		('notes = """' + [Environment]::NewLine + $codex + [Environment]::NewLine + '"""')
		($codex + [Environment]::NewLine + '#' + ('x' * 262144))
	)

	foreach ( $example in $unsafe ) {
		Set-PermissionFixture '.codex\config.toml' $example
		$grants = Read-PermissionFixture
		Assert-Permission ( $grants.Count -eq 0 ) "Unsupported or mixed policy granted access for $($grants.Keys -join ', ')."
	}
	Set-PermissionFixture '.cursor\sandbox.json' '{"networkPolicy":{"default":"deny","default":"allow"}}'

	Set-PermissionFixture '.grok\config.toml' 'sandbox.profile = "strict"'
	Set-PermissionFixture '.grok\sandbox.toml' $grok.Replace( 'development', 'strict' )
	Set-PermissionFixture '.codex\config.toml' 'approval_policy = "never"'
	Assert-Permission ( (Read-PermissionFixture).Count -eq 0 ) 'Duplicate JSON keys, malformed arrays or reserved profiles were accepted.'

	Set-PermissionFixture '.cursor\sandbox.json' '{"networkPolicy":{"default":"allow"},"additionalReadwritePaths":[false,"C:/Example/C"]}'

	Set-PermissionFixture '.grok\config.toml' 'sandbox.profile = 42'
	Set-PermissionFixture '.grok\sandbox.toml' $grok.Replace( 'development', '42' )
	Assert-Permission ( (Read-PermissionFixture).Count -eq 0 ) 'A malformed profile granted access.'

	foreach ( $badJson in '{"networkPolicy":{"default":"allow",}}', '{"networkPolicy":{"default":"a\u0000llow"}}' ) {
		Set-PermissionFixture '.cursor\sandbox.json' $badJson
		Assert-Permission ( (Read-PermissionFixture).Count -eq 0 ) 'A malformed network value granted access.'
	}

	Set-PermissionFixture '.codex\config.toml' $codex
	$aliasPath = Join-Path $fixture 'Alias'
	$target    = Join-Path $fixture 'Target'
	[void] [IO.Directory]::CreateDirectory( $target )
	[void] (New-Item -ItemType Junction -Path $aliasPath -Target $target)

	try {
		Set-PermissionFixture 'Target\.codex\config.toml' $codex
		$redirected = Get-AgentsWindowsPermissions -UserDirectory $aliasPath
		Assert-Permission ( $redirected.Count -eq 0 ) 'Profile lookup followed a junction.'
	} finally {
		[IO.Directory]::Delete( $aliasPath )
	}

	'PASS Windows inheritance copies only compatible network and review preferences and leaves folder access to AgentSubSystem.'
} finally {
	if ( [IO.Path]::GetDirectoryName( [IO.Path]::GetFullPath( $fixture ) ) -eq $base -and
		[IO.Path]::GetFileName( $fixture ) -cmatch '^agentswsl-inheritance-[a-f0-9]{32}$' ) {
		[IO.Directory]::Delete( $fixture, $true )
	}
}
