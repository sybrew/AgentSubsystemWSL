# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot 'AgentsWSL.Apps.ps1')

# Windows client for the dedicated Linux workspace. The caller verifies the
# owned distro and current folder-protection receipt before opening a window.
function Get-AgentsNativeAntigravityExecutable {

	foreach ( $directory in @((Join-Path $env:LOCALAPPDATA 'Programs'), $env:ProgramFiles) ) {
		$candidate = Join-Path $directory 'Antigravity IDE\Antigravity IDE.exe'

		if ( [IO.File]::Exists($candidate) ) {
			return $candidate
		}
	}
	throw 'Install Antigravity IDE for Windows to open a native editor window.'
}

function Assert-AgentsNativeAntigravityBuild {
	param([string]$ExecutablePath = (Get-AgentsNativeAntigravityExecutable))

	if ( -not [IO.File]::Exists($ExecutablePath) ) {
		throw 'The Windows Antigravity IDE executable is missing.'
	}
	$app = Join-Path ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($ExecutablePath))) 'resources\app'

	try {
		$product    = [IO.File]::ReadAllText((Join-Path $app 'product.json')) | ConvertFrom-Json -ErrorAction Stop
		$package    = [IO.File]::ReadAllText((Join-Path $app 'package.json')) | ConvertFrom-Json -ErrorAction Stop
		$compatible = 'antigravity-ide' -ceq $product.applicationName -and
					  '2.9.0' -ceq $product.ideVersion -and
					  '021820754b38bd33967f549fa46e3962c493e320' -ceq $product.commit -and
					  '1.107.0' -ceq $product.version -and '1.107.0' -ceq $package.version -and
					  'Antigravity IDE' -ceq $package.name
	} catch {
		throw 'Could not verify the installed Windows Antigravity IDE product and package metadata. Repair the Windows installation and try again.'
	}

	if ( -not $compatible ) {
		throw 'The Windows editor does not match the SSH server included with AgentSubSystem. Use Antigravity IDE 2.9.0 build 021820754b38bd33967f549fa46e3962c493e320, or install an AgentSubSystem release that supports your editor.'
	}
}

function New-AgentsNativeAntigravityStartInfo {
	param([Parameter(Mandatory)][string]$SshConfigPath,
		  [ValidateSet('agentswsl-antigravity')][string]$HostAlias = 'agentswsl-antigravity',
		  [string]$RemoteFolder = '/home/agent/Antigravity',
		  [string]$ProfileDirectory = (Join-Path $env:LOCALAPPDATA 'AgentsWSL\NativeAntigravity'),
		  [string]$ExecutablePath = (Get-AgentsNativeAntigravityExecutable),
		  [switch]$NamedWorkspace)

	$uriPath = ConvertTo-AgentsWorkspaceUriPath $RemoteFolder
	$config  = [IO.Path]::GetFullPath($SshConfigPath)

	if ( -not [IO.File]::Exists($config) ) {
		throw 'The private AgentSubSystem SSH configuration is missing.'
	}
	Assert-AgentsNativeAntigravityBuild -ExecutablePath $ExecutablePath
	$systemSsh = Join-Path ([Environment]::SystemDirectory) 'OpenSSH\ssh.exe'

	if ( -not [IO.File]::Exists($systemSsh) ) {
		throw 'Install the Windows OpenSSH Client optional feature first.'
	}
	$adapter    = 'AgentsWSL-OpenSSH.exe'
	$packageDir = Split-Path -Parent $PSScriptRoot

	if ( -not [IO.File]::Exists((Join-Path $packageDir $adapter)) ) {
		throw 'The AgentSubSystem OpenSSH adapter is missing.'
	}

	$profile      = [IO.Path]::GetFullPath($ProfileDirectory)
	$data         = Join-Path $profile 'Data'
	$extensions   = Join-Path $profile 'Extensions'
	$user         = Join-Path $data 'User'
	$settingsFile = Join-Path $user 'settings.json'
	$settings     = [ordered]@{
		'remote.antigravitySSH.configFile' = $config
		'remote.antigravitySSH.path'       = $adapter
	}
	[void][IO.Directory]::CreateDirectory($extensions)
	[void][IO.Directory]::CreateDirectory($user)
	$created = $false

	if ( -not [IO.File]::Exists($settingsFile) ) {
		$seed = Join-Path $user ('.settings-' + [guid]::NewGuid().ToString('N') + '.tmp')

		try {
			[IO.File]::WriteAllText($seed, ($settings | ConvertTo-Json), [Text.UTF8Encoding]::new($false))

			try {
				[IO.File]::Move($seed, $settingsFile)
				$created = $true
			} catch [IO.IOException] {
				if ( -not [IO.File]::Exists($settingsFile) ) {
					throw
				}
			}
		} finally {
			if ( [IO.File]::Exists($seed) ) {
				[IO.File]::Delete($seed)
			}
		}
	}
	# Read JSON with comments as accepted by the editor, without rewriting the
	# file. The first regex alternative protects strings (URLs, escapes, etc.).
	$tokens = '"(?:\\.|[^"\\])*"'
	$json   = [IO.File]::ReadAllText($settingsFile)
	$json   = [regex]::Replace($json, $tokens + '|//[^\r\n]*|/\*[\s\S]*?\*/', {
		param($match)
		if ( $match.Value[0] -eq '"' ) {
			return $match.Value
		}

		return ' '
	})
	$json = [regex]::Replace($json, $tokens + '|,(?=\s*[}\]])', {
		param($match)
		if ( $match.Value -eq ',' ) {
			return ''
		}

		return $match.Value
	})

	try {
		$current = $json | ConvertFrom-Json -ErrorAction Stop
	} catch {
		throw "Cannot verify the isolated editor settings in $settingsFile."
	}

	foreach ( $key in $settings.Keys ) {
		$setting = $current.PSObject.Properties[$key]

		if ( -not $setting -or $setting.Value -isnot $settings[$key].GetType() -or
			$setting.Value -cne $settings[$key] ) {
			throw "The isolated editor setting '$key' differs in $settingsFile."
		}
	}

	Update-AgentsLegacyEditorPreferences $settingsFile -NewProfile:$created

	# Google's resolver encodes the host as UTF-8 JSON, then lowercase hex.
	$target                 = [Text.Encoding]::UTF8.GetBytes((@{ hostName = $HostAlias } | ConvertTo-Json -Compress))
	$authority              = [BitConverter]::ToString($target).Replace('-', '').ToLowerInvariant()
	$uri                    = 'vscode-remote://ssh-remote+' + $authority + $uriPath
	$start                  = [Diagnostics.ProcessStartInfo]::new()
	$start.FileName         = $ExecutablePath
	$start.UseShellExecute  = $false
	$start.WorkingDirectory = $profile
	$start.Arguments        = '--new-window --user-data-dir "{0}" --extensions-dir "{1}"' -f $data, $extensions
	if ( $NamedWorkspace ) {
		$start.Arguments += ' --file-uri "{0}.code-workspace"' -f $uri
	} else {
		$start.Arguments += ' --folder-uri "{0}"' -f $uri
	}
	# The Google extension runs "ssh -V" through a shell before using spawn.
	# An unquoted absolute adapter path fails on Windows paths containing spaces.
	$start.EnvironmentVariables['PATH'] = $packageDir + ';' + $start.EnvironmentVariables['PATH']
	$start.EnvironmentVariables['AGENTSWSL_SSH_CONFIG'] = $config
	[void]$start.EnvironmentVariables.Remove('ELECTRON_RUN_AS_NODE')

	return $start
}

function Start-AgentsNativeAntigravity {
	param([Parameter(Mandatory)][string]$SshConfigPath,
		  [ValidateSet('agentswsl-antigravity')][string]$HostAlias = 'agentswsl-antigravity',
		  [string]$RemoteFolder = '/home/agent/Antigravity',
		  [switch]$NamedWorkspace)

	$start   = New-AgentsNativeAntigravityStartInfo @PSBoundParameters
	$process = [Diagnostics.Process]::Start($start)
	$process.Dispose()
}
