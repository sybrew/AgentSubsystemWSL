# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# AgentSubSystem Windows launcher and noninteractive workers (Windows PowerShell 5.1).
param([switch] $Apply, [switch] $Mounts, [switch] $AllowRecoveryRestart, [switch] $SelfTest, [string] $SelfTestPreview,
	[ValidateSet('Headless', 'Gui')][string] $DisplayMode,
	[ValidateSet('Start', 'Stop', 'Restart')][string] $WorkspacePower,
	[ValidatePattern('^[0-9a-fA-F]{64}$')][string] $ExpectedPolicyHash,
	[switch] $Startup)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ( $SelfTest -and -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'tests\AgentsWSL.HomeVisibility.Tests.ps1') -PathType Leaf) ) {
	throw 'Run the self-tests from the AgentSubSystem source distribution.'
}

$script:DistroName     = 'agents'
$script:WorkPrefix     = '/work'
$script:LogDir         = Join-Path $env:LOCALAPPDATA 'AgentsWSL'
$script:mountProcess   = $null
$script:mountBusy      = $false
$script:uiStarted      = $false
. (Join-Path $PSScriptRoot 'app\AgentsWSL.Diagnostics.ps1')
trap {
	if ( $SelfTest -or $Mounts -or $Apply -or $DisplayMode -or $WorkspacePower ) {
		throw $_
	}
	$startupFailure = $_
	$message        = $startupFailure.Exception.Message

	try {
		$operation = if ( $script:uiStarted ) { 'Window host' } else { 'Startup' }
		$reference = Write-AgentsDiagnostic -Operation $operation -Failure $startupFailure -Message $message
		$message   = Format-AgentsDiagnosticMessage $message $reference
	} catch { }

	if ( $Startup ) { exit 1 }

	try {
		Add-Type -AssemblyName System.Windows.Forms
		$caption = if ( $script:uiStarted ) { 'AgentSubSystem stopped' } else { 'AgentSubSystem could not start' }
		[void][Windows.Forms.MessageBox]::Show($message, $caption, 'OK', 'Error')
	} catch {
		[Console]::Error.WriteLine($message)
	}
	exit 1
}

if ( [System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA' -and -not ($Apply -or $Mounts -or $SelfTest -or $DisplayMode -or $WorkspacePower) ) {
	$powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
	$arguments  = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "{0}"' -f $MyInvocation.MyCommand.Path

	if ( $Startup ) { $arguments += ' -Startup' }

	$child      = Start-Process -FilePath $powershell -ArgumentList $arguments -WorkingDirectory $PSScriptRoot -PassThru -Wait
	exit $child.ExitCode
}
. (Join-Path $PSScriptRoot 'app\AgentsWSL.Portable.ps1')
. (Join-Path $PSScriptRoot 'app\AgentsWSL.Apply.ps1')

if ( $WorkspacePower ) {
	try {
		if ( $Apply -or $Mounts -or $AllowRecoveryRestart -or $SelfTest -or $SelfTestPreview -or $DisplayMode -or $ExpectedPolicyHash ) {
			throw 'Choose one workspace operation at a time.'
		}
		. (Join-Path $PSScriptRoot 'app\AgentsWSL.WorkspacePower.ps1')
		Invoke-AgentsWorkspacePower $WorkspacePower
		exit 0
	} catch {
		[Console]::Error.WriteLine($_.Exception.Message)
		exit 1
	}
}

if ( $DisplayMode ) {
	try {
		Set-AgentsHeadlessSetting ($DisplayMode -ceq 'Headless')
		exit 0
	} catch {
		[Console]::Error.WriteLine($_.Exception.Message)
		exit 1
	}
}

if ( $Mounts ) {
	try {
		Invoke-AgentsMounts -ExpectedPolicyHash $ExpectedPolicyHash -AllowRecoveryRestart:$AllowRecoveryRestart
		exit 0
	} catch {
		Write-AgentsLog MountsFailed -Failure $_.Exception
		exit 1
	}
}

if ( $Apply ) {
	try {
		Invoke-AgentsApply
		exit 0
	} catch {
		Write-AgentsLog SetupFailed -Failure $_.Exception
		exit 1
	}
}
. (Join-Path $PSScriptRoot 'app\AgentsWSL.UiControls.ps1')
Initialize-AgentsForms
$script:uiFont = [System.Drawing.SystemFonts]::MessageBoxFont
$references    = @('System.Windows.Forms.dll', 'System.Drawing.dll', 'System.dll', 'Accessibility.dll')
$nativeFiles   = 'AgentsWSL.FolderDialog.cs', 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs', 'AgentsWSL.ResourceCharts.cs',
	'AgentsWSL.StatusRow.cs', 'AgentsWSL.TelemetryReader.cs', 'AgentsWSL.WindowPlacement.cs', 'AgentsWSL.ExclusionWatcher.cs', 'Shortcut.cs'
Add-Type -Path @($nativeFiles | ForEach-Object { Join-Path (Join-Path $PSScriptRoot 'windows') $_ }) -ReferencedAssemblies $references
$script:configPath = $null

function Set-AgentClipboard {
	param([string] $Text)
	# The window runs in an STA. WinForms retries a busy clipboard synchronously.
	[System.Windows.Forms.Clipboard]::SetDataObject($Text, $true, 8, 40)
}

function Get-InboxWindowsPath {
	param([datetime] $Date)

	$inbox = Get-AgentsInboxEntry $script:config
	if ( $inbox.VolumeRoot -eq 'unbound' ) {
		throw 'Reconnect the original drive and choose Save inbox folder to confirm its location.'
	}
	if ( (Test-AgentsDriveOffline $script:config.InboxWindows) -or -not (Test-AgentsVolumeMatch $inbox) ) {
		throw 'The inbox drive is offline. Reconnect it to open the inbox or add files.'
	}

	return [IO.Path]::Combine((Get-AgentsMountSource $inbox -Prepare), $Date.Year.ToString(), $Date.DayOfYear.ToString('000'))
}

function Get-InboxAgentPath {
	param([datetime] $Date)

	$mount = ([string] $script:config.InboxMount).TrimEnd('/')

	return '{0}/{1}/{2}' -f $mount, $Date.Year, $Date.DayOfYear.ToString('000')
}

function Write-InboxFile {
	param([string] $Name, [scriptblock] $WriteContent)

	$dir = Get-InboxWindowsPath (Get-Date)
	[void][IO.Directory]::CreateDirectory($dir)
	$base = [IO.Path]::GetFileNameWithoutExtension($Name)
	$ext  = [IO.Path]::GetExtension($Name)
	$path = Join-Path $dir $Name

	for ( $i = 2; ; $i++ ) {
		try {
			$stream = [IO.File]::Open($path, 'CreateNew', 'Write', 'None')
			break
		} catch [IO.IOException] {
			if ( -not [IO.File]::Exists($path) ) {
				throw
			}
			$path = Join-Path $dir ("$base-$i" + $ext)
		}
	}

	try {
		& $WriteContent $stream
	} catch {
		$stream.Dispose()
		[IO.File]::Delete($path)
		throw
	} finally {
		$stream.Dispose()
	}

	return $path
}

function Copy-DumpItem {
	param([string] $Source)

	$file = [IO.File]::OpenRead($Source)

	try {
		Write-InboxFile ([IO.Path]::GetFileName($Source)) { param($outputStream) $file.CopyTo($outputStream) }
	} finally {
		$file.Dispose()
	}
}

function Save-ClipboardImage {

	$image = [System.Windows.Forms.Clipboard]::GetImage()

	if ( $null -eq $image ) {
		throw 'The clipboard image is no longer available.'
	}

	try {
		Write-InboxFile ((Get-Date).ToString('HHmmss') + '.png') { param($outputStream) $image.Save($outputStream, [Drawing.Imaging.ImageFormat]::Png) }
	} finally {
		$image.Dispose()
	}
}

function Receive-DumpData {
	param($Data)

	$saved = New-Object System.Collections.Generic.List[string]

	if ( $Data -and $Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop) ) {
		foreach ( $file in @($Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)) ) {
			if ( Test-Path -LiteralPath $file -PathType Leaf ) {
				[void] $saved.Add((Copy-DumpItem $file))
			}
		}
	}

	return @($saved)
}

function Receive-ClipboardDump {

	$saved = New-Object System.Collections.Generic.List[string]

	if ( [System.Windows.Forms.Clipboard]::ContainsFileDropList() ) {
		foreach ( $file in @([System.Windows.Forms.Clipboard]::GetFileDropList()) ) {
			if ( Test-Path -LiteralPath $file -PathType Leaf ) {
				[void] $saved.Add((Copy-DumpItem $file))
			}
		}
	} elseif ( [System.Windows.Forms.Clipboard]::ContainsImage() ) {
		[void] $saved.Add((Save-ClipboardImage))
	}

	return @($saved)
}
. (Join-Path $PSScriptRoot 'app\AgentsWSL.Window.ps1')

if ( $SelfTest ) {
	. (Join-Path $PSScriptRoot 'tests\AgentsWSL.HomeVisibility.Tests.ps1')
	. (Join-Path $PSScriptRoot 'tests\AgentsWSL.HomeWindow.Tests.ps1')
	. (Join-Path $PSScriptRoot 'tests\AgentsWSL.UiTests.ps1')
	Invoke-AgentsUiTests -PreviewPath $SelfTestPreview

	return
}

Sync-AgentsCodexEditor
Start-AgentsWindow -Startup:$Startup
