# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

function Get-AgentsSshClients {
	return [ordered]@{
		antigravity  = 'Antigravity'
		claude       = 'Claude desktop'
		codex        = 'Codex desktop'
		'grok-build' = 'Grok Build'
		t3           = 'T3 Code'
		vscode       = 'VS Code'
	}
}

# This policy belongs to Windows. Never infer it from an earlier guest mount
# receipt, which can still be valid while a new client restriction is active.
function Test-AgentsSshAllowed ( $Config, [string] $App ) {

	if ( -not (Get-AgentsSshClients).Contains( $App ) ) { return $false }
	if ( $Config -isnot [Collections.IDictionary] ) { return $false }
	if ( -not $Config.Contains( 'BlockedSshClients' ) ) { return $true }
	$blocked = $Config['BlockedSshClients']

	if ( $blocked -isnot [array] ) { return $false }

	foreach ( $entry in $blocked ) {
		if ( $entry -isnot [string] -or $entry -eq $App ) { return $false }
	}

	return $true
}

function Assert-AgentsSshAllowed ( $Config, [string] $App ) {

	if ( -not (Test-AgentsSshAllowed $Config $App) ) {
		$name = (Get-AgentsSshClients)[$App]
		throw "SSH access for $name is off in Home > Restrictions. Use a Linux CLI or allow this connection."
	}
}

# Home shortcuts are Linux executable names. They never supply shell fragments or host commands.
function Get-AgentsBuiltInApps {
	@(
		@{ Name = 'Grok'; Command = 'grok'; Kind = 'CLI'; Description = 'Command line' }
		@{ Name = 'Grok Build'; Command = 'grok-build'; Kind = 'IDE'; Description = 'Desktop editor' }
		@{ Name = 'Codex'; Command = 'codex'; Kind = 'CLI'; Description = 'Command line' }
		@{ Name = 'Antigravity'; Command = 'antigravity'; Kind = 'IDE'; Description = 'Desktop editor' }
		@{ Name = 'Antigravity CLI'; Command = 'agy'; Kind = 'CLI'; Description = 'Command line' }
		@{ Name = 'OpenCode'; Command = 'opencode'; Kind = 'CLI'; Description = 'Command line' }
		@{ Name = 'Shell'; Command = ''; Kind = 'CLI'; Description = 'Linux terminal' }
	)
}

function Get-AgentsGuestAppArguments( [string] $Command ) {

	if ( -not $Command ) { return '' }

	if ( $Command -ceq 'claude' ) {
		# GNU env expands the guest variables after the protection gate.
		return ' /usr/bin/env -S "PATH=${HOME}/.local/bin:${PATH} claude"'
	}

	if ( $Command -ceq 'opencode' ) {
		return ' /usr/bin/env -S "PATH=${PATH}:${HOME}/.opencode/bin:${HOME}/.local/bin opencode"'
	}

	if ( $Command -cnotin @('grok', 'grok-build', 'codex', 'antigravity', 'agy') ) {
		throw 'Unknown sandbox app.'
	}

	return ' ' + $Command
}

function Get-AgentsInventoryArguments {

	# Only package code appears in the command. The caller sends app names on stdin.
	$scriptPath = Join-Path ( Split-Path -Parent $PSScriptRoot ) 'guest\app-inventory.py'
	$probe      = [Convert]::ToBase64String( [IO.File]::ReadAllBytes( $scriptPath ) )

	return '/usr/bin/python3 -I -B -c "import base64; exec(base64.b64decode(''' + $probe + '''))"'
}

function Get-AgentsWorkspacePath {
	param([string]$Path)

	if ( -not $Path.StartsWith('/') -or $Path.Length -gt 4096 -or
		$Path -match '\\|[\x00-\x1f\x7f]|//|(?:^|/)\.{1,2}(?:/|$)' ) {
		throw 'Enter an absolute Linux folder, such as /home/agent/Workspace.'
	}

	if ( $Path -ceq '/' ) {
		return '/'
	}

	return $Path.TrimEnd('/')
}

function Get-AgentsRemoteWorkspace {
	param([Collections.IDictionary]$Config, [ValidateSet('antigravity', 'grok-build', 'vscode', 'codex', 'claude', 't3')][string]$App)

	$saved = $Config['EditorWorkspaces']

	if ( $saved -is [Collections.IDictionary] -and $saved.Contains($App) ) {
		return Get-AgentsWorkspacePath $saved[$App]
	}

	if ( $App -ceq 'antigravity' ) {
		return '/home/agent/Antigravity'
	}

	return '/home/agent/Workspace'
}

function ConvertTo-AgentsWorkspaceUriPath {
	param([string]$RemoteFolder)

	$path = Get-AgentsWorkspacePath $RemoteFolder

	return (($path.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/')
}

# These inherited overrides can redirect a managed editor to the Windows
# profile or an existing process despite an explicit --user-data-dir.
function Clear-AgentsEditorOverrides ( [Diagnostics.ProcessStartInfo] $StartInfo ) {

	foreach ( $name in 'VSCODE_APPDATA', 'VSCODE_PORTABLE', 'VSCODE_IPC_HOOK_CLI' ) {
		[void] $StartInfo.EnvironmentVariables.Remove( $name )
	}
}

function Update-AgentsLegacyEditorPreferences {
	param([string]$SettingsPath, [switch]$NewProfile, [switch]$LegacyUpdatePolicy)

	# This one-time migration only touches settings previously seeded by the launcher.
	$directory = [IO.Path]::GetDirectoryName($SettingsPath)
	$marker    = Join-Path $directory '.agentswsl-editor-preferences-v2'

	if ( [IO.File]::Exists($marker) ) { return }

	if ( -not $NewProfile ) {
		$original = [IO.File]::ReadAllText($SettingsPath)
		$legacy   = @{ 'git.enabled' = 'false'; 'git.autofetch' = 'false'; 'git.autoRepositoryDetection' = 'false'
					 'git.openRepositoryInParentFolders' = '"never"' }

		if ( $LegacyUpdatePolicy ) {
			$legacy['update.mode'] = '"none"'
		}
		# Token offsets preserve unrelated values, comments and language overrides in JSONC.
		$tokens = @([regex]::Matches($original, '"(?:\\.|[^"\\])*"|//[^\r\n]*|/\*[\s\S]*?\*/|[{}\[\],:]|[^\s{}\[\],:"/]+') |
			Where-Object { -not ($_.Value.StartsWith('//') -or $_.Value.StartsWith('/*')) })
		$remove = [Collections.Generic.HashSet[int]]::new()
		$depth  = 0

		for ( $i = 0; $i -lt $tokens.Count; $i++ ) {
			$token = $tokens[$i]

			if ( $token.Value -in @('{', '[') ) {
				$depth++
				continue
			}

			if ( $token.Value -in @('}', ']') ) {
				$depth--
				continue
			}

			if ( $depth -ne 1 -or $i + 3 -ge $tokens.Count -or $tokens[$i + 1].Value -cne ':' ) {
				continue
			}

			$name = $token.Value.Trim('"')

			if ( -not $legacy.ContainsKey($name) -or $tokens[$i + 2].Value -cne $legacy[$name] ) {
				continue
			}

			foreach ( $index in $i, ($i + 1), ($i + 2) ) {
				[void]$remove.Add($index)
			}

			if ( $tokens[$i + 3].Value -ceq ',' ) {
				[void]$remove.Add($i + 3)
			} elseif ( $tokens[$i - 1].Value -ceq ',' ) {
				[void]$remove.Add($i - 1)
			}
		}

		if ( $remove.Count ) {
			$updated = [Text.StringBuilder]::new($original)

			foreach ( $index in ($remove | Sort-Object -Descending) ) {
				$token = $tokens[$index]
				[void]$updated.Remove($token.Index, $token.Length)
			}
			$temp = Join-Path $directory ('.preferences-' + [guid]::NewGuid().ToString('N') + '.tmp')

			try {
				[IO.File]::WriteAllText($temp, $updated.ToString(), [Text.UTF8Encoding]::new($false))

				if ( [IO.File]::ReadAllText($SettingsPath) -cne $original ) {
					throw 'Editor settings changed. Open the editor again to retry.'
				}
				[IO.File]::Replace($temp, $SettingsPath, [NullString]::Value)
			} finally {
				if ( [IO.File]::Exists($temp) ) {
					[IO.File]::Delete($temp)
				}
			}
		}
	}
	[IO.File]::WriteAllText($marker, '2')
}
