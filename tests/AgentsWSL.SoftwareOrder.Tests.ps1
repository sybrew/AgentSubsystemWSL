# Use the native list without opening a window, contacting publishers or starting WSL.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$windows = Join-Path $PSScriptRoot '..\windows'
$sources = @(foreach ( $file in 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs' ) { Join-Path $windows $file })
Add-Type -Path $sources -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.SoftwareWindow.ps1')

function Request-UiSoftwareColumnFit {}
function Update-UiSoftwareExitAction {}

function Assert-Order ([string] $Expected) {

	$actual = ($script:softwareList.Items | ForEach-Object Name) -join ','
	if ( $actual -cne $Expected ) { throw "Expected $Expected but found $actual." }
}

function Complete-Check ($Rows) {

	$reply = @{ Message = 'Checked.'; Rows = $Rows; Inventory = $inventory } | ConvertTo-Json -Depth 6
	$process = [pscustomobject]@{ HasExited = $true; ExitCode = 0 }
	$process | Add-Member ScriptMethod Dispose {}
	$script:softwareJob = @{ Action = 'Check'; Process = $process }

	foreach ( $field in 'Output', 'Error' ) {
		$source = [Threading.Tasks.TaskCompletionSource[string]]::new()
		$source.SetResult($(if ( $field -eq 'Output' ) { $reply } else { '' }))
		$script:softwareJob[$field] = $source.Task
	}
	Update-UiSoftwareJob
	if ( $script:softwareSummary -like 'Version check failed*' ) { throw $script:softwareSummary }
}

$script:softwareList     = [AgentsWSL.ThemeListView]::new()
$script:softwareCatalog  = [ordered]@{}
$script:softwareAgentIds = @('node', 'codex', 'bun', 'agy')
$script:softwareGuide    = @{ Text = '' }
$script:softwareNote     = @{ Text = '' }
$script:checkUpdates     = @{ Enabled = $false }
$script:installUpdate    = @{ Enabled = $false }
$script:config           = @{ Software = @() }
$names = [ordered]@{ node = 'Node.js'; agy = 'Antigravity CLI'; curl = 'curl'; codex = 'Codex CLI'; bun = 'Bun' }
$inventory = [pscustomobject]@{ GuestState = 'Running'; GuestOwner = 'fixture'; Installed = @($names.Keys); Message = '' }

try {
	$list = $script:softwareList
	$list.View = 'Details'
	$list.CheckBoxes = $true
	foreach ( $column in 'Software', 'Managed', 'Latest', 'Status', 'Location' ) { [void]$list.Columns.Add($column) }

	foreach ( $id in $names.Keys ) {
		$item = [AgentsWSL.SoftwareListItem]::new($names[$id])
		$item.Name = $id
		1..4 | ForEach-Object { [void]$item.SubItems.Add('') }
		$script:softwareCatalog[$id] = $item
	}
	Sync-UiSoftwareInventory $inventory
	[void]$list.Handle
	Assert-Order 'agy,bun,codex,curl,node'
	$node = $list.Items['node']
	$node.Selected = $true

	$offers = @(foreach ( $id in $script:softwareAgentIds ) {
		@{ Id = $id; Name = $names[$id]; Status = 'Available'; Current = '1.0.0'; Latest = '2.0.0'
			AgeText = '4 days'; PublishedUtc = '2026-03-04T08:45:00Z'; IsRecent = $false
			Message = 'Update available.'; ReleaseToken = 'a' * 64 }
	})
	$offers[0].PublishedUtc = '2026-03-04T10:30:00+02:00'
	$offers[3].Status = 'Current'
	Complete-Check $offers
	Assert-Order 'node,bun,codex,agy,curl'
	if ( -not $node.Selected -or $list.Items[0] -ne $node ) { throw 'Sorting replaced or deselected the original row.' }
	$node.Checked = $true
	$inventory.Installed = @($names.Keys | Where-Object { $_ -ne 'curl' })
	Sync-UiSoftwareInventory $inventory
	Assert-Order 'node,bun,codex,agy'
	$inventory.Installed = @($names.Keys)
	Sync-UiSoftwareInventory $inventory
	Assert-Order 'node,bun,codex,agy,curl'
	if ( -not $node.Selected -or -not $node.Checked ) { throw 'An inventory refresh lost the selected update.' }

	$offers[0].PublishedUtc = '2026-03-04T09:00:00Z'
	$offers[1].PublishedUtc = ''
	Complete-Check $offers
	Assert-Order 'bun,node,codex,agy,curl'

	$inventory.GuestState = 'Stopped'
	$inventory | Add-Member NoteProperty Cached $true
	Complete-Check $offers
	Assert-Order 'bun,node,codex,agy,curl'
	if ( $node.CanCheck -or $node.Checked ) { throw 'Offline offers must stay visible without enabling installation.' }

	$inventory.GuestOwner = 'other'
	Sync-UiSoftwareInventory $inventory
	Assert-Order 'agy,bun,codex,curl,node'
	'PASS  Software inventory, publisher order, timestamps, selection, cached offers and owner changes.'
} finally {
	$script:softwareList.Dispose()
}
