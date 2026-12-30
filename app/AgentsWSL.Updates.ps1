# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Query stable publisher feeds. Versions and artifact digests are resolved again when
# the user installs a release. Imported preferences never supply download locations.
function Get-AgentsReleaseText {
	param([string] $Url)

	$curl = Join-Path ([Environment]::SystemDirectory) 'curl.exe'
	$options = @(
		'--disable', '--fail', '--silent', '--show-error'
		'--proto', '=https', '--proto-redir', '=https', '--location'
		'--connect-timeout', '5', '--max-time', '20', '--max-filesize', '4194304'
		'--user-agent', 'AgentsWSL-update-check/1'
	)
	$data = & $curl @options -- $Url

	if ( $LASTEXITCODE -ne 0 ) {
		throw "Publisher request failed (curl $LASTEXITCODE)."
	}

	return ($data -join [char]10)
}

function ConvertTo-AgentsReleaseDate {
	param($Value)

	if ( $Value -is [datetime] ) {
		return ([datetimeoffset]$Value).ToUniversalTime()
	}

	if ( [string]$Value -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$' ) {
		throw 'Publisher timestamp is missing or has no time zone.'
	}

	return [datetimeoffset]::Parse($Value, [cultureinfo]::InvariantCulture).ToUniversalTime()
}

function Assert-AgentsStableVersion ([string] $Version) {
	if ( $Version -cnotmatch '\A(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\z' ) {
		throw 'Unsupported stable version from publisher.'
	}
}

function Read-AgentsArtifactIdentity ([string]$Url, $Expected, [switch]$DateOnly, [switch]$ReportProgress, [switch]$RangeProbe) {

	# Current publisher endpoints serve these bytes directly. Keep HEAD and GET
	# on the approved HTTPS origin, and bind operator trust to that representation.
	$request = [Net.HttpWebRequest]::Create($Url)

	if ( $request.RequestUri.Scheme -cne 'https' ) {
		throw 'An HTTPS release URL is required.'
	}
	$request.AllowAutoRedirect = $false
	$request.Timeout           = $request.ReadWriteTimeout = 30000
	$request.UserAgent         = 'AgentsWSL-update-check/1'

	if ( $Expected ) {
		$request.Headers['If-Match'] = $Expected.ETag
	} elseif ( $RangeProbe ) {
		# npm's registry omits Content-Length on HEAD. Ask for the first byte
		# so Content-Range gives us a total for the progress indicator.
		$request.AddRange( 0, 0 )
	} else {
		$request.Method = 'HEAD'
	}
	$response = $request.GetResponse()

	try {
		$size = $response.ContentLength
		$etag = $response.Headers['ETag']

		if ( $RangeProbe -and -not $Expected -and [int]$response.StatusCode -eq 206 ) {
			if ( $response.Headers['Content-Range'] -cnotmatch '\Abytes 0-0/([1-9][0-9]{0,9})\z' ) {
				throw 'Unexpected package size response from npm.'
			}
			$size = [long]$Matches[1]
		} elseif ( [int]$response.StatusCode -ne 200 ) {
			throw 'Unexpected publisher response.'
		}

		if ( $size -le 0 -or $size -gt 1GB -or
			(-not $DateOnly -and $etag -cnotmatch '^"[A-Za-z0-9._:-]{1,128}"$') ) {
			throw 'Publisher did not identify a bounded, versioned download.'
		}
		$modified = [DateTimeOffset]::ParseExact($response.Headers['Last-Modified'], 'r', [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal).ToUniversalTime()

		if ( -not $Expected ) {
			return @{ Size = $size; ETag = $etag; Published = $modified }
		}

		if ( $size -ne $Expected.Size -or $etag -cne $Expected.ETag ) {
			throw 'Publisher file changed. Check for updates again.'
		}
		$stream = $response.GetResponseStream()
		$hash   = [Security.Cryptography.SHA256]::Create()

		try {
			$received = [long]0
			$buffer   = New-Object byte[] 131072
			$clock    = [Diagnostics.Stopwatch]::StartNew()
			$nextReport = 0L

			while ( ($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0 ) {
				$received += $read

				if ( $received -gt $size -or $clock.Elapsed.TotalMinutes -gt 8 ) {
					throw 'Publisher download exceeded its limits.'
				}
				[void]$hash.TransformBlock($buffer, 0, $read, $buffer, 0)

				if ( $ReportProgress -and ($clock.ElapsedMilliseconds -ge $nextReport -or $received -eq $size) ) {
					# Publisher trust downloads the approved bytes once here and again in Linux.
					[Console]::WriteLine(('download {0} {1}' -f $received, (2 * $size)))
					$nextReport = $clock.ElapsedMilliseconds + 500
				}
			}

			if ( $received -ne $size ) {
				throw 'Publisher download ended early.'
			}
			[void]$hash.TransformFinalBlock($buffer, 0, 0)

			return [BitConverter]::ToString($hash.Hash).Replace('-', '').ToLowerInvariant()
		} finally {
			$hash.Dispose()
			$stream.Dispose()
		}
	} finally {
		$response.Close()
	}
}

function Get-AgentsUpdateEntry ([string]$Id) {

	switch ( $Id ) {
		'codex'       { 'app/bin/codex.js' }
		'agy'         { 'app/antigravity' }
		'grok'        { 'app/grok' }
		'grok-build'  { 'app/usr/share/cursor/bin/grok-build' }
		'antigravity' { 'app/bin/antigravity-ide' }
		'node'        { 'app/bin/node' }
		'bun'         { 'app/bin/bun' }
		'lighthouse'  { 'app/bin/lighthouse' }
		'opencode'    { 'app/bin/opencode' }
		default       { throw 'Unknown update target.' }
	}
}

function Get-AgentsSoftwareName ([string]$Id) {

	switch ( $Id ) {
		'codex'       { 'Codex CLI' }
		'grok'        { 'Grok CLI' }
		'grok-build'  { 'Grok Build desktop' }
		'agy'         { 'Antigravity CLI' }
		'antigravity' { 'Antigravity IDE' }
		'node'        { 'Node.js' }
		'bun'         { 'Bun' }
		'lighthouse'  { 'Lighthouse' }
		'opencode'    { 'OpenCode CLI' }
		default       { throw 'Unknown software package.' }
	}
}

function Get-AgentsNodeArtifact {

	# Keep the CLI tools on the LTS major selected in the shipped lock.
	$defaults = Import-PowerShellDataFile -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'config\sandbox.psd1')
	$baseline = [version]($defaults.Software | Where-Object Name -ceq 'node').Version
	$pattern  = '\Av(' + $baseline.Major + '\.[0-9]{1,6}\.[0-9]{1,6})\z'
	$releases = Get-AgentsReleaseText 'https://nodejs.org/dist/index.json' | ConvertFrom-Json
	$latest   = $null

	foreach ( $entry in $releases ) {
		if ( $entry.version -cnotmatch $pattern -or -not $entry.lts -or $entry.files -cnotcontains 'linux-x64' ) { continue }
		$version = $Matches[1]
		Assert-AgentsStableVersion $version

		if ( -not $latest -or [version]$version -gt [version]$latest ) {
			$latest = $version
		}
	}

	if ( -not $latest ) { throw 'No compatible Node.js LTS release found.' }

	$base     = "https://nodejs.org/dist/v$latest"
	$name     = "node-v$latest-linux-x64.tar.xz"
	$checks   = Get-AgentsReleaseText "$base/SHASUMS256.txt"
	$pattern  = '(?m)^([a-f0-9]{64})[ \t]+' + [regex]::Escape($name) + '\r?$'
	$records  = [regex]::Matches($checks, $pattern)

	if ( $records.Count -ne 1 ) { throw 'Expected one Node.js Linux x64 SHA-256 checksum.' }

	return @{ Version = $latest; Url = "$base/$name"; Hash = $records[0].Groups[1].Value }
}

function Get-AgentsNpmArtifact ([ValidateSet('bun', 'lighthouse', 'opencode')][string]$Id) {

	$registry = 'https://registry.npmjs.org'
	$name = switch ( $Id ) {
		'bun'        { '@oven/bun-linux-x64-baseline' }
		'lighthouse' { 'lighthouse' }
		'opencode'   { '@opencode/cli-linux-x64-baseline' }
	}
	$metadata = Get-AgentsReleaseText ($registry + '/' + $name.Replace('/', '%2F') + '/latest') | ConvertFrom-Json
	$version  = [string]$metadata.version
	Assert-AgentsStableVersion $version
	if ( $Id -ceq 'opencode' ) {
		# Use the native binary only when the stable CLI explicitly pins this build.
		$cli = Get-AgentsReleaseText "$registry/@opencode%2Fcli/latest" | ConvertFrom-Json
		if ( $cli.name -cne '@opencode/cli' -or $version -cnotmatch '^2\.' -or
			$cli.version -cne $version -or $cli.optionalDependencies.$name -cne $version ) {
			throw 'OpenCode and its Linux package do not identify the same stable 2.x release. Try again later.'
		}
	}
	$archive  = $name.Split('/')[-1] + "-$version.tgz"
	$url      = "$registry/$name/-/$archive"

	if ( $metadata.name -cne $name -or $metadata.dist.tarball -cne $url -or
		$metadata.dist.integrity -cnotmatch '\Asha512-([a-zA-Z0-9+/]{86}==)\z' ) {
		throw "The $Id registry record does not match the expected package, archive or SHA-512."
	}
	$bytes = [Convert]::FromBase64String($Matches[1])

	if ( [Convert]::ToBase64String($bytes) -cne $Matches[1] ) { throw 'Invalid package integrity value.' }

	return @{ Version = $version; Url = $url; Hash = [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant() }
}

function Get-AgentsPublisherRelease {
	param([ValidateSet('codex', 'grok', 'grok-build', 'agy', 'antigravity', 'node', 'bun', 'lighthouse', 'opencode')][string] $Id)

	$release = @{ Version = ''; Published = $null; Artifacts = @(); IsPublisherTrustRequired = $false }

	switch ( $Id ) {
		{ $_ -cin 'node', 'bun', 'lighthouse', 'opencode' } {
			$npm               = $Id -cne 'node'
			$package           = if ( $npm ) { Get-AgentsNpmArtifact $Id } else { Get-AgentsNodeArtifact }
			$identity          = Read-AgentsArtifactIdentity $package.Url -DateOnly -RangeProbe:$npm
			$release.Version   = $package.Version
			$release.Published = $identity.Published
			$release.Artifacts = @(@{ Url = $package.Url; Hash = $package.Hash; Size = $identity.Size })
		}
		'codex' {
			$base = 'https://api.github.com/repos/openai/codex/releases/latest'
			$data = Get-AgentsReleaseText $base | ConvertFrom-Json

			if ( $data.draft -or $data.prerelease -or $data.tag_name -cnotmatch '^rust-v([0-9.]+)$' ) {
				throw 'Unexpected Codex release channel.'
			}
			$v = $Matches[1]
			Assert-AgentsStableVersion $v
			$release.Version   = $v
			$release.Published = ConvertTo-AgentsReleaseDate $data.published_at

			foreach ( $name in @("codex-npm-${v}.tgz", "codex-npm-linux-x64-${v}.tgz") ) {
				$asset = @($data.assets | Where-Object name -CEQ $name)
				$url   = "https://github.com/openai/codex/releases/download/rust-v$v/$name"

				if ( $asset.Count -ne 1 -or $asset[0].state -cne 'uploaded' -or
					$asset[0].browser_download_url -cne $url -or $asset[0].digest -cnotmatch '^sha256:([a-f0-9]{64})$' ) {
					throw 'A Codex Linux release asset or its SHA-256 is missing.'
				}
				$artifact = @{ Url = $url; Hash = $Matches[1] }
				if ( $asset[0].PSObject.Properties['size'] ) { $artifact.Size = [long]$asset[0].size }
				$release.Artifacts += $artifact
				$date = ConvertTo-AgentsReleaseDate $asset[0].updated_at

				if ( $date -gt $release.Published ) {
					$release.Published = $date
				}
			}
		}
		'agy' {
			$manifest = Get-AgentsReleaseText 'https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_amd64.json' | ConvertFrom-Json
			$v        = [string]$manifest.version
			Assert-AgentsStableVersion $v
			$pattern = '^https://storage\.googleapis\.com/antigravity-public/(antigravity-cli/' + [regex]::Escape($v) + '-[0-9]+/linux-x64/cli_linux_x64\.tar\.gz)$'

			if ( $manifest.url -cnotmatch $pattern ) {
				throw 'Unknown Antigravity CLI artifact location.'
			}
			$object = $Matches[1]

			if ( $manifest.sha512 -cnotmatch '^[0-9a-f]{128}$' ) {
				throw 'Antigravity CLI SHA-512 is missing.'
			}
			$metadata = Get-AgentsReleaseText ('https://storage.googleapis.com/storage/v1/b/antigravity-public/o/' + [uri]::EscapeDataString($object)) | ConvertFrom-Json

			if ( $metadata.name -cne $object -or $metadata.bucket -cne 'antigravity-public' ) {
				throw 'Antigravity CLI publication record does not match the archive.'
			}
			$release.Version   = $v
			$release.Published = ConvertTo-AgentsReleaseDate $metadata.updated
			$artifact = @{ Url = $manifest.url; Hash = $manifest.sha512 }
			if ( $metadata.PSObject.Properties['size'] ) { $artifact.Size = [long]$metadata.size }
			$release.Artifacts = @($artifact)
		}
		'grok' {
			$v = (Get-AgentsReleaseText 'https://x.ai/cli/stable').Trim()
			Assert-AgentsStableVersion $v
			$name   = "cli/grok-$v-linux-x86_64.gz"
			$bucket = 'grok-build-public-artifacts'
			$meta   = Get-AgentsReleaseText ("https://storage.googleapis.com/storage/v1/b/$bucket/o/" + [uri]::EscapeDataString($name)) | ConvertFrom-Json

			if ( $meta.bucket -cne $bucket -or $meta.name -cne $name -or $meta.generation -cnotmatch '^[1-9][0-9]{0,20}$' ) {
				throw 'Grok object does not match the stable Linux release.'
			}
			$url      = 'https://storage.googleapis.com/' + $bucket + '/' + $name + '?generation=' + $meta.generation
			$identity = Read-AgentsArtifactIdentity $url

			if ( $identity.Size -ne [long]$meta.size ) {
				throw 'Grok object size changed.'
			}
			$release.Version                  = $v
			$release.Published                = ConvertTo-AgentsReleaseDate $meta.updated
			$release.Artifacts                = @(@{ Url = $url; Hash = ''; ETag = $identity.ETag; Size = $identity.Size })
			$release.IsPublisherTrustRequired = $true
		}
		'grok-build' {
			$catalog  = Get-AgentsReleaseText 'https://downloads.cursor.com/aptrepo/dists/stable/main/binary-amd64/Packages'
			$packages = foreach ( $section in ($catalog -split '(?:\r?\n){2,}') ) {
				if ( $section -match '(?m)^Package: cursor\r?$' -and $section -match '(?m)^Architecture: amd64\r?$' -and
					$section -match '(?m)^Version: ([0-9.]+)-([0-9]{1,15})\r?$' ) {
					$v = $Matches[1]
					$revision = [long]$Matches[2]
					Assert-AgentsStableVersion $v
					[pscustomobject]@{ Version = [version]$v; Revision = $revision; Fields = $section }
				}
			}
			$best = $packages | Sort-Object Version,Revision -Descending | Select-Object -First 1

			if ( -not $best ) {
				throw 'Publisher catalog has no stable amd64 Grok Build package.'
			}
			$v    = $best.Version.ToString()
			$file = "pool/stable/c/cu/cursor_${v}_amd64.deb"

			if ( $best.Fields -cnotmatch '(?m)^Filename: ([^\r\n]+)\r?$' -or $Matches[1] -cne $file -or
				$best.Fields -cnotmatch '(?m)^SHA256: ([a-f0-9]{64})\r?$' ) {
				throw 'Publisher catalog is missing the expected Linux package or SHA-256.'
			}
			$digest            = $Matches[1]
			$url               = 'https://downloads.cursor.com/aptrepo/' + $file
			$identity          = Read-AgentsArtifactIdentity $url -DateOnly
			$release.Published = $identity.Published
			$release.Version   = $v
			$release.Artifacts = @(@{ Url = $url; Hash = $digest; Size = $identity.Size })
		}
		'antigravity' {
			$page = Get-AgentsReleaseText 'https://antigravity.google/releases'

			if ( $page -cnotmatch 'data-fallback-ide="([^"]+)"' ) {
				throw 'Antigravity IDE release list is unavailable.'
			}
			$entries = [Net.WebUtility]::HtmlDecode($Matches[1]) | ConvertFrom-Json
			$best    = $entries | Sort-Object { Assert-AgentsStableVersion $_.version; [version]$_.version } -Descending | Select-Object -First 1

			if ( -not $best -or $best.execution_id -cnotmatch '^[1-9][0-9]{0,20}$' ) {
				throw 'Antigravity IDE build identity is missing.'
			}
			$v                                = [string]$best.version
			$url                              = "https://dl.google.com/release2/j0qc3/antigravity/stable/$v-$($best.execution_id)/linux-x64/Antigravity%20IDE.tar.gz"
			$identity                         = Read-AgentsArtifactIdentity $url
			$release.Version                  = $v
			$release.Published                = $identity.Published
			$release.Artifacts                = @(@{ Url = $url; Hash = ''; ETag = $identity.ETag; Size = $identity.Size })
			$release.IsPublisherTrustRequired = $true
		}
	}
	Assert-AgentsStableVersion $release.Version

	return $release
}

function Get-AgentsUpdateReceipt ([string] $Id, [string] $OwnerId) {

	$path = Join-Path ([IO.Path]::GetDirectoryName((Get-AgentsOwnerPath))) ("software-update-$Id.json")

	if ( $OwnerId -and [IO.File]::Exists($path) ) {
		$record = [IO.File]::ReadAllText($path) | ConvertFrom-Json

		if ( $record.Owner -ceq $OwnerId ) {
			return $record
		}
	}
}

function Get-AgentsActiveUpdateTarget ([ValidateSet('codex', 'agy', 'grok', 'grok-build', 'antigravity', 'node', 'bun', 'lighthouse', 'opencode')][string] $Id) {

	# Recover an interrupted activation or a missing optional package receipt
	# from the active, root-owned launcher in the owned guest.
	$config        = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	$owner         = Get-AgentsOwner $config
	$info = New-AgentsProcessStartInfo
	# Compare the exact target written by activate(), even when the vendor's
	# executable inside that release is itself a symlink.
	$launcher                    = "/usr/local/bin/$Id"
	$probe                       = "if [ -L $launcher ] && [ -x $launcher ]; then exec /usr/bin/readlink -- $launcher; fi"
	$registrationId              = ([guid]$owner.Id).ToString('B')
	$info.Arguments              = '--distribution-id ' + $registrationId + ' -u agent --cd / --exec /bin/sh -c "' + $probe + '"'
	$info.RedirectStandardOutput = $true
	$info.RedirectStandardError  = $true
	$proc                        = [Diagnostics.Process]::Start($info)

	try {
		$stdout = $proc.StandardOutput.ReadToEndAsync()
		$stderr = $proc.StandardError.ReadToEndAsync()

		if ( -not $proc.WaitForExit(20000) ) {
			$proc.Kill()
			throw 'Checking the interrupted installation timed out.'
		}
		$message = $stderr.GetAwaiter().GetResult().Trim()

		if ( $proc.ExitCode -ne 0 ) {
			throw "Cannot inspect the application after interrupted installation. $message"
		}

		return $stdout.GetAwaiter().GetResult().Trim()
	} finally {
		$proc.Dispose()
	}
}

function Test-AgentsPendingActivation ($Record, [string] $Id) {

	if ( -not $Record -or -not $Record.PSObject.Properties['PendingVersion'] ) {
		return $false
	}

	Assert-AgentsStableVersion $Record.PendingVersion

	if ( $Record.Fingerprint -cnotmatch '^[a-f0-9]{64}$' ) {
		throw 'Invalid pending software update.'
	}
	$entry    = Get-AgentsUpdateEntry $Id
	$expected = "/opt/agentswsl-tools/updates/$Id-$($Record.PendingVersion)-$($Record.Fingerprint)/$entry"

	return (Get-AgentsActiveUpdateTarget $Id) -ceq $expected
}

function Get-AgentsReleaseAgeText ([timespan] $Age) {

	if ( $Age.Days -gt 0 ) {
		$days = if ( $Age.Days -eq 1 ) { '1 day' } else { "$($Age.Days) days" }

		if ( $Age.Hours -eq 0 ) {
			return $days
		}

		$hours = if ( $Age.Hours -eq 1 ) { '1 hour' } else { "$($Age.Hours) hours" }

		return "$days $hours"
	}

	if ( $Age.Hours -gt 1 ) {
		return "$($Age.Hours) hours"
	}

	if ( $Age.Hours -eq 1 ) {
		return '1 hour'
	}

	if ( $Age.Minutes -gt 1 ) {
		return "$($Age.Minutes) minutes"
	}

	if ( $Age.Minutes -eq 1 ) {
		return '1 minute'
	}

	return 'less than 1 minute'
}

function Get-AgentsReleaseFingerprint ([string] $Text) {

	$hasher = [Security.Cryptography.SHA256]::Create()

	try {
		return [BitConverter]::ToString($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))).Replace('-', '').ToLowerInvariant()
	} finally {
		$hasher.Dispose()
	}
}

function Test-AgentsDesktopInstalled ([string]$Protocol, [string[]]$PackageNames) {

	foreach ( $name in $PackageNames ) {
		try {
			$package = Get-AppxPackage -Name $name -ErrorAction Stop | Where-Object { $_.Name -eq $name -and $_.Status -eq 'Ok' } | Select-Object -First 1

			if ( $package ) {
				return $true
			}
		} catch { }
	}
	# Unpackaged clients may register a URL handler. An orphaned registry key
	# is common after uninstall, so verify its executable without running it.
	$handler = Get-ItemPropertyValue -LiteralPath ("Registry::HKEY_CLASSES_ROOT\$Protocol\shell\open\command") -Name '(default)' -ErrorAction SilentlyContinue

	if ( $handler -match '^\s*(?:"([^"]+\.exe)"|([^"]+?\.exe))(?:\s|$)' ) {
		$path = [Environment]::ExpandEnvironmentVariables(($Matches[1] + $Matches[2]))

		if ( [IO.Path]::GetFileName($path) -ieq ($Protocol + '.exe') -and [IO.Path]::IsPathRooted($path) -and [IO.File]::Exists($path) ) {
			return $true
		}
	}

	return ($Protocol -eq 'claude' -and [IO.File]::Exists((Join-Path $env:LOCALAPPDATA 'AnthropicClaude\claude.exe')))
}

function Get-AgentsInstalledWindowsSoftware {

	if ( Test-AgentsSshEditorAvailable 'grok-build' ) {
		'Grok Build (Windows)'
	}

	if ( Test-AgentsSshEditorAvailable 'vscode' ) {
		'VS Code (Windows)'
	}

	try {
		if ( Get-AgentsSshEditorExecutable -App t3 ) {
			'T3 Code (Windows)'
		}
	} catch { }

	try {
		if ( Get-AgentsNativeAntigravityExecutable ) {
			'Antigravity (Windows)'
		}
	} catch { }

	if ( Test-AgentsDesktopInstalled 'codex' @('OpenAI.Codex') ) {
		'Codex desktop (Windows)'
	}

	if ( Test-AgentsDesktopInstalled 'claude' @('Claude', 'Anthropic.Claude') ) {
		'Claude desktop (Windows)'
	}
}

function Get-AgentsRunningSoftwarePaths ($Config, $Owner, [switch]$StartGuest, [string[]]$Commands, [switch]$AfterGateUpgrade) {

	if ( Test-AgentsWorkerActive ) { return @{ State = 'Busy'; Paths = @() } }

	# Opening the Software tab must not start a stopped distro. An explicit
	# version check can start the registered guest to discover installed tools.
	if ( -not $StartGuest ) {
		$job = New-AgentsTelemetryJob

		try {
			if ( -not $job.Process.WaitForExit(10000) ) {
				throw 'WSL did not respond.'
			}

			if ( -not (Test-AgentsRunningInventory $job) ) {
				return @{ State = 'Stopped'; Paths = @() }
			}
		} finally {
			Close-AgentsWslReader $job
		}
	}

	# Check executable paths as the unprivileged user. No version command or
	# package script is executed, including for entries installed outside setup.
	if ( Test-AgentsWorkerActive ) {
		return @{ State = 'Busy'; Paths = @() }
	}

	if ( -not $PSBoundParameters.ContainsKey('Commands') ) {
		$Commands = @($Config.Software | ForEach-Object Path) + @('/usr/local/bin/grok-build', 'claude', 'opencode')
	}
	$probe    = Start-AgentsAppProbe $commands -RegistrationId $Owner.Id

	try {
		if ( -not $probe.InputTask.Wait(5000) ) {
			throw 'WSL did not read the inventory request.'
		}
		$probe.Process.StandardInput.Close()

		$completed = $probe.Process.WaitForExit(60000)

		if ( Test-AgentsWorkerActive ) { return @{ State = 'Busy'; Paths = @() } }

		if ( -not $completed -or $probe.Process.ExitCode -ne 0 ) {
			throw 'WSL inventory failed.'
		}
		$report = $probe.Output.GetAwaiter().GetResult() | ConvertFrom-Json -ErrorAction Stop

		if ( $report.available -isnot [array] ) {
			throw 'WSL returned an incomplete software inventory.'
		}

		# The startup inventory also upgrades an existing running workspace.
		if ( $report.PSObject.Properties['legacyGitGate'] -and $report.legacyGitGate -is [bool] -and $report.legacyGitGate ) {
			if ( $AfterGateUpgrade ) { throw 'The previous Git helper is still active after the workspace upgrade.' }
			Repair-AgentsGitGate $Owner -LegacyObserved -RunningOnly
			# A queued shutdown or toggle can change both the guest state and the reported setting.
			return Get-AgentsRunningSoftwarePaths $Config $Owner -Commands $Commands -AfterGateUpgrade
		}
		$gitRestricted = if ( $report.PSObject.Properties['gitRestricted'] ) { $report.gitRestricted }
		$paths = @($report.available)
		if ( $paths -ccontains 'opencode' -and $report.PSObject.Properties['managedOpenCode'] -and $report.managedOpenCode -eq $true ) {
			$paths += '/usr/local/bin/opencode'
		}
		return @{ State = 'Running'; Paths = $paths; GitRestricted = $gitRestricted }
	} finally {
		try {
			if ( -not $probe.Process.HasExited ) {
				$probe.Process.Kill()
			}
		} finally {
			$probe.Process.Dispose()
		}
	}
}

function Get-AgentsSoftwareInventory ([switch]$SkipGuest, [switch]$StartGuest) {

	$installed = @(Get-AgentsInstalledWindowsSoftware)
	$message   = ''
	$locations = @{}
	$state     = 'Unavailable'
	$ownerId   = ''
	$paths     = @()
	$cached    = $false
	$gitRestricted = $null

	try {
		$config  = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
		$owner   = Get-AgentsOwner $config
		$ownerId = $owner.Id
		$cache   = Join-Path ([IO.Path]::GetDirectoryName((Get-AgentsOwnerPath))) 'software-inventory.json'

		if ( $SkipGuest ) {
			$state = 'Busy'
		} else {
			$guest = Get-AgentsRunningSoftwarePaths $config $owner -StartGuest:$StartGuest
			$state = $guest.State
			$paths = @($guest.Paths)
			$gitRestricted = $guest['GitRestricted']
		}
	} catch {
		$message = 'Could not check installed Linux software. ' + $_.Exception.Message + ' Choose Check for updates to retry.'
	}

	if ( $state -eq 'Busy' ) {
		$message = 'Linux software will be checked when the WSL operation finishes.'
	} elseif ( $state -eq 'Stopped' ) {
		$message = 'The agents distro is stopped.'
	}

	if ( $ownerId ) {
		# A snapshot can identify publishers to check. Installation needs a live inventory.
		# Keep it separate from reusable settings and tied to the owned registration.
		try {
			$saved = if ( [IO.File]::Exists($cache) ) { [IO.File]::ReadAllText($cache) }

			if ( $state -eq 'Running' ) {
				$json = [ordered]@{ Owner = $ownerId; Paths = $paths; GitRestricted = $gitRestricted } | ConvertTo-Json -Compress

				if ( $saved -cne $json ) { Write-AgentsAtomicText $cache $json }
			} elseif ( $saved ) {
				$snapshot = $saved | ConvertFrom-Json -ErrorAction Stop

				if ( $snapshot.Owner -ceq $ownerId -and $snapshot.Paths -is [array] ) {
					$paths = $snapshot.Paths
					$cached = $true
					if ( $snapshot.PSObject.Properties['GitRestricted'] ) { $gitRestricted = $snapshot.GitRestricted }
				}
			}
		} catch {
			# A missing or unreadable cache does not invalidate a live result.
		}

		foreach ( $entry in $config.Software ) {
			$path = if ( $entry.Name -ceq 'grok-build' -and $paths -ccontains '/usr/local/bin/grok-build' ) { '/usr/local/bin/grok-build' } else { $entry.Path }

			if ( $paths -ccontains $path ) {
				$installed += $entry.Name
				$locations[$entry.Name] = $path
			}
		}

		if ( $paths -ccontains 'claude' ) {
			$installed += 'Claude Code'
		}

		if ( $paths -ccontains '/usr/local/bin/opencode' ) {
			$installed += 'opencode'
			$locations.opencode = '/usr/local/bin/opencode'
		} elseif ( $paths -ccontains 'opencode' ) {
			$installed += 'OpenCode (external)'
		}
	}

	return @{ Installed = $installed; Locations = $locations; Message = $message; GuestState = $state; GuestOwner = $ownerId; Cached = $cached; GitRestricted = $gitRestricted }
}

function Get-AgentsSoftwareUpdates {
	param([ValidateSet('codex', 'grok', 'grok-build', 'agy', 'antigravity', 'node', 'bun', 'lighthouse', 'opencode')][string[]] $Id =
			@('codex', 'grok', 'grok-build', 'agy', 'antigravity', 'node', 'bun', 'lighthouse'),
		[switch]$Offline, [switch]$ReportPublisherPhase, [switch]$FirstInstall)

	if ( $FirstInstall -and ($Id.Count -ne 1 -or $Id[0] -cne 'opencode') ) {
		throw 'Only OpenCode supports this optional installation.'
	}

	$defaults = Import-PowerShellDataFile -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'config\sandbox.psd1')
	$lock     = Import-PowerShellDataFile -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'config\AgentsWSL.Software.lock.psd1')
	# Optional tools have no setup pin. Their installed version comes only from a guest-specific receipt.
	$current  = @{ opencode = '0.0.0' }

	foreach ( $item in $defaults.Software ) {
		$current[$item.Name] = $item.Version
	}
	# An EXE or MSI update can precede guest setup. Use the last configured
	# runtime versions until repair refreshes them or an update receipt wins.
	$runtimes = @('node', 'bun', 'lighthouse')

	if ( @($Id | Where-Object { $_ -cin $runtimes }).Count ) {
		$path = Get-AgentsConfigPath

		if ( [IO.File]::Exists($path) ) {
			$config = Import-PowerShellDataFile -LiteralPath $path

			foreach ( $item in $config.Software ) {
				if ( $item.Name -cnotin $runtimes ) { continue }
				Assert-AgentsStableVersion $item.Version
				$current[$item.Name] = $item.Version
			}
		}
	}
	# The IDE's underlying editor reports a different version to the product release.
	$ideArchive = @($lock.Artifacts | Where-Object Id -eq 'antigravity')[0]

	if ( $ideArchive.Url -match '/stable/([0-9.]+)-[0-9]+/' ) {
		$current.antigravity = $Matches[1]
	}
	$ownerPath = Get-AgentsOwnerPath
	$ownerId   = if ( [IO.File]::Exists($ownerPath) ) { ([IO.File]::ReadAllText($ownerPath) | ConvertFrom-Json).Id } else { '' }

	# Finish all guest work before contacting publishers. The UI can cancel the network phase on exit or shutdown.
	$rows = foreach ( $key in $Id ) {
		$row = [ordered]@{ Id = $key; Name = Get-AgentsSoftwareName $key; Current = $current[$key]; Latest = ''; Status = 'Unavailable'; Message = ''; Artifacts = @()
			PublishedUtc = ''; AgeText = ''; IsRecent = $false; IsPublisherTrustRequired = $false; ReleaseToken = '' }

		try {
			$saved = if ( -not $FirstInstall ) { Get-AgentsUpdateReceipt $key $ownerId }

			if ( $saved ) {
				Assert-AgentsStableVersion $saved.Version

				if ( [version]$saved.Version -gt [version]$row.Current ) {
					$row.Current = $saved.Version
				}

				if ( -not $Offline -and (Test-AgentsPendingActivation $saved $key) -and [version]$saved.PendingVersion -gt [version]$row.Current ) {
					$row.Current = $saved.PendingVersion
				} elseif ( $Offline -and $saved.PSObject.Properties['PendingVersion'] ) {
					$row.Current = 'Unverified'
				}
			}
			if ( $key -ceq 'opencode' -and -not $FirstInstall -and $row.Current -ceq '0.0.0' ) {
				$row.Current = 'Unverified'
				if ( -not $Offline ) {
					$target = Get-AgentsActiveUpdateTarget $key
					if ( $target -cmatch '\A/opt/agentswsl-tools/updates/opencode-(2\.[0-9]+\.[0-9]+)-[0-9a-f]{64}/app/bin/opencode\z' ) {
						Assert-AgentsStableVersion $Matches[1]
						$row.Current = $Matches[1]
					}
				}
			}
		} catch {
			$row.Message = $_.Exception.Message
		}
		$row
	}

	if ( $ReportPublisherPhase ) {
		[Console]::WriteLine('publishers-only')
	}

	foreach ( $row in $rows ) {
		$key = $row.Id

		if ( $row.Message ) {
			[pscustomobject]$row
			continue
		}
		try {
			$r                            = Get-AgentsPublisherRelease $key
			$row.Latest                   = $r.Version
			$row.IsPublisherTrustRequired = $r.IsPublisherTrustRequired

			if ( $row.Current -ceq 'Unverified' ) {
				$row.Status  = 'Check installation'
				$row.Message = if ( $Offline ) {
					'The installed version will be verified when agents starts.'
				} else {
					'Could not verify the managed OpenCode installation. Check the Linux launcher and refresh Software.'
				}
				[pscustomobject]$row
				continue
			}

			if ( $null -ne $r.Published ) {
				$age = [datetimeoffset]::UtcNow - $r.Published

				if ( $age -lt [timespan]::Zero ) {
					throw 'The publisher timestamp is in the future. Check the system clock and check for updates again.'
				}
				$row.PublishedUtc = $r.Published.UtcDateTime.ToString('o', [cultureinfo]::InvariantCulture)
				$row.AgeText      = Get-AgentsReleaseAgeText $age
				$row.IsRecent     = $age.TotalHours -lt 72
			}

			if ( [version]$r.Version -le [version]$row.Current ) {
				$row.Status = 'Current'
				$row.Message = 'No newer stable release.'
			} else {
				# Bind the reviewed age and bytes to this offer even if the publisher
				# replaces an artifact without changing its version number.
				$fields = @($key, $r.Version, $row.PublishedUtc) + @($r.Artifacts | ForEach-Object {
					$_.Url; $_.Hash

					if ( $row.IsPublisherTrustRequired ) {
						$_.ETag
						[string]$_.Size
					}
				})
				$row.ReleaseToken = Get-AgentsReleaseFingerprint ($fields -join "`n")
				$row.Artifacts    = $r.Artifacts
				$row.Message      = 'The latest release or package update was published on ' + $r.Published.ToLocalTime().ToString('g') + '.'

				if ( $row.IsPublisherTrustRequired ) {
					$row.Message += ' The publisher provides this download over HTTPS without a SHA-256 or SHA-512 checksum. You can review and approve this release.'
				}

				if ( $row.IsRecent ) {
					$row.Message += ' We recommend waiting 72 hours after publication. You can install earlier.'
				}
				$row.Status = 'Available'
			}
		} catch {
			$row.Message = $_.Exception.Message
		}
		[pscustomobject]$row
	}
}

function Install-AgentsSoftwareUpdate {
	param([Parameter(Mandatory)][ValidateSet('codex', 'agy', 'grok', 'grok-build', 'antigravity', 'node', 'bun', 'lighthouse', 'opencode')][string] $Id,
		  [Parameter(Mandatory)][string] $Version,
		  [string] $ExpectedRelease, [switch] $AllowRecent, [switch] $AllowPublisherTrust, [switch] $ReportProgress, [switch] $FirstInstall)

	if ( $FirstInstall -and ($Id -cne 'opencode' -or -not $ExpectedRelease) ) {
		throw 'Review the OpenCode release before installation.'
	}
	Assert-AgentsStableVersion $Version
	$guard = Enter-AgentsWorker

	try {
		$config = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)

		if ( -not (Test-AgentsLaunchPolicy $config) ) {
			throw 'Open Folder access and review the verification status before updating software.'
		}
		$owner = Get-AgentsOwner $config
		Invoke-AgentsGuest ownership @($owner.Token)
		$path   = Join-Path ([IO.Path]::GetDirectoryName((Get-AgentsOwnerPath))) ("software-update-$Id.json")
		$record = Get-AgentsUpdateReceipt $Id $owner.Id

		if ( $record -and $record.PSObject.Properties['PendingVersion'] -and $record.PendingVersion -ceq $Version -and (Test-AgentsPendingActivation $record $Id) ) {
			# Completing bookkeeping for bytes already activated needs no publisher
			# download, even if a later release became current in the meantime.
			Write-AgentsAtomicText $path (@{ Owner = $owner.Id; Version = $Version } | ConvertTo-Json)

			return
		}

		$row = Get-AgentsSoftwareUpdates -Id $Id -FirstInstall:$FirstInstall

		if ( $row.Latest -cne $Version -or $row.Status -cne 'Available' ) {
			throw "Check for updates again. $($row.Message)"
		}

		if ( $ExpectedRelease -and $ExpectedRelease -cne $row.ReleaseToken ) {
			throw 'The publisher changed this release after you selected it. Check for updates and confirm the new release.'
		}

		if ( $row.IsRecent -and (-not $AllowRecent -or -not $ExpectedRelease) ) {
			throw 'This release is less than 72 hours old. Check for updates and confirm that you want to install it now.'
		}

		if ( $row.IsPublisherTrustRequired ) {
			if ( -not $AllowPublisherTrust -or -not $ExpectedRelease ) {
				throw 'Review this publisher download and approve the release before installing it.'
			}

			foreach ( $artifact in $row.Artifacts ) {
				$artifact.Hash = Read-AgentsArtifactIdentity $artifact.Url $artifact -ReportProgress:$ReportProgress
			}
		}
		$request    = @{
			Id = $Id; Version = $Version; Artifacts = $row.Artifacts
			ReportProgress = [bool]$ReportProgress; FirstInstall = [bool]$FirstInstall
		} | ConvertTo-Json -Depth 5 -Compress
		$data       = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($request))
		$scriptText = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\activate-agent-update.py'))

		if ( $Id -in @('grok-build', 'antigravity') ) {
			$desktop    = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\desktop-update.py'))
			$scriptText = $desktop + "`n" + $scriptText
		}
		$hashes      = @($row.Artifacts | ForEach-Object { $_.Hash }) -join ' '
		$fingerprint = Get-AgentsReleaseFingerprint $hashes
		$intent      = @{ Owner = $owner.Id; Version = $row.Current; PendingVersion = $Version; Fingerprint = $fingerprint }
		Write-AgentsAtomicText $path ($intent | ConvertTo-Json)
		Invoke-WslRoot ("set -eu`ncd /`n/usr/bin/python3 -I - '$data' <<'AGENTS_UPDATE_PY'`n" + $scriptText + "`nAGENTS_UPDATE_PY`n") -RegistrationId $owner.Id -ForwardDownloadProgress:$ReportProgress

		try {
			Write-AgentsAtomicText $path (@{ Owner = $owner.Id; Version = $Version } | ConvertTo-Json)
		} catch {
			throw "The update was activated. Check for updates to confirm its version. The local receipt could not be finalized: $($_.Exception.Message)"
		}
	} finally {
		$guard.ReleaseMutex()
		$guard.Dispose()
	}
}
