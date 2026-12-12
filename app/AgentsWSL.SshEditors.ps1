# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot 'AgentsWSL.Apps.ps1')

function Invoke-AgentsEditorLaunch ($App, $Config, [string] $RemoteFolder, [switch] $NamedWorkspace) {

	if ( $NamedWorkspace -and -not $RemoteFolder ) { throw 'The named workspace is missing its Linux folder.' }
	$folder = if ( $RemoteFolder ) { Get-AgentsWorkspacePath $RemoteFolder } else { Get-AgentsRemoteWorkspace $Config $App }

	if ( $App -eq 'antigravity' ) {
		$connection = Get-AgentsAntigravitySshConfigPath
		Start-AgentsNativeAntigravity -SshConfigPath $connection -HostAlias 'agentswsl-antigravity' -RemoteFolder $folder -NamedWorkspace:$NamedWorkspace

		return
	}

	$connection = Get-AgentsSshConfigPath $App

	switch ( $App ) {
		'codex' {
			Start-AgentsSshCodex -SshConfigPath $connection -RemoteFolder $folder
		}
		'claude' {
			Start-AgentsSshClaude -SshConfigPath $connection -RemoteFolder $folder
		}
		default {
			Start-AgentsSshEditor -App $App -SshConfigPath $connection -RemoteFolder $folder -NamedWorkspace:$NamedWorkspace
		}
	}
}

# Windows editor processes have their own settings and resolver extensions. SSH
# itself always reads the app's managed config, including its gated ProxyCommand.
function Get-AgentsSshEditorDefinition {
	param([Parameter(Mandatory)][ValidateSet('vscode', 'grok-build')][string]$App)

	if ( $App -eq 'vscode' ) {
		return @{ Name = 'Visual Studio Code'; Directory = 'Microsoft VS Code'; Executable = 'Code.exe'; Extension = 'ms-vscode-remote.remote-ssh'; ExtensionHome = '.vscode' }
	}

	return @{ Name = 'Grok Build'; Directory = 'Cursor'; Executable = 'Cursor.exe'; Extension = 'anysphere.remote-ssh'; ExtensionHome = '.cursor' }
}

function Get-AgentsSshEditorExecutable {
	param([Parameter(Mandatory)][ValidateSet('vscode', 'grok-build')][string]$App)

	$definition = Get-AgentsSshEditorDefinition $App

	foreach ( $root in @((Join-Path $env:LOCALAPPDATA 'Programs'), $env:ProgramFiles) ) {
		$candidate = Join-Path (Join-Path $root $definition.Directory) $definition.Executable

		if ( [IO.File]::Exists($candidate) ) {
			return $candidate
		}
	}
	throw "Install $($definition.Name) for Windows to use its SSH launcher."
}

function Test-AgentsSshEditorAvailable {
	param([Parameter(Mandatory)][ValidateSet('vscode', 'grok-build')][string]$App)
	try {
		[void](Get-AgentsSshEditorExecutable $App)
		return $true
	} catch {
		return $false
	}
}

function Find-AgentsEditorExtension {
	param([string]$Directory, [string]$Id)

	if ( -not [IO.Directory]::Exists($Directory) -or ([IO.File]::GetAttributes($Directory) -band [IO.FileAttributes]::ReparsePoint) ) {
		return
	}

	$candidates = foreach ( $folder in Get-ChildItem -LiteralPath $Directory -Directory -Filter ($Id + '-*') ) {
		if ( $folder.Name -cnotmatch ('^' + [regex]::Escape($Id) + '-(\d+\.\d+\.\d+)(?:-win32-x64)?$') -or
			($folder.Attributes -band [IO.FileAttributes]::ReparsePoint) ) {
			continue
		}

		$version = $Matches[1]

		try {
			$manifest = Get-Item -LiteralPath (Join-Path $folder.FullName 'package.json') -Force -ErrorAction Stop

			if ( $manifest.Attributes -band [IO.FileAttributes]::ReparsePoint ) {
				continue
			}

			$package = [IO.File]::ReadAllText($manifest.FullName) | ConvertFrom-Json -ErrorAction Stop

			if ( ($package.publisher + '.' + $package.name) -ceq $Id -and $package.version -ceq $version ) {
				[pscustomobject]@{ Version = [version]$version; Directory = $folder }
			}
		} catch {
			continue
		}
	}
	$candidates | Sort-Object Version -Descending | Select-Object -First 1
}

function Copy-AgentsEditorExtension {
	param([IO.DirectoryInfo]$Source, [string]$Destination)

	[void][IO.Directory]::CreateDirectory($Destination)

	foreach ( $entry in $Source.GetFileSystemInfos() ) {
		if ( $entry.Attributes -band [IO.FileAttributes]::ReparsePoint ) {
			throw 'Unexpected link in the installed SSH extension.'
		}
		$target = Join-Path $Destination $entry.Name

		if ( $entry -is [IO.DirectoryInfo] ) {
			Copy-AgentsEditorExtension $entry $target
		} else {
			[IO.File]::Copy($entry.FullName, $target)
		}
	}
}

function Install-AgentsSshEditorResolver {
	param($Definition, [string]$ExecutablePath, [string]$Data, [string]$Extensions, [string]$VendorExtensions)

	$id = $Definition.Extension

	if ( Find-AgentsEditorExtension $Extensions $id ) { return }

	# On a new isolated profile, seed only its vendor SSH extension from the
	# user's installed editor. The editor discovers it on first startup.
	$source = Find-AgentsEditorExtension $VendorExtensions $id

	if ( $source -and -not [IO.File]::Exists((Join-Path $Extensions 'extensions.json')) ) {
		$dest   = Join-Path $Extensions $source.Directory.Name
		$parent = [IO.Path]::GetFullPath([IO.Path]::GetDirectoryName($Extensions))
		$stage  = Join-Path $parent ('resolver-' + [guid]::NewGuid().ToString('N'))

		try {
			Copy-AgentsEditorExtension $source.Directory $stage

			try {
				[IO.Directory]::Move($stage, $dest)
			} catch [IO.IOException] {
				if ( -not (Find-AgentsEditorExtension $Extensions $id) ) {
					throw
				}
			}
		} finally {
			if ( [IO.Directory]::Exists($stage) -and [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($stage)) -eq $parent -and
				[IO.Path]::GetFileName($stage) -cmatch '^resolver-[a-f0-9]{32}$' ) {
				[IO.Directory]::Delete($stage, $true)
			}
		}

		return
	}

	# Let the installed application's own marketplace client download and verify
	# its resolver when no previously installed copy is available.
	$root = [IO.Path]::GetDirectoryName($ExecutablePath)
	$cli  = Join-Path $root 'resources\app\out\cli.js'

	if ( -not [IO.File]::Exists($cli) ) {
		$bin = Join-Path $root 'bin\code.cmd'

		if ( [IO.File]::Exists($bin) -and [IO.File]::ReadAllText($bin) -match '(?i)[\\/]([0-9a-f]{8,40})[\\/]resources[\\/]app[\\/]out[\\/]cli\.js' ) {
			$cli = Join-Path $root ($Matches[1] + '\resources\app\out\cli.js')
		}
	}

	if ( -not [IO.File]::Exists($cli) ) {
		throw "Cannot find the $($Definition.Name) extension installer."
	}
	$info                        = [Diagnostics.ProcessStartInfo]::new()
	$info.FileName               = $ExecutablePath
	$info.WorkingDirectory       = $Data
	$info.UseShellExecute        = $false
	$info.CreateNoWindow         = $true
	$info.RedirectStandardOutput = $info.RedirectStandardError = $true
	$info.EnvironmentVariables['ELECTRON_RUN_AS_NODE'] = '1'
	[void]$info.EnvironmentVariables.Remove('VSCODE_IPC_HOOK_CLI')
	$info.Arguments = '"{0}" --user-data-dir "{1}" --extensions-dir "{2}" --install-extension {3}' -f $cli, $Data, $Extensions, $id
	$process        = [Diagnostics.Process]::Start($info)

	try {
		$out = $process.StandardOutput.ReadToEndAsync()
		$err = $process.StandardError.ReadToEndAsync()

		if ( -not $process.WaitForExit(120000) ) {
			$process.Kill()
			throw "Installing $id timed out."
		}
		$details = ($out.GetAwaiter().GetResult() + ' ' + $err.GetAwaiter().GetResult()).Trim()

		if ( $process.ExitCode -ne 0 -or -not (Find-AgentsEditorExtension $Extensions $id) ) {
			throw "Could not install $id for $($Definition.Name). $details"
		}
	} finally {
		$process.Dispose()
	}
}

function Initialize-AgentsSshEditor {
	param([Parameter(Mandatory)][ValidateSet('vscode', 'grok-build')][string]$App,
		  [Parameter(Mandatory)][string]$SshConfigPath,
		  [string]$ProfileDirectory = (Join-Path $env:LOCALAPPDATA ('AgentsWSL\Native-' + $App)),
		  [string]$ExecutablePath = (Get-AgentsSshEditorExecutable $App),
		  [string]$VendorExtensions)

	$definition = Get-AgentsSshEditorDefinition $App

	if ( -not [IO.File]::Exists($ExecutablePath) ) {
		throw "Cannot find the Windows $($definition.Name) executable."
	}

	if ( -not $VendorExtensions ) {
		$VendorExtensions = Join-Path (Join-Path $env:USERPROFILE $definition.ExtensionHome) 'extensions'
	}
	$config = [IO.Path]::GetFullPath($SshConfigPath)

	if ( -not [IO.File]::Exists($config) ) {
		throw "Enroll the $($definition.Name) SSH connection in AgentSubSystem first."
	}
	$ssh = Join-Path ([Environment]::SystemDirectory) 'OpenSSH\ssh.exe'

	if ( -not [IO.File]::Exists($ssh) ) {
		throw 'Install Windows OpenSSH Client to use this launcher.'
	}
	$profile    = [IO.Path]::GetFullPath($ProfileDirectory)
	$data       = Join-Path $profile 'Data'
	$extensions = Join-Path $profile 'Extensions'
	$user       = Join-Path $data 'User'
	[void][IO.Directory]::CreateDirectory($user)
	[void][IO.Directory]::CreateDirectory($extensions)
	$settings = [ordered]@{
		'remote.SSH.configFile'            = $config; 'remote.SSH.path' = $ssh
		'remote.SSH.enableAgentForwarding' = $false; 'remote.SSH.enableRemoteCommand' = $false
	}
	# A transport opened on a cold boot waits for the guest protection receipt
	# (up to four hours). The native resolvers otherwise give up in 15-30 seconds.
	$connectionSettings = [ordered]@{ 'remote.SSH.connectTimeout' = 14430 }

	if ( $App -eq 'vscode' ) {
		# Spawn system OpenSSH directly; an integrated terminal can stall before
		# producing any SSH output on the Windows desktop.
		$connectionSettings['remote.SSH.useLocalServer'] = $true
	}
	$aliasName    = 'agentswsl-' + $App
	$settingsPath = Join-Path $user 'settings.json'
	$created      = $false

	if ( -not [IO.File]::Exists($settingsPath) ) {
		$seed = [ordered]@{}

		foreach ( $name in $settings.Keys ) {
			$seed[$name] = $settings[$name]
		}

		foreach ( $name in $connectionSettings.Keys ) {
			$seed[$name] = $connectionSettings[$name]
		}
		$seed['remote.SSH.remotePlatform'] = @{ $aliasName = 'linux' }
		$seed['workbench.startupEditor'] = 'none'
		$temp = Join-Path $user ('.settings-' + [guid]::NewGuid().ToString('N') + '.tmp')

		try {
			[IO.File]::WriteAllText($temp, ($seed | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))

			try {
				[IO.File]::Move($temp, $settingsPath)
				$created = $true
			} catch [IO.IOException] {
				if ( -not [IO.File]::Exists($settingsPath) ) {
					throw
				}
			}
		} finally {
			if ( [IO.File]::Exists($temp) ) {
				[IO.File]::Delete($temp)
			}
		}
	}
	$original = [IO.File]::ReadAllText($settingsPath)
	$json     = $original
	$strings  = '"(?:\\.|[^"\\])*"'
	$json     = [regex]::Replace($json, $strings+'|//[^\r\n]*|/\*[\s\S]*?\*/|,(?=\s*[}\]])', {
		param($match)
		if ( $match.Value[0] -eq '"' ) {
			return $match.Value
		}

		return ' '
	})
	$current = $json | ConvertFrom-Json -ErrorAction Stop

	foreach ( $name in $settings.Keys ) {
		$setting = $current.PSObject.Properties[$name]

		if ( -not $setting -or $setting.Value -isnot $settings[$name].GetType() -or $setting.Value -cne $settings[$name] ) {
			throw "Check the managed setting '$name' in $settingsPath before launching $($definition.Name)."
		}
	}
	$missing = @(foreach ( $name in $connectionSettings.Keys ) {
		$property = $current.PSObject.Properties[$name]

		if ( -not $property ) {
			# Insert newly introduced options without reserializing the
			# user's JSONC document or dropping its comments.
			'"' + $name + '": ' + (ConvertTo-Json -Compress $connectionSettings[$name])
		} else {
			$expected  = $connectionSettings[$name]
			$rightType = if ( $expected -is [int] ) { $property.Value -is [int] -or $property.Value -is [long] } else { $property.Value -is [bool] }

			if ( -not $rightType -or $property.Value -ne $expected ) {
				throw "Check the managed setting '$name' in $settingsPath before launching $($definition.Name)."
			}
		}
	})

	if ( $missing.Count ) {
		$opening = [regex]::Match($original, '\A(?:\s|//[^\r\n]*(?:\r?\n|$)|/\*[\s\S]*?\*/)*\{')

		if ( -not $opening.Success ) {
			throw "Cannot extend the isolated editor settings in $settingsPath."
		}
		$extra = [Environment]::NewLine + '  ' + ($missing -join (',' + [Environment]::NewLine + '  ')) + ','
		$temp  = Join-Path $user ('.settings-' + [guid]::NewGuid().ToString('N') + '.tmp')

		try {
			[IO.File]::WriteAllText($temp, $original.Insert($opening.Length, $extra), [Text.UTF8Encoding]::new($false))

			if ( [IO.File]::ReadAllText($settingsPath) -cne $original ) {
				throw 'Editor settings changed during setup. Try opening the editor again.'
			}
			[IO.File]::Replace($temp, $settingsPath, [NullString]::Value)
		} finally {
			if ( [IO.File]::Exists($temp) ) {
				[IO.File]::Delete($temp)
			}
		}
	}
	Update-AgentsLegacyEditorPreferences $settingsPath -NewProfile:$created -LegacyUpdatePolicy
	Install-AgentsSshEditorResolver $definition $ExecutablePath $data $extensions $VendorExtensions
}

function New-AgentsSshEditorStartInfo {
	param([Parameter(Mandatory)][ValidateSet('vscode', 'grok-build')][string]$App,
		  [Parameter(Mandatory)][string]$SshConfigPath,
		  [string]$ProfileDirectory = (Join-Path $env:LOCALAPPDATA ('AgentsWSL\Native-' + $App)),
		  [string]$ExecutablePath = (Get-AgentsSshEditorExecutable $App),
		  [string]$VendorExtensions,
		  [string]$RemoteFolder = '/home/agent/Workspace',
		  [switch]$NamedWorkspace)

	$uriPath = ConvertTo-AgentsWorkspaceUriPath $RemoteFolder
	Initialize-AgentsSshEditor -App $App -SshConfigPath $SshConfigPath -ProfileDirectory $ProfileDirectory -ExecutablePath $ExecutablePath -VendorExtensions $VendorExtensions
	$profile               = [IO.Path]::GetFullPath($ProfileDirectory)
	$info                  = [Diagnostics.ProcessStartInfo]::new()
	$info.FileName         = $ExecutablePath
	$info.WorkingDirectory = $profile
	$info.UseShellExecute  = $false
	$info.Arguments        = '--new-window --user-data-dir "{0}" --extensions-dir "{1}"' -f (Join-Path $profile 'Data'), (Join-Path $profile 'Extensions')

	if ( $App -eq 'grok-build' ) {
		$info.Arguments += ' --classic'
	}
	# Only managed workspaces use the sibling file. A directory can also end in .code-workspace.
	$uri = 'vscode-remote://ssh-remote+agentswsl-' + $App + $uriPath
	if ( $NamedWorkspace ) {
		$info.Arguments += ' --file-uri "{0}.code-workspace"' -f $uri
	} else {
		$info.Arguments += ' --folder-uri "{0}"' -f $uri
	}
	[void]$info.EnvironmentVariables.Remove('ELECTRON_RUN_AS_NODE')
	[void]$info.EnvironmentVariables.Remove('VSCODE_IPC_HOOK_CLI')

	return $info
}

function Start-AgentsSshEditor {
	param([Parameter(Mandatory)][ValidateSet('vscode', 'grok-build')][string]$App,
		  [Parameter(Mandatory)][string]$SshConfigPath, [string]$RemoteFolder = '/home/agent/Workspace',
		  [switch]$NamedWorkspace)

	$info    = New-AgentsSshEditorStartInfo @PSBoundParameters
	$process = [Diagnostics.Process]::Start($info)
	$process.Dispose()
}
