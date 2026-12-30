# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot 'AgentsWSL.Apps.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.CodexPreferences.ps1')

# Codex, T3 Code and Claude desktop discover their named hosts in the user's Windows OpenSSH config.
function Assert-AgentsDesktopSshRoute {
	param([string]$SshConfigPath, [string]$UserConfig, [ValidateSet('codex', 'claude', 't3')][string]$App = 'codex')

	$hostAlias = 'agentswsl-' + $App

	if ( -not [IO.File]::Exists($SshConfigPath) ) {
		throw "Set up the $App SSH connection in AgentSubSystem first."
	}
	$ssh       = Get-AgentsWindowsSshTool 'ssh.exe'
	$expected  = Invoke-AgentsSshTool $ssh ('-G -F "' + $SshConfigPath + '" ' + $hostAlias)
	$arguments = if ( $UserConfig ) { '-G -F "' + $UserConfig + '" ' + $hostAlias } else { '-G ' + $hostAlias }
	$effective = Invoke-AgentsSshTool $ssh $arguments
	# Verify the host the app will use, including additive SSH directives in a personal config.
	# Never print the personal config or its resolved values in diagnostics.
	$routeOptions = @(
		'user', 'hostname', 'port', 'hostkeyalias', 'hostkeyalgorithms'
		'userknownhostsfile', 'globalknownhostsfile', 'stricthostkeychecking'
		'identitiesonly', 'identityfile', 'certificatefile', 'identityagent'
		'proxycommand', 'proxyjump', 'controlmaster', 'controlpath', 'controlpersist'
		'forwardagent', 'forwardx11', 'permitlocalcommand', 'localcommand', 'remotecommand'
		'localforward', 'remoteforward', 'dynamicforward'
	)
	$keys     = '^(' + ($routeOptions -join '|') + ') '
	$baseline = @(($expected -split '\r?\n') -cmatch $keys | Sort-Object)
	$current  = @(($effective -split '\r?\n') -cmatch $keys | Sort-Object)

	if ( -not $baseline.Count -or $baseline -cnotcontains 'user agent' -or
		$baseline -cnotcontains ('hostkeyalias ' + $hostAlias) -or -not ($baseline -cmatch '^proxycommand ') -or
		($baseline -join "`n") -cne ($current -join "`n") ) {
		throw "Your SSH configuration changes the managed $App connection. Check the $hostAlias entry and its applicable SSH options."
	}
}

function Register-AgentsDesktopSshAlias {
	param([Parameter(Mandatory)][string]$SshConfigPath,
		  [string]$UserConfig = (Join-Path ([Environment]::GetFolderPath('UserProfile')) '.ssh\config'),
		  [ValidateSet('codex', 'claude', 't3')][string]$App = 'codex')

	$hostAlias = 'agentswsl-' + $App
	$title     = if ( $App -eq 'claude' ) { 'Claude' } elseif ( $App -eq 't3' ) { 'T3 Code' } else { 'Codex' }
	$fragment  = Join-Path ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($SshConfigPath))) 'host.conf'

	if ( -not [IO.File]::Exists($fragment) ) {
		throw "The $title SSH host profile is missing. Run SSH setup again."
	}
	$hostLines = @([IO.File]::ReadAllLines($fragment) -match '^\s*(Host|Match)\s')

	if ( $hostLines.Count -ne 1 -or $hostLines[0] -cne ('Host ' + $hostAlias) ) {
		throw "The $title SSH include must contain only its own host."
	}
	$file = [IO.Path]::GetFullPath($UserConfig)
	$dir  = [IO.Path]::GetDirectoryName($file)
	[void][IO.Directory]::CreateDirectory($dir)

	foreach ( $path in @($dir, $file) ) {
		$existing = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue

		if ( $existing -and ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) ) {
			throw "Cannot register $title in a redirected Windows SSH directory or config file."
		}
	}
	$include = 'Include ' + (ConvertTo-AgentsSshConfigPath $fragment)
	$exists  = [IO.File]::Exists($file)
	$saved   = if ( $exists ) { [IO.File]::ReadAllText($file, [Text.UTF8Encoding]::new($false, $true)) } else { '' }

	if ( @($saved -split '\r?\n') -ccontains $include ) {
		Assert-AgentsDesktopSshRoute $SshConfigPath $file $App
		return
	}

	if ( $saved -match ('(?im)^\s*Host\s+(?:[^#\r\n]*?[ \t])?' + $hostAlias + '(?=[ \t#\r\n]|$)') ) {
		throw "Your SSH config already defines $hostAlias. Choose a different name for the existing host before enrolling $title."
	}
	$newline   = if ( $saved.Contains("`n") -and -not $saved.Contains("`r`n") ) { "`n" } else { "`r`n" }
	$label     = '# Agents WSL - ' + $title + ' desktop'
	$header    = $label + $newline + $include + $newline
	$oldHeader = [regex]::Match($saved, '(?m)^' + [regex]::Escape($label) + '\r?\nInclude "[^"\r\n]+"\r?\n')
	$body      = if ( $oldHeader.Success ) { $saved.Remove($oldHeader.Index, $oldHeader.Length) } else { $saved }
	$temp      = Join-Path $dir ('.agentswsl-' + $App + '-' + [guid]::NewGuid().ToString('N') + '.tmp')

	try {
		$hash = if ( $exists ) { (Get-FileHash -LiteralPath $file).Hash }

		# Refuse to overwrite non-UTF-8 encodings that ReadAllText can auto-detect.
		if ( $exists -and (Get-Item -LiteralPath $file -Force).Length -ne [Text.Encoding]::UTF8.GetByteCount($saved) ) {
			throw 'The Windows SSH config requires UTF-8 without a byte-order mark.'
		}
		[IO.File]::WriteAllText($temp, $header + $body, [Text.UTF8Encoding]::new($false))
		Assert-AgentsDesktopSshRoute $SshConfigPath $temp $App

		if ( $exists ) {
			if ( [IO.File]::ReadAllText($file) -cne $saved -or (Get-FileHash -LiteralPath $file).Hash -cne $hash ) {
				throw 'Your SSH config changed during setup. Run setup again.'
			}
			[IO.File]::Replace($temp, $file, [NullString]::Value)
		} else {
			[IO.File]::Move($temp, $file)
		}
	} finally {
		if ( [IO.File]::Exists($temp) ) {
			[IO.File]::Delete($temp)
		}
	}
}

function Get-AgentsSshCodexUri {
	param([string]$RemoteFolder = '/home/agent/Workspace')
	# This desktop protocol adds/enables the specific host and activates its Linux project.
	return 'codex://settings/connections/ssh/add?name=agentswsl-codex&enabled=true&activate=true&projectPath=' + [Uri]::EscapeDataString((Get-AgentsWorkspacePath $RemoteFolder))
}

function Assert-AgentsCodexSshRoute {
	param([string]$SshConfigPath, [string]$UserConfig)
	Assert-AgentsDesktopSshRoute @PSBoundParameters -App codex
}

function Register-AgentsCodexSshAlias {
	param([string]$SshConfigPath, [string]$UserConfig)
	Register-AgentsDesktopSshAlias @PSBoundParameters -App codex
}

function Start-AgentsSshCodex {
	param([Parameter(Mandatory)][string]$SshConfigPath, [string]$RemoteFolder = '/home/agent/Workspace')

	Assert-AgentsDesktopSshRoute $SshConfigPath

	if ( -not (Test-Path -LiteralPath 'Registry::HKEY_CLASSES_ROOT\codex') ) {
		throw 'Install Codex desktop for Windows to open a remote Codex project.'
	}
	$info                 = New-Object Diagnostics.ProcessStartInfo
	$info.FileName        = Get-AgentsSshCodexUri $RemoteFolder
	$info.UseShellExecute = $true
	Sync-AgentsCodexEditor
	$process              = [Diagnostics.Process]::Start($info)

	if ( $process ) {
		$process.Dispose()
	}
}

function Test-AgentsClaudeWindowsSsh {

	# Inventory runs on Home. Read only the inbox file's local version resource here.
	# Enrollment and launch validate its Microsoft signature before using it.
	$path = Join-Path ([Environment]::SystemDirectory) 'OpenSSH\ssh.exe'

	if ( -not [IO.File]::Exists($path) ) {
		return $false
	}

	$version = [Diagnostics.FileVersionInfo]::GetVersionInfo($path)

	return ($version.ProductName -eq 'OpenSSH for Windows' -and [version]::new($version.FileMajorPart, $version.FileMinorPart) -ge [version]'9.4')
}

function Get-AgentsClaudeDesktopRegistration {

	# Anthropic distributes its current direct Windows client as an MSIX named Claude.
	# The Store client also has a Code tab, but uses a different built-in SSH client.
	$packages = @(Get-AppxPackage -Name '*Claude*' -ErrorAction Stop | Where-Object { $_.Name -in @('Claude', 'Anthropic.Claude') })
	$direct   = $packages | Where-Object {
		$_.Name -eq 'Claude' -and $_.SignatureKind -in @('Developer', 'Enterprise') -and $_.Status -eq 'Ok' -and
		$_.Publisher -match '(?:^|,\s*)O="Anthropic, PBC"(?:,|$)' -and
		[version]$_.Version -ge [version]'2.2553.0'
	} | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1

	if ( $direct -and (Test-AgentsClaudeWindowsSsh) ) {
		return @{ State = 'Installed'; PackageFamily = $direct.PackageFamilyName }
	}

	$legacy = Join-Path $env:LOCALAPPDATA 'AnthropicClaude\claude.exe'

	if ( $packages.Count -or [IO.File]::Exists($legacy) -or (Test-Path -LiteralPath 'Registry::HKEY_CLASSES_ROOT\claude') ) {
		return @{ State = 'Incompatible' }
	}

	return @{ State = 'Missing' }
}

function Get-AgentsClaudeDesktopState {
	try {
		return (Get-AgentsClaudeDesktopRegistration).State
	} catch {
		return 'Unknown'
	}
}

function Get-AgentsSshClaudeUri {
	param([string]$RemoteFolder = '/home/agent/Workspace')
	return 'claude://code/new?ssh_host=agentswsl-claude&ssh_folder=' + [Uri]::EscapeDataString((Get-AgentsWorkspacePath $RemoteFolder))
}

function Open-AgentsClaudeDesktopUri ([Uri]$Uri, [string]$PackageFamily) {

	# Pin URI activation to the eligible, signed package even if a different
	# application is set as the default Windows handler for claude:// links.
	Add-Type -AssemblyName System.Runtime.WindowsRuntime
	$options                                    = [Windows.System.LauncherOptions, Windows.System, ContentType = WindowsRuntime]::new()
	$options.TargetApplicationPackageFamilyName = $PackageFamily
	$operation                                  = [Windows.System.Launcher, Windows.System, ContentType = WindowsRuntime]::LaunchUriAsync($Uri, $options)
	$asTask                                     = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
		$_.Name -eq 'AsTask' -and $_.IsGenericMethodDefinition -and $_.GetParameters().Length -eq 1 -and
		$_.GetParameters()[0].ParameterType.Name -ceq 'IAsyncOperation`1'
	} | Select-Object -First 1
	$task = $asTask.MakeGenericMethod([bool]).Invoke($null, @($operation))

	if ( -not $task.Wait(10000) -or -not $task.Result ) {
		throw 'Windows could not open the SSH session link in Claude Desktop.'
	}
}

function Start-AgentsSshClaude {
	param([Parameter(Mandatory)][string]$SshConfigPath, [string]$RemoteFolder = '/home/agent/Workspace')

	$installed = Get-AgentsClaudeDesktopRegistration

	if ( $installed.State -cne 'Installed' ) {
		throw 'Install the current Windows desktop app from claude.com/download and Microsoft OpenSSH 9.4 or newer.'
	}
	Assert-AgentsDesktopSshRoute -SshConfigPath $SshConfigPath -App claude
	Open-AgentsClaudeDesktopUri (Get-AgentsSshClaudeUri $RemoteFolder) $installed.PackageFamily
}
