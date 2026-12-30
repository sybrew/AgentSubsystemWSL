# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot 'AgentsWSL.Apps.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.T3.ps1')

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
		't3' {
			Start-AgentsSshT3 -SshConfigPath $connection -RemoteFolder $folder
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
	param([Parameter(Mandatory)][ValidateSet('vscode', 'grok-build', 't3')][string]$App)

	if ( $App -eq 't3' ) { return Get-AgentsT3Executable }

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
	param([Parameter(Mandatory)][ValidateSet('vscode', 'grok-build', 't3')][string]$App)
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

function New-AgentsSshResolverStartInfo ( $ExecutablePath, $Cli, $Data, $Extensions, $Id ) {
	$info                        = [Diagnostics.ProcessStartInfo]::new()
	$info.FileName               = $ExecutablePath
	$info.WorkingDirectory       = $Data
	$info.UseShellExecute        = $false
	$info.CreateNoWindow         = $true
	$info.RedirectStandardOutput = $info.RedirectStandardError = $true
	$info.EnvironmentVariables['ELECTRON_RUN_AS_NODE'] = '1'
	Clear-AgentsEditorOverrides $info
	$info.Arguments = '"{0}" --user-data-dir "{1}" --extensions-dir "{2}" --install-extension {3}' -f $Cli, $Data, $Extensions, $Id

	return $info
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
	$info    = New-AgentsSshResolverStartInfo $ExecutablePath $cli $Data $Extensions $id
	$process = [Diagnostics.Process]::Start($info)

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

function Test-AgentsEditorRestriction ( $Preferences, [string] $Name ) {
	if ( -not $Preferences.Contains( $Name ) ) { return $false }
	if ( $Preferences[$Name] -isnot [bool] ) { throw "Expected a Boolean for $Name." }
	return $Preferences[$Name]
}

function ConvertFrom-AgentsEditorSettings ( [string] $Text ) {
	$strings = '"(?:\\.|[^"\\])*"'
	$json    = [regex]::Replace($Text, $strings+'|//[^\r\n]*|/\*[\s\S]*?\*/|,(?=\s*[}\]])', {
		param($match)
		if ( $match.Value[0] -eq '"' ) { return $match.Value }
		return ' '
	})
	return $json | ConvertFrom-Json -ErrorAction Stop
}

# JSONC markers identify only the properties we added. Existing preferences,
# including identical values, belong to the operator. Ignore indentation changes
# when matching our values, but keep edits to the values or comments inside them.
function Remove-AgentsEditorRestrictions ( [string] $Text, $Privacy, [string] $Marker ) {
	if ( -not $Text.Contains( $Marker ) ) { return $Text }

	$tokens  = [regex]::Matches($Text, '"(?:\\.|[^"\\])*"|//[^\r\n]*|/\*[\s\S]*?\*/|[{}\[\],:]|[^\s{}\[\],:"/]+')
	$updated = [Text.StringBuilder]::new( $Text )
	$depth   = 0

	# Work backwards so that each original token offset stays valid.
	for ( $i = $tokens.Count - 1; $i -ge 2; --$i ) {
		$token = $tokens[$i]
		if ( $token.Value -in '}', ']' ) { ++$depth; continue }
		if ( $token.Value -in '{', '[' ) { --$depth; continue }
		if ( $depth -ne 1 -or $token.Value -cne $Marker ) { continue }

		$key  = $tokens[$i - 2]
		$name = $key.Value.Trim( '"' )

		if ( $tokens[$i - 1].Value -ceq ':' -and $name -cin $Privacy.Keys ) {
			$expected = ConvertTo-Json -Compress $Privacy[$name]
			$actual   = ''
			$next     = $i + 1

			while ( $next -lt $tokens.Count -and $actual.Length -lt $expected.Length ) {
				$actual += $tokens[$next].Value
				++$next
			}

			if ( $actual -ceq $expected -and $next -lt $tokens.Count -and $tokens[$next].Value -in ',', '}' ) {
				$last  = if ( $tokens[$next].Value -ceq ',' ) { $tokens[$next] } else { $tokens[$next - 1] }
				$start = $key.Index
				$space = [Environment]::NewLine + '  '

				if ( $start -ge $space.Length -and $Text.Substring( $start - $space.Length, $space.Length ) -ceq $space ) {
					$start -= $space.Length
				}
				[void] $updated.Remove( $start, $last.Index + $last.Length - $start )
				continue
			}
		}
		[void] $updated.Remove( $token.Index, $token.Length )
	}

	return $updated.ToString()
}

function Initialize-AgentsSshEditor {
	param([Parameter(Mandatory)][ValidateSet('vscode', 'grok-build')][string]$App,
		  [Parameter(Mandatory)][string]$SshConfigPath,
		  [string]$ProfileDirectory = (Join-Path $env:LOCALAPPDATA ('AgentsWSL\Native-' + $App)),
		  [string]$ExecutablePath = (Get-AgentsSshEditorExecutable $App),
		  [string]$VendorExtensions,
		  [Collections.IDictionary]$Preferences = (Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)))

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
	$current  = ConvertFrom-AgentsEditorSettings $original
	$updated  = $original
	$privacy  = [ordered]@{}
	$marker   = '/* AgentSubSystem history restriction */'

	if ( $App -eq 'vscode' ) {
		$privacy['github.copilot.chat.localIndex.enabled'] = $false
		$privacy['chat.sessionSync.enabled']               = $false
		$privacy['chat.mcp.discovery.enabled']             = [ordered]@{
			'claude-desktop'   = $false
			'copilot'          = $false
			'windsurf'         = $false
			'cursor-global'    = $false
			'cursor-workspace' = $false
		}

		if ( Test-AgentsEditorRestriction $Preferences 'RestrictVSCodeHistory' ) {
			foreach ( $name in $privacy.Keys ) {
				$connectionSettings[$name] = $privacy[$name]
			}
		} else {
			$updated = Remove-AgentsEditorRestrictions $original $privacy $marker
		}
	}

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
			$ownership = if ( $privacy.Contains( $name ) ) { $marker + ' ' } else { '' }
			'"' + $name + '": ' + $ownership + (ConvertTo-Json -Compress $connectionSettings[$name])
		} elseif ( $property.Name -cne $name -or -not (Test-AgentsEditorSetting $property.Value $connectionSettings[$name]) ) {
			throw "Check the managed setting '$name' in $settingsPath before launching $($definition.Name)."
		}
	})

	if ( $missing.Count ) {
		$opening = [regex]::Match($updated, '\A(?:\s|//[^\r\n]*(?:\r?\n|$)|/\*[\s\S]*?\*/)*\{')

		if ( -not $opening.Success ) {
			throw "Cannot extend the isolated editor settings in $settingsPath."
		}
		$extra = [Environment]::NewLine + '  ' + ($missing -join (',' + [Environment]::NewLine + '  ')) + ','
		$updated = $updated.Insert( $opening.Length, $extra )
	}

	if ( $updated -cne $original ) {
		[void] ( ConvertFrom-AgentsEditorSettings $updated )
		$temp = Join-Path $user ('.settings-' + [guid]::NewGuid().ToString('N') + '.tmp')

		try {
			[IO.File]::WriteAllText($temp, $updated, [Text.UTF8Encoding]::new($false))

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

function Test-AgentsEditorSetting ( $Value, $Expected ) {

	if ( $Expected -is [int] ) {
		return ($Value -is [int] -or $Value -is [long]) -and $Value -eq $Expected
	}

	if ( $Expected -is [bool] ) {
		return $Value -is [bool] -and $Value -eq $Expected
	}

	# MCP discovery previously used a single switch. Current versions default
	# to importing Copilot CLI servers unless explicitly disabled.
	if ( $Value -is [bool] ) { return -not $Value }
	if ( $Value -isnot [pscustomobject] ) { return $false }
	$copilot = $Value.PSObject.Properties['copilot']

	if ( -not $copilot -or $copilot.Name -cne 'copilot' ) { return $false }

	foreach ( $source in $Value.PSObject.Properties ) {
		if ( $source.Value -isnot [bool] -or $source.Value ) { return $false }
	}

	return $true
}

function New-AgentsSshEditorStartInfo {
	param([Parameter(Mandatory)][ValidateSet('vscode', 'grok-build')][string]$App,
		  [Parameter(Mandatory)][string]$SshConfigPath,
		  [string]$ProfileDirectory = (Join-Path $env:LOCALAPPDATA ('AgentsWSL\Native-' + $App)),
		  [string]$ExecutablePath = (Get-AgentsSshEditorExecutable $App),
		  [string]$VendorExtensions,
		  [string]$RemoteFolder = '/home/agent/Workspace',
		  [switch]$NamedWorkspace)

	# Folder verification can use an older receipt while a new share is pending.
	# Read editor preferences from the current Windows config at handoff.
	$preferences = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	Assert-AgentsSshAllowed $preferences $App
	$uriPath = ConvertTo-AgentsWorkspaceUriPath $RemoteFolder
	$settings = @{
		App              = $App
		SshConfigPath    = $SshConfigPath
		ProfileDirectory = $ProfileDirectory
		ExecutablePath   = $ExecutablePath
		VendorExtensions = $VendorExtensions
		Preferences      = $preferences
	}
	Initialize-AgentsSshEditor @settings
	$profile               = [IO.Path]::GetFullPath($ProfileDirectory)
	$info                  = [Diagnostics.ProcessStartInfo]::new()
	$info.FileName         = $ExecutablePath
	$info.WorkingDirectory = $profile
	$info.UseShellExecute  = $false
	$info.Arguments        = '--new-window --user-data-dir "{0}" --extensions-dir "{1}"' -f (Join-Path $profile 'Data'), (Join-Path $profile 'Extensions')

	if ( $App -eq 'grok-build' ) {
		$info.Arguments += ' --classic'

		if ( Test-AgentsEditorRestriction $preferences 'RestrictGrokAutomation' ) {
			# Disable only the two Windows automation providers in this window.
			$info.Arguments += ' --disable-extension cursor.cursor-computer-use'
			$info.Arguments += ' --disable-extension cursor.cursor-browser-automation'
		}
	}
	# Only managed workspaces use the sibling file. A directory can also end in .code-workspace.
	$uri = 'vscode-remote://ssh-remote+agentswsl-' + $App + $uriPath
	if ( $NamedWorkspace ) {
		$info.Arguments += ' --file-uri "{0}.code-workspace"' -f $uri
	} else {
		$info.Arguments += ' --folder-uri "{0}"' -f $uri
	}
	[void]$info.EnvironmentVariables.Remove('ELECTRON_RUN_AS_NODE')
	Clear-AgentsEditorOverrides $info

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
