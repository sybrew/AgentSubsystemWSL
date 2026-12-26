# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Prepare the remote workspace outside the Forms message loop. Save stops before app launch.
param(
	[Parameter(Mandatory)][ValidateSet('antigravity', 'grok-build', 'vscode', 'codex', 'claude', 'shell', 'grok', 'agy', 'sync')][string] $App,
	[Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string] $PolicyHash,
	[switch] $OpenAnyway,
	[ValidatePattern('\A[A-Za-z0-9_-]{1,48}-[a-f0-9]{16}\z')][string] $WorkspaceKey,
	[ValidatePattern('\A[a-f0-9]{64}\z')][string] $WorkspaceRevision,
	[switch] $Terminal
)
$ErrorActionPreference = 'Stop'
$guard = $null
$locked = $false

try {
	$sync = $App -eq 'sync'
	if ( $sync -and (-not $WorkspaceKey -or -not $WorkspaceRevision -or $OpenAnyway -or $Terminal) ) {
		throw 'Invalid workspace update.'
	}
	. (Join-Path $PSScriptRoot 'AgentsWSL.Portable.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.Apply.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.SshKeys.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.NativeIDE.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.SshEditors.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.SshCodex.ps1')
	$script:DistroName = 'agents'
	if ( $WorkspaceKey ) {
		# Read the current selection after acquiring the lock. A slower, older
		# worker must never put an earlier folder list back after a newer launch.
		$guard = [Threading.Mutex]::new($false, 'Local\AgentsWSL-WorkspaceLaunch-' + $WorkspaceKey)
		try {
			$locked = $guard.WaitOne(120000)
		} catch [Threading.AbandonedMutexException] {
			$locked = $true
		}
		if ( -not $locked ) { throw 'Another app is still opening this workspace. Try again.' }
	}
	$config = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	if ( -not $sync -and -not $Terminal ) { Assert-AgentsSshAllowed $config $App }

	$changed = 'Folder access changed. Check Folder access and try again.'
	if ( $PolicyHash -ne (Get-AgentsPolicyHash $config) ) { throw $changed }

	$workspace = ''
	if ( -not (Test-AgentsLaunchPolicy $config) ) {
		if ( -not $OpenAnyway ) { throw $changed }
		$effective = Get-AgentsAddingLaunchConfig $config
		if ( -not $effective ) { throw $changed }
		if ( -not $WorkspaceKey ) { $workspace = Get-AgentsAddingWorkspace $config $effective $App }
		$config = $effective
	}

	if ( $sync ) {
		# Save can update open clients, but must never start a stopped distro.
		. (Join-Path $PSScriptRoot 'AgentsWSL.WorkspacePower.ps1')
		if ( -not (Test-AgentsWorkspaceRunning) ) {
			'Deferred'
			return
		}
	} elseif ( -not $Terminal -and -not (Test-AgentsSshClientReady $App) ) {
		throw 'The editor SSH connection needs setup.'
	}
	if ( $WorkspaceKey ) {
		. (Join-Path $PSScriptRoot 'AgentsWSL.Workspaces.ps1')
		$launch = @{ App = $App; Hint = '' }
		if ( $App -ceq 'codex' -and -not $Terminal ) { $launch.App = 'codex-desktop' }
		$workspace = Initialize-AgentsNamedWorkspace $config $WorkspaceKey $WorkspaceRevision $PolicyHash -OpenAnyway:$OpenAnyway -SyncOnly:$sync -Launch $launch
		if ( $sync ) { return }

		if ( $Terminal ) {
			Start-AgentsWorkspaceTerminal $config $workspace $App $PolicyHash $launch.Hint
		} else {
			# Grok reads its sandbox file from a folder root. The sibling
			# multi-root document opens the original projects instead.
			$asFolder = $App -ceq 'grok-build' -and $launch.Hint -ceq 'folder'
			Assert-AgentsSshAllowed (Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)) $App
			Invoke-AgentsEditorLaunch $App $config $workspace -NamedWorkspace:(-not $asFolder)
		}
	} elseif ( $Terminal -or $config['ActiveWorkspace'] ) {
		throw 'The workspace selection changed. Open the app again from Home.'
	} else {
		if ( $App -cin 'codex', 'grok-build' ) {
			if ( -not $workspace ) { $workspace = Get-AgentsRemoteWorkspace $config $App }
			if ( $workspace -ceq (Get-AgentsRemoteWorkspace @{} $App) ) {
				. (Join-Path $PSScriptRoot 'AgentsWSL.Workspaces.ps1')
				Initialize-AgentsDefaultEditor $config $App $PolicyHash -OpenAnyway:$OpenAnyway
			}
		}
		Assert-AgentsSshAllowed (Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)) $App
		Invoke-AgentsEditorLaunch $App $config $workspace
	}
} catch {
	[Console]::Error.WriteLine($_.Exception.Message)
	exit 1
} finally {
	if ( $locked ) { $guard.ReleaseMutex() }
	if ( $guard ) { $guard.Dispose() }
}
