# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Run the x64 compiler with build products isolated in the caller's temporary directory.
[CmdletBinding()]
param(
	[Parameter(Mandatory)][ValidateSet('Compile-Explorer.cmd','Compile-Msi.cmd')][string] $ScriptName,
	[Parameter(Mandatory)][string] $WorkingDirectory
)

$ErrorActionPreference = 'Stop'
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if ( -not [IO.File]::Exists( $vswhere ) ) { throw 'Install Visual Studio Build Tools with Desktop development with C++.' }
$vc = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if ( -not $vc ) { throw 'The x64 Visual C++ build tools are missing.' }

[IO.File]::Copy( ( Join-Path $PSScriptRoot $ScriptName ), ( Join-Path $WorkingDirectory $ScriptName ) )
$start = [Diagnostics.ProcessStartInfo]::new()
$start.FileName         = Join-Path $env:SystemRoot 'System32\cmd.exe'
$start.Arguments        = '/d /c ' + $ScriptName
$start.WorkingDirectory = $WorkingDirectory
$start.UseShellExecute  = $false
$start.CreateNoWindow   = $true
$start.RedirectStandardOutput = $true
$start.RedirectStandardError  = $true
$start.EnvironmentVariables['ASS_VCVARS64'] = Join-Path $vc 'VC\Auxiliary\Build\vcvars64.bat'
$start.EnvironmentVariables['ASS_BUILD']    = $PSScriptRoot
$compiler = [Diagnostics.Process]::Start( $start )

try {
	$diagnostics = $compiler.StandardError.ReadToEndAsync()
	$output      = $compiler.StandardOutput.ReadToEnd()
	$compiler.WaitForExit()

	if ( $compiler.ExitCode ) {
		throw "$ScriptName failed with exit code $($compiler.ExitCode).`n$output`n$($diagnostics.GetAwaiter().GetResult())"
	}
} finally {
	$compiler.Dispose()
}
