# Exercise package registration without changing Explorer, elevating or installing an AppX.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.ModernMenu.ps1')
$directory = (Get-Item (Join-Path $PSScriptRoot '..')).FullName
$payload   = Join-Path $directory 'ExplorerMenu.msix'
$script:identity = Get-AgentsModernMenuPackage $payload
$script:fakePublisher = $script:identity.Publisher
$script:fakeSigned = $false
$script:current = $null
$script:state = $null
$script:registrations = 0
$script:removals = 0
$script:canceled = $false

function Assert-Menu( $Condition, $Message ) { if ( -not $Condition ) { throw $Message } }
function Get-AgentsModernMenuRegistration { return $script:state }
function Get-AgentsModernMenuPackage {
	return [pscustomobject]@{ Version = [version]'1.2.3.0'; Signed = $script:fakeSigned; Publisher = $script:fakePublisher }
}
function Get-AppxPackage { param($Name, $ErrorAction) if ( $script:current ) { $script:current } }
function Add-AppxPackage {
	param($Path, $ErrorAction)
	$script:registrations++
	$script:current = [pscustomobject]@{
		Publisher = $script:fakePublisher; PackageFamilyName = 'Sybrew.AgentsSubsystem.Explorer_123456789abcd'
		PackageFullName = 'fixture'; Version = [version]'1.2.3.0'
	}
}
function Install-AgentsDevelopmentMenu {
	if ( $script:canceled ) { throw 'Consent canceled.' }
	Add-AppxPackage
}
function Remove-AppxPackage {
	param($Package, $ErrorAction)
	Assert-Menu ($Package -ceq 'fixture') 'Uninstall must use the exact registered package.'
	$script:removals++
	$script:current = $null
}
function New-Item { param($Path, [switch]$Force, $ErrorAction) $script:state = @{} }
function New-ItemProperty { param($LiteralPath, $Name, $Value, $PropertyType, [switch]$Force, $ErrorAction) $script:state[$Name] = $Value }
function Remove-Item { param($LiteralPath, $ErrorAction) $script:state = $null }

$script:fakePublisher = 'CN=Fixture, OID.2.25.311729368913984317654407730594956997722=1'
$script:canceled = $true

try {
	Set-AgentsModernExplorerMenu $true $directory
	throw 'Expected canceled consent.'
} catch {
	if ( $_.Exception.Message -cne 'Consent canceled.' ) { throw }
}
Assert-Menu (-not (Test-AgentsModernExplorerMenuEnabled)) 'Canceled installation changed the preference.'
$script:canceled = $false
Set-AgentsModernExplorerMenu $true $directory
Set-AgentsModernExplorerMenu $true $directory
Assert-Menu ($script:registrations -eq 1 -and (Test-AgentsModernExplorerMenuEnabled)) 'Repeated enabling should reuse the package.'
$script:current.Version = [version]'1.2.2.0'
Set-AgentsModernExplorerMenu $true $directory
Assert-Menu ($script:registrations -eq 2 -and $script:current.Version -eq [version]'1.2.3.0' -and
	-not $script:removals) 'An older menu should gain the new commands without uninstalling the previous package.'
Set-AgentsModernExplorerMenu $false $directory
Assert-Menu ($script:removals -eq 1 -and -not (Test-AgentsModernExplorerMenuEnabled)) 'Disabling should remove the owned package.'
$script:fakeSigned    = $true
$script:fakePublisher = 'CN=Signed fixture'
Set-AgentsModernExplorerMenu $true $directory
Assert-Menu ($script:registrations -eq 3) 'The signed release should register without the developer consent path.'
$script:fakePublisher = 'CN=Other fixture'

try {
	Set-AgentsModernExplorerMenu $true $directory
	throw 'Expected a publisher conflict.'
} catch {
	if ( $_.Exception.Message -notlike 'A different publisher*' ) { throw }
}
Assert-Menu ($script:removals -eq 1) 'A publisher conflict should preserve the existing package.'
'PASS  Explorer package metadata, consent cancellation, per-user registration, repair, removal and publisher transitions.'
