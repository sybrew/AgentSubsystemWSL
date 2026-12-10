# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot 'AgentsWSL.Wsl.ps1')

# These are the only native commands available to the Home power worker.
function New-AgentsWorkspaceCommand {
	param([ValidateSet('List', 'Stop', 'Agent')][string] $Command, [guid] $RegistrationId)

	$info           = New-AgentsProcessStartInfo
	$info.Arguments = switch ( $Command ) {
		'List' { '--list --running --quiet' }
		'Stop' { '--terminate agents' }
		'Agent' {
			if ( $RegistrationId -eq [guid]::Empty ) { throw 'A managed registration is required.' }
			'--distribution-id {0} -u agent --cd / --exec /usr/bin/id -un' -f $RegistrationId.ToString('B')
		}
	}
	$info.RedirectStandardInput  = $true
	$info.RedirectStandardOutput = $true
	$info.RedirectStandardError  = $true
	$info.StandardOutputEncoding = $info.StandardErrorEncoding = (New-Object Text.UTF8Encoding $false)
	$info.EnvironmentVariables['WSL_UTF8'] = '1'
	return $info
}

function Invoke-AgentsWorkspaceCommand {
	param([string] $Command, [guid] $RegistrationId = [guid]::Empty, [ValidateRange(1, 60)][int] $TimeoutSeconds = 20)

	$process           = New-Object Diagnostics.Process
	$process.StartInfo = New-AgentsWorkspaceCommand $Command $RegistrationId

	try {
		[void]$process.Start()
		$output    = $process.StandardOutput.ReadToEndAsync()
		$errorText = $process.StandardError.ReadToEndAsync()
		$process.StandardInput.Close()

		if ( -not $process.WaitForExit($TimeoutSeconds * 1000) ) {
			try { $process.Kill() } catch [InvalidOperationException] { }
			throw "The WSL workspace operation timed out ($TimeoutSeconds s)."
		}
		$detail = $errorText.GetAwaiter().GetResult().Replace([string][char]0, '').Trim()
		$text   = $output.GetAwaiter().GetResult().Replace([string][char]0, '').Trim()

		if ( $process.ExitCode -ne 0 ) {
			if ( -not $detail ) { $detail = $text }
			throw ('WSL workspace operation failed ({0}). {1}' -f $process.ExitCode, $detail)
		}
		return $text
	} finally {
		$process.Dispose()
	}
}

function Test-AgentsWorkspaceRunning {
	$list = Invoke-AgentsWorkspaceCommand List -TimeoutSeconds 5
	return @($list -split '\r?\n' | ForEach-Object { $_.Trim() }) -contains 'agents'
}

function Wait-AgentsWorkspaceStopped {
	param([int] $TimeoutMilliseconds = 20000)

	$timer = [Diagnostics.Stopwatch]::StartNew()
	do {
		if ( -not (Test-AgentsWorkspaceRunning) ) { return }
		if ( $timer.ElapsedMilliseconds -ge $TimeoutMilliseconds ) { break }
		Start-Sleep -Milliseconds 250
	} while ( $true )
	throw 'WSL still reports agents running. Cancel any external reconnect attempts and try again.'
}

function Get-AgentsWorkspaceOwner {
	param([string] $ConfigPath, [switch] $RequireVerified, $Expected)

	$dir = [IO.Path]::GetDirectoryName($ConfigPath)

	foreach ( $file in 'mount-transaction.json', 'queued-folder-policy.sha256' ) {
		if ( [IO.File]::Exists((Join-Path $dir $file)) ) {
			throw 'A folder update is pending. Finish it before changing workspace power.'
		}
	}
	if ( $script:DistroName -cne 'agents' ) { throw 'The workspace registration name changed.' }
	$config = Import-PowerShellDataFile -LiteralPath $ConfigPath
	$owner  = Get-AgentsOwner $config

	if ( -not $owner -or $owner.PSObject.Properties['PendingAction'] -or [guid]$owner.Id -eq [guid]::Empty ) {
		throw 'Workspace ownership is unconfirmed. Open Setup to verify it.'
	}
	if ( $Expected -and (([guid]$owner.Id -ne [guid]$Expected.Id) -or $owner.Token -cne $Expected.Token) ) {
		throw 'Workspace ownership changed while processing the power request.'
	}
	if ( $RequireVerified -and -not (Test-AgentsLaunchPolicy $config) ) {
		throw 'Open Folder access to verify the current permissions before starting the workspace.'
	}
	return $owner
}

function Invoke-AgentsWorkspacePower {
	param([Parameter(Mandatory)][ValidateSet('Start', 'Stop', 'Restart')][string] $Action)

	# All app-managed provisioning, mount and package changes use this mutex.
	$guard = Enter-AgentsWorker

	try {
		$path  = Get-AgentsConfigPath
		$start = $Action -ne 'Stop'
		$owner = Get-AgentsWorkspaceOwner $path -RequireVerified:$start
		$id    = [guid]$owner.Id

		if ( $Action -ne 'Start' -and (Test-AgentsWorkspaceRunning) ) {
			Invoke-AgentsGuest ownership @($owner.Token) -RegistrationId $id -TimeoutSeconds 20
			# WSL accepts only a name for termination. Recheck its registration
			# immediately before dispatch. All guest launches use the GUID.
			$null = Get-AgentsWorkspaceOwner $path -Expected $owner -RequireVerified:$start
			$null = Invoke-AgentsWorkspaceCommand Stop -TimeoutSeconds 20
			Wait-AgentsWorkspaceStopped
		}
		if ( -not $start ) { return }

		$null = Get-AgentsWorkspaceOwner $path -Expected $owner -RequireVerified
		$user = Invoke-AgentsWorkspaceCommand Agent $id -TimeoutSeconds 30
		if ( $user -cne 'agent' ) { throw 'The workspace did not start as agent.' }
		Invoke-AgentsGuest ownership @($owner.Token) -RegistrationId $id -TimeoutSeconds 20
		$null = Get-AgentsWorkspaceOwner $path -Expected $owner -RequireVerified
		# The UI starts its existing agent readiness monitor for this exact registration.
		return $id.ToString('B')
	} finally {
		$guard.ReleaseMutex()
		$guard.Dispose()
	}
}
