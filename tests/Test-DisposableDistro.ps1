# Opt-in integration test. Imports a new WSL 2 distro; requires network and local NTFS storage.
[CmdletBinding(DefaultParameterSetName = 'Provision')]
param(
	[Parameter(Mandatory)][string] $FixtureParent,
	[Parameter(ParameterSetName = 'Collision')][switch] $CollisionOnly,
	[Parameter(ParameterSetName = 'LateDrive')][switch] $LateDrive,
	[Parameter(Mandatory, ParameterSetName = 'LegacyUpgrade')][string] $LegacyUpgradePackage,
	[string] $CachedRootfs
)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Portable.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Apply.ps1')
$id                    = [guid]::NewGuid().ToString('N')
$script:DistroName     = 'AgentsWSL-Test-' + $id
$script:LinuxUser      = 'agent'
$script:WorkPrefix     = '/work'
$parent                = (Get-Item -LiteralPath $FixtureParent -ErrorAction Stop).FullName
$fixture               = Join-Path $parent $script:DistroName
$vhd                   = Join-Path $fixture 'Distro'
$script:LogDir         = Join-Path $fixture 'State'

function Get-AgentsConfigPath { Join-Path $script:LogDir 'sandbox.psd1' }
function Get-AgentsWorkerMutexName { 'Local\' + $script:DistroName + '-Apply' }
$script:legacyFixtureId = $null

if ( (Get-AgentsRegistration) -or [IO.Directory]::Exists($fixture) ) {
	throw 'Fixture collision.'
}
# Importing the first distro on a machine changes its default. This check is for an existing WSL host.
$lxss = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'

if ( -not (Get-ItemPropertyValue -LiteralPath $lxss -Name DefaultDistribution -ErrorAction SilentlyContinue) ) {
	throw 'No existing default WSL distro. Use the clean-machine setup procedure in README.'
}
$security = New-Object Security.AccessControl.DirectorySecurity
$security.SetAccessRuleProtection($true, $false)
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User

foreach ( $principal in @($sid, [Security.Principal.SecurityIdentifier]::new('S-1-5-18')) ) {
	$security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($principal, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
}
[void][IO.Directory]::CreateDirectory($fixture, $security)

try {
	$cfg               = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '..\config\sandbox.psd1')
	$cfg.VhdxDirectory = $vhd
	$cfg.InboxWindows  = Join-Path $fixture 'Inbox'
	$cfg.BrowseStart   = $fixture
	$cfg.Folders       = @(foreach ( $mode in @('read-only', 'read-write') ) {
		$hostFolder = [IO.Directory]::CreateDirectory((Join-Path $fixture $mode))
		@{ Windows = $hostFolder.FullName; Mount = "/work/$mode"; Access = $mode }
	})
	Save-SandboxConfig $cfg (Get-AgentsConfigPath)

	if ( $CachedRootfs ) {
		$lock = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '..\config\AgentsWSL.Software.lock.psd1')
		$cached = Join-Path $script:LogDir ('ubuntu-noble-' + $lock.Rootfs.Sha256 + '.tar.gz')
		Copy-Item -LiteralPath $CachedRootfs -Destination $cached
	}

	if ( $LateDrive ) {
		. (Join-Path $PSScriptRoot 'Test-LateDrive.ps1')
		Invoke-TestLateDrive $cfg $fixture
		return
	}

	if ( $LegacyUpgradePackage ) {
		. (Join-Path $PSScriptRoot 'Test-LegacyUpgrade.ps1')
		Invoke-TestLegacyUpgrade $cfg $fixture $LegacyUpgradePackage
		return
	}

	if ( $CollisionOnly ) {
		# Give an unrelated Ubuntu image the exact name and base path this test manager expects.
		$image = Get-VerifiedAgentsRootfs -LogDir $script:LogDir
		[void][IO.Directory]::CreateDirectory($vhd)
		Invoke-AgentsDistributionImport $vhd $image | Out-Null
		$before = Get-AgentsRegistration
		Invoke-WslRoot 'set -eu; sha256sum /etc/passwd /etc/fstab > /root/unrelated-checksums; printf untouched > /root/unrelated-marker'

		try {
			Invoke-AgentsApply
			throw 'Unexpected successful adoption.'
		} catch {
			if ( $_.Exception.Message -notlike '*existing distribution needs explicit adoption*' ) {
				throw
			}
		}
		$refused = $false

		try {
			Register-ExistingAgentsDistro $cfg
		} catch {
			$refused = $true
		}

		if ( -not $refused -or [IO.File]::Exists((Get-AgentsOwnerPath)) ) {
			throw 'Unrelated distribution claimed.'
		}

		if ( (Get-AgentsRegistration).Id -ne $before.Id ) {
			throw 'Unrelated registration was replaced.'
		}
		Invoke-WslRoot 'set -eu; sha256sum -c /root/unrelated-checksums; test "$(cat /root/unrelated-marker)" = untouched; test ! -e /var/lib/agentswsl/owner'
		Write-Output 'PASS  Existing unrelated WSL registration and guest files survived setup and explicit adoption attempts.'

		return
	}

	Invoke-AgentsApply

	if ( -not (Test-AgentsLaunchPolicy $cfg) ) {
		throw 'First apply did not verify.'
	}
	Write-Output 'Verified first installation. Checking agent version entry points.'
	$versionChecks = @'
set -euo pipefail
cd /home/agent
for target in codex grok grok-build agy antigravity node bun lighthouse; do
    result=$(runuser -u agent -- env HOME=/home/agent DONT_PROMPT_WSL_INSTALL=1 timeout 30 "$target" --version 2>&1) || { echo "Version check failed for $target" >&2; exit 1; }
    case "$target" in
        codex) pin=0.173.0 ;; grok) pin=1.0.98 ;; grok-build) pin=3.32.25 ;;
        agy) pin=1.5.25 ;; antigravity) pin=1.107.0 ;;
        node) pin=22.24.0 ;; bun) pin=1.5.0 ;; lighthouse) pin=13.9.1 ;;
    esac
    grep -Fq "$pin" <<< "$result" || { echo "Unexpected installed version of $target" >&2; exit 1; }
done
# A version check cannot tell whether chrome-launcher tries to open Windows Chrome.
runuser -u agent -- /usr/bin/python3 -IB - <<'PY'
import json, subprocess, tempfile, threading
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

with tempfile.TemporaryDirectory() as work:
    site = Path(work) / 'site'
    site.mkdir()
    (site / 'index.html').write_text('<!doctype html><html lang="en"><title>Local test</title><h1>Test</h1></html>')
    handler = partial(SimpleHTTPRequestHandler, directory=site)

    with ThreadingHTTPServer(('127.0.0.1', 0), handler) as server:
        url = f'http://127.0.0.1:{server.server_port}/'
        threading.Thread(target=server.serve_forever, daemon=True).start()

        try:
            subprocess.run(
                ['lighthouse', url, '--quiet', '--output=json', '--output-path=report.json',
                 '--only-categories=accessibility', '--no-enable-error-reporting'],
                env={'HOME': work, 'PATH': '/usr/local/bin:/usr/bin:/bin'}, cwd=work, timeout=150, check=True,
            )
            result = json.loads((Path(work) / 'report.json').read_text())
            assert not result.get('runtimeError') and result['finalDisplayedUrl'] == url
            assert 'accessibility' in result['categories'] and result['audits']
        finally:
            server.shutdown()
PY
'@
	Invoke-WslRoot $versionChecks
	$baseline = Import-PowerShellDataFile -LiteralPath (Join-Path $script:LogDir 'last-verified.psd1')
	$journal  = Join-Path $script:LogDir 'mount-transaction.json'
	$cfg.Folders[1].Access = 'read-only'
	Save-SandboxConfig $cfg (Get-AgentsConfigPath)
	# Fail once during verification. The recovery path must verify the old policy for real.
	$originalChecks = (Get-Command Confirm-AgentsEffectivePolicy).ScriptBlock
	& {
		$script:injectFixtureFailure = $true

		function Confirm-AgentsEffectivePolicy($Owner, $Config) {

			if ( $script:injectFixtureFailure ) {
				$script:injectFixtureFailure = $false
				throw 'Synthetic verification failure.'
			}
			& $originalChecks $Owner $Config
		}

		try {
			Invoke-AgentsMounts
			throw 'Failed apply was accepted.'
		} catch {
			if ( $_.Exception.Message -notlike '*Synthetic verification failure*' ) {
				throw
			}
		}
	}
	# The new mode reached the live mount before host verification failed.
	# Recovery must block launches until this disposable distro restarts.
	if ( (Get-AgentsMountState).Status -ne 'Failed' -or -not [IO.File]::Exists($journal) -or
		(Test-AgentsLaunchPolicy $cfg) -or (Test-AgentsLaunchPolicy $baseline) ) {
		throw 'An unverified live change must retain its recovery record and block launches.'
	}
	Save-SandboxConfig $baseline (Get-AgentsConfigPath)
	Invoke-AgentsMounts -AllowRecoveryRestart
	$previous = Get-AgentsMountState

	if ( [IO.File]::Exists($journal) -or -not (Test-AgentsLaunchPolicy $baseline) -or
		$previous.Folders[1].Access -ne 'read-write' -or (Test-AgentsLaunchPolicy $cfg) ) {
		throw 'Rollback failed to distinguish the formerly verified and requested permissions.'
	}
	Save-SandboxConfig $cfg (Get-AgentsConfigPath)
	Invoke-AgentsMounts

	if ( -not (Test-AgentsLaunchPolicy $cfg) ) {
		throw 'Changed access did not verify.'
	}
	Invoke-AgentsApply

	if ( -not (Test-AgentsLaunchPolicy $cfg) ) {
		throw 'Repeat provisioning failed.'
	}
	Write-Output 'PASS  Disposable WSL 2 provisioning, agent versions, inbox, rollback, access change and repeated apply.'
} finally {
	$reg          = Get-AgentsRegistration
	$expectedRoot = [IO.Path]::Combine($parent, 'AgentsWSL-Test-' + $id)

	if ( $script:DistroName -cnotmatch '^AgentsWSL-Test-[0-9a-f]{32}$' -or
		[IO.Path]::GetFullPath($fixture) -cne $expectedRoot -or $vhd -ne (Join-Path $fixture 'Distro') ) {
		throw 'Fixture identity changed. Cleanup stopped.'
	}

	if ( $reg ) {
		if ( $reg.BasePath -ne $vhd -or ($script:legacyFixtureId -and $reg.Id -ne $script:legacyFixtureId) ) {
			throw 'Registration changed location. Cleanup stopped.'
		}
		& "$env:SystemRoot\System32\wsl.exe" --unregister $script:DistroName | Out-Null

		if ( $LASTEXITCODE -ne 0 -or (Get-AgentsRegistration) ) {
			throw 'Disposable distro cleanup failed.'
		}
	}

	if ( (Get-Item -LiteralPath $fixture -Force).Attributes -band [IO.FileAttributes]::ReparsePoint ) {
		throw 'Fixture root changed. Cleanup stopped.'
	}
	# Never ask Windows PowerShell to recurse through a mount junction.
	$sources = [IO.Path]::Combine($fixture, 'State', 'MountSources')
	if ( [IO.Directory]::Exists($sources) ) {
		foreach ( $source in [IO.Directory]::GetDirectories($sources) ) {
			[IO.Directory]::Delete($source, $false)
		}
	}
	Remove-Item -LiteralPath $fixture -Recurse -Force
}
