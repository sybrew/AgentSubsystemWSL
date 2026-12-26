# Headless Windows folder policy tests. All links and targets belong to this fixture.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Policy.ps1')

$parent   = & "$PSScriptRoot\Get-FixtureRoot.ps1"
$fixture  = Join-Path $parent ('agentswsl-folder-path-' + [guid]::NewGuid().ToString('N'))
$project  = Join-Path $fixture 'project'
$junction = Join-Path $fixture 'link'
$assets   = Join-Path $project 'assets'
$shortcut = Join-Path $project 'shared-assets'
$vhd      = Join-Path $fixture 'distro'

try {
	[void][IO.Directory]::CreateDirectory($project)

	if ( Get-RefusedReason $project $vhd ) {
		throw 'An ordinary project folder failed the headless policy check.'
	}

	if ( [AgentsWSL.FolderPath]::Inspect((Join-Path $project 'absent')) -ne 'Missing' ) {
		throw 'A missing entry was misclassified.'
	}
	$directory = [IO.FileAttributes]::Directory
	$reparse   = [IO.FileAttributes]::ReparsePoint
	$baseTag   = [Convert]::ToUInt32('9000001A', 16)

	for ( $variant = 0; $variant -lt 16; $variant++ ) {
		$tag = $baseTag + $variant * 4096

		if ( [AgentsWSL.FolderPath]::Classify(($directory -bor $reparse), $tag) -ne 'CloudFolder' ) {
			throw "Cloud Files directory variant $variant was rejected."
		}
	}

	foreach ( $hex in '00000000', 'A0000003', 'A000000C', '9000001B', '9000001C', 'B000701A' ) {
		$tag = [Convert]::ToUInt32($hex, 16)

		if ( [AgentsWSL.FolderPath]::Classify(($directory -bor $reparse), $tag) -ne 'UnsupportedReparsePoint' ) {
			throw "Unsupported reparse tag $hex was accepted."
		}
	}

	if ( [AgentsWSL.FolderPath]::Classify($reparse, $baseTag) -ne 'UnsupportedReparsePoint' ) {
		throw 'A cloud file was treated as a project directory.'
	}
	[void](New-Item -ItemType Junction -Path $junction -Target $project)

	if ( [AgentsWSL.FolderPath]::Inspect($junction) -ne 'UnsupportedReparsePoint' ) {
		throw 'A real Windows junction was accepted.'
	}

	foreach ( $candidate in $junction, (Join-Path $junction 'child') ) {
		if ( (Get-RefusedReason $candidate $vhd) -notmatch 'reparse point' ) {
			throw 'The folder policy allowed a path through a junction.'
		}
	}
	[void][IO.Directory]::CreateDirectory($assets)
	# The runner can redirect TEMP itself or one of its ancestors. Project
	# validation must still reject the original linked paths in both cases.
	$oldTemp = $env:TEMP
	$oldTmp  = $env:TMP

	try {
		foreach ( $redirected in $junction, (Join-Path $junction 'assets') ) {
			$env:TEMP = $env:TMP = $redirected
			$resolved = & "$PSScriptRoot\Get-FixtureRoot.ps1"

			if ( (Get-RefusedReason $resolved $vhd) -or
				[AgentsWSL.FolderPath]::VolumeRoot($resolved) -ne [AgentsWSL.FolderPath]::VolumeRoot($redirected) ) {
				throw 'The fixture parent must resolve to the same ordinary directory.'
			}

			if ( (Get-RefusedReason $redirected $vhd) -notmatch 'reparse point' ) {
				throw 'Redirected TEMP weakened the project folder policy.'
			}
		}
	} finally {
		$env:TEMP = $oldTemp
		$env:TMP  = $oldTmp
	}
	[void](New-Item -ItemType Junction -Path $shortcut -Target $assets)
	if ( Get-RefusedReason $project $vhd ) {
		throw 'Selecting a project containing an internal junction should not require a tree scan.'
	}
	'PASS  Ordinary folders, Cloud Files, unsupported links and redirected temp directories, including a linked ancestor.'
} finally {
	if ( [IO.Directory]::Exists($shortcut) ) {
		[IO.Directory]::Delete($shortcut)
	}

	if ( [IO.Directory]::Exists($assets) ) {
		[IO.Directory]::Delete($assets)
	}

	if ( [IO.Directory]::Exists($junction) ) {
		[IO.Directory]::Delete($junction)
	}

	if ( [IO.Directory]::Exists($project) ) {
		[IO.Directory]::Delete($project)
	}

	if ( [IO.Directory]::Exists($fixture) ) {
		[IO.Directory]::Delete($fixture)
	}
}
