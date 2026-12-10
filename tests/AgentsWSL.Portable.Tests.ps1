# Windows PowerShell 5.1. All settings, shortcuts and executable probes live in a temporary profile.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Policy.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Portable.ps1')

function Assert-True ([bool]$Condition, [string]$Message) { if ( -not $Condition ) { throw $Message } }

function Assert-Fails ([scriptblock]$Action, [string]$Message) {

	try {
		& $Action | Out-Null
	} catch {
		return
	}
	throw $Message
}
$scratchParent     = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$sandbox           = Join-Path $scratchParent ('AgentsWSL-test-' + [guid]::NewGuid().ToString('N'))
$originalProfile   = $env:USERPROFILE
$originalLocal     = $env:LOCALAPPDATA
$script:fakeTask   = $null
$script:DistroName = 'agents'
$script:WorkPrefix = '/work'

$script:failTaskRemoval = $false
$script:startupDisabled = $false

function Get-AgentsLogonTask ( $AccountSid ) { return $script:fakeTask }

function Test-AgentsStartupDisabled { return $script:startupDisabled }

function Unregister-ScheduledTask {
	param($TaskPath, $TaskName, [switch]$Confirm, $ErrorAction)

	if ( $script:failTaskRemoval -or $TaskName -cne 'AgentsWSL-S-1-0-0' ) { throw 'Task removal failed.' }
	$script:fakeTask = $null
}

try {
	$env:USERPROFILE  = Join-Path $sandbox ('Profile ' + [char]0x03BB)
	$env:LOCALAPPDATA = Join-Path $env:USERPROFILE 'AppData\Local'
	Initialize-AgentsConfig
	$cfgPath = Get-AgentsConfigPath
	$config  = Import-PowerShellDataFile -LiteralPath $cfgPath
	Assert-True ($config.Folders.Count -eq 0 -and $config.InboxWindows -eq (Join-Path $env:USERPROFILE 'AgentInbox')) 'Fresh profile grants or inbox are incorrect.'
	Assert-True (-not $config.ContainsKey('ProtectedWindowsPaths')) 'Fresh profiles should not contain a legacy folder denylist.'
	$project = Join-Path $sandbox 'chosen project'
	[void][IO.Directory]::CreateDirectory($project)
	$config.GitEmail              = 'private@example.invalid'
	$config.Folders               = @(@{ Windows = $project; Mount = '/work/.project'; Access = 'read-only' })
	$config.ProtectedWindowsPaths = @($sandbox)
	Assert-True ((Test-SandboxConfig $config).Errors.Count -eq 0) 'A legacy entry blocked an explicitly selected project.'
	Save-SandboxConfig $config $cfgPath
	$before = [IO.File]::ReadAllText($cfgPath)
	$package = Split-Path -Parent $PSScriptRoot

	# Exercise the real setup and repair initialization paths without starting WSL.
	foreach ( $upgrade in $true, $false ) {
		$conflict = $config.Clone()
		$conflict.Folders = @(@{ Windows = (Split-Path -Parent $package); Mount = '/work/project'; Access = 'read-write' })
		$conflict.Software = @()
		Save-SandboxConfig $conflict $cfgPath
		$revision = Get-AgentsConfigRevision $cfgPath
		$message  = ''

		try {
			Initialize-AgentsConfig -RefreshSoftware -UpgradeVolumes:$upgrade
		} catch {
			$message = $_.Exception.Message
		}

		Assert-True ($message -like '*shared folder 1*unshared folder*Setup.cmd*' -and
			-not $message.Contains($package) -and $message -notmatch 'AdoptExisting') 'Setup did not explain how to move the package without disclosing paths.'
		Assert-True ((Get-AgentsConfigRevision $cfgPath) -ceq $revision) 'Setup changed settings before reporting an installation conflict.'
	}
	$conflict = $config.Clone()
	$conflict.InboxWindows = Join-Path $package 'example-inbox'
	Assert-Fails { Assert-AgentsInstallLocation $conflict } 'An inbox inside the package was accepted.'
	$conflict.InboxWindows = $package
	Assert-Fails { Assert-AgentsInstallLocation $conflict } 'The installation itself was accepted as the inbox.'
	$conflict.InboxWindows = $package + '-sibling'
	Assert-AgentsInstallLocation $conflict
	Save-SandboxConfig $config $cfgPath
	Initialize-AgentsConfig
	Assert-True ([IO.File]::ReadAllText($cfgPath) -ceq $before) 'Initialization modified existing settings.'
	$stale = Import-PowerShellDataFile -LiteralPath $cfgPath
	$stale.Software[0].Version = 'obsolete'
	$stale.Software[-1].Path = '/usr/bin/old-provider'
	Save-SandboxConfig $stale $cfgPath
	Initialize-AgentsConfig -RefreshSoftware
	Assert-True ([IO.File]::ReadAllText($cfgPath) -ceq $before) 'Catalog repair failed to restore only the packaged inventory.'
	$oldTimestamp = [datetime]::SpecifyKind([datetime]'2020-03-04 10:11:12', [DateTimeKind]::Utc)
	[IO.File]::SetLastWriteTimeUtc($cfgPath, $oldTimestamp)
	Initialize-AgentsConfig -RefreshSoftware
	Assert-True ([IO.File]::GetLastWriteTimeUtc($cfgPath) -eq $oldTimestamp) 'Up-to-date catalog repair rewrote local settings.'
	$export = Join-Path $sandbox 'settings.json'
	Export-AgentsSettings $export
	& (Join-Path $PSScriptRoot '..\Setup.ps1') -ExportSettings $export
	$json = [IO.File]::ReadAllText($export)
	$v1   = $json | ConvertFrom-Json
	Assert-True ($v1.Version -eq 1 -and $null -eq $v1.PSObject.Properties['CustomApps']) 'Portable settings exposed a retired field.'
	Assert-True (-not $json.Contains('private@example') -and -not $json.Contains('chosen project') -and -not $json.Contains('AppData')) 'Portable export included machine settings.'
	$env:LOCALAPPDATA = Join-Path $env:USERPROFILE 'Other local profile'
	& (Join-Path $PSScriptRoot '..\Setup.ps1') -ImportSettings $export | Out-Null
	$target = Get-AgentsConfigPath
	Assert-True ((Import-PowerShellDataFile -LiteralPath $target).Folders.Count -eq 0) 'Import granted host access without a remap.'
	Import-AgentsSettings $export -FolderMap @{ '/work/.project' = $project }
	$imported = Import-PowerShellDataFile -LiteralPath $target
	Assert-True ($imported.Folders.Count -eq 1 -and $imported.Folders[0].Windows -eq $project) 'Explicit folder remap failed.'
	$before = [IO.File]::ReadAllText($target)
	Assert-Fails { Import-AgentsSettings $export -FolderMap @{ '/work/.project' = $project } } 'Import replaced an existing grant.'
	Assert-Fails { Import-AgentsSettings $export -FolderMap @{ '/work/unknown' = $project } } 'Unknown grant was accepted.'
	$invalid = Join-Path $sandbox 'invalid.json'
	[IO.File]::WriteAllText($invalid, $json.Replace('/work/.project', '/work/../bad'))
	Assert-Fails { Import-AgentsSettings $invalid } 'Import accepted traversal in a logical mount.'
	[IO.File]::WriteAllText($invalid, $json.Replace('"Format":', '"Credentials":"x","Format":').Replace('"Format" :', '"Credentials":"x","Format" :'))
	Assert-Fails { Import-AgentsSettings $invalid } 'Import accepted unsupported settings.'
	Assert-True ([IO.File]::ReadAllText($target) -ceq $before) 'Failed import modified the profile.'
	Assert-Fails { Initialize-AgentsConfig -LegacyConfig $cfgPath } 'Migration overwrote an existing profile.'

	foreach ( $version in 2, 3 ) {
		$legacy         = $json | ConvertFrom-Json
		$legacy.Version = $version
		$legacy | Add-Member -NotePropertyName CustomApps -NotePropertyValue @(@{ Name = 'Previous entry'; Command = 'old-fixture' })
		[IO.File]::WriteAllText($invalid, ($legacy | ConvertTo-Json -Depth 6))
		Import-AgentsSettings $invalid
		Assert-True (-not [IO.File]::ReadAllText($target).Contains('old-fixture')) 'Legacy commands were imported.'
	}
	$imported.CustomApps = @(@{ Name = 'Private entry'; Command = 'private-fixture' })
	Save-SandboxConfig $imported $target
	Export-AgentsSettings $export
	Assert-True (-not [IO.File]::ReadAllText($export).Contains('private-fixture') -and
		(Import-PowerShellDataFile -LiteralPath $target).CustomApps[0].Command -ceq 'private-fixture') 'Export included a retired command or modified private data.'

	$env:LOCALAPPDATA = Join-Path $env:USERPROFILE 'Migrated local profile'
	$legacy           = Join-Path $sandbox 'legacy'
	[void][IO.Directory]::CreateDirectory($legacy)
	$config.Remove('ProtectedWindowsPaths')
	$legacyConfig = Join-Path $legacy 'sandbox.psd1'
	Save-SandboxConfig $config $legacyConfig
	$blocked = Join-Path $sandbox 'protected files'
	[IO.File]::WriteAllText((Join-Path $legacy 'AgentsWSL.Apply.ps1'), ('$full.ToLowerInvariant().StartsWith(''{0}'')' -f $blocked))
	Initialize-AgentsConfig -LegacyConfig $legacyConfig
	$migrated = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	Assert-True ($migrated.GitEmail -ceq $config.GitEmail -and $migrated.Folders.Count -eq 1 -and -not $migrated.ContainsKey('ProtectedWindowsPaths')) 'Migration lost the selected project or imported a hard-coded exclusion.'
	$env:LOCALAPPDATA             = Join-Path $env:USERPROFILE 'Migrated profile with legacy roots'
	$config.ProtectedWindowsPaths = @($sandbox)
	Save-SandboxConfig $config $legacyConfig
	Initialize-AgentsConfig -LegacyConfig $legacyConfig
	$migrated = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	Assert-True ($migrated.Folders.Count -eq 1 -and $migrated.Folders[0].Windows -eq $project -and -not $migrated.ContainsKey('ProtectedWindowsPaths')) 'Migration should preserve the operator grant and discard the legacy denylist.'

	$env:USERPROFILE  = $originalProfile
	$env:LOCALAPPDATA = $originalLocal
	$menu             = Join-Path $sandbox 'Programs'
	$relocated        = Join-Path $sandbox ('Moved program ' + [char]0x03BB)
	[void][IO.Directory]::CreateDirectory($menu)
	[void][IO.Directory]::CreateDirectory($relocated)
	Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\AgentsWSL.exe') -Destination $relocated
	$probeScript = @'
param([switch]$Startup)
if ( [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA' -or
	(Get-Location).Path.TrimEnd('\') -ne $PSScriptRoot.TrimEnd('\') ) { exit 5 }
if ( ($env:PSModulePath -split ';') -contains (Join-Path $PSScriptRoot 'parent-modules') ) { exit 6 }
$fixture = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'fixture.psd1') -ErrorAction Stop
if ( $Startup ) { exit 24 }
exit $fixture.Result
'@
	[IO.File]::WriteAllText((Join-Path $relocated 'AgentsWSL.ps1'), $probeScript)
	[IO.File]::WriteAllText((Join-Path $relocated 'fixture.psd1'), '@{ Result = 23 }')
	$start = [Diagnostics.ProcessStartInfo]::new((Join-Path $relocated 'AgentsWSL.exe'))
	$start.WorkingDirectory = $sandbox
	$start.UseShellExecute  = $false
	$start.CreateNoWindow   = $true
	$start.EnvironmentVariables['PSModulePath'] = (Join-Path $relocated 'parent-modules') + ';' + $env:PSModulePath
	$probe = [Diagnostics.Process]::Start($start)
	try {
		Assert-True ($probe.WaitForExit(30000) -and $probe.ExitCode -eq 23) 'The relocated launcher must run its sibling script in STA with Windows PowerShell modules.'
	} finally {
		$probe.Dispose()
	}
	$start.Arguments = '--startup'
	$probe = [Diagnostics.Process]::Start($start)

	try {
		Assert-True ($probe.WaitForExit(30000) -and $probe.ExitCode -eq 24) 'Only startup launches must pass the tray switch.'
	} finally {
		$probe.Dispose()
	}
	$startup      = Join-Path $sandbox 'Startup'
	$startupLink  = Join-Path $startup 'AgentSubSystem.lnk'
	$registration = @{ AccountName = 'TEST\Fixture'; AccountSid = 'S-1-0-0'; ProgramsFolder = $menu; StartupFolder = $startup; ProgramPath = (Split-Path -Parent $PSScriptRoot) }
	$previousLink = Join-Path $menu 'Agents WSL.lnk'
	$pluralLink   = Join-Path $menu 'Agents SubSystem.lnk'
	$link         = Join-Path $menu 'AgentSubSystem.lnk'
	Add-Type -Path (Join-Path $PSScriptRoot '..\windows\Shortcut.cs')
	[AgentsWSL.Shortcut]::Write($previousLink, $registration.ProgramPath, 'Agents WSL per-user sandbox manager')
	[AgentsWSL.Shortcut]::Write($pluralLink, $registration.ProgramPath, 'Agents WSL per-user sandbox manager')
	[AgentsWSL.Shortcut]::Write($link, $registration.ProgramPath, 'Agents WSL tray')
	Set-AgentsStartupRegistration @registration | Out-Null
	Assert-True (-not [IO.File]::Exists($previousLink) -and -not [IO.File]::Exists($pluralLink)) 'Setup left an owned shortcut under a previous product name.'
	Assert-True ([AgentsWSL.Shortcut]::Read($link)[1] -ceq 'AgentSubSystem per-user sandbox manager') 'Setup did not adopt the same-installation legacy tray shortcut.'
	[AgentsWSL.Shortcut]::Write($pluralLink, $legacy, 'Agents WSL per-user sandbox manager')
	$installed = Join-Path $registration.ProgramPath 'AgentsWSL.exe'
	Assert-True ([AgentsWSL.Shortcut]::IsStartupLink([AgentsWSL.Shortcut]::Read($startupLink), $installed)) 'New installations need a quiet per-user startup shortcut.'
	Assert-True (-not [AgentsWSL.Shortcut]::Read($link)[2]) 'A manual Start launch must open the window.'
	$script:startupDisabled = $true
	Set-AgentsStartupRegistration @registration | Out-Null
	$check = Get-AgentsSignInState -ProgramPath $registration.ProgramPath -StartupFolder $startup
	Assert-True ($check.Blocked -and -not $check.Enabled -and $check.Target) 'Repair ignored Windows Startup apps.'
	$script:startupDisabled = $false
	Set-AgentsSignInState $check $false
	Assert-True ([IO.File]::Exists($link) -and -not [IO.File]::Exists($startupLink)) 'Opting out also removed Start.'
	$registration.ProgramPath = $relocated
	Set-AgentsStartupRegistration @registration | Out-Null
	$shortcutTarget = [AgentsWSL.Shortcut]::Read($link)[0]
	Assert-True ($shortcutTarget -eq (Join-Path $relocated 'AgentsWSL.exe') -and -not [IO.File]::Exists($startupLink)) 'Moving the app must preserve opt-out.'
	$script:fakeTask = @{ Name = 'AgentsWSL-S-1-0-0'; Target = $installed; Enabled = $true }
	Assert-Fails { Set-AgentsStartupRegistration @registration -Uninstall } 'Uninstall removed a foreign task.'
	$script:fakeTask.Target = $shortcutTarget
	$script:fakeTask.Enabled = $false
	Set-AgentsStartupRegistration @registration | Out-Null
	Assert-True ($null -eq $script:fakeTask -and -not [IO.File]::Exists($startupLink)) 'Disabled legacy task became enabled.'
	$script:fakeTask = @{ Name = 'AgentsWSL-S-1-0-0'; Target = $shortcutTarget; Enabled = $true }
	$script:failTaskRemoval = $true
	Assert-Fails { Set-AgentsStartupRegistration @registration } 'Migration hid a failed task removal.'
	Assert-True ($script:fakeTask -and -not [IO.File]::Exists($startupLink)) 'Failed migration left duplicate startup routes.'
	$script:failTaskRemoval = $false
	Set-AgentsStartupRegistration @registration | Out-Null
	Assert-True ($null -eq $script:fakeTask -and [AgentsWSL.Shortcut]::IsStartupLink([AgentsWSL.Shortcut]::Read($startupLink), $shortcutTarget)) 'The enabled task was not migrated.'
	$registration.ProgramPath = Split-Path -Parent $PSScriptRoot
	Set-AgentsStartupRegistration @registration | Out-Null
	Assert-True ([AgentsWSL.Shortcut]::IsStartupLink([AgentsWSL.Shortcut]::Read($startupLink), $installed)) 'Relocation left a stale startup shortcut.'
	[AgentsWSL.Shortcut]::Write($startupLink, $registration.ProgramPath, [AgentsWSL.Shortcut]::StartupDescription, '--other')
	Assert-Fails { Set-AgentsStartupRegistration @registration -Uninstall } 'Uninstall accepted a shortcut with different arguments.'
	Assert-True ([AgentsWSL.Shortcut]::Read($startupLink)[2] -ceq '--other') 'Setup overwrote a foreign shortcut.'
	[AgentsWSL.Shortcut]::WriteStartup($startupLink, $registration.ProgramPath, $true)
	Set-AgentsStartupRegistration @registration -Uninstall | Out-Null
	Assert-True (-not [IO.File]::Exists($startupLink)) 'Uninstall left the managed Startup entry.'
	Assert-True (-not [IO.File]::Exists($link) -and $null -eq $script:fakeTask -and [IO.File]::Exists($target)) 'Uninstall did not preserve user data or remove registrations.'
	Assert-True ([IO.File]::Exists($pluralLink)) 'Setup removed a previous-name shortcut pointing to a different launcher.'
	$legacyLink = Join-Path $menu 'AgentsWSL.lnk'
	[AgentsWSL.Shortcut]::Write($legacyLink, $legacy, 'Agents WSL tray')
	Assert-True ((Get-AgentsLegacyConfig -ProgramsFolder $menu) -eq $legacyConfig) 'Setup failed to locate the legacy profile from a known shortcut.'
	[IO.File]::Move($legacyLink, $link)
	Assert-True ((Get-AgentsLegacyConfig -ProgramsFolder $menu) -eq $legacyConfig) 'Setup failed to locate the legacy profile from a renamed shortcut.'
	Assert-Fails { Set-AgentsStartupRegistration @registration } 'Setup overwrote a renamed legacy tray shortcut pointing elsewhere.'
	$readiness = @{ Hypervisor = $true; Firmware = $false; VirtualMachinePlatform = 1; WslPresent = $true; VersionExit = 0; StatusExit = 0; VersionText = "WSL: 2.7.0.0`nKernel: 6.6.1" }
	Assert-True (-not (Get-AgentsPrerequisiteIssue @readiness)) 'A ready WSL2 host was rejected.'

	foreach ( $case in @(@{ WslPresent = $false }, @{ StatusExit = 1 }, @{ VersionExit = 1 }, @{ VersionText = "WSL: 2.7.0" }, @{ Hypervisor = $false }, @{ VirtualMachinePlatform = 2 }) ) {
		$broken = $readiness.Clone()

		foreach ( $key in $case.Keys ) {
			$broken[$key] = $case[$key]
		}
		Assert-True ([bool](Get-AgentsPrerequisiteIssue @broken)) 'A host missing WSL2 prerequisites was accepted.'
	}

	# Exercise the Windows PowerShell registry provider below a private test key.
	$fixturePath = 'Software\AgentsWSL-test-' + [guid]::NewGuid().ToString('N')
	$fixtureKey  = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($fixturePath)

	try {
		& {
			$null = New-PSDrive -Name HKCU -PSProvider Registry -Root $fixtureKey.Name -Scope Local
			Assert-True ((Get-Item -LiteralPath 'HKCU:\').Name -ceq $fixtureKey.Name) 'The registry fixture is not isolated.'
			$once         = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
			$state        = 'HKCU:\Software\AgentsWSL'
			$name         = 'AgentsWSLSetupResume'
			$resumeScript = Join-Path $relocated 'Setup.ps1'
			$otherScript  = Join-Path $menu 'Setup.ps1'

			Set-AgentsSetupResume -ScriptPath $resumeScript -Clear
			Assert-True (-not (Test-Path -LiteralPath $once) -and -not (Test-Path -LiteralPath $state)) 'Cleanup created missing registry keys.'
			Set-AgentsSetupResume -ScriptPath $resumeScript
			Set-AgentsSetupResume -ScriptPath $resumeScript -Clear
			$null = New-ItemProperty -LiteralPath $once -Name Unrelated -Value 'keep' -PropertyType String
			Set-AgentsSetupResume -ScriptPath $resumeScript -Clear
			Set-AgentsSetupResume -ScriptPath $resumeScript
			$command = Get-ItemPropertyValue -LiteralPath $once -Name $name
			Assert-True ($command -match 'ResumeSetup' -and (Get-ItemPropertyValue -LiteralPath $state -Name ResumeScript) -ceq $resumeScript) 'Resume lost the extracted location.'
			Assert-Fails { Set-AgentsSetupResume -ScriptPath $otherScript } 'A second setup overwrote a pending continuation.'
			Set-AgentsSetupResume -ScriptPath $otherScript -Clear
			Assert-True ((Get-ItemPropertyValue -LiteralPath $once -Name $name) -ceq $command) 'Another installation cleared the continuation.'
			Remove-ItemProperty -LiteralPath $once -Name $name
			Set-AgentsSetupResume -ScriptPath $resumeScript -Clear
			Assert-True ($null -eq (Get-ItemProperty -LiteralPath $state).PSObject.Properties['ResumeScript']) 'Cleanup kept an owner after Windows consumed RunOnce.'

			Set-AgentsSetupResume -ScriptPath $resumeScript
			Set-AgentsSetupResume -ScriptPath $resumeScript -Clear
			Assert-True ($null -eq (Get-ItemProperty -LiteralPath $once).PSObject.Properties[$name]) 'Cleanup left the owned sign-in command.'
			$null = New-ItemProperty -LiteralPath $once -Name $name -Value 'another command' -PropertyType String
			Assert-Fails { Set-AgentsSetupResume -ScriptPath $resumeScript } 'Setup overwrote a foreign sign-in command.'
			Set-AgentsSetupResume -ScriptPath $resumeScript -Clear
			Assert-True ((Get-ItemPropertyValue -LiteralPath $once -Name $name) -ceq 'another command' -and
				(Get-ItemPropertyValue -LiteralPath $once -Name Unrelated) -ceq 'keep') 'Cleanup modified another sign-in command.'
			$null = New-ItemProperty -LiteralPath $once -Name $name -Value 0 -PropertyType DWord -Force
			Assert-Fails { Set-AgentsSetupResume -ScriptPath $resumeScript } 'Setup treated a foreign registry value as absent.'
		}
	} finally {
		$fixtureKey.Dispose()
		[Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($fixturePath)
	}
	Write-Output 'Portable tests passed for initialization, migration, current and legacy profiles, launch relocation, registration repair, uninstall, WSL2 prerequisites and setup continuation.'
} finally {
	$env:USERPROFILE  = $originalProfile
	$env:LOCALAPPDATA = $originalLocal
	$verified         = [IO.Path]::GetFullPath($sandbox)

	if ( [IO.Path]::GetDirectoryName($verified).TrimEnd('\') -eq $scratchParent.TrimEnd('\') -and [IO.Path]::GetFileName($verified) -match '^AgentsWSL-test-[a-f0-9]{32}$' -and [IO.Directory]::Exists($verified) ) {
		Remove-Item -LiteralPath $verified -Recurse -Force
	}
}
