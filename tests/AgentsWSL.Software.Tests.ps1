$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Software.ps1')

function Assert ([bool]$Pass, [string]$Message) { if ( !$Pass ) { throw $Message } }

function Assert-Throws ([scriptblock]$Action, [string]$Message) {

	try {
		& $Action | Out-Null
	} catch {
		return
	}
	throw $Message
}
$fixture = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ('agentswsl-hash-' + [guid]::NewGuid().ToString('N'))))

try {
	$file         = Join-Path $fixture.FullName 'cache'
	$url          = 'https://example.invalid/fixture'
	$good         = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
	$script:body  = 'wrong'
	$script:calls = 0

	function Invoke-AgentsArtifactDownload($Url, $Partial) {

		$script:calls++
		[IO.File]::WriteAllText($Partial, $script:body, [Text.Encoding]::ASCII)

		if ( $script:body -eq 'partial' ) {
			throw 'Synthetic transfer interruption.'
		}
	}
	Assert-Throws { Save-AgentsVerifiedDownload $url $good $file } 'Incorrect SHA-256 accepted.'
	$script:body = 'partial'
	Assert-Throws { Save-AgentsVerifiedDownload $url $good $file } 'Interrupted transfer published.'
	Assert ($fixture.GetFiles().Length -eq 0) 'Failed transfer left a partial download.'
	$script:body = 'abc'
	[void](Save-AgentsVerifiedDownload $url $good $file)
	[void](Save-AgentsVerifiedDownload $url $good $file)
	Assert ($script:calls -eq 3) 'Verified artifact was unnecessarily downloaded again.'
	[IO.File]::WriteAllText($file, 'stale')
	[void](Save-AgentsVerifiedDownload $url $good $file)
	Assert ((Get-FileHash -LiteralPath $file).Hash -eq $good) 'Corrupt cache failed to recover.'
	Assert-Throws { Save-AgentsVerifiedDownload 'http://example.invalid/' $good $file } 'Plain HTTP accepted.'
	$config = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '..\config\sandbox.psd1')
	$lock   = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '..\config\AgentsWSL.Software.lock.psd1')
	$bash   = New-SoftwareBash $config
	$repair = New-SoftwareBash $config -RuntimesOnly
	$tools  = [regex]::Matches($repair, "(?m)^install_artifact '([^']+)'")
	Assert (($tools | ForEach-Object { $_.Groups[1].Value }) -join ',' -ceq 'node,bun,lighthouse') 'Runtime repair must install Node before Lighthouse and leave unrelated tools alone.'
	Assert ($repair -cmatch '(?m)^initialize_artifact_cache$' -and $repair -cnotmatch '(?m)^install_ubuntu ') 'Runtime repair must initialize the cache without reinstalling Ubuntu packages.'
	$helper = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\guest\activate-agent-update.py')).TrimEnd() -replace '\r\n', "`n"

	foreach ( $scriptText in $bash, $repair ) {
		Assert ($scriptText.Contains('cat > "$temp/activate-agent-update.py"') -and $scriptText.Contains($helper)) 'Missing shared archive validator.'
		Assert ($scriptText.IndexOf('AGENTS_UPDATE_PY') -lt $scriptText.IndexOf("install_artifact 'node'")) 'The installer attempted to run the archive validator before staging it.'
	}

	foreach ( $item in $lock.Artifacts ) {
		Assert ($bash.Contains($item.Hash) -and $bash.Contains($item.Url)) "Missing checksum for $($item.Id)."

		if ( $item.Id -in @('agy', 'codex', 'grok', 'grok-build', 'antigravity', 'node', 'bun', 'lighthouse') ) {
			$baseline = if ( $item.Id -eq 'antigravity' ) {
				[regex]::Match($item.Url, '/stable/([0-9.]+)-').Groups[1].Value
			} else { ($config.Software | Where-Object Name -eq $item.Id).Version }
			Assert ($baseline -and $bash.Contains("install_artifact '$($item.Id)' '$($item.Url)' '$($item.Hash)' '$baseline'")) "Repair omitted the managed baseline version for $($item.Id)."

			if ( $item.Id -cin 'node', 'bun', 'lighthouse' ) {
				Assert ($repair.Contains("install_artifact '$($item.Id)' '$($item.Url)' '$($item.Hash)' '$baseline'")) "Missing $($item.Id) runtime repair pin."
			}
		}
	}

	foreach ( $tool in $config.Software ) {
		if ( $tool.Method -eq 'apt' ) {
			Assert ($lock.Apt[$tool.Package] -ceq $tool.AptVersion) "Inconsistent pin for $($tool.Package)."
		}
	}
	Assert ($bash -notmatch '(?m)^\s*(?:/usr/bin/)?git\s') 'Provisioning invokes Git.'
	$config.Software[0].Version = 'unknown'
	Assert-Throws { New-SoftwareBash $config } 'Unrecognized software accepted.'
	Write-Output 'PASS  Software pins, verified cache, interruption, recovery, and generated installer.'
} finally {
	foreach ( $entry in $fixture.GetFiles() ) {
		$entry.Delete()
	}
	$fixture.Delete()
}
