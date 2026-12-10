# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Use the .NET Framework x64 compiler supplied with Windows.
[CmdletBinding()]
param(
	[string] $OutputPath,
	[switch] $IncludeSshAdapter,
	[string] $VersionSource
)
$ErrorActionPreference = 'Stop'
$compiler              = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$packageDir            = Split-Path -Parent $PSScriptRoot

if ( -not [IO.File]::Exists( $compiler ) ) {
	throw 'The Windows .NET Framework x64 compiler is required to rebuild the launcher.'
}

if ( -not $OutputPath ) {
	$OutputPath = Join-Path $packageDir 'AgentsWSL.exe'
}

$output  = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath( $OutputPath )
$adapter = Join-Path (Split-Path -Parent $output) 'AgentsWSL-OpenSSH.exe'
$icon    = Join-Path $packageDir 'assets\AgentsWSL.ico'
$options = @('/nologo', '/platform:x64', '/optimize+', '/debug-')
$sources = @()

if ( $IncludeSshAdapter -and $adapter -eq $output ) {
	throw 'Choose a different output path for the desktop launcher.'
}

if ( $VersionSource ) {
	$options += '/define:RELEASE_VERSION'
	$sources += (Get-Item -LiteralPath $VersionSource -ErrorAction Stop).FullName
}

& $compiler @options /target:winexe "/out:$output" "/win32icon:$icon" /reference:System.Windows.Forms.dll @sources (Join-Path $packageDir 'windows\Launcher.cs')

if ( $LASTEXITCODE -ne 0 ) {
	throw 'Launcher compilation failed.'
}

if ( $IncludeSshAdapter ) {
	& $compiler @options /target:exe "/out:$adapter" @sources (Join-Path $packageDir 'windows\AgentsWSL-OpenSSH.cs')

	if ( $LASTEXITCODE -ne 0 ) {
		throw 'SSH adapter compilation failed.'
	}
}
