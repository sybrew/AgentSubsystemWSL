# Used by Test-DisposableDistro.ps1 -LateDrive. Only the test distro is restarted.
function Invoke-TestLateDrive ( $Config, [string] $Fixture ) {

	if ( $script:DistroName -cnotmatch '^AgentsWSL-Test-[0-9a-f]{32}$' -or
		(Get-Item -LiteralPath $Fixture).Name -cne $script:DistroName ) {
		throw 'This test requires its own newly created WSL fixture.'
	}

	Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class LateDriveFixture {
	[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
	public static extern uint QueryDosDevice(string name, StringBuilder target, int length);
	[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
	public static extern bool DefineDosDevice(uint flags, string name, string target);
}
'@
	$drive = $null

	foreach ( $letter in 'V','W','X','Y','Z','U','T','S','R' ) {
		$target = [Text.StringBuilder]::new(32768)
		if ( [LateDriveFixture]::QueryDosDevice($letter + ':', $target, $target.Capacity) -eq 0 -and
			[Runtime.InteropServices.Marshal]::GetLastWin32Error() -eq 2 ) {
			$drive = $letter + ':'
			break
		}
	}
	if ( -not $drive ) { throw 'A free temporary drive letter is required.' }

	$alias = @{ Target = $null }

	function Connect-TestDrive ( [string] $Directory ) {

		$target = [Text.StringBuilder]::new(32768)

		if ( $alias.Target -or [LateDriveFixture]::QueryDosDevice($drive, $target, $target.Capacity) -ne 0 -or
			[Runtime.InteropServices.Marshal]::GetLastWin32Error() -ne 2 ) {
			throw 'The test drive letter became occupied.'
		}
		$deviceTarget = '\??\' + $Directory

		if ( -not [LateDriveFixture]::DefineDosDevice(1, $drive, $deviceTarget) ) { throw 'Could not attach the test drive.' }
		$alias.Target = $deviceTarget
	}

	function Disconnect-TestDrive {

		# RAW_TARGET_PATH, REMOVE_DEFINITION and EXACT_MATCH_ON_REMOVE only detach our own alias.
		if ( $alias.Target -and -not [LateDriveFixture]::DefineDosDevice(7, $drive, $alias.Target) ) {
			throw 'Could not detach the test-owned Windows drive alias.'
		}
		$alias.Target = $null
	}

	$first  = [IO.Directory]::CreateDirectory((Join-Path $Fixture 'early\Project')).FullName
	$volume = [IO.Directory]::CreateDirectory((Join-Path $Fixture 'volume')).FullName
	$second = [IO.Directory]::CreateDirectory((Join-Path $volume 'Project')).FullName
	$inbox  = [IO.Directory]::CreateDirectory((Join-Path $volume 'Inbox')).FullName
	[void][IO.Directory]::CreateDirectory((Join-Path $volume 'Scratch'))
	[IO.File]::WriteAllText((Join-Path $inbox 'note.txt'), 'inbox')
	[IO.File]::WriteAllText((Join-Path $first 'early.txt'), 'early')
	[IO.File]::WriteAllText((Join-Path $second 'late.txt'), 'late')
	[IO.File]::WriteAllText((Join-Path $second 'private.hidden'), 'excluded')
	$Config.HiddenGlobs = @('*.hidden')
	$Config.InboxWindows = $drive + '\Inbox'
	$Config.Folders = @(@{ Windows = $first; Mount = '/work/Project'; Access = 'read-only' })
	$latePath = $drive + '\Project'
	$Config.Folders += @{ Windows = $latePath; Mount = (Get-MountName $latePath $Config.Folders); Access = 'read-only' }
	if ( $Config.Folders[1].Mount -cne '/work/Project-2' ) { throw 'Incorrect initial mapping.' }
	$Config.Folders += @{ Windows = $drive + '\Scratch'; Mount = '/work/Scratch'; Access = 'read-write' }
	$offline     = Join-Path $Fixture 'volume-offline'
	$replacement = Join-Path $Fixture 'replacement'
	$shell       = $null

	foreach ( $name in 'Project','Inbox','Scratch' ) {
		$folder = [IO.Directory]::CreateDirectory((Join-Path $replacement $name))
		[IO.File]::WriteAllText((Join-Path $folder.FullName 'unapproved.txt'), 'replacement')
	}

	try {
		Connect-TestDrive $volume
		Initialize-AgentsVolumeBindings $Config
		Initialize-AgentsMountSources $Config
		Save-SandboxConfig $Config (Get-AgentsConfigPath)
		Disconnect-TestDrive

		# The synthetic volume lives on a real disk. Hide its backing directory too,
		# so the volume-bound sources are unavailable even through their junctions.
		if ( (Resolve-Path -LiteralPath $volume).Path -cne [IO.Path]::Combine($Fixture, 'volume') -or
			(Get-Item -LiteralPath $volume).Attributes -band [IO.FileAttributes]::ReparsePoint ) {
			throw 'Unexpected test volume path.'
		}
		[IO.Directory]::Move($volume, $offline)
		Connect-TestDrive $replacement
		$owner = Initialize-AgentsDistro $Config
		Invoke-AgentsGuest begin @($owner.Token) -RegistrationId ([guid]$owner.Id)
		Set-AgentsGuestPolicy $Config $owner
		Invoke-AgentsGuest commit @($owner.Token) -RegistrationId ([guid]$owner.Id)
		& (Join-Path $PSScriptRoot 'AgentsWSL.WslEnvironment.Tests.ps1') -TestDistro $script:DistroName
		$arguments = '--distribution-id ' + ([guid]$owner.Id).ToString('B') +
			' -u agent --cd /home/agent --exec /usr/local/bin/agentswsl-launch /bin/bash -s'
		$start = New-AgentsProcessStartInfo -Arguments $arguments
		$start.RedirectStandardInput = $start.RedirectStandardOutput = $true
		$shell = [Diagnostics.Process]::Start($start)
		$shell.StandardInput.NewLine = [char]10
		$shell.StandardInput.AutoFlush = $true

		function Test-AgentSessionLine ( [string] $Command, [string] $Expected, [int] $Seconds ) {
			$shell.StandardInput.WriteLine($Command)
			$row = $shell.StandardOutput.ReadLineAsync()

			if ( -not $row.Wait($Seconds * 1000) -or $row.Result -cne $Expected ) {
				throw "The original agent session did not report '$Expected'."
			}
		}

		$before = @(
			'set -eu'
			'test "$(id -un)" = agent'
			'test "$(cat /work/Project/early.txt)" = early'
			'test ! -x /work/Project-2'
			'test ! -w /work/Project-2'
			'test ! -x /dump'
			'test ! -w /work/Scratch'
			'test ! -r /work/Project-2/unapproved.txt'
			'test ! -r /work/Scratch/unapproved.txt'
			'test ! -r /dump/unapproved.txt'
			'echo partial'
		)
		Test-AgentSessionLine ($before -join '; ') 'partial' 30

		Disconnect-TestDrive

		if ( (Resolve-Path -LiteralPath $offline).Path -cne [IO.Path]::Combine($Fixture, 'volume-offline') -or
			(Get-Item -LiteralPath $offline).Attributes -band [IO.FileAttributes]::ReparsePoint ) {
			throw 'Unexpected offline volume path.'
		}
		[IO.Directory]::Move($offline, $volume)
		Connect-TestDrive $volume
		$after = @(
			'for i in {1..100}; do if test -r /work/Project-2/late.txt && test -w /work/Scratch && test -r /dump/note.txt; then break; fi; sleep 1; done'
			'test "$(cat /work/Project-2/late.txt)" = late'
			'test "$(cat /work/Project/early.txt)" = early'
			'test ! -r /work/Project-2/private.hidden'
			'if touch /work/Project-2/forbidden 2>/dev/null; then exit 1; fi'
			'test "$(cat /dump/note.txt)" = inbox'
			'if rm /dump/note.txt 2>/dev/null; then exit 1; fi'
			'printf "saved" > /work/Scratch/result.txt'
			'echo restored'
		)
		Test-AgentSessionLine ($after -join '; ') 'restored' 110
		if ( [IO.File]::ReadAllText((Join-Path $volume 'Scratch\result.txt')) -cne 'saved' ) {
			throw 'The writable grant did not reach its declared Windows folder.'
		}
		$shell.StandardInput.Close()
		if ( -not $shell.WaitForExit(5000) -or $shell.ExitCode -ne 0 ) { throw 'The original agent session ended unexpectedly.' }

		# Reverse which source is available on the next boot. Never rename a user folder.
		$early = (Resolve-Path -LiteralPath $first).Path
		if ( $early -cne [IO.Path]::Combine($Fixture, 'early', 'Project') ) { throw 'Unexpected early fixture path.' }
		[IO.Directory]::Move($early, (Join-Path $Fixture 'early-offline'))
		Stop-AgentsDistro
		$check = @'
runuser -u agent -- /usr/local/bin/agentswsl-launch /bin/sh -ec '
	test ! -x /work/Project
	test "$(cat /work/Project-2/late.txt)" = late
	test ! -r /work/Project-2/private.hidden
'
'@
		Invoke-WslRoot $check -RegistrationId ([guid]$owner.Id) -TimeoutSeconds 60
		Write-Output 'PASS  Replacement drive denied, partial cold launch, automatic drive return in the same session, access modes, exclusions and stable paths across reboot.'
	} finally {
		Disconnect-TestDrive

		if ( $shell ) {
			if ( -not $shell.HasExited ) {
				$shell.StandardInput.Close()
				if ( -not $shell.WaitForExit(3000) ) { $shell.Kill() }
			}
			$shell.Dispose()
		}
	}
}
