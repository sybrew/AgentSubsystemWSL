# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Package locations and digests belong to the distribution, never to imported preferences.
. (Join-Path $PSScriptRoot 'AgentsWSL.Updates.ps1')

function Invoke-AgentsArtifactDownload {
	param([string] $Url, [string] $Partial)

	$curl = Join-Path ([Environment]::SystemDirectory) 'curl.exe'
	& $curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 2 --output $Partial -- $Url

	if ( $LASTEXITCODE -ne 0 ) {
		throw "Download failed for $Url (curl exit $LASTEXITCODE)."
	}
}

function Save-AgentsVerifiedDownload {
	param([string] $Url, [string] $Sha256, [string] $Path)

	if ( $Sha256 -cnotmatch '^[0-9a-f]{64}$' -or ([uri] $Url).Scheme -ne 'https' ) {
		throw 'Invalid HTTPS artifact or SHA-256 pin.'
	}

	if ( [IO.File]::Exists($Path) -and (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -eq $Sha256 ) {
		return $Path
	}

	$partial = $Path + '.' + [guid]::NewGuid().ToString('N') + '.partial'

	try {
		Invoke-AgentsArtifactDownload $Url $partial

		if ( (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash -ne $Sha256 ) {
			throw "Publisher file differs from its pinned SHA-256. Download discarded: $Url"
		}

		if ( [IO.File]::Exists($Path) ) {
			[IO.File]::Replace($partial, $Path, [NullString]::Value)
		} else {
			[IO.File]::Move($partial, $Path)
		}

		return $Path
	} finally {
		if ( [IO.File]::Exists($partial) ) {
			[IO.File]::Delete($partial)
		}
	}
}

function Get-VerifiedAgentsRootfs {
	param([string] $LogDir)

	$lock = Import-PowerShellDataFile -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'config\AgentsWSL.Software.lock.psd1')
	[void] [IO.Directory]::CreateDirectory($LogDir)
	$path = Join-Path $LogDir ('ubuntu-noble-' + $lock.Rootfs.Sha256 + '.tar.gz')
	Save-AgentsVerifiedDownload $lock.Rootfs.Url $lock.Rootfs.Sha256 $path
}

function New-SoftwareBash {
	param($Config, [switch] $RuntimesOnly)

	$lock     = Import-PowerShellDataFile -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'config\AgentsWSL.Software.lock.psd1')
	$defaults = Import-PowerShellDataFile -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'config\sandbox.psd1')
	$expected = @{}
	$repair   = 'Open PowerShell in the installation folder and run .\Setup.cmd -Repair'

	foreach ( $item in $defaults.Software ) {
		$expected[$item.Name] = $item.Version
	}
	$actual = @{}

	foreach ( $item in $Config.Software ) {
		if ( !$expected.ContainsKey($item.Name) -or $item.Version -ne $expected[$item.Name] -or $actual.ContainsKey($item.Name) ) {
			throw ('Unrecognized or obsolete software pin: ' + $item.Name + '. ' + $repair)
		}
		$actual[$item.Name] = $true
	}

	if ( $actual.Count -ne $expected.Count ) {
		throw "Incomplete software inventory. $repair"
	}
	$lines = New-Object System.Collections.Generic.List[string]
	$lines.Add([IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\install-software.sh')).TrimEnd())

	if ( $lock.Snapshot -notmatch '^[0-9]{8}T[0-9]{6}Z$' ) {
		throw 'Invalid Ubuntu snapshot.'
	}
	$packages = foreach ( $name in ($lock.Apt.Keys | Sort-Object) ) {
		$version = $lock.Apt[$name]

		if ( $name -cnotmatch '^[a-z0-9][a-z0-9.+-]*$' -or $version -cnotmatch '^[0-9][A-Za-z0-9.:+~-]*$' ) {
			throw 'Invalid Ubuntu package pin.'
		}
		"'$name=$version'"
	}
	if ( $RuntimesOnly ) {
		$lines.Add('initialize_artifact_cache')
	} else {
		$lines.Add(("install_ubuntu '{0}' {1}" -f $lock.Snapshot, ($packages -join ' ')))
	}

	# Setup and direct updates use the same archive validation and activation.
	$guest = Join-Path (Split-Path -Parent $PSScriptRoot) 'guest'
	$lines.Add('cat > "$temp/activate-agent-update.py" <<''AGENTS_UPDATE_PY''')
	$lines.Add([IO.File]::ReadAllText((Join-Path $guest 'activate-agent-update.py')).TrimEnd())
	$lines.Add('AGENTS_UPDATE_PY')
	$runtimes = @('node', 'bun', 'lighthouse')

	foreach ( $item in $lock.Artifacts ) {
		if ( $RuntimesOnly -and $item.Id -cnotin $runtimes ) { continue }

		if ( $item.Id -cnotmatch '^[a-z][a-z0-9-]*$' -or $item.Url -cnotmatch '^https://[A-Za-z0-9.-]+/[A-Za-z0-9.@/%_+-]+$' -or
			$item.Hash -cnotmatch '^(?:[a-f0-9]{64}|[a-f0-9]{128})$' ) {
			throw 'Invalid software artifact lock.'
		}
		$argument = if ( $item.Id -eq 'antigravity' ) {
			# The editor core has a different version from the IDE product.
			if ( $item.Url -cnotmatch '/stable/([0-9]+\.[0-9]+\.[0-9]+)-[0-9]+/' ) {
				throw 'Invalid Antigravity IDE product version.'
			}
			" '" + $Matches[1] + "'"
		} elseif ( $item.Id -in $runtimes -or $item.Id -in @('agy', 'codex', 'grok', 'grok-build') ) {
			$version = $expected[$item.Id]
			Assert-AgentsStableVersion $version
			" '$version'"
		} else { '' }
		$lines.Add(("install_artifact '{0}' '{1}' '{2}'" -f $item.Id, $item.Url, $item.Hash) + $argument)
	}

	return (($lines -join "`n") -replace "`r`n", "`n") + "`n"
}
