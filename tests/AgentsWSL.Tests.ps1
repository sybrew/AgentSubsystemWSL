# Default release checks run locally without provisioning WSL or changing the user's settings.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$engine                = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$failed                = New-Object System.Collections.Generic.List[string]
$suites                = @(
	@{ Name = 'Application icons'; File = 'AgentsWSL.Icons.Tests.ps1'; Args = @() }
	@{ Name = 'Windows Forms'; File = '..\AgentsWSL.ps1'; Args = @('-SelfTest') }
	@{ Name = 'Tab navigation and paint'; File = 'AgentsWSL.TabNavigation.Tests.ps1'; Args = @() }
	@{ Name = 'Native scrollbars'; File = 'AgentsWSL.Scrollbars.Tests.ps1'; Args = @() }
	@{ Name = 'Validation dialog layout'; File = 'AgentsWSL.ValidationDialogs.Tests.ps1'; Args = @() }
	@{ Name = 'Native folder picker'; File = 'AgentsWSL.FolderDialog.Tests.ps1'; Args = @() }
	@{ Name = 'Windows folder path policy'; File = 'AgentsWSL.FolderPath.Tests.ps1'; Args = @() }
	@{ Name = 'Volume-bound shares and inbox'; File = 'AgentsWSL.Volume.Tests.ps1'; Args = @() }
	@{ Name = 'WSL environment isolation'; File = 'AgentsWSL.WslEnvironment.Tests.ps1'; Args = @() }
	@{ Name = 'Native window placement'; File = 'AgentsWSL.WindowPlacement.Tests.ps1'; Args = @() }
	@{ Name = 'Window status row'; File = 'AgentsWSL.StatusRow.Tests.ps1'; Args = @() }
	@{ Name = 'Error diagnostics'; File = 'AgentsWSL.Diagnostics.Tests.ps1'; Args = @() }
	@{ Name = 'Home app shortcuts'; File = 'AgentsWSL.Apps.Tests.ps1'; Args = @() }
	@{ Name = 'Codex editor preferences'; File = 'AgentsWSL.CodexPreferences.Tests.ps1'; Args = @() }
	@{ Name = 'VS Code links'; File = 'AgentsWSL.EditorTarget.Tests.ps1'; Args = @() }
	@{ Name = 'Named workspace settings'; File = 'AgentsWSL.Workspaces.Tests.ps1'; Args = @() }
	@{ Name = 'Windows permission inheritance'; File = 'AgentsWSL.AgentPermissions.Tests.ps1'; Args = @() }
	@{ Name = 'Workspace manager'; File = 'AgentsWSL.WorkspaceDialog.Tests.ps1'; Args = @() }
	@{ Name = 'Workspace launches'; File = 'AgentsWSL.WorkspaceLaunch.Tests.ps1'; Args = @() }
	@{ Name = 'Home power menu'; File = 'AgentsWSL.HomePowerMenu.Tests.ps1'; Args = @() }
	@{ Name = 'Workspace power operations'; File = 'AgentsWSL.WorkspacePower.Tests.ps1'; Args = @() }
	@{ Name = 'Workspace power feedback'; File = 'AgentsWSL.WorkspacePowerWindow.Tests.ps1'; Args = @() }
	@{ Name = 'Headless agents distro'; File = 'AgentsWSL.Headless.Tests.ps1'; Args = @() }
	@{ Name = 'Git command preference'; File = 'AgentsWSL.GitPolicy.Tests.ps1'; Args = @() }
	@{ Name = 'Explorer folder menus'; File = 'AgentsWSL.ExplorerMenu.Tests.ps1'; Args = @() }
	@{ Name = 'Explorer shell menu visibility'; File = 'AgentsWSL.ExplorerShell.Tests.ps1'; Args = @() }
	@{ Name = 'Explorer folder launches'; File = 'AgentsWSL.ExplorerLaunch.Tests.ps1'; Args = @() }
	@{ Name = 'Explorer share dialog'; File = 'AgentsWSL.ExplorerShareDialog.Tests.ps1'; Args = @() }
	@{ Name = 'Modern Explorer registration'; File = 'AgentsWSL.ModernMenu.Tests.ps1'; Args = @() }
	@{ Name = 'Guest launch readiness'; File = 'AgentsWSL.Readiness.Tests.ps1'; Args = @() }
	@{ Name = 'WSL telemetry'; File = 'AgentsWSL.Telemetry.Tests.ps1'; Args = @() }
	@{ Name = 'WSL resource charts'; File = 'AgentsWSL.ResourceCharts.Tests.ps1'; Args = @() }
	@{ Name = 'Native IDE profile'; File = 'AgentsWSL.NativeIDE.Tests.ps1'; Args = @() }
	@{ Name = 'Native SSH editors'; File = 'AgentsWSL.SshEditors.Tests.ps1'; Args = @() }
	@{ Name = 'Codex desktop SSH'; File = 'AgentsWSL.SshCodex.Tests.ps1'; Args = @() }
	@{ Name = 'SSH key isolation'; File = 'AgentsWSL.SshKeys.Tests.ps1'; Args = @() }
	@{ Name = 'SSH pipe encoding and transport'; File = 'AgentsWSL.SshPipes.Tests.ps1'; Args = @() }
	@{ Name = 'Mount policy and recovery'; File = 'AgentsWSL.Apply.Tests.ps1'; Args = @() }
	@{ Name = 'Portable package'; File = 'AgentsWSL.Portable.Tests.ps1'; Args = @() }
	@{ Name = 'Installer integrity'; File = 'AgentsWSL.Software.Tests.ps1'; Args = @() }
	@{ Name = 'Software updates'; File = 'AgentsWSL.Updates.Tests.ps1'; Args = @() }
)

foreach ( $suite in $suites ) {
	Write-Output ("Testing " + $suite.Name)
	$argsForSuite = $suite.Args
	& $engine -NoProfile -ExecutionPolicy Bypass -STA -File (Join-Path $PSScriptRoot $suite.File) @argsForSuite

	if ( $LASTEXITCODE -ne 0 ) {
		$failed.Add($suite.Name)
	}
}
$python      = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$pythonReady = $false

if ( $python -and $python.Source -notlike '*\Microsoft\WindowsApps\python.exe' ) {
	& $python.Source -I -B -c 'import sys; sys.exit(int(sys.version_info < (3, 11)))'
	$pythonReady = $LASTEXITCODE -eq 0
}

if ( $pythonReady ) {
	& $python.Source -I -B (Join-Path $PSScriptRoot 'AgentsWSL.Workspaces.Tests.py')

	if ( $LASTEXITCODE -ne 0 ) {
		$failed.Add('Linux workspace creation')
	}
	& $python.Source -I -B (Join-Path $PSScriptRoot 'AgentsWSL.GitPolicy.Tests.py')

	if ( $LASTEXITCODE -ne 0 ) {
		$failed.Add('Git package restoration')
	}
	& $python.Source -I -B (Join-Path $PSScriptRoot 'AgentsWSL.FolderMounts.Tests.py')

	if ( $LASTEXITCODE -ne 0 ) {
		$failed.Add('Top-level guest folder access')
	}
	& $python.Source -B (Join-Path $PSScriptRoot 'AgentsWSL.Providers.Tests.py')

	if ( $LASTEXITCODE -ne 0 ) {
		$failed.Add('Provider settings merge')
	}
	& $python.Source -B (Join-Path $PSScriptRoot 'AgentsWSL.Updates.Tests.py')

	if ( $LASTEXITCODE -ne 0 ) {
		$failed.Add('CLI update activation')
	}
	& $python.Source -B (Join-Path $PSScriptRoot 'AgentsWSL.DesktopUpdate.Tests.py')

	if ( $LASTEXITCODE -ne 0 ) {
		$failed.Add('Desktop update staging')
	}
} else {
	Write-Output 'SKIP  Python provider and CLI activation tests need Python 3.11 or later.'
}

if ( $failed.Count ) {
	throw ('Release checks failed: ' + ($failed -join ', '))
}
Write-Output ("PASS  All " + $suites.Count + " offline PowerShell suites.")
