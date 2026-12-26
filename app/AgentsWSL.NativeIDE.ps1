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

function Get-AgentsNativeAntigravityBuild {
	param([string]$ExecutablePath = (Get-AgentsNativeAntigravityExecutable))

	if ( -not [IO.File]::Exists($ExecutablePath) ) {
		throw 'The Windows Antigravity IDE executable is missing.'
	}
	$app = Join-Path ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($ExecutablePath))) 'resources\app'

	$connector = Join-Path $app 'extensions\antigravity-remote-openssh'
	$version   = '\A[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}\z'

	try {
		$product = [IO.File]::ReadAllText((Join-Path $app 'product.json')) | ConvertFrom-Json -ErrorAction Stop
		$package = [IO.File]::ReadAllText((Join-Path $app 'package.json')) | ConvertFrom-Json -ErrorAction Stop
		$ssh     = [IO.File]::ReadAllText((Join-Path $connector 'package.json')) | ConvertFrom-Json -ErrorAction Stop

		# Only these two bounded values enter the remote command. The download
		# origin, platform and archive name are fixed in the Linux installer.
		$compatible = $product -is [pscustomobject] -and $package -is [pscustomobject] -and $ssh -is [pscustomobject] -and
			'antigravity-ide' -ceq $product.applicationName -and 'stable' -ceq $product.quality -and
			'antigravity-ide-server' -ceq $product.serverApplicationName -and
			'.antigravity-ide-server' -ceq $product.serverDataFolderName -and
			$product.ideVersion -is [string] -and $product.ideVersion -cmatch $version -and
			$product.commit -is [string] -and $product.commit -cmatch '\A[0-9a-f]{40}\z' -and
			$product.version -is [string] -and $product.version -cmatch $version -and
			$package.version -is [string] -and $product.version -ceq $package.version -and
			'Antigravity IDE' -ceq $package.name -and 'google' -ceq $ssh.publisher -and
			'antigravity-remote-openssh' -ceq $ssh.name -and [IO.File]::Exists((Join-Path $connector 'dist\extension.js'))
	} catch {
		throw 'Could not verify Antigravity IDE and its SSH extension. Repair the Windows installation and try again.'
	}

	if ( -not $compatible ) {
		throw 'Install the stable Windows build of Antigravity IDE with its Google SSH extension.'
	}

	return [pscustomobject]@{ Version = $product.ideVersion; Commit = $product.commit }
}

function Initialize-AgentsNativeAntigravityServer {
	param([Parameter(Mandatory)][string]$ExecutablePath, [Parameter(Mandatory)][string]$SshConfigPath)

	$build = Get-AgentsNativeAntigravityBuild $ExecutablePath
	$path  = [IO.Path]::GetFullPath($SshConfigPath)

	if ( $path -cne (Get-AgentsAntigravitySshConfigPath) -or $path -match '["\r\n]' ) {
		throw 'The Antigravity connection must use the private AgentSubSystem SSH configuration.'
	}

	# Follow the same host pin, access check and agent identity as an IDE
	# reconnect. Never run the downloaded editor or its installer as root.
	$file = Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\install-native-antigravity-server.py'
	$ssh  = Get-AgentsWindowsSshTool 'ssh.exe'
	$argsText = '-T -o BatchMode=yes -F "{0}" agentswsl-antigravity /usr/bin/python3 -IB - {1} {2}' -f $path, $build.Version, $build.Commit
	[void](Invoke-AgentsSshTool $ssh $argsText ([IO.File]::ReadAllText($file)) 180)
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
	[void](Get-AgentsNativeAntigravityBuild $ExecutablePath)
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
	Clear-AgentsEditorOverrides $start

	return $start
}

function Start-AgentsNativeAntigravity {
	param([Parameter(Mandatory)][string]$SshConfigPath,
		  [ValidateSet('agentswsl-antigravity')][string]$HostAlias = 'agentswsl-antigravity',
		  [string]$RemoteFolder = '/home/agent/Antigravity',
		  [switch]$NamedWorkspace)

	$start = New-AgentsNativeAntigravityStartInfo @PSBoundParameters
	Initialize-AgentsNativeAntigravityServer $start.FileName $SshConfigPath
	$process = [Diagnostics.Process]::Start($start)
	$process.Dispose()
}
