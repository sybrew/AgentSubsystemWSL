# Default release checks run locally without provisioning WSL or changing the user's settings.
[CmdletBinding()]
param(
	[switch] $IncludeDesktop,
	[switch] $SkipWsl,
	[switch] $ListOnly,
	[ValidateRange(1, 16)]
	[int] $MaxParallel = [Math]::Max(1, [Math]::Min(8, [Environment]::ProcessorCount - 2))
)
$ErrorActionPreference = 'Stop'
$engine                = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$failed                = New-Object System.Collections.Generic.List[string]
$suites                = @(
	@{ Name = 'Application icons'; Desktop = $false; File = 'AgentsWSL.Icons.Tests.ps1'; Args = @() }
	@{ Name = 'About layout'; Desktop = $false; File = 'AgentsWSL.AboutLayout.Tests.ps1'; Args = @() }
	@{ Name = 'Services layout'; Desktop = $false; File = 'AgentsWSL.ServicesWindow.Tests.ps1'; Args = @() }
	@{ Name = 'Service requests'; Desktop = $false; File = 'AgentsWSL.Services.Tests.ps1'; Args = @() }
	@{ Name = 'Exclusions layout'; Desktop = $false; File = 'AgentsWSL.ExclusionsWindow.Tests.ps1'; Args = @() }
	@{ Name = 'Instructions layout'; Desktop = $false; File = 'AgentsWSL.InstructionsWindow.Tests.ps1'; Args = @() }
	@{ Name = 'Windows Forms'; Desktop = $true; File = '..\AgentsWSL.ps1'; Args = @('-SelfTest') }
	@{ Name = 'Tab navigation and paint'; Desktop = $true; File = 'AgentsWSL.TabNavigation.Tests.ps1'; Args = @() }
	@{ Name = 'Native scrollbars'; Desktop = $true; File = 'AgentsWSL.Scrollbars.Tests.ps1'; Args = @() }
	@{ Name = 'Validation dialog layout'; Desktop = $true; File = 'AgentsWSL.ValidationDialogs.Tests.ps1'; Args = @() }
	@{ Name = 'Native folder picker'; Desktop = $true; File = 'AgentsWSL.FolderDialog.Tests.ps1'; Args = @() }
	@{ Name = 'Windows folder path policy'; Desktop = $false; File = 'AgentsWSL.FolderPath.Tests.ps1'; Args = @() }
	@{ Name = 'Volume-bound shares and inbox'; Desktop = $false; File = 'AgentsWSL.Volume.Tests.ps1'; Args = @() }
	@{ Name = 'Exclusion notifications'; Desktop = $false; File = 'AgentsWSL.ExclusionWatcher.Tests.ps1'; Args = @() }
	@{ Name = 'Native exclusion index'; Desktop = $false; File = 'AgentsWSL.ExclusionIndex.Tests.ps1'; Args = @() }
	@{ Name = 'Exclusion journal'; Desktop = $false; File = 'AgentsWSL.ExclusionCache.Tests.ps1'; Args = @() }
	@{ Name = 'Exclusion bridge'; Desktop = $false; File = 'AgentsWSL.ExclusionBridge.Tests.ps1'; Args = @() }
	@{ Name = 'Exclusion monitor'; Desktop = $false; File = 'AgentsWSL.Exclusions.Tests.ps1'; Args = @() }
	@{ Name = 'WSL environment isolation'; Desktop = $false; File = 'AgentsWSL.WslEnvironment.Tests.ps1'; Args = @() }
	@{ Name = 'Native window placement'; Desktop = $true; File = 'AgentsWSL.WindowPlacement.Tests.ps1'; Args = @() }
	@{ Name = 'Window status row'; Desktop = $true; File = 'AgentsWSL.StatusRow.Tests.ps1'; Args = @() }
	@{ Name = 'Error diagnostics'; Desktop = $false; File = 'AgentsWSL.Diagnostics.Tests.ps1'; Args = @() }
	@{ Name = 'Home app shortcuts'; Desktop = $false; File = 'AgentsWSL.Apps.Tests.ps1'; Args = @() }
	@{ Name = 'Home layout'; Desktop = $false; File = 'AgentsWSL.HomeLayout.Tests.ps1'; Args = @() }
	@{ Name = 'Desktop connection restrictions'; Desktop = $false; File = 'AgentsWSL.ClientAccess.Tests.ps1'; Args = @() }
	@{ Name = 'Codex editor preferences'; Desktop = $false; File = 'AgentsWSL.CodexPreferences.Tests.ps1'; Args = @() }
	@{ Name = 'VS Code links'; Desktop = $false; File = 'AgentsWSL.EditorTarget.Tests.ps1'; Args = @() }
	@{ Name = 'Named workspace settings'; Desktop = $false; File = 'AgentsWSL.Workspaces.Tests.ps1'; Args = @() }
	@{ Name = 'Windows permission inheritance'; Desktop = $false; File = 'AgentsWSL.AgentPermissions.Tests.ps1'; Args = @() }
	@{ Name = 'Workspace manager'; Desktop = $true; File = 'AgentsWSL.WorkspaceDialog.Tests.ps1'; Args = @() }
	@{ Name = 'Workspace launches'; Desktop = $false; File = 'AgentsWSL.WorkspaceLaunch.Tests.ps1'; Args = @() }
	@{ Name = 'Home power menu'; Desktop = $true; File = 'AgentsWSL.HomePowerMenu.Tests.ps1'; Args = @() }
	@{ Name = 'Workspace power operations'; Desktop = $false; File = 'AgentsWSL.WorkspacePower.Tests.ps1'; Args = @() }
	@{ Name = 'Workspace power feedback'; Desktop = $false; File = 'AgentsWSL.WorkspacePowerWindow.Tests.ps1'; Args = @() }
	@{ Name = 'Headless agents distro'; Desktop = $false; File = 'AgentsWSL.Headless.Tests.ps1'; Args = @() }
	@{ Name = 'Git command preference'; Desktop = $false; File = 'AgentsWSL.GitPolicy.Tests.ps1'; Args = @() }
	@{ Name = 'Explorer folder menus'; Desktop = $true; File = 'AgentsWSL.ExplorerMenu.Tests.ps1'; Args = @() }
	@{ Name = 'Explorer shell menu visibility'; Desktop = $false; File = 'AgentsWSL.ExplorerShell.Tests.ps1'; Args = @() }
	@{ Name = 'Explorer folder launches'; Desktop = $false; File = 'AgentsWSL.ExplorerLaunch.Tests.ps1'; Args = @() }
	@{ Name = 'Explorer share dialog'; Desktop = $true; File = 'AgentsWSL.ExplorerShareDialog.Tests.ps1'; Args = @() }
	@{ Name = 'Modern Explorer registration'; Desktop = $false; File = 'AgentsWSL.ModernMenu.Tests.ps1'; Args = @() }
	@{ Name = 'Guest launch readiness'; Desktop = $false; File = 'AgentsWSL.Readiness.Tests.ps1'; Args = @() }
	@{ Name = 'WSL telemetry'; Desktop = $false; File = 'AgentsWSL.Telemetry.Tests.ps1'; Args = @() }
	@{ Name = 'WSL resource charts'; Desktop = $false; File = 'AgentsWSL.ResourceCharts.Tests.ps1'; Args = @() }
	@{ Name = 'Native IDE profile'; Desktop = $false; File = 'AgentsWSL.NativeIDE.Tests.ps1'; Args = @() }
	@{ Name = 'Native SSH editors'; Desktop = $false; File = 'AgentsWSL.SshEditors.Tests.ps1'; Args = @() }
	@{ Name = 'Codex desktop SSH'; Desktop = $false; File = 'AgentsWSL.SshCodex.Tests.ps1'; Args = @() }
	@{ Name = 'SSH key isolation'; Desktop = $false; File = 'AgentsWSL.SshKeys.Tests.ps1'; Args = @() }
	@{ Name = 'SSH pipe encoding and transport'; Desktop = $false; File = 'AgentsWSL.SshPipes.Tests.ps1'; Args = @() }
	@{ Name = 'Mount policy and recovery'; Desktop = $false; File = 'AgentsWSL.Apply.Tests.ps1'; Args = @() }
	@{ Name = 'Portable package'; Desktop = $false; File = 'AgentsWSL.Portable.Tests.ps1'; Args = @() }
	@{ Name = 'Installer integrity'; Desktop = $false; File = 'AgentsWSL.Software.Tests.ps1'; Args = @() }
	@{ Name = 'Software updates'; Desktop = $false; File = 'AgentsWSL.Updates.Tests.ps1'; Args = @() }
	@{ Name = 'Software list order'; Desktop = $false; File = 'AgentsWSL.SoftwareOrder.Tests.ps1'; Args = @() }
)

# Only explicitly non-interactive fixtures may run while someone is working.
$deferred = @($suites | Where-Object { $_['Desktop'] -ne $false })

if ( -not $IncludeDesktop ) {
	$suites = @($suites | Where-Object { $_['Desktop'] -eq $false })
}

if ( $ListOnly ) {
	$suites | ForEach-Object { $_.File }
	return
}

if ( -not $IncludeDesktop ) {
	Write-Output ("PENDING  $($deferred.Count) desktop suites may take keyboard focus. " + ($deferred.Name -join ', '))
	Write-Output 'Before release, ask for permission to take focus and rerun with -IncludeDesktop.'
}

# Windows Forms tests share a desktop. Let only one own keyboard focus and
# dialogs at a time. Every suite retains its own STA process, types and mocks.
$clock   = [Diagnostics.Stopwatch]::StartNew()
$pending = [Collections.Generic.List[object]]::new()
$active  = [Collections.Generic.List[object]]::new()

foreach ( $suite in $suites ) {
	$pending.Add($suite)
}

function Start-OfflineSuite ($Suite) {

	$path = Join-Path $PSScriptRoot $Suite.File
	$argsText = '-NoProfile -ExecutionPolicy Bypass -STA -File "{0}" {1}' -f $path, ($Suite.Args -join ' ')
	$start = [Diagnostics.ProcessStartInfo]::new($engine, $argsText)
	$start.UseShellExecute        = $false
	$start.CreateNoWindow         = $true
	$start.RedirectStandardOutput = $true
	$start.RedirectStandardError  = $true
	$Suite.Started = $clock.Elapsed
	$Suite.Process = [Diagnostics.Process]::Start($start)
	$active.Add($Suite)
	# Drain both pipes concurrently. A failing suite may fill either buffer.
	$Suite.Output = $Suite.Process.StandardOutput.ReadToEndAsync()
	$Suite.Errors = $Suite.Process.StandardError.ReadToEndAsync()
}

Write-Output "Running $($suites.Count) PowerShell suites with up to $MaxParallel processes."

try {
	while ( $pending.Count -or $active.Count ) {
		$desktopBusy = @($active | Where-Object { $_['Desktop'] -ne $false }).Count -gt 0

		for ( $i = 0; $i -lt $pending.Count -and $active.Count -lt $MaxParallel; ) {
			$suite = $pending[$i]

			if ( $suite['Desktop'] -ne $false -and $desktopBusy ) {
				++$i
				continue
			}
			$pending.RemoveAt($i)
			Write-Output ("Testing " + $suite.Name)
			Start-OfflineSuite $suite
			if ( $suite['Desktop'] -ne $false ) { $desktopBusy = $true }
		}

		# Emit each result as a block so failures are readable in a shared log.
		$finished = @($active | Where-Object { $_.Process.HasExited })

		if ( -not $finished.Count ) {
			[void]$active[0].Process.WaitForExit(50)
			continue
		}

		foreach ( $suite in $finished ) {
			$elapsed = ($clock.Elapsed - $suite.Started).TotalSeconds
			Write-Output ('{0} ({1:N1} s)' -f $suite.Name, $elapsed)

			foreach ( $pipe in $suite.Output, $suite.Errors ) {
				$text = $pipe.GetAwaiter().GetResult().TrimEnd()
				if ( $text ) { Write-Output $text }
			}

			if ( $suite.Process.ExitCode -ne 0 ) { $failed.Add($suite.Name) }
			$suite.Process.Dispose()
			[void]$active.Remove($suite)
		}
	}
} finally {
	foreach ( $suite in $active ) {
		try {
			if ( -not $suite.Process.HasExited ) { $suite.Process.Kill() }
		} finally {
			$suite.Process.Dispose()
		}
	}
}

$python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$pythonReady = $false

if ( $python -and $python.Source -notlike '*\Microsoft\WindowsApps\python.exe' ) {
	& $python.Source -I -B -c 'import sys; sys.exit(int(sys.version_info < (3, 11)))'
	$pythonReady = $LASTEXITCODE -eq 0
}

function Get-TestDistributionId {

	# Never fall back to the default distro or a different install named agents.
	$root = Split-Path -Parent $PSScriptRoot
	. (Join-Path $root 'app\AgentsWSL.Portable.ps1')
	. (Join-Path $root 'app\AgentsWSL.Apply.ps1')
	$script:DistroName = 'agents'

	if ( -not [IO.File]::Exists((Get-AgentsOwnerPath)) -or
		-not [IO.File]::Exists((Join-Path ([Environment]::SystemDirectory) 'wsl.exe')) ) { return }

	$config = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	$owner  = Get-AgentsOwner $config
	$id     = [guid]$owner.Id
	Invoke-AgentsGuest ownership @($owner.Token) -RegistrationId $id -TimeoutSeconds 30

	return $id.ToString('B')
}

if ( $pythonReady ) {
	$options = @()

	if ( -not $SkipWsl ) {
		try {
			$id = Get-TestDistributionId
			if ( $id ) { $options = @('--distribution-id', $id) }
		} catch {
			Write-Warning 'Could not verify the managed WSL distribution. No Linux tests were started.'
			$failed.Add('WSL ownership check')
		}
	}
	& $python.Source -I -B (Join-Path $PSScriptRoot 'offline.py') @options
	if ( $LASTEXITCODE -ne 0 ) { $failed.Add('Offline Python tests') }
} else {
	Write-Output 'SKIP  Offline Python suites need Python 3.11 or later.'
}

if ( $failed.Count ) {
	throw ('Release checks failed: ' + ($failed -join ', '))
}
Write-Output "PASS  $($suites.Count) offline PowerShell suites."
if ( -not $IncludeDesktop ) { Write-Output "PENDING  $($deferred.Count) desktop suites required before release." }
Write-Output ('Total offline test time {0:N1} s.' -f $clock.Elapsed.TotalSeconds)
