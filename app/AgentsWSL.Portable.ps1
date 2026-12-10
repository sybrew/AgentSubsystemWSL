# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Local state follows the signed-in user. Only the defaults travel with the program.
. (Join-Path $PSScriptRoot 'AgentsWSL.Apps.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.Policy.ps1')

function Get-AgentsConfigPath {
	Join-Path (Join-Path $env:LOCALAPPDATA 'AgentsWSL') 'sandbox.psd1'
}

function Assert-AgentsInstallLocation ( $Config ) {

	# Setup runs the launcher in place. Check before migrating settings or registering this copy.
	$install = Split-Path -Parent $PSScriptRoot
	$entries = @((Get-AgentsInboxEntry $Config)) + @($Config.Folders)

	for ( $i = 0; $i -lt $entries.Count; ++$i ) {
		$source = Get-FullPathSafe $entries[$i].Windows

		if ( (Test-PathUnder $install $source) -or (Test-PathUnder $source $install) ) {
			$location = if ( $i ) { "shared folder $i" } else { 'the inbox' }
			throw "The AgentSubSystem installation overlaps $location. Extract the portable ZIP to a separate, unshared folder and run Setup.cmd there. You can keep your existing folder permissions."
		}
	}
}

function Initialize-AgentsConfig {
	[CmdletBinding()]
	param([string] $LegacyConfig, [switch] $RefreshSoftware, [switch] $UpgradeVolumes)

	$target       = Get-AgentsConfigPath
	$defaultsPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'config\sandbox.psd1'

	if ( Test-Path -LiteralPath $target -PathType Leaf ) {
		if ( $LegacyConfig ) {
			throw 'Local settings already exist. Migration requires a new profile.'
		}

		if ( $RefreshSoftware -or $UpgradeVolumes ) {
			$revision = Get-AgentsConfigRevision $target
			$current  = Import-PowerShellDataFile -LiteralPath $target
			Assert-AgentsInstallLocation $current
			$before   = ConvertTo-AgentsDataLiteral $current

			if ( $RefreshSoftware ) { $current['Software'] = (Import-PowerShellDataFile -LiteralPath $defaultsPath).Software }
			if ( $UpgradeVolumes ) { Initialize-AgentsVolumeBindings $current -Upgrade }

			if ( (ConvertTo-AgentsDataLiteral $current) -cne $before ) {
				Save-SandboxConfig $current $target -ExpectedHash $revision
			}
		}

		return
	}

	$defaults               = Import-PowerShellDataFile -LiteralPath $defaultsPath
	$directory              = Split-Path -Parent $target
	$defaults.InboxWindows  = Join-Path $env:USERPROFILE 'AgentInbox'
	$defaults.BrowseStart   = $env:USERPROFILE
	$defaults.VhdxDirectory = Join-Path $directory 'Distro'

	if ( $LegacyConfig ) {
		$legacy = Import-PowerShellDataFile -LiteralPath $LegacyConfig
		if ( -not $legacy.ContainsKey('RestrictGitCommands') ) {
			# Preserve the policy actually installed in the adopted distribution.
			$defaults.Remove('RestrictGitCommands')
		}

		foreach ( $key in @($defaults.Keys) ) {
			# Installation recipes come from the release. All machine-specific grants stay local.
			if ( $key -ne 'Software' -and $legacy.ContainsKey($key) ) {
				$defaults[$key] = $legacy[$key]
			}
		}
		if ( $legacy['InboxVolumeRoot'] ) { $defaults['InboxVolumeRoot'] = $legacy['InboxVolumeRoot'] }
	}

	if ( $RefreshSoftware -or $UpgradeVolumes -or $LegacyConfig ) {
		Assert-AgentsInstallLocation $defaults
	}

	if ( $LegacyConfig ) {
		$result = Test-SandboxConfig $defaults

		if ( $result.Errors.Count ) {
			throw ('Migration failed: ' + ($result.Errors -join ' '))
		}
	}

	try {
		Initialize-AgentsVolumeBindings $defaults
		Save-SandboxConfig $defaults $target -ExpectedHash ''
	} catch {
		if ( $LegacyConfig -or -not [IO.File]::Exists($target) ) {
			throw
		}
	}
}

function Test-PortableSettings {
	param($Settings)

	$fields = @('Format', 'Version', 'DefaultAccess', 'DumpRecentDays', 'Processors', 'Memory', 'Swap', 'AutoMemoryReclaim', 'HiddenGlobs', 'Folders')

	if ( $Settings -isnot [pscustomobject] ) {
		throw 'Expected an AgentSubSystem settings object.'
	}

	if ( $null -eq $Settings.PSObject.Properties['Version'] -or
		($Settings.Version -isnot [int] -and $Settings.Version -isnot [long]) -or $Settings.Version -notin @(1, 2, 3) ) {
		throw 'Unsupported settings format or version.'
	}

	if ( $Settings.Version -ge 2 ) {
		$fields += 'CustomApps'
	}

	foreach ( $name in $Settings.PSObject.Properties.Name ) {
		if ( $fields -notcontains $name ) {
			throw "Unsupported portable setting: $name"
		}
	}

	foreach ( $name in $fields ) {
		if ( $null -eq $Settings.PSObject.Properties[$name] ) {
			throw "Missing portable setting: $name"
		}
	}

	if ( $Settings.Format -isnot [string] -or $Settings.Format -cne 'AgentsWSL.Settings' ) {
		throw 'Unsupported settings format or version.'
	}

	if ( $Settings.DefaultAccess -isnot [string] -or $Settings.DefaultAccess -notin @('read-only', 'read-write') ) {
		throw 'Invalid default access.'
	}

	foreach ( $name in @('DumpRecentDays', 'Processors') ) {
		$minimum = if ( $name -eq 'DumpRecentDays' ) { 1 } else { 0 }
		$value   = $Settings.$name

		if ( ($value -isnot [int] -and $value -isnot [long]) -or $value -lt $minimum -or $value -gt [int]::MaxValue ) {
			throw "Invalid $name value."
		}
	}

	foreach ( $name in @('Memory', 'Swap') ) {
		$value = $Settings.$name

		if ( -not (Test-AgentsResourceSize $value) ) {
			throw "Invalid $name limit."
		}
	}

	if ( $Settings.AutoMemoryReclaim -isnot [string] -or $Settings.AutoMemoryReclaim -notin @('', 'disabled', 'gradual', 'dropCache') ) {
		throw 'Invalid automatic memory reclaim option.'
	}

	if ( $Settings.HiddenGlobs -isnot [array] ) {
		throw 'Expected an array of hidden filename patterns.'
	}

	foreach ( $pattern in $Settings.HiddenGlobs ) {
		if ( $pattern -isnot [string] -or -not $pattern -or $pattern -match '[/\\\x00-\x1f]' -or $pattern.Length -gt 255 ) {
			throw 'Invalid hidden filename pattern.'
		}
	}

	if ( $Settings.Folders -isnot [array] ) {
		throw 'Expected an array of folder mappings.'
	}
	$seen = @{}

	foreach ( $folder in $Settings.Folders ) {
		if ( $null -eq $folder -or @($folder.PSObject.Properties.Name).Count -ne 2 -or
			$null -eq $folder.PSObject.Properties['Mount'] -or $null -eq $folder.PSObject.Properties['Access'] -or
			$folder.Mount -isnot [string] -or -not $folder.Mount.StartsWith('/work/', [StringComparison]::Ordinal) -or
			-not (Test-AgentsLinuxPath $folder.Mount) -or
			$folder.Access -isnot [string] -or $folder.Access -notin @('read-only', 'read-write') -or $seen.ContainsKey($folder.Mount) ) {
			throw 'Invalid or duplicate portable folder mapping.'
		}
		$seen[$folder.Mount] = $true
	}
}

function Export-AgentsSettings {
	[CmdletBinding()]
	param([Parameter(Mandatory)][string] $Path)

	$config  = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	$folders = @(foreach ( $folder in $config.Folders ) {
		[pscustomobject]@{ Mount = $folder.Mount; Access = $folder.Access }
	})
	$profile = [pscustomobject][ordered]@{
		Format         = 'AgentsWSL.Settings'; Version = 1; DefaultAccess = $config.DefaultAccess
		DumpRecentDays = $config.DumpRecentDays; Processors = $config.Processors
		Memory         = $config.Memory; Swap = $config.Swap; AutoMemoryReclaim = $config.AutoMemoryReclaim
		HiddenGlobs    = @($config.HiddenGlobs); Folders = $folders
	}
	Test-PortableSettings $profile
	$destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)

	if ( [IO.Path]::GetExtension($destination) -ine '.json' ) {
		throw 'Save the portable settings with a .json extension.'
	}
	Write-AgentsAtomicText $destination ($profile | ConvertTo-Json -Depth 4) -Bom
}

function Import-AgentsSettings {
	[CmdletBinding()]
	param([Parameter(Mandatory)][string] $Path, [hashtable] $FolderMap = @{})

	$json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8

	if ( -not $json -or -not $json.TrimStart().StartsWith('{') ) {
		throw 'Expected an AgentSubSystem settings object.'
	}
	$profile = $json | ConvertFrom-Json -ErrorAction Stop
	Test-PortableSettings $profile
	$configPath = Get-AgentsConfigPath
	$revision   = Get-AgentsConfigRevision $configPath
	$config     = Import-PowerShellDataFile -LiteralPath $configPath
	$before     = ConvertTo-AgentsDataLiteral $config

	foreach ( $name in @('DefaultAccess', 'DumpRecentDays', 'Processors', 'Memory', 'Swap', 'AutoMemoryReclaim') ) {
		$config[$name] = $profile.$name
	}
	$config.HiddenGlobs = @(@($config.HiddenGlobs) + @($profile.HiddenGlobs) | Select-Object -Unique)

	foreach ( $mount in $FolderMap.Keys ) {
		$match = @($profile.Folders | Where-Object { $_.Mount -ceq $mount })

		if ( $match.Count -ne 1 ) {
			throw "Unknown exported mount: $mount"
		}
		$local = $FolderMap[$mount]

		if ( $local -isnot [string] -or $local -notmatch '^[A-Za-z]:[\\/]' ) {
			throw "Choose an absolute Windows folder for $mount."
		}

		if ( @($config.Folders | Where-Object { $_.Mount -eq $mount }).Count ) {
			throw "The local profile already grants $mount. Review it on Folder access."
		}
		$config.Folders += @(@{ Windows = $local; Mount = $mount; Access = $match[0].Access })
		Set-AgentsDriveBinding $config.Folders[-1]
	}
	$result = Test-SandboxConfig $config -AllowOfflineSavedFolders

	if ( $result.Errors.Count ) {
		throw ($result.Errors -join ' ')
	}

	if ( (ConvertTo-AgentsDataLiteral $config) -cne $before ) {
		Save-SandboxConfig $config $configPath -ExpectedHash $revision
	}
}

function Get-AgentsLegacyConfig {
	param([string] $ProgramsFolder = [Environment]::GetFolderPath('Programs'))

	foreach ( $name in 'AgentsWSL.lnk', 'AgentSubSystem.lnk' ) {
		$shortcut = Join-Path $ProgramsFolder $name

		if ( -not [IO.File]::Exists($shortcut) ) { continue }

		if ( -not ('AgentsWSL.Shortcut' -as [type]) ) {
			Add-Type -Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'windows\Shortcut.cs')
		}
		$link = [AgentsWSL.Shortcut]::Read($shortcut)

		if ( $link[1] -cne 'Agents WSL tray' -or [IO.Path]::GetFileName($link[0]) -ine 'AgentsWSL.exe' ) { continue }
		$candidate = Join-Path ([IO.Path]::GetDirectoryName($link[0])) 'sandbox.psd1'

		if ( $candidate -ine (Join-Path (Split-Path -Parent $PSScriptRoot) 'config\sandbox.psd1') -and [IO.File]::Exists($candidate) ) {
			return $candidate
		}
	}
}

function Get-AgentsPrerequisiteIssue {
	param([bool] $Hypervisor, [bool] $Firmware, [int] $VirtualMachinePlatform,
		[bool] $WslPresent, [int] $VersionExit, [int] $StatusExit, [string] $VersionText)

	if ( -not $Hypervisor -and -not $Firmware ) {
		return 'Enable CPU virtualization in UEFI/firmware, or nested virtualization on the VM host, and restart Windows.'
	}

	if ( $VirtualMachinePlatform -in @(2, 3) ) {
		return 'The Virtual Machine Platform feature is disabled. Run Setup.cmd -InstallPrerequisites.'
	}

	# WSL's multi-language --version report lists the WSL package first and the Linux kernel second.
	# Ignore later graphics and Windows versions when determining whether a kernel was reported.
	$versions = [regex]::Matches($VersionText, '(?m)^[^:\r\n]+:\s*(\d+\.\d+\.\d+(?:\.\d+)?)')

	if ( -not $WslPresent -or $VersionExit -ne 0 -or $StatusExit -ne 0 -or $versions.Count -lt 2 -or
		[version]$versions[1].Groups[1].Value -lt [version]'4.19' ) {
		return 'WSL 2 or its Linux kernel is unavailable. Run Setup.cmd -InstallPrerequisites, then restart if requested.'
	}
}

function Get-AgentsSetupResumeValue {
	param([string] $Path, [string] $Name)

	try {
		$key = Get-Item -LiteralPath $Path -ErrorAction Stop
	} catch [System.Management.Automation.ItemNotFoundException] {
		return $null
	}

	try {
		# Windows consumes RunOnce before launching setup. A missing value is normal.
		return ,$key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
	} finally {
		$key.Dispose()
	}
}

function Set-AgentsSetupResume {
	param([string] $ScriptPath, [switch] $Clear)

	$state       = 'HKCU:\Software\AgentsWSL'
	$once        = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
	$name        = 'AgentsWSLSetupResume'
	$systemShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
	$command     = '"' + $systemShell + '" -NoProfile -ExecutionPolicy Bypass -Command "& (Get-ItemPropertyValue HKCU:\Software\AgentsWSL ResumeScript) -ResumeSetup"'
	$existing    = Get-AgentsSetupResumeValue $once $name
	$owner       = Get-AgentsSetupResumeValue $state 'ResumeScript'

	if ( $Clear ) {
		if ( $owner -is [string] -and $owner -eq $ScriptPath ) {
			if ( $existing -is [string] -and $existing -ceq $command ) {
				Remove-ItemProperty -LiteralPath $once -Name $name -ErrorAction Stop
			}
			Remove-ItemProperty -LiteralPath $state -Name ResumeScript -ErrorAction Stop
		}

		return
	}

	if ( ($null -ne $owner -and ($owner -isnot [string] -or $owner -ne $ScriptPath)) -or
		($null -ne $existing -and ($existing -isnot [string] -or $existing -cne $command)) ) {
		throw 'Another setup already owns the sign-in continuation.'
	}

	if ( $command.Length -gt 260 ) {
		throw 'Windows RunOnce cannot store the continuation for this Windows system directory.'
	}

	foreach ( $key in @($state, $once) ) {
		if ( -not (Test-Path -LiteralPath $key) ) {
			New-Item -Path $key -Force | Out-Null
		}
	}
	New-ItemProperty -LiteralPath $state -Name ResumeScript -Value $ScriptPath -PropertyType String -Force | Out-Null

	try {
		New-ItemProperty -LiteralPath $once -Name $name -Value $command -PropertyType String -Force | Out-Null
	} catch {
		Remove-ItemProperty -LiteralPath $state -Name ResumeScript -ErrorAction SilentlyContinue
		throw
	}
}

function Get-AgentsLogonTask ( [string] $AccountSid ) {

	# Earlier versions created one per-user task. Query only that name, without
	# loading the ScheduledTasks CIM module on the Resources page.
	$name      = 'AgentsWSL-' + $AccountSid
	$scheduler = New-Object -ComObject Schedule.Service

	try {
		$scheduler.Connect()
		$folder = $scheduler.GetFolder( '\' )

		try {
			$task = $folder.GetTask( $name )
		} catch {
			if ( $_.Exception.GetBaseException().HResult -eq -2147024894 ) { return } # File not found.
			throw
		}
		$definition = $task.Definition
		$actions    = $definition.Actions
		$triggers   = $definition.Triggers

		if ( $definition.RegistrationInfo.Description -cnotin @('AgentSubSystem per-user sandbox manager', 'Agents WSL per-user sandbox manager') -or
			$definition.Principal.RunLevel -ne 0 -or
			$actions.Count -ne 1 -or $actions.Item(1).Type -ne 0 -or $actions.Item(1).Arguments -or
			[IO.Path]::GetFileName($actions.Item(1).Path) -ine 'AgentsWSL.exe' -or
			$triggers.Count -ne 1 -or $triggers.Item(1).Type -ne 9 ) {
			throw "Another task uses $name. It has been preserved."
		}

		return @{
			Name    = $name
			Target  = $actions.Item(1).Path
			Enabled = $task.Enabled -and $triggers.Item(1).Enabled
		}
	} finally {
		[void][Runtime.InteropServices.Marshal]::ReleaseComObject( $scheduler )
	}
}

function Test-AgentsStartupDisabled {

	# Windows owns this setting. Never rewrite its approval record to force a launch.
	$key = 'HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder'
	$approval = [Microsoft.Win32.Registry]::GetValue( $key, 'AgentSubSystem.lnk', $null )

	return $approval -is [byte[]] -and $approval.Length -gt 0 -and $approval[0] -in 3, 7
}

function Get-AgentsSignInState {
	param(
		[string] $ProgramPath = (Split-Path -Parent $PSScriptRoot),
		[string] $StartupFolder = [Environment]::GetFolderPath('Startup', 'DoNotVerify'),
		[string] $PreviousLauncher,
		$Task = (Get-AgentsLogonTask ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value))
	)

	if ( -not ('AgentsWSL.Shortcut' -as [type]) ) {
		Add-Type -Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'windows\Shortcut.cs')
	}
	$launcher = Join-Path $ProgramPath 'AgentsWSL.exe'
	$link     = Join-Path $StartupFolder 'AgentSubSystem.lnk'
	$target   = $null

	if ( $Task -and $Task.Target -notin @($launcher, $PreviousLauncher) ) {
		throw 'Another installation owns the sign-in task. Run setup from the intended installation.'
	}

	if ( [IO.File]::Exists($link) ) {
		$entry  = [AgentsWSL.Shortcut]::Read($link)
		$target = $entry[0]

		if ( $target -notin @($launcher, $PreviousLauncher) -or -not [AgentsWSL.Shortcut]::IsStartupLink($entry, $target) ) {
			throw 'Another shortcut uses the AgentSubSystem name in Startup. It has been preserved.'
		}
	}
	$blocked = $target -and (Test-AgentsStartupDisabled)

	return @{
		Launcher = $launcher
		Link     = $link
		Target   = $target
		Task     = $Task
		Blocked  = $blocked
		Enabled  = ($target -and -not $blocked) -or ($Task -and $Task.Enabled)
	}
}

function Set-AgentsSignInState ( $State, [bool] $Enabled ) {

	$link    = $State.Link
	$changed = $false

	if ( $State.Target -and -not [AgentsWSL.Shortcut]::IsStartupLink([AgentsWSL.Shortcut]::Read($link), $State.Target) ) {
		throw 'The startup shortcut changed. Check its current settings and try again.'
	}

	if ( $Enabled -and $State.Target -ine $State.Launcher ) {
		if ( -not [IO.File]::Exists($State.Launcher) ) { throw 'The AgentSubSystem launcher is missing.' }
		[void][IO.Directory]::CreateDirectory( [IO.Path]::GetDirectoryName($link) )
		[AgentsWSL.Shortcut]::WriteStartup( $link, [IO.Path]::GetDirectoryName($State.Launcher), [bool]$State.Target )
		$changed = $true
	} elseif ( -not $Enabled -and $State.Target ) {
		[IO.File]::Delete($link)
		$changed = $true
	}

	if ( $State.Task ) {
		try {
			Unregister-ScheduledTask -TaskPath '\' -TaskName $State.Task.Name -Confirm:$false -ErrorAction Stop
		} catch {
			# Leave the old launch route intact if its migration cannot be completed.
			if ( $changed -and $State.Target ) {
				[AgentsWSL.Shortcut]::WriteStartup( $link, [IO.Path]::GetDirectoryName($State.Target), $Enabled )
			} elseif ( $changed ) {
				[IO.File]::Delete($link)
			}
			throw
		}
	}
}

function Set-AgentsStartupRegistration {
	[CmdletBinding(SupportsShouldProcess)]
	param(
		[Parameter(Mandatory)][string] $ProgramPath,
		[Parameter(Mandatory)][string] $ProgramsFolder,
		[Parameter(Mandatory)][string] $StartupFolder,
		[Parameter(Mandatory)][string] $AccountName,
		[Parameter(Mandatory)][string] $AccountSid,
		[switch] $Uninstall
	)

	$description  = 'AgentSubSystem per-user sandbox manager'
	$descriptions = @($description, 'Agents WSL per-user sandbox manager')
	$launcher     = Join-Path $ProgramPath 'AgentsWSL.exe'
	$link         = Join-Path $ProgramsFolder 'AgentSubSystem.lnk'

	$operation = if ( $Uninstall ) {
		'Remove AgentSubSystem startup registrations'
	} else {
		'Register AgentSubSystem for this user'
	}

	if ( -not $PSCmdlet.ShouldProcess($AccountName, $operation) ) {
		return
	}

	if ( -not $Uninstall -and -not [IO.File]::Exists($launcher) ) {
		throw 'Extract the complete package, including AgentsWSL.exe.'
	}
	$task     = Get-AgentsLogonTask $AccountSid
	$targets  = @($launcher)
	$previous = $null

	if ( $task ) {
		if ( -not $Uninstall ) { $previous = $task.Target }
		$targets += $task.Target
	}

	if ( -not ('AgentsWSL.Shortcut' -as [type]) ) {
		Add-Type -Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'windows\Shortcut.cs')
	}

	# A managed Start shortcut records the previous location even when the user
	# removed the Startup shortcut to opt out. Repair must preserve that choice.
	if ( -not $Uninstall -and [IO.File]::Exists($link) ) {
		$prior = [AgentsWSL.Shortcut]::Read($link)

		if ( $prior[1] -cin $descriptions -and -not $prior[2] -and [IO.Path]::GetFileName($prior[0]) -ieq 'AgentsWSL.exe' ) {
			$previous = $prior[0]
			$targets += $previous
		}
	}
	$state = Get-AgentsSignInState -ProgramPath $ProgramPath -StartupFolder $StartupFolder -PreviousLauncher $previous -Task $task
	$retired = @( foreach ( $name in 'AgentSubSystem.lnk', 'Agents SubSystem.lnk', 'Agents WSL.lnk' ) {
		$path = Join-Path $ProgramsFolder $name

		if ( -not [IO.File]::Exists($path) ) { continue }
		$entry = [AgentsWSL.Shortcut]::Read($path)

		if ( $entry[1] -cin $descriptions -and $entry[0] -iin $targets -and -not $entry[2] ) {
			if ( $Uninstall -or $path -ne $link ) { $path }
		} elseif ( $path -eq $link -and ($entry[1] -cne 'Agents WSL tray' -or $entry[0] -ine $launcher -or $entry[2]) ) {
			throw "Another shortcut already uses $link. Setup has preserved it."
		}
	} )

	if ( $Uninstall ) {
		Set-AgentsSignInState $state $false

		foreach ( $path in $retired ) {
			[IO.File]::Delete($path)
		}
		Write-Output 'Startup registration removed. Your distribution, inbox and settings are preserved.'

		return
	}

	$register = $state.Target -or ($task -and $task.Enabled) -or (-not $previous -and -not $task)
	Set-AgentsSignInState $state $register
	[AgentsWSL.Shortcut]::Write($link, $ProgramPath, $description)

	foreach ( $path in $retired ) {
		[IO.File]::Delete($path)
	}
	Write-Output 'AgentSubSystem is registered in Start. Manage sign-in startup on WSL resources.'
}
