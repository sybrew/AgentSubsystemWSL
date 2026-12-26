# Mocked policy and worker checks. No external executables, network or WSL are used.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Apply.ps1')
$expectedRoot = & "$PSScriptRoot\Get-FixtureRoot.ps1"
$testRoot     = Join-Path $expectedRoot ('agentswsl-apply-test-' + [guid]::NewGuid().ToString('N'))
$script:LogDir = $testRoot
[void][IO.Directory]::CreateDirectory($testRoot)

function Check($condition, [string] $message) { if ( -not $condition ) { throw $message } }

function ExpectError([scriptblock] $action, [string] $part) {

	$caught = ''

	try {
		& $action
	} catch {
		$caught = $_.Exception.Message
	}

	if ( $caught -notlike ('*' + $part + '*') ) {
		throw "Expected error containing '$part', got '$caught'."
	}
}

function Get-AgentsConfigPath { Join-Path $testRoot 'settings.psd1' }

function Get-AgentsWorkerMutexName { 'Local\' + [IO.Path]::GetFileName($testRoot) }

try {
	$config               = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '..\config\sandbox.psd1')
	$config.InboxWindows  = Join-Path $testRoot 'inbox'
	$config.VhdxDirectory = Join-Path $testRoot 'Distro'
	$one                  = Join-Path $testRoot 'project'
	[void][IO.Directory]::CreateDirectory($one)
	$config.Folders   = @(@{ Windows = $one; Mount = '/work/project'; Access = 'read-only' })
	$applicationState = Join-Path $env:LOCALAPPDATA 'AgentsWSL'
	Check ((Get-RefusedReason $applicationState $config.VhdxDirectory) -match 'settings directory') 'The active settings directory was accepted.'
	Check (-not (Get-RefusedReason $one $config.VhdxDirectory)) 'The test project was incorrectly blocked by its parent directory.'
	$package = Split-Path -Parent $PSScriptRoot

	foreach ( $directory in 'app', 'config', 'guest', 'setup', 'windows', 'tests' ) {
		$reason = Get-RefusedReason (Join-Path $package $directory) $config.VhdxDirectory
		Check ($reason -match 'part of the AgentSubSystem installation') "The $directory folder inside the launcher package was accepted."
	}
	$disk = 'D:\Fixture\VirtualDisk'
	Check ((Get-RefusedReason 'D:\Fixture' $disk) -match 'would also share the WSL virtual disk directory') 'A parent of the virtual disk was accepted.'
	Check ((Get-RefusedReason (Join-Path $disk 'project') $disk) -match 'part of the WSL virtual disk directory') 'A folder inside the virtual disk was accepted.'

	# Digests from the original verifier cover missing, empty and populated legacy settings.
	$policy = @{ InboxWindows = 'D:\Fixture\Inbox'; InboxMount = '/dump'; Folders = @(@{ Windows = 'D:\Fixture\Shared\Project'; Mount = '/work/project'; Access = 'read-only' }); HiddenGlobs = @('*.key') }
	Check ((Get-AgentsPolicyHash $policy) -ceq '4ED194B27D078DD11ED8D30F32E50D0A3A5F331FEBD848670DE8A79403870F8F') 'Receipt changed for a profile without legacy roots.'
	$policy.ProtectedWindowsPaths = @()
	Check ((Get-AgentsPolicyHash $policy) -ceq '37CA9330DD75D98189192227564F8D82FA679253FD697A3426F874DA31BE9BD1') 'Receipt changed for an empty legacy list.'
	$policy.ProtectedWindowsPaths = @('D:\Fixture\Shared')
	Check ((Get-AgentsPolicyHash $policy) -ceq '56477128213FA7CA1611885C1AFD90D656622F43B077F4CAE84EC501D078F9DC') 'Receipt changed for an existing legacy list.'
	$entries = @((New-FstabText $policy) -split '\n' | Where-Object { $_ -match ' drvfs ' })
	Check ($entries.Count -eq 2 -and $entries[1].StartsWith('D:\134Fixture\134Shared\134Project /work/project drvfs ro,')) 'The mount table must contain only the inbox and the selected read-only project.'
	ExpectError { Get-FullPathSafe 'relative' } 'absolute'
	ExpectError { Get-FullPathSafe 'C:\one\..\two' } 'ambiguous'
	Check ((ConvertTo-FstabPath 'C:\Sample Folder') -eq 'C:\134Sample\040Folder') 'fstab escaping failed.'
	Check (-not (Test-AgentsLinuxPath '/work/x/../y')) 'Ambiguous mount accepted.'
	Check (Test-AgentsLinuxPath '/work/a/b') 'Valid nested mount rejected.'
	$config.ExampleExtraField = "a'b"
	$revision                 = Save-SandboxConfig $config (Get-AgentsConfigPath) -ExpectedHash '' -PassThru
	Check ($revision -match '^[A-F0-9]{64}$') 'Settings hash missing.'
	$copy = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	Check ($copy.ExampleExtraField -eq "a'b") 'Unknown data was lost in round trip.'
	ExpectError { Save-SandboxConfig $config (Get-AgentsConfigPath) -ExpectedHash 'stale' } 'changed'
	Check ((Get-AgentsConfigRevision (Get-AgentsConfigPath)) -eq $revision) 'Stale write changed the document.'

	Check ((Test-SandboxConfig $config).Errors.Count -eq 0) 'Valid fixture was rejected.'
	& {
		function Get-AgentsConfigPath { Join-Path $testRoot 'late-drive.psd1' }
		$offlineRoot = Join-Path $testRoot 'late-volume'
		function Test-AgentsDriveOffline ( $Path ) { return $Path.StartsWith($offlineRoot) }

		$late = $config.Clone()
		$latePath = Join-Path $offlineRoot 'project'
		$late.Folders = @($config.Folders) + @(@{ Windows = $latePath; Mount = '/work/project-2'; Access = 'read-only' })
		Save-SandboxConfig $late (Get-AgentsConfigPath)
		Check ((Test-SandboxConfig $late -AllowOfflineSavedFolders).Errors.Count -eq 0) 'A saved share on a late drive blocked an unrelated project.'
		Check ((Test-SandboxConfig $late -AllowOfflineSavedFolders -PickerSelectionCount 1).Errors.Count -gt 0) 'The picker introduced an offline folder.'
		$late.Folders[1].Access = 'read-write'
		Check ((Test-SandboxConfig $late -AllowOfflineSavedFolders).Errors.Count -eq 0) 'Editing the requested access to a saved offline share failed.'
		$late.Folders[1].Windows = Join-Path $offlineRoot 'unseen'
		Check ((Test-SandboxConfig $late -AllowOfflineSavedFolders).Errors.Count -gt 0) 'A different missing source inherited a saved share.'
		$late.Folders[1].Windows = $latePath
		$late.Folders[1].Mount = '/work/PROJECT-2'
		Check ((Test-SandboxConfig $late -AllowOfflineSavedFolders).Errors.Count -gt 0) 'An offline share inherited a different Linux target.'
		$late.Folders[1].Mount = '/work/project-2'
		$late.InboxWindows = Join-Path $offlineRoot 'inbox'
		Check ((Test-SandboxConfig $late -AllowOfflineSavedFolders).Errors.Count -gt 0) 'A new inbox on an offline drive was accepted.'
		Save-SandboxConfig $late (Get-AgentsConfigPath)
		Check ((Test-SandboxConfig $late -AllowOfflineSavedFolders).Errors.Count -eq 0) 'The saved inbox could not be deferred during setup.'
		$offlineRoot = Join-Path $testRoot 'another-volume'
		Check ((Test-SandboxConfig $late -AllowOfflineSavedFolders).Errors.Count -gt 0) 'A missing folder on a ready volume was treated as an offline drive.'

		$fstab = New-FstabText $late
		$lines = @($fstab -split "`n" | Where-Object { $_ -match ' drvfs ' })
		Check ($lines.Count -eq 3 -and @($lines | Where-Object { $_ -notmatch ',noauto 0 0$' }).Count -eq 0) 'Cold boot could mount a managed share outside the verifier.'
		Check ($lines[1] -match ' /work/project ' -and $lines[2] -match ' /work/project-2 ') 'The saved mount order changed with drive availability.'
		Check ((New-FstabText $late -LegacyFstab) -ceq $fstab.Replace(',noauto 0 0', ' 0 0')) 'Rollback changed the previous fstab format.'
	}
	$config.Folders += @{ Windows = $one; Mount = '/work/project/subdir'; Access = 'read-write' }
	$problems = (Test-SandboxConfig $config).Errors -join ' '
	Check ($problems -match 'shared folder 2\. This folder is already shared' -and $problems -match 'Linux mount paths overlap') 'Overlapping rules were accepted.'
	$config.Folders = @($config.Folders[0])
	$config.Folders[0].Mount = '/etc'
	Check ((Test-SandboxConfig $config).Errors.Count -gt 0) 'System mount was accepted.'
	$config.Folders[0].Mount = '/work/project'
	$config.Folders[0].Access = 'other'
	Check ((Test-SandboxConfig $config).Errors.Count -gt 0) 'Invalid access mode was accepted.'
	$config.Folders[0].Access = 'read-only'

	& {
		. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')
		$script:WorkPrefix = '/work'
		$script:mountBusy  = $false
		$script:inboxBox   = @{ Text = '' }
		$originalConfig    = $script:config
		$script:configPath = Join-Path $testRoot 'folder-settings.psd1'
		Save-SandboxConfig $originalConfig $script:configPath
		$script:syncCount     = 0
		$script:notices       = @()
		$script:confirmations = 0

		function Test-UiExternalWorker { return $false }

		function Confirm-UiAction { $script:confirmations++; return $true }

		function Start-UiSync { $script:syncCount++ }

		function Show-UiFolderNotice ($Message) { $script:notices += $Message }
		$two = Join-Path $testRoot 'project-two'
		[void][IO.Directory]::CreateDirectory($two)
		$before = Get-AgentsConfigRevision $script:configPath
		Check ((Get-UiFolderSelectionMessage $two) -eq '') 'The picker refused a separate second folder.'
		Check ((Get-UiFolderSelectionMessage $one) -match 'already shared') 'The picker accepted an existing folder.'
		Check ((Get-UiFolderSelectionMessage $testRoot) -match 'virtual disk') 'The picker accepted a parent of the virtual disk.'
		Add-UiFolder $one
		Check ($script:notices.Count -eq 1 -and $script:syncCount -eq 0 -and $script:confirmations -eq 0) 'Invalid selections must explain the problem without starting a restart or confirmation.'
		Check ((Get-AgentsConfigRevision $script:configPath) -eq $before) 'Checking a selection modified the saved settings.'
		Add-UiFolder $two
		$saved = Read-UiConfig
		Check ($saved.Folders.Count -eq 2 -and $saved.Folders[1].Access -eq 'read-only') 'A new second folder must be saved read-only.'
		Check ($script:syncCount -eq 1 -and $script:confirmations -eq 0) 'The accepted folder must apply once without another confirmation.'
		Set-UiFolderAccess $saved.Folders[1].Mount 'read-write' $two
		Set-UiFolderAccess $saved.Folders[1].Mount 'read-only' $two
		Check ((Read-UiConfig).Folders[1].Access -eq 'read-only' -and $script:syncCount -eq 3) 'Repeated edits to the second folder did not apply.'
		Remove-UiFolder $saved.Folders[1].Mount $two
		Check ((Read-UiConfig).Folders.Count -eq 1 -and $script:syncCount -eq 4 -and $script:confirmations -eq 0) 'Removal must apply once without confirmation.'
		$before = Get-AgentsConfigRevision $script:configPath
		Add-UiFolder @($two, $one)
		Check ((Get-AgentsConfigRevision $script:configPath) -eq $before -and $script:syncCount -eq 4) 'An invalid item must reject the entire batch before saving.'
		$script:config = $originalConfig
	}

	$script:mockReg = [pscustomobject]@{ Id = [guid]::NewGuid().ToString('B'); Version = 2; BasePath = $config.VhdxDirectory }

	function Get-AgentsRegistration { return $script:mockReg }
	ExpectError { Get-AgentsOwner $config } 'explicit adoption'
	$ownerFixture = @{ Id = $script:mockReg.Id; BasePath = $config.VhdxDirectory; Token = ('a'*32) }
	Write-AgentsAtomicText (Get-AgentsOwnerPath) ($ownerFixture | ConvertTo-Json)
	Check ((Get-AgentsOwner $config).Id -eq $ownerFixture.Id) 'Existing marker was not recognized.'
	$script:mockReg.Id = 'different-registration'
	ExpectError { Get-AgentsOwner $config } 'different registration'
	$script:mockReg.Id = $ownerFixture.Id

	& {
		function Invoke-WslRoot ( $Bash, $TimeoutSeconds, $RegistrationId, [switch] $PassThru ) {
			Check ($PassThru -and [guid]$RegistrationId -eq $ownerFixture.Id) 'Codex policy lost the owned guest identity.'
			$prefix = "set -- 'codex-thread-policy' '$($ownerFixture.Token)' '"
			Check ($Bash.StartsWith($prefix)) 'Codex policy did not send the owner token.'
			if ( $mode ) { Check ($Bash.StartsWith($prefix + $mode + "' '")) 'Wrong Codex chat policy action.' }
			return $reply
		}

		function Write-AgentsLog ( $EventName ) { return $EventName }

		$mode = ''
		$reply = 'managed'
		Check ((Install-AgentsCodexThreadPolicy $ownerFixture) -ceq 'CodexPolicy') 'Missing guest policy status.'
		Check ((Get-AgentsCodexPolicyState $config).State -eq 'managed') 'Initial chat policy was not recorded.'
		$reply = 'allowed'
		$mode = 'allow'
		Set-AgentsCodexChatAccess $ownerFixture.Id $true
		Check ((Get-AgentsCodexPolicyState $config).State -eq 'allowed') 'Chat permission was not confirmed.'
		$mode = ''
		Check ((Install-AgentsCodexThreadPolicy $ownerFixture) -ceq 'CodexPolicy') 'Repair rejected the existing permission.'
		Check ((Get-AgentsCodexPolicyState $config).State -eq 'allowed') 'Repair reset the existing permission.'
		ExpectError { Set-AgentsCodexChatAccess ([guid]::NewGuid()) $false } 'workspace changed'
		$mode = 'block'
		ExpectError { Set-AgentsCodexChatAccess $ownerFixture.Id $false } 'did not confirm'
		$reply = 'managed'
		Set-AgentsCodexChatAccess $ownerFixture.Id $false
		Check ((Get-AgentsCodexPolicyState $config).State -eq 'managed') 'Chat block was not confirmed.'
		$reply = 'preserved'
		ExpectError { Set-AgentsCodexChatAccess $ownerFixture.Id $false } 'administrator policy'
		$mode = ''
		Check ((Install-AgentsCodexThreadPolicy $ownerFixture) -ceq 'CodexPolicyConflict') 'Missing administrator policy warning.'
		$reply = ''
		ExpectError { Install-AgentsCodexThreadPolicy $ownerFixture } 'Could not verify'
		Check (-not (Get-AgentsCodexPolicyState $config)) 'An interrupted change left an outdated chat status.'
	}

	& {
		$prior             = $config.Clone()
		$prior.HiddenGlobs = @('*.key')
		$request           = $prior.Clone()
		$first             = @{ Windows = (Join-Path $testRoot 'alpha'); Mount = '/work/alpha'; Access = 'read-write' }
		$second            = @{ Windows = (Join-Path $testRoot 'beta'); Mount = '/work/beta'; Access = 'read-only' }
		$request.Folders   = @($first, $prior.Folders[0], $second)
		$hash              = Get-AgentsPolicyHash $request
		$addition          = New-AgentsAdditionProgress $prior $request $ownerFixture $hash $revision
		$rows              = $addition.Progress
		Check ($addition.Phase -ceq 'NewExclusions' -and $rows.Count -eq 2 -and $rows[0].Mount -ceq $first.Mount -and
			$rows[1].Mount -ceq $second.Mount) 'Progress indexes must follow the ordered difference, skipping old folders.'
		Check ($rows[0].Phase -ceq 'Checking' -and $rows[1].Phase -ceq 'Checking') 'A new row already reported a guest event.'

		# Independent scans can report in either order. Ticks within one phase keep its start time.
		foreach ( $line in 'folder 1 Mounting', 'folder 1 Scanning 4', 'folder 0 Mounting', 'folder 0 Scanning 0' ) {
			Check (Update-AgentsAdditionProgress $addition $line) 'A valid progress event was ignored.'
		}
		$started = $rows[1].StartedUtc
		Check (Update-AgentsAdditionProgress $addition 'folder 1 Scanning 4294967296') 'A large scan count was dropped.'
		Check ($rows[0].Items -eq 0 -and $rows[1].Items -eq 4294967296 -and $rows[1].StartedUtc -ceq $started) 'Interleaved counts changed another row or reset the scan timer.'
		Check (-not $first.ContainsKey('Phase') -and -not $second.ContainsKey('Items')) 'Progress modified the requested settings.'
		$before = $addition | ConvertTo-Json -Compress -Depth 7

		foreach ( $line in 'folder -1 Staged', 'folder 2 Offline', 'folder 000000000 Mounting', 'folder 0 Verified',
			'folder 1 scanning 12', 'folder 0 Publishing 3', 'folder 0 Scanning -1', 'folder 0 Scanning 1000000000000000',
			'folder 1 Scanning 7 private-name', 'download 1 4', 'unrelated output' ) {
			Check (-not (Update-AgentsAdditionProgress $addition $line)) 'An invalid guest event was accepted.'
		}
		Check (($addition | ConvertTo-Json -Compress -Depth 7) -ceq $before) 'Invalid guest output changed the receipt.'
		Check (Update-AgentsAdditionProgress $addition 'folder 0 Verifying') 'A valid phase transition was ignored.'
		Check (-not $rows[0].ContainsKey('Items') -and $rows[1].Items -eq 4294967296) 'Advancing one row left stale counts or lost another scan.'
		Set-AgentsMountState Pending 'Private staging.' $null $addition.Phase -Addition $addition
		$state = Get-AgentsMountState
		Check ($state.Status -ceq 'Pending' -and $state.WorkerPid -eq $PID -and $state.WorkerStartedUtc -ceq $addition.WorkerStartedUtc -and
			$state.OwnerId -ceq $ownerFixture.Id -and $state.PolicyHash -ceq $hash -and $state.PriorHash -ceq $revision) 'The pending receipt lost its worker or policy identity.'
		Check ($state.Folders.Count -eq 1 -and $state.Folders[0].Mount -ceq $prior.Folders[0].Mount -and $state.Progress.Count -eq 2 -and
			$state.Progress[1].Items -eq 4294967296) 'The pending receipt mixed verified folders and new scans.'

		# Exercise the transport loop without launching a process. The second line
		# stays incomplete until the next process poll, then the remaining lines
		# arrive together at exit, including a final line without a newline.
		$script:DistroName = 'fixture'
		& {
			function Invoke-AgentsWslText ( $Arguments ) { return $Arguments }
			function Start-AgentsPipeProcess ( $StartInfo ) { throw $StartInfo.Arguments }

			Check ((Get-AgentsDefaultUser) -ceq '-d fixture --cd / --exec /usr/bin/id -un') 'The boot probe inherited a staging mount.'
			ExpectError { Invoke-WslRoot 'fixture' } '-d fixture -u root --cd / --exec /bin/bash -s'
		}
		$addition = New-AgentsAdditionProgress $prior $request $ownerFixture $hash $revision
		$lines    = [IO.StringReader]::new("folder 1 Scanning 8`nfolder 0 Offline`nnoise`nfolder 1 Verifying`nfolder 1 Staged`nfolder 1 Publishing")
		$pending  = [pscustomobject]@{ IsCompleted = $false; Lines = $lines }
		$pending | Add-Member ScriptMethod GetAwaiter {
			if ( -not $this.IsCompleted ) { throw 'A silent guest blocked the priority check.' }
			return $this.Lines.ReadLineAsync().GetAwaiter()
		}
		$reader = [pscustomobject]@{ Reads = 0; Lines = $lines; Pending = $pending }
		$reader | Add-Member ScriptMethod ReadLineAsync {
			$this.Reads++
			if ( $this.Reads -eq 2 ) { return $this.Pending }
			return $this.Lines.ReadLineAsync()
		}
		$pipe = [pscustomobject]@{
			StandardInput  = [IO.StreamWriter]::new([IO.MemoryStream]::new())
			StandardOutput = $reader
			StandardError  = [IO.StringReader]::new('')
			ExitCode       = 0
			Waits          = 0
			Signals        = 0
			During         = $null
		}
		$pipe | Add-Member ScriptMethod WaitForExit {
			$this.Waits++
			if ( $this.Waits -eq 1 ) { return $false }
			if ( $this.Waits -eq 2 ) {
				$this.During = Get-AgentsMountState
				$this.StandardOutput.Pending.IsCompleted = $true
			}
			return $true
		}
		$pipe | Add-Member ScriptMethod Dispose {
			$this.StandardInput.Dispose()
			$this.StandardOutput.Lines.Dispose()
			$this.StandardError.Dispose()
		}
		function Start-AgentsPipeProcess { return $pipe }
		function Test-AgentsExplorerPriority { return $true }
		function Invoke-AgentsGuest ( $Action, $Values, $RegistrationId ) {
			if ( $Action -ceq 'yield-add' -and $Values[0] -ceq $ownerFixture.Token -and
				[guid]$RegistrationId -eq $ownerFixture.Id -and $pipe.Waits -eq 1 ) { $pipe.Signals++ }
		}
		Invoke-WslRoot 'fixture' -RegistrationId $ownerFixture.Id -YieldOwner $ownerFixture.Token -YieldToExplorer -Addition $addition -TimeoutSeconds 5
		Check ($pipe.Signals -eq 1 -and $pipe.During.Progress[1].Items -eq 8 -and $pipe.During.Progress[0].Phase -ceq 'Checking') 'The worker did not report progress and yield while waiting for more lines.'
		$state = Get-AgentsMountState
		Check ($state.Progress[0].Phase -ceq 'Offline' -and $state.Progress[1].Phase -ceq 'Publishing' -and
			-not (Test-AgentsLaunchPolicy $request)) 'The last batch was lost or granted access before verification.'
		Set-AgentsMountState Verified 'Verified fixture.' $config
		Check (-not (Get-AgentsMountState).PSObject.Properties['Progress']) 'A completed check retained stale progress.'
	}

	& {
		$script:stages = [Collections.Generic.List[string]]::new()

		function Invoke-WslRoot {}

		function Stop-AgentsDistro {

			$state = Get-AgentsMountState
			Check ($state.WorkerPid -eq $PID) 'The restart phase must identify the active worker.'
			$script:stages.Add($state.Phase)
		}

		function Get-AgentsDefaultUser { $script:stages.Add((Get-AgentsMountState).Phase); return 'agent' }

		function Invoke-AgentsGuest ($Action, $Values) {
			if ( $Action -eq 'effective' ) {
				$script:stages.Add((Get-AgentsMountState).Phase)
				$script:verifiedGlobs = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Values[2]))
			}
		}
		Set-AgentsGuestPolicy $config $ownerFixture
		Check (($script:stages -join ',') -ceq 'Restarting,Booting,Checking' -and -not $script:verifiedGlobs) 'An empty exclusion list must use the top-level access check.'
		$script:stages.Clear()
		$withExclusions             = $config.Clone()
		$withExclusions.HiddenGlobs = @('*.private', 'private-folder')
		Set-AgentsGuestPolicy $withExclusions $ownerFixture
		Check (($script:stages -join ',') -ceq 'Restarting,Booting,Exclusions') 'The worker must report the exclusion scan while the guest verifies the configured patterns.'
		Check ($script:verifiedGlobs -ceq ($withExclusions.HiddenGlobs -join [char]10)) 'The guest must still verify every configured exclusion.'
		$timingLog = [IO.File]::ReadAllText((Join-Path $testRoot 'apply.log'))
		Check ($timingLog.Contains('Checking folder access.') -and $timingLog.Contains('Applying filename exclusions to shared folders.')) 'The phase log must distinguish the mount check and exclusion scan.'
		Check (-not $timingLog.Contains($config.InboxWindows) -and -not $timingLog.Contains($withExclusions.HiddenGlobs[0])) 'The phase log must omit selected paths and exclusion patterns.'
		$private = "guest stderr: $testRoot`r`nprivate-content"
		$failure = [InvalidOperationException]::new( $private )
		$failure.Data['WslExitCode'] = $private
		Write-AgentsLog $private
		Write-AgentsLog MountsFailed -Failure $failure
		$failureLog = [IO.File]::ReadAllText( ( Join-Path $testRoot 'apply.log' ) ).Substring( $timingLog.Length )
		Check ($failureLog.Trim() -cmatch '^\S+ \S+ Folder update failed\. HRESULT 0x[0-9A-F]{8}\.$') 'Only known events and numeric error codes belong in the log.'
		$script:stages.Clear()

		function Write-AgentIdentity {}
		Restore-AgentsPreviousPolicy $ownerFixture (Get-AgentsConfigPath) '' 'Restored fixture.'
		Check (($script:stages -join ',') -ceq 'Restarting,Booting,Checking') 'Restoring the previous policy must report the same restart, boot and verification boundaries.'
	}

	& {
		function Get-AgentsDefaultUser { return 'agent' }
		function Invoke-AgentsGuest ( $Action, $Values, $RegistrationId ) {
			Check ($Action -ceq 'effective' -and [guid]$RegistrationId -eq $ownerFixture.Id) 'Unexpected legacy verification target.'
			$table = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Values[1]))
			if ( $table.Contains(',noauto') ) {
				$legacy = [InvalidOperationException]::new('Legacy folder handlers.')
				$legacy.Data['WslExitCode'] = 76
				throw $legacy
			}
			Check ($table -ceq (New-FstabText $config -LegacyFstab)) 'Rollback did not verify the original strict mount declaration.'
			$script:legacyChecks++
		}
		$script:legacyChecks = 0
		ExpectError { Confirm-AgentsEffectivePolicy $ownerFixture $config } 'Run Setup.cmd'
		Check ($script:legacyChecks -eq 0) 'A legacy policy was accepted as supporting late drives.'
		Confirm-AgentsEffectivePolicy $ownerFixture $config -AllowLegacy
		Check ($script:legacyChecks -eq 1) 'Recovery could not verify the earlier installed policy.'
	}

	& {
		function Get-AgentsDefaultUser { return 'agent' }
		$checker = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $package 'guest\check-folders.py')))
		$script:effectiveTables = @()
		function Invoke-WslRoot ( $Bash, $TimeoutSeconds, $RegistrationId ) {
			Check ([guid]$RegistrationId -eq $ownerFixture.Id) 'The folder check lost the requested distribution identity.'
			$arguments = [regex]::Match($Bash, "^set -- 'effective' '([^']*)' '([^']*)' '([^']*)' '([^']*)' '([^']*)'; ")
			Check $arguments.Success 'Effective verification did not receive the owner, policy and release checker.'
			Check ($arguments.Groups[1].Value -ceq $ownerFixture.Token -and $arguments.Groups[5].Value -ceq $checker) 'The mount verifier must come from this release.'
			$table = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($arguments.Groups[2].Value))
			$script:effectiveTables += $table
			if ( $table.Contains(',noauto') ) {
				$older = [InvalidOperationException]::new('Fixture uses the previous mount format.')
				$older.Data['WslExitCode'] = 76
				throw $older
			}
		}
		Confirm-AgentsEffectivePolicy $ownerFixture $config -AllowLegacy
		Check ($script:effectiveTables.Count -eq 2 -and $script:effectiveTables[0] -ceq (New-FstabText $config) -and
			$script:effectiveTables[1] -ceq (New-FstabText $config -LegacyFstab)) 'Recovery did not send the release checker for both policy formats.'
	}

	& {
		[void][IO.Directory]::CreateDirectory($config.InboxWindows)
		$script:probePath        = ''
		$script:breakExpectation = $false

		function Invoke-AgentsGuest {
			param($Action, $Values)

			Check ($Action -eq 'probe') 'Unexpected probe operation.'
			$script:probePath = $Values[1]
			$token            = $Values[2]
			Check ([IO.File]::Exists((Join-Path $script:probePath 'approved-read\hostname.exe'))) 'The controlled interop executable is missing.'
			Check ([IO.File]::Exists((Join-Path $script:probePath 'approved-read\.agentswsl-probe-secret'))) 'The synthetic secret is missing.'
			$inboxFile = Join-Path $config.InboxWindows (($Values[4] -split '/')[-1])
			Check ([IO.File]::ReadAllText($inboxFile) -eq $token) 'Windows did not deposit the controlled inbox marker.'

			if ( $script:breakExpectation ) {
				$token = 'wrong'
			}
			[IO.File]::WriteAllText((Join-Path $script:probePath 'approved-write\result.txt'), $token)
		}
		Invoke-AgentsChecks $config $ownerFixture
		Check (-not [IO.Directory]::Exists($script:probePath)) 'Probe leaked temporary data on success.'
		$script:breakExpectation = $true
		ExpectError { Invoke-AgentsChecks $config $ownerFixture } 'permissions'
		Check (-not [IO.Directory]::Exists($script:probePath)) 'Probe leaked temporary data on failure.'
		Check (@([IO.Directory]::GetFiles($config.InboxWindows)).Count -eq 0) 'Probe left a file in the inbox.'
	}

	& {
		$late = $config.Clone()
		$late.InboxWindows = Join-Path $testRoot 'missing-inbox'
		function Test-AgentsDriveOffline ( $Path ) { return $Path -eq $late.InboxWindows }
		function Invoke-AgentsGuest ( $Action, $Values ) {
			Check ($Action -eq 'probe' -and $Values.Count -eq 5 -and $Values[4] -ceq '') 'Offline inbox verification tried to open a missing drive.'
			[IO.File]::WriteAllText((Join-Path $Values[1] 'approved-write\result.txt'), $Values[2])
		}
		Invoke-AgentsChecks $late $ownerFixture
		Check (-not [IO.Directory]::Exists($late.InboxWindows)) 'The setup probe created a placeholder inbox on Windows.'
	}

	# A successful WSL import prints prose; assignment must capture only the identity object.
	& {
		[IO.File]::Delete((Get-AgentsOwnerPath))
		$script:importComplete = $false
		$script:LogDir         = $testRoot

		function Get-VerifiedAgentsRootfs { param($LogDir); return 'fixture.tar' }

		function Get-AgentsRegistration { if ( $script:importComplete ) { return $script:mockReg } }

		function Invoke-AgentsDistributionImport { param($Directory, $Rootfs); $script:importComplete = $true; 'Import finished.' }

		function Invoke-AgentsGuest { param($Action, $Values) }

		function Stop-AgentsDistro {}
		$result = Initialize-AgentsDistro $config
		Check (@($result).Count -eq 1 -and $result.Id -eq $script:mockReg.Id) 'Native import output corrupted the owner object.'
	}

	$script:events    = New-Object 'Collections.Generic.List[string]'
	$script:failProbe = $false

	function Initialize-AgentsDistro { param($Config); return Get-AgentsOwner $Config }

	function Invoke-WslRoot { throw 'Unexpected call to the live WSL transport.' }

	function Invoke-AgentsGuest { param($Action, $Values); $script:events.Add($Action) }

	function Stop-AgentsDistro { $script:events.Add('stop') }

	function Get-AgentsDefaultUser { return 'agent' }

	function Set-AgentsGuestPolicy { param($Config, $Owner); $script:events.Add('apply'); Confirm-AgentsEffectivePolicy $Owner $Config }

	function New-SoftwareBash { throw 'Unexpected provisioning of an existing sandbox.' }

	function Write-AgentIdentity { param($Config); $script:events.Add('identity') }

	function Write-Host {}

	function Confirm-AgentsEffectivePolicy { param($Owner, $Config); if ( $script:failProbe -and $Config.Folders[0].Access -eq 'read-write' ) { throw 'injected probe failure' } }

	function Invoke-AgentsChecks { throw 'Routine grant changes should not write install probes.' }
	$last = Join-Path $testRoot 'last-verified.psd1'
	$readOnlyHash = Get-AgentsPolicyHash $config

	# Explorer can only update an already verified distro. Never bootstrap one from a folder menu.
	ExpectError { Invoke-AgentsMounts -ExpectedPolicyHash $readOnlyHash -ExpectedOwnerId $ownerFixture.Id } 'verify the current sandbox'
	Save-SandboxConfig $config $last
	ExpectError { Invoke-AgentsMounts -ExpectedPolicyHash $readOnlyHash -ExpectedOwnerId ([guid]::NewGuid()) } 'verify the current sandbox'
	Check ($script:events.Count -eq 0) 'An unverified or replaced registration was contacted.'

	$outer = Enter-AgentsWorker

	try {
		Invoke-AgentsMounts -ExpectedPolicyHash $readOnlyHash -ExpectedOwnerId $ownerFixture.Id
		Check ($script:events[0] -ceq 'ownership') 'The pinned mount update proceeded without checking guest ownership.'
	} finally {
		$outer.ReleaseMutex()
		$outer.Dispose()
	}
	Check ((Get-AgentsMountState).Status -eq 'Verified') 'Successful verification was not recorded.'
	Check (Test-AgentsLaunchPolicy $config) 'Matching verified settings were refused.'

	& {
		$expanded = $config.Clone()
		$expanded.Folders += @{ Windows = (Join-Path $testRoot 'project-two'); Mount = '/work/second'; Access = 'read-write' }
		Check (Test-AgentsOnlyAddedFolders $config $expanded) 'An additive change must preserve the existing mounts.'
		$changed = $expanded.Clone()
		$changed.HiddenGlobs = @('*.changed')
		Check (-not (Test-AgentsOnlyAddedFolders $config $changed)) 'Changing exclusions while adding a folder requires the full policy path.'
		$changed.Folders = @($expanded.Folders[1])
		Check (-not (Test-AgentsOnlyAddedFolders $config $changed)) 'Replacing a folder is not additive.'
		$changed = $expanded.Clone()
		$changed.Folders = @($expanded.Folders[0].Clone(), $expanded.Folders[1])
		$changed.Folders[0].Access = 'read-write'
		Check (-not (Test-AgentsOnlyAddedFolders $config $changed)) 'An edited existing permission cannot take the live-add path.'
		$script:liveFailure = $false
		$script:revokeFailure = $false
		$script:incompatible = $false
		$journal = Join-Path $testRoot 'mount-transaction.json'
		$roots = $config.InboxMount + [char]10 + $config.Folders[0].Mount
		function Confirm-AgentsEffectivePolicy($Owner, $Config) { $script:events.Add('check-' + @($Config.Folders).Count) }
		function Set-AgentsGuestPolicy { throw 'Unexpected restart of the distro.' }
		function Invoke-AgentsGuest($Action, $Values, $RegistrationId, $Addition) {
			$script:events.Add($Action)
			if ( $Action -eq 'begin' ) {
				$state = Get-AgentsMountState
				Check ($state.Phase -ceq 'Checking' -and $state.Progress.Count -eq 1 -and $state.Progress[0].Phase -ceq 'Checking' -and
					$state.Progress[0].Mount -ceq '/work/second') 'The new row was missing during the existing folder check.'
			} elseif ( $Action -eq 'live-add' ) {
				Check ($RegistrationId -eq $ownerFixture.Id -and $Values.Count -eq 8) 'The live operation did not pin the expected registration and policy payload.'
				$state = Get-AgentsMountState
				Check ($state.Phase -ceq 'Adding' -and $state.Progress[0].Phase -ceq 'Queued' -and $state.PriorHash -ceq (Get-AgentsConfigRevision $last) -and
					$Addition.PolicyHash -ceq (Get-AgentsPolicyHash $expanded) -and $state.PolicyHash -ceq $Addition.PolicyHash) 'The guest received progress for the wrong transaction.'
				$oldRoots = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Values[3]))
				$newRoots = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Values[4]))
				Check ($oldRoots -ceq $roots -and $newRoots -ceq ($roots + [char]10 + '/work/second')) 'The guest received the wrong baseline or desired mounts.'
				Check (([IO.File]::ReadAllText($journal) | ConvertFrom-Json).Phase -ceq 'Adding') 'An interrupted live add would be recovered as a full restart.'
				if ( $script:liveFailure ) { throw 'fixture mount failed' }

				if ( $script:incompatible ) {
					$failure = [InvalidOperationException]::new('Incompatible folder helpers.')
					$failure.Data['WslExitCode'] = 76
					throw $failure
				}
			} elseif ( $Action -eq 'rollback-live' -and $script:revokeFailure ) {
				$failure = [InvalidOperationException]::new('Restart agents to finish restoring folder access.')
				$failure.Data['WslExitCode'] = 75
				throw $failure
			}
		}
		Save-SandboxConfig $expanded (Get-AgentsConfigPath)
		$script:events.Clear()
		Invoke-AgentsMounts
		Check (($script:events -join ',') -ceq 'check-1,begin,live-add,check-2,identity,commit') 'Adding a share must check the old and new mount sets on the same boot.'
		Check (Test-AgentsLaunchPolicy $expanded) 'The verified live policy was not recorded.'
		Save-SandboxConfig $config $last
		Set-AgentsMountState Verified 'Fixture baseline.' $config
		$script:events.Clear()
		$script:liveFailure = $true
		ExpectError { Invoke-AgentsMounts } 'fixture mount failed'
		Check ((Get-AgentsMountState).Message -ceq 'Previous folder permissions restored.') 'Rollback persisted guest error text.'
		Check (($script:events -join ',') -ceq 'check-1,begin,live-add,rollback-live,check-1,identity,commit') 'Recoverable live-add failure must restore the prior share set in place.'
		Check ((Test-AgentsLaunchPolicy $config) -and -not [IO.File]::Exists($journal)) 'A completed rollback left an unverified baseline.'
		$script:revokeFailure = $true
		ExpectError { Invoke-AgentsMounts } 'Recovery needs attention'
		Check ((Get-AgentsMountState).Message -ceq 'Sandbox recovery needs attention.') 'A failed rollback persisted the original or nested guest error.'
		Check ((Get-AgentsMountState).Status -ceq 'Failed' -and [IO.File]::Exists($journal)) 'An unresolved live rollback must retain the recovery record and block new launches.'
		$script:events.Clear()
		Save-SandboxConfig $config (Get-AgentsConfigPath)
		ExpectError { Invoke-AgentsMounts } 'Restart agents to finish restoring'
		Check ((Get-AgentsMountState).Message -ceq 'Sandbox recovery needs attention.') 'An interrupted transaction persisted the recovery error.'
		Check (($script:events -join ',') -ceq 'rollback-live') 'An unattended retry restarted the distro despite an open handle.'
		$script:events.Clear()
		function Stop-AgentsDistro {
			$script:events.Add('stop')
			$script:revokeFailure = $false
		}
		Invoke-AgentsMounts -AllowRecoveryRestart
		Check (($script:events -join ',') -ceq 'rollback-live,stop,rollback-live,check-1,identity,commit') 'Confirmed recovery must restart once, restore the previous policy and skip any redundant reapplication.'
		Check ((Test-AgentsLaunchPolicy $config) -and -not [IO.File]::Exists($journal)) 'Recovery did not publish the prior effective policy.'

		$script:incompatible = $true
		$script:liveFailure  = $false
		$script:events.Clear()
		Save-SandboxConfig $expanded (Get-AgentsConfigPath)
		$exitCode = $null

		try {
			Invoke-AgentsMounts
		} catch {
			$exitCode = $_.Exception.Data['WslExitCode']
		}
		Check ($exitCode -eq 76) 'Explorer needs the typed compatibility result after recovering the prior policy.'
		Check (($script:events -join ',') -ceq 'check-1,begin,live-add,rollback-live,check-1,identity,commit') 'Incompatible helpers caused an unconfirmed restart.'
		$script:events.Clear()

		function Set-AgentsGuestPolicy($Config, $Owner) {
			Check (([IO.File]::ReadAllText($journal) | ConvertFrom-Json).Phase -ceq 'Applying') 'An interrupted helper upgrade would be recovered as a live addition.'
			$script:events.Add('upgrade')
			Stop-AgentsDistro
			Confirm-AgentsEffectivePolicy $Owner $Config
		}
		Invoke-AgentsMounts -AllowRecoveryRestart -ExpectedPolicyHash (Get-AgentsPolicyHash $expanded)
		$recoveryLog = [IO.File]::ReadAllText( ( Join-Path $testRoot 'apply.log' ) )
		Check ($recoveryLog.Contains( 'WSL exit code 76.' ) -and
			$recoveryLog -notmatch 'Incompatible folder helpers|fixture mount failed|Restart agents to finish restoring') 'A live update must keep the numeric exit code and discard guest output.'
		Check (($script:events -join ',') -ceq 'check-1,begin,live-add,ownership,upgrade,stop,check-2,identity,commit') 'Confirmed helper upgrade must recheck ownership, restart once and verify the requested mounts.'
		Check (Test-AgentsLaunchPolicy $expanded) 'The confirmed update did not publish the requested policy.'
		& {
			$script:removeExit = 0
			$script:editOnBusy = $false
			$script:changeOwner = $false

			function Invoke-AgentsGuest($Action, $Values, $RegistrationId) {
				$script:events.Add($Action)

				if ( $Action -ne 'live-remove' ) { return }
				Check ($RegistrationId -eq $ownerFixture.Id -and $Values.Count -eq 8) 'Removal must target the registered guest and carry both policy descriptions.'
				$before = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Values[3]))
				$after  = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Values[4]))
				Check ($before -ceq ($roots + [char]10 + '/work/second') -and $after -ceq $roots) 'Removal sent the wrong old or retained folders.'
				Check (([IO.File]::ReadAllText($journal) | ConvertFrom-Json).Phase -ceq 'Removing') 'Removal must be recoverable before asking the guest to unmount anything.'

				if ( $script:editOnBusy ) { Save-SandboxConfig $expanded (Get-AgentsConfigPath) }

				if ( $script:changeOwner ) {
					$other = $ownerFixture.Clone()
					$other.Token = 'b' * 32
					Write-AgentsAtomicText (Get-AgentsOwnerPath) ($other | ConvertTo-Json)
				}

				if ( $script:removeExit ) {
					$failure = [InvalidOperationException]::new('Fixture removal could not finish live.')
					$failure.Data['WslExitCode'] = $script:removeExit
					throw $failure
				}
			}

			function Set-AgentsGuestPolicy($Config, $Owner) {
				Check (([IO.File]::ReadAllText($journal) | ConvertFrom-Json).Phase -ceq 'Applying') 'Restart fallback must first checkpoint the full policy transaction.'
				$script:events.Add('configure')
				Stop-AgentsDistro
				Confirm-AgentsEffectivePolicy $Owner $Config
			}
			Save-SandboxConfig $config (Get-AgentsConfigPath)

			foreach ( $code in @(0, 76, 77) ) {
				Save-SandboxConfig $expanded $last
				Set-AgentsMountState Verified 'Fixture baseline.' $expanded
				$script:removeExit = $code
				$script:events.Clear()
				Invoke-AgentsMounts
				$expected = if ( $code ) { 'begin,live-remove,ownership,configure,stop,check-1,identity,commit' } else { 'begin,live-remove,check-1,identity,commit' }
				Check (($script:events -join ',') -ceq $expected) 'Idle removal should unmount immediately. A busy mount or earlier helper should restart only once.'
				Check (Test-AgentsLaunchPolicy $config) 'The surviving policy was not recorded after removal.'
				$script:events.Clear()
				Invoke-AgentsMounts -ExpectedPolicyHash (Get-AgentsPolicyHash $config)
				Check (-not $script:events.Count) 'A queued request for an already verified policy must not reapply it.'
			}
			Save-SandboxConfig $expanded $last
			Set-AgentsMountState Verified 'Fixture baseline.' $expanded
			$script:editOnBusy = $true
			ExpectError { Invoke-AgentsMounts } 'changed during verification'
			Check (($script:events -join ',') -ceq 'begin,live-remove,rollback-live,check-2,identity,commit') 'A superseded removal restarted agents or published the wrong policy.'
			Check (Test-AgentsLaunchPolicy $expanded) 'The superseding settings were overwritten after rollback.'
			$script:events.Clear()
			$script:editOnBusy = $false
			$script:changeOwner = $true
			Save-SandboxConfig $config (Get-AgentsConfigPath)

			try {
				ExpectError { Invoke-AgentsMounts } 'distro changed during verification'
				Check (-not $script:events.Contains('configure') -and -not $script:events.Contains('stop')) 'A changed owner was allowed to take the restart fallback.'
			} finally {
				$script:changeOwner = $false
				Write-AgentsAtomicText (Get-AgentsOwnerPath) ($ownerFixture | ConvertTo-Json)
				Save-SandboxConfig $expanded (Get-AgentsConfigPath)
			}
			$script:events.Clear()
			Write-AgentsAtomicText $journal (@{ Owner = $ownerFixture.Id; Phase = 'Removing'; PriorHash = Get-AgentsConfigRevision $last } | ConvertTo-Json)
			Invoke-AgentsMounts
			Check (($script:events -join ',') -ceq 'rollback-live,check-2,identity,commit') 'An interrupted live removal must recover before accepting another request.'
			$script:events.Clear()
			$updated = $config.Clone()
			$updated.HiddenGlobs = @('*.changed')
			Save-SandboxConfig $updated (Get-AgentsConfigPath)
			Invoke-AgentsMounts
			Check (($script:events -join ',') -ceq 'begin,configure,stop,check-1,identity,commit') 'Changing exclusions at the same time as removing a folder requires the full policy path.'
		}
		Save-SandboxConfig $config (Get-AgentsConfigPath)
		Save-SandboxConfig $config $last
		Set-AgentsMountState Verified 'Fixture baseline.' $config
	}

	& {
		$path = Get-AgentsConfigPath
		$journal = Join-Path $testRoot 'mount-transaction.json'
		$writable = $config.Clone()
		$writable.Folders = @($config.Folders[0].Clone())
		$writable.Folders[0].Access = 'read-write'
		$script:replaceRequest = $false

		function Invoke-AgentsGuest ($Action, $Values, $RegistrationId) {

			$script:events.Add($Action)

			if ( $Action -ne 'live-access' ) { return }
			Check ($RegistrationId -eq $ownerFixture.Id -and $Values.Count -eq 8 -and $Values[0] -ceq $ownerFixture.Token) 'The access change did not target the verified guest.'
			Check ($Values[1] -ceq (Get-AgentsGuestPolicyArguments $before).Fstab -and $Values[2] -ceq (Get-AgentsGuestPolicyArguments $after).Fstab -and $Values[3] -ceq $Values[4]) 'The worker sent the wrong access modes or changed the share roots.'
			Check (([IO.File]::ReadAllText($journal) | ConvertFrom-Json).Phase -ceq 'ChangingAccess') 'The worker changed access before recording its recovery checkpoint.'

			if ( $script:replaceRequest ) { Save-SandboxConfig $before $path }

			if ( $code ) {
				$failure = [InvalidOperationException]::new('Fixture access change needs a restart.')
				$failure.Data['WslExitCode'] = $code
				throw $failure
			}
		}

		function Set-AgentsGuestPolicy ($Config, $Owner) {

			Check (([IO.File]::ReadAllText($journal) | ConvertFrom-Json).Phase -ceq 'Applying') 'The restart fallback used a live recovery checkpoint.'
			Set-AgentsMountPhase Restarting
			Stop-AgentsDistro
			Set-AgentsMountPhase Booting
			Confirm-AgentsEffectivePolicy $Owner $Config
		}

		function Confirm-AgentsEffectivePolicy ($Owner, $Config) { $script:events.Add('check-' + $Config.Folders[0].Access) }

		foreach ( $after in $writable, $config ) {
			$before = if ( $after.Folders[0].Access -ceq 'read-write' ) { $config } else { $writable }

			foreach ( $code in 0, 76, 77 ) {
				Save-SandboxConfig $before $last
				Save-SandboxConfig $after $path
				Set-AgentsMountState Verified 'Fixture baseline.' $before
				$script:events.Clear()
				Invoke-AgentsMounts -ExpectedPolicyHash (Get-AgentsPolicyHash $after)
				$fallback = if ( $code ) { 'ownership,stop,' } else { '' }
				$receipt = Get-AgentsMountState
				Check (([bool]$receipt.PSObject.Properties['RestartedDistro']) -eq ([bool]$code)) 'Only the verified restart fallback should carry the editor recovery hint.'
				$expected = 'begin,live-access,' + $fallback + 'check-' + $after.Folders[0].Access + ',identity,commit'
				Check (($script:events -join ',') -ceq $expected -and (Test-AgentsLaunchPolicy $after)) 'A requested mode was not verified or restarted the distro unnecessarily.'
			}
		}

		$script:replaceRequest = $true
		$code = 77
		Save-SandboxConfig $before $last
		Set-AgentsMountState Verified 'Fixture baseline.' $before
		$script:events.Clear()
		ExpectError { Invoke-AgentsMounts } 'changed during verification'
		Check (($script:events -join ',') -ceq 'begin,live-access,rollback-live,check-read-write,identity,commit') 'A stale fallback restarted the distro or failed to verify its rollback.'

		$script:events.Clear()
		Write-AgentsAtomicText $journal (@{ Owner = $ownerFixture.Id; Phase = 'ChangingAccess'; PriorHash = Get-AgentsConfigRevision $last } | ConvertTo-Json)
		Invoke-AgentsMounts
		Check (($script:events -join ',') -ceq 'rollback-live,check-read-write,identity,commit') 'An interrupted live access change must recover before starting new work.'

		$changed = $writable.Clone()
		$changed.HiddenGlobs = @('*.changed')
		Check (-not (Test-AgentsOnlyChangedAccess $config $changed)) 'A simultaneous exclusion edit cannot be applied as a mode-only change.'
		$changed = $writable.Clone()
		$changed.Folders = @($writable.Folders[0].Clone())
		$changed.Folders[0].Windows = Join-Path $testRoot 'replacement'
		Check (-not (Test-AgentsOnlyChangedAccess $config $changed)) 'A replaced Windows folder cannot be treated as a mode-only change.'
	}

	& {
		$path = Get-AgentsConfigPath
		$queue = Join-Path $testRoot 'queued-folder-policy.sha256'
		$baseline = $config.Clone()
		$first = $config.Folders[0].Clone()
		$first.Access = 'read-write'
		$second = @{ Windows = (Join-Path $testRoot 'project-two'); Mount = '/work/second'; Access = 'read-only' }
		$baseline.Folders = @($first, $second)
		$older = @{ Windows = (Join-Path $testRoot 'older'); Mount = '/work/older'; Access = 'read-only' }
		$newer = @{ Windows = (Join-Path $testRoot 'newer'); Mount = '/work/newer'; Access = 'read-only' }
		foreach ( $row in $older, $newer ) { [void][IO.Directory]::CreateDirectory($row.Windows) }
		$pendingAdd = $baseline.Clone()
		$pendingAdd.Folders = @($first, $second, $older)
		$edited = $pendingAdd.Clone()
		$edited.Folders = @($first.Clone(), $second.Clone(), $older)
		$edited.Folders[0].Access = 'read-only'
		$edited.Folders[1].Access = 'read-write'
		$addedHash = Get-AgentsPolicyHash $pendingAdd
		$editedHash = Get-AgentsPolicyHash $edited
		$script:interruptAdd = $true
		$script:canYieldToExplorer = $false

		function Invoke-AgentsGuest ($Action, $Values, $RegistrationId, [switch] $YieldToExplorer, [string] $YieldPolicyHash) {
			$script:events.Add($Action)
			if ( $Action -eq 'live-add' -and $script:interruptAdd ) {
				Check ($YieldPolicyHash -ceq $addedHash -and [bool]$YieldToExplorer -eq $script:canYieldToExplorer) 'Staging did not watch the active request or yielded to its own Explorer reservation.'
				Save-SandboxConfig $edited $path -RequestFolderUpdate
				$interrupted = [InvalidOperationException]::new('Private staging was interrupted.')
				$interrupted.Data['WslExitCode'] = 78
				throw $interrupted
			}
		}
		foreach ( $foreground in $false, $true ) {
			Save-SandboxConfig $baseline $path
			Save-SandboxConfig $baseline $last
			Set-AgentsMountState Verified 'Fixture baseline.' $baseline
			Save-SandboxConfig $pendingAdd $path -RequestFolderUpdate
			[void](Clear-AgentsQueuedPolicy $path $addedHash)
			$script:canYieldToExplorer = -not $foreground
			$script:events.Clear()
			$options = @{ ExpectedPolicyHash = $addedHash }
			if ( $foreground ) { $options.ExpectedOwnerId = $ownerFixture.Id }
			$exitCode = 0
			try { Invoke-AgentsMounts @options } catch { $exitCode = $_.Exception.Data['WslExitCode'] }
			$expectedCode = if ( $foreground ) { 78 } else { 0 }
			Check ($exitCode -eq $expectedCode -and $script:events.Contains('rollback-live')) 'Superseded private staging must roll back and notify the foreground caller.'
			Check ((Test-AgentsLaunchPolicy $baseline) -and (Test-AgentsQueuedPolicy $queue $editedHash) -and -not (Test-AgentsQueuedPolicy $queue $addedHash)) 'An interrupted addition lost the newer approval or marked unverified access effective.'
		}
		$script:interruptAdd = $false
		# The dropdown changed during an older scan. Apply both existing modes
		# on the current boot before allowing the new share to be published.
		[void](Clear-AgentsQueuedPolicy $path $editedHash)
		$script:events.Clear()
		Invoke-AgentsMounts -ExpectedPolicyHash $editedHash
		$effective = Import-PowerShellDataFile -LiteralPath $last
		Check ($effective.Folders.Count -eq 2 -and $effective.Folders[0].Access -ceq 'read-only' -and $effective.Folders[1].Access -ceq 'read-write') 'The access change did not go first or required a restart per edited share.'
		Check (($script:events -join ',') -ceq 'begin,live-access,identity,commit' -and (Test-AgentsQueuedPolicy $queue $editedHash)) 'The live permission change lost or prematurely applied the older addition.'
		$again = $edited.Clone()
		$again.Folders += $newer
		Save-SandboxConfig $again $path -RequestFolderUpdate
		$againHash = Get-AgentsPolicyHash $again
		[void](Clear-AgentsQueuedPolicy $path $againHash)
		Invoke-AgentsMounts -ExpectedPolicyHash $againHash
		$effective = Import-PowerShellDataFile -LiteralPath $last
		Check ($effective.Folders.Count -eq 3 -and $effective.Folders[2].Mount -ceq $newer.Mount -and (Test-AgentsQueuedPolicy $queue $againHash)) 'A new addition waited behind the older private scan.'
		[void](Clear-AgentsQueuedPolicy $path $againHash)
		Invoke-AgentsMounts -ExpectedPolicyHash $againHash
		Check ((Test-AgentsLaunchPolicy $again) -and -not [IO.File]::Exists($queue)) 'The deferred folder did not converge to the saved policy.'
		$revoking = $baseline.Clone()
		$revoking.Folders = @($second, $newer)
		$next = Get-AgentsNextFolderPolicy $baseline $revoking @($newer.Mount, $first.Mount)
		Check ($next.Folders.Count -eq 1 -and $next.Folders[0].Mount -ceq $second.Mount) 'A newer grant ran before an outstanding revocation.'
		$revoking.HiddenGlobs = @('*.fixture')
		$next = Get-AgentsNextFolderPolicy $baseline $revoking @($newer.Mount)
		Check ((Get-AgentsPolicyHash $next) -ceq (Get-AgentsPolicyHash $revoking)) 'A folder priority hint split a change to the exclusion policy.'
		# Three edits arrive together: remove a share, upgrade another, then
		# downgrade the first. Complete both revocations before granting write.
		$compoundBase = $baseline.Clone()
		$compoundBase.Folders += $older
		$upgraded = $baseline.Clone()
		$upgraded.Folders = @($first, $edited.Folders[1])
		$final = $edited.Clone()
		$final.Folders = @($edited.Folders[0], $edited.Folders[1])
		Save-SandboxConfig $compoundBase $path
		Save-SandboxConfig $compoundBase $last
		Set-AgentsMountState Verified 'Compound change baseline.' $compoundBase
		Save-SandboxConfig $baseline $path -RequestFolderUpdate
		Save-SandboxConfig $upgraded $path -RequestFolderUpdate
		Save-SandboxConfig $final $path -RequestFolderUpdate
		$finalHash = Get-AgentsPolicyHash $final

		foreach ( $step in 'downgrade', 'remove', 'upgrade' ) {
			Check (Clear-AgentsQueuedPolicy $path $finalHash) 'A mixed live change lost its next pass.'
			$script:events.Clear()
			Invoke-AgentsMounts -ExpectedPolicyHash $finalHash
			$effective = Import-PowerShellDataFile -LiteralPath $last
			$action = if ( $step -eq 'remove' ) { 'live-remove' } else { 'live-access' }
			Check (($script:events -join ',') -ceq ('begin,' + $action + ',identity,commit')) 'Mixed folder operations started an avoidable restart or used the wrong transaction.'
			Check ($effective.Folders[0].Access -ceq 'read-only' -and ($effective.Folders.Count -eq 3) -eq ($step -eq 'downgrade') -and
				($effective.Folders[1].Access -ceq 'read-write') -eq ($step -eq 'upgrade')) 'The worker violated revocation order or published a grant too early.'
		}
		Check ((Test-AgentsLaunchPolicy $final) -and -not [IO.File]::Exists($queue)) 'Mixed live changes did not converge on the final settings.'
		$bulk = $baseline.Clone()
		$bulk.Folders += @($older, $newer)
		Save-SandboxConfig $baseline $path
		Save-SandboxConfig $baseline $last
		Set-AgentsMountState Verified 'Fixture baseline.' $baseline
		Save-SandboxConfig $bulk $path -RequestFolderUpdate
		$bulkHash = Get-AgentsPolicyHash $bulk
		[void](Clear-AgentsQueuedPolicy $path $bulkHash)
		Invoke-AgentsMounts -ExpectedPolicyHash $bulkHash
		Check ((Test-AgentsLaunchPolicy $bulk) -and -not [IO.File]::Exists($queue)) 'Adding several folders in a single picker submission should run as one interruptible transaction.'
		& {
			Save-SandboxConfig $baseline $path
			Save-SandboxConfig $baseline $last
			Set-AgentsMountState Verified 'Fixture baseline.' $baseline
			Save-SandboxConfig $pendingAdd $path -RequestFolderUpdate
			Save-SandboxConfig $edited $path -RequestFolderUpdate
			[void](Clear-AgentsQueuedPolicy $path $editedHash)
			function Invoke-AgentsGuest ($Action) {
				if ( $Action -eq 'live-access' ) { throw 'Injected failure in a partial permission update.' }
			}
			ExpectError { Invoke-AgentsMounts -ExpectedPolicyHash $editedHash } 'Injected failure'
			Check ((Test-AgentsLaunchPolicy $baseline) -and -not [IO.File]::Exists($queue)) 'A failed partial update must restore the verified baseline and stop automatic retries.'
		}
		Save-SandboxConfig $config $path
		Save-SandboxConfig $config $last
		Set-AgentsMountState Verified 'Fixture baseline.' $config
	}

	$config.Folders[0].Access = 'read-write'
	Save-SandboxConfig $config (Get-AgentsConfigPath)
	$previousEvents = $script:events.Count
	ExpectError { Invoke-AgentsMounts -ExpectedPolicyHash $readOnlyHash } 'changed before verification'
	Check ($script:events.Count -eq $previousEvents) 'Superseded UI approval made changes inside the distro.'
	Check (-not (Test-AgentsLaunchPolicy $config)) 'Changed permissions considered already effective.'
	$script:failProbe = $true
	ExpectError { Invoke-AgentsMounts } 'injected probe failure'
	$state = Get-AgentsMountState
	Check ($state.Status -eq 'Verified' -and $state.Folders[0].Access -eq 'read-only' -and $state.Message -match 'restored') 'Previous permissions did not survive rollback.'
	Check ($script:events.Contains('rollback-live')) 'Live guest rollback did not run.'
	Check (-not (Test-AgentsLaunchPolicy $config)) 'Requested access incorrectly marked effective after rollback.'
	Check (-not [IO.File]::Exists((Join-Path $testRoot 'mount-transaction.json'))) 'Completed rollback left an active transaction.'
	$script:failProbe = $false
	Write-AgentsAtomicText (Join-Path $testRoot 'mount-transaction.json') (@{ Owner = $ownerFixture.Id; Phase = 'Applying' } | ConvertTo-Json)
	Invoke-AgentsMounts
	Check (Test-AgentsLaunchPolicy $config) 'Interrupted transaction did not recover.'
	& {
		Set-AgentsMountState Failed 'Fixture requires a fresh check.' $null
		function Confirm-AgentsEffectivePolicy { throw 'persistent permission failure' }
		ExpectError { Invoke-AgentsMounts } 'Recovery needs attention'
		Check ((Get-AgentsMountState).Status -eq 'Failed') 'A failed rollback check was published as verified.'
		Check (-not (Test-AgentsLaunchPolicy $config)) 'An unverified rollback could launch an agent.'
	}
	$script:mockReg.Id = 'replaced-registration'
	Check (-not (Test-AgentsLaunchPolicy $config)) 'Replaced distro accepted a stale verified state.'
	$realProfile = $env:USERPROFILE

	try {
		$env:USERPROFILE = $testRoot
		$wslSettings     = Join-Path $testRoot '.wslconfig'
		$existing        = @('[wsl2] # local overrides', 'processors=4', 'swap=6GB', 'memory=8GB', 'nestedVirtualization=true',
					  '[experimental]', 'autoMemoryReclaim=gradual', '# preserve this comment')
		[IO.File]::WriteAllLines($wslSettings, [string[]]$existing)
		$limits = @{ Processors = 2; Memory = '1TB'; Swap = ''; AutoMemoryReclaim = '' }
		Update-WslResourceConfig $limits -PreserveUnspecifiedOptions
		$expected = @($existing[0], 'processors=2', 'memory=1TB', $existing[2]) + $existing[4..7]
		Check (([IO.File]::ReadAllLines($wslSettings) -join "`n") -ceq ($expected -join "`n")) 'Changing CPU and RAM overwrote other WSL settings.'
		$limits.Memory     = ''
		$limits.Processors = 0
		Update-WslResourceConfig $limits -PreserveUnspecifiedOptions
		$expected = @($existing[0], $existing[2]) + $existing[4..7]
		Check (([IO.File]::ReadAllLines($wslSettings) -join "`n") -ceq ($expected -join "`n")) 'Restoring defaults removed unrelated WSL settings.'
		$limits.Swap              = '2GB'
		$limits.AutoMemoryReclaim = 'dropCache'
		Update-WslResourceConfig $limits -PreserveUnspecifiedOptions
		$updated = [IO.File]::ReadAllLines($wslSettings)
		Check ($updated -ccontains 'swap=2GB' -and $updated -ccontains 'autoMemoryReclaim=dropCache') 'Full configuration no longer applies explicit swap and reclaim values.'
	} finally {
		$env:USERPROFILE = $realProfile
	}
	'PASS Apply policy, settings concurrency, ownership, effective state, downgrade, rollback, recovery and resource limits.'
} finally {
	if ( [IO.Path]::GetDirectoryName($testRoot).TrimEnd('\') -eq $expectedRoot.TrimEnd('\') -and
		[IO.Path]::GetFileName($testRoot) -match '^agentswsl-apply-test-[a-f0-9]{32}$' ) {
		foreach ( $file in [IO.Directory]::GetFiles($testRoot) ) {
			[IO.File]::Delete($file)
		}

		foreach ( $child in @('project', 'project-two', 'older', 'newer', 'inbox', 'Distro') ) {
			$dir = Join-Path $testRoot $child

			if ( [IO.Directory]::Exists($dir) ) {
				[IO.Directory]::Delete($dir)
			}
		}
		[IO.Directory]::Delete($testRoot)
	}
}
