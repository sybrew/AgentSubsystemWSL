$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.SshKeys.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.SshCodex.ps1')

function Assert-Codex ([bool]$Condition, [string]$Message) { if ( -not $Condition ) { throw $Message } }
$root = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ('agentswsl-codex-ssh ' + [guid]::NewGuid().ToString('N'))))

try {
	$profile  = Join-Path $root.FullName 'managed.config'
	$fragment = Join-Path $root.FullName 'host.conf'
	$file     = Join-Path $root.FullName 'config'
	$ssh      = Get-AgentsWindowsSshTool 'ssh.exe'
	$utf8     = [Text.UTF8Encoding]::new($false)
	$block    = @(
		'Host agentswsl-codex'
		'  User agent'
		'  HostName agentswsl-codex'
		'  HostKeyAlias agentswsl-codex'
		('  IdentityFile ' + (ConvertTo-AgentsSshConfigPath (Join-Path $root.FullName 'fixture-id')))
		'  ProxyCommand never-execute-this'
		'  IdentitiesOnly yes'
	) -join "`n"
	[IO.File]::WriteAllText($fragment, $block + "`n", $utf8)
	[IO.File]::WriteAllText($profile, $block + "`nHost *`n  ProxyCommand never-contact-any-other-host`n", $utf8)
	$personal = "# Existing comment " + [char]0x3a9 + "`nHost original`n  HostName test.invalid`n  User other"
	[IO.File]::WriteAllText($file, $personal, $utf8)

	function Get-TestRoute { Invoke-AgentsSshTool $ssh ('-G -F "' + $file + '" original') }
	$oldRoute = Get-TestRoute
	Register-AgentsCodexSshAlias $profile $file
	$first = [IO.File]::ReadAllText($file)
	Assert-Codex ($first.EndsWith($personal) -and (Get-TestRoute) -ceq $oldRoute) 'Enrollment changed an unrelated SSH connection.'
	Register-AgentsCodexSshAlias $profile $file
	Assert-Codex ([IO.File]::ReadAllText($file) -ceq $first) 'Repeat enrollment changed the config.'
	Assert-AgentsCodexSshRoute $profile $file

	foreach ( $link in @((Get-AgentsSshCodexUri '/work/App #1&x'), (Get-AgentsSshClaudeUri '/work/App #1&x')) ) {
		Assert-Codex ($link.EndsWith('%2Fwork%2FApp%20%231%26x')) 'Desktop SSH link did not encode its Linux workspace.'
	}
	$uri = [Uri](Get-AgentsSshCodexUri)
	Assert-Codex ($uri.Scheme -ceq 'codex' -and $uri.Host -ceq 'settings' -and $uri.AbsolutePath -ceq '/connections/ssh/add' -and
		$uri.Query -ceq '?name=agentswsl-codex&enabled=true&activate=true&projectPath=%2Fhome%2Fagent%2FWorkspace') 'The desktop URI must activate the agent folder on the Codex SSH connection.'
	$claudeDir = $root.CreateSubdirectory('claude')
	# Exercise the real enrollment entry point against an absent desktop app.
	# The fixture ends at key selection before any guest process can be started.
	$repairDir   = $root.CreateSubdirectory('repair')
	$repairApp   = $repairDir.CreateSubdirectory('app')
	$repairSetup = $repairDir.CreateSubdirectory('setup')
	$repairGuest = $repairDir.CreateSubdirectory('guest')
	$entry       = Join-Path $repairSetup.FullName 'Enable-AgentsSSH.ps1'
	[IO.File]::Copy((Join-Path $PSScriptRoot '..\setup\Enable-AgentsSSH.ps1'), $entry)

	foreach ( $module in 'AgentsWSL.SshKeys.ps1', 'AgentsWSL.Apply.ps1' ) {
		[IO.File]::WriteAllText((Join-Path $repairApp.FullName $module), '', $utf8)
	}
	[IO.File]::WriteAllText((Join-Path $repairGuest.FullName 'native-ssh-guest.sh'), '', $utf8)
	[IO.File]::WriteAllText((Join-Path $repairDir.FullName 'AgentsWSL.SshProxy.ps1'), '', $utf8)
	[IO.File]::WriteAllText((Join-Path $repairApp.FullName 'fixture.psd1'), '@{}', $utf8)
	[IO.File]::WriteAllText((Join-Path $repairApp.FullName 'AgentsWSL.SshCodex.ps1'), "function Get-AgentsClaudeDesktopState { 'Missing' }", $utf8)
	$inert = @'
function Enter-AgentsWorker { [Threading.Mutex]::new($true) }
function Get-AgentsConfigPath { Join-Path $PSScriptRoot 'fixture.psd1' }
function Test-AgentsLaunchPolicy { $true }
function Get-AgentsOwner { @{Id=[guid]::Empty;Token='fixture'} }
function Test-AgentsSshGuestOwner { $true }
function Get-AgentsSshConfigPath { Join-Path $PSScriptRoot 'config' }
function Initialize-AgentsSshIdentity {
    param($App,[switch]$Existing)
    if ($App -ceq 'claude' -and $Existing) { throw 'Fixture verified existing Claude key selection.' }
    throw 'Unexpected fresh key request.'
}
'@
	[IO.File]::WriteAllText((Join-Path $repairApp.FullName 'AgentsWSL.Portable.ps1'), $inert, $utf8)

	foreach ( $repair in $false, $true ) {
		$outcome = ''

		try {
			& $entry -App claude -RepairClient:$repair
		} catch {
			$outcome = $_.Exception.Message
		}
		$expected = if ( $repair ) { 'Fixture verified existing Claude key selection.' } else { 'Install Claude Desktop' }
		Assert-Codex ($outcome.Contains($expected)) ('Unexpected missing-app enrollment or repair outcome: ' + $outcome)
	}
	$claudeProfile  = Join-Path $claudeDir.FullName 'config'
	$claudeFragment = Join-Path $claudeDir.FullName 'host.conf'
	$claudeBlock    = $block.Replace('agentswsl-codex', 'agentswsl-claude').Replace('fixture-id', 'fixture-claude-id')
	[IO.File]::WriteAllText($claudeFragment, $claudeBlock + "`n", $utf8)
	[IO.File]::WriteAllText($claudeProfile, $claudeBlock + "`nHost *`n  ProxyCommand never-contact-any-other-host`n", $utf8)
	Register-AgentsDesktopSshAlias $claudeProfile $file claude
	Assert-AgentsDesktopSshRoute $claudeProfile $file claude
	Assert-AgentsDesktopSshRoute $profile $file codex
	$both = [IO.File]::ReadAllText($file)
	Register-AgentsDesktopSshAlias $claudeProfile $file claude
	Register-AgentsDesktopSshAlias $profile $file codex
	Assert-Codex ([IO.File]::ReadAllText($file) -ceq $both -and $both.EndsWith($personal) -and (Get-TestRoute) -ceq $oldRoute) 'Enrolling both desktop apps affects personal hosts or the existing desktop include.'
	[IO.File]::WriteAllText($file, "Host agentswsl-claude`n  User other`n", $utf8)
	$refused = $false

	try {
		Register-AgentsDesktopSshAlias $claudeProfile $file claude
	} catch {
		$refused = $true
	}
	Assert-Codex ($refused -and [IO.File]::ReadAllText($file).StartsWith('Host agentswsl-claude')) 'The Claude setup must preserve a conflicting user alias.'
	& {
		$localData        = $env:LOCALAPPDATA
		$env:LOCALAPPDATA = $claudeDir.FullName

		try {
			$script:fixturePackages = @()
			$script:fixtureSsh      = $true

			function Get-AppxPackage ($Name) { $script:fixturePackages }

			function Test-Path ($LiteralPath) { return $false }

			function Test-AgentsClaudeWindowsSsh { return $script:fixtureSsh }
			Assert-Codex ((Get-AgentsClaudeDesktopState) -ceq 'Missing') 'A missing Windows app must be discoverable.'
			$fixture                = [pscustomobject]@{ Name = 'Claude'; Publisher = 'CN="Anthropic, PBC", O="Anthropic, PBC", C=US'; Version = '18.35363.2.0'; SignatureKind = 'Developer'; Status = 'Ok'; PackageFamilyName = 'Claude_fixture' }
			$script:fixturePackages = @($fixture)
			Assert-Codex ((Get-AgentsClaudeDesktopState) -ceq 'Installed') 'The signed current desktop release is compatible.'
			$script:fixtureSsh = $false
			Assert-Codex ((Get-AgentsClaudeDesktopState) -ceq 'Incompatible') 'A missing or old OpenSSH client must block this route.'
			$script:fixtureSsh = $true

			foreach ( $change in @(@('SignatureKind', 'Store'), @('Version', '2.1.0'), @('Publisher', 'CN=Unrelated'), @('Status', 'Modified')) ) {
				$original = $fixture.($change[0])
				$fixture.($change[0]) = $change[1]
				Assert-Codex ((Get-AgentsClaudeDesktopState) -ceq 'Incompatible') "Ineligible Claude package accepted after changing $($change[0])."
				$fixture.($change[0]) = $original
			}
			$script:fixtureRoute  = ''
			$script:fixtureLaunch = ''

			function Assert-AgentsDesktopSshRoute ($SshConfigPath, $App) { $script:fixtureRoute = "$App $SshConfigPath" }

			function Open-AgentsClaudeDesktopUri ($Uri, $PackageFamily) { $script:fixtureLaunch = "$PackageFamily $Uri" }
			Start-AgentsSshClaude $claudeProfile
			Assert-Codex ($script:fixtureRoute -ceq "claude $claudeProfile" -and $script:fixtureLaunch -ceq 'Claude_fixture claude://code/new?ssh_host=agentswsl-claude&ssh_folder=%2Fhome%2Fagent%2FWorkspace') 'The desktop dispatch selected a different app, host, or folder.'

			function Get-AppxPackage { throw 'Fixture inventory unavailable' }
			Assert-Codex ((Get-AgentsClaudeDesktopState) -ceq 'Unknown') 'A failed Windows inventory was reported as an absent or incompatible client.'
		} finally {
			$env:LOCALAPPDATA = $localData
		}
	}

	foreach ( $conflict in @("Host agentswsl-codex`n  User other", "Host *`n  LocalForward 127.0.0.1:53181 127.0.0.1:53182") ) {
		[IO.File]::WriteAllText($file, $conflict, $utf8)
		$refused = $false

		try {
			Register-AgentsCodexSshAlias $profile $file
		} catch {
			$refused = $true
		}
		Assert-Codex ($refused -and [IO.File]::ReadAllText($file) -ceq $conflict) 'Enrollment replaced an existing alias or inherited an unapproved forwarding.'
	}
	[IO.File]::Delete($file)
	Register-AgentsCodexSshAlias $profile $file
	Assert-AgentsCodexSshRoute $profile $file
	[IO.File]::WriteAllText($fragment, $block + "`nHost *`n  User agent`n", $utf8)
	$refused = $false

	try {
		Register-AgentsCodexSshAlias $profile $file
	} catch {
		$refused = $true
	}
	Assert-Codex $refused 'The managed include may only define the Codex host.'
	'PASS  Codex and Claude desktop SSH routes, missing and incompatible apps, scoped protocol activation, repeat enrollment and personal host preservation.'
} finally {
	$parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')

	if ( $root.Parent.FullName.TrimEnd('\') -ne $parent -or $root.Name -cnotmatch '^agentswsl-codex-ssh [a-f0-9]{32}$' -or
		($root.Attributes -band [IO.FileAttributes]::ReparsePoint) ) {
		throw 'Unexpected SSH fixture location.'
	}
	Remove-Item -LiteralPath $root.FullName -Recurse -Force
}
