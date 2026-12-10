# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Windows registers the native Explorer extension for the user who enables it.
function Get-AgentsModernMenuRegistration {
	Get-ItemProperty -LiteralPath 'HKCU:\Software\AgentsWSL\ExplorerIntegration' -ErrorAction SilentlyContinue
}

function Test-AgentsModernExplorerMenuEnabled( [string] $Directory ) {

	$registration = Get-AgentsModernMenuRegistration

	if ( -not $registration -or $registration.Family -notmatch '^Sybrew\.AgentsSubsystem\.Explorer_[a-z0-9]{13}$' ) { return $false }
	$package = Get-AppxPackage -Name 'Sybrew.AgentsSubsystem.Explorer' -ErrorAction SilentlyContinue |
		Where-Object PackageFamilyName -eq $registration.Family

	return [bool] $package
}

function Get-AgentsModernMenuPackage( [string] $Path ) {

	Add-Type -AssemblyName System.IO.Compression.FileSystem
	$archive = [IO.Compression.ZipFile]::OpenRead( $Path )

	try {
		$reader = [Xml.XmlReader]::Create( $archive.GetEntry('AppxManifest.xml').Open() )

		try {
			$document = [Xml.XmlDocument]::new()
			$document.Load( $reader )
		} finally { $reader.Dispose() }
		$identity = $document.DocumentElement.SelectSingleNode( "*[local-name()='Identity']" )

		if ( $identity.GetAttribute('Name') -cne 'Sybrew.AgentsSubsystem.Explorer' -or $identity.GetAttribute('ProcessorArchitecture') -ne 'x64' ) {
			throw 'The Explorer integration package has an unexpected identity. Repair the application.'
		}

		return [pscustomobject]@{
			Publisher = $identity.GetAttribute('Publisher')
			Version   = [version] $identity.GetAttribute('Version')
			Signed    = $null -ne $archive.GetEntry( 'AppxSignature.p7x' )
		}
	} finally { $archive.Dispose() }
}

function Install-AgentsDevelopmentMenu( [string] $Path ) {

	# Only Windows' unsigned developer-package operation is elevated. Bind it to these
	# exact bytes and the requesting account. UAC cancellation leaves the classic verbs usable.
	$sid    = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
	$digest = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
	$data   = [Convert]::ToBase64String( [Text.Encoding]::Unicode.GetBytes( $Path ) )
	$command = @'
$ErrorActionPreference = 'Stop'
if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne '{0}') {{ exit 2 }}
$system = [Environment]::SystemDirectory
$env:PSModulePath = [IO.Path]::Combine($system, 'WindowsPowerShell\v1.0\Modules')
Import-Module ([IO.Path]::Combine($env:PSModulePath, 'Appx\Appx.psd1')) -ErrorAction Stop
$path = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('{1}'))
$stream = [IO.File]::Open($path, 'Open', 'Read', 'Read')
$sha = [Security.Cryptography.SHA256]::Create()
try {{
    if ([BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','') -cne '{2}') {{ exit 3 }}
    Appx\Add-AppxPackage -Path $path -AllowUnsigned -ErrorAction Stop
}} finally {{ $sha.Dispose(); $stream.Dispose() }}
'@ -f $sid, $data, $digest
	$encoded = [Convert]::ToBase64String( [Text.Encoding]::Unicode.GetBytes( $command ) )
	$engine  = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
	$run     = Start-Process -FilePath $engine -ArgumentList "-NoProfile -NonInteractive -EncodedCommand $encoded" -WorkingDirectory ([Environment]::SystemDirectory) -Verb RunAs -WindowStyle Hidden -PassThru -Wait

	if ( $run.ExitCode -eq 2 ) { throw 'Windows needs consent from the same administrator account for this development build. A publisher-signed release also works for standard users.' }
	if ( $run.ExitCode -ne 0 ) { throw 'Windows did not register the development Explorer package. Check AppXDeployment-Server in Event Viewer for details.' }
}

function Set-AgentsModernExplorerMenu( [bool] $Enabled, [string] $Directory ) {

	$state = 'HKCU:\Software\AgentsWSL\ExplorerIntegration'
	$registration = Get-AgentsModernMenuRegistration

	if ( -not $Enabled ) {
		if ( -not $registration ) { return }

		if ( $registration.Family -notmatch '^Sybrew\.AgentsSubsystem\.Explorer_[a-z0-9]{13}$' ) {
			throw 'Unrecognized Explorer integration registration.'
		}

		foreach ( $package in (Get-AppxPackage -Name 'Sybrew.AgentsSubsystem.Explorer' -ErrorAction Stop) ) {
			if ( $package.PackageFamilyName -eq $registration.Family ) {
				Remove-AppxPackage -Package $package.PackageFullName -ErrorAction Stop
			}
		}
		Remove-Item -LiteralPath $state -ErrorAction Stop

		return
	}

	$payload  = Join-Path $Directory 'ExplorerMenu.msix'
	$identity = Get-AgentsModernMenuPackage $payload
	$packages = @( Get-AppxPackage -Name 'Sybrew.AgentsSubsystem.Explorer' -ErrorAction Stop )
	$current  = $packages | Where-Object Publisher -eq $identity.Publisher | Select-Object -First 1

	if ( $packages.Count -and (-not $current -or $packages.Count -gt 1) ) {
		throw 'A different publisher or development build supplies the Explorer integration. Turn off its main-menu option before switching builds.'
	}

	if ( -not $current -or [version] $current.Version -lt $identity.Version ) {
		if ( $identity.Signed ) {
			Add-AppxPackage -Path $payload -ErrorAction Stop
		} elseif ( $identity.Publisher -match 'OID\.2\.25\.311729368913984317654407730594956997722=1$' ) {
			Install-AgentsDevelopmentMenu $payload
		} else {
			throw 'The Explorer package is missing its publisher signature. Repair the application.'
		}
	}
	$current = Get-AppxPackage -Name 'Sybrew.AgentsSubsystem.Explorer' -ErrorAction Stop |
		Where-Object Publisher -eq $identity.Publisher | Select-Object -First 1

	if ( -not $current -or [version] $current.Version -lt $identity.Version ) { throw 'Windows did not confirm the requested Explorer package.' }
	[void] (New-Item -Path $state -Force -ErrorAction Stop)
	New-ItemProperty -LiteralPath $state -Name Family -Value $current.PackageFamilyName -PropertyType String -Force -ErrorAction Stop | Out-Null
	New-ItemProperty -LiteralPath $state -Name Directory -Value ([IO.Path]::GetFullPath($Directory).TrimEnd('\')) -PropertyType String -Force -ErrorAction Stop | Out-Null
}
