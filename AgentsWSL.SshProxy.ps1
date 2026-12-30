# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# OpenSSH ProxyCommand. stdout and stdin are the SSH protocol, including binary packets.
function Test-AgentsSshGuestOwner {
	param([string] $WslExe, [guid] $RegistrationId, [string] $Token, [switch] $UpgradeGitGate)

	if ( $Token -cnotmatch '^[a-f0-9]{32}$' ) {
		return $false
	}

	# Read a digest of a root-protected file, without disclosing the expected token.
	$probe = @'
set -eu
state=/var/lib/agentswsl
test ! -L "$state" && test -d "$state" && test "$(stat -c '%u:%a' "$state")" = 0:700 || exit 1
test ! -L "$state/owner" && test -f "$state/owner" && test "$(stat -c '%u:%a' "$state/owner")" = 0:600 || exit 1
printf '%s' "$(cat "$state/owner")" | sha256sum
'@
	if ( $UpgradeGitGate ) {
		# Recheck this hint against the managed installation under the worker lock.
		$probe += "`n" + @'
gate=/usr/local/sbin/agentswsl-git-gate
if [[ -u /usr/bin/git || -g /usr/bin/git || -u /usr/lib/git-core/git || -g /usr/lib/git-core/git ||
      -u "$gate" || -g "$gate" || ( -f "$gate" && ( -L "$gate.revision" || ! -f "$gate.revision" ||
      $(<"$gate.revision") != 4 ) ) ]]; then
    echo legacy-gate
fi
'@
	}
	$result = Invoke-AgentsSshTool $WslExe ('--distribution-id ' + $RegistrationId.ToString('B') + ' -u root --cd / --exec /bin/bash -s') ($probe + "`n") 60
	$sha    = [Security.Cryptography.SHA256]::Create()

	try {
		$expected = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($Token))).Replace('-', '').ToLowerInvariant()
	} finally {
		$sha.Dispose()
	}

	$identity = $expected + '  -'

	if ( $UpgradeGitGate -and $result -ceq ($identity + "`nlegacy-gate") ) {
		Repair-AgentsGitGate @{ Id = $RegistrationId; Token = $Token } -LegacyObserved
		return $true
	}
	if ( $UpgradeGitGate -and $result -ceq $identity -and [IO.File]::Exists((Get-AgentsInstructionPath) + '.pending') ) {
		Repair-AgentsGitGate @{ Id = $RegistrationId; Token = $Token } -SyncInstructions
	}

	return ($result -ceq $identity)
}

function Invoke-AgentsSshByteStream {
	param([Diagnostics.ProcessStartInfo] $StartInfo)

	$StartInfo.UseShellExecute = $false
	# Inherit OpenSSH's existing protocol pipes directly; passing through a
	# PowerShell text pipeline or managed buffered stream can stall a handshake.
	$StartInfo.CreateNoWindow        = $false
	$StartInfo.RedirectStandardInput = $StartInfo.RedirectStandardOutput = $false
	$process                         = New-Object Diagnostics.Process
	$process.StartInfo               = $StartInfo
	$started                         = $false

	try {
		$started = $process.Start()
		$process.WaitForExit()

		return $process.ExitCode
	} finally {
		if ( $started -and -not $process.HasExited ) {
			$process.Kill()
		}
		$process.Dispose()
	}
}

function Get-AgentsSshLaunchConfig {
	param($Owner, [int] $TimeoutSeconds = 14400, [string] $Client)

	$path = Get-AgentsConfigPath
	$directory = [IO.Path]::GetDirectoryName($path)
	$last = Join-Path $directory 'last-verified.psd1'
	$queue = Join-Path $directory 'queued-folder-policy.sha256'
	$timer = [Diagnostics.Stopwatch]::StartNew()
	$idle = [Diagnostics.Stopwatch]::new()

	do {
		$request = Import-PowerShellDataFile -LiteralPath $path
		if ( $Client ) { Assert-AgentsSshAllowed $request $Client }
		$currentOwner = Get-AgentsOwner $request
		if ( $currentOwner.Id -ne $Owner.Id -or $currentOwner.Token -cne $Owner.Token ) {
			throw 'Distro ownership changed during the SSH connection.'
		}
		$worker = Test-AgentsWorkerActive
		$state = Get-AgentsMountState
		$effective = Get-AgentsVerifiedLaunchConfig $request
		if ( -not $effective -and $worker -and $state.Status -eq 'Pending' ) {
			$effective = Get-AgentsAddingLaunchConfig $request
		}
		if ( $effective ) { return $effective }
		if ( $state.Status -in 'Failed', 'Unknown' -or -not [IO.File]::Exists($last) ) { return }

		# A restart drops the old SSH stream while the worker is still checking
		# this boot. Wait for a new receipt, including after a revocation.
		if ( $worker -and $state.Status -eq 'Pending' ) {
			$idle.Reset()
		} else {
			# Allow the main window a few timer ticks to start the next approved
			# update. Unverified manual changes and abandoned requests stay closed.
			if ( -not $worker -and -not (Test-AgentsQueuedPolicy $queue (Get-AgentsPolicyHash $request)) ) { return }
			$idle.Start()
			if ( $idle.Elapsed.TotalSeconds -ge 5 ) { return }
		}
		if ( $timer.Elapsed.TotalSeconds -ge $TimeoutSeconds ) {
			throw 'Timed out waiting for AgentSubSystem to verify folder access.'
		}
		Start-Sleep -Milliseconds 750
	} while ( $true )
}

function New-AgentsSshPriority ($Requested) {

	# An Explorer reservation interrupts private staging. A connection can wait
	# for the baseline check and use that policy without restarting the scan.
	$state = Get-AgentsMountState
	if ( $state.Status -ceq 'Pending' -and (Get-ToolField $state 'Phase') -cin 'Checking', 'Adding', 'NewExclusions' -and
		$state.PSObject.Properties['Progress'] -and (Test-AgentsWorkerActive) -and
		(Get-ToolField $state 'PolicyHash') -ceq (Get-AgentsPolicyHash $Requested) ) {
		$last = Join-Path ([IO.Path]::GetDirectoryName((Get-AgentsConfigPath))) 'last-verified.psd1'
		if ( [IO.File]::Exists($last) -and (Test-AgentsOnlyAddedFolders (Import-PowerShellDataFile -LiteralPath $last) $Requested) ) {
			return
		}
	}
	return New-AgentsExplorerPriority
}

function Start-AgentsSshProxy {
	param([ValidateSet('antigravity', 'grok-build', 'codex', 'vscode', 'claude', 't3')][string] $App = 'antigravity')

	$script:DistroName = 'agents'
	. (Join-Path $PSScriptRoot 'app\AgentsWSL.Portable.ps1')
	. (Join-Path $PSScriptRoot 'app\AgentsWSL.Apply.ps1')
	. (Join-Path $PSScriptRoot 'app\AgentsWSL.SshKeys.ps1')
	$request = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	Assert-AgentsSshAllowed $request $App
	$owner = Get-AgentsOwner $request
	$priority = New-AgentsSshPriority $request
	try {
		$config = Get-AgentsSshLaunchConfig $owner -Client $App
		if ( -not $config ) {
			throw 'Open Folder access in AgentSubSystem and review the verification status before connecting.'
		}
		$registrationId = [guid]::Parse([string] $owner.Id)
		$wsl            = Join-Path ([Environment]::SystemDirectory) 'wsl.exe'

		if ( -not (Test-AgentsSshGuestOwner $wsl $registrationId $owner.Token -UpgradeGitGate) ) {
			throw 'The guest ownership record could not be verified.'
		}
		if ( -not (Get-AgentsSshLaunchConfig $owner -Client $App) ) {
			throw 'The current folder settings could not be verified during the SSH connection.'
		}
	} finally {
		# The priority reservation covers connection setup, never the SSH session.
		if ( $priority ) { $priority.Dispose() }
	}
	$start = New-AgentsProcessStartInfo
	# WSL resolves the Windows registry GUID. A newly registered distro with the same name cannot serve this stream.
	$start.Arguments = '--distribution-id ' + $registrationId.ToString('B') + ' -u root --cd / --exec /usr/local/sbin/agentswsl-native-ssh serve'

	if ( $App -ne 'antigravity' ) {
		$start.Arguments += ' ' + $App.ToLowerInvariant()
	}

	return (Invoke-AgentsSshByteStream $start)
}

if ( $MyInvocation.InvocationName -ne '.' ) {
	$ErrorActionPreference = 'Stop'
	$ProgressPreference    = 'SilentlyContinue'

	try {
		# Older Antigravity SSH profiles omit the client name.
		$client = if ( -not $args.Count ) {
			'antigravity'
		} elseif ( $args.Count -eq 1 -and $args[0] -cin @('antigravity', 'grok-build', 'codex', 'vscode', 'claude', 't3') ) {
			$args[0]
		} else {
			throw 'Unknown SSH launcher.'
		}
		# Windows OpenSSH starts its ProxyCommand with a reduced environment. Use the
		# inbox Windows PowerShell modules, independent of inherited profile paths.
		$env:PSModulePath = [IO.Path]::Combine($PSHOME, 'Modules')
		Import-Module ([IO.Path]::Combine($env:PSModulePath, 'Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1')) -ErrorAction Stop
		Import-Module ([IO.Path]::Combine($env:PSModulePath, 'Microsoft.PowerShell.Management\Microsoft.PowerShell.Management.psd1')) -ErrorAction Stop
		exit (Start-AgentsSshProxy $client)
	} catch {
		[Console]::Error.WriteLine($_.Exception.Message)
		exit 1
	}
}
