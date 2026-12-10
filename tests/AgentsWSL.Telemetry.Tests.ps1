# No live WSL or settings. Drive the real nonblocking reader with fixture pipes.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Telemetry.ps1')

if ( -not ('AgentsWSL.TelemetryReader' -as [type]) ) {
	Add-Type -Path (Join-Path $PSScriptRoot '..\windows\AgentsWSL.TelemetryReader.cs')
}

function Assert-Telemetry ($Value, $Message) { if ( -not $Value ) { throw $Message } }
$script:testNow     = 50.0
$script:activeNames = "elsewhere`r`n"
$script:listCount   = $script:guestCount = 0
$script:testOwner   = '{25cce861-5d1a-47bc-bf56-5e2c435d4a84}'

function Get-AgentsTelemetrySeconds { return $script:testNow }

function Get-AgentsOwner ($Config) { return @{ Id = $script:testOwner } }

function New-TestTelemetryTask { return [Threading.Tasks.TaskCompletionSource[string]]::new() }

function New-AgentsTelemetryJob ([string]$RegistrationId) {

	$process = [pscustomobject]@{ HasExited = $false; ExitCode = 0; Disposed = $false }
	$process | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
	$process | Add-Member ScriptMethod Kill { $this.HasExited = $true }
	$job = @{ Process = $process; Input = [IO.StringWriter]::new(); LastSeen = $script:testNow; PreviousTime = $null }

	if ( $RegistrationId ) {
		Assert-Telemetry ($RegistrationId -ceq $script:testOwner) 'The sampler used an unverified registration.'
		$script:guestCount++
		$job.Phase        = 'Stream'
		$script:testLines = [Collections.Generic.Queue[object]]::new()
		$job.Reader       = [pscustomobject]@{ Closed = $false }
		$job.Reader | Add-Member ScriptMethod Drain {
			$batch = $script:testLines.ToArray()
			$script:testLines.Clear()

			return ,$batch
		}
	} else {
		$script:listCount++
		$job.Phase         = 'List'
		$process.HasExited = $true
		$pending           = New-TestTelemetryTask
		$pending.SetResult($script:activeNames)
		$job.Pending = $pending.Task
	}

	return $job
}

function Send-TestTelemetryLine ([string]$Text) {

	$script:testLines.Enqueue(@{ Text = $Text; Received = $script:testNow })

	return Update-AgentsTelemetry $true @{}
}

function New-TestLine ([double]$Seconds) {
	return (@{ Time = $Seconds; CpuPercent = 4.5; MemoryUsedPercent = 58.6; MemoryUsedBytes = 6000000000;
		MemoryTotalBytes = 10240000000; PsiSomePercent = 1.5; PsiFullPercent = $null; DiskRead = 0;
		DiskWrite        = 30; NetRx = $null; NetTx = 600 } | ConvertTo-Json -Compress)
}

try {
	& {
		. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Status.ps1')
		$script:form      = @{ Visible = $false; WindowState = 'Normal' }
		$script:statusRow = [pscustomobject]@{ Caption = '' }
		$script:statusRow | Add-Member ScriptMethod SetVm { param($Text, $Detail, $Kind) $this.Caption = $Text }
		$script:wslShutdownJob = $script:workspacePowerJob = $script:mountProcess = $script:protectionProcess = $null
		Update-UiVmStatus
		Assert-Telemetry ($script:listCount -eq 0) 'A hidden status row queried WSL.'
		$script:form.Visible = $true
		foreach ( $phase in @{ Start = 'Booting VM'; Restart = 'Restarting VM'; Stop = 'Stopping VM' }.GetEnumerator() ) {
			$script:workspacePowerJob = @{ Action = $phase.Key }
			Update-UiVmStatus
			Assert-Telemetry ($script:statusRow.Caption -ceq $phase.Value -and $script:listCount -eq 0) 'A pending power action must take precedence over polling.'
		}
		$script:workspacePowerJob = $null
		Update-UiVmStatus
		Update-UiVmStatus
		Assert-Telemetry ($script:statusRow.Caption -ceq 'VM offline' -and $script:listCount -eq 1 -and $script:guestCount -eq 0) 'Offline status must use one host-only list.'
		$script:protectionProcess = @{ Received = $false; Process = @{ HasExited = $false }; Clock = @{ Elapsed = [TimeSpan]::Zero }; LastSeen = 0 }
		Update-UiVmStatus
		Assert-Telemetry ($script:statusRow.Caption -ceq 'Booting VM') 'A cold-start request was shown as a folder check.'
		$script:activeNames = "elsewhere`nagents`n"
		$script:testNow += 16
		Update-UiVmStatus
		Assert-Telemetry ($script:statusRow.Caption -ceq 'VM online') 'The VM stayed booting after a newer running inventory while the first heartbeat was pending.'
		$script:protectionProcess.Received = $true
		Update-UiVmStatus
		Assert-Telemetry ($script:statusRow.Caption -ceq 'VM online' -and $script:listCount -eq 2) 'A live guest heartbeat triggered an unnecessary inventory.'

		foreach ( $stage in 'Restarting', 'Booting' ) {
			$script:mountPhase = $stage
			Update-UiVmStatus
			Assert-Telemetry ($script:statusRow.Caption -ceq "$stage VM") 'Stale online evidence hid the current worker phase.'
		}
		$script:protectionProcess = $null
		$script:mountPhase        = 'Checking'
		$script:telemetryState    = 'Stopped'
		$script:telemetryListedAt = $script:testNow - 1
		$script:telemetryRetryAt  = $script:testNow + 4
		Register-UiWorkerResponse ([datetime]::UtcNow)
		Update-UiVmStatus
		Assert-Telemetry ($script:statusRow.Caption -ceq 'VM online' -and $script:listCount -eq 2) 'A pre-restart stopped inventory superseded the guest response that started verification.'
		$script:mountPhase     = ''
		$script:telemetryState = 'Idle'
		$script:activeNames    = "elsewhere`n"
		$script:testNow += 16
		Update-UiVmStatus
		Assert-Telemetry ($script:statusRow.Caption -ceq 'VM offline') 'An external stop left a stale online indicator.'
		$script:testNow += 16

		function New-AgentsTelemetryJob { throw 'Fixture inventory failure' }
		Update-UiVmStatus
		Assert-Telemetry ($script:statusRow.Caption -ceq 'VM status unknown' -and $script:guestCount -eq 0) 'An inventory error was displayed as a confirmed VM state.'
	}
	$script:listCount        = 0
	$script:telemetryRetryAt = 0
	$frame                   = Update-AgentsTelemetry $false @{}
	Assert-Telemetry ($frame.State -ceq 'Idle' -and -not $script:listCount) 'Hidden view queried WSL.'
	$frame = Update-AgentsTelemetry $true @{}
	Assert-Telemetry ($frame.State -ceq 'Stopped' -and -not $script:guestCount) 'A stopped distro was probed.'
	[void](Update-AgentsTelemetry $true @{})
	Assert-Telemetry ($script:listCount -eq 1) 'Stopped distro discovery was not throttled.'
	$script:testNow += 5.1
	$script:activeNames = "other`n" + ('agents'.ToCharArray() -join ([char]0)) + "`r`n"
	$frame              = Update-AgentsTelemetry $true @{}
	Assert-Telemetry ($frame.State -ceq 'Starting' -and $script:guestCount -eq 1) 'A running scoped distro did not start monitoring.'

	for ( $i = 0; $i -lt 80; $i++ ) {
		$script:testNow += 1.0
		$frame = Send-TestTelemetryLine (New-TestLine ($i + 123.25))
	}
	$last = $frame.Samples[-1]
	Assert-Telemetry ($frame.State -ceq 'Running' -and $frame.Samples.Count -eq 61 -and $last.Time -eq $script:testNow -and
		$last.CpuPercent -eq 4.5 -and $last.MemoryUsedBytes -eq 6000000000 -and $null -eq $last.PsiFullPercent -and $null -eq $last.NetRx -and $last.DiskRead -eq 0) 'History, timestamp mapping, numeric decoding or missing counters failed.'
	$process = $script:telemetryJob.Process
	$frame   = Update-AgentsTelemetry $false @{}
	Assert-Telemetry ($frame.State -ceq 'Idle' -and $frame.Samples.Count -gt 1 -and $null -eq $frame.Samples[-1].MemoryUsedPercent -and $process.Disposed -and $process.HasExited) 'Hiding kept a sampler or dropped the history gap.'
	[void](Update-AgentsTelemetry $true @{})
	$script:testNow += 0.3
	$frame = Send-TestTelemetryLine (New-TestLine 42.5)
	Assert-Telemetry ($frame.State -ceq 'Running' -and $null -eq $frame.Samples[-2].CpuPercent -and $null -ne $frame.Samples[-3].CpuPercent) 'Resuming connected the plotted lines across a hidden interval.'
	Stop-AgentsTelemetry -KeepHistory
	$script:testNow += 61
	[void](Update-AgentsTelemetry $true @{})
	Assert-Telemetry (-not $script:telemetrySamples.Count) 'History older than the window survived a long pause.'
	$frame = Send-TestTelemetryLine '{"CpuPercent":999}'
	Assert-Telemetry ($frame.State -ceq 'Unavailable' -and -not $frame.Samples.Count -and -not $script:telemetryJob) 'Malformed data was plotted.'
	$script:testNow += 5.1
	[void](Update-AgentsTelemetry $true @{})
	$frame = Send-TestTelemetryLine (New-TestLine 3.25)
	Assert-Telemetry ($frame.State -ceq 'Running' -and $frame.Samples.Count -eq 1) 'Failed sampler did not recover.'
	$first = $script:testNow

	foreach ( $i in 1..4 ) {
		$script:testLines.Enqueue(@{ Text = (New-TestLine (3.25 + $i)); Received = ($first + $i*1.1) })
	}
	$script:testNow += 5.2
	$frame = Update-AgentsTelemetry $true @{}
	Assert-Telemetry ($frame.Samples.Count -eq 5 -and $frame.Samples[-1].Time -eq $first+4.4 -and
		$frame.Samples[1].Time -eq $first+1.1 -and $frame.Samples[-1].Time -lt $frame.Now) 'Slow UI polling discarded queued samples or stamped them all with paint time.'
	$script:testNow += 7
	$frame = Update-AgentsTelemetry $true @{}
	Assert-Telemetry ($frame.State -ceq 'Unavailable' -and -not $frame.Samples.Count) 'A stalled stream continued to show live data.'
	# Real Windows pipe: pause consumption until the child finished writing.
	# Received timestamps must precede the pause, and memory use must be bounded.
	$start                        = [Diagnostics.ProcessStartInfo]::new()
	$start.FileName               = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
	$program                      = 'foreach ($i in 0..79) { [Console]::WriteLine($i) }; [Threading.Thread]::Sleep(250); [Console]::WriteLine(80)'
	$start.Arguments              = '-NoLogo -NoProfile -NonInteractive -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($program))
	$start.UseShellExecute        = $false
	$start.RedirectStandardOutput = $true
	$start.CreateNoWindow         = $true
	$fixture                      = [Diagnostics.Process]::Start($start)

	try {
		$reader = [AgentsWSL.TelemetryReader]::new($fixture)
		Assert-Telemetry ($fixture.WaitForExit(8000)) 'Pipe fixture did not finish.'
		$watch = [Diagnostics.Stopwatch]::StartNew()

		while ( -not $reader.Closed -and $watch.Elapsed.TotalSeconds -lt 3 ) {
			Start-Sleep -Milliseconds 10
		}
		Start-Sleep -Milliseconds 150
		$batch  = $reader.Drain()
		$polled = [Diagnostics.Stopwatch]::GetTimestamp() / [double][Diagnostics.Stopwatch]::Frequency
		Assert-Telemetry ($reader.Closed -and $batch.Count -eq 61 -and $batch[0].Text -ceq '20' -and $batch[-1].Text -ceq '80' -and
			$batch[-1].Received - $batch[0].Received -gt 0.1 -and $polled - $batch[-1].Received -gt 0.1 -and
			-not $reader.Drain().Count) 'The background reader lost recent lines, exceeded its limit or assigned paint time to buffered output.'
	} finally {
		if ( -not $fixture.HasExited ) {
			$fixture.Kill()
		}
		$fixture.Dispose()
	}
	'PASS  Stopped distro, ownership, continuous timestamped pipe reading, slow UI polling, bounded history, hide, timeout and retry.'
} finally {
	Stop-AgentsTelemetry
}
