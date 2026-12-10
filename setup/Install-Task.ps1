# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Register or repair the current user's Startup and Start menu shortcuts.
[CmdletBinding(SupportsShouldProcess)]
param([switch] $Uninstall)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$program = Split-Path -Parent $PSScriptRoot
. (Join-Path $program 'app\AgentsWSL.Portable.ps1')
$account      = [Security.Principal.WindowsIdentity]::GetCurrent()
$registration = @{
	ProgramPath    = $program
	ProgramsFolder = [Environment]::GetFolderPath('Programs')
	StartupFolder  = [Environment]::GetFolderPath('Startup', 'DoNotVerify')
	AccountName    = $account.Name
	AccountSid     = $account.User.Value
	Uninstall      = $Uninstall
}
Set-AgentsStartupRegistration @registration
. (Join-Path $program 'app\AgentsWSL.ExplorerMenu.ps1')
Initialize-AgentsExplorerMenus
$launcher = Join-Path $program 'AgentsWSL.exe'
. (Join-Path $program 'app\AgentsWSL.ModernMenu.ps1')
$directory = [IO.Path]::GetDirectoryName($launcher)
$modern    = Get-AgentsModernMenuRegistration

if ( $Uninstall ) {
	if ( $modern -and $modern.Directory -eq $directory ) {
		Set-AgentsModernExplorerMenu -Enabled $false -Directory $directory
	}
	[AgentsWSL.ExplorerMenus]::Uninstall( [Microsoft.Win32.Registry]::CurrentUser, $launcher )
} else {
	[AgentsWSL.ExplorerMenus]::Repair( [Microsoft.Win32.Registry]::CurrentUser, $launcher )

	if ( $modern -and (Test-AgentsModernExplorerMenuEnabled) ) {
		Set-AgentsModernExplorerMenu -Enabled $true -Directory $directory
	}
}
