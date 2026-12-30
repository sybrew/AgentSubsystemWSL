# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

function New-AgentsProcessStartInfo {
	param(
		[string] $Program = ( Join-Path ( [Environment]::SystemDirectory ) 'wsl.exe' ),
		[string] $Arguments
	)

	$start                 = [Diagnostics.ProcessStartInfo]::new( $Program, $Arguments )
	$start.UseShellExecute = $false
	$start.CreateNoWindow  = $true

	if ( [IO.Path]::GetFileName( $Program ) -ieq 'wsl.exe' ) {
		# Change only the child's copy. Other WSL sessions keep their own exports.
		[void] $start.EnvironmentVariables.Remove( 'WSLENV' )
	}

	return $start
}

function Start-AgentsPipeProcess {
	param([Parameter(Mandatory)][Diagnostics.ProcessStartInfo] $StartInfo)

	# Process.Start creates and flushes a text writer before callers can access
	# BaseStream. A preamble would become input, even on an otherwise empty pipe.
	$StartInfo.RedirectStandardInput = $true

	if ( $StartInfo.PSObject.Properties['StandardInputEncoding'] ) {
		$StartInfo.StandardInputEncoding = [Text.UTF8Encoding]::new( $false )

		return [Diagnostics.Process]::Start( $StartInfo )
	}

	# Windows PowerShell 5.1 uses Console.InputEncoding for the writer.
	# Keep the console code page and scope the no-BOM encoding to Start only.
	$original = [Console]::InputEncoding

	if ( $original.CodePage -ne 65001 -or -not $original.GetPreamble().Length ) {
		return [Diagnostics.Process]::Start( $StartInfo )
	}

	try {
		[Console]::InputEncoding = [Text.UTF8Encoding]::new( $false )

		return [Diagnostics.Process]::Start( $StartInfo )
	} finally {
		[Console]::InputEncoding = $original
	}
}

function Invoke-AgentsWslText {
	param([string] $Arguments, [string] $Failure)

	$start                        = New-AgentsProcessStartInfo -Arguments $Arguments
	$start.RedirectStandardOutput = $true
	$process                      = [Diagnostics.Process]::Start( $start )

	try {
		$output = $process.StandardOutput.ReadToEnd()
		$process.WaitForExit()

		if ( $process.ExitCode -ne 0 ) {
			throw $Failure
		}

		return $output.Replace( [string][char]0, '' ).Trim()
	} finally {
		$process.Dispose()
	}
}

function Start-AgentsWslTerminal {
	param([string] $Arguments, [switch] $PreferTerminal, [ValidatePattern('^[a-fA-F0-9]{64}$')][string] $AddingPolicyHash,
		[string] $DirectClient)

	# Terminal can reuse an existing process and its environment. Start the
	# isolated WSL child inside the tab. Pass folder names as data, never code.
	$engine  = Join-Path ( [Environment]::SystemDirectory ) 'WindowsPowerShell\v1.0\powershell.exe'
	$worker  = Join-Path $PSScriptRoot 'AgentsWSL.Wsl.ps1'
	$payload = [Convert]::ToBase64String( [Text.Encoding]::Unicode.GetBytes( $Arguments ) )
	$options = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $worker, $payload
	if ( $AddingPolicyHash ) { $options += ' ' + $AddingPolicyHash }
	if ( $DirectClient -cin 'codex', 'grok', 'agy', 'claude', 'opencode' ) { $options += ' ' + $DirectClient }

	if ( $PreferTerminal -and $worker -notmatch ';' ) {
		$terminal = Get-Command wt.exe -CommandType Application -ErrorAction SilentlyContinue

		if ( $terminal ) {
			Start-Process -FilePath $terminal.Source -ArgumentList ( '"{0}" {1}' -f $engine, $options )
			return
		}
	}

	Start-Process -FilePath $engine -ArgumentList $options -WindowStyle Normal
}

function New-AgentsTerminalStartInfo {
	param([string] $Payload)

	$arguments = [Text.Encoding]::Unicode.GetString( [Convert]::FromBase64String( $Payload ) )
	$homeArgs  = '-d agents -u agent --cd /home/agent -- '
	$explorer  = '--distribution-id \{[0-9a-f-]{36}\} -u agent --cd / --exec '

	if ( $arguments -cnotmatch "\A(?:$homeArgs|$explorer)/usr/local/bin/agentswsl-launch(?: |$)" ) {
		throw 'Expected an AgentSubSystem terminal command.'
	}
	$start                = New-AgentsProcessStartInfo -Arguments $arguments
	$start.CreateNoWindow = $false

	return $start
}

function Initialize-AgentsTerminalWorkspace ($StartInfo, [string] $AddingPolicyHash, [string] $DirectClient) {

	$config = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	$changed = 'Folder access changed before the terminal could open. Check Folder access and try again.'
	if ( $AddingPolicyHash -and $AddingPolicyHash -cne (Get-AgentsPolicyHash $config) ) { throw $changed }
	if ( ($AddingPolicyHash -or $DirectClient) -and -not (Test-AgentsLaunchPolicy $config) ) {
		$effective = Get-AgentsAddingLaunchConfig $config
		if ( -not $effective -and $DirectClient -and -not $AddingPolicyHash ) {
			$effective = Get-AgentsVerifiedLaunchConfig $config
		}
		if ( -not $effective ) { throw $changed }
		$config = $effective
	}
	$owner = Get-AgentsOwner $config
	$id    = ([guid]$owner.Id).ToString('B')

	if ( $StartInfo.Arguments.StartsWith('-d agents ', [StringComparison]::Ordinal) ) {
		$StartInfo.Arguments = '--distribution-id ' + $id + $StartInfo.Arguments.Substring('-d agents'.Length)
	} elseif ( -not $StartInfo.Arguments.StartsWith(('--distribution-id ' + $id + ' '), [StringComparison]::OrdinalIgnoreCase) ) {
		throw 'Workspace ownership changed before the terminal could open.'
	}
	Repair-AgentsGitGate $owner
	if ( $DirectClient -and $DirectClient -cne 'opencode' ) {
		. (Join-Path $PSScriptRoot 'AgentsWSL.Workspaces.ps1')
		Set-AgentsDirectTerminalPreferences $config $StartInfo $DirectClient
	}
}

if ( $MyInvocation.InvocationName -ne '.' ) {
	$ErrorActionPreference = 'Stop'
	$env:PSModulePath      = Join-Path $PSHOME 'Modules'
	$start                 = New-AgentsTerminalStartInfo $args[0]
	. (Join-Path $PSScriptRoot 'AgentsWSL.Portable.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.Apply.ps1')
	$script:DistroName = 'agents'
	$directClient = if ( $args.Count -gt 1 -and $args[-1] -cin 'codex', 'grok', 'agy', 'claude', 'opencode' ) { $args[-1] }
	$addingPolicyHash = if ( $args.Count -gt 2 -or ($args.Count -eq 2 -and -not $directClient) ) { $args[1] }
	Initialize-AgentsTerminalWorkspace $start $addingPolicyHash $directClient
	$child = [Diagnostics.Process]::Start( $start )

	try {
		$child.WaitForExit()
		exit $child.ExitCode
	} finally {
		$child.Dispose()
	}
}
