$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.NativeIDE.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Wsl.ps1')
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('agentswsl-native-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)

try {
	$profileDir = Join-Path $fixture 'Isolated profile'
	$config     = Join-Path $fixture 'private config'
	# Intentionally invalid. ssh.exe must reject it before any network activity.
	[IO.File]::WriteAllText($config, "AgentsWSLFixtureUnknownOption yes")
	$adapter = Join-Path $PSScriptRoot '..\AgentsWSL-OpenSSH.exe'
	$app     = Join-Path $fixture 'Client\resources\app'
	[void][IO.Directory]::CreateDirectory($app)
	$editor = Join-Path $fixture 'Client\Antigravity IDE.exe'
	[IO.File]::WriteAllText($editor, 'fixture, never executed')
	$productFile = Join-Path $app 'product.json'
	$packageFile = Join-Path $app 'package.json'
	$connector   = Join-Path $app 'extensions\antigravity-remote-openssh'
	[void][IO.Directory]::CreateDirectory((Join-Path $connector 'dist'))
	[IO.File]::WriteAllText((Join-Path $connector 'package.json'), '{"publisher":"google","name":"antigravity-remote-openssh"}')
	[IO.File]::WriteAllText((Join-Path $connector 'dist\extension.js'), 'fixture')
	$product     = '{"applicationName":"antigravity-ide","quality":"stable","serverApplicationName":"antigravity-ide-server","serverDataFolderName":".antigravity-ide-server","ideVersion":"2.10.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","version":"1.107.0"}'
	$package     = '{"name":"Antigravity IDE","version":"1.107.0"}'

	foreach ( $case in @(
		@($product.Replace('stable', 'insiders'), $package),
		@($product.Replace('antigravity-ide-server', 'other'), $package),
		@($product.Replace('2.10.0', '2.10.0/../'), $package),
		@($product.Replace('2.10.0', '2.10.0\n'), $package),
		@($product.Replace('aaaa', 'b;id'), $package),
		@($product.Replace('aaaa', 'aaa'), $package),
		@($product, $package.Replace('1.107.0', '1.108.0')),
		@('broken JSON', $package)
	) ) {
		[IO.File]::WriteAllText($productFile, $case[0])
		[IO.File]::WriteAllText($packageFile, $case[1])
		$blocked = $false

		try {
			[void](New-AgentsNativeAntigravityStartInfo -SshConfigPath $config -ProfileDirectory $profileDir -ExecutablePath $editor)
		} catch {
			$blocked = $_.Exception.Message -match 'stable Windows build|verify Antigravity IDE'
		}

		if ( -not $blocked -or [IO.Directory]::Exists($profileDir) ) {
			throw 'Unsupported or damaged Windows build passed preflight.'
		}
	}
	[IO.File]::WriteAllText($productFile, $product)
	[IO.File]::WriteAllText($packageFile, $package)
	& {
		function Get-AgentsAntigravitySshConfigPath { $config }
		function Get-AgentsWindowsSshTool ($Name) { return $Name }
		function Invoke-AgentsSshTool ($Executable, $Arguments, $InputText, $TimeoutSeconds) {
			$expected = '-T -o BatchMode=yes -F "{0}" agentswsl-antigravity /usr/bin/python3 -IB - {1} {2}' -f $config, $expectedVersion, $expectedCommit
			if ( $Executable -cne 'ssh.exe' -or $Arguments -cne $expected -or $TimeoutSeconds -lt 90 -or
				-not $InputText.Contains('def install_program(') ) {
				throw 'Unexpected server preparation command or build.'
			}
			++$script:prepared
		}
		$script:prepared = 0

		foreach ( $expectedVersion in '2.10.0', '3.12.17' ) {
			$expectedCommit = if ( $expectedVersion -eq '2.10.0' ) { 'a' * 40 } else { 'f' * 40 }
			$next = $product.Replace('2.10.0', $expectedVersion).Replace(('a' * 40), $expectedCommit)
			[IO.File]::WriteAllText($productFile, $next)
			Initialize-AgentsNativeAntigravityServer $editor $config
		}
		if ( $script:prepared -ne 2 ) { throw 'A server build was skipped.' }
		$denied = $false
		try {
			Initialize-AgentsNativeAntigravityServer $editor ($config + '.other')
		} catch {
			$denied = $_.Exception.Message -like '*private AgentSubSystem SSH*'
		}
		if ( -not $denied -or $script:prepared -ne 2 ) { throw 'A foreign SSH profile reached the installer.' }
	}
	$portable = $env:VSCODE_PORTABLE

	try {
		$env:VSCODE_PORTABLE = 'fixture-override'
		$start = New-AgentsNativeAntigravityStartInfo -SshConfigPath $config -ProfileDirectory $profileDir -ExecutablePath $editor
	} finally {
		$env:VSCODE_PORTABLE = $portable
	}

	if ( $start.EnvironmentVariables['AGENTSWSL_SSH_CONFIG'] -cne $config -or
		$start.EnvironmentVariables.ContainsKey('VSCODE_PORTABLE') -or
		$start.EnvironmentVariables['PATH'].Split(';')[0] -cne (Split-Path -Parent $PSScriptRoot) -or
		$start.Arguments -match '--disable-updates|--disable-extension' -or
		$start.Arguments -notmatch '--folder-uri "vscode-remote://ssh-remote\+([0-9a-f]+)/home/agent/Antigravity"' ) {
		throw 'Incorrect native IDE launch plan.'
	}
	$encoded = $Matches[1]
	$custom  = New-AgentsNativeAntigravityStartInfo -SshConfigPath $config -ProfileDirectory $profileDir -ExecutablePath $editor -RemoteFolder '/work/Example #1'

	if ( -not $custom.Arguments.Contains(('ssh-remote+' + $encoded + '/work/Example%20%231"')) ) {
		throw 'Incorrect custom workspace URI.'
	}
	$folder = '/home/agent/Workspaces/Example-0123456789abcdef'
	$parameters = @{ SshConfigPath = $config; ProfileDirectory = $profileDir; ExecutablePath = $editor }
	$multi = New-AgentsNativeAntigravityStartInfo @parameters -RemoteFolder $folder -NamedWorkspace
	$target = '--file-uri "vscode-remote://ssh-remote+' + $encoded + $folder + '.code-workspace"'
	if ( -not $multi.Arguments.EndsWith($target) -or $multi.Arguments.Contains('--folder-uri') -or
		$multi.EnvironmentVariables['AGENTSWSL_SSH_CONFIG'] -cne $config ) {
		throw 'The multi-root workspace changed the private Antigravity connection or used the wrong URI.'
	}
	$bytes  = for ( $i = 0; $i -lt $encoded.Length; $i+=2 ) { [Convert]::ToByte($encoded.Substring($i, 2), 16) }
	$remote = [Text.Encoding]::UTF8.GetString([byte[]]$bytes) | ConvertFrom-Json

	if ( $remote.hostName -cne 'agentswsl-antigravity' ) {
		throw 'Incorrect SSH authority.'
	}
	$settingsFile = Join-Path $profileDir 'Data\User\settings.json'
	$settings     = Get-Content -Raw -LiteralPath $settingsFile | ConvertFrom-Json

	if ( $settings.'remote.antigravitySSH.configFile' -cne $config -or
		$settings.'remote.antigravitySSH.path' -cne 'AgentsWSL-OpenSSH.exe' ) {
		throw 'Missing private connector settings.'
	}
	Add-Member -InputObject $settings -NotePropertyName 'editor.fontSize' -NotePropertyValue 16
	Add-Member -InputObject $settings -NotePropertyName 'urlExample' -NotePropertyValue 'https://example.test/a,]b/*c*/'
	$jsonc = ($settings | ConvertTo-Json).TrimEnd().TrimEnd('}') + ", // editor preferences`r`n}"
	[IO.File]::WriteAllText($settingsFile, $jsonc)
	$before = [IO.File]::ReadAllText($settingsFile)
	[void](New-AgentsNativeAntigravityStartInfo -SshConfigPath $config -ProfileDirectory $profileDir -ExecutablePath $editor)

	if ( [IO.File]::ReadAllText($settingsFile) -cne $before ) {
		throw 'Relaunch changed existing preferences.'
	}

	$probe                       = [Diagnostics.ProcessStartInfo]::new()
	$probe.FileName              = $adapter
	$probe.UseShellExecute       = $false
	$probe.CreateNoWindow        = $true
	$probe.RedirectStandardError = $true
	$probe.EnvironmentVariables['AGENTSWSL_SSH_CONFIG'] = $config

	foreach ( $case in @(
		@('-V', 0, 'OpenSSH'),
		@('-v -T -D 41000 foreign "bash -s"', 1, 'Unexpected editor SSH destination'),
		@('-v -T -D 41000 agentswsl-antigravity "bash -s"', 255, 'bad configuration option|Bad configuration option')
	) ) {
		$probe.Arguments = $case[0]
		$process         = Start-AgentsPipeProcess $probe

		try {
			$process.StandardInput.Close()
			$errors = $process.StandardError.ReadToEndAsync()

			if ( -not $process.WaitForExit(7000) ) {
				$process.Kill()
				throw 'SSH adapter probe timed out.'
			}

			if ( $process.ExitCode -ne $case[1] -or $errors.Result -notmatch $case[2] ) {
				throw "SSH adapter probe failed: $($case[0])"
			}
		} finally {
			$process.Dispose()
		}
	}
	'PASS Windows build detection, server selection, editor preferences, remote IDE URI and private OpenSSH routing.'
} finally {
	if ( (Split-Path -Parent $fixture).TrimEnd('\') -eq ([IO.Path]::GetTempPath()).TrimEnd('\') -and
		(Split-Path -Leaf $fixture) -match '^agentswsl-native-[a-f0-9]{32}$' ) {
		[IO.Directory]::Delete($fixture, $true)
	}
}
