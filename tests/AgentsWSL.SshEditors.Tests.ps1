$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.SshEditors.ps1')

function Assert ([bool]$Value, [string]$Reason) { if ( -not $Value ) { throw $Reason } }

function Get-AgentsConfigPath { return Join-Path $fixture 'sandbox.psd1' }

function Assert-IsolatedEditor ( $Info, $App, [switch] $Restricted ) {
	Assert ($Info.Arguments.Contains('--user-data-dir "') -and $Info.Arguments.Contains('--extensions-dir "')) 'Missing editor profile arguments.'

	foreach ( $name in 'VSCODE_APPDATA', 'VSCODE_PORTABLE', 'VSCODE_IPC_HOOK_CLI' ) {
		Assert (-not $Info.EnvironmentVariables.ContainsKey($name)) "$App inherited $name."
		Assert ([Environment]::GetEnvironmentVariable($name) -ceq 'fixture-override') "The launcher changed the parent process's $name."
	}

	$options = $Info.Arguments

	if ( $Restricted -and $App -eq 'grok-build' ) {
		foreach ( $id in 'cursor.cursor-computer-use', 'cursor.cursor-browser-automation' ) {
			$flag = " --disable-extension $id "
			Assert ($options.Contains($flag)) "Grok Build can still use $id."
			$options = $options.Replace($flag, ' ')
		}
	}
	Assert ($options -notmatch '--disable-(?:extension|updates)') "Unexpected extension or update override in $App."
}

function Assert-EditorPrivacy ( $Settings, $App, [switch] $Restricted ) {

	foreach ( $name in 'github.copilot.chat.localIndex.enabled', 'chat.sessionSync.enabled', 'chat.mcp.discovery.enabled' ) {
		$property = $Settings.PSObject.Properties[$name]

		if ( -not $Restricted -or $App -ne 'vscode' ) {
			Assert ($null -eq $property) "Unexpected $name in $App."
		} elseif ( $name -eq 'chat.mcp.discovery.enabled' ) {
			foreach ( $source in 'claude-desktop', 'copilot', 'windsurf', 'cursor-global', 'cursor-workspace' ) {
				$value = $property.Value.PSObject.Properties[$source].Value
				Assert ($value -is [bool] -and -not $value) "MCP discovery for $source is enabled."
			}
		} else {
			Assert ($property.Value -is [bool] -and -not $property.Value) "Expected $name to be disabled."
		}
	}
}

function Test-EditorPrivacyConflicts ( $Parameters, $SettingsFile, $Settings ) {

	$key = 'chat.mcp.discovery.enabled'

	foreach ( $choice in $false, @{copilot = $false} ) {
		$Settings.$key = $choice
		$text = $Settings | ConvertTo-Json -Depth 4
		[IO.File]::WriteAllText( $SettingsFile, $text )
		Initialize-AgentsSshEditor @Parameters
		Assert ([IO.File]::ReadAllText( $SettingsFile ) -ceq $text) 'A safe MCP discovery preference changed.'
	}

	$cases = [ordered]@{
		'github.copilot.chat.localIndex.enabled' = @($true, 0)
		'chat.sessionSync.enabled'               = @($true, 'false')
		'chat.mcp.discovery.enabled'             = @($true, @{}, @{copilot = $true}, @{copilot = $false; windsurf = $true})
	}

	foreach ( $name in $cases.Keys ) {
		$prior = $Settings.$name

		foreach ( $choice in $cases[$name] ) {
			$Settings.$name = $choice
			$text = $Settings | ConvertTo-Json -Depth 4
			[IO.File]::WriteAllText( $SettingsFile, $text )
			$refused = $false

			try {
				[void](New-AgentsSshEditorStartInfo @Parameters)
			} catch {
				$refused = $_.Exception.Message.Contains( $name )
			}
			Assert $refused "A conflicting $name setting passed profile verification."
			Assert ([IO.File]::ReadAllText( $SettingsFile ) -ceq $text) 'A conflicting preference was silently overwritten.'
			Initialize-AgentsSshEditor @Parameters -Preferences @{}
			Assert ([IO.File]::ReadAllText( $SettingsFile ) -ceq $text) 'Opting out overwrote an operator setting.'
		}
		$Settings.$name = $prior
	}
}

function Test-EditorRestrictionChanges ( $Parameters, $SettingsFile ) {
	$appId   = $Parameters.App
	$initial = [IO.File]::ReadAllText( $SettingsFile )
	$policy  = Get-AgentsConfigPath
	$both    = '@{ RestrictGrokAutomation = $true; RestrictVSCodeHistory = $true }'
	$other   = if ( $appId -eq 'vscode' ) { 'RestrictGrokAutomation' } else { 'RestrictVSCodeHistory' }
	[IO.File]::WriteAllText( $policy, ('@{ ' + $other + ' = $true }') )
	Assert-IsolatedEditor (New-AgentsSshEditorStartInfo @Parameters) $appId
	Assert ([IO.File]::ReadAllText( $SettingsFile ) -ceq $initial) 'A restriction for another editor changed this profile.'

	[IO.File]::WriteAllText( $policy, $both )
	$single = New-AgentsSshEditorStartInfo @Parameters
	$multi  = New-AgentsSshEditorStartInfo @Parameters -NamedWorkspace -RemoteFolder '/home/agent/Workspaces/Example-0123456789abcdef'

	foreach ( $window in $single, $multi ) {
		Assert-IsolatedEditor $window $appId -Restricted
		Assert ($window.Arguments.Contains('--classic') -eq ($appId -eq 'grok-build')) 'The restriction changed editor mode.'
	}
	$restricted = [IO.File]::ReadAllText( $SettingsFile )
	Assert-EditorPrivacy (ConvertFrom-AgentsEditorSettings $restricted) $appId -Restricted

	# SSH enrollment and repair call this directly, without the launcher.
	Initialize-AgentsSshEditor @Parameters
	Assert ([IO.File]::ReadAllText( $SettingsFile ) -ceq $restricted) 'Repair changed the enabled restrictions.'

	# A fresh enrollment can be the first consumer of an enabled preference.
	$fresh = $Parameters.Clone()
	$fresh.ProfileDirectory += ' new'
	Initialize-AgentsSshEditor @fresh
	$freshPath = Join-Path $fresh.ProfileDirectory 'Data\User\settings.json'
	Assert-EditorPrivacy (ConvertFrom-AgentsEditorSettings ([IO.File]::ReadAllText( $freshPath ))) $appId -Restricted

	[IO.File]::WriteAllText( $policy, ('@{ BlockedSshClients = @("' + $appId + '") }') )
	$blocked = $false

	try {
		[void] ( New-AgentsSshEditorStartInfo @Parameters )
	} catch {
		$blocked = $_.Exception.Message -like 'SSH access for *'
	}
	Assert ($blocked -and [IO.File]::ReadAllText( $SettingsFile ) -ceq $restricted) 'A blocked launch changed the editor profile.'
	[IO.File]::WriteAllText( $policy, '@{}' )
	$unrestricted = New-AgentsSshEditorStartInfo @Parameters
	Assert-IsolatedEditor $unrestricted $appId
	Assert ([IO.File]::ReadAllText( $SettingsFile ) -ceq $initial) 'Opting out did not restore the original settings.'

	if ( $appId -ne 'vscode' ) { return }

	# A matching unmarked choice belongs to the operator. So do later edits.
	$existing = $initial.Insert( 1, '/* own settings */ "chat.sessionSync.enabled":false, "nested":{"chat.sessionSync.enabled":true},' )
	[IO.File]::WriteAllText( $SettingsFile, $existing )
	[IO.File]::WriteAllText( $policy, $both )
	Initialize-AgentsSshEditor @Parameters
	$enabled = [IO.File]::ReadAllText( $SettingsFile )
	$edited  = $enabled.Insert( 1, '/* keep */ "editor.fontSize":17,' ).Replace( '"copilot":false', '"copilot":true' )
	[IO.File]::WriteAllText( $SettingsFile, $edited )
	[IO.File]::WriteAllText( $policy, '@{ RestrictVSCodeHistory = $false }' )
	Initialize-AgentsSshEditor @Parameters
	$text  = [IO.File]::ReadAllText( $SettingsFile )
	$value = ConvertFrom-AgentsEditorSettings $text
	Assert ($text.Contains('/* keep */') -and $text.Contains('/* own settings */') -and $value.'editor.fontSize' -eq 17) 'A user edit was lost.'
	Assert ($value.'chat.mcp.discovery.enabled'.copilot -and -not $value.PSObject.Properties['github.copilot.chat.localIndex.enabled']) 'Edited and managed settings were confused.'
	Assert ($false -eq $value.'chat.sessionSync.enabled' -and $value.nested.'chat.sessionSync.enabled') 'Operator choices were removed.'
	Assert (-not $text.Contains('AgentSubSystem history restriction')) 'A retained setting was still marked as managed.'

	[IO.File]::WriteAllText( $SettingsFile, $initial )
	[IO.File]::WriteAllText( $policy, '@{}' )
}

function Test-T3LaunchProfile {
	. (Join-Path $PSScriptRoot '..\app\AgentsWSL.SshKeys.ps1')
	$programs = [IO.Directory]::CreateDirectory((Join-Path $fixture 'Programs')).FullName
	$folder   = [IO.Directory]::CreateDirectory((Join-Path $programs 't3code')).FullName
	$exe      = Join-Path $folder 'T3 Code (Beta).exe'
	[IO.File]::WriteAllText((Join-Path $folder 't3.exe'), '')
	$missing = $false

	try {
		[void](Get-AgentsT3Executable -Roots $programs)
	} catch { $missing = $_.Exception.Message -like 'Install T3 Code*' }
	Assert $missing 'The T3 command-line server was mistaken for a Windows desktop client.'
	[IO.File]::WriteAllText($exe, '')
	Assert ((Get-AgentsT3Executable -Roots $programs) -ceq $exe) 'The T3 Code installation was not detected.'

	& {
		function Get-AgentsT3Executable { return $exe }
		function Assert-AgentsDesktopSshRoute ($SshConfigPath, $App) {
			Assert ($App -ceq 't3') 'T3 Code was routed as another client.'
			if ( $SshConfigPath -cne 'fixture' ) { throw 'Fixture rejected route.' }
		}
		Assert (Test-AgentsSshEditorAvailable t3) 'T3 Code was missing from desktop availability.'
		$root = Join-Path $fixture 'editor-t3'

		try {
			[void](New-AgentsT3StartInfo -SshConfigPath 'invalid')
			throw 'T3 Code accepted an unverified SSH route.'
		} catch { if ( $_.Exception.Message -cne 'Fixture rejected route.' ) { throw } }
		Assert (-not [IO.Directory]::Exists($root)) 'An invalid T3 connection created a profile.'

		$prior = @{}

		try {
			foreach ( $key in 'T3CODE_HOME', 'T3CODE_TELEMETRY_ENABLED', 'T3CODE_OTLP_HEADERS', 'VITE_DEV_SERVER_URL' ) {
				$prior[$key] = [Environment]::GetEnvironmentVariable($key)
				[Environment]::SetEnvironmentVariable($key, 'fixture')
			}
			$roaming = $env:APPDATA
			$info    = New-AgentsT3StartInfo -SshConfigPath 'fixture'
			$child   = $info.EnvironmentVariables
			$openSsh = Join-Path ([Environment]::SystemDirectory) 'OpenSSH'
			Assert ($child['PATH'].StartsWith($openSsh + ';')) 'T3 may use a different SSH client than the one that verified its route.'
			Assert ($info.FileName -ceq $exe -and -not $info.Arguments -and -not $info.UseShellExecute) 'T3 used a local folder action.'
			Assert ($child['T3CODE_HOME'] -ceq $root -and $child['APPDATA'] -ceq (Join-Path $root 'Roaming')) 'T3 used a native profile.'
			Assert ($child['T3CODE_TELEMETRY_ENABLED'] -ceq 'false' -and $child['DO_NOT_TRACK'] -ceq '1') 'T3 inherited telemetry.'
			Assert ($child['OTEL_SDK_DISABLED'] -ceq 'true' -and $child['T3CODE_OTEL_SDK_DISABLED'] -ceq '1') 'T3 OTLP defaults changed.'
			Assert (-not $child['T3CODE_OTLP_HEADERS'] -and -not $child['VITE_DEV_SERVER_URL']) 'T3 inherited a custom destination.'
			Assert ($env:APPDATA -ceq $roaming) 'The parent process changed its application data folder.'

			foreach ( $key in $prior.Keys ) {
				Assert ([Environment]::GetEnvironmentVariable($key) -ceq 'fixture') "The parent process changed $key."
			}
		} finally {
			foreach ( $key in $prior.Keys ) { [Environment]::SetEnvironmentVariable($key, $prior[$key]) }
		}

		$settings = Join-Path $root 'userdata\desktop-settings.json'
		Assert ([IO.File]::ReadAllText($settings) -ceq '{"localEnvironmentEnabled":false}') 'A new T3 profile permits local projects.'
		$custom = '{"localEnvironmentEnabled":false,"example":1}'
		[IO.File]::WriteAllText($settings, $custom)
		[void](New-AgentsT3StartInfo -SshConfigPath 'fixture')
		Assert ([IO.File]::ReadAllText($settings) -ceq $custom) 'T3 custom settings were replaced.'

		foreach ( $invalid in '{}', 'bad', '{"localEnvironmentEnabled":true}', '{"localEnvironmentEnabled":"false"}' ) {
			[IO.File]::WriteAllText($settings, $invalid)

			try {
				[void](New-AgentsT3StartInfo -SshConfigPath 'fixture')
				throw 'T3 accepted an invalid remote-only profile.'
			} catch { if ( $_.Exception.Message -notlike 'Turn off Local environment*' ) { throw } }
			Assert ([IO.File]::ReadAllText($settings) -ceq $invalid) 'Conflicting T3 preferences were overwritten.'
		}
	}
}

function Test-NamedWorkspaceRoutes {

	function Get-AgentsSshConfigPath ($App) { return $App }
	function Get-AgentsAntigravitySshConfigPath { return 'antigravity' }
	function Start-AgentsSshEditor ($App, $SshConfigPath, $RemoteFolder, [switch]$NamedWorkspace) {
		Assert ($App -ceq $SshConfigPath) 'An editor changed its SSH route.'
		return "$App $RemoteFolder $($NamedWorkspace.IsPresent)"
	}
	function Start-AgentsNativeAntigravity ($SshConfigPath, $HostAlias, $RemoteFolder, [switch]$NamedWorkspace) {
		Assert ($HostAlias -ceq 'agentswsl-antigravity') 'A workspace changed the Antigravity host.'
		return "$SshConfigPath $RemoteFolder $($NamedWorkspace.IsPresent)"
	}
	function Start-AgentsSshCodex ($SshConfigPath, $RemoteFolder) {
		Assert (-not $args.Count) 'Codex received an unsupported file option.'
		return "$SshConfigPath $RemoteFolder"
	}
	function Start-AgentsSshClaude ($SshConfigPath, $RemoteFolder) {
		Assert (-not $args.Count) 'Claude received an unsupported file option.'
		return "$SshConfigPath $RemoteFolder"
	}
	function Start-AgentsSshT3 ($SshConfigPath, $RemoteFolder) {
		Assert (-not $args.Count) 'T3 received an unsupported file option.'
		return "$SshConfigPath $RemoteFolder"
	}

	$folder = '/home/agent/Workspaces/Example-0123456789abcdef'
	foreach ( $id in 'vscode', 'grok-build', 'antigravity' ) {
		$workspace = Invoke-AgentsEditorLaunch $id @{} $folder -NamedWorkspace
		Assert ($workspace -ceq "$id $folder True") "$id did not select the multi-root workspace."
		$direct = Invoke-AgentsEditorLaunch $id @{} '/work/project.code-workspace'
		Assert ($direct -ceq "$id /work/project.code-workspace False") "$id confused a folder with a workspace file."
	}
	foreach ( $id in 'codex', 'claude', 't3' ) {
		$workspace = Invoke-AgentsEditorLaunch $id @{} $folder -NamedWorkspace
		Assert ($workspace -ceq "$id $folder") "$id did not open the linked folder."
	}
	try {
		Invoke-AgentsEditorLaunch 'vscode' @{} -NamedWorkspace
		throw 'A missing workspace opened a default project.'
	} catch {
		if ( $_.Exception.Message -notlike 'The named workspace is missing*' ) { throw }
	}
}

function Test-EditorWorker ($FixtureRoot) {

	$appDir = [IO.Directory]::CreateDirectory((Join-Path $FixtureRoot 'Portable app\app')).FullName

	foreach ( $module in 'EditorWorker', 'AppLauncher', 'Apply', 'ExclusionBridge', 'Policy', 'Volume', 'Wsl', 'GitPolicy', 'SshKeys', 'Apps', 'T3' ) {
		$name = "AgentsWSL.$module.ps1"
		[IO.File]::Copy((Join-Path $PSScriptRoot "..\app\$name"), (Join-Path $appDir $name))
	}
	# Keep process boundaries, policy checks and SSH enrollment real. Replace host
	# discovery, software dependencies and the final vendor handoff with fixtures.
	[IO.File]::AppendAllText((Join-Path $appDir 'AgentsWSL.Apply.ps1'), [Environment]::NewLine +
		'function Get-AgentsOwner ($Config) { @{Id="fixture-owner"; Token="fixture-token"} }' + [Environment]::NewLine +
		'function Test-AgentsWorkerActive { return $true }')
	[IO.File]::WriteAllText((Join-Path $appDir 'AgentsWSL.Portable.ps1'),
		'function Get-AgentsConfigPath { Join-Path $PSScriptRoot "settings.psd1" }')

	foreach ( $module in 'Software', 'NativeIDE', 'SshCodex' ) {
		[IO.File]::WriteAllText((Join-Path $appDir "AgentsWSL.$module.ps1"), '')
	}
	[IO.File]::WriteAllText((Join-Path $appDir 'AgentsWSL.Workspaces.ps1'), @'
function Initialize-AgentsDefaultEditor ($Config,$App,$PolicyHash,[switch]$OpenAnyway,$RemoteFolder) {
    [IO.File]::AppendAllLines((Join-Path $PSScriptRoot 'prepared.txt'),[string[]]@("$App $RemoteFolder"))
}
'@)
	[IO.File]::WriteAllText((Join-Path $appDir 'AgentsWSL.SshEditors.ps1'), @'
. (Join-Path $PSScriptRoot 'AgentsWSL.Apps.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.T3.ps1')
function New-AgentsT3StartInfo ($SshConfigPath) {
    New-AgentsProcessStartInfo -Program (Join-Path $PSHOME 'powershell.exe') -Arguments '-NoProfile -NonInteractive -Command "Write-Output fixture"'
}
function Invoke-AgentsEditorLaunch ($App,$Config,$RemoteFolder) {
    $folder = if ($RemoteFolder) { $RemoteFolder } else { Get-AgentsRemoteWorkspace $Config $App }
    if ($App -eq 't3') { Start-AgentsSshT3 -SshConfigPath 'fixture' -RemoteFolder $folder; return }
    [IO.File]::AppendAllLines((Join-Path $PSScriptRoot 'handoffs.txt'),[string[]]@("$App $folder"))
}
'@)
	$settings = Join-Path $appDir 'settings.psd1'
	[IO.File]::WriteAllText($settings, "@{InboxWindows='';InboxMount='/inbox';Folders=@();HiddenGlobs=@();EditorWorkspaces=@{vscode='/work/fixture project'}}")
	. (Join-Path $appDir 'AgentsWSL.Policy.ps1')
	. (Join-Path $appDir 'AgentsWSL.Wsl.ps1')
	. (Join-Path $appDir 'AgentsWSL.AppLauncher.ps1')
	$hash    = Get-AgentsPolicyHash (Import-PowerShellDataFile -LiteralPath $settings)
	$receipt = @{ Status = 'Verified'; PolicyHash = $hash; OwnerId = 'fixture-owner'; Folders = @() }
	[IO.File]::WriteAllText((Join-Path $appDir 'mount-state.json'), ($receipt | ConvertTo-Json))
	$ssh = [IO.Directory]::CreateDirectory((Join-Path $appDir 'ssh-vscode')).FullName

	foreach ( $name in 'config', 'known_hosts', 'id_ed25519', '.ready' ) {
		[IO.File]::WriteAllText((Join-Path $ssh $name), 'fixture')
	}
	$script:homeReady = $true
	$errorsShown      = [Collections.Generic.List[string]]::new()

	function Show-UiError ($Message) { $errorsShown.Add($Message) }

	function Set-UiLaunchAvailability ($Ready) { Assert $Ready 'Finishing an editor handoff changed folder readiness.' }

	function Check-Handoff ($PolicyHash, [string]$ExpectedError, [switch]$OpenAnyway, [string]$App = 'vscode') {

		$key = 'ssh:' + $App
		$job = Start-UiEditorWorker $App $PolicyHash -OpenAnyway:$OpenAnyway
		$script:editorLaunchJobs[$key] = $job

		try {
			if ( -not $job.Process.WaitForExit(15000) ) {
				$job.Process.Kill()
				throw 'Editor worker timed out.'
			}
			Assert ($job.Errors.Wait(5000)) 'Editor worker error stream did not finish.'
			Assert (($job.Process.ExitCode -ne 0) -eq [bool]$ExpectedError) 'Unexpected editor worker exit code.'
			$errorsShown.Clear()
			Update-UiEditorLaunchJobs
			Assert (-not $script:editorLaunchJobs.ContainsKey($key)) 'A completed worker left the launch button busy.'

			if ( $ExpectedError ) {
				Assert ($errorsShown.Count -eq 1 -and $errorsShown[0].StartsWith($ExpectedError)) 'The worker error did not reach the UI.'
			} else {
				Assert ($errorsShown.Count -eq 0) 'A successful handoff displayed an error.'
			}
		} finally {
			if ( $script:editorLaunchJobs.ContainsKey($key) ) {
				Close-UiEditorLaunchJob $job
				$script:editorLaunchJobs.Remove($key)
			}
		}
	}
	Check-Handoff $hash ''
	Check-Handoff ('0' * 64) 'Folder access changed'
	$transaction = Join-Path $appDir 'mount-transaction.json'
	[IO.File]::WriteAllText($transaction, '{}')
	Check-Handoff $hash 'Folder access changed'
	Check-Handoff $hash 'Folder access changed' -OpenAnyway

	$last = Join-Path $appDir 'last-verified.psd1'
	[IO.File]::Copy($settings, $last)
	$request = Import-PowerShellDataFile -LiteralPath $settings
	$request.Folders = @(@{ Windows = (Join-Path $FixtureRoot 'Pending'); Mount = '/work/pending'; Access = 'read-only' })
	$request.EditorWorkspaces.vscode = '/work/pending/nested'
	Save-SandboxConfig $request $settings
	$requestHash = Get-AgentsPolicyHash $request
	$journal = @{ Owner = 'fixture-owner'; Phase = 'Adding'; PriorHash = (Get-AgentsConfigRevision $last) }
	$pending = @{
		Status = 'Pending'; Phase = 'Adding'; OwnerId = $journal.Owner; WorkerPid = $PID
		WorkerStartedUtc = [Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().ToString('o')
		PriorHash = $journal.PriorHash; PolicyHash = $requestHash; Folders = @()
	}
	Write-AgentsAtomicText $transaction ($journal | ConvertTo-Json)
	Write-AgentsAtomicText (Join-Path $appDir 'mount-state.json') ($pending | ConvertTo-Json)
	Check-Handoff $requestHash 'Folder access changed'
	Check-Handoff $hash 'Folder access changed' -OpenAnyway
	$request.BlockedSshClients = @('vscode')
	Save-SandboxConfig $request $settings
	Check-Handoff $requestHash 'SSH access for VS Code is off' -OpenAnyway
	$request.Remove( 'BlockedSshClients' )
	Save-SandboxConfig $request $settings
	Check-Handoff $requestHash '' -OpenAnyway
	$request.EditorWorkspaces.vscode = '/work/pending-other'
	Save-SandboxConfig $request $settings
	Check-Handoff $requestHash '' -OpenAnyway
	[IO.File]::Delete($transaction)
	Check-Handoff $requestHash 'Folder access changed' -OpenAnyway

	# The same request can finish verifying between the click and the worker.
	$request.EditorWorkspaces.vscode = '/work/pending/nested'
	Save-SandboxConfig $request $settings
	$receipt.PolicyHash = $requestHash
	$receipt.Folders = $request.Folders
	Write-AgentsAtomicText (Join-Path $appDir 'mount-state.json') ($receipt | ConvertTo-Json)
	Check-Handoff $requestHash '' -OpenAnyway
	[IO.File]::Delete((Join-Path $ssh '.ready'))
	Check-Handoff $requestHash 'The editor SSH connection needs setup' -OpenAnyway
	$launches = [IO.File]::ReadAllLines((Join-Path $appDir 'handoffs.txt'))
	$expected = 'vscode /work/fixture project', 'vscode /home/agent/Workspace', 'vscode /work/pending-other', 'vscode /work/pending/nested'
	Assert (($launches -join '|') -ceq ($expected -join '|')) 'The worker opened an unverified workspace or ignored the selected workspace.'
	$prepared = [IO.File]::ReadAllLines((Join-Path $appDir 'prepared.txt'))
	Assert (($prepared -join '|') -ceq ($expected -join '|')) 'VS Code prepared permissions for a different folder or a rejected launch.'

	# The Windows client must not see the Linux path as a local argument.
	# Exercise the real worker response and capture the dialog without showing it.
	$paths = [Collections.Generic.List[string]]::new()
	function Show-AgentsT3Connection ($RemoteFolder) { $paths.Add($RemoteFolder) }
	$request.EditorWorkspaces.t3 = '/work/project ' + [char]0x65e5
	Save-SandboxConfig $request $settings
	$t3 = [IO.Directory]::CreateDirectory((Join-Path $appDir 'ssh-t3')).FullName

	foreach ( $name in 'config', 'known_hosts', 'id_ed25519', '.ready' ) {
		[IO.File]::WriteAllText((Join-Path $t3 $name), 'fixture')
	}
	Check-Handoff $requestHash 'The editor SSH connection needs setup' -App t3
	Assert ($paths.Count -eq 0) 'T3 connection instructions appeared without a registered host.'
	[IO.File]::WriteAllText((Join-Path $t3 'host.conf'), 'fixture')
	Check-Handoff $requestHash '' -App t3
	Assert ($paths.Count -eq 1 -and $paths[0] -ceq $request.EditorWorkspaces.t3) 'T3 lost the selected Linux folder in the worker handoff.'
}
$base    = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$fixture = Join-Path $base ('agentswsl-editor-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
$inherited = @{}

try {
	foreach ( $name in 'VSCODE_APPDATA', 'VSCODE_PORTABLE', 'VSCODE_IPC_HOOK_CLI' ) {
		$inherited[$name] = [Environment]::GetEnvironmentVariable($name)
		[Environment]::SetEnvironmentVariable($name, 'fixture-override')
	}

	foreach ( $app in 'vscode', 'grok-build' ) {
		[IO.File]::WriteAllText( (Get-AgentsConfigPath), '@{}' )
		$definition = Get-AgentsSshEditorDefinition $app
		$root       = Join-Path $fixture $app
		$profile    = Join-Path $root 'Isolated profile'
		$vendor     = Join-Path $root 'Installed extensions'
		$source     = Join-Path $vendor ($definition.Extension + '-10.0.0')
		[void][IO.Directory]::CreateDirectory($source)
		$parts = $definition.Extension.Split('.')
		[IO.File]::WriteAllText((Join-Path $source 'package.json'), (@{ publisher = $parts[0]; name = $parts[1]; version = '10.0.0' } | ConvertTo-Json))
		[void][IO.Directory]::CreateDirectory((Join-Path $vendor 'unrelated.extension-1.0.0'))
		$exe    = Join-Path $root $definition.Executable
		$config = Join-Path $root 'private config'
		[IO.File]::WriteAllText($exe, 'Fixture editor. Never executed.')
		[IO.File]::WriteAllText($config, 'Fixture config. No network.')
		$parameters = @{ App = $app; SshConfigPath = $config; ProfileDirectory = $profile; ExecutablePath = $exe; VendorExtensions = $vendor }
		$info       = New-AgentsSshEditorStartInfo @parameters
		Assert ($info.FileName -ceq $exe -and -not $info.UseShellExecute) 'Wrong Windows editor process.'
		Assert ($info.Arguments.Contains(('vscode-remote://ssh-remote+agentswsl-' + $app + '/home/agent/Workspace'))) 'Wrong SSH host or remote workspace.'
		$selected = New-AgentsSshEditorStartInfo @parameters -RemoteFolder '/work/App #1'
		Assert ($selected.Arguments.Contains(('ssh-remote+agentswsl-' + $app + '/work/App%20%231"'))) 'The selected remote workspace was not encoded safely.'
		$folder = '/home/agent/Workspaces/Example-0123456789abcdef'
		$multi  = New-AgentsSshEditorStartInfo @parameters -RemoteFolder $folder -NamedWorkspace
		$target = '--file-uri "vscode-remote://ssh-remote+agentswsl-' + $app + $folder + '.code-workspace"'
		Assert ($multi.Arguments.EndsWith($target) -and -not $multi.Arguments.Contains('--folder-uri')) 'The multi-root SSH file URI changed.'
		$direct = New-AgentsSshEditorStartInfo @parameters -RemoteFolder '/work/project.code-workspace'
		Assert ($direct.Arguments.Contains('--folder-uri "') -and $direct.Arguments.EndsWith('/work/project.code-workspace"')) 'An ordinary folder was routed as a file.'

		foreach ( $window in $info, $selected, $multi, $direct ) {
			Assert-IsolatedEditor $window $app
			Assert ($window.Arguments.Contains('--new-window') -and $window.Arguments.Contains('--classic') -eq ($app -eq 'grok-build')) 'Wrong editor window mode.'
			Assert (-not $window.EnvironmentVariables.ContainsKey('ELECTRON_RUN_AS_NODE')) 'Editor window started in Node mode.'
		}
		$extensionDir = Join-Path $profile 'Extensions'
		$installer    = New-AgentsSshResolverStartInfo $exe 'fixture-cli.js' (Join-Path $profile 'Data') $extensionDir $definition.Extension
		Assert-IsolatedEditor $installer 'resolver'
		Assert ($installer.EnvironmentVariables['ELECTRON_RUN_AS_NODE'] -ceq '1' -and
			$installer.Arguments.EndsWith('--install-extension ' + $definition.Extension)) 'Wrong resolver install mode or ID.'
		Assert (@([IO.Directory]::GetDirectories($extensionDir)).Count -eq 1 -and $null -ne (Find-AgentsEditorExtension $extensionDir $definition.Extension)) 'Isolated editor must contain only its resolver.'
		$settingsFile = Join-Path $profile 'Data\User\settings.json'
		$current      = [IO.File]::ReadAllText($settingsFile) | ConvertFrom-Json
		Assert ($current.'remote.SSH.configFile' -ceq $config -and -not $current.'remote.SSH.enableAgentForwarding') 'Wrong SSH config or forwarded agent.'
		Assert ($current.'remote.SSH.connectTimeout' -gt 14400) 'The resolver would time out before guest protection.'
		Assert-EditorPrivacy $current $app
		Test-EditorRestrictionChanges $parameters $settingsFile

		if ( $app -eq 'vscode' ) {
			Assert ($true -eq $current.'remote.SSH.useLocalServer') 'VS Code should use a direct SSH process.'
		}
		Assert (@($current.PSObject.Properties.Name | Where-Object { $_ -like 'git.*' -or $_ -eq 'update.mode' }).Count -eq 0) 'Fresh profile overrides operator preferences.'
		# An editor may add personal settings to the dedicated profile.
		$current | Add-Member -NotePropertyName 'editor.fontSize' -NotePropertyValue 16
		$saved = $current | ConvertTo-Json -Depth 4
		[IO.File]::WriteAllText($settingsFile, $saved)
		Initialize-AgentsSshEditor @parameters
		Assert ([IO.File]::ReadAllText($settingsFile) -ceq $saved) 'Repeated setup overwrote user settings.'
		$current.PSObject.Properties.Remove('remote.SSH.connectTimeout')

		if ( $app -eq 'vscode' ) {
			$current.PSObject.Properties.Remove('remote.SSH.useLocalServer')
			$current.PSObject.Properties.Remove('github.copilot.chat.localIndex.enabled')
			$current.PSObject.Properties.Remove('chat.sessionSync.enabled')
			$current.PSObject.Properties.Remove('chat.mcp.discovery.enabled')
		}
		[IO.File]::Delete((Join-Path $profile 'Data\User\.agentswsl-editor-preferences-v2'))
		$current | Add-Member -NotePropertyName 'git.enabled' -NotePropertyValue $false
		$current | Add-Member -NotePropertyName 'git.autofetch' -NotePropertyValue $true
		$current | Add-Member -NotePropertyName 'update.mode' -NotePropertyValue 'none'
		$current | Add-Member -NotePropertyName 'nested' -NotePropertyValue @{ 'git.enabled' = $false }
		$legacy = '/* user comment */' + [Environment]::NewLine + ($current | ConvertTo-Json -Depth 4)
		[IO.File]::WriteAllText($settingsFile, $legacy)
		[IO.File]::WriteAllText( (Get-AgentsConfigPath), '@{ RestrictVSCodeHistory = $true }' )
		Initialize-AgentsSshEditor @parameters
		$repaired = [IO.File]::ReadAllText($settingsFile)
		Assert ($repaired.Contains('/* user comment */') -and $repaired.Contains('editor.fontSize') -and $repaired.Contains('14430')) 'Repair lost prior settings or did not extend the timeout.'
		$prefs = ConvertFrom-AgentsEditorSettings $repaired
		Assert-EditorPrivacy $prefs $app -Restricted
		Assert (-not $prefs.PSObject.Properties['git.enabled'] -and -not $prefs.PSObject.Properties['update.mode'] -and
			$prefs.'git.autofetch' -and $false -eq $prefs.nested.'git.enabled') 'Migration damaged operator choices or retained forced defaults.'
		$operator = $repaired.Insert($repaired.IndexOf('{') + 1, '"git.enabled":false,')
		[IO.File]::WriteAllText($settingsFile, $operator)
		Initialize-AgentsSshEditor @parameters
		Assert ([IO.File]::ReadAllText($settingsFile) -ceq $operator) 'A later launch overwrote operator preferences.'
		[IO.File]::WriteAllText($settingsFile, $repaired.Replace('14430', 'true'))
		$refused = $false

		try {
			New-AgentsSshEditorStartInfo @parameters | Out-Null
		} catch {
			$refused = $_.Exception.Message -like '*remote.SSH.connectTimeout*'
		}
		Assert $refused 'Launcher accepted a Boolean timeout.'

		if ( $app -eq 'vscode' ) {
			$wrongType = $repaired -replace '("remote\.SSH\.useLocalServer"\s*:\s*)true', '${1}1'
			[IO.File]::WriteAllText($settingsFile, $wrongType)
			$refused = $false

			try {
				New-AgentsSshEditorStartInfo @parameters | Out-Null
			} catch {
				$refused = $_.Exception.Message -like '*remote.SSH.useLocalServer*'
			}
			Assert $refused 'Launcher accepted a numeric local server switch.'
			Test-EditorPrivacyConflicts $parameters $settingsFile $prefs
		}
		$current.'remote.SSH.configFile' = 'foreign config'
		[IO.File]::WriteAllText($settingsFile, ($current | ConvertTo-Json -Depth 4))
		$refused = $false

		try {
			New-AgentsSshEditorStartInfo @parameters | Out-Null
		} catch {
			$refused = $_.Exception.Message -like '*remote.SSH.configFile*'
		}
		Assert $refused 'Launcher accepted a changed SSH route.'
	}
	Test-T3LaunchProfile
	Test-NamedWorkspaceRoutes
	Test-EditorWorker $fixture
	'PASS Native editor identity, T3 remote profile, resolver, workspace, opt-in restrictions, profile repair, worker handoff, failure reporting and cleanup.'
} finally {
	foreach ( $name in $inherited.Keys ) {
		[Environment]::SetEnvironmentVariable($name, $inherited[$name])
	}

	if ( [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -eq $base -and
		[IO.Path]::GetFileName($fixture) -cmatch '^agentswsl-editor-[a-f0-9]{32}$' ) {
		[IO.Directory]::Delete($fixture, $true)
	}
}
