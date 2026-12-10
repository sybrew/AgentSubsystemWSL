# Called by Test-DisposableDistro.ps1 with a private host directory and a fresh registration.
function Invoke-TestLegacyUpgrade ( $Config, [string] $Fixture, [string] $Package ) {

	if ( $script:DistroName -cnotmatch '^AgentsWSL-Test-[0-9a-f]{32}$' -or
		(Get-Item -LiteralPath $Fixture).Name -cne $script:DistroName -or
		$Config.VhdxDirectory -cne (Join-Path $Fixture 'Distro') ) {
		throw 'Legacy upgrade tests require a new disposable distro.'
	}

	# Only execute the previous release after verifying the private copy.
	$archive = Join-Path $Fixture 'previous.zip'
	$legacy  = Join-Path $Fixture 'previous'
	[IO.File]::Copy((Get-Item -LiteralPath $Package).FullName, $archive)

	if ( (Get-FileHash -LiteralPath $archive).Hash -ne '3a2b1d8b8fe088f0471a0cb6edae59b6f89878b632e7432bd6eba8f97fbea561' ) {
		throw 'This fixture requires the pinned 0.1.25 portable ZIP.'
	}
	Add-Type -AssemblyName System.IO.Compression.FileSystem
	[IO.Compression.ZipFile]::ExtractToDirectory($archive, $legacy)
	[void][IO.Directory]::CreateDirectory($Config.InboxWindows)
	$readOnly  = Join-Path $Fixture 'read-only'
	$offline   = Join-Path $Fixture 'unavailable'
	$readWrite = Join-Path $Fixture 'read-write'
	[IO.File]::WriteAllText((Join-Path $readOnly 'sample.txt'), 'original')
	[IO.File]::WriteAllText((Join-Path $Config.InboxWindows 'inbox.txt'), 'inbox')
	$folders = @($Config.InboxWindows, $readOnly, $readWrite)
	$acls    = @($folders | ForEach-Object { (Get-Acl -LiteralPath $_).Sddl })
	$script:upgradeStops = 0
	$script:migratingFixture = $false

	function Stop-LegacyFixture {
		$reg = Get-AgentsRegistration

		if ( -not $reg -or $reg.BasePath -cne $Config.VhdxDirectory -or
			($script:legacyFixtureId -and $reg.Id -ne $script:legacyFixtureId) ) {
			throw 'Disposable registration changed before the requested stop.'
		}
		$script:legacyFixtureId = $reg.Id
		& "$env:SystemRoot\System32\wsl.exe" --terminate $script:DistroName | Out-Null

		if ( $LASTEXITCODE ) { throw 'Could not stop the disposable registration.' }

		if ( $script:migratingFixture ) {
			++$script:upgradeStops

			if ( $script:upgradeStops -eq 1 ) {
				# This test-owned source was mounted when configure ran. Simulate a
				# late drive only after WSL closes its previous DrvFS mount.
				Move-Item -LiteralPath $readOnly -Destination $offline
			}
		}
	}
	function Stop-AgentsDistro { Stop-LegacyFixture }

	$original = Get-AgentsPolicyHash $Config
	$owner    = Initialize-AgentsDistro $Config
	& {
		. (Join-Path $legacy 'app\AgentsWSL.Apply.ps1')
		function Stop-AgentsDistro { Stop-LegacyFixture }
		Set-AgentsGuestPolicy $Config $owner
		Save-SandboxConfig $Config (Join-Path $script:LogDir 'last-verified.psd1')
		Set-AgentsMountState Verified 'Legacy fixture verified.' $Config
	}
	# A plain bind of the ext4 root excludes its Windows submounts. Recreate
	# legacy modes underneath the active shares without touching host metadata.
	$backing = @'
set -euo pipefail
unshare --mount --propagation private /bin/bash -s -- ACTION <<'CHECK'
set -euo pipefail
stage=$(mktemp -d)
trap 'umount "$stage"; rmdir "$stage"' EXIT
mount --bind / "$stage"
test "$(findmnt -rn -M "$stage" -o FSTYPE)" = ext4
for target in /dump /work/read-only /work/read-write; do
    mountpoint -q "$target"
    path="$stage$target"
    test "$(findmnt -rn -T "$path" -o TARGET)" = "$stage"
    test "$(stat -c '%u:%g' "$path")" = 0:0
    test -z "$(find "$path" -mindepth 1 -maxdepth 1 -print -quit)"
    mode=0
    if [[ $1 == seed && $target != /work/read-write ]]; then
        chmod 0755 "$path"
        mode=755
    fi
    test "$(stat -c %a "$path")" = "$mode"
done
CHECK
'@
	Invoke-WslRoot ($backing.Replace('ACTION','seed')) -RegistrationId ([guid]$owner.Id)
	$publicModes = 'stat -c "%n %u:%g %a" /dump /work/read-only /work/read-write'
	Invoke-WslRoot ("set -eu; $publicModes > /root/legacy-public-modes") -RegistrationId ([guid]$owner.Id)
	Write-Output 'PASS  Previous release verified with two root-owned 0755 mountpoints underneath active Windows shares.'

	$script:migratingFixture = $true
	& {
		# Run the actual full setup worker and its access probes. Package installs
		# and clipboard integration have independent suites.
		function New-SoftwareBash { ':' }
		function Install-GitGate {}
		function Install-ClipboardHelper {}
		Invoke-AgentsUpdate -Full
	}
	$current = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)

	if ( $script:upgradeStops -ne 1 -or (Get-AgentsPolicyHash $current) -cne $original -or
		-not (Test-AgentsLaunchPolicy $current) ) {
		throw 'Setup did not preserve the verified folder policy across exactly one restart.'
	}
	Invoke-AgentsGuest folder-helper-version @($owner.Token) -RegistrationId ([guid]$owner.Id)
	$check = @'
set -euo pipefail
runuser -u agent -- /usr/local/bin/agentswsl-launch /bin/bash -ec '
    test "$(id -un)" = agent
    test "$(/usr/bin/python3 -IB /usr/local/sbin/agentswsl-check-folders --pending)" = /work/read-only
    test ! -x /work/read-only
    test "$(cat /dump/inbox.txt)" = inbox
    if rm /dump/inbox.txt 2>/dev/null; then exit 1; fi
    printf saved >/work/read-write/result.txt
'
'@
	Invoke-WslRoot $check -RegistrationId ([guid]$owner.Id)
	Move-Item -LiteralPath $offline -Destination $readOnly
	$returned = @'
set -euo pipefail
runuser -u agent -- /bin/bash -ec '
    for i in {1..90}; do test -r /work/read-only/sample.txt && break; sleep 1; done
    test "$(cat /work/read-only/sample.txt)" = original
    if touch /work/read-only/forbidden 2>/dev/null; then exit 1; fi
    pending=$(/usr/bin/python3 -IB /usr/local/sbin/agentswsl-check-folders --pending)
    test -z "$pending"
'
'@
	Invoke-WslRoot $returned -RegistrationId ([guid]$owner.Id) -TimeoutSeconds 100
	Invoke-WslRoot ($backing.Replace('ACTION','check')) -RegistrationId ([guid]$owner.Id)
	Invoke-WslRoot ("set -eu; $publicModes | cmp - /root/legacy-public-modes") -RegistrationId ([guid]$owner.Id)

	for ( $i = 0; $i -lt $folders.Count; $i++ ) {
		if ( (Get-Acl -LiteralPath $folders[$i]).Sddl -cne $acls[$i] ) { throw 'A host folder ACL changed.' }
	}

	if ( [IO.File]::ReadAllText((Join-Path $readWrite 'result.txt')) -cne 'saved' -or
		[IO.File]::Exists((Join-Path $readOnly 'forbidden')) -or
		[IO.File]::ReadAllText((Join-Path $Config.InboxWindows 'inbox.txt')) -cne 'inbox' ) {
		throw 'Effective folder access differed from the saved policy.'
	}
	Write-Output 'PASS  One upgrade restart, unchanged order and host permissions, protected offline folder and automatic read-only remount.'

	# Run the Linux-only ownership and mode assertions on a native filesystem.
	$source = Split-Path -Parent $PSScriptRoot
	$commands = @('set -eu', 'mkdir -m 0700 /root/mount-tests', 'cd /root/mount-tests', 'mkdir guest tests')

	foreach ( $file in 'guest/check-folders.py','guest/live-folders.py','guest/hide-secrets.sh',
		'guest/provision-guest.sh','tests/AgentsWSL.FolderMounts.Tests.py' ) {
		$commands += Write-AgentsGuestFileCommand $file ([IO.File]::ReadAllText((Join-Path $source $file)))
	}
	$commands += 'python3 -IB tests/AgentsWSL.FolderMounts.Tests.py'
	Invoke-WslRoot ($commands -join [char]10) -RegistrationId ([guid]$owner.Id)
	Write-Output 'PASS  Linux mount verification and ownership regressions.'
}
