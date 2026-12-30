# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# A source checkout builds the Windows installer. A portable release runs in place.
[CmdletBinding(DefaultParameterSetName = 'Install')]
param(
	[Parameter(ParameterSetName = 'Install')][string] $LegacyConfig,
	[Parameter(Mandatory, ParameterSetName = 'Repair')][switch] $Repair,
	[Parameter(Mandatory, ParameterSetName = 'NativeAntigravity')][switch] $EnableAntigravitySSH,
	[Parameter(Mandatory, ParameterSetName = 'AppSSH')][switch] $EnableAppSSH,
	[Parameter(Mandatory, ParameterSetName = 'Uninstall')][switch] $Uninstall,
	[Parameter(Mandatory, ParameterSetName = 'Prerequisites')][switch] $InstallPrerequisites,
	[Parameter(Mandatory, ParameterSetName = 'Export')][string] $ExportSettings,
	[Parameter(Mandatory, ParameterSetName = 'Import')][string] $ImportSettings,
	[Parameter(ParameterSetName = 'Import')][hashtable] $FolderMap = @{},
	[Parameter(Mandatory, ParameterSetName = 'Adopt')][switch] $AdoptExisting,
	[Parameter(Mandatory, ParameterSetName = 'Resume')][switch] $ResumeSetup
)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
trap {
	if ( $ResumeSetup -and [Environment]::UserInteractive ) {
		Add-Type -AssemblyName System.Windows.Forms
		$details = $_.Exception.Message + [Environment]::NewLine + 'Correct the issue and rerun Setup.cmd in the extracted folder.'
		[void][Windows.Forms.MessageBox]::Show($details, 'AgentSubSystem setup needs attention', 'OK', 'Error')
	}
	break
}
$sourceInstaller = Join-Path $PSScriptRoot 'build\install.py'

if ( $PSCmdlet.ParameterSetName -in 'Install', 'Repair', 'Prerequisites' -and [IO.File]::Exists( $sourceInstaller ) ) {
	$installed = Join-Path $env:LOCALAPPDATA 'Programs\AgentsWSL\Setup.ps1'

	if ( $PSCommandPath -eq $installed ) {
		throw 'Keep the source checkout separate from the installed application.'
	}
	$python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1

	if ( !$python -or $python.Source -like '*\Microsoft\WindowsApps\python.exe' ) {
		throw 'Building from source requires Python 3.11 or later on PATH. You can also use the release installer.'
	}
	& $python.Source -E -s -B $sourceInstaller

	if ( $LASTEXITCODE -in 1641, 3010 ) {
		Write-Output 'Restart Windows, then open Set up AgentSubSystem from Start.'
		exit $LASTEXITCODE
	}

	if ( $LASTEXITCODE -ne 0 ) {
		throw "Source installation failed (exit $LASTEXITCODE). Workspace setup did not run."
	}
	& $installed @PSBoundParameters

	return
}

. (Join-Path $PSScriptRoot 'app\AgentsWSL.Portable.ps1')
. (Join-Path $PSScriptRoot 'app\AgentsWSL.Apply.ps1')
$script:DistroName     = 'agents'
$script:LinuxUser      = 'agent'
$script:WorkPrefix     = '/work'
$script:LogDir         = Join-Path $env:LOCALAPPDATA 'AgentsWSL'

if ( $EnableAntigravitySSH ) {
	& (Join-Path $PSScriptRoot 'setup\Enable-AntigravitySSH.ps1')
	return
}

if ( $EnableAppSSH ) {
	& (Join-Path $PSScriptRoot 'setup\Enable-AgentsSSH.ps1')
	return
}

if ( $Uninstall ) {
	Set-AgentsSetupResume -ScriptPath $PSCommandPath -Clear
	& (Join-Path $PSScriptRoot 'setup\Install-Task.ps1') -Uninstall
	. (Join-Path $PSScriptRoot 'app\AgentsWSL.CodexPreferences.ps1')
	Sync-AgentsCodexEditor -Uninstall

	return
}

if ( $ExportSettings ) {
	Export-AgentsSettings -Path $ExportSettings
	return
}

if ( $ImportSettings ) {
	Initialize-AgentsConfig
	Import-AgentsSettings -Path $ImportSettings -FolderMap $FolderMap
	Write-Output 'Settings imported. Review the shared folders on Folder access.'

	return
}

$version  = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name CurrentBuildNumber,InstallationType
$platform = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture

if ( [int]$version.CurrentBuildNumber -lt 22000 -or $version.InstallationType -ne 'Client' -or $platform -ne 'X64' ) {
	throw 'This release supports Windows 11 x64. No setup changes were made.'
}
$wsl = Join-Path $env:SystemRoot 'System32\wsl.exe'

if ( $InstallPrerequisites ) {
	if ( -not [IO.File]::Exists($wsl) ) {
		throw 'Install Windows Subsystem for Linux from Microsoft Store or Windows Features, then rerun Setup.cmd.'
	}
	# Only the Windows prerequisite command runs elevated. App and distro setup use the signed-in user.
	Set-AgentsSetupResume -ScriptPath $PSCommandPath

	try {
		$process = Start-Process -FilePath $wsl -ArgumentList @('--install', '--no-distribution') -Verb RunAs -Wait -PassThru

		if ( $process.ExitCode -notin @(0, 3010, 1641) ) {
			throw "Windows prerequisite installation returned $($process.ExitCode)."
		}
	} catch {
		Set-AgentsSetupResume -ScriptPath $PSCommandPath -Clear
		throw
	}
	Write-Output 'Restart Windows if prompted. Setup resumes from this folder at your next sign-in. You can also run Setup.cmd now if no restart is needed.'

	return
}

Set-AgentsSetupResume -ScriptPath $PSCommandPath -Clear
$system       = Get-CimInstance -ClassName Win32_ComputerSystem -Property HypervisorPresent
$processors   = @(Get-CimInstance -ClassName Win32_Processor -Property VirtualizationFirmwareEnabled)
$features     = @(Get-CimInstance -ClassName Win32_OptionalFeature -Filter "Name='VirtualMachinePlatform'" -ErrorAction SilentlyContinue)
$featureState = if ( $features.Count ) { [int]$features[0].InstallState } else { 0 }
$present      = [IO.File]::Exists($wsl)
$versionCode  = $statusCode = 1
$wslVersions  = ''

if ( $present ) {
	$wslVersions = ((& $wsl --version 2>$null) -join "`n") -replace '\x00', ''
	$versionCode = $LASTEXITCODE

	if ( $versionCode -eq 0 ) {
		& $wsl --status *> $null
		$statusCode = $LASTEXITCODE
	}
}
$prerequisites = @{
	Hypervisor             = [bool]$system.HypervisorPresent
	Firmware               = $processors.VirtualizationFirmwareEnabled -contains $true
	VirtualMachinePlatform = $featureState
	WslPresent             = $present
	VersionExit            = $versionCode
	StatusExit             = $statusCode
	VersionText            = $wslVersions
}
$issue = Get-AgentsPrerequisiteIssue @prerequisites

if ( $issue ) {
	throw $issue
}

if ( $AdoptExisting ) {
	$config = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	Assert-AgentsInstallLocation $config
	Register-ExistingAgentsDistro -Config $config

	return
}

if ( -not $Repair -and -not $LegacyConfig -and -not (Test-Path -LiteralPath (Get-AgentsConfigPath)) -and [Environment]::UserInteractive ) {
	$candidate = Get-AgentsLegacyConfig

	if ( $candidate ) {
		Add-Type -AssemblyName System.Windows.Forms
		$message = "Import the existing local settings from $candidate?`n`n" +
			'Choose No for an empty folder list. Distribution adoption is a separate step.'
		$answer = [Windows.Forms.MessageBox]::Show(
			$message, 'AgentSubSystem setup', 'YesNoCancel', 'Question', 'Button2'
		)

		if ( $answer -eq 'Cancel' ) {
			throw 'Setup canceled.'
		}

		if ( $answer -eq 'Yes' ) {
			$LegacyConfig = $candidate
		}
	}
}
Initialize-AgentsConfig -LegacyConfig $LegacyConfig -RefreshSoftware -UpgradeVolumes:(-not $Repair)

if ( $Repair ) {
	$current = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)

	# Guest guardrails belong to the registered distro, independently of its latest folder check.
	if ( [IO.File]::Exists((Get-AgentsOwnerPath)) ) {
		$owner = Get-AgentsOwner $current
		Repair-AgentsGitGate $owner -SyncInstructions
		Install-AgentsCodexThreadPolicy $owner
	}

	if ( Test-AgentsLaunchPolicy $current ) {
		$owner = Get-AgentsOwner $current
		try {
			Invoke-AgentsGuest folder-helper-version @($owner.Token) -RegistrationId ([guid]$owner.Id)
		} catch {
			if ( $_.Exception.Data['WslExitCode'] -ne 76 ) { throw }

			Write-Output 'To enable automatic mounting when drives return, run Setup.cmd once. Setup restarts the agents distro and closes its sessions.'
		}
		Invoke-AgentsGuest repair-profile @($owner.Token)
		$worker = Enter-AgentsWorker

		try {
			$registration = [guid]$owner.Id
			Invoke-AgentsGuest ownership @($owner.Token) -RegistrationId $registration
			Repair-AgentsExclusions $owner
			Invoke-WslRoot (New-SoftwareBash $current -RuntimesOnly) -RegistrationId $registration -TimeoutSeconds 900
		} finally {
			$worker.ReleaseMutex()
			$worker.Dispose()
		}
		. (Join-Path $PSScriptRoot 'app\AgentsWSL.SshKeys.ps1')

		$enrolled = @(foreach ( $app in 'antigravity', 'vscode', 'grok-build', 'codex', 'claude', 't3' ) {
			if ( [IO.File]::Exists((Get-AgentsSshConfigPath $app)) ) {
				$app
			}
		})

		if ( $enrolled.Count ) {
			& (Join-Path $PSScriptRoot 'setup\Enable-AgentsSSH.ps1') -App $enrolled -RepairClient
		}
	} elseif ( [IO.File]::Exists((Get-AgentsOwnerPath)) ) {
		Write-Output 'Skipped web development tools while folder access is unverified. After verification, run Setup.cmd -Repair again.'
	}
} else {
	$powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
	& $powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'AgentsWSL.ps1') -Apply

	if ( $LASTEXITCODE -ne 0 ) {
		if ( -not [IO.File]::Exists((Get-AgentsOwnerPath)) ) {
			$registration = Get-AgentsRegistration
			$current      = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)

			if ( $registration -and $registration.Version -eq 2 -and
				$registration.BasePath -eq (Get-FullPathSafe $current.VhdxDirectory) ) {
				throw 'The existing agents distro has no ownership record. If it is your previous AgentSubSystem distro, run Setup.cmd -AdoptExisting, then rerun Setup.cmd.'
			}
		}

		throw "The sandbox could not be provisioned and verified. See $script:LogDir\apply.log."
	}

	. (Join-Path $PSScriptRoot 'app\AgentsWSL.SshKeys.ps1')
	if ( [IO.File]::Exists((Get-AgentsAntigravitySshConfigPath)) ) {
		& (Join-Path $PSScriptRoot 'setup\Enable-AntigravitySSH.ps1') -RepairClient
	}
}
& (Join-Path $PSScriptRoot 'setup\Install-Task.ps1')

if ( $Repair ) {
	Write-Output 'Startup registration repaired.'
} else {
	Write-Output 'Sandbox provisioning and verification succeeded.'
}

# Setup from the checkout reaches this point in the installed copy. Portable setup
# also opens the launcher next to this script, after registration has succeeded.
$launcher = Join-Path $PSScriptRoot 'AgentsWSL.exe'
if ( -not ('OpenInstalledUserApp' -as [type]) ) {
	Add-Type -Path (Join-Path $PSScriptRoot 'windows\AgentsWSL.SetupLaunch.cs')
}
[OpenInstalledUserApp]::Start($launcher, $PSScriptRoot)
