# Isolated WSL process / pipe fixtures. These tests never start a distro.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Readiness.ps1')

function Assert-ReadyCase ([bool]$Pass, [string]$Message) { if ( -not $Pass ) { throw $Message } }
$script:verified   = $false
$script:startCount = 0
$script:failStart  = $false
$script:config     = @{ HiddenGlobs = @() }

function Test-UiCanLaunch { return $script:verified }

function New-AgentsProtectionProcess {

	$script:startCount++

	if ( $script:failStart ) {
		throw 'Fixture failed to start'
	}
	$process = [pscustomobject]@{ HasExited = $false; Killed = $false; Disposed = $false; ExitsOnEof = $true }
	$process | Add-Member ScriptMethod WaitForExit { param($Milliseconds) $this.HasExited = $this.ExitsOnEof; return $this.HasExited }
	$process | Add-Member ScriptMethod Kill { $this.Killed = $true; $this.HasExited = $true }
	$process | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
	$inputPipe = [pscustomobject]@{ Closed = $false }
	$inputPipe | Add-Member ScriptMethod Close { $this.Closed = $true }
	$reader = [pscustomobject]@{ Pending = [Threading.Tasks.TaskCompletionSource[string]]::new() }
	$reader | Add-Member ScriptMethod ReadLineAsync { return $this.Pending.Task }

	return @{ Process = $process; Input = $inputPipe; Output = $reader; Line = $reader.Pending.Task
		Clock = @{ Elapsed = [TimeSpan]::Zero }; LastSeen = 0.0; WaitingSince = 0.0; Received = $false }
}

function Send-TestLine ($Line) {

	$reader         = $script:protectionProcess.Output
	$pending        = $reader.Pending
	$reader.Pending = [Threading.Tasks.TaskCompletionSource[string]]::new()
	$pending.SetResult($Line)
	Update-UiProtectionMonitor
}

try {
	Begin-UiProtectionMonitor
	Assert-ReadyCase ($script:startCount -eq 0) 'An unverified grant started the distro.'
	$script:verified = $true
	Begin-UiProtectionMonitor
	Begin-UiProtectionMonitor
	Assert-ReadyCase ($script:startCount -eq 1 -and $script:protectionState -eq 'Checking' -and -not (Test-UiProtectionReady)) 'Pending first heartbeat enabled launch or created a duplicate monitor.'
	Assert-ReadyCase (-not $script:protectionMessage) 'The monitor announced a folder check before receiving a guest response.'
	Send-TestLine '{"state":"Checking","elapsed":181,"reason":"scanning"}'
	Assert-ReadyCase ($script:protectionMessage -match 'Checking folder access.*00:03:01' -and $script:protectionElapsedSeconds -eq 181) 'Ordinary access checks must show their elapsed time.'
	$script:config.HiddenGlobs = @('*.private')
	Send-TestLine '{"state":"Checking","elapsed":182,"reason":"scanning"}'
	Assert-ReadyCase ($script:protectionMessage -match 'Applying filename exclusions.*00:03:02' -and -not (Test-UiProtectionReady)) 'The scan must be identified and launches must wait for the boot marker.'
	Send-TestLine '{"state":"Checking","elapsed":188,"reason":"scanning","progress":{"mount":"/work/sample","items":3074,"waiting":["/work/sample"]}}'
	Assert-ReadyCase ($script:bootScan.items -eq 3074 -and -not (Test-UiProtectionReady)) 'A progress report cannot replace a trusted receipt.'
	$script:permissionSyncStamp = 'before boot'
	Send-TestLine '{"state":"Ready","elapsed":0,"reason":"ready","pending":["/work/archive"],"progress":{"mount":"/work/archive","items":808,"waiting":["/work/archive"]}}'
	Assert-ReadyCase ($null -eq $script:permissionSyncStamp) 'First guest readiness did not rearm the permissions refresh.'
	Assert-ReadyCase ((Test-UiProtectionReady) -and $script:protectionMessage -like '*archive*808*') 'Verified shares become available while a different one scans.'
	$script:permissionSyncStamp = 'current'
	Send-TestLine '{"state":"Ready","elapsed":0,"reason":"ready","pending":["/work/example-2"]}'
	Assert-ReadyCase ($script:permissionSyncStamp -ceq 'current') 'A normal heartbeat forced a complete refresh.'
	Assert-ReadyCase (-not $script:bootScan -and -not $script:protectionMessage) 'Old guests and completed checks clear temporary counts.'
	Assert-ReadyCase ((Test-UiProtectionReady) -and $script:pendingFolderMounts.Count -eq 1 -and $script:pendingFolderMounts[0] -ceq '/work/example-2') 'A missing share blocked launch or lost its waiting status.'
	Send-TestLine '{"state":"Ready","elapsed":0,"reason":"ready","pending":[]}'
	Assert-ReadyCase ((Test-UiProtectionReady) -and $script:pendingFolderMounts.Count -eq 0) 'A mounted share kept its waiting status.'
	Send-TestLine '{"state":"Checking","elapsed":0,"reason":"starting"}'
	Assert-ReadyCase (-not (Test-UiProtectionReady)) 'Loss of the boot marker left the old ready signal in place.'
	Send-TestLine '{"state":"Ready","elapsed":0,"reason":"ready"}'
	Assert-ReadyCase ($null -eq $script:permissionSyncStamp) 'The replacement boot marker left the old permissions cached.'
	$job                   = $script:protectionProcess
	$job.Process.HasExited = $true
	Assert-ReadyCase (-not (Test-UiProtectionReady)) 'An exited WSL client retained a ready result.'
	Assert-ReadyCase ($script:protectionState -eq 'Failed' -and $job.Input.Closed -and $job.Process.Disposed) 'Process exit left monitoring resources behind.'
	Begin-UiProtectionMonitor
	Assert-ReadyCase ($script:startCount -eq 1) 'A failed monitor automatically restarted without a retry.'
	$script:failStart = $true
	Begin-UiProtectionMonitor -Retry
	Assert-ReadyCase ($script:protectionState -eq 'Failed' -and $script:protectionMessage -match 'Could not start') 'Startup failure was not reported.'
	$script:failStart = $false
	Begin-UiProtectionMonitor -Retry
	$job                    = $script:protectionProcess
	$job.Clock.Elapsed      = [TimeSpan]::FromSeconds(46)
	$job.Process.ExitsOnEof = $false
	Update-UiProtectionMonitor
	Assert-ReadyCase ($script:protectionState -eq 'Failed' -and $job.Process.Killed -and $job.Process.Disposed -and $job.Input.Closed) 'Silent startup did not close the client and pipes.'
	Begin-UiProtectionMonitor -Retry
	Send-TestLine '{"state":"Ready","elapsed":0,"reason":"ready"}'
	$script:protectionProcess.Clock.Elapsed = [TimeSpan]::FromSeconds(21)
	Assert-ReadyCase (-not (Test-UiProtectionReady)) 'A stalled WSL client retained a ready heartbeat.'
	Begin-UiProtectionMonitor -Retry
	$script:protectionProcess.Clock.Elapsed = [TimeSpan]::FromSeconds(14401)
	Send-TestLine '{"state":"Checking","elapsed":3,"reason":"scanning"}'
	Assert-ReadyCase ($script:protectionState -eq 'Failed' -and $script:protectionMessage -match 'four hours') 'A fresh heartbeat extended the four-hour wait.'
	Begin-UiProtectionMonitor -Retry
	Send-TestLine '{"state":"Failed","elapsed":65,"reason":"failed-service"}'
	Assert-ReadyCase ($script:protectionState -eq 'Failed' -and $script:protectionMessage -match 'service failed' -and $script:protectionElapsedSeconds -eq 65) 'A failed protected-file service was accepted.'
	Begin-UiProtectionMonitor -Retry
	Send-TestLine '{"state":"Ready","elapsed":"0","reason":"ready"}'
	Assert-ReadyCase ($script:protectionState -eq 'Failed') 'An incomplete protocol message enabled launch.'
	Begin-UiProtectionMonitor -Retry
	$job = $script:protectionProcess
	Stop-UiProtectionMonitor
	Assert-ReadyCase ($script:protectionState -eq 'Idle' -and $job.Input.Closed -and -not $job.Process.Killed -and $job.Process.Disposed) 'Graceful stop failed to release the child.'
} finally {
	Stop-UiProtectionMonitor
}

$python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1

if ( $python -and $python.Source -notlike '*\Microsoft\WindowsApps\python.exe' ) {
	# Exercise the exact guest code with fixture metadata, systemd clocks, and an EOF pipe.
	$program = $script:protectionProgram.Replace("if __name__ == '__main__':", "if False:")
	$cases   = @'
from contextlib import redirect_stdout
from io import StringIO
from types import SimpleNamespace
from unittest.mock import patch
directory = SimpleNamespace(st_mode=0o40755, st_uid=0)
marker = SimpleNamespace(st_mode=0o100600, st_uid=0, st_size=65)
for mode, uid, writable, expected in [(0o100600,0,False,'ready'), (0o120777,0,False,'invalid'),
                                      (0o100666,0,False,'invalid'), (0o100600,1000,False,'invalid'),
                                      (0o100600,0,True,'invalid')]:
    marker.st_mode, marker.st_uid = mode, uid
    with patch.object(os, 'lstat', side_effect=[directory,marker]), patch.object(os, 'access', return_value=writable):
        assert marker_status() == expected
with patch.object(os, 'lstat', side_effect=[directory,FileNotFoundError()]):
    assert marker_status() == 'missing'
with patch.object(os, 'lstat', return_value=SimpleNamespace(st_mode=0o40777,st_uid=0)):
    assert marker_status() == 'invalid'
active = dict(ActiveState='activating', Result='success', ExecMainStartTimestampMonotonic='100000000')
assert scan_state(active, 300.5, 299) == ('Checking',200,'scanning')
assert scan_state(active, 14600, 14599) == ('Failed',14500,'timeout')
assert scan_state({'ActiveState':'failed'}, 4, 1)[2] == 'failed-service'
assert scan_state({'LoadState':'not-found'}, 4, 1)[2] == 'missing-service'
assert scan_state({'ActiveState':'inactive'}, 35, 1)[2] == 'inactive-service'
assert scan_state({}, 35, 1)[2] == 'unavailable'
assert scan_state({}, 2, 1)[2] == 'starting'
with patch('builtins.open', side_effect=FileNotFoundError()):
    assert pending_mounts() == []
from unittest.mock import mock_open
pending = mock_open(read_data='/work/sample-2\n')
with patch('builtins.open', pending), patch.object(os, 'fstat', return_value=SimpleNamespace(st_mode=0o100644, st_uid=0)):
    assert pending_mounts() == ['/work/sample-2']
capture = StringIO()
with patch.dict(sys.modules, {'pwd': SimpleNamespace(getpwuid=lambda uid: SimpleNamespace(pw_name='agent'))}), \
     patch.object(os,'geteuid',return_value=1000,create=True), patch('__main__.marker_status',return_value='ready'), \
     patch('__main__.pending_mounts',return_value=['/work/sample-2']), \
     patch.object(select,'select',return_value=([0],[],[])), patch.object(os,'read',return_value=b'') as read, redirect_stdout(capture):
    run()
    notice = json.loads(capture.getvalue())
    assert read.call_count == 1 and notice['state'] == 'Ready' and notice['pending'] == ['/work/sample-2']
print('PASS  Linux monitor marker metadata, systemd status, elapsed time and EOF.')
with patch.dict(sys.modules, {'pwd': SimpleNamespace(getpwuid=lambda uid: SimpleNamespace(pw_name='agent'))}), \
     patch.object(os, 'geteuid', return_value=1000, create=True), patch('__main__.marker_status', return_value='ready'), \
     patch('__main__.pending_mounts', return_value=[]), patch('__main__.hint') as send, \
     patch.object(select, 'select', return_value=([0],[],[])), \
     patch.object(os, 'read', side_effect=[b'back',b'ground\r\nprefer /work/a|/work/b\r\ncancel\r\n']), redirect_stdout(StringIO()):
    run()
    assert [entry.args[0] for entry in send.call_args_list] == [b'background', b'prefer /work/a\n/work/b', b'cancel']
'@
	($program + [char]10 + $cases) | & $python.Source -I -B -

	if ( $LASTEXITCODE -ne 0 ) {
		throw 'Linux monitor fixture tests failed.'
	}
} else {
	Write-Output 'SKIP  Guest monitor fixtures require Python 3.'
}
Write-Output 'PASS  Boot protection readiness, loss of the marker, retry, timeout and monitor disposal.'
