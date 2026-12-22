# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Build a per-user Windows Installer package from the finalized portable runtime.
[CmdletBinding()]
param(
	[Parameter(Mandatory)][string] $PayloadDirectory,
	[Parameter(Mandatory)][string] $Version,
	[Parameter(Mandatory)][string] $OutputPath
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

if ( $Version -cnotmatch '^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,4})$' ) {
	throw 'Use a three-part numeric MSI version.'
}

$parsed = [version] $Version

if ( $parsed.Major -gt 255 -or $parsed.Minor -gt 255 -or $parsed.Build -gt 65535 ) {
	throw 'The version exceeds Windows Installer limits of 255.255.65535.'
}

$payload  = ( Get-Item -LiteralPath $PayloadDirectory ).FullName.TrimEnd( '\' )
$output   = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath( $OutputPath )
$tempRoot = [IO.Path]::GetFullPath( [IO.Path]::GetTempPath() ).TrimEnd( '\' )
$work     = Join-Path $tempRoot ( 'agents-msi-' + [guid]::NewGuid().ToString( 'N' ) )

if ( [IO.File]::Exists( $output ) ) {
	throw "Output already exists: $output"
}

foreach ( $file in 'Setup.cmd','Setup.ps1','AgentsWSL.exe','AgentsWSL-OpenSSH.exe','assets/AgentsWSL.ico' ) {
	if ( -not [IO.File]::Exists( ( Join-Path $payload $file ) ) ) {
		throw "Missing runtime file: $file"
	}
}

# Store the schema in the standard Windows Installer interchange format. Records are built
# from a release allowlist upstream. Fail closed if a path can't be represented exactly.
function Add-Table( $Name, $Columns, $Types, $Keys ) {

	$script:tables[$Name] = [Collections.Generic.List[string]]::new()
	$script:tables[$Name].Add( ( $Columns -replace ' ',"`t" ) )
	$script:tables[$Name].Add( ( $Types -replace ' ',"`t" ) )
	$script:tables[$Name].Add( ( "$Name $Keys" -replace ' ',"`t" ) )
}

function Add-Row( $Name, [string[]] $Fields ) {

	foreach ( $field in $Fields ) {
		if ( $field -cmatch '[^ -~]' ) {
			throw "Unsupported character in table $Name."
		}
	}

	$script:tables[$Name].Add( ( $Fields -join "`t" ) )
}

function Get-Identity( [string] $Value ) {

	$hash = [Security.Cryptography.SHA256]::Create()

	try {
		$bytes = $hash.ComputeHash( [Text.Encoding]::UTF8.GetBytes( 'sybrew/AgentsWSL/msi/' + $Value.ToLowerInvariant() ) )

		return ( [BitConverter]::ToString( $bytes ) ).Replace( '-', '' )
	} finally {
		$hash.Dispose()
	}
}

function Get-StableGuid( [string] $Value ) {

	$digest = ( Get-Identity $Value ).Substring( 0, 32 )

	return ([guid]::ParseExact( $digest, 'N' )).ToString( 'B' ).ToUpperInvariant()
}

function Add-Stream( $Table, $Column, $Key, $Path ) {

	$view   = $db.OpenView( "INSERT INTO ``$Table`` (``Name``, ``$Column``) VALUES (?, ?)" )
	$record = $installer.CreateRecord( 2 )
	$record.StringData(1) = $Key
	[void] $record.SetStream( 2, $Path )
	[void] $view.Execute( $record )
	[void] $view.Close()
}

$tables     = [ordered]@{}
$cabMembers = [Collections.Generic.List[string]]::new()
$root       = Split-Path -Parent $PSScriptRoot

if ( Test-Path -LiteralPath $work ) {
	throw 'The temporary build directory already exists.'
}

try {
	[void] [IO.Directory]::CreateDirectory( $work )
	[void] [IO.Directory]::CreateDirectory( ( Join-Path $work 'files' ) )

	Add-Table Property 'Property Value' 's72 l0' 'Property'
	Add-Table Directory 'Directory Directory_Parent DefaultDir' 's72 S72 l255' 'Directory'
	Add-Table Feature 'Feature Feature_Parent Title Description Display Level Directory_ Attributes' 's38 S38 L64 L255 I2 i2 S72 i2' 'Feature'
	Add-Table Component 'Component ComponentId Directory_ Attributes Condition KeyPath' 's72 S38 s72 i2 S255 S72' 'Component'
	Add-Table FeatureComponents 'Feature_ Component_' 's38 s72' 'Feature_ Component_'
	Add-Table File 'File Component_ FileName FileSize Version Language Attributes Sequence' 's72 s72 l255 i4 S72 S20 I2 i2' 'File'
	Add-Table Media 'DiskId LastSequence DiskPrompt Cabinet VolumeLabel Source' 'i2 i2 L64 S255 S32 S72' 'DiskId'
	Add-Table Shortcut 'Shortcut Directory_ Name Component_ Target Arguments Description Hotkey Icon_ IconIndex ShowCmd WkDir' 's72 s72 l128 s72 s72 S255 L255 I2 S72 I2 I2 S72' 'Shortcut'
	Add-Table Upgrade 'UpgradeCode VersionMin VersionMax Language Attributes Remove ActionProperty' 's38 S20 S20 S255 i4 S255 s72' 'UpgradeCode VersionMin VersionMax Language Attributes'
	Add-Table Registry 'Registry Root Key Name Value Component_' 's72 i2 l255 L255 L0 s72' 'Registry'
	Add-Table AppSearch 'Property Signature_' 's72 s72' 'Property Signature_'
	Add-Table RegLocator 'Signature_ Root Key Name Type' 's72 i2 s255 S255 I2' 'Signature_'
	Add-Table Signature 'Signature FileName MinVersion MaxVersion MinSize MaxSize MinDate MaxDate Languages' 's72 s255 S20 S20 I4 I4 I4 I4 S255' 'Signature'
	Add-Table LaunchCondition 'Condition Description' 's255 l255' 'Condition'
	Add-Table CustomAction 'Action Type Source Target' 's72 i2 S72 S255' 'Action'

	# A rebuilt MSI replaces an earlier build of the same version. Keep the
	# upgrade family and component identities stable across these replacements.
	$upgrade           = '{CFE59CEE-15AF-4682-A4C5-2379065479B4}'
	$upgradeAttributes = 1 -bor 512  # MigrateFeatures and VersionMaxInclusive.
	$properties = [ordered]@{
		ProductName            = 'AgentSubSystem'
		Manufacturer           = 'Sybre Waaijer'
		ProductVersion         = $Version
		ProductLanguage        = '1033'
		# A rebuilt version can have different binaries with the same file version.
		REINSTALLMODE          = 'amus'
		# The handoff closes only this tray UI. Let Restart Manager detect any
		# new file locks without shutting down editors, terminals or SSH sessions.
		MSIRESTARTMANAGERCONTROL = 'DisableShutdown'
		ProductCode            = [guid]::NewGuid().ToString( 'B' ).ToUpperInvariant()
		UpgradeCode            = $upgrade
		ARPPRODUCTICON         = 'AppIcon'
		ARPURLINFOABOUT        = 'https://github.com/sybrew/AgentSubsystemWSL'
		SecureCustomProperties = 'OLDERPRODUCTS;NEWERPRODUCTS;SYSTEMBUILD;AGENTSUBSYSTEM_DEFEROPEN'
	}

	foreach ( $entry in $properties.GetEnumerator() ) {
		Add-Row Property @( $entry.Key, $entry.Value )
	}

	Add-Row Directory @( 'TARGETDIR', '', 'SourceDir' )
	Add-Row Directory @( 'LocalAppDataFolder', 'TARGETDIR', '.' )
	Add-Row Directory @( 'Programs', 'LocalAppDataFolder', 'Programs' )
	Add-Row Directory @( 'INSTALLDIR', 'Programs', 'AgentsWSL' )
	Add-Row Directory @( 'ProgramMenuFolder', 'TARGETDIR', '.' )
	Add-Row Feature @( 'Runtime', '', 'AgentSubSystem', '', 1, 1, 'INSTALLDIR', 0 )

	# The runtime has a flat root plus one level of known source and asset directories.
	# Reject other trees and links before entering them.
	$files = @( foreach ( $item in Get-ChildItem -LiteralPath $payload -Force ) {
		if ( $item.LinkType ) {
			throw "Runtime member is a link: $($item.Name)"
		}

		if ( $item.PSIsContainer ) {
			if ( $item.Name -cnotin 'app','assets','config','docs','guest','setup','windows' ) {
				throw "Unexpected runtime directory: $($item.Name)"
			}

			foreach ( $child in Get-ChildItem -LiteralPath $item.FullName -Force ) {
				if ( $child.PSIsContainer -or $child.LinkType ) {
					throw "Unexpected runtime member: $($child.Name)"
				}
				$child
			}
		} else {
			$item
		}
	} )
	$dirs  = @{ '' = 'INSTALLDIR' }
	$seq   = 0

	foreach ( $file in ( $files | Sort-Object FullName ) ) {
		$relative = $file.FullName.Substring( $payload.Length + 1 ).Replace( '\', '/' )

		if ( $relative -cnotmatch '^(?:[a-zA-Z0-9_-]+/)*[a-zA-Z0-9][a-zA-Z0-9_.-]*$' ) {
			throw "Unexpected runtime member: $relative"
		}

		$directory = ''
		$parts     = $relative.Split( '/' )

		for ( $i = 0; $i -lt $parts.Length - 1; ++$i ) {
			$parent    = $dirs[$directory]
			$directory = ( $directory + '/' + $parts[$i] ).TrimStart( '/' )

			if ( -not $dirs.ContainsKey( $directory ) ) {
				$dirs[$directory] = 'D' + ( Get-Identity $directory ).Substring( 0, 24 )
				Add-Row Directory @( $dirs[$directory], $parent, $parts[$i] )
			}
		}

		$digest    = Get-Identity $relative
		$fileId    = 'F' + $digest.Substring( 0, 24 )
		$component = 'C' + $digest.Substring( 0, 24 )
		$shortName = ( 'F' + $digest.Substring( 0, 7 ) + '|' + $file.Name )
		$versioned = $null

		if ( $file.Extension -ieq '.exe' ) {
			$info = [Diagnostics.FileVersionInfo]::GetVersionInfo( $file.FullName )
			$versioned = $info.FileVersion
		}

		++$seq
		Add-Row Component @( $component, ( Get-StableGuid "component/$relative" ), $dirs[$directory], 256, '', $fileId )
		Add-Row FeatureComponents @( 'Runtime', $component )
		Add-Row File @( $fileId, $component, $shortName, $file.Length, $versioned, '', 512, $seq )
		[IO.File]::Copy( $file.FullName, ( Join-Path $work "files/$fileId" ) )
		$cabMembers.Add( "files\$fileId $fileId" )

		if ( $relative -ceq 'Setup.cmd' ) {
			$setupFile = $fileId
		}
	}

	# Setup provisions the guest and registers the launcher only when explicitly opened.
	Add-Row Component @( 'SetupLink', ( Get-StableGuid 'component/setup-link' ), 'ProgramMenuFolder', 260, '', 'SetupLinkKey' )
	Add-Row FeatureComponents @( 'Runtime', 'SetupLink' )
	Add-Row Registry @( 'SetupLinkKey', 1, 'Software\Sybrew\AgentsWSL\Installer', 'Path', '[INSTALLDIR]', 'SetupLink' )
	Add-Row Shortcut @(
		'SetupShortcut', 'ProgramMenuFolder', 'AWSLSET|Set up AgentSubSystem', 'SetupLink',
		"[#$setupFile]", '', 'Set up the WSL 2 workspace for coding agents and SSH IDEs.',
		'', 'AppIcon', 0, 1, 'INSTALLDIR'
	)
	Add-Row Media @( 1, $seq, '', '#payload.cab', '', '' )
	Add-Row Upgrade @( $upgrade, '', $Version, '', $upgradeAttributes, '', 'OLDERPRODUCTS' )
	Add-Row Upgrade @( $upgrade, $Version, '', '', 2, '', 'NEWERPRODUCTS' )
	Add-Row AppSearch @( 'SYSTEMBUILD', 'WindowsBuild' )
	Add-Row RegLocator @( 'WindowsBuild', 2, 'SOFTWARE\Microsoft\Windows NT\CurrentVersion', 'CurrentBuildNumber', 18 )
	Add-Row LaunchCondition @(
		'Installed OR (Msix64 AND NOT Arm64 AND MsiNTProductType=1 AND SYSTEMBUILD >= 22000 AND NOT ALLUSERS)',
		'Install AgentSubSystem for the current user on Windows 11 x64.'
	)
	Add-Row LaunchCondition @( 'Installed OR NOT NEWERPRODUCTS', 'A newer version of AgentSubSystem is installed.' )

	# Type 2 is an embedded executable. Commit (512) + in-script (1024) run it only
	# after a successful uninstall, with the current user's token. A major upgrade
	# keeps all registrations pointing at the shared install location.
	Add-Row CustomAction @( 'ClearStartup', 1538, 'CleanupExe', '"[INSTALLDIR]."' )
	# CheckRuntimeFiles calls this action again on Retry if the tray app was busy.
	Add-Row CustomAction @( 'CloseRunningTray', 2, 'CleanupExe', '--close "[INSTALLDIR]."' )
	# Opening the UI is best effort after InstallFinalize has committed the product.
	Add-Row CustomAction @( 'OpenInstalledApp', 66, 'CleanupExe', '--open "[INSTALLDIR]."' )
	# Immediate, before InstallValidate can ask Restart Manager to close a running session.
	Add-Row CustomAction @( 'CheckRuntimeFiles', 1, 'RuntimeCheckDll', 'CheckRuntimeFiles' )
	$execute = [ordered]@{
		FindRelatedProducts    = 25
		AppSearch              = 50
		LaunchConditions       = 100
		ValidateProductID      = 700
		CostInitialize         = 800
		FileCost               = 900
		CostFinalize           = 1000
		CheckRuntimeFiles      = 1300
		InstallValidate        = 1400
		InstallInitialize      = 1500
		ProcessComponents      = 1600
		UnpublishFeatures      = 1800
		RemoveRegistryValues   = 2600
		RemoveShortcuts        = 3200
		RemoveFiles            = 3500
		InstallFiles           = 4000
		# Copy files before removing the old product. Windows can roll back a
		# failed copy before either product's per-user registration changes.
		InstallExecute         = 4100
		RemoveExistingProducts = 4200
		CreateShortcuts        = 4500
		WriteRegistryValues    = 5000
		RegisterUser           = 6000
		RegisterProduct        = 6100
		PublishFeatures        = 6300
		PublishProduct         = 6400
		ClearStartup           = 6500
		InstallFinalize        = 6600
		OpenInstalledApp       = 6700
	}

	foreach ( $table in 'InstallExecuteSequence', 'AdminExecuteSequence' ) {
		Add-Table $table 'Action Condition Sequence' 's72 S255 I2' 'Action'

		foreach ( $action in $execute.GetEnumerator() ) {
			if ( $table -eq 'AdminExecuteSequence' -and
				 $action.Key -notin 'CostInitialize','FileCost','CostFinalize','InstallValidate','InstallInitialize','InstallFiles','InstallFinalize' ) {
				continue
			}

			$condition = switch ( $action.Key ) {
				'ClearStartup'       { 'REMOVE~="ALL" AND NOT UPGRADINGPRODUCTCODE' }
				'CheckRuntimeFiles'  { 'NOT UPGRADINGPRODUCTCODE' }
				'OpenInstalledApp'   { 'NOT REMOVE AND NOT UPGRADINGPRODUCTCODE AND NOT AGENTSUBSYSTEM_DEFEROPEN AND NOT (&Runtime=2)' }
				default              { '' }
			}
			Add-Row $table @( $action.Key, $condition, $action.Value )
		}

		if ( $table -eq 'AdminExecuteSequence' ) {
			Add-Row $table @( 'InstallAdminPackage', '', 3900 )
		}
	}

	$directives = @(
		'.OPTION EXPLICIT', '.Set CabinetNameTemplate=payload.cab', '.Set DiskDirectory1=.',
		'.Set Cabinet=on', '.Set Compress=on', '.Set CompressionType=MSZIP',
		'.Set MaxDiskSize=0', '.Set MaxCabinetSize=0'
	)
	[IO.File]::WriteAllLines( ( Join-Path $work 'payload.ddf' ), [string[]] ( $directives + $cabMembers.ToArray() ), [Text.Encoding]::ASCII )
	Push-Location -LiteralPath $work

	try {
		& "$env:SystemRoot/System32/makecab.exe" /F payload.ddf | Out-Null

		if ( $LASTEXITCODE ) {
			throw 'Windows cabinet creation failed.'
		}
	} finally {
		Pop-Location
	}

	& ( Join-Path $PSScriptRoot 'Invoke-NativeCompiler.ps1' ) -ScriptName 'Compile-Msi.cmd' -WorkingDirectory $work
	$compiler = Join-Path $env:SystemRoot 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
	$cleanup  = Join-Path $work 'cleanup.exe'
	$sources = @(
		( Join-Path $PSScriptRoot 'MsiCleanup.cs' )
		( Join-Path $PSScriptRoot 'MsiTrayHandoff.cs' )
		( Join-Path $root 'windows/AgentsWSL.CodexPreferences.cs' )
		( Join-Path $root 'windows/AgentsWSL.SetupLaunch.cs' )
		( Join-Path $root 'windows/Shortcut.cs' )
		( Join-Path $root 'windows/AgentsWSL.ExplorerMenus.cs' )
	)
	& $compiler /nologo /target:winexe /platform:x64 /optimize+ /reference:Microsoft.CSharp.dll /reference:System.Management.dll "/out:$cleanup" @sources

	if ( $LASTEXITCODE ) {
		throw 'Could not compile uninstall registration cleanup.'
	}

	$installer = New-Object -ComObject WindowsInstaller.Installer
	$msi       = Join-Path $work 'package.msi'
	$db        = $installer.OpenDatabase( $msi, 3 )

	foreach ( $entry in $tables.GetEnumerator() ) {
		$fileName = $entry.Key + '.idt'
		[IO.File]::WriteAllLines( ( Join-Path $work $fileName ), $entry.Value, [Text.Encoding]::ASCII )
		[void] $db.Import( $work, $fileName )
	}

	foreach ( $table in 'Binary','Icon' ) {
		$view = $db.OpenView( "CREATE TABLE ``$table`` (``Name`` CHAR(72) NOT NULL, ``Data`` OBJECT NOT NULL PRIMARY KEY ``Name``)" )
		[void] $view.Execute()
		[void] $view.Close()
	}

	Add-Stream '_Streams' 'Data' 'payload.cab' ( Join-Path $work 'payload.cab' )
	Add-Stream 'Binary'   'Data' 'CleanupExe' $cleanup
	Add-Stream 'Binary'   'Data' 'RuntimeCheckDll' ( Join-Path $work 'MsiRuntimeCheck.dll' )
	Add-Stream 'Icon'     'Data' 'AppIcon' ( Join-Path $payload 'assets/AgentsWSL.ico' )

	$summary = $db.SummaryInformation( 10 )
	$summary.Property(2)  = 'Installation Database'
	$summary.Property(3)  = 'AgentSubSystem'
	$summary.Property(4)  = 'Sybre Waaijer'
	$summary.Property(7)  = 'x64;1033'
	$summary.Property(9)  = [guid]::NewGuid().ToString( 'B' ).ToUpperInvariant()
	$summary.Property(14) = 500  # Windows Installer 5.0
	$summary.Property(15) = 10   # Compressed source, per-user package without elevation.
	[void] $summary.Persist()
	[void] $db.Commit()
	[IO.File]::Copy( $msi, $output )
} finally {
	foreach ( $var in 'summary','view','db','installer' ) {
		$value = Get-Variable -Name $var -ValueOnly -ErrorAction SilentlyContinue

		if ( $value -and [Runtime.InteropServices.Marshal]::IsComObject( $value ) ) {
			[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $value )
		}
	}

	[GC]::Collect()
	[GC]::WaitForPendingFinalizers()

	if ( [IO.Directory]::Exists( $work ) -and ( Split-Path -Parent ( Resolve-Path -LiteralPath $work ).Path ) -eq $tempRoot ) {
		[IO.Directory]::Delete( $work, $true )
	}
}
