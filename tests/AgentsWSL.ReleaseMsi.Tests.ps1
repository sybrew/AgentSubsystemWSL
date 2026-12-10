# Verify the MSI byte-for-byte against the release runtime without provisioning WSL.
[CmdletBinding()]
param(
	[Parameter(Mandatory)][string] $MsiPath,
	[Parameter(Mandatory)][string] $PayloadDirectory,
	[Parameter(Mandatory)][string] $Version,
	[switch] $Lifecycle,
	[string] $SameVersionMsiPath,
	[string] $SetupPath
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$package  = ( Get-Item -LiteralPath $MsiPath ).FullName
$payload  = ( Get-Item -LiteralPath $PayloadDirectory ).FullName
$tempRoot = [IO.Path]::GetFullPath( [IO.Path]::GetTempPath() ).TrimEnd( '\' )
$work     = Join-Path $tempRoot ( 'agents-msi-test-' + [guid]::NewGuid().ToString( 'N' ) )

if ( ( [bool] $SameVersionMsiPath -ne [bool] $SetupPath ) -or ( $SetupPath -and -not $Lifecycle ) ) {
	throw 'Use -Lifecycle, -SameVersionMsiPath and -SetupPath together to test an independent rebuild.'
}

if ( Test-Path -LiteralPath $work ) {
	throw 'The temporary test directory already exists.'
}

function Assert-Msi( $Condition, $Message ) {
	if ( -not $Condition ) {
		throw "MSI: $Message"
	}
}

function Get-DbValue( $Database, [string] $Sql ) {

	$view = $Database.OpenView( $Sql )
	[void] $view.Execute()

	try {
		$first = $view.Fetch()

		if ( $first ) {
			return $first.StringData(1)
		}
	} finally {
		[void] $view.Close()
		[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $view )
	}
}

function Invoke-DbQuery( $Database, [string] $Sql ) {

	$view = $Database.OpenView( $Sql )
	[void] $view.Execute()
	[void] $view.Close()
	[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $view )
}

function Invoke-Installer( [string] $Options, [int] $Expected = 0 ) {

	$log     = Join-Path $work ( [guid]::NewGuid().ToString( 'N' ) + '.log' )
	$elapsed = [Diagnostics.Stopwatch]::StartNew()

	# Windows Installer serializes transactions across the whole machine.
	do {
		$run = Start-Process -FilePath "$env:SystemRoot/System32/msiexec.exe" -WindowStyle Hidden -Wait -PassThru -ArgumentList "$Options /qn /norestart /l*v `"$log`""

		if ( $run.ExitCode -ne 1618 -or $elapsed.Elapsed.TotalSeconds -ge 90 ) { break }
		Start-Sleep -Seconds 3
	} while ( $true )

	if ( $run.ExitCode -ne $Expected ) {
		Select-String -LiteralPath $log -Pattern '^Action ended .*Return value 3|^DEBUG: Error [0-9]+' | Select-Object -Last 8 | ForEach-Object Line
		throw "Windows Installer returned $($run.ExitCode), expected $Expected."
	}

	if ( $Options.Contains( 'TESTROLLBACK=1' ) ) {
		Assert-Msi ( Select-String -LiteralPath $log -SimpleMatch 'Test rollback' -Quiet ) 'the installer failed before reaching the rollback injection'
	}
}

function New-TestId {
	return [guid]::NewGuid().ToString( 'B' ).ToUpperInvariant()
}

function Get-MsiIdentity( $Database ) {

	$product = Get-DbValue $Database 'SELECT `Value` FROM `Property` WHERE `Property`=''ProductCode'''
	$family  = Get-DbValue $Database 'SELECT `Value` FROM `Property` WHERE `Property`=''UpgradeCode'''
	$number  = Get-DbValue $Database 'SELECT `Value` FROM `Property` WHERE `Property`=''ProductVersion'''
	$older   = Get-DbValue $Database 'SELECT `VersionMax` FROM `Upgrade` WHERE `ActionProperty`=''OLDERPRODUCTS'' AND `Attributes`=513'
	$newer   = Get-DbValue $Database 'SELECT `VersionMin` FROM `Upgrade` WHERE `ActionProperty`=''NEWERPRODUCTS'' AND `Attributes`=2'
	$execute = Get-DbValue $Database 'SELECT `Sequence` FROM `InstallExecuteSequence` WHERE `Action`=''InstallExecute'''
	$remove  = Get-DbValue $Database 'SELECT `Sequence` FROM `InstallExecuteSequence` WHERE `Action`=''RemoveExistingProducts'''
	$copy    = Get-DbValue $Database 'SELECT `Sequence` FROM `InstallExecuteSequence` WHERE `Action`=''InstallFiles'''
	$publish = Get-DbValue $Database 'SELECT `Sequence` FROM `InstallExecuteSequence` WHERE `Action`=''RegisterProduct'''
	Assert-Msi ( $number -ceq $Version ) 'version does not match the tag'
	Assert-Msi ( $older -ceq $number -and $newer -ceq $number ) 'upgrades must include the same version and reject higher versions'
	Assert-Msi ( $copy -and [int] $copy -lt [int] $execute -and [int] $execute -lt 4150 -and
		4150 -lt [int] $remove -and [int] $remove -lt [int] $publish ) 'the old product must remain registered while the new files are installed'
	$info = $Database.SummaryInformation( 0 )

	try {
		return @{ Product = $product; Family = $family; Package = $info.Property(9) }
	} finally {
		[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $info )
	}
}

# Exercise the compiled setup code in a private cache, without running its entry point.
function Test-SetupCache( $Launcher ) {

	$cache    = Join-Path $work 'Installer Cache'
	$method   = $Launcher.GetMethod( 'CacheInstaller', [Reflection.BindingFlags]'Static,NonPublic' )
	$digest   = ( Get-FileHash -LiteralPath $package ).Hash
	$expected = Join-Path ( Join-Path $cache $digest ) ( [IO.Path]::GetFileName( $package ) )

	foreach ( $attempt in 1, 2, 3 ) {
		if ( $attempt -eq 3 ) {
			# Check the failure path, then let setup refill its private cache.
			[IO.File]::WriteAllBytes( $expected, [byte[]]@( 0 ) )

			try {
				$method.Invoke( $null, @( [string] $cache ) ).Dispose()
				throw 'Setup accepted a corrupted cached MSI.'
			} catch {
				if ( $_.Exception.GetBaseException() -isnot [IO.InvalidDataException] ) { throw }
			}
			[IO.File]::Delete( $expected )
		}

		$source = $method.Invoke( $null, @( [string] $cache ) )

		try {
			Assert-Msi ( $source.Name -ceq $expected ) 'setup changed the original MSI filename or cache location'
			$source.Position = 0
			Assert-Msi ( ( Get-FileHash -InputStream $source ).Hash -ceq $digest ) 'setup cached a different MSI'
		} finally {
			$source.Dispose()
		}
	}

	return $expected
}

# Make throwaway installer identities so the lifecycle test also works for a developer
# who already has the production package. Keep the actual product and user files untouched.
function New-FixtureMsi( $Name, $Number, $Product, $Source = $package ) {

	$folder = [IO.Directory]::CreateDirectory( ( Join-Path $work $Name ) )
	$copy   = Join-Path $folder.FullName ( [IO.Path]::GetFileName( $Source ) )
	[IO.File]::Copy( $Source, $copy )
	$db = $installer.OpenDatabase( $copy, 1 )

	try {
		$properties = @{
			ProductCode    = $Product
			ProductName    = "AgentSubSystem installer test $token"
			ProductVersion = $Number
			UpgradeCode    = $upgrade
		}

		foreach ( $entry in $properties.GetEnumerator() ) {
			Invoke-DbQuery $db ( "UPDATE ``Property`` SET ``Value``='{0}' WHERE ``Property``='{1}'" -f $entry.Value, $entry.Key )
		}

		Invoke-DbQuery $db 'DELETE FROM `Upgrade`'
		Invoke-DbQuery $db "INSERT INTO ``Upgrade`` (``UpgradeCode``, ``VersionMax``, ``Attributes``, ``ActionProperty``) VALUES ('$upgrade', '$Number', 513, 'OLDERPRODUCTS')"
		Invoke-DbQuery $db "INSERT INTO ``Upgrade`` (``UpgradeCode``, ``VersionMin``, ``Attributes``, ``ActionProperty``) VALUES ('$upgrade', '$Number', 2, 'NEWERPRODUCTS')"
		# Use a unique Start entry, registry key and component family for this test.
		Invoke-DbQuery $db "UPDATE ``Shortcut`` SET ``Name``='AWSLTEST|MSI test $token' WHERE ``Shortcut``='SetupShortcut'"
		Invoke-DbQuery $db "UPDATE ``Registry`` SET ``Key``='Software\Sybrew\InstallerTests\$token' WHERE ``Registry``='SetupLinkKey'"
		$view = $db.OpenView( 'SELECT `Component` FROM `Component`' )
		[void] $view.Execute()

		while ( $record = $view.Fetch() ) {
			$key = $record.StringData(1)

			if ( -not $componentIds.ContainsKey( $key ) ) {
				$componentIds[$key] = New-TestId
			}

			Invoke-DbQuery $db "UPDATE ``Component`` SET ``ComponentId``='$($componentIds[$key])' WHERE ``Component``='$key'"
		}

		[void] $view.Close()
		# Hosted Windows runners use Server. On the supported client, also run the real OS check.
		$system = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'

		if ( $system.InstallationType -ne 'Client' ) {
			Invoke-DbQuery $db "DELETE FROM ``LaunchCondition`` WHERE ``Description``='Install AgentSubSystem for the current user on Windows 11 x64.'"
		}

		if ( $Name -ceq 'new' ) {
			$readme = $null
			$view   = $db.OpenView( 'SELECT `FileName`, `Component_` FROM `File`' )
			[void] $view.Execute()

			while ( $record = $view.Fetch() ) {
				if ( $record.StringData(1).EndsWith( '|README.md' ) ) {
					$readme = $record.StringData(2)
					break
				}
			}

			[void] $view.Close()
			Assert-Msi $readme 'missing README file in upgrade fixture'

			# One file changes its destination in the upgrade fixture. Give it a new component.
			Invoke-DbQuery $db "UPDATE ``File`` SET ``FileName``='TESTNEW|README.UpdateTest.md' WHERE ``Component_``='$readme'"
			Invoke-DbQuery $db "UPDATE ``Component`` SET ``ComponentId``='$( New-TestId )' WHERE ``Component``='$readme'"
		}

		if ( $Name -ceq 'rebuilt' ) {
			# Fail after writing the new files, before retiring the installed product.
			Invoke-DbQuery $db 'INSERT INTO `CustomAction` (`Action`, `Type`, `Target`) VALUES (''TestRollback'', 19, ''Test rollback'')'
			Invoke-DbQuery $db 'INSERT INTO `InstallExecuteSequence` (`Action`, `Condition`, `Sequence`) VALUES (''TestRollback'', ''TESTROLLBACK'', 4150)'
		}
		$summary = $db.SummaryInformation( 1 )
		$summary.Property(9) = New-TestId
		[void] $summary.Persist()
		[void] $db.Commit()
	} finally {
		foreach ( $var in 'summary','view','record','db' ) {
			$value = Get-Variable -Name $var -ValueOnly -ErrorAction SilentlyContinue

			if ( $value -and [Runtime.InteropServices.Marshal]::IsComObject( $value ) ) {
				[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $value )
			}
		}
	}

	return $copy
}

$installer = New-Object -ComObject WindowsInstaller.Installer
$db        = $installer.OpenDatabase( $package, 0 )
$summary   = $null
$cleaned   = $true

try {
	[void] [IO.Directory]::CreateDirectory( $work )
	$identity = Get-MsiIdentity $db
	$name     = Get-DbValue $db "SELECT ``Value`` FROM ``Property`` WHERE ``Property``='ProductName'"
	$link     = Get-DbValue $db "SELECT ``Name`` FROM ``Shortcut`` WHERE ``Shortcut``='SetupShortcut'"
	Assert-Msi ( $name -ceq 'AgentSubSystem' -and $link -ceq 'AWSLSET|Set up AgentSubSystem' ) 'incorrect product or setup shortcut display name'
	$scope = Get-DbValue $db "SELECT ``Condition`` FROM ``LaunchCondition`` WHERE ``Description``='Install AgentSubSystem for the current user on Windows 11 x64.'"
	Assert-Msi ( $scope -cmatch 'NOT ALLUSERS' -and $scope -cmatch 'SYSTEMBUILD >= 22000' ) 'missing per-user Windows 11 requirement'
	$cleanup = Get-DbValue $db "SELECT ``Condition`` FROM ``InstallExecuteSequence`` WHERE ``Action``='ClearStartup'"
	Assert-Msi ( $cleanup -ceq 'REMOVE~="ALL" AND NOT UPGRADINGPRODUCTCODE' ) 'uninstall registration cleanup would also run on an upgrade'
	$summary = $db.SummaryInformation( 0 )
	Assert-Msi ( $summary.Property(7) -ceq 'x64;1033' -and $summary.Property(15) -eq 10 ) 'expected x64 per-user embedded cabinet'

	$image = Join-Path $work 'image'
	Invoke-Installer "/a `"$package`" TARGETDIR=`"$image`""
	$expanded = ( Get-ChildItem -LiteralPath $image -Filter 'Setup.cmd' -File -Recurse ).DirectoryName
	Assert-Msi ( $expanded -and ( @( $expanded ).Count -eq 1 ) ) 'administrative image missing a unique runtime directory'
	$files = @( Get-ChildItem -LiteralPath $payload -Recurse -File -Force )
	Assert-Msi ( @( Get-ChildItem -LiteralPath $expanded -Recurse -File -Force ).Count -eq $files.Count ) 'payload count mismatch'

	foreach ( $file in $files ) {
		$target = Join-Path $expanded ( $file.FullName.Substring( $payload.Length + 1 ) )
		Assert-Msi ( ( Get-FileHash -LiteralPath $target ).Hash -ceq ( Get-FileHash -LiteralPath $file.FullName ).Hash ) "file mismatch for $($file.Name)"
	}

	Write-Output "PASS  MSI metadata and all $($files.Count) runtime files match the portable release."

	if ( $Lifecycle ) {
		$token        = [guid]::NewGuid().ToString( 'N' )
		$upgrade      = New-TestId
		$oldProduct   = New-TestId
		$newProduct   = New-TestId
		$componentIds = @{}
		$location     = Join-Path $work 'installed'
		$shortcut     = Join-Path ( [Environment]::GetFolderPath( 'Programs' ) ) "MSI test $token.lnk"
		$sentinel     = Join-Path $location 'operator-file.txt'
		$products     = @( $oldProduct, $newProduct )
		$priorBuild   = $package

		if ( $SameVersionMsiPath ) {
			$priorBuild = ( Get-Item -LiteralPath $SameVersionMsiPath ).FullName
			$priorDb    = $installer.OpenDatabase( $priorBuild, 0 )

			try {
				$prior = Get-MsiIdentity $priorDb
				Assert-Msi ( $prior.Family -eq $identity.Family ) 'independent builds must share an upgrade code'
				Assert-Msi ( $prior.Package -ne $identity.Package -and $prior.Product -ne $identity.Product ) 'independent builds need distinct package and product codes'
			} finally {
				[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $priorDb )
			}

			$setup      = ( Get-Item -LiteralPath $SetupPath ).FullName
			$launcher   = [Reflection.Assembly]::Load( [IO.File]::ReadAllBytes( $setup ) ).GetType( 'SetupLauncher', $true )
			$options    = $launcher.GetMethod( 'GetInstallerArguments', [Reflection.BindingFlags]'Static,NonPublic' )
			$cached     = Test-SetupCache $launcher
			$rebuiltId  = New-TestId
			$products  += $rebuiltId
			$rebuilt    = New-FixtureMsi 'rebuilt' '0.0.2' $rebuiltId $cached
		}

		$first = New-FixtureMsi 'old' '0.0.1' $oldProduct
		$next  = New-FixtureMsi 'new' '0.0.2' $newProduct $priorBuild
		$cleaned = $false
		[GC]::Collect()
		[GC]::WaitForPendingFinalizers()

		try {
			Invoke-Installer "/i `"$first`" INSTALLDIR=`"$location`""
			Assert-Msi ( [IO.File]::Exists( $shortcut ) ) 'installer did not create its Start shortcut'
			[IO.File]::WriteAllText( $sentinel, 'operator-owned' )
			[IO.File]::Delete( ( Join-Path $location 'Setup.cmd' ) )
			Invoke-Installer "/fa `"$first`" INSTALLDIR=`"$location`""
			Assert-Msi ( [IO.File]::Exists( ( Join-Path $location 'Setup.cmd' ) ) ) 'repair failed to restore a missing file'
			Invoke-Installer "/i `"$next`" INSTALLDIR=`"$location`""
			Assert-Msi ( $installer.ProductState( $oldProduct ) -eq -1 -and $installer.ProductState( $newProduct ) -eq 5 ) 'major upgrade failed to replace the old product'
			Assert-Msi ( ( Test-Path -LiteralPath ( Join-Path $location 'README.UpdateTest.md' ) ) -and
				-not ( Test-Path -LiteralPath ( Join-Path $location 'README.md' ) ) ) 'upgrade did not replace the old application files'
			$current = $newProduct

			if ( $SameVersionMsiPath ) {
				$install = $options.Invoke( $null, @( [string] $rebuilt ) )
				Assert-Msi ( $install -ceq "/i `"$rebuilt`"" ) 'setup chose repair for an independent build'
				Invoke-Installer "$install INSTALLDIR=`"$location`" TESTROLLBACK=1" 1603
				Assert-Msi ( $installer.ProductState( $newProduct ) -eq 5 -and $installer.ProductState( $rebuiltId ) -eq -1 -and
					[IO.File]::Exists( ( Join-Path $location 'README.UpdateTest.md' ) ) -and
					-not [IO.File]::Exists( ( Join-Path $location 'README.md' ) ) ) 'a failed rebuild did not restore the previous installation'

				Invoke-Installer "$install INSTALLDIR=`"$location`""
				$current = $rebuiltId
				Assert-Msi ( $installer.ProductState( $newProduct ) -eq -1 -and $installer.ProductState( $current ) -eq 5 ) 'same-version upgrade failed to replace the first build'
				Assert-Msi ( [IO.File]::Exists( ( Join-Path $location 'README.md' ) ) -and
					-not [IO.File]::Exists( ( Join-Path $location 'README.UpdateTest.md' ) ) ) 'same-version upgrade left stale files'

				foreach ( $file in $files ) {
					$target = Join-Path $location ( $file.FullName.Substring( $payload.Length + 1 ) )
					Assert-Msi ( ( Get-FileHash -LiteralPath $target ).Hash -ceq ( Get-FileHash -LiteralPath $file.FullName ).Hash ) "rebuild left a stale $($file.Name)"
				}

				# Reinstall the identical product from a new cache with the setup EXE's original filename.
				# Keep the second cache outside the digest directory to avoid exceeding MSI path limits.
				$requested = Join-Path $work 'Other Cache'
				[void] [IO.Directory]::CreateDirectory( $requested )
				$copy = Join-Path $requested ( [IO.Path]::GetFileName( $cached ) )
				[IO.File]::Copy( $rebuilt, $copy )
				$repair = $options.Invoke( $null, @( [string] $copy ) )
				Assert-Msi ( $repair -ceq "/i `"$copy`" REINSTALL=ALL REINSTALLMODE=vamus" ) 'setup omitted repair flags for the installed package'
				$setupFile = Join-Path $location 'Setup.cmd'
				$expected  = ( Get-FileHash -LiteralPath $setupFile ).Hash
				$code      = $installer.ProductInfo( $current, 'PackageCode' )
				[IO.File]::Delete( $setupFile )
				Invoke-Installer "$repair INSTALLDIR=`"$location`""
				Assert-Msi ( ( Get-FileHash -LiteralPath $setupFile ).Hash -ceq $expected -and
					$installer.ProductInfo( $current, 'PackageCode' ) -eq $code ) 'reinstall failed to restore the file and retain the same package'
				Write-Output 'PASS  Independent same-version MSI builds, rollback, setup cache and cross-directory reinstall.'
			}

			Invoke-Installer "/i `"$first`" INSTALLDIR=`"$location`"" 1603
			Assert-Msi ( $installer.ProductState( $current ) -eq 5 -and [IO.File]::Exists( $shortcut ) ) 'the rejected downgrade damaged the installed build'
			Invoke-Installer "/x $current INSTALLDIR=`"$location`""
			Assert-Msi ( -not [IO.File]::Exists( $shortcut ) ) 'Start shortcut survived uninstall'
			Assert-Msi ( -not [IO.File]::Exists( ( Join-Path $location 'AgentsWSL.exe' ) ) ) 'application file survived uninstall'
			Assert-Msi ( [IO.File]::ReadAllText( $sentinel ) -ceq 'operator-owned' ) 'uninstall removed an unrelated file'
			Write-Output 'PASS  Isolated MSI install, repair, upgrade, downgrade rejection and uninstall.'
		} finally {
			foreach ( $product in $products ) {
				if ( $installer.ProductState( $product ) -in 1, 5 ) {
					Invoke-Installer "/x $product INSTALLDIR=`"$location`""
				}
				Assert-Msi ( $installer.ProductState( $product ) -eq -1 ) 'the fixture is still registered'
			}
			$cleaned = $true
		}
	}
} finally {
	foreach ( $object in $summary, $db, $installer ) {
		if ( $object ) {
			[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $object )
		}
	}

	[GC]::Collect()
	[GC]::WaitForPendingFinalizers()

	# Keep the original MSI source if Windows still needs it for cleanup.
	if ( $cleaned -and [IO.Directory]::Exists( $work ) -and ( Split-Path -Parent ( Resolve-Path -LiteralPath $work ).Path ) -eq $tempRoot ) {
		[IO.Directory]::Delete( $work, $true )
	}
}
