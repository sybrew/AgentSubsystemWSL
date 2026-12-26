# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Windows PowerShell 5.1. Only persist structured fields that do not contain user input.
function Get-AgentsDiagnosticFrame ($Path, $Line, $Function) {

	if ( -not $Path -or $Line -lt 1 ) { return }

	$file = [IO.Path]::GetFileName($Path)

	if ( $file -notmatch '^AgentsWSL(?:\.[A-Za-z]+)?\.ps1$' ) { return }

	$directory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path))

	if ( $directory -ine $PSScriptRoot -and
		($directory -ine [IO.Path]::GetDirectoryName($PSScriptRoot) -or $file -ine 'AgentsWSL.ps1') ) {
		return
	}

	$frame = [ordered]@{ file = $file; line = [int]$Line }

	if ( $Function -cmatch '^[A-Za-z]+-[A-Za-z][A-Za-z0-9]{0,62}$' ) {
		$frame.function = $Function
	}

	return $frame
}

function Write-AgentsDiagnostic {
	param([string]$Operation,
		  [Management.Automation.ErrorRecord]$Failure, [Exception]$Exception, [string]$Message,
		  [string]$Directory = $script:LogDir)

	$lock = $null

	try {
		# A new UI action must still show its original error. Keep arbitrary labels out of the log.
		$lifecycle = $Operation -cin @('Window started', 'Tray started', 'Tray exit', 'Setup close',
			'Windows shutdown', 'Message loop ended', 'Previous session interrupted')
		if ( -not $lifecycle -and $Operation -cnotin @('Startup', 'Window host', 'Window callback', 'App action', 'Explorer launch',
			'Open About link', 'Open restrictions', 'Open instructions', 'Change Git restriction', 'Save agent instructions', 'Workspace power') ) {
			$Operation = 'App action'
		}

		$id    = [Guid]::NewGuid().ToString('N').Substring(0, 12)
		$entry = [ordered]@{ id = $id; time = [DateTimeOffset]::Now.ToString('o'); operation = $Operation; pid = $PID }

		if ( $Failure ) {
			$Exception = $Failure.Exception
		}

		if ( $Exception ) {
			$cause           = $Exception.GetBaseException()
			$entry.exception = $cause.GetType().FullName
			$entry.hresult   = '0x{0:X8}' -f $cause.HResult
			$methods         = @(foreach ( $frame in ([Diagnostics.StackTrace]::new($cause, $false)).GetFrames() ) {
				$method = $frame.GetMethod()

				if ( $method -and $method.DeclaringType -and $method.DeclaringType.FullName -cmatch '^AgentsWSL\.[A-Za-z0-9_+]+$' -and
					$method.Name -cmatch '^[A-Za-z_][A-Za-z0-9_]*$' ) {
					$method.DeclaringType.FullName + '.' + $method.Name
				}
			})

			if ( $methods.Count ) {
				$entry.methods = @($methods | Select-Object -First 3)
			}

			if ( -not $Failure -and $Exception -is [Management.Automation.RuntimeException] ) {
				$Failure = $Exception.ErrorRecord
			}
		}

		# Never persist arbitrary messages, command arguments, exception Data, or source lines.
		if ( $Message -cin @('System error.', 'This folder is already listed.',
			'Open Folder access to review the current verification status.',
			'The saved memory limit is invalid. Choose Default or a listed size.') ) {
			$entry.summary = $Message
		}
		$frames = [Collections.Generic.List[object]]::new()

		if ( $Failure ) {
			$at = $Failure.InvocationInfo

			if ( $at ) {
				$frame = Get-AgentsDiagnosticFrame $at.ScriptName $at.ScriptLineNumber $null

				if ( $frame ) {
					$frames.Add($frame)
				}
			}

			foreach ( $line in ([string]$Failure.ScriptStackTrace -split '\r?\n') ) {
				if ( $frames.Count -ge 5 ) { break }

				if ( $line -match '^at ([^,]+), (.+\.ps1): line ([0-9]+)$' ) {
					$frame = Get-AgentsDiagnosticFrame $Matches[2] $Matches[3] $Matches[1]

					if ( $frame ) {
						$frames.Add($frame)
					}
				}
			}
		}

		if ( -not $lifecycle ) {
			foreach ( $caller in (Get-PSCallStack) ) {
				if ( $frames.Count -ge 8 ) { break }

				$frame = Get-AgentsDiagnosticFrame $caller.ScriptName $caller.ScriptLineNumber $caller.FunctionName

				if ( $frame -and $frame.file -ne 'AgentsWSL.Diagnostics.ps1' -and $caller.FunctionName -ne 'Show-UiError' ) {
					$frames.Add($frame)
				}
			}
		}
		$entry.frames = $frames.ToArray()
		$bytes        = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $entry -Depth 4 -Compress) + [Environment]::NewLine)
		[void][IO.Directory]::CreateDirectory($Directory)
		$lock = [IO.File]::Open((Join-Path $Directory 'diagnostics.lock'), 'OpenOrCreate', 'Write', 'None')
		$path = Join-Path $Directory 'diagnostics.jsonl'

		if ( [IO.File]::Exists($path) -and ([IO.FileInfo]::new($path).Length + $bytes.Length -gt 256KB) ) {
			$previous = Join-Path $Directory 'diagnostics.1.jsonl'

			if ( [IO.File]::Exists($previous) ) {
				[IO.File]::Replace($path, $previous, [NullString]::Value)
			} else {
				[IO.File]::Move($path, $previous)
			}
		}
		$stream = [IO.File]::Open($path, 'Append', 'Write', 'Read')

		try {
			$stream.Write($bytes, 0, $bytes.Length)
		} finally {
			$stream.Dispose()
		}

		return $id
	} catch {
		return
	} finally {
		if ( $lock ) {
			$lock.Dispose()
		}
	}
}

# Only the tray owner enters and leaves this scope, while holding the session
# mutex. A forced process exit can skip every exception handler and finally.
function Start-AgentsUiSession {
	param([switch] $Startup)

	$marker = $null

	try {
		$process = [Diagnostics.Process]::GetCurrentProcess()
		try {
			$path = Join-Path $script:LogDir ('ui-{0}.running' -f $process.SessionId)
		} finally {
			$process.Dispose()
		}
		[void][IO.Directory]::CreateDirectory($script:LogDir)

		if ( [IO.File]::Exists($path) ) {
			[void](Write-AgentsDiagnostic -Operation 'Previous session interrupted')
			[IO.File]::Delete($path)
		}
		[IO.File]::Open($path, 'CreateNew', 'Write', 'None').Dispose()
		$marker = $path
	} catch { }

	$operation = if ( $Startup ) { 'Tray started' } else { 'Window started' }
	[void](Write-AgentsDiagnostic -Operation $operation)
	return $marker
}

function Stop-AgentsUiSession ([string] $Marker, [string] $Reason) {

	if ( $Reason ) {
		[void](Write-AgentsDiagnostic -Operation $Reason)
	}

	if ( $Marker ) {
		try { [IO.File]::Delete($Marker) } catch { }
	}
}

function Format-AgentsDiagnosticMessage ([string]$Message, [string]$Reference) {

	if ( -not $Reference ) {
		return $Message
	}

	return ($Message + [Environment]::NewLine + [Environment]::NewLine +
		'Error reference ' + $Reference + [Environment]::NewLine + '%LOCALAPPDATA%\AgentsWSL\diagnostics.jsonl')
}
