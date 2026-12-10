# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Enroll a separate local SSH transport for each native Windows launcher.
[CmdletBinding()]
param([ValidateSet('antigravity', 'grok-build', 'codex', 'vscode', 'claude')][string[]] $App = @('grok-build', 'codex', 'vscode'),
	  [switch] $RepairClient)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$script:DistroName = 'agents'
$script:WorkPrefix = '/work'
$script:LogDir     = Join-Path $env:LOCALAPPDATA 'AgentsWSL'
$packageDir        = Split-Path -Parent $PSScriptRoot
. (Join-Path $packageDir 'app\AgentsWSL.Portable.ps1')
. (Join-Path $packageDir 'app\AgentsWSL.Apply.ps1')
. (Join-Path $packageDir 'app\AgentsWSL.SshKeys.ps1')
. (Join-Path $packageDir 'AgentsWSL.SshProxy.ps1')

$clients = @($App | ForEach-Object { $_.ToLowerInvariant() })

if ( -not $clients.Count -or @($clients | Select-Object -Unique).Count -ne $clients.Count ) {
	throw 'Select each SSH launcher once.'
}

if ( $clients -contains 'antigravity' ) {
	. (Join-Path $packageDir 'app\AgentsWSL.NativeIDE.ps1')
	Assert-AgentsNativeAntigravityBuild (Get-AgentsNativeAntigravityExecutable)
}

if ( $clients -contains 'codex' -or $clients -contains 'claude' ) {
	. (Join-Path $packageDir 'app\AgentsWSL.SshCodex.ps1')
}

if ( $clients -contains 'vscode' -or $clients -contains 'grok-build' ) {
	. (Join-Path $packageDir 'app\AgentsWSL.SshEditors.ps1')
}

$guard = Enter-AgentsWorker

try {
	$settings = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)

	if ( -not (Test-AgentsLaunchPolicy $settings) ) {
		throw 'Open Folder access in AgentSubSystem and review the verification status before enabling SSH launchers.'
	}
	$owner = Get-AgentsOwner $settings
	$wsl   = Join-Path ([Environment]::SystemDirectory) 'wsl.exe'
	$regId = [guid]::Parse($owner.Id)

	if ( -not (Test-AgentsSshGuestOwner $wsl $regId $owner.Token) ) {
		throw 'The guest ownership record could not be verified.'
	}
	$scriptText = [IO.File]::ReadAllText((Join-Path $packageDir 'guest\native-ssh-guest.sh')).Replace("`r`n", "`n")
	$scriptBlob = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($scriptText))
	$install    = @'
set -euo pipefail
umask 077
stage=$(mktemp /usr/local/sbin/.agentswsl-native-ssh.XXXXXXXX)
trap 'rm -f -- "$stage"' EXIT
printf '%s' '__SCRIPT__' | base64 -d > "$stage"
chmod 0700 "$stage"
__SERVER_INSTALL__
(set -- install '__OWNER__' '__KEY__' '__CLIENT__'; source "$stage") >/dev/null
mv -fT -- "$stage" /usr/local/sbin/agentswsl-native-ssh
'@
	$install = $install.Replace('__SCRIPT__', $scriptBlob).Replace('__OWNER__', $owner.Token)
	$errors  = [Collections.Generic.List[string]]::new()

	foreach ( $client in $clients ) {
		try {
			# Withdraw a prior completion marker during repair. Leave the key and
			# host pin intact even if a moved editor or missing extension fails preparation.
			if ( $client -cne 'antigravity' ) {
				$dir    = [IO.Path]::GetDirectoryName((Get-AgentsSshConfigPath $client))
				$marker = Join-Path $dir '.ready'

				if ( [IO.File]::Exists($marker) ) {
					Protect-AgentsSshPath $dir
					[IO.File]::Delete($marker)
				}
			}

			# Repair verifies the existing guest key and rewrites its Windows
			# profile after relocation, even if the desktop app was uninstalled.
			if ( $client -eq 'claude' -and -not $RepairClient -and (Get-AgentsClaudeDesktopState) -cne 'Installed' ) {
				throw 'Install Claude Desktop from claude.com/download and Microsoft OpenSSH 9.4 or newer before setting up the SSH connection.'
			}
			$identity = Initialize-AgentsSshIdentity $client -Existing:$RepairClient

			if ( -not $RepairClient ) {
				$serverInstall = ''

				if ( $client -eq 'antigravity' ) {
					$serverBlob    = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $packageDir 'guest\install-native-antigravity-server.py')))
					$serverInstall = @'
lib=/usr/local/lib/agentswsl-native
install -d -o root -g root -m 0755 "$lib"
server_stage=$(mktemp "$lib/.antigravity-server.XXXXXXXX")
trap 'rm -f -- "$stage" "$server_stage"' EXIT
printf '%s' '__SERVER__' | base64 -d > "$server_stage"
/usr/bin/python3 -I -B "$server_stage"
chmod 0700 "$server_stage"
mv -fT -- "$server_stage" "$lib/antigravity-server.py"
'@
					$serverInstall = $serverInstall.Replace('__SERVER__', $serverBlob)
				}
				$blob = ($identity.PublicKey -split ' ')[1]
				Invoke-WslRoot ($install.Replace('__SERVER_INSTALL__', $serverInstall).Replace('__KEY__', $blob).Replace('__CLIENT__', $client)) -TimeoutSeconds 900 -RegistrationId $regId
			} elseif ( $client -ne 'antigravity' ) {
				$arguments = '--distribution-id {0:B} -u root --cd / --exec /usr/local/sbin/agentswsl-native-ssh client-key {1}' -f $regId, $client
				$enrolled  = Invoke-AgentsSshTool $wsl $arguments

				if ( $enrolled -cne $identity.PublicKey ) {
					throw "The guest has a different or missing $client key. Run SSH enrollment for this app."
				}
			}
			$arguments     = '--distribution-id {0:B} -u root --cd / --exec /usr/local/sbin/agentswsl-native-ssh host-key' -f $regId
			$hostPublicKey = Invoke-AgentsSshTool $wsl $arguments

			if ( -not $hostPublicKey -or $hostPublicKey -match '[\r\n]' ) {
				throw 'Could not verify the guest SSH host identity.'
			}
			Set-AgentsSshTrust -Identity $identity -HostPublicKey $hostPublicKey

			if ( $client -cin @('codex', 'claude') ) {
				Register-AgentsDesktopSshAlias -SshConfigPath $identity.ConfigPath -App $client
			}

			if ( $client -cin @('grok-build', 'vscode') ) {
				Initialize-AgentsSshEditor -App $client -SshConfigPath $identity.ConfigPath
			}

			if ( $client -cne 'antigravity' ) {
				$stage = $marker + '.' + [guid]::NewGuid().ToString('N') + '.tmp'

				try {
					New-AgentsSshTextFile $stage $identity.Alias
					[IO.File]::Move($stage, $marker)
				} finally {
					[IO.File]::Delete($stage)
				}
			}
			Write-Output "$client SSH is ready on this Windows profile."
		} catch {
			$errors.Add(('{0}: {1}' -f $client, $_.Exception.Message))
		}
	}

	if ( $errors.Count ) {
		throw ($errors -join [Environment]::NewLine)
	}
} finally {
	$guard.ReleaseMutex()
	$guard.Dispose()
}
