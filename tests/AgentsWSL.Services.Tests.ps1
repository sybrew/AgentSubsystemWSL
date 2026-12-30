# Run the real form layout and command builder without launching a process.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$windows = Join-Path $PSScriptRoot '..\windows'
$sources = @(foreach ( $file in 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs' ) { Join-Path $windows $file })
Add-Type -Path $sources -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')

# Load only the command builder. The worker's entry point would contact WSL.
& {
	$worker = Join-Path $PSScriptRoot '..\app\AgentsWSL.ServiceWorker.ps1'
	$ast = [Management.Automation.Language.Parser]::ParseFile( $worker, [ref] $null, [ref] $null )
	$builder = $ast.Find({
		param( $node )
		$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-AgentsServiceRequest'
	}, $false)
	. ( [scriptblock]::Create( $builder.Extent.Text ) )
	$selection = $ast.Find({
		param( $node )
		$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-AgentsServiceSelection'
	}, $false)
	. ( [scriptblock]::Create( $selection.Extent.Text ) )
	$policy = $ast.Find({
		param( $node )
		$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Set-AgentsServerAvailability'
	}, $false)
	. ( [scriptblock]::Create( $policy.Extent.Text ) )
	function Invoke-WslRoot ( $Bash, $RegistrationId, $TimeoutSeconds ) {
		if ( $RegistrationId -ne $registration ) { throw 'Targeted the wrong managed distro.' }
		$script:policyScript = $Bash
	}
	$registration = [guid]::NewGuid()
	Set-AgentsServerAvailability $registration $false @{ Version = 'fixture' }
	if ( $script:policyScript -notmatch 'base=/opt/agentswsl-services' -or
		$script:policyScript -notmatch 'grep -Fxq ''# fixture''' -or
		$script:policyScript -notmatch '(?s): > \.disabled.*runuser -u agent -- /usr/bin/python3 -IB /opt/agentswsl-services/ass_services.py _stop_all' ) {
		throw 'Disable must set the managed marker before stopping environments as the workspace user.'
	}
	Set-AgentsServerAvailability $registration $true @{ Version = 'fixture' }
	if ( $script:policyScript -notmatch 'rm -f -- \.disabled' -or $script:policyScript -match 'runuser|_stop_all|: > \.disabled' ) {
		throw 'Enable must only clear the marker.'
	}
	function ConvertTo-ServiceInput ( $Json ) {
		return [Convert]::ToBase64String( [Text.Encoding]::UTF8.GetBytes( $Json ) )
	}
	if ( ( Get-AgentsServiceSelection ( ConvertTo-ServiceInput '{"Tools":["php"]}' ) ).Tools -cne 'php' -or
		( Get-AgentsServiceSelection ( ConvertTo-ServiceInput '{"Tools":["redis","nginx","redis"]}' ) ).Tools -cne 'nginx,redis' ) {
		throw 'Incorrect tool selection.'
	}
	$change = Get-AgentsServiceSelection ( ConvertTo-ServiceInput '{"Tools":[],"Remove":["php"],"Affected":["0123456789abcdef"]}' )
	if ( $change.Tools -or $change.Remove -cne 'php' -or $change.Affected -cne '0123456789abcdef' ) {
		throw 'Failed to encode explicit removal of the final tool.'
	}
	$idle = Get-AgentsServiceSelection ( ConvertTo-ServiceInput '{"Tools":["php"],"Remove":["redis"],"Affected":[]}' )
	if ( $idle.Affected -cne '-' -or $idle.Remove -cne 'redis' -or $idle.Tools -cne 'php' ) {
		throw 'Removing unused tools must not authorize stopping any environment.'
	}
	foreach ( $bad in '{"Tools":[],"Remove":["php"]}', '{"Tools":[],"Remove":["nginx;"],"Affected":[]}',
		'{"Tools":[],"Remove":["php"],"Affected":["0123456789abcdef;"]}', '{"Tools":[],"Maintenance":"true"}', '{}', '{"Tools":[]}', '{"Tools":"php"}', '{"Tools":["mysql,php"]}', '{"Tools":["PHP"]}',
		'{"Tools":["php","other"]}', '{"Tools":["php;"]}', '{"Tools":[["php"]]}' ) {
		$accepted = $false
		try {
			$null = Get-AgentsServiceSelection ( ConvertTo-ServiceInput $bad )
			$accepted = $true
		} catch {}
		if ( $accepted ) { throw "Accepted an invalid tool selection $bad." }
	}
	function New-AgentsProcessStartInfo { [Diagnostics.ProcessStartInfo]::new() }
	function Start-AgentsPipeProcess ( $Info ) { throw $Info.Arguments }
	$Action = 'Refresh'
	$Request = 'e30='
	try {
		Invoke-AgentsServiceRequest ( [guid]::NewGuid() ) @{ Version = 'fixture' }
		throw 'The probe did not start.'
	} catch {
		$probe = $_.Exception.Message
		if ( -not $probe.Contains( 'cd /opt/agentswsl-services/current || { policy; exit 78; }' ) -or
			-not $probe.Contains( 'exit 79' ) -or -not $probe.Contains( 'exit 80' ) -or
			-not $probe.Contains( 'exec /usr/local/bin/agents-services _request' ) -or
			-not $probe.Contains( 'if grep -qw php .tools; then test -x bin/php' ) -or
			-not $probe.Contains( 'test -x /usr/local/bin/agents-php' ) -or
			-not $probe.Contains( "grep -Fxq '# AgentSubSystem PHP CLI' /usr/local/bin/agents-php || repair" ) ) {
			throw 'An incomplete PHP CLI installation must offer server tool repair.'
		}
	}
}

foreach ( $bad in 'https://127.0.0.1:8080/', 'http://127.0.0.1:65536/', 'http://127.0.0.1:8080/other',
	'http://127.0.0.1:8080@host/', 'http://localhost:9000/', 'file:///site', 'http://127.0.0.1:1000/' ) {
	if ( Test-UiServiceUrl $bad ) { throw "Accepted an invalid destination $bad." }
}

$script:uiFont = [Drawing.SystemFonts]::MessageBoxFont
$script:form = @{ Icon = $null }
function Get-UiThemeMode { 'Dark' }
$sample = @{ user = 'viewagents0123456789abcdefw1'; password = ('0' * 36); url = 'http://127.0.0.1:4096/' }
$dialog = New-UiServiceLogin $sample
try {
	$dialog.TopLevel = $false
	Set-UiSettingsLayout $dialog ([Drawing.Rectangle]::new(0, 0, 1280, 720))
	$link = $dialog.Controls.Find('OpenInspector', $true)
	if ( $link.Count -ne 1 -or $link[0].Tag -cne $sample.url ) { throw 'Incorrect inspection URL.' }
	if ( $dialog.Tag.List.Controls.Count -lt 5 ) { throw 'Missing login fields.' }
} finally {
	$dialog.Dispose()
}

function Start-UiBackgroundProcess ( $Program, $Arguments ) {
	$script:launch = $Arguments
	++$script:launches
	return @{}
}
$script:launches = $script:paints = 0
function Update-UiSoftwareExitAction {}
function Test-UiInstallInProgress { return $false }
function Set-UiServicesView ( $Rows, $Message, [switch] $Busy, [switch] $Unavailable, [switch] $Warning, [bool] $ServersEnabled ) {
	++$script:paints
	$script:rowCount = @( $Rows ).Count
	$script:busyShown = $Busy.IsPresent
	if ( $script:servicesView ) { $script:servicesView.Ready = -not $Unavailable }
	$script:available = $ServersEnabled
	$script:disconnected = $Unavailable.IsPresent
	$script:status = $Message
	$script:warningShown = $Warning.IsPresent
}
$script:vmObserved = 'Offline'
$script:launch = ''
$script:workspacePowerJob = $script:wslShutdownJob = $null
$name = 'Examples & "data" $(fixture)' + [char]0x2605
Start-UiServiceAction Create @{ Workspace = $name; Workers = 3; Keep = $true; Redis = $true; Http = $true }
if ( $script:status -notmatch 'Creating.*environment' ) { throw 'Creation must describe the entire environment.' }
if ( $script:launch -cnotmatch ' -Action Create -Request ([a-zA-Z0-9+/=]+)$' ) { throw 'Missing encoded request.' }
$payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json
if ( $payload.Workspace -cne $name -or $payload.Workers -ne 3 ) { throw 'Environment name and site count did not round-trip.' }
Start-UiServiceAction Refresh @{}
if ( $script:serviceJob.Action -ne 'Create' ) { throw 'Concurrent requests replaced an active operation.' }
$script:serviceJob = $null
$script:exitAfterSoftware = $false
foreach ( $action in 'Enable', 'Disable' ) {
	$on = $action -eq 'Enable'
	Start-UiServiceAction $action @{}
	if ( $script:launch -notmatch " -Action $action -Request " ) { throw 'Failed to send server switch command.' }
	$process = [pscustomobject] @{ HasExited = $true; ExitCode = 0 }
	$process | Add-Member ScriptMethod Dispose {}
	$json = @{ ServersEnabled = $on; Rows = @(); Tools = @('php'); Unreadable = 0 } | ConvertTo-Json -Compress
	$script:serviceJob.Process = $process
	$script:serviceJob.Output  = [Threading.Tasks.Task]::FromResult( [Convert]::ToBase64String( [Text.Encoding]::UTF8.GetBytes( $json ) ) )
	$script:serviceJob.Readers = @()
	Update-UiServiceJob
	if ( $script:available -ne $on -or $script:warningShown ) { throw 'The worker must report the guest server switch value.' }

	Start-UiServiceAction $action @{}
	$process.ExitCode = 1
	$script:serviceJob.Process = $process
	$script:serviceJob.Output  = @{ IsCompleted = $true }
	$script:serviceJob.Readers = @()
	Update-UiServiceJob
	if ( -not $script:warningShown -or -not $script:disconnected -or $script:status -notmatch 'Refresh' ) {
		throw 'Do not show stale controls after a server switch failure.'
	}
}
foreach ( $code in 75, 76 ) {
	Start-UiServiceAction Create @{}
	$process = [pscustomobject] @{ HasExited = $true; ExitCode = 0 }
	$process | Add-Member ScriptMethod Dispose {}
	$json = @{ MemoryError = $code } | ConvertTo-Json -Compress
	$script:serviceJob.Process = $process
	$script:serviceJob.Output  = [Threading.Tasks.Task]::FromResult( [Convert]::ToBase64String( [Text.Encoding]::UTF8.GetBytes( $json ) ) )
	$script:serviceJob.Readers = @()
	Update-UiServiceJob
	$hint = if ( $code -eq 76 ) { 'fewer sites' } else { 'systemd' }
	if ( -not $script:warningShown -or $script:status -notmatch $hint ) {
		throw "Missing recovery guidance for server memory error $code."
	}
}
foreach ( $action in 'Purge', 'PurgeInactive' ) {
	Start-UiServiceAction $action @{}
	if ( $script:status -notmatch 'Deleting.*environment' ) { throw 'The deletion status must use the visible action name.' }
	$process = [pscustomobject] @{ HasExited = $true; ExitCode = 1 }
	$process | Add-Member ScriptMethod Dispose {}
	$script:serviceJob.Process = $process
	$script:serviceJob.Output  = @{ IsCompleted = $true }
	$script:serviceJob.Readers = @()
	Update-UiServiceJob
	if ( -not $script:warningShown -or $script:status -notmatch 'delete.*environment.*Refresh' ) {
		throw 'Failed deletion must identify the action and explain how to check the result.'
	}
}
# Use an actual asynchronous pipeline with a synthetic producer. The tests
# never start WSL, issue queries or create an environment.
function Get-AgentsTelemetrySeconds { return $script:seconds }

function New-UiServiceReader ( [switch] $Watch ) {
	++$script:readers
	$channel = [hashtable]::Synchronized( @{
		Stop = [Threading.CancellationTokenSource]::new()
		Latest = $null
	} )
	$pipeline = [PowerShell]::Create()
	[void] $pipeline.AddScript({
		param ( $Channel, $Reply )
		if ( $Reply ) { return $Reply }
		[void] $Channel.Stop.Token.WaitHandle.WaitOne( 5000 )
	}).AddArgument( $channel ).AddArgument( $script:reply )
	$pending = $pipeline.BeginInvoke()

	return @{ Pipeline = $pipeline; Pending = $pending; Channel = $channel }
}

function Wait-TestReader ( $Job ) {
	if ( -not $Job.Pending.AsyncWaitHandle.WaitOne( 2500 ) ) { throw 'Reader did not complete.' }
}

function Hide-TestServers {
	$job = $script:serviceMonitor
	$script:servicesView.Page.Visible = $false
	Sync-UiServicePage
	if ( $script:serviceMonitor ) {
		Wait-TestReader $job
		Update-UiServiceMonitor
	}
	if ( $script:serviceMonitor ) { throw 'Hidden page kept the guest reader alive.' }
}

$script:seconds    = 100.0
$script:quitting   = $false
$script:form       = @{ WindowState = 'Normal'; Enabled = $true }
$script:servicesView = @{
	Ready  = $false
	Page   = @{ Visible = $true }
	Keep   = @{ DroppedDown = $false }
	Delete = @{ ContextMenuStrip = @{ Visible = $false } }
}
$script:readers    = 0
$script:reply      = $null
$empty = '{"Rows":[],"Unreadable":0,"Tools":["php"],"ServersEnabled":true}'
$spawn = '{"Rows":[{"State":"Running"}],"Unreadable":0,"Tools":["php"],"ServersEnabled":true}'
$missing = '{"Rows":[],"NeedsInstall":true,"NeedsRepair":false,"NeedsUpdate":false,"Tools":[],"ServersEnabled":true}'
$before = $script:launches

foreach ( $status in 'Offline', 'Unknown' ) {
	$script:vmObserved = $status
	Sync-UiServicePage
	Update-UiServiceMonitor
	if ( $script:readers -or $script:serviceJob ) { throw 'Opening Servers woke an unconfirmed guest.' }
}
$script:vmObserved = 'Online'
Sync-UiServicePage
Hide-TestServers
if ( $script:readers ) { throw 'Navigating past the page started a reader.' }

$script:servicesView.Page.Visible = $true
Sync-UiServicePage
Update-UiServiceMonitor
$script:serviceMonitor.Channel.Latest = $empty
Update-UiServiceMonitor
$painted = $script:paints
$script:seconds = 200.0

foreach ( $tick in 1..5 ) {
	Sync-UiServicePage
	Update-UiServiceMonitor
}

if ( $script:readers -ne 1 -or $script:paints -ne $painted -or $script:serviceJob -or
	$script:launches -ne $before -or -not $script:servicesView.Ready ) {
	throw 'Watching unchanged rows polled the database, painted or started a second reader.'
}
$script:servicesView.Keep.DroppedDown = $true
$script:serviceMonitor.Channel.Latest = $spawn
Update-UiServiceMonitor
$script:servicesView.Keep.DroppedDown = $false
$script:servicesView.Delete.ContextMenuStrip.Visible = $true
Update-UiServiceMonitor
$script:servicesView.Delete.ContextMenuStrip.Visible = $false
$script:form.Enabled = $false
Update-UiServiceMonitor
if ( $script:paints -ne $painted ) { throw 'A live update changed an open menu or dialog target.' }
$script:form.Enabled = $true
Update-UiServiceMonitor
if ( $script:paints -ne $painted + 1 -or $script:rowCount -ne 1 -or $script:busyShown ) {
	throw 'A newly created environment did not appear quietly on the open page.'
}
Hide-TestServers
$script:servicesView.Page.Visible = $true
Sync-UiServicePage
Update-UiServiceMonitor
$script:serviceMonitor.Channel.Latest = $spawn
Update-UiServiceMonitor
if ( $script:paints -ne $painted + 1 ) { throw 'The same rows were repainted on a cached tab visit.' }
$script:serviceMonitor.Channel.Latest = $empty.Replace('"Unreadable":0', '"Unreadable":1')
Update-UiServiceMonitor
if ( -not $script:warningShown ) { throw 'Partial inventory was silently accepted.' }
$script:serviceMonitor.Channel.Latest = $empty
Update-UiServiceMonitor
if ( $script:warningShown -or $script:rowCount ) { throw 'An agent removal or recovery did not update the page.' }

$script:form.WindowState = 'Minimized'
Sync-UiServicePage
if ( -not $script:servicesView.Ready ) { throw 'Minimize discarded the cached list.' }
Hide-TestServers
$script:form.WindowState = 'Normal'
$script:servicesView.Page.Visible = $true
$script:reply = $missing
Sync-UiServicePage
Update-UiServiceMonitor
Wait-TestReader $script:serviceMonitor
Update-UiServiceMonitor
$count = $script:readers
Update-UiServiceMonitor
if ( $script:serviceMonitor -or $script:readers -ne $count -or $script:status -notmatch 'Choose which tools' ) {
	throw 'Missing tools must be reported and cached, without restarting a stream every tick.'
}

# Manual refresh always bypasses the passive cache. A simultaneous disconnect
# invalidates both the stream and stale replies from the previous guest.
$script:reply = $empty
Start-UiServiceAction Refresh @{}
Wait-TestReader $script:serviceJob
Update-UiServiceJob
if ( $script:readers -ne $count + 1 -or $script:warningShown -or $script:status ) {
	throw 'Manual Refresh failed to bypass the cache.'
}
$script:reply = $null
Update-UiServiceMonitor
$script:serviceMonitor.Channel.Latest = $spawn
$script:reply = $empty
Start-UiServiceAction Refresh @{}
Wait-TestReader $script:serviceJob
$script:vmObserved = 'Offline'
Sync-UiServicePage
Update-UiServiceJob
Update-UiServiceMonitor
if ( $script:servicesView.Ready -or $script:serviceRefreshAt -or $script:serviceSnapshot ) {
	throw 'Late results survived a shutdown.'
}
Start-UiServiceAction Refresh @{}
Wait-TestReader $script:serviceJob
Update-UiServiceJob
if ( $script:vmObserved -ne 'Online' -or -not $script:servicesView.Ready ) { throw 'Manual refresh did not recognize startup.' }

$script:mountPhase = 'Restarting'
Sync-UiServicePage
if ( $script:servicesView.Ready ) { throw 'Restart left stale links enabled.' }
$script:mountPhase = ''
$script:reply = 'invalid'
Sync-UiServicePage
Update-UiServiceMonitor
Wait-TestReader $script:serviceMonitor
Update-UiServiceMonitor
if ( $script:servicesView.Ready -or -not $script:warningShown ) { throw 'A malformed notification left stale controls enabled.' }
Update-UiServiceMonitor
if ( $script:serviceMonitor ) { throw 'A failed stream restarted immediately.' }
$script:seconds += 10
$script:reply = $null
Update-UiServiceMonitor
$script:serviceMonitor.Channel.Latest = $empty
Update-UiServiceMonitor
if ( $script:warningShown -or -not $script:servicesView.Ready ) { throw 'The reader did not recover after backoff.' }
Hide-TestServers
Write-Output 'PASS  Server login, loopback destinations, background actions, passive changes, cache, cancellation and recovery.'
