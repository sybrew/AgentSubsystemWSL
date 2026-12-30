# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Private stdout protocol used by Software and Restrictions. All network and guest I/O happens off the UI thread.
param([ValidateSet('Inventory', 'Check', 'Install', 'OpenCodeCheck', 'OpenCodeInstall', 'GitOn', 'GitOff', 'GitStatus', 'Instructions', 'AllowCodexReads', 'BlockCodexReads')]
	  [string] $Action = 'Check', [string] $Id, [string] $Version,
	  [string] $ExpectedRelease, [switch] $AllowRecent, [switch] $AllowPublisherTrust, [switch] $SkipGuest, [switch] $Background)
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding $false

try {
	. (Join-Path $PSScriptRoot 'AgentsWSL.Portable.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.Apply.ps1')
	$script:DistroName = 'agents'
	$script:LogDir     = Split-Path -Parent (Get-AgentsConfigPath)

	if ( $Action -in 'GitOn', 'GitOff' ) {
		Set-AgentsGitRestriction ($Action -eq 'GitOn')
		$result = @{ Message = 'Git preference applied.'; Rows = @() }
	} elseif ( $Action -in 'AllowCodexReads', 'BlockCodexReads' ) {
		Set-AgentsCodexChatAccess ([guid]$Id) ($Action -eq 'AllowCodexReads')
		$result = @{ Message = 'Codex chat preference applied.'; Rows = @() }
	} elseif ( $Action -eq 'Instructions' ) {
		$line = [Console]::ReadLine()
		if ( $null -eq $line ) { throw 'The worker did not receive agent instructions.' }
		$bytes = [Convert]::FromBase64String($line)
		Set-AgentsInstructionSettings ([Text.UTF8Encoding]::new($false, $true).GetString($bytes))
		$result = @{ Message = 'Agent instructions saved.'; Rows = @() }
	} elseif ( $Action -eq 'OpenCodeCheck' ) {
		$result = @{ Message = 'Checked OpenCode.'; Rows = @(Get-AgentsSoftwareUpdates -Id opencode -FirstInstall 6>$null) }
	} elseif ( $Action -in 'Install', 'OpenCodeInstall' ) {
		$first = $Action -eq 'OpenCodeInstall'
		Install-AgentsSoftwareUpdate -Id $Id -Version $Version -ExpectedRelease $ExpectedRelease -AllowRecent:$AllowRecent -AllowPublisherTrust:$AllowPublisherTrust -FirstInstall:$first -ReportProgress 6>$null
		$message = if ( $first ) { "Installed OpenCode $Version." } else { "Updated $Id to $Version." }
		$result = @{ Message = $message; Rows = @() }
	} else {
		foreach ( $module in 'NativeIDE', 'SshEditors', 'AppLauncher', 'Telemetry', 'WorkspacePower' ) {
			. (Join-Path $PSScriptRoot ("AgentsWSL.$module.ps1"))
		}

		if ( $Action -eq 'GitStatus' ) {
			$result = Get-AgentsGitRestrictionStatus
			[Console]::WriteLine(($result | ConvertTo-Json -Compress))
			exit 0
		}
		$inventory = Get-AgentsSoftwareInventory -SkipGuest:$SkipGuest

		if ( $Action -eq 'Check' -and -not $Background -and $inventory.GuestState -eq 'Stopped' -and -not $inventory.Cached ) {
			$inventory = Get-AgentsSoftwareInventory -StartGuest
		}
		$result  = @{ Inventory = $inventory; Message = $inventory.Message; Rows = @() }
		$offline = $inventory.Cached -and $inventory.GuestState -in 'Stopped', 'Unavailable'

		if ( $Action -eq 'Check' -and ($inventory.GuestState -eq 'Running' -or $offline) ) {
			$ids = @($inventory.Installed | Where-Object { $_ -cin @('codex', 'grok', 'grok-build', 'agy', 'antigravity', 'node', 'bun', 'lighthouse', 'opencode') })

			if ( $ids.Count ) {
				$result.Rows = @(Get-AgentsSoftwareUpdates -Id $ids -Offline:$offline -ReportPublisherPhase:$Background 6>$null)
			}

			$failed = @($result.Rows | Where-Object Status -eq 'Unavailable').Count

			if ( $failed ) {
				$result.Message = "Could not check $failed of $($ids.Count) releases. Select a tool for details."
			} elseif ( $ids.Count ) {
				$result.Message = 'Version check finished.'
			} else {
				$result.Message = 'No installed tools use the built-in version check.'
			}
			if ( $offline ) {
				$result.Message += ' Used the last Linux inventory. Available updates will be verified when agents starts.'
			}
		}
	}
	[Console]::WriteLine(($result | ConvertTo-Json -Depth 6 -Compress))
} catch {
	[Console]::Error.WriteLine($_.Exception.Message)
	exit 1
}
