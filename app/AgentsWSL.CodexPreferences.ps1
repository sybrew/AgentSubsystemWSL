# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Offer the handler in Codex. Its account-specific default belongs to Codex.
function Sync-AgentsCodexEditor {
	param( [switch] $Uninstall )

	$directory = Split-Path -Parent $PSScriptRoot
	$launcher  = Join-Path $directory 'AgentsWSL.exe'
	$userFile  = Join-Path ( [Environment]::GetFolderPath( 'UserProfile' ) ) '.codex\config.toml'

	if ( -not [IO.File]::Exists( $userFile ) ) { return }

	try {
		if ( -not $Uninstall ) {
			if ( -not ( Test-AgentsSshClientReady 'codex' ) -or -not ( Test-AgentsSshClientReady 'vscode' ) -or
				-not ( Test-AgentsSshEditorAvailable 'vscode' ) -or -not [IO.File]::Exists( $launcher ) ) { return }
		}

		if ( -not ( 'AgentsWSL.CodexPreferences' -as [type] ) ) {
			Add-Type -Path ( Join-Path $directory 'windows\AgentsWSL.CodexPreferences.cs' )
		}
		[void] [AgentsWSL.CodexPreferences]::Sync( $userFile, $launcher, $Uninstall.IsPresent )
	} catch {
		# A locked settings file should never prevent launching Codex or the tray.
		Write-Verbose 'Codex editor preferences could not be updated.'
	}
}
