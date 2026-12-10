# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Prepare the managed profile and hand off to Windows outside the Forms message loop.
param([Parameter(Mandatory)][ValidateSet('antigravity', 'grok-build', 'vscode', 'codex', 'claude')][string]$App,
	  [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$PolicyHash)
$ErrorActionPreference = 'Stop'

try {
	. (Join-Path $PSScriptRoot 'AgentsWSL.Portable.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.Apply.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.SshKeys.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.NativeIDE.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.SshEditors.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.SshCodex.ps1')
	$script:DistroName = 'agents'
	$config            = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)

	if ( $PolicyHash -ne (Get-AgentsPolicyHash $config) -or -not (Test-AgentsLaunchPolicy $config) ) {
		throw 'Folder access changed before the editor could open. Check Folder access and try again.'
	}

	if ( -not (Test-AgentsSshClientReady $App) ) {
		throw 'The editor SSH connection needs setup.'
	}
	Invoke-AgentsEditorLaunch $App $config
} catch {
	[Console]::Error.WriteLine($_.Exception.Message)
	exit 1
}
