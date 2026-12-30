# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# One unprivileged WSL client observes the current boot while the UI needs launch readiness.
# The guest launcher still checks the marker itself immediately before executing the app.
$script:protectionState          = 'Idle'
$script:protectionMessage        = ''
$script:protectionElapsedSeconds = 0
$script:protectionProcess        = $null
$script:pendingFolderMounts      = @()
$script:permissionSyncStamp      = $null
$script:bootScan                 = $null
$script:protectionProgram        = @'
import json, os, select, socket, stat, subprocess, sys, time

MARKER = '/run/agentswsl-mask-ready'
PENDING = '/run/agentswsl-pending-folders'
PROGRESS = '/run/agentswsl-boot-progress'
CONTROL = '/run/agentswsl-boot-control'
DEFERRED = '/run/agentswsl-boot-deferred'
LIMIT = 4 * 60 * 60

def trusted(metadata):
    return metadata.st_uid == 0 and not metadata.st_mode & 0o022

def marker_status():
    parent = os.lstat('/run')
    if not stat.S_ISDIR(parent.st_mode) or not trusted(parent):
        return 'invalid'
    try:
        marker = os.lstat(MARKER)
    except FileNotFoundError:
        return 'missing'
    if not stat.S_ISREG(marker.st_mode) or not trusted(marker) or os.access(MARKER, os.W_OK):
        return 'invalid'
    return 'ready' if marker.st_size > 0 else 'missing'

def read_unit():
    properties = 'LoadState,ActiveState,SubState,Result,ExecMainStartTimestampMonotonic,ExecMainStatus'
    try:
        result = subprocess.run(['/usr/bin/systemctl', 'show', 'agentswsl-hide.service',
                                 '--property=' + properties], capture_output=True, text=True, timeout=4)
    except (OSError, subprocess.TimeoutExpired):
        return {}
    return dict(line.split('=', 1) for line in result.stdout.splitlines() if '=' in line)

def pending_mounts():
    # Older guest helpers only report readiness after every folder has mounted.
    try:
        with open(PENDING, encoding='ascii') as pending:
            metadata = os.fstat(pending.fileno())
            if not stat.S_ISREG(metadata.st_mode) or not trusted(metadata):
                raise OSError('Invalid pending folder list')
            return pending.read().splitlines()
    except FileNotFoundError:
        return []

def boot_progress():
    try:
        with open(PROGRESS, encoding='ascii') as progress:
            metadata = os.fstat(progress.fileno())
            if not stat.S_ISREG(metadata.st_mode) or not trusted(metadata):
                return None
            return json.load(progress)
    except (OSError, ValueError):
        return None

def hint(message):
    # Scheduling is optional. Older guests have no listener.
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sender:
            sender.setblocking(False)
            sender.sendto(message, CONTROL)
    except OSError:
        pass

def resume_deferred():
    try:
        marker = open(DEFERRED, 'rb')
    except FileNotFoundError:
        return None
    try:
        import fcntl
        fcntl.flock(marker, fcntl.LOCK_SH | fcntl.LOCK_NB)
        return marker
    except OSError:
        marker.close()
        return None

def scan_state(unit, now, since):
    elapsed = max(0, int(now - since))
    state = unit.get('ActiveState')
    if unit.get('LoadState') in ('not-found', 'masked', 'error'):
        return 'Failed', elapsed, 'missing-service'
    if state == 'failed' or unit.get('Result') not in (None, '', 'success'):
        return 'Failed', elapsed, 'failed-service'
    if state in ('activating', 'active', 'reloading'):
        start = unit.get('ExecMainStartTimestampMonotonic', '')
        if start.isdecimal() and 0 < int(start) <= now * 1_000_000:
            elapsed = max(elapsed, int(now - int(start) / 1_000_000))
        if elapsed >= LIMIT:
            return 'Failed', elapsed, 'timeout'
        return 'Checking', elapsed, 'scanning'
    if elapsed < 30:
        return 'Checking', elapsed, 'starting'
    return 'Failed', elapsed, 'inactive-service' if state else 'unavailable'

def report(state, elapsed, reason, pending=(), progress=None):
    print(json.dumps(dict(state=state, elapsed=elapsed, reason=reason, pending=pending, progress=progress)), flush=True)

def run():
    import pwd
    if os.geteuid() == 0 or pwd.getpwuid(os.geteuid()).pw_name != 'agent':
        report('Failed', 0, 'account')
        return
    since = time.monotonic()
    mode = preferred = buffer = b''
    resume = None
    while True:
        now = time.monotonic()
        pending = []
        progress = None
        try:
            progress = boot_progress()
            if progress:
                if mode:
                    hint(mode)
                if preferred:
                    hint(preferred)
            marker = marker_status()
            if marker == 'ready':
                pending = pending_mounts()
                if pending and not progress and os.path.exists(DEFERRED):
                    if resume is None:
                        resume = resume_deferred()
                    progress = dict(mount='', items=0, waiting=pending)
                elif resume is not None:
                    resume.close()
                    resume = None
                since = now
                state, elapsed, reason = 'Ready', 0, 'ready'
            elif marker == 'invalid':
                state, elapsed, reason = 'Failed', 0, 'invalid-marker'
            else:
                state, elapsed, reason = scan_state(read_unit(), now, since)
        except OSError:
            state, elapsed, reason = 'Failed', 0, 'unavailable'
        report(state, elapsed, reason, pending, progress)
        if state == 'Failed':
            return
        # A closed Windows input pipe releases the WSL client even when the GUI crashes.
        if select.select([sys.stdin.buffer], [], [], 3)[0]:
            data = os.read(0, 4096)
            if not data:
                return
            buffer += data
            while b'\n' in buffer:
                line, buffer = buffer.split(b'\n', 1)
                line = line.removeprefix(b'\xef\xbb\xbf').strip()
                if line in (b'background', b'active', b'cancel'):
                    mode = line
                    hint(mode)
                    if mode == b'cancel':
                        return
                elif line.startswith(b'prefer '):
                    preferred = line.replace(b'|', b'\n')
                    hint(preferred)

if __name__ == '__main__':
    run()
'@

function New-AgentsProtectionProcess {
	param([guid]$RegistrationId = [guid]::Empty)

	$start                        = New-AgentsProcessStartInfo
	$target = if ( $RegistrationId -eq [guid]::Empty ) { '-d agents' } else { '--distribution-id ' + $RegistrationId.ToString('B') }
	$start.Arguments              = $target + ' -u agent --cd /home/agent --exec /usr/bin/python3 -I -u -c "' + $script:protectionProgram.Replace("`r`n", "`n") + '"'
	$start.RedirectStandardOutput = $start.RedirectStandardError = $true
	$start.StandardOutputEncoding = $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
	$process                      = Start-AgentsPipeProcess $start

	try {
		return @{ Process = $process; Input = $process.StandardInput; Output = $process.StandardOutput
			Line  = $process.StandardOutput.ReadLineAsync(); Errors = $process.StandardError.ReadToEndAsync()
			Clock = [Diagnostics.Stopwatch]::StartNew(); LastSeen = 0.0; WaitingSince = 0.0; Received = $false }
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

function Stop-UiProtectionMonitor {

	$job                             = $script:protectionProcess
	$script:protectionProcess        = $null
	$script:bootScan                 = $null
	$script:protectionState          = 'Idle'
	$script:protectionMessage        = ''
	$script:protectionElapsedSeconds = 0

	if ( $job ) {
		try {
			# The guest watches stdin for EOF and exits. Bound cleanup if WSL is unresponsive.
			try {
				$job.Input.Close()
			} catch [IO.IOException] { }

			if ( -not $job.Process.HasExited -and -not $job.Process.WaitForExit(150) ) {
				$job.Process.Kill()
			}
		} catch [InvalidOperationException] { } finally {
			$job.Process.Dispose()
		}
	}
}

function Set-UiProtectionFailure ([string]$Message, [int]$Elapsed = 0) {

	Stop-UiProtectionMonitor
	$script:protectionState          = 'Failed'
	$script:protectionMessage        = $Message + ' Select Refresh on Home to try again.'
	$script:protectionElapsedSeconds = $Elapsed
}

function Begin-UiProtectionMonitor {
	param([switch]$Retry, [guid]$RegistrationId = [guid]::Empty, [switch]$AtSignIn)

	if ( $script:protectionProcess -or ($script:protectionState -eq 'Failed' -and -not $Retry) ) {
		return
	}

	if ( -not (Test-UiCanLaunch) ) { return }

	try {
		$script:protectionProcess        = New-AgentsProtectionProcess -RegistrationId $RegistrationId

		if ( -not $AtSignIn -and $script:protectionProcess.Input -is [IO.StreamWriter] ) {
			$script:protectionProcess.Input.WriteLine('active')
			$script:protectionProcess.Input.Flush()
		}

		if ( $script:config['ActiveWorkspace'] ) {
			try {
				$workspace = Get-AgentsActiveWorkspace $script:config
				$plan      = Get-AgentsWorkspacePlan $script:config $workspace
				$preferred = ($plan.folders.root | Select-Object -Unique) -join '|'
				if ( $preferred ) {
					$script:protectionProcess.Input.WriteLine('prefer ' + $preferred)
					$script:protectionProcess.Input.Flush()
				}
			} catch {
				# Workspace edits can invalidate this hint. The launch still validates the plan.
			}
		}
		$script:protectionState          = 'Checking'
		$script:protectionElapsedSeconds = 0
		$script:protectionMessage        = ''
	} catch {
		Set-UiProtectionFailure 'Could not start the WSL protection monitor.'
	}
}

function Update-UiProtectionMonitor {

	$job = $script:protectionProcess

	if ( -not $job ) { return }

	try {
		$now = $job.Clock.Elapsed.TotalSeconds

		# Drain complete records only. Normal heartbeats arrive every three seconds.
		while ( $job.Line.IsCompleted ) {
			$line = $job.Line.GetAwaiter().GetResult()

			if ( $null -eq $line ) {
				throw 'WSL stopped reporting folder access.'
			}
			$notice = ConvertFrom-Json -InputObject $line -ErrorAction Stop

			if ( $notice.elapsed -isnot [int] -and $notice.elapsed -isnot [long] ) {
				throw 'WSL returned an invalid scan duration.'
			}

			if ( $notice.elapsed -lt 0 -or $notice.elapsed -gt [int]::MaxValue ) {
				throw 'WSL returned an invalid scan duration.'
			}
			$elapsed = [int]$notice.elapsed
			$script:bootScan = if ( $notice.PSObject.Properties['progress'] ) { $notice.progress }

			switch -CaseSensitive ($notice.state) {
				'Ready' {
					if ( $notice.reason -cne 'ready' ) {
						throw 'Unexpected protected-file status.'
					}
					# A fresh monitor can see a new boot with the same saved policy.
					if ( $script:protectionState -cne 'Ready' ) { $script:permissionSyncStamp = $null }
					$script:protectionMessage = ''
					$script:pendingFolderMounts = @(
						if ( $notice.PSObject.Properties['pending'] ) { $notice.pending }
					)
					$job.WaitingSince         = $now
				}
				'Checking' {
					if ( $script:protectionState -eq 'Ready' ) {
						$job.WaitingSince = $now
					}
					$duration = [TimeSpan]::FromSeconds($elapsed).ToString('hh\:mm\:ss')

					if ( $notice.reason -ceq 'scanning' ) {
						$script:protectionMessage = if ( $script:config['HiddenGlobs'] ) {
							"Applying filename exclusions to shared folders ($duration elapsed)."
						} else {
							"Checking folder access in WSL ($duration elapsed)."
						}
					} elseif ( $notice.reason -ceq 'starting' ) {
						$script:protectionMessage = "Waiting for the WSL folder check ($duration elapsed)."
					} else {
						throw 'Unexpected protected-file status.'
					}
				}
				'Failed' {
					$reason = switch -CaseSensitive ($notice.reason) {
						'missing-service' { 'The WSL folder access service is missing or disabled.' }
						'failed-service' { 'The WSL folder access service failed. Check agentswsl-hide.service in the distro.' }
						'inactive-service' { 'The WSL folder access service is inactive and has no ready result.' }
						'invalid-marker' { 'WSL could not verify the folder access receipt.' }
						'timeout' { 'The folder access check exceeded four hours.' }
						'account' { 'The protection monitor did not run as the Linux agent.' }
						default { 'WSL could not report the folder access service status.' }
					}
					Set-UiProtectionFailure $reason $elapsed

					return
				}
				default {
				throw 'Unexpected protected-file status.'
			}
			}
			$script:protectionState          = $notice.state
			$script:protectionElapsedSeconds = $elapsed
			if ( $script:bootScan -and $script:bootScan.mount -and $notice.state -ne 'Failed' ) {
				$script:protectionMessage = 'Checking {0} - {1:N0} entries scanned' -f $script:bootScan.mount, $script:bootScan.items
			}
			$job.Received                    = $true
			$job.LastSeen                    = $now
			$job.Line                        = $job.Output.ReadLineAsync()
		}

		if ( $job.Process.HasExited ) {
			throw 'The WSL protection monitor exited.'
		}
		$silenceLimit = if ( $job.Received ) { 20 } else { 45 }

		if ( $now - $job.LastSeen -ge $silenceLimit ) {
			throw 'WSL stopped reporting folder access.'
		}

		if ( $script:protectionState -eq 'Checking' -and ($now - $job.WaitingSince -ge 14400 -or $script:protectionElapsedSeconds -ge 14400) ) {
			throw 'The folder access check exceeded four hours.'
		}
	} catch {
		Set-UiProtectionFailure $_.Exception.Message $script:protectionElapsedSeconds
	}
}

function Test-UiProtectionReady {

	Update-UiProtectionMonitor

	return ($script:protectionState -eq 'Ready' -and $null -ne $script:protectionProcess)
}
