# Verify the two setup formats carry the same MSI and all shipped EXEs match the tag.
[CmdletBinding()]
param(
	[Parameter(Mandatory)] [string] $Directory,
	[Parameter(Mandatory)] [string] $Version,
	[Parameter(Mandatory)] [string] $PayloadDirectory
)
$ErrorActionPreference = 'Stop'
$stem                  = "AgentSubSystem-$Version-windows-x64"
$setup                 = Join-Path $Directory "$stem-setup.exe"
$msi                   = Join-Path $Directory "$stem.msi"
$launcher              = Join-Path $PayloadDirectory 'AgentsWSL.exe'
$adapter               = Join-Path $PayloadDirectory 'AgentsWSL-OpenSSH.exe'

foreach ( $file in $setup, $launcher, $adapter ) {
	$info = [Diagnostics.FileVersionInfo]::GetVersionInfo( $file )
	$name = [Reflection.AssemblyName]::GetAssemblyName( $file )

	if ( $info.ProductVersion -cne $Version -or $name.ProcessorArchitecture -ne 'Amd64' ) {
		throw "Unexpected version or architecture for $file."
	}

	if ( $file -ne $adapter -and $info.ProductName -cne 'AgentSubSystem' ) {
		throw "Unexpected Windows product name for $file."
	}
}

$assembly = [Reflection.Assembly]::ReflectionOnlyLoad( [IO.File]::ReadAllBytes( $setup ) )
$packages = @( $assembly.GetManifestResourceNames() | Where-Object { $_ -like '*.msi' } )

if ( $packages.Count -ne 1 -or $packages[0] -cne "$stem.msi" ) {
	throw 'Setup must embed one MSI with the same filename as the standalone download.'
}
$embedded = $assembly.GetManifestResourceStream( $packages[0] )

try {
	if ( (Get-FileHash -InputStream $embedded).Hash -cne (Get-FileHash -LiteralPath $msi).Hash ) {
		throw 'The embedded installer differs from the standalone MSI.'
	}
} finally {
	$embedded.Dispose()
}

Write-Output 'Verified three x64 executable versions and matching MSI filenames and contents.'
