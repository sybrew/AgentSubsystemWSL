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

# Exercise the launcher timer with an in-memory clock and a fake worker. No GUI or publisher is needed.
& {
	. (Join-Path $PSScriptRoot '..\app\AgentsWSL.SoftwareWindow.ps1')
	$script:softwareList = @{ Visible = $false; Items = @() }
	$script:checkUpdates = @{}
	$script:installUpdate = @{}
	$script:softwareNextCheckUtc = [datetime]::MinValue
	$script:quitting = $script:exitAfterSoftware = $script:softwareConfirming = $false
	$script:softwareJob = $script:softwareBatch = $script:softwareDeferredAction = $null
	$script:softwareCheckWasOnline = $script:softwareCheckAwaitingInventory = $false
	$script:vmObserved = 'Unknown'
	$script:scheduledCalls = [Collections.Generic.List[string]]::new()
	$script:guestBusy = $true
	function Test-UiSoftwareGuestBusy { $script:guestBusy }
	function Set-UiStatus {}
	function Set-UiSoftwareFailure { throw 'Fixture worker could not start.' }
	function Start-UiSoftwareProcess ([string]$Arguments) {
		$script:scheduledCalls.Add($Arguments)
		return @{}
	}

	$launch = [datetime]::new(2026, 1, 2, 15, 0, 0, [DateTimeKind]::Utc)
	Update-UiScheduledSoftwareCheck $launch
	Assert ($script:scheduledCalls.Count -eq 0) 'A folder change must postpone the launch check.'
	$script:guestBusy = $false
	Update-UiScheduledSoftwareCheck $launch
	Assert ($script:scheduledCalls.Count -eq 1 -and $script:scheduledCalls[0] -match '-Action Check -Background$') 'Hidden startup must send one passive publisher check.'
	$script:softwareJob = $null
	Update-UiScheduledSoftwareCheck ($launch.AddHours(24).AddSeconds(-1))
	Assert ($script:scheduledCalls.Count -eq 1) 'Cached publisher results expired before 24 hours.'
	$script:softwareConfirming = $true
	Update-UiScheduledSoftwareCheck ($launch.AddHours(24))
	Assert ($script:scheduledCalls.Count -eq 1) 'An automatic check must wait for an operator confirming an install.'
	$script:softwareConfirming = $false
	Update-UiScheduledSoftwareCheck ($launch.AddHours(24))
	Update-UiScheduledSoftwareCheck ($launch.AddHours(60))
	Assert ($script:scheduledCalls.Count -eq 2) 'The deadline must start a single worker, including across sleep or a pending check.'
	$script:softwareJob = $null
	Start-UiSoftwareCheck -Now ($launch.AddHours(60))
	Assert ($script:scheduledCalls.Count -eq 3 -and $script:scheduledCalls[2] -notmatch '-Background') 'An explicit check must replace the daily deadline and retain normal guest discovery.'
	$script:softwareJob = $null
	Update-UiScheduledSoftwareCheck ($launch.AddHours(83))
	Assert ($script:scheduledCalls.Count -eq 3) 'A manual refresh did not satisfy the automatic check.'
	$script:softwareCheckAwaitingInventory = $true
	Update-UiScheduledSoftwareCheck ($launch.AddHours(83))
	$script:vmObserved = 'Online'
	Update-UiScheduledSoftwareCheck ($launch.AddHours(83))
	Assert ($script:scheduledCalls.Count -eq 4 -and -not $script:softwareCheckAwaitingInventory) 'The first live workspace should complete a check that found no offline inventory.'

	$row = [pscustomobject]@{ Status = 'Available'; PublishedUtc = $launch.ToString('o'); IsRecent = $true; AgeText = '71 hours'
		Message = 'Published. We recommend waiting 72 hours after publication. You can install earlier.'; ReleaseToken = 'fixture' }
	$item = @{ Tag = $row; SubItems = @(@{}, @{}, @{}, @{ Text = '' }) }
	$script:softwareList.Items = @($item)
	Update-UiSoftwareAges ($launch.AddHours(72))
	Assert ($row.AgeText -ceq '3 days' -and -not $row.IsRecent -and $item.SubItems[3].Text -ceq 'Available (3 days old)' -and
		$row.Message -ceq 'Published.' -and $row.ReleaseToken -ceq 'fixture') 'A cached release must cross the age threshold locally while retaining its reviewed identity.'

	# Home uses the same reviewed release and worker protocol, even before a Software row exists.
	$script:softwareAgentIds = @('opencode', 'codex')
	$script:softwareJob = $null
	$script:probeStarts = 0
	$script:confirmed = $false
	$script:errors = 0
	function Refresh-UiHomeApps {}
	function Update-UiSoftwareExitAction {}
	function Stop-UiAppProbe {}
	function Start-UiAppCheck { $script:probeStarts++ }
	function Set-UiUpdateSelection {}
	function Show-UiError { $script:errors++ }
	function Confirm-UiSoftwareUpdates ($Entries, [switch]$FirstInstall) {
		Assert ($FirstInstall -and $Entries[0].Id -ceq 'opencode') 'Unexpected Home installation offer.'
		return $script:confirmed
	}
	$entry = [pscustomobject]@{
		Id = 'opencode'; Status = 'Available'; Latest = '2.1.0'; AgeText = '1 day'; IsRecent = $true; ReleaseToken = 'd' * 64
	}
	$report = @{ Rows = @($entry) }
	Start-UiOpenCodeInstall
	Assert ($script:scheduledCalls[-1] -match '-Action OpenCodeCheck$') 'Home installation must check the release first.'
	Assert-Throws { Start-UiOpenCodeInstall } 'Two Home installs started at once.'
	$check = $script:softwareJob
	$script:softwareJob = $null
	Complete-UiOpenCodeInstall $check $report ''
	Assert (-not $script:softwareJob -and -not $script:softwareConfirming) 'Canceling the install started a download.'
	$script:confirmed = $true
	$entry.Id = 'codex'
	Complete-UiOpenCodeInstall $check $report ''
	Assert ($script:errors -eq 1 -and -not $script:softwareJob) 'A different tool was accepted for Home installation.'
	$entry.Id = 'opencode'
	Complete-UiOpenCodeInstall $check $report ''
	Assert ($script:scheduledCalls[-1] -cmatch '-Action OpenCodeInstall -Id opencode -Version 2\.1\.0 -ExpectedRelease d{64} -AllowRecent$') 'Home did not install exactly the reviewed release.'
	$installJob = $script:softwareJob
	$script:softwareJob = $null
	Complete-UiOpenCodeInstall $installJob @{ Rows = @() } ''
	Assert ($script:errors -eq 1 -and $script:probeStarts -eq 1 -and $script:softwareNextCheckUtc -eq [datetime]::MinValue) 'An OpenCode install must refresh Home and invalidate the Software cache.'
}
$temp = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ('agentswsl-releases-' + [guid]::NewGuid().ToString('N'))))

& {
	. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Apply.ps1')
	$script:DistroName = 'fixture'
	function Start-AgentsPipeProcess ($Info) {
		# Stand in for wsl.exe. Read the script, emit a partial byte count and close the pipe.
		$source = "[void][Console]::In.ReadToEnd(); 'download 42 100'; 'unrelated output'; 'download broken'; 'download 100 100'"
		$Info.FileName  = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
		$Info.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($source))
		$Info.RedirectStandardInput = $true
		return [Diagnostics.Process]::Start($Info)
	}
	$previous = [Console]::Out
	$capture = [IO.StringWriter]::new()
	try {
		[Console]::SetOut($capture)
		Invoke-WslRoot '# inert test input' -ForwardDownloadProgress -TimeoutSeconds 10
	} finally {
		[Console]::SetOut($previous)
		$capture.Dispose()
	}
	Assert (($capture.ToString().Trim() -split '\r?\n' -join '|') -ceq 'download 42 100|download 100 100') 'The guest pipe must forward only download byte records and finish at EOF.'
}

function Get-AgentsOwnerPath { Join-Path $temp.FullName 'owner.json' }

function Get-AgentsConfigPath { Join-Path $PSScriptRoot '..\config\sandbox.psd1' }

function Test-AgentsLaunchPolicy ($Config) { $script:verified }

function Get-AgentsOwner ($Config) { @{ Id = 'fixture'; Token = 'token' } }

function Get-AgentsActiveUpdateTarget ($Id) { return $script:activeTarget }

function Enter-AgentsWorker { return (New-Object Threading.Mutex($true)) }

function Invoke-AgentsGuest ($Action, $Values) {

	Assert ($Action -ceq 'ownership' -and @($Values)[0] -ceq 'token') 'Ownership was not verified.'
	$script:ownershipChecked = $true
}

function Invoke-WslRoot ($Bash, $RegistrationId, [switch]$ForwardDownloadProgress) {

	Assert $script:ownershipChecked 'Installation started before checking ownership.'
	Assert ($RegistrationId -ceq 'fixture') 'Installation should target the verified distribution registration.'
	Assert ($Bash -match '/usr/bin/python3 -I - ''([A-Za-z0-9+/=]+)''') 'Missing installer request.'
	$spec = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json
	Assert ($spec.ReportProgress -eq [bool]$ForwardDownloadProgress) 'Guest byte reporting must agree with the worker pipe mode.'

	if ( $spec.Id -ceq 'codex' ) {
		Assert ($spec.Version -ceq $script:v -and $spec.Artifacts.Count -eq 2) 'Installer received the wrong Codex assets.'
		$executable = 'app/bin/codex.js'
	} elseif ( $spec.Id -ceq 'agy' ) {
		Assert ($spec.Id -ceq 'agy' -and $spec.Version -ceq '2.0.0' -and $spec.Artifacts.Count -eq 1) 'Installer received the wrong Antigravity assets.'
		$executable = 'app/antigravity'
	} elseif ( $spec.Id -cin 'node', 'bun', 'lighthouse', 'opencode' ) {
		if ( $spec.Id -ceq 'opencode' ) {
			Assert ($spec.FirstInstall -eq ($spec.Version -ceq '2.1.0')) 'An OpenCode update was confused with an initial installation.'
		}
		$expected = if ( $spec.Id -ceq 'node' ) { 'e' * 64 } else { 'ab' * 64 }
		Assert ($spec.Artifacts.Count -eq 1 -and $spec.Artifacts[0].Size -eq 999 -and $spec.Artifacts[0].Hash -ceq $expected) 'Altered runtime download request.'
		$executable = "app/bin/$($spec.Id)"
	} else {
		Assert ($spec.Id -cin @('grok', 'grok-build', 'antigravity') -and $spec.Artifacts.Count -eq 1 -and $spec.Artifacts[0].Hash -cmatch '^[0-9a-f]{64}$') 'Incomplete desktop or Grok CLI update request.'
		$executable = Get-AgentsUpdateEntry $spec.Id
	}
	$script:installs++

	if ( $script:interrupted ) {
		throw 'Fixture download interruption.'
	}
	$intent = [IO.File]::ReadAllText((Join-Path $temp.FullName ("software-update-$($spec.Id).json"))) | ConvertFrom-Json
	Assert ($intent.Fingerprint.Length -eq 64 -and $intent.PendingVersion -ceq $spec.Version) 'Guest ran before the recovery record was durable.'
	$script:activeTarget = "/opt/agentswsl-tools/updates/$($spec.Id)-$($spec.Version)-$($intent.Fingerprint)/$executable"
}

function Write-AgentsAtomicText ($Path, $Text) {

	if ( $script:receiptFailure -and $Text -notmatch 'PendingVersion' ) {
		throw 'Fixture host receipt write failure.'
	}
	[IO.File]::WriteAllText($Path, $Text)
}

function Get-AgentsReleaseText ($Url) {
	switch -Wildcard ($Url) {
		'https://nodejs.org/dist/index.json' {
			return (@(
				@{ version = 'v24.999.0'; lts = 'Other'; files = @('linux-x64') }
				@{ version = 'v22.999.4-rc.1'; lts = 'LTS'; files = @('linux-x64') }
				@{ version = 'v22.999.3'; lts = $false; files = @('linux-x64') }
				@{ version = 'v22.999.2'; lts = 'LTS'; files = @('linux-arm64') }
				@{ version = 'v22.998.1'; lts = 'LTS'; files = @('linux-x64') }
				@{ version = 'v22.999.1'; lts = 'LTS'; files = @('linux-x64') }
				@{ version = 'v22.999.0'; lts = 'LTS'; files = @('linux-x64') }
			) | ConvertTo-Json -Depth 3)
		}
		'https://nodejs.org/dist/v22.999.1/SHASUMS256.txt' {
			return "$('e' * 64)  node-v22.999.1-linux-x64.tar.xz"
		}
		'https://registry.npmjs.org/*/latest' {
			$name = $Url.Split('/')[3].Replace('%2F', '/')
			if ( $name -ceq '@opencode/cli' ) {
				return (@{ name = $name; version = $cliVersion; optionalDependencies = @{ '@opencode/cli-linux-x64-baseline' = $cliPin } } | ConvertTo-Json)
			}
			$version = if ( $name -ceq '@opencode/cli-linux-x64-baseline' ) { $cliVersion } else { '99.1.0' }
			$file = $name.Split('/')[-1] + "-$version.tgz"
			$dist = @{
				tarball   = "https://registry.npmjs.org/$name/-/$file"
				integrity = 'sha512-' + [Convert]::ToBase64String([byte[]](@(171) * 64))
			}
			return (@{ name = $name; version = $version; dist = $dist } | ConvertTo-Json)
		}
		'*openai/codex/releases/latest' {
			$assets = foreach ( $name in @("codex-npm-$script:v.tgz", "codex-npm-linux-x64-$script:v.tgz") ) {
				@{ state = 'uploaded'; name = $name; updated_at = $script:assetDate; digest = "sha256:$script:hash"; size = 123;
					browser_download_url = "https://github.com/openai/codex/releases/download/rust-v$script:v/$name" }
			}

			return (@{ draft = $false; prerelease = $script:pre; tag_name = "rust-v$script:v"; published_at = $script:published; assets = @($assets) } | ConvertTo-Json -Depth 4)
		}
		'*linux_amd64.json' {
			return (@{ version = '2.0.0'; url = 'https://storage.googleapis.com/antigravity-public/antigravity-cli/2.0.0-123/linux-x64/cli_linux_x64.tar.gz'; sha512 = ('a' * 128) } | ConvertTo-Json)
		}
		'*storage/v1/b/antigravity-public/o/*' {
			return (@{ name = 'antigravity-cli/2.0.0-123/linux-x64/cli_linux_x64.tar.gz'; bucket = 'antigravity-public'; updated = $script:assetDate; size = '123' } | ConvertTo-Json)
		}
		'*/cli/stable' {
		if ( $script:networkFailure ) {
			throw 'Offline'
		}
		return '1.0.99'
	}
		'*/b/grok-build-public-artifacts/o/*' {
		return (@{ name = 'cli/grok-1.0.99-linux-x86_64.gz'; bucket = 'grok-build-public-artifacts'; updated = $script:assetDate; generation = '123'; size = 999 } | ConvertTo-Json)
	}
		'*/Packages' {
		return "Package: cursor`nArchitecture: amd64`nVersion: 3.40.2-123`nFilename: pool/stable/c/cu/cursor_3.40.2_amd64.deb`nSHA256: $('c' * 64)`n`nPackage: cursor`nArchitecture: arm64`nVersion: 9.0.0-123"
	}
		'*/releases' {
		return '<div data-fallback-antigravity="[]" data-fallback-ide="[{&quot;version&quot;:&quot;2.10.0&quot;,&quot;execution_id&quot;:&quot;12345&quot;}]">'
	}
		default {
		throw "Unrecognized feed: $Url"
	}
	}
}

function Read-AgentsArtifactIdentity ($Url, $Expected, [switch]$DateOnly, [switch]$ReportProgress, [switch]$RangeProbe) {

	if ( $Url -clike 'https://registry.npmjs.org/*' ) {
		Assert ($RangeProbe -and $DateOnly) 'Use a range probe to recover the npm archive size.'
	}

	if ( $Expected ) {
		Assert ($Expected.ETag -ceq $script:ETag -and $Expected.Size -eq 999) 'Download was not bound to the approved bytes.'
		$script:trustDownloads++

		return ('d' * 64)
	}

	return @{ Published = (ConvertTo-AgentsReleaseDate $script:assetDate); Size = 999; ETag = $script:ETag }
}

try {
	& {
		$script:desktopPackages = @()
		$script:desktopHandler  = '"' + (Join-Path $temp.FullName 'codex.exe') + '" "%1"'

		function Get-AppxPackage ($Name) { $script:desktopPackages }

		function Get-ItemPropertyValue { $script:desktopHandler }
		Assert (-not (Test-AgentsDesktopInstalled 'codex' @('OpenAI.Codex'))) 'An orphan protocol handler counted as an installed app.'
		[IO.File]::WriteAllText((Join-Path $temp.FullName 'codex.exe'), 'fixture')
		Assert (Test-AgentsDesktopInstalled 'codex' @('OpenAI.Codex')) 'An installed unpackaged desktop executable was omitted.'
		$script:desktopHandler  = 'unrelated.exe "%1"'
		$script:desktopPackages = @([pscustomobject]@{ Name = 'OpenAI.Codex.Runtime'; Status = 'Ok' })
		Assert (-not (Test-AgentsDesktopInstalled 'codex' @('OpenAI.Codex'))) 'A runtime dependency was shown as the desktop app.'
		$script:desktopPackages = @([pscustomobject]@{ Name = 'OpenAI.Codex'; Status = 'Ok' })
		Assert (Test-AgentsDesktopInstalled 'codex' @('OpenAI.Codex')) 'A registered desktop package was omitted.'
	}
	& {
		$script:guestRunning   = $false
		$script:busy           = $false
		$script:verified       = $true
		$script:receiptFailure = $false
		$script:inventoryLists = 0
		$script:inventoryOwner = [guid]::NewGuid().ToString('B')
		[IO.File]::WriteAllText((Get-AgentsOwnerPath), (@{ Id = $script:inventoryOwner } | ConvertTo-Json))

		function Get-AgentsOwner ($Config) { @{ Id = $script:inventoryOwner; Token = 'token' } }

		function Test-AgentsSshEditorAvailable ($App) { $App -ceq 'vscode' }
		function Test-AgentsDesktopInstalled { return $false }
		function Get-AgentsNativeAntigravityExecutable { throw 'Fixture missing.' }
		function Get-AgentsSshEditorExecutable ($App) {
			if ( $App -ceq 't3' -and $script:t3Installed ) { return 'T3.exe' }
			throw 'Fixture missing.'
		}
		$script:t3Installed = $true
		Assert (@(Get-AgentsInstalledWindowsSoftware) -ccontains 'T3 Code (Windows)') 'T3 Code was missing from Windows inventory.'
		$script:t3Installed = $false

		function Test-AgentsWorkerActive { $script:busy }

		function New-AgentsTelemetryJob {

			$script:inventoryLists++
			$process = [pscustomobject]@{}
			$process | Add-Member ScriptMethod WaitForExit { param($timeout) $true }

			return @{ Process = $process }
		}

		function Close-AgentsWslReader ($job) { }

		function Test-AgentsRunningInventory ($job) { $script:guestRunning }

		function Start-AgentsAppProbe { throw 'Unexpected guest probe.' }
		$state = Get-AgentsSoftwareInventory -SkipGuest
		Assert ($state.GuestState -ceq 'Busy' -and $script:inventoryLists -eq 0 -and $state.Installed.Count -eq 1) 'A scheduled WSL restart must return a partial Windows inventory without probing Linux.'
		$state = Get-AgentsSoftwareInventory
		Assert ($state.GuestState -ceq 'Stopped' -and -not $state.Cached -and $state.Installed.Count -eq 1 -and $state.Message) 'Passive discovery should report a stopped distro without probing it or presenting setup pins as installed.'
		$script:guestRunning = $script:busy = $true
		$state               = Get-AgentsSoftwareInventory
		Assert ($state.GuestState -ceq 'Busy' -and $state.Installed.Count -eq 1 -and $state.Message) 'A busy distro was probed during a sandbox update.'

		$script:busy         = $false
		$script:guestRunning = $false
		$script:probePaths   = @()
		$script:managedOpenCode = $false

		function Start-AgentsAppProbe ($Commands, $RegistrationId) {
			Assert ([guid]$RegistrationId -eq [guid]$script:inventoryOwner) 'The inventory targeted a different distro.'
			$script:probePaths = @($Commands)
			$process = [pscustomobject]@{ StandardInput = [IO.StringWriter]::new(); ExitCode = 0; HasExited = $true }
			$process | Add-Member ScriptMethod WaitForExit { param($timeout) $true }
			$process | Add-Member ScriptMethod Dispose { $this.StandardInput.Dispose() }
			$output = [Threading.Tasks.TaskCompletionSource[string]]::new()
			$output.SetResult((@{
				available = @('/usr/bin/curl', '/usr/local/bin/grok-build', 'claude', 'opencode')
				profileIssues = @{}
				managedOpenCode = $script:managedOpenCode
			} | ConvertTo-Json))
			return @{ Process = $process; InputTask = [Threading.Tasks.Task]::FromResult($true); Output = $output.Task }
		}
		$state = Get-AgentsSoftwareInventory -StartGuest
		Assert ($state.GuestState -ceq 'Running' -and $script:probePaths -ccontains '/usr/bin/curl' -and
			$script:probePaths -ccontains '/usr/local/bin/grok-build' -and $script:probePaths -ccontains 'claude') 'An explicit check must discover managed dependencies and optional apps in the owned guest.'
		Assert ($state.Installed -ccontains 'VS Code (Windows)' -and $state.Installed -ccontains 'curl' -and
			$state.Installed -ccontains 'Claude Code' -and $state.Installed -cnotcontains 'codex' -and
			$state.Locations['grok-build'] -ceq '/usr/local/bin/grok-build') 'The actual probe response must preserve verified executable paths, including Linux dependencies and externally updated apps.'

		Assert ($script:probePaths -ccontains 'opencode' -and $state.Installed -ccontains 'OpenCode (external)' -and
			$state.Installed -cnotcontains 'opencode') 'An external OpenCode must never be treated as managed.'
		$script:managedOpenCode = $true
		$state = Get-AgentsSoftwareInventory -StartGuest
		Assert ($state.Installed -ccontains 'opencode' -and $state.Locations['opencode'] -ceq '/usr/local/bin/opencode' -and
			$state.Installed -cnotcontains 'OpenCode (external)') 'The managed OpenCode CLI must be eligible for version checks.'

		function Start-AgentsAppProbe { throw 'Fixture transport interruption.' }
		$script:guestRunning = $true
		$state = Get-AgentsSoftwareInventory
		Assert ($state.GuestState -ceq 'Unavailable' -and $state.Cached -and $state.Message -and
			$state.Installed -ccontains 'VS Code (Windows)' -and $state.Installed -ccontains 'curl') 'An interrupted Linux probe should retain the last confirmed Linux inventory and identify it as stale.'

		$state = Get-AgentsSoftwareInventory -SkipGuest
		Assert ($state.GuestState -ceq 'Busy' -and $state.Installed -ccontains 'curl' -and
			$state.Locations['grok-build'] -ceq '/usr/local/bin/grok-build') 'A fresh worker needs the last confirmed executable paths while WSL applies folder changes.'
		$script:inventoryOwner = [guid]::NewGuid().ToString('B')
		[IO.File]::WriteAllText((Get-AgentsOwnerPath), (@{ Id = $script:inventoryOwner } | ConvertTo-Json))
		$state = Get-AgentsSoftwareInventory -SkipGuest
		Assert (-not $state.Cached -and $state.Installed -cnotcontains 'curl' -and $state.Installed -cnotcontains 'Claude Code') 'A replacement distro must not inherit the previous software inventory.'
	}
	# Launch the unmodified worker through the same WinPS -File boundary as the UI.
	# Fixture modules keep the installer, Windows inventory and publisher calls local to this test.
	$worker = Join-Path $temp.FullName 'AgentsWSL.UpdateWorker.ps1'
	[IO.File]::Copy((Join-Path $PSScriptRoot '..\app\AgentsWSL.UpdateWorker.ps1'), $worker)
	[IO.File]::WriteAllText((Join-Path $temp.FullName 'AgentsWSL.Portable.ps1'), "function Get-AgentsConfigPath { Join-Path `$PSScriptRoot 'fixture.psd1' }")
	[IO.File]::WriteAllText((Join-Path $temp.FullName 'AgentsWSL.Apply.ps1'), @'
function Install-AgentsSoftwareUpdate {
    param($Id,$Version,$ExpectedRelease,[switch]$AllowRecent,[switch]$AllowPublisherTrust,[switch]$FirstInstall)
    $call = @{Id=$Id; Version=$Version; Token=$ExpectedRelease; Allowed=$AllowRecent.IsPresent; Trusted=$AllowPublisherTrust.IsPresent; First=$FirstInstall.IsPresent}
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'worker-call.json'),($call | ConvertTo-Json -Compress))
}
'@)
	$engine = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
	$token  = 'abcd' * 16

	foreach ( $confirmed in @($true, $false) ) {
		$workerArgs = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $worker, '-Action', 'Install', '-Id', 'codex', '-Version', '1.2.3', '-ExpectedRelease', $token)

		if ( $confirmed ) {
			$workerArgs += '-AllowRecent'
		} else {
			$workerArgs += '-AllowPublisherTrust'
		}
		$reply = & $engine @workerArgs
		Assert ($LASTEXITCODE -eq 0 -and ($reply | ConvertFrom-Json).Message -ceq 'Updated codex to 1.2.3.') 'Worker failed to return an install report.'
		$observed = [IO.File]::ReadAllText((Join-Path $temp.FullName 'worker-call.json')) | ConvertFrom-Json
		Assert ($observed.Id -ceq 'codex' -and $observed.Version -ceq '1.2.3' -and $observed.Token -ceq $token -and $observed.Allowed -eq $confirmed -and $observed.Trusted -ne $confirmed) 'Worker changed the selected version, offer, or independent confirmations across the process boundary.'
	}
foreach ( $module in 'NativeIDE', 'SshEditors', 'AppLauncher', 'Telemetry', 'WorkspacePower' ) {
		[IO.File]::WriteAllText((Join-Path $temp.FullName "AgentsWSL.$module.ps1"), '')
	}
	[IO.File]::AppendAllText((Join-Path $temp.FullName 'AgentsWSL.Apply.ps1'), @'

function Get-AgentsSoftwareInventory( [switch]$SkipGuest, [switch]$StartGuest ) {
    if ($SkipGuest) { return @{ Installed = @('curl','codex','VS Code (Windows)'); GuestState = 'Busy'; Cached = $true; Message = 'Waiting for WSL.' } }
    $fixture = Join-Path $PSScriptRoot 'offline.txt'
    if ([IO.File]::Exists($fixture)) {
        if ($StartGuest) { throw 'Cached check started WSL.' }
        return @{ Installed = @('codex','curl'); GuestState = [IO.File]::ReadAllText($fixture); Cached = $true; Message = 'Linux offline.' }
    }
    if (-not $StartGuest) { return @{ Installed = @('VS Code (Windows)'); GuestState = 'Stopped'; Cached = $false; Message = 'WSL stopped.' } }
    return @{ Installed = @('curl','codex','VS Code (Windows)','node','bun','lighthouse','opencode','T3 Code (Windows)'); GuestState = 'Running'; Cached = $false; Message = '' }
}
function Get-AgentsSoftwareUpdates( [string[]]$Id, [switch]$Offline, [switch]$ReportPublisherPhase, [switch]$FirstInstall ) {
    if ($FirstInstall -and $Id.Count -eq 1 -and $Id[0] -ceq 'opencode') { return [pscustomobject]@{ Id = 'opencode'; Latest = '2.1.0' } }
    $expected = if ($Offline) { 'codex' } else { 'codex,node,bun,lighthouse,opencode' }
    if (($Id -join ',') -cne $expected) { throw 'Unexpected release lookup.' }
    if ($ReportPublisherPhase) { [Console]::WriteLine('publishers-only') }
    if ($Offline) { return [pscustomobject]@{ Id = 'codex'; Status = 'Current'; Latest = '4.1.0' } }
    [pscustomobject]@{ Id = 'codex'; Status = 'Unavailable'; Message = 'Publisher unavailable.' }
    foreach ($tool in $Id[1..4]) { [pscustomobject]@{ Id = $tool; Status = 'Current' } }
}
'@)
	$workerArgs = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $worker)
	$initial = (& $engine @workerArgs -Action OpenCodeCheck) | ConvertFrom-Json
	Assert ($LASTEXITCODE -eq 0 -and $initial.Rows.Count -eq 1 -and $initial.Rows[0].Latest -ceq '2.1.0') 'Home must check only the requested OpenCode release.'
	$null = & $engine @workerArgs -Action OpenCodeInstall -Id opencode -Version 2.1.0 -ExpectedRelease $token
	$observed = [IO.File]::ReadAllText((Join-Path $temp.FullName 'worker-call.json')) | ConvertFrom-Json
	Assert ($LASTEXITCODE -eq 0 -and $observed.First -and $observed.Id -ceq 'opencode' -and $observed.Token -ceq $token) 'Worker lost the reviewed optional installation.'
	$passive = (& $engine @workerArgs -Action Inventory) | ConvertFrom-Json
	Assert ($LASTEXITCODE -eq 0 -and $passive.Inventory.GuestState -ceq 'Stopped' -and -not $passive.Rows.Count) 'A passive Software tab visit should neither wake WSL nor query publishers.'
	$automatic = (& $engine @workerArgs -Action Check -Background) | ConvertFrom-Json
	Assert ($LASTEXITCODE -eq 0 -and $automatic.Inventory.GuestState -ceq 'Stopped' -and -not $automatic.Rows.Count) 'An automatic check with no inventory must wait for the guest to start.'
	$blocked = (& $engine @workerArgs -Action Check -SkipGuest) | ConvertFrom-Json
	Assert ($LASTEXITCODE -eq 0 -and $blocked.Inventory.GuestState -ceq 'Busy' -and $blocked.Message -and -not $blocked.Rows.Count) 'A blocked version check should report the deferral through the worker protocol.'
	$checked = (& $engine @workerArgs -Action Check) | ConvertFrom-Json
	Assert ($LASTEXITCODE -eq 0 -and $checked.Inventory.GuestState -ceq 'Running' -and
		$checked.Inventory.Installed -ccontains 'curl' -and ($checked.Rows.Id -join ',') -ceq 'codex,node,bun,lighthouse,opencode' -and
		$checked.Rows[0].Status -ceq 'Unavailable' -and $checked.Rows[0].Message -ceq 'Publisher unavailable.') 'An explicit click should inventory installed software and preserve the publisher error on its package.'
	foreach ( $guestState in 'Stopped', 'Unavailable' ) {
		[IO.File]::WriteAllText((Join-Path $temp.FullName 'offline.txt'), $guestState)
		$offline = (& $engine @workerArgs -Action Check) | ConvertFrom-Json
		Assert ($LASTEXITCODE -eq 0 -and $offline.Inventory.GuestState -ceq $guestState -and $offline.Rows.Count -eq 1 -and
			$offline.Rows[0].Latest -ceq '4.1.0' -and $offline.Message -match 'last Linux inventory') 'Cached package discovery should check publishers without starting the guest.'
		$lines = @(& $engine @workerArgs -Action Check -Background)
		$automatic = $lines[-1] | ConvertFrom-Json
		Assert ($LASTEXITCODE -eq 0 -and $lines.Count -eq 2 -and $lines[0] -ceq 'publishers-only' -and
			$automatic.Rows.Count -eq 1 -and $automatic.Rows[0].Latest -ceq '4.1.0') 'The scheduled check should mark the publisher phase and query only installed tools from the saved offline inventory.'
	}
	[IO.File]::WriteAllText((Get-AgentsOwnerPath), '{"Id":"fixture"}')
	$script:v              = '0.901.0'
	$script:published      = [datetimeoffset]::UtcNow.AddDays(-10).ToString('o')
	$script:assetDate      = [datetimeoffset]::UtcNow.AddHours(-72).ToString('o')
	$script:hash           = 'a' * 64
	$script:networkFailure = $script:pre = $script:interrupted = $script:ownershipChecked = $script:receiptFailure = $false
	$script:activeTarget   = '/opt/fixture/old/bin/codex.js'
	$script:installs       = 0
	$script:trustDownloads = 0
	$script:ETag           = '"fixture"'
	$script:verified       = $true
	& {
		$events = [IO.StringWriter]::new()
		function Get-AgentsUpdateReceipt ($Id) {
			$events.WriteLine('inventory ' + $Id)
			return [pscustomobject]@{ Version = '0.0.1' }
		}
		function Get-AgentsPublisherRelease ($Id) {
			$events.WriteLine('publisher ' + $Id)
			throw 'Fixture feed offline.'
		}
		$previous = [Console]::Out
		try {
			[Console]::SetOut($events)
			$null = Get-AgentsSoftwareUpdates -Id codex,agy -ReportPublisherPhase
		} finally {
			[Console]::SetOut($previous)
		}
		Assert (($events.ToString().Trim() -split '\r?\n' -join '|') -ceq 'inventory codex|inventory agy|publishers-only|publisher codex|publisher agy') 'The worker must finish all guest inspections before signaling a cancellable publisher lookup.'
		$events.Dispose()
	}
	$rows                  = @(Get-AgentsSoftwareUpdates)
	Assert ($rows.Count -eq 8) 'Expected five agent tools and three web development tools.'
	Assert ($rows[5].Name -ceq 'Node.js' -and $rows[5].Latest -ceq '22.999.1') 'Node must stay on the highest compatible LTS patch on Linux x64.'
	Assert ($rows[6].Name -ceq 'Bun' -and $rows[6].Artifacts[0].Url -ceq 'https://registry.npmjs.org/@oven/bun-linux-x64-baseline/-/bun-linux-x64-baseline-99.1.0.tgz') 'Incorrect Bun architecture or registry package.'
	Assert ($rows[7].Name -ceq 'Lighthouse' -and $rows[7].Latest -ceq '99.1.0') 'Missing Lighthouse release.'

	foreach ( $tool in $rows[5..7] ) {
		Assert ($tool.Status -ceq 'Available' -and $tool.AgeText -ceq '3 days' -and -not $tool.IsPublisherTrustRequired) "Unexpected age or trust for $($tool.Name)."
	}
	& {
		function Get-AgentsConfigPath { Join-Path $temp.FullName 'previous-setup.psd1' }
		[IO.File]::WriteAllText((Get-AgentsConfigPath), "@{ Software = @(@{ Name = 'node'; Version = '22.1.0' }) }")
		$beforeRepair = Get-AgentsSoftwareUpdates -Id node
		Assert ($beforeRepair.Current -ceq '22.1.0' -and $beforeRepair.Status -ceq 'Available') 'Updating Windows alone must not advance the configured Node.js version.'
		function Get-AgentsUpdateReceipt { [pscustomobject]@{ Version = '22.999.1' } }
		$afterUpdate = Get-AgentsSoftwareUpdates -Id node
		Assert ($afterUpdate.Current -ceq '22.999.1' -and $afterUpdate.Status -ceq 'Current') 'The last verified runtime update must take precedence over setup.'
	}
	& {
		function Get-AgentsReleaseText ($Url) {
			if ( $Url -like '*/index.json' ) { return '[{"version":"v22.999.1","lts":"LTS","files":["linux-x64"]}]' }
			return "$('e' * 64)  node-v22.999.1-linux-arm64.tar.xz"
		}
		Assert-Throws { Get-AgentsNodeArtifact } 'Accepted another architecture checksum.'
	}
	& {
		$source = Get-AgentsReleaseText 'https://registry.npmjs.org/lighthouse/latest'
		function Get-AgentsReleaseText { return $modified }

		foreach ( $modified in $source.Replace('sha512-', 'sha1-'), $source.Replace('registry.npmjs.org', 'example.invalid'), $source.Replace('99.1.0', '99.1.0-rc.2') ) {
			Assert-Throws { Get-AgentsNpmArtifact lighthouse } 'Accepted an unsafe or unstable npm release.'
		}
	}
	Assert ($rows[0].Status -ceq 'Available' -and $rows[3].Status -ceq 'Available' -and -not $rows[0].IsRecent -and $rows[0].AgeText -ceq '3 days') '72-hour recommendation boundary or age text is wrong.'
	Assert ($rows[1].Status -ceq 'Available' -and $rows[2].Latest -ceq '3.40.2' -and $rows[1].IsPublisherTrustRequired -and
		$rows[4].IsPublisherTrustRequired -and -not $rows[2].IsPublisherTrustRequired) 'Publisher trust classification or CPU filtering failed.'
	Assert ($rows[4].Current -ceq '2.9.0' -and $rows[4].Latest -ceq '2.10.0') 'IDE and editor version schemes were mixed.'
	$script:assetDate = [datetimeoffset]::UtcNow.AddHours(-71).ToString('o')
	$recent           = Get-AgentsSoftwareUpdates -Id codex
	Assert ($recent.Status -ceq 'Available' -and $recent.IsRecent -and $recent.AgeText -ceq '2 days 23 hours' -and $recent.ReleaseToken -cmatch '^[0-9a-f]{64}$') 'A recent verified release cannot be selected with its age.'
	Assert ($recent.Message -like '*recommend waiting*' -and $recent.Artifacts.Count -eq 2) 'Recent release omitted the guidance or verified assets.'
	Assert-Throws { Install-AgentsSoftwareUpdate codex $script:v -ExpectedRelease $recent.ReleaseToken } 'A recent release started without explicit confirmation.'
	Assert-Throws { Install-AgentsSoftwareUpdate codex $script:v -AllowRecent } 'Recent confirmation was not bound to a specific release.'
	$script:hash = 'c' * 64
	Assert-Throws { Install-AgentsSoftwareUpdate codex $script:v -AllowRecent -ExpectedRelease $recent.ReleaseToken } 'A replaced asset kept a stale confirmation.'
	$script:hash      = 'a' * 64
	$script:assetDate = [datetimeoffset]::UtcNow.AddHours(-3).ToString('o')
	Assert-Throws { Install-AgentsSoftwareUpdate codex $script:v -AllowRecent -ExpectedRelease $recent.ReleaseToken } 'A changed publication timestamp kept a stale confirmation.'
	$script:assetDate = [datetimeoffset]::UtcNow.AddDays(1).ToString('o')
	Assert ((Get-AgentsSoftwareUpdates -Id codex).Status -ceq 'Unavailable') 'A future publication timestamp reported a valid age.'
	$script:assetDate = 'unknown'
	Assert ((Get-AgentsSoftwareUpdates -Id agy).Status -ceq 'Unavailable') 'Missing publisher date was accepted.'
	$script:assetDate = $script:published
	$script:pre       = $true
	Assert ((Get-AgentsSoftwareUpdates -Id codex).Status -ceq 'Unavailable') 'Prerelease accepted.'
	$script:pre  = $false
	$script:hash = 'abc'
	Assert ((Get-AgentsSoftwareUpdates -Id codex).Status -ceq 'Unavailable') 'Incomplete digest accepted.'
	$script:hash           = 'b' * 64
	$script:networkFailure = $true
	$rows                  = @(Get-AgentsSoftwareUpdates)
	Assert ($rows[1].Status -ceq 'Unavailable' -and $rows[2].Status -ceq 'Available') 'One failed provider prevented the rest from reporting.'
	$script:verified = $false
	Assert-Throws { Install-AgentsSoftwareUpdate codex $script:v } 'Unverified distro accepted.'
	$script:verified = $true
	Assert-Throws { Install-AgentsSoftwareUpdate codex '0.900.0' } 'Release changed since check was accepted.'
	Assert ($script:installs -eq 0) 'Ineligible install reached the distro.'
	$script:interrupted = $true
	Assert-Throws { Install-AgentsSoftwareUpdate codex $script:v } 'Failed guest install reported success.'
	Assert ((Get-AgentsSoftwareUpdates -Id codex).Status -ceq 'Available') 'Interrupted install wrote a success receipt.'
	$offlinePending = & {
		function Get-AgentsActiveUpdateTarget { throw 'Offline check tried to start the guest.' }
		Get-AgentsSoftwareUpdates -Id codex -Offline
	}
	Assert ($offlinePending.Latest -ceq $script:v -and $offlinePending.Current -ceq 'Unverified' -and
		$offlinePending.Status -ceq 'Check installation' -and -not $offlinePending.ReleaseToken) 'An offline check with an interrupted installation should look up the publisher without asserting the installed version.'
	$script:activeTarget = ''
	Assert ((Get-AgentsSoftwareUpdates -Id codex).Status -ceq 'Available') 'A missing executable prevented retrying the pending update.'
	$script:interrupted    = $false
	$script:receiptFailure = $true
	Assert-Throws { Install-AgentsSoftwareUpdate codex $script:v } 'Host receipt write failure was hidden.'
	Assert ((Get-AgentsSoftwareUpdates -Id codex).Status -ceq 'Current') 'Guest switch was lost after a Windows receipt write failure.'
	$script:receiptFailure = $false
	$savedVersion          = $script:v
	$script:v              = '0.902.0'
	$calls                 = $script:installs
	Install-AgentsSoftwareUpdate codex $savedVersion
	$recovered = Get-AgentsUpdateReceipt codex 'fixture'
	Assert ($recovered.Version -ceq $savedVersion -and -not $recovered.PSObject.Properties['PendingVersion'] -and $script:installs -eq $calls) 'Recovering a previously activated version performed another install.'
	$script:assetDate = [datetimeoffset]::UtcNow.AddMinutes(-1).ToString('o')

	foreach ( $id in @('codex', 'agy') ) {
		$young  = Get-AgentsSoftwareUpdates -Id $id
		$before = $script:installs
		Assert ($young.Status -ceq 'Available' -and $young.AgeText -ceq '1 minute') 'Missing age for a newly published release.'
		Assert (@($young.Artifacts | Where-Object { $_.Size -ne 123 }).Count -eq 0) 'Publisher artifact sizes did not reach the download plan.'
		Install-AgentsSoftwareUpdate $id $young.Latest -AllowRecent -ExpectedRelease $young.ReleaseToken -ReportProgress
		$again = Get-AgentsSoftwareUpdates -Id $id
		Assert ($script:installs -eq $before + 1 -and $again.Status -ceq 'Current' -and $again.AgeText -ceq '1 minute' -and -not $again.ReleaseToken) 'A confirmed recent release did not finish and refresh to Current.'
	}
	$script:networkFailure = $false

	foreach ( $id in @('grok', 'antigravity', 'grok-build', 'node', 'bun', 'lighthouse') ) {
		$offer = Get-AgentsSoftwareUpdates -Id $id

		if ( $offer.IsPublisherTrustRequired ) {
			$before = $script:trustDownloads
			Assert-Throws { Install-AgentsSoftwareUpdate $id $offer.Latest -AllowRecent -ExpectedRelease $offer.ReleaseToken } 'Missing per-release publisher trust approval was accepted.'
			$script:ETag = '"new-representation"'
			Assert-Throws { Install-AgentsSoftwareUpdate $id $offer.Latest -AllowRecent -ExpectedRelease $offer.ReleaseToken -AllowPublisherTrust } 'Changed publisher ETag accepted.'
			Assert ($script:trustDownloads -eq $before) 'Unapproved publisher bytes were downloaded.'
			$script:ETag = '"fixture"'
			$offer       = Get-AgentsSoftwareUpdates -Id $id
		}
		Install-AgentsSoftwareUpdate $id $offer.Latest -AllowRecent -AllowPublisherTrust:([bool]$offer.IsPublisherTrustRequired) -ExpectedRelease $offer.ReleaseToken
		Assert ((Get-AgentsSoftwareUpdates -Id $id).Status -ceq 'Current') 'Linux application activation was not recorded.'
	}
	& {
		$cliVersion = $cliPin = '1.0.0'
		Assert-Throws { Get-AgentsNpmArtifact opencode } 'Accepted the legacy OpenCode channel.'
		$cliVersion = '2.1.0'
		Assert-Throws { Get-AgentsNpmArtifact opencode } 'Accepted mismatching OpenCode CLI and platform package versions.'
		$cliPin = $cliVersion
		Assert-Throws { Get-AgentsSoftwareUpdates -Id bun -FirstInstall } 'A setup dependency accepted the optional installation path.'
		$missing = Get-AgentsSoftwareUpdates -Id opencode
		Assert ($missing.Status -ceq 'Check installation' -and $missing.Message -notmatch 'when agents starts') 'A foreign launcher offered an update or a misleading retry.'
		& {
			function Get-AgentsActiveUpdateTarget { throw 'Offline recovery started WSL.' }
			Assert ((Get-AgentsSoftwareUpdates -Id opencode -Offline).Current -ceq 'Unverified') 'An offline check tried to recover the OpenCode launcher.'
		}
		& {
			function Get-AgentsActiveUpdateTarget { return '/opt/agentswsl-tools/updates/opencode-2.0.1-' + ('a' * 64) + '/app/bin/opencode' }
			$recovered = Get-AgentsSoftwareUpdates -Id opencode
			Assert ($recovered.Current -ceq '2.0.1' -and $recovered.Status -ceq 'Available') 'The managed OpenCode launcher could not recover a lost local receipt.'
		}
		$offer = Get-AgentsSoftwareUpdates -Id opencode -FirstInstall
		Assert ($offer.Status -ceq 'Available' -and $offer.Artifacts[0].Url -ceq 'https://registry.npmjs.org/@opencode/cli-linux-x64-baseline/-/cli-linux-x64-baseline-2.1.0.tgz') 'Incorrect OpenCode CLI package.'
		Assert-Throws { Install-AgentsSoftwareUpdate opencode $cliVersion -FirstInstall -AllowRecent } 'Unreviewed OpenCode first install accepted.'
		Install-AgentsSoftwareUpdate opencode $cliVersion -FirstInstall -ExpectedRelease $offer.ReleaseToken -AllowRecent
		Assert ((Get-AgentsSoftwareUpdates -Id opencode).Status -ceq 'Current') 'OpenCode install receipt not applied.'
		$cliVersion = $cliPin = '2.1.1'
		$update = Get-AgentsSoftwareUpdates -Id opencode
		Assert ($update.Current -ceq '2.1.0' -and $update.Latest -ceq '2.1.1') 'Missing OpenCode update.'
		Install-AgentsSoftwareUpdate opencode $cliVersion -ExpectedRelease $update.ReleaseToken -AllowRecent
		Assert ((Get-AgentsSoftwareUpdates -Id opencode).Status -ceq 'Current') 'OpenCode update receipt not applied.'
	}
	$script:v = $savedVersion
	[IO.File]::WriteAllText((Get-AgentsOwnerPath), '{"Id":"other"}')
	Assert ((Get-AgentsSoftwareUpdates -Id codex).Status -ceq 'Available') 'Unrelated distro inherited the receipt.'
	Write-Output 'PASS  Nine software feeds, optional install, publication age, digest, failure isolation, ownership, recheck and retry.'
} finally {
	foreach ( $entry in $temp.GetFiles() ) {
		$entry.Delete()
	}
	$temp.Delete()
}
