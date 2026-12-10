# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Build the Windows 11 folder commands from source with the x64 VC tools and Windows SDK.
[CmdletBinding()]
param(
	[Parameter(Mandatory)][string] $OutputPath,
	[Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string] $Version,
	[ValidatePattern('^[0-9a-fA-F]{40}$')][string] $CertificateThumbprint,
	[uri] $TimestampUrl
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$packageVersion = [version]( $Version + '.0' )

if ( $packageVersion.Major -gt 65535 -or $packageVersion.Minor -gt 65535 -or $packageVersion.Build -gt 65535 ) {
	throw 'Each MSIX version component must fit in an unsigned 16-bit integer.'
}

if ( $TimestampUrl -and ( -not $CertificateThumbprint -or $TimestampUrl.Scheme -notin 'http','https' ) ) {
	throw 'A timestamp service requires a signing certificate and an HTTP or HTTPS URL.'
}

$destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath( $OutputPath )

if ( [IO.Path]::GetExtension( $destination ) -ne '.msix' ) { throw 'Choose an .msix output path.' }

$sourceRoot = Split-Path -Parent $PSScriptRoot
$vswhere    = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'

if ( -not [IO.File]::Exists( $vswhere ) ) { throw 'Install Visual Studio Build Tools with Desktop development with C++.' }

$vc = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath

if ( -not $vc ) { throw 'The x64 Visual C++ build tools are missing.' }

$sdkRoots = foreach ( $registryPath in 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots', 'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots' ) {
	Get-ItemPropertyValue -LiteralPath $registryPath -Name 'KitsRoot10' -ErrorAction SilentlyContinue
}
$sdk = $sdkRoots | Select-Object -Unique | ForEach-Object {
	$bin = Join-Path $_ 'bin'

	if ( [IO.Directory]::Exists( $bin ) ) { Get-ChildItem -LiteralPath $bin -Directory }
} |
	Where-Object { $_.Name -match '^10\.0\.\d+\.\d+$' } |
	Sort-Object { [version]$_.Name } -Descending |
	ForEach-Object { Join-Path $_.FullName 'x64' } |
	Where-Object { [IO.File]::Exists( ( Join-Path $_ 'MakeAppx.exe' ) ) -and [IO.File]::Exists( ( Join-Path $_ 'SignTool.exe' ) ) } |
	Select-Object -First 1

if ( -not $sdk ) { throw 'Install the Windows SDK with the x64 MSIX packaging and signing tools.' }

$manifest = [xml][IO.File]::ReadAllText( ( Join-Path $PSScriptRoot 'ExplorerPackage.xml' ) )
$identity = $manifest.Package.Identity
$identity.SetAttribute( 'Version', $packageVersion.ToString() )

if ( $CertificateThumbprint ) {
	$cert = Get-Item -LiteralPath "Cert:\CurrentUser\My\$CertificateThumbprint"

	if ( -not $cert.HasPrivateKey ) { throw 'The selected certificate needs an accessible signing key.' }
	$identity.SetAttribute( 'Publisher', $cert.Subject )
}

$tempRoot = [IO.Path]::GetFullPath( [IO.Path]::GetTempPath() ).TrimEnd( '\' )
$work     = Join-Path $tempRoot ( 'agents-explorer-' + [guid]::NewGuid().ToString( 'N' ) )
$payload  = Join-Path $work 'payload'
$staged   = $destination + '.' + [guid]::NewGuid().ToString( 'N' ) + '.msix'
[void][IO.Directory]::CreateDirectory( $payload )

try {
	$manifest.Save( ( Join-Path $payload 'AppxManifest.xml' ) )
	[IO.File]::Copy( ( Join-Path $sourceRoot 'LICENSE' ), ( Join-Path $payload 'LICENSE.txt' ) )
	[IO.File]::Copy( ( Join-Path $PSScriptRoot 'Compile-Explorer.cmd' ), ( Join-Path $work 'Compile-Explorer.cmd' ) )
	$start = [Diagnostics.ProcessStartInfo]::new()
	$start.FileName         = Join-Path $env:SystemRoot 'System32\cmd.exe'
	$start.Arguments        = '/d /c Compile-Explorer.cmd'
	$start.WorkingDirectory = $work
	$start.UseShellExecute  = $false
	$start.CreateNoWindow   = $true
	$start.RedirectStandardOutput = $true
	$start.RedirectStandardError  = $true
	$start.EnvironmentVariables['ASS_VCVARS64']       = Join-Path $vc 'VC\Auxiliary\Build\vcvars64.bat'
	$start.EnvironmentVariables['ASS_COMMAND_SOURCE'] = Join-Path $sourceRoot 'windows\ExplorerCommand.cpp'
	$start.EnvironmentVariables['ASS_HOST_SOURCE']    = Join-Path $PSScriptRoot 'ExplorerHost.cpp'
	$compiler = [Diagnostics.Process]::Start( $start )

	try {
		$diagnostics = $compiler.StandardError.ReadToEndAsync()
		$output      = $compiler.StandardOutput.ReadToEnd()
		$compiler.WaitForExit()

		if ( $compiler.ExitCode ) {
			throw "Compiling the Explorer package failed with exit code $($compiler.ExitCode).`n$output`n$($diagnostics.GetAwaiter().GetResult())"
		}
	} finally {
		$compiler.Dispose()
	}
	Add-Type -AssemblyName System.Drawing
	$original = [Drawing.Image]::FromFile( ( Join-Path $sourceRoot 'assets\AgentsWSL.png' ) )

	try {
		foreach ( $size in 44, 50, 150 ) {
			$bitmap = [Drawing.Bitmap]::new( $original, $size, $size )

			try {
				$bitmap.Save( ( Join-Path $payload "Logo$size.png" ), [Drawing.Imaging.ImageFormat]::Png )
			} finally {
				$bitmap.Dispose()
			}
		}
	} finally {
		$original.Dispose()
	}
	[void][IO.Directory]::CreateDirectory( [IO.Path]::GetDirectoryName( $destination ) )
	& ( Join-Path $sdk 'MakeAppx.exe' ) pack /d $payload /p $staged /h SHA256 /o

	if ( $LASTEXITCODE ) { throw 'The Windows SDK rejected the Explorer package.' }

	if ( $CertificateThumbprint ) {
		$sign = @( 'sign', '/fd', 'SHA256', '/s', 'My', '/sha1', $cert.Thumbprint )

		if ( $TimestampUrl ) { $sign += '/tr', $TimestampUrl.AbsoluteUri, '/td', 'SHA256' }
		& ( Join-Path $sdk 'SignTool.exe' ) @sign $staged

		if ( $LASTEXITCODE ) { throw 'Signing the Explorer package failed.' }
		& ( Join-Path $sdk 'SignTool.exe' ) verify /pa $staged

		if ( $LASTEXITCODE ) { throw 'The Explorer package signature could not be verified.' }
	}

	if ( [IO.File]::Exists( $destination ) ) {
		[IO.File]::Replace( $staged, $destination, [NullString]::Value )
	} else {
		[IO.File]::Move( $staged, $destination )
	}
} finally {
	if ( [IO.File]::Exists( $staged ) ) { [IO.File]::Delete( $staged ) }

	if ( [IO.Directory]::Exists( $work ) -and ( Split-Path -Parent ( Resolve-Path -LiteralPath $work ).Path ) -eq $tempRoot ) {
		[IO.Directory]::Delete( $work, $true )
	}
}
