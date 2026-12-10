# Use the Home test's dispatch capture and isolated probes for notification-area actions.
param([string]$AppDirectory,
	  [ValidateRange(1, 14400)][int]$ReadinessTimeoutSeconds = 180)
$ErrorActionPreference = 'Stop'

if ( -not $AppDirectory ) {
	$AppDirectory = Split-Path -Parent $PSScriptRoot
}
& (Join-Path $PSScriptRoot 'Test-LiveHome.ps1') -AppDirectory $AppDirectory -ReadinessTimeoutSeconds $ReadinessTimeoutSeconds -Surface Tray
