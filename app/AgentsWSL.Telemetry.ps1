# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# The UI calls Update-AgentsTelemetry from its timer. WSL output is polled
# asynchronously. The last minute is kept in memory across short tab switches.
$script:telemetryJob      = $null
$script:telemetrySamples  = [Collections.Generic.Queue[object]]::new()
$script:telemetryState    = 'Idle'
$script:telemetryMessage  = ''
$script:telemetryRetryAt  = 0.0
$script:telemetryListedAt = [double]::NegativeInfinity
$script:telemetryOwner    = $null
$script:telemetryMetrics  = @('CpuPercent', 'MemoryUsedPercent', 'MemoryUsedBytes', 'MemoryTotalBytes',
	'PsiSomePercent', 'PsiFullPercent', 'DiskRead', 'DiskWrite', 'NetRx', 'NetTx')

function Get-AgentsTelemetrySeconds {
	return [Diagnostics.Stopwatch]::GetTimestamp() / [double][Diagnostics.Stopwatch]::Frequency
}

function New-AgentsTelemetryJob ([string]$RegistrationId) {

	$start                        = New-AgentsProcessStartInfo
	$start.RedirectStandardInput  = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
	$start.StandardOutputEncoding = $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)

	if ( $RegistrationId ) {
		$id              = ([guid]$RegistrationId).ToString('B')
		$source          = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\resource-telemetry.py')))
		$start.Arguments = "--distribution-id $id -u agent --cd / --exec /usr/bin/python3 -I -B -u -c ""import base64;exec(base64.b64decode('$source'))"""
	} else {
		$start.EnvironmentVariables['WSL_UTF8'] = '1'
		$start.Arguments = '--list --running --quiet'
	}
	$process = [Diagnostics.Process]::Start($start)

	try {
		$job = @{ Process = $process; Input = $process.StandardInput
			Errors = $process.StandardError.ReadToEndAsync(); LastSeen = (Get-AgentsTelemetrySeconds); PreviousTime = $null }

		if ( $RegistrationId ) {
			$job.Phase  = 'Stream'
			$job.Reader = [AgentsWSL.TelemetryReader]::new($process)
		} else {
			$job.Phase = 'List'
			$job.Input.Close()
			$job.Pending = $process.StandardOutput.ReadToEndAsync()
		}

		return $job
	} catch {
		try {
			if ( -not $process.HasExited ) {
				$process.Kill()
			}
		} finally {
			$process.Dispose()
		}
		throw
	}
}

function Close-AgentsWslReader ($Job) {
	if ( $job ) {
		try {
			try {
				$job.Input.Close()
			} catch [IO.IOException] { }

			if ( -not $job.Process.HasExited ) {
				$job.Process.Kill()
			}
		} catch [InvalidOperationException] { } finally {
			$job.Process.Dispose()
		}
	}
}

function Close-AgentsTelemetryJob {

	Close-AgentsWslReader $script:telemetryJob
	$script:telemetryJob = $null
}

# Call only after both the asynchronous read and the list process have finished.
function Test-AgentsRunningInventory ($Job) {

	if ( $Job.Process.ExitCode -ne 0 ) {
		throw 'WSL inventory unavailable.'
	}
	# Older WSL versions ignore WSL_UTF8 and emit UTF-16LE.
	$names = (($Job.Pending.GetAwaiter().GetResult() -replace '[\x00\uFEFF\uFFFD]', '') -split '\r?\n')

	return ($names -contains 'agents')
}

function Remove-OldTelemetrySamples ([double]$Now) {
	while ( $script:telemetrySamples.Count -and ($script:telemetrySamples.Count -gt 61 -or
			$script:telemetrySamples.Peek().Time -lt $Now - 60) ) {
		[void]$script:telemetrySamples.Dequeue()
	}
}

function Stop-AgentsTelemetry ([switch]$KeepHistory) {

	Close-AgentsTelemetryJob

	if ( $KeepHistory -and $script:telemetrySamples.Count ) {
		$now = Get-AgentsTelemetrySeconds

		if ( $script:telemetryState -eq 'Running' ) {
			# Missing samples explicitly break all lines, even for a short
			# tab switch. A new monitor always takes fresh rate baselines.
			$gap = @{ Time = $now }

			foreach ( $name in $script:telemetryMetrics ) {
				$gap[$name] = $null
			}
			$script:telemetrySamples.Enqueue([pscustomobject]$gap)
		}
		Remove-OldTelemetrySamples $now
	} elseif ( -not $KeepHistory ) {
		$script:telemetrySamples.Clear()
		$script:telemetryOwner = $null
	}
	$script:telemetryState   = 'Idle'
	$script:telemetryMessage = ''
	$script:telemetryRetryAt = 0.0
}

function Add-AgentsTelemetryLine ($Job, [string]$Line, [double]$Received) {

	if ( -not $Line -or $Line.Length -gt 2048 ) {
		throw 'Invalid sample.'
	}
	$record = $Line | ConvertFrom-Json -ErrorAction Stop

	foreach ( $name in (@('Time') + $script:telemetryMetrics) ) {
		$field = $record.PSObject.Properties[$name]

		if ( -not $field ) {
			throw 'Incomplete sample.'
		}
		$value = $field.Value

		if ( $null -eq $value -and $name -ne 'Time' ) { continue }

		if ( ($value -isnot [decimal] -and $value -isnot [double] -and $value -isnot [int] -and $value -isnot [long]) -or
			[double]::IsInfinity($value) -or [double]::IsNaN($value) -or $value -lt 0 -or
			($name -like '*Percent' -and $value -gt 100) ) {
			throw 'Invalid counter.'
		}
	}
	$time = [double]$record.Time

	if ( $null -ne $Job.PreviousTime -and $time -le $Job.PreviousTime ) {
		throw 'Non-monotonic sample.'
	}
	$Job.PreviousTime = $time
	$record.Time      = $Received
	$script:telemetrySamples.Enqueue($record)
	Remove-OldTelemetrySamples $record.Time
}

function Update-AgentsTelemetry ([bool]$Active, $Config) {

	$now = Get-AgentsTelemetrySeconds
	Remove-OldTelemetrySamples $now

	if ( -not $Active ) {
		Stop-AgentsTelemetry -KeepHistory
	} else {
		try {
			if ( -not $script:telemetryJob -and $now -ge $script:telemetryRetryAt ) {
				# Listing active distributions does not boot a stopped guest.
				$script:telemetryJob = New-AgentsTelemetryJob

				if ( $script:telemetryState -eq 'Idle' ) {
					$script:telemetryState   = 'Starting'
					$script:telemetryMessage = 'Checking whether agents is running...'
				}
			}
			$job = $script:telemetryJob

			if ( $job -and $job.Phase -eq 'List' ) {
				if ( $job.Pending.IsCompleted -and $job.Process.HasExited ) {
					$running                  = Test-AgentsRunningInventory $job
					$script:telemetryListedAt = $now
					Close-AgentsTelemetryJob

					if ( $running ) {
						$owner = Get-AgentsOwner $Config

						if ( $owner.Id -ne $script:telemetryOwner ) {
							$script:telemetrySamples.Clear()
						}
						$script:telemetryOwner   = $owner.Id
						$script:telemetryJob     = New-AgentsTelemetryJob $owner.Id
						$script:telemetryState   = 'Starting'
						$script:telemetryMessage = 'Reading Linux counters...'
					} else {
						$script:telemetryState   = 'Stopped'
						$script:telemetryMessage = 'The agents distro is stopped.'
						$script:telemetrySamples.Clear()
						$script:telemetryOwner   = $null
						$script:telemetryRetryAt = $now + 5
					}
				} elseif ( $now - $job.LastSeen -gt 10 ) {
					throw 'WSL inventory timed out.'
				}
			} elseif ( $job ) {
				foreach ( $line in $job.Reader.Drain() ) {
					if ( $line.Received -lt $now - 60 ) { continue }

					Add-AgentsTelemetryLine $job $line.Text $line.Received
					$job.LastSeen            = $line.Received
					$script:telemetryState   = 'Running'
					$script:telemetryMessage = ''
				}
				$limit = if ( $null -eq $job.PreviousTime ) { 15 } else { 6 }

				if ( $job.Process.HasExited -or $job.Reader.Closed -or $now - $job.LastSeen -gt $limit ) {
					throw 'No current samples.'
				}
			}
		} catch {
			Write-Verbose ("Resource sampler: " + $_.Exception.Message + " at " + $_.InvocationInfo.ScriptLineNumber)
			Close-AgentsTelemetryJob
			$script:telemetrySamples.Clear()
			$script:telemetryOwner   = $null
			$script:telemetryState   = 'Unavailable'
			$script:telemetryMessage = 'Linux performance counters are unavailable. Retrying...'
			$script:telemetryRetryAt = $now + 5
		}
	}

	return [pscustomobject]@{ State = $script:telemetryState; Message = $script:telemetryMessage
		Now = (Get-AgentsTelemetrySeconds); Samples = $script:telemetrySamples.ToArray() }
}
