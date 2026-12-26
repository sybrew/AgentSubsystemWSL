# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Receive Codex's json_stdin payload from the launcher.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentsWSL.Diagnostics.ps1')

try {
	. (Join-Path $PSScriptRoot 'AgentsWSL.Portable.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.SshKeys.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.SshEditors.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.EditorTarget.ps1')

	$inputStream = [IO.StreamReader]::new( [Console]::OpenStandardInput(), [Text.UTF8Encoding]::new( $false, $true ), $false )
	$buffer      = [char[]]::new( 65537 )

	try {
		$count = $inputStream.ReadBlock( $buffer, 0, $buffer.Length )
	} finally {
		$inputStream.Dispose()
	}

	if ( -not $count -or $count -eq $buffer.Length ) { throw 'Invalid editor request size.' }
	$request = [string]::new( $buffer, 0, $count ) | ConvertFrom-Json

	if ( $request.target -cne 'custom:agentswsl_vscode' ) { throw 'Unknown editor target.' }
	$config = $null
	if ( $request.hostConfig -and $request.hostConfig.kind -ceq 'ssh' ) {
		$config = Import-PowerShellDataFile -LiteralPath ( Get-AgentsConfigPath )
	}
	$start  = New-AgentsCodexEditorStartInfo -Request $request -Config $config
	$editor = [Diagnostics.Process]::Start( $start )

	try {
		# A second instance forwards its request to the first, then exits.
		if ( $editor.WaitForExit( 1500 ) -and $editor.ExitCode -ne 0 ) { throw 'VS Code rejected the request.' }
	} finally {
		$editor.Dispose()
	}
} catch {
	[void](Write-AgentsDiagnostic -Directory (Join-Path $env:LOCALAPPDATA 'AgentsWSL') -Operation 'App action' -Failure $_ -Message 'Could not open the editor.')
	exit 1
}
