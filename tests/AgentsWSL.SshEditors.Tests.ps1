$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.SshEditors.ps1')

function Assert ([bool]$Value, [string]$Reason) { if ( -not $Value ) { throw $Reason } }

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

	$folder = '/home/agent/Workspaces/Example-0123456789abcdef'
	foreach ( $id in 'vscode', 'grok-build', 'antigravity' ) {
		$workspace = Invoke-AgentsEditorLaunch $id @{} $folder -NamedWorkspace
		Assert ($workspace -ceq "$id $folder True") "$id did not select the multi-root workspace."
		$direct = Invoke-AgentsEditorLaunch $id @{} '/work/project.code-workspace'
		Assert ($direct -ceq "$id /work/project.code-workspace False") "$id confused a folder with a workspace file."
	}
	foreach ( $id in 'codex', 'claude' ) {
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

	foreach ( $module in 'EditorWorker', 'AppLauncher', 'Apply', 'Policy', 'Volume', 'Wsl', 'GitPolicy', 'SshKeys', 'Apps' ) {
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
	[IO.File]::WriteAllText((Join-Path $appDir 'AgentsWSL.SshEditors.ps1'), @'
. (Join-Path $PSScriptRoot 'AgentsWSL.Apps.ps1')
function Invoke-AgentsEditorLaunch ($App,$Config,$RemoteFolder) {
    $folder = if ($RemoteFolder) { $RemoteFolder } else { Get-AgentsRemoteWorkspace $Config $App }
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

	function Check-Handoff ($PolicyHash, [string]$ExpectedError, [switch]$OpenAnyway) {

		$key = 'ssh:vscode'
		$job = Start-UiEditorWorker 'vscode' $PolicyHash -OpenAnyway:$OpenAnyway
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
}
$base    = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$fixture = Join-Path $base ('agentswsl-editor-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)

try {
	foreach ( $app in 'vscode', 'grok-build' ) {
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
		Assert ($info.Arguments -notmatch '--disable-(?:extension|updates)') 'Launch overrides editor extensions or updates.'
		$selected = New-AgentsSshEditorStartInfo @parameters -RemoteFolder '/work/App #1'
		Assert ($selected.Arguments.Contains(('ssh-remote+agentswsl-' + $app + '/work/App%20%231"'))) 'The selected remote workspace was not encoded safely.'
		$folder = '/home/agent/Workspaces/Example-0123456789abcdef'
		$multi  = New-AgentsSshEditorStartInfo @parameters -RemoteFolder $folder -NamedWorkspace
		$target = '--file-uri "vscode-remote://ssh-remote+agentswsl-' + $app + $folder + '.code-workspace"'
		Assert ($multi.Arguments.EndsWith($target) -and -not $multi.Arguments.Contains('--folder-uri') -and
			$multi.Arguments.Contains('--classic') -eq ($app -eq 'grok-build')) 'The multi-root SSH file URI or editor mode changed.'
		$direct = New-AgentsSshEditorStartInfo @parameters -RemoteFolder '/work/project.code-workspace'
		Assert ($direct.Arguments.Contains('--folder-uri "') -and $direct.Arguments.EndsWith('/work/project.code-workspace"')) 'An ordinary folder was routed as a file.'
		Assert ($info.Arguments.Contains('--user-data-dir "') -and $info.Arguments.Contains('--extensions-dir "') -and
			-not $info.EnvironmentVariables.ContainsKey('VSCODE_IPC_HOOK_CLI')) 'Editor profile is not isolated.'
		$extensionDir = Join-Path $profile 'Extensions'
		Assert (@([IO.Directory]::GetDirectories($extensionDir)).Count -eq 1 -and $null -ne (Find-AgentsEditorExtension $extensionDir $definition.Extension)) 'Isolated editor must contain only its resolver.'
		$settingsFile = Join-Path $profile 'Data\User\settings.json'
		$current      = [IO.File]::ReadAllText($settingsFile) | ConvertFrom-Json
		Assert ($current.'remote.SSH.configFile' -ceq $config -and -not $current.'remote.SSH.enableAgentForwarding') 'Wrong SSH config or forwarded agent.'
		Assert ($current.'remote.SSH.connectTimeout' -gt 14400) 'The resolver would time out before guest protection.'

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
		}
		[IO.File]::Delete((Join-Path $profile 'Data\User\.agentswsl-editor-preferences-v2'))
		$current | Add-Member -NotePropertyName 'git.enabled' -NotePropertyValue $false
		$current | Add-Member -NotePropertyName 'git.autofetch' -NotePropertyValue $true
		$current | Add-Member -NotePropertyName 'update.mode' -NotePropertyValue 'none'
		$current | Add-Member -NotePropertyName 'nested' -NotePropertyValue @{ 'git.enabled' = $false }
		$legacy = '/* user comment */' + [Environment]::NewLine + ($current | ConvertTo-Json -Depth 4)
		[IO.File]::WriteAllText($settingsFile, $legacy)
		Initialize-AgentsSshEditor @parameters
		$repaired = [IO.File]::ReadAllText($settingsFile)
		Assert ($repaired.Contains('/* user comment */') -and $repaired.Contains('editor.fontSize') -and $repaired.Contains('14430')) 'Repair lost prior settings or did not extend the timeout.'
		$prefs = $repaired.Substring($repaired.IndexOf('{')) | ConvertFrom-Json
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
	Test-NamedWorkspaceRoutes
	Test-EditorWorker $fixture
	'PASS Native editor identity, resolver, workspace, profile repair, worker handoff, failure reporting and cleanup.'
} finally {
	if ( [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -eq $base -and
		[IO.Path]::GetFileName($fixture) -cmatch '^agentswsl-editor-[a-f0-9]{32}$' ) {
		[IO.Directory]::Delete($fixture, $true)
	}
}
