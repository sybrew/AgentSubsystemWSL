# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# AgentsWSL provisioning. Runtime data lives in the current user's local settings directory.
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot 'AgentsWSL.Wsl.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.Policy.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.Software.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.GitPolicy.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.ExclusionBridge.ps1')
$script:mountProgressChanged = $null
$script:mountRestarted       = $false

# Only these descriptions and numeric error codes belong in the shareable log.
# Exception text and guest stderr can contain paths, arguments or credentials.
$script:applyMessages = @{
	Preparing           = 'Preparing the managed WSL distribution. A new installation downloads and verifies Ubuntu.'
	Applying            = 'Applying folder settings.'
	Checking            = 'Checking folder access.'
	CheckingExisting    = 'Verifying existing mounts.'
	Exclusions          = 'Applying filename exclusions to shared folders.'
	NewExclusions       = 'Applying filename exclusions to new folders.'
	Adding              = 'Mounting new folders.'
	Removing            = 'Removing folders from agents.'
	ChangingAccess      = 'Changing shared folder access.'
	UpdatingHelpers     = 'Updating folder helpers before restarting agents.'
	FinishingRemoval    = 'Restarting agents to finish removing folders.'
	FinishingAccess     = 'Restarting agents to finish changing folder access.'
	Restarting          = 'Restarting the managed distro.'
	RestoringAccess     = 'Restarting agents to restore the previous folder access.'
	RestoringPolicy     = 'Restarting to restore the previous policy.'
	Booting             = 'Starting the managed distro.'
	Installing          = 'Setting up software in the managed distro.'
	InstallingSoftware  = 'Installing verified software. First installation can take several minutes.'
	TestingIsolation    = 'Testing read and write isolation with temporary files.'
	CodexPolicy         = 'Verified the guest policy file for Codex desktop chat tools. Reconnect Codex and start a new chat.'
	CodexPolicyConflict = 'Codex desktop chat guard not installed. Existing Linux policy preserved. Ask an administrator to review /etc/codex/requirements.toml or use the Codex CLI in agents.'
	Verified            = 'Sandbox folder permissions verified.'
	Paused              = 'Paused a folder update for a newer request.'
	PauseFailed         = 'Could not pause private staging. The next request will wait for this folder check.'
	ClearRequestFailed  = 'Could not clear the failed request from the queue. Continuing folder recovery.'
	CleanupFailed       = 'Could not remove an unused folder link. Cleanup will retry on the next folder update.'
	LiveUpdateFailed    = 'The live folder update requires a restart.'
	RecoveryFailed      = 'Sandbox recovery needs attention.'
	MountsFailed        = 'Folder update failed.'
	SetupFailed         = 'Sandbox setup failed.'
}

function Write-AgentsLog {
	param([string] $EventName, [Exception] $Failure)

	$message = $script:applyMessages[$EventName]

	if ( -not $message ) { return }

	if ( $Failure ) {
		$message += ' HRESULT 0x{0:X8}.' -f $Failure.GetBaseException().HResult
		$exitCode = $Failure.Data['WslExitCode']

		if ( $exitCode -is [int] ) {
			$message += ' WSL exit code {0}.' -f $exitCode
		}
	}

	[void][IO.Directory]::CreateDirectory($script:LogDir)
	$line = '{0:u} {1}' -f [DateTime]::UtcNow, $message
	Write-Host $line
	Add-Content -LiteralPath (Join-Path $script:LogDir 'apply.log') -Value $line -Encoding UTF8
}

function Set-AgentsMountPhase( [string] $Phase, [string] $EventName = $Phase, $Addition ) {

	# Booting follows a successful managed termination. The Restarting phase
	# alone only records intent and can also precede a failure.
	if ( $Phase -eq 'Booting' ) { $script:mountRestarted = $true }
	$message = $script:applyMessages[$EventName]
	Set-AgentsMountState Pending $message $null $Phase -Addition $Addition
	Write-AgentsLog $EventName

	if ( $script:mountProgressChanged ) {
		$script:mountProgressChanged.Invoke( $message )
	}
}

function New-AgentsAdditionProgress ( $Previous, $Config, $Owner, $RequestHash, $PriorHash ) {

	# live_add identifies new rows by their position in this ordered difference.
	$known = @($Previous.Folders | ForEach-Object Mount)
	$now   = [DateTime]::UtcNow.ToString('o')
	$rows  = @(foreach ( $folder in $Config.Folders ) {
		if ( $known -ccontains $folder.Mount ) { continue }
		$row            = $folder.Clone()
		$row.Phase      = 'Checking'
		$row.StartedUtc = $now
		$row
	})
	$process = [Diagnostics.Process]::GetCurrentProcess()
	try {
		return @{
			WorkerStartedUtc = $process.StartTime.ToUniversalTime().ToString('o')
			OwnerId          = $Owner.Id
			PolicyHash       = $RequestHash
			PriorHash        = $PriorHash
			Folders          = @($Previous.Folders)
			Progress         = $rows
			Phase            = if ( $Config.HiddenGlobs ) { 'NewExclusions' } else { 'Adding' }
		}
	} finally { $process.Dispose() }
}

function Update-AgentsAdditionProgress ( $Addition, [string] $Line ) {

	# Ignore unrelated guest output. Nothing from this stream grants access.
	if ( $Line -cnotmatch '^folder ([0-9]{1,8}) (Mounting|Scanning|Verifying|Staged|Offline|Publishing)(?: ([0-9]{1,15}))?$' ) { return }
	$index = [int]$Matches[1]
	$stage = $Matches[2]
	if ( $index -ge $Addition.Progress.Count -or ($Matches[3] -and $stage -cne 'Scanning') ) { return }

	$row = $Addition.Progress[$index]
	if ( $row.Phase -cne $stage ) {
		$row.Phase      = $stage
		$row.StartedUtc = [DateTime]::UtcNow.ToString('o')
		$row.Remove('Items')
	}
	if ( $Matches[3] ) { $row.Items = [long]$Matches[3] }
	return $true
}

function Invoke-WslRoot {
	param([string] $Bash, [int] $TimeoutSeconds = 1800, [guid] $RegistrationId = [guid]::Empty, [string] $YieldOwner,
		[string] $YieldPolicyHash, [switch] $YieldToExplorer, [switch] $PassThru, [switch] $ForwardDownloadProgress, $Addition,
		[Threading.CancellationToken] $CancellationToken = [Threading.CancellationToken]::None)

	$CancellationToken.ThrowIfCancellationRequested()

	if ( $script:DistroName -notmatch '^[A-Za-z0-9._-]+$' ) {
		throw 'Invalid distribution name.'
	}
	$start           = New-AgentsProcessStartInfo
	$start.Arguments = if ( $RegistrationId -ne [guid]::Empty ) {
		'--distribution-id ' + $RegistrationId.ToString('B') + ' -u root --cd / --exec /bin/bash -s'
	} else { '-d ' + $script:DistroName + ' -u root --cd / --exec /bin/bash -s' }
	$start.RedirectStandardOutput = $true
	$start.RedirectStandardError  = $true
	$start.StandardOutputEncoding = $start.StandardErrorEncoding = (New-Object Text.UTF8Encoding $false)
	$proc                         = Start-AgentsPipeProcess $start

	try {
		if ( $Addition ) {
			$lineTask = $proc.StandardOutput.ReadLineAsync()
		} elseif ( -not $ForwardDownloadProgress ) {
			$stdout = $proc.StandardOutput.ReadToEndAsync()
		}
		$stderr = $proc.StandardError.ReadToEndAsync()
		$bytes  = [Text.Encoding]::UTF8.GetBytes(($Bash -replace "`r`n", "`n") + "`n")
		$timer  = [Diagnostics.Stopwatch]::StartNew()
		$send   = $proc.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length)
		# A stalled boot may never open the guest end of the pipe.
		if ( -not $send.Wait( $TimeoutSeconds * 1000, $CancellationToken ) ) {
			$proc.Kill()
			throw 'The WSL operation timed out.'
		}
		$proc.StandardInput.Close()

		if ( $ForwardDownloadProgress ) {
			# Only forward the updater's numeric protocol into the Windows worker pipe.
			while ( $true ) {
				$remaining = [Math]::Max(0, $TimeoutSeconds * 1000 - [int]$timer.ElapsedMilliseconds)
				$next = $proc.StandardOutput.ReadLineAsync()

				if ( $remaining -eq 0 -or -not $next.Wait($remaining) ) {
					$proc.Kill()
					throw 'The WSL operation timed out.'
				}
				$line = $next.GetAwaiter().GetResult()

				if ( $null -eq $line ) { break }
				if ( $line -cmatch '\Adownload [0-9]{1,10} [0-9]{1,10}\z' ) {
					[Console]::WriteLine($line)
				}
			}
		}

		if ( $YieldOwner -or $Addition ) {
			# Only private staging can yield. Its helper decides whether publication
			# has already started and keeps ownership of cleanup in either case.
			$path = Get-AgentsConfigPath
			$stamp = -1L
			while ( $timer.Elapsed.TotalSeconds -lt $TimeoutSeconds ) {
				$finished = $proc.WaitForExit(350)
				if ( $Addition ) {
					$changed = $false
					while ( $lineTask -and ($finished -or $lineTask.IsCompleted) ) {
						$record = $lineTask.GetAwaiter().GetResult()
						if ( $null -eq $record ) { $lineTask = $null; break }
						if ( Update-AgentsAdditionProgress $Addition $record ) { $changed = $true }
						$lineTask = $proc.StandardOutput.ReadLineAsync()
					}
					if ( $changed ) {
						# Reporting must never abandon a running mount transaction.
						try {
							Set-AgentsMountState Pending $script:applyMessages[$Addition.Phase] $null $Addition.Phase -Addition $Addition
						} catch [IO.IOException] { }
					}
				}
				if ( $finished ) { break }
				if ( -not $YieldOwner ) { continue }
				$yield = $YieldToExplorer -and (Test-AgentsExplorerPriority)
				$nextStamp = [IO.File]::GetLastWriteTimeUtc($path).Ticks
				if ( $YieldPolicyHash -and $stamp -ne $nextStamp ) {
					$stamp = $nextStamp
					try {
						$yield = $yield -or (Get-AgentsPolicyHash (Import-PowerShellDataFile -LiteralPath $path)) -cne $YieldPolicyHash
					} catch {
						$yield = $true
					}
				}
				if ( $yield ) {
					try {
						Invoke-AgentsGuest yield-add @($YieldOwner) -RegistrationId $RegistrationId
					} catch {
						Write-AgentsLog PauseFailed
					}
					$YieldOwner = ''
				}
			}
		}

		# Windows PowerShell waits for its background runspaces at process
		# exit. Cancel only the watcher's own WSL client during tray shutdown.
		if ( $CancellationToken.CanBeCanceled ) {
			while ( $timer.Elapsed.TotalSeconds -lt $TimeoutSeconds -and -not $proc.WaitForExit( 100 ) ) {
				$CancellationToken.ThrowIfCancellationRequested()
			}
		}
		$remaining = [Math]::Max(0, $TimeoutSeconds * 1000 - [int]$timer.ElapsedMilliseconds)
		if ( -not $proc.WaitForExit($remaining) ) {
			$proc.Kill()
			throw 'The WSL operation timed out.'
		}
		$detail = $stderr.GetAwaiter().GetResult().Trim()
		if ( -not $ForwardDownloadProgress -and -not $Addition ) { $output = $stdout.GetAwaiter().GetResult() }

		if ( $proc.ExitCode -ne 0 ) {
			$lines   = @($detail -split '\r?\n' | Select-Object -Last 3)
			$failure = [InvalidOperationException]::new(("WSL operation failed ({0}). {1}" -f $proc.ExitCode, ($lines -join ' ')))
			$failure.Data['WslExitCode'] = $proc.ExitCode
			throw $failure
		}
		if ( $PassThru ) { return $output.Trim() }
	} catch [OperationCanceledException] {
		if ( $CancellationToken.IsCancellationRequested ) {
			try { $proc.Kill() } catch [InvalidOperationException] { }
		}
		throw
	} finally {
		$proc.Dispose()
	}
}

function ConvertTo-AgentsShellWord {
	param([string] $Text)
	return "'" + $Text.Replace("'", "'`"'`"'") + "'"
}

function Invoke-AgentsGuest {
	param([string] $Action, [string[]] $Values = @(), [guid] $RegistrationId = [guid]::Empty, [switch] $YieldToExplorer, [string] $YieldPolicyHash,
		[ValidateRange(1, 14400)][int] $TimeoutSeconds, [switch] $PassThru, $Addition,
		[Threading.CancellationToken] $CancellationToken = [Threading.CancellationToken]::None)

	$helper = switch ( $Action ) {
		'display-mode'   { 'guest\gui-mode.py' }
		'git-policy'     { 'guest\git-policy.py' }
		'agent-rules'    { 'guest\git-policy.py' }
		'effective'      { 'guest\check-folders.py' }
		'repair-profile' { 'guest\repair-agent-profile.py' }
		'repair-exclusions' { 'guest\repair-exclusions.py' }
		'codex-thread-policy' { 'guest\codex-thread-policy.py' }
		'live-add'       { 'guest\live-folders.py' }
		'live-remove'    { 'guest\live-folders.py' }
		'live-access'    { 'guest\live-folders.py' }
		'rollback-live'  { 'guest\live-folders.py' }
	}

	if ( $helper ) {
		$Values += [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path (Split-Path -Parent $PSScriptRoot) $helper)))
	}
	$argsText = (@($Action) + $Values | ForEach-Object { ConvertTo-AgentsShellWord $_ }) -join ' '
	$program  = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\provision-guest.sh'))
	# A full protected-name scan on a large Windows volume can take over 30 minutes.
	$timeout = if ( $Action -in @('effective', 'probe', 'live-add', 'live-access') ) { 14400 } else { 1800 }
	$options = @{}
	if ( $Action -eq 'watch' ) { $options.CancellationToken = $CancellationToken }
	if ( $PassThru ) { $options.PassThru = $true }
	if ( $Action -eq 'live-add' -and $Addition ) { $options.Addition = $Addition }
	if ( $Action -eq 'live-add' -and ($YieldToExplorer -or $YieldPolicyHash) ) {
		$options.YieldOwner = $Values[0]
		$options.YieldToExplorer = $YieldToExplorer
		$options.YieldPolicyHash = $YieldPolicyHash
	}
	if ( $Action -eq 'yield-add' ) { $timeout = 8 }
	if ( $Action -eq 'display-mode' ) { $timeout = 45 }
	if ( $PSBoundParameters.ContainsKey('TimeoutSeconds') ) { $timeout = $TimeoutSeconds }
	Invoke-WslRoot ("set -- " + $argsText + "; " + $program) -TimeoutSeconds $timeout -RegistrationId $RegistrationId @options
}

function Repair-AgentsExclusions ( $Owner ) {

	$guest = Join-Path (Split-Path -Parent $PSScriptRoot) 'guest'
	$programs = foreach ( $name in 'watch-exclusions.py', 'hide-secrets.sh' ) {
		$text = [IO.File]::ReadAllText( (Join-Path $guest $name) ).Replace( [string] [char]13, '' )
		[Convert]::ToBase64String( [Text.Encoding]::UTF8.GetBytes( $text ) )
	}

	try {
		Invoke-AgentsGuest repair-exclusions (@($Owner.Token) + $programs) -RegistrationId ([guid]$Owner.Id) -TimeoutSeconds 45
	} catch {
		switch ( $_.Exception.Data['WslExitCode'] ) {
			75 { Write-Output 'Folder checks are busy. Run Setup.cmd -Repair again after they finish.' }
			76 { Write-Output 'The current scanner needs full setup to upgrade. Setup.cmd restarts agents and closes its sessions.' }
			default { throw }
		}
	}
}

function Get-AgentsCodexPolicyPath {
	return Join-Path ([IO.Path]::GetDirectoryName( (Get-AgentsConfigPath) )) 'codex-chat-policy.json'
}

# This snapshot is for display only. Linux owns the setting. Opening the
# dialog must not wake a stopped distro or trust another installation.
function Get-AgentsCodexPolicyState ( $Config ) {

	try {
		$path = Get-AgentsCodexPolicyPath
		if ( -not [IO.File]::Exists( $path ) ) { return }
		$record = [IO.File]::ReadAllText( $path ) | ConvertFrom-Json -ErrorAction Stop
		if ( $record.State -cin 'managed', 'allowed', 'preserved' -and
			[guid]$record.Owner -eq [guid](Get-AgentsOwner $Config).Id ) { return $record }
	} catch {
		# Setup or repair can recheck an incomplete observation.
	}
}

function Install-AgentsCodexThreadPolicy {
	param( $Owner, [ValidateSet('allow', 'block')] [string] $Change )

	$path = Get-AgentsCodexPolicyPath
	[IO.File]::Delete( $path )
	if ( $Change ) {
		$result = Invoke-AgentsGuest codex-thread-policy @($Owner.Token, $Change) -RegistrationId ([guid]$Owner.Id) -PassThru
	} else {
		$result = Invoke-AgentsGuest codex-thread-policy @($Owner.Token) -RegistrationId ([guid]$Owner.Id) -PassThru
	}

	if ( $result -cnotin 'managed', 'allowed', 'preserved' ) {
		throw 'Could not verify the Codex desktop chat guard in agents.'
	}
	$record = @{ Owner = [guid]$Owner.Id; State = $result }
	Write-AgentsAtomicText $path (ConvertTo-Json $record -Compress)

	if ( $Change ) {
		if ( $result -ceq 'preserved' ) { throw 'Codex has a separate administrator policy. It was left unchanged.' }
		if ( ($result -ceq 'allowed') -ne ($Change -ceq 'allow') ) { throw 'Codex did not confirm the requested chat setting.' }
		return
	}

	if ( $result -ceq 'preserved' ) {
		Write-AgentsLog CodexPolicyConflict
	} else {
		Write-AgentsLog CodexPolicy
	}
}

function Set-AgentsCodexChatAccess ( [guid] $Registration, [bool] $Allow ) {

	$worker = Enter-AgentsWorker
	try {
		$config = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
		$owner  = Get-AgentsOwner $config
		if ( [guid]$owner.Id -ne $Registration ) { throw 'The workspace changed. Reopen Restrictions and try again.' }
		$change = if ( $Allow ) { 'allow' } else { 'block' }
		Install-AgentsCodexThreadPolicy $owner -Change $change
	} finally {
		$worker.ReleaseMutex()
		$worker.Dispose()
	}
}

function Write-AgentsGuestFileCommand {
	param([string] $Path, [string] $Text, [string] $Mode = '0644')

	$bytes   = [Text.Encoding]::UTF8.GetBytes(($Text -replace "`r`n", "`n"))
	$content = [Convert]::ToBase64String($bytes)
	$dest    = ConvertTo-AgentsShellWord $Path

	return "stage=`$(mktemp); printf '%s' '$content' | base64 -d >`"`$stage`"; install -m $Mode -- `"`$stage`" $dest; rm -f -- `"`$stage`""
}

function Get-AgentsRegistration {

	$root = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'

	if ( -not (Test-Path -LiteralPath $root) ) { return }

	foreach ( $key in Get-ChildItem -LiteralPath $root -ErrorAction Stop ) {
		$info = Get-ItemProperty -LiteralPath $key.PSPath

		if ( $info.DistributionName -eq $script:DistroName ) {
			$path = [Environment]::ExpandEnvironmentVariables([string]$info.BasePath)

			if ( $path.StartsWith('\\?\') ) {
				$path = $path.Substring(4)
			}

			return [pscustomobject]@{ Id = $key.PSChildName; BasePath = [IO.Path]::GetFullPath($path).TrimEnd('\'); Version = [int]$info.Version }
		}
	}
}

function Get-AgentsOwnerPath { Join-Path ([IO.Path]::GetDirectoryName((Get-AgentsConfigPath))) 'distro-owner.json' }

function Get-AgentsOwner {
	param($Config)

	$reg = Get-AgentsRegistration

	if ( -not $reg -or $reg.Version -ne 2 -or $reg.BasePath -ne (Get-FullPathSafe $Config.VhdxDirectory) ) {
		throw 'The distro registration or its storage location differs from the requested WSL 2 installation.'
	}
	$path = Get-AgentsOwnerPath

	if ( -not [IO.File]::Exists($path) ) {
		throw 'An existing distribution needs explicit adoption using Setup.ps1 -AdoptExisting.'
	}
	$owner = [IO.File]::ReadAllText($path) | ConvertFrom-Json

	if ( $owner.Id -ne $reg.Id -or $owner.BasePath -ne $reg.BasePath -or $owner.Token -cnotmatch '^[0-9a-f]{32}$' ) {
		throw 'The existing distro belongs to a different registration. Its files were left in place.'
	}

	return $owner
}

function Test-AgentsLaunchPolicy {
	param($Config)
	try {
		$state = Get-AgentsMountState

		if ( $state.Status -ne 'Verified' -or $state.PolicyHash -ne (Get-AgentsPolicyHash $Config) ) {
			return $false
		}

		$owner = Get-AgentsOwner $Config

		return $state.OwnerId -eq $owner.Id
	} catch {
		return $false
	}
}

function Set-AgentsOwner {
	param($Registration, [ValidateSet('adopt', 'claim')][string] $Action)

	$path = Get-AgentsOwnerPath

	if ( [IO.File]::Exists($path) ) {
		throw 'An ownership record already exists. Review the current installation.'
	}
	$token  = [guid]::NewGuid().ToString('N')
	$record = [ordered]@{ Id = $Registration.Id; BasePath = $Registration.BasePath; Token = $token; PendingAction = $Action }
	# Record intent first. Recovery only accepts the same registry ID, path and guest token.
	Write-AgentsAtomicText $path ($record | ConvertTo-Json)

	try {
		Invoke-AgentsGuest $Action @($token)
	} catch {
		$reason = $_.Exception.Message

		try {
			Invoke-AgentsGuest 'ownership' @($token)
		} catch {
			if ( $Action -eq 'adopt' ) {
				[IO.File]::Delete($path)
			}
			throw "Could not confirm distribution ownership. $reason"
		}
	}

	if ( $Action -eq 'claim' ) {
		Stop-AgentsDistro
	}
	$record.Remove('PendingAction')
	Write-AgentsAtomicText $path ($record | ConvertTo-Json)
}

function Register-ExistingAgentsDistro {
	param($Config)

	$guard = Enter-AgentsWorker

	try {
		$reg = Get-AgentsRegistration

		if ( -not $reg -or $reg.Version -ne 2 -or $reg.BasePath -ne (Get-FullPathSafe $Config.VhdxDirectory) ) {
			throw 'Adoption requires the original registered distribution and its exact configured storage directory.'
		}

		if ( [IO.File]::Exists((Get-AgentsOwnerPath)) ) {
			$owner = Get-AgentsOwner $Config
			Invoke-AgentsGuest 'ownership' @($owner.Token)

			return
		}

		Set-AgentsOwner $reg 'adopt'
	} finally {
		$guard.ReleaseMutex()
		$guard.Dispose()
	}
}

function Get-AgentsWorkerMutexName {

	$who = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value

	return 'Local\AgentsWSL-Apply-' + $who
}

function Test-AgentsWorkerActive {

	$mutex = $null

	if ( -not [Threading.Mutex]::TryOpenExisting((Get-AgentsWorkerMutexName), [ref]$mutex) ) {
		return $false
	}

	$mutex.Dispose()

	return $true
}

function Enter-AgentsWorker {
	param([switch] $IfAvailable, [ValidateRange(0, 180000)][int] $TimeoutMilliseconds = 0)

	$guard = New-Object Threading.Mutex($false, (Get-AgentsWorkerMutexName))

	try {
		$locked = $guard.WaitOne($TimeoutMilliseconds)
	} catch [Threading.AbandonedMutexException] {
		$locked = $true
	}

	if ( -not $locked ) {
		$guard.Dispose()
		if ( $IfAvailable ) { return }
		throw 'A sandbox update is already running.'
	}

	return $guard
}

function Initialize-AgentsDistro {
	param($Config)

	$reg = Get-AgentsRegistration

	if ( -not $reg ) {
		if ( [IO.File]::Exists((Get-AgentsOwnerPath)) ) {
			throw 'The previously registered sandbox is missing. Review its ownership record before reinstalling.'
		}
		$vhd = Get-FullPathSafe $Config.VhdxDirectory

		if ( $vhd.Length -le 3 -or [IO.File]::Exists($vhd) ) {
			throw 'Choose an empty local folder for WSL storage.'
		}

		if ( [IO.Directory]::Exists($vhd) -and @(Get-ChildItem -LiteralPath $vhd -Force | Select-Object -First 1).Count ) {
			throw 'The distribution storage directory is occupied.'
		}
		$rootfs = Get-VerifiedAgentsRootfs -LogDir $script:LogDir
		[void][IO.Directory]::CreateDirectory($vhd)
		Invoke-AgentsDistributionImport $vhd $rootfs | Out-Null
		$reg = Get-AgentsRegistration

		if ( -not $reg -or $reg.Version -ne 2 -or $reg.BasePath -ne $vhd ) {
			throw 'The imported registration did not match the requested destination.'
		}
		Set-AgentsOwner $reg 'claim'
	}
	$owner = Get-AgentsOwner $Config

	if ( $owner.PSObject.Properties['PendingAction'] -and $owner.PendingAction -in @('claim', 'adopt') ) {
		try {
			Invoke-AgentsGuest 'ownership' @($owner.Token)
		} catch {
			Invoke-AgentsGuest $owner.PendingAction @($owner.Token)
		}

		if ( $owner.PendingAction -eq 'claim' ) {
			Stop-AgentsDistro
		}
		$owner.PSObject.Properties.Remove('PendingAction')
		Write-AgentsAtomicText (Get-AgentsOwnerPath) ($owner | ConvertTo-Json)
	} else {
		Invoke-AgentsGuest 'ownership' @($owner.Token)
	}

	return $owner
}

function Invoke-AgentsDistributionImport {
	param([string] $Directory, [string] $Rootfs)

	$arguments = '--import {0} "{1}" "{2}" --version 2' -f $script:DistroName, $Directory.TrimEnd( '\' ), $Rootfs
	[void]( Invoke-AgentsWslText $arguments 'WSL import failed. Existing files were preserved.' )
}

function Stop-AgentsDistro {

	[void]( Invoke-AgentsWslText "--terminate $script:DistroName" 'WSL could not stop the managed distro.' )
}

function Get-AgentsDefaultUser {

	# The Windows working directory may still be a private staging mount during boot.
	Invoke-AgentsWslText "-d $script:DistroName --cd / --exec /usr/bin/id -un" 'WSL could not verify its default account.'
}

function Get-AgentsGuestPolicyArguments {
	param($Config, [switch] $LegacyFstab)

	$roots = @([string]$Config.InboxMount) + @($Config.Folders | ForEach-Object { $_.Mount })

	return @{
		Fstab = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((New-FstabText $Config -LegacyFstab:$LegacyFstab)))
		Globs = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((@($Config.HiddenGlobs) -join [char]10)))
		Roots = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($roots -join [char]10)))
	}
}

function Confirm-AgentsEffectivePolicy {
	param($Owner, $Config, [switch]$ReportProgress, [switch]$AllowLegacy)

	$bridge = if ( $Config['HiddenGlobs'] ) { Start-AgentsIndexBridge $Owner.Id -Starting }
	try {
		Confirm-AgentsGuestMounts @PSBoundParameters
	} finally {
		Stop-AgentsIndexBridge $bridge
	}
}

function Confirm-AgentsGuestMounts {
	param($Owner, $Config, [switch]$ReportProgress, [switch]$AllowLegacy)

	# This first guest response confirms the distro has booted. The permission
	# check below may then wait for the boot service to finish its work.
	if ( (Get-AgentsDefaultUser) -cne 'agent' ) {
		throw 'WSL did not select the unprivileged agent account.'
	}

	if ( $ReportProgress ) {
		if ( $Config['HiddenGlobs'] ) {
			Set-AgentsMountPhase Exclusions
		} else {
			Set-AgentsMountPhase Checking
		}
	}
	$policy = Get-AgentsGuestPolicyArguments $Config
	try {
		Invoke-AgentsGuest effective @($Owner.Token, $policy.Fstab, $policy.Globs, $policy.Roots) -RegistrationId ([guid]$Owner.Id)
	} catch {
		if ( $_.Exception.Data['WslExitCode'] -ne 76 ) { throw }

		if ( -not $AllowLegacy ) {
			$failure = [InvalidOperationException]::new('Run Setup.cmd once to update the guest folder helpers. Setup restarts the agents distro.')
			$failure.Data['WslExitCode'] = 76
			throw $failure
		}

		# A transaction begun by an earlier release may restore its strict boot policy.
		$legacy = Get-AgentsGuestPolicyArguments $Config -LegacyFstab
		Invoke-AgentsGuest effective @($Owner.Token, $legacy.Fstab, $legacy.Globs, $legacy.Roots) -RegistrationId ([guid]$Owner.Id)
	}
}

function ConvertTo-FstabPath {
	param([string] $Path)
	(Get-FullPathSafe $Path).Replace('\', '\134').Replace(' ', '\040')
}

function New-FstabText {
	param($Config, [switch] $LegacyFstab)

	$entries = @((Get-AgentsInboxEntry $Config)) + @($Config.Folders)
	# Stage and verify each mount before publishing it. WSL must not mount it first.
	$bootOption = if ( $LegacyFstab ) { '' } else { ',noauto' }
	$lines   = foreach ( $row in $entries ) {
		$mode = if ( $row.Access -eq 'read-only' ) { 'ro' } else { 'rw' }
		$source = ConvertTo-FstabPath (Get-AgentsMountSource $row)
		'{0} {1} drvfs {2},nosuid,nodev,noatime,metadata,uid=@UID@,gid=@GID@,umask=022,fmask=011,case=off{3} 0 0' -f $source, $row.Mount, $mode, $bootOption
	}

	return "# Generated by AgentsWSL. Do not edit by hand.`n" + ($lines -join "`n") + "`n"
}

function Set-AgentsGuestPolicy {
	param($Config, $Owner)

	$roots = @([string]$Config.InboxMount) + @($Config.Folders | ForEach-Object { $_.Mount })
	$globs = @($Config.HiddenGlobs) -join "`n"

	if ( $globs ) {
		$globs += "`n"
	}
	$commands = @(
		'set -euo pipefail'
		(Write-AgentsGuestFileCommand '/etc/fstab' (New-FstabText $Config))
		(Write-AgentsGuestFileCommand '/etc/agentswsl-hidden-globs' $globs)
		(Write-AgentsGuestFileCommand '/etc/agentswsl-hide-roots' (($roots -join "`n") + "`n"))
		(Write-AgentsGuestFileCommand '/usr/local/sbin/agentswsl-check-folders' ([IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\check-folders.py'))) '0755')
		(Write-AgentsGuestFileCommand '/usr/local/sbin/agentswsl-hide-secrets' ([IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\hide-secrets.sh'))) '0755')
		(Write-AgentsGuestFileCommand '/usr/local/sbin/agentswsl-watch-exclusions' ([IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\watch-exclusions.py'))) '0700')
		(Write-AgentsGuestFileCommand '/usr/local/sbin/agentswsl-live-folders' ([IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\live-folders.py'))) '0755')
	)
	Invoke-WslRoot ($commands -join "`n") -RegistrationId ([guid]$Owner.Id)
	$gui = (-not (Test-AgentsHeadless $Config)).ToString().ToLowerInvariant()
	Invoke-AgentsGuest configure @($Owner.Token, $gui) -RegistrationId ([guid]$Owner.Id)
	Set-AgentsMountPhase Restarting
	Stop-AgentsDistro
	Set-AgentsMountPhase Booting
	Confirm-AgentsEffectivePolicy $Owner $Config -ReportProgress
}

function Test-AgentsOnlyAddedFolders {
	param($Previous, $Config)

	if ( @($Config.Folders).Count -le @($Previous.Folders).Count ) { return $false }

	$oldMounts        = @($Previous.Folders | ForEach-Object { $_.Mount })
	$existing         = $Config.Clone()
	$existing.Folders = @($Config.Folders | Where-Object { $oldMounts -ccontains $_.Mount })

	return (Get-AgentsPolicyHash $existing) -ceq (Get-AgentsPolicyHash $Previous)
}

function Test-AgentsOnlyChangedAccess ($Previous, $Config) {

	$before = @($Previous.Folders)
	$after  = @($Config.Folders)

	if ( $before.Count -ne $after.Count ) { return $false }

	$changed = $false

	for ( $i = 0; $i -lt $before.Count; $i++ ) {
		if ( $before[$i].Windows -cne $after[$i].Windows -or $before[$i].Mount -cne $after[$i].Mount ) { return $false }
		if ( (Get-ToolField $before[$i] 'VolumeRoot') -cne (Get-ToolField $after[$i] 'VolumeRoot') ) { return $false }

		if ( $before[$i].Access -cne $after[$i].Access ) { $changed = $true }
	}

	if ( -not $changed ) { return $false }

	$unchanged         = $Config.Clone()
	$unchanged.Folders = $before

	return (Get-AgentsPolicyHash $unchanged) -ceq (Get-AgentsPolicyHash $Previous)
}

function Get-AgentsVerifiedLaunchConfig ($Requested) {

	if ( Test-AgentsLaunchPolicy $Requested ) { return $Requested }
	$directory = [IO.Path]::GetDirectoryName((Get-AgentsConfigPath))
	$last = Join-Path $directory 'last-verified.psd1'
	$queue = Join-Path $directory 'queued-folder-policy.sha256'

	if ( -not [IO.File]::Exists($last) -or -not (Test-AgentsQueuedPolicy $queue (Get-AgentsPolicyHash $Requested)) ) { return }
	$previous = Import-PowerShellDataFile -LiteralPath $last

	if ( (Test-AgentsOnlyAddedFolders $previous $Requested) -and (Test-AgentsLaunchPolicy $previous) -and
		(Get-AgentsOwner $previous).Id -eq (Get-AgentsOwner $Requested).Id ) {
		$effective = $Requested.Clone()
		$effective.Folders = $previous.Folders
		return $effective
	}
}

# An active add stages its new mounts outside the agent's reach. The worker
# rechecked the prior policy before opening this transaction. Never use a
# saved snapshot alone as permission to launch during a pending change.
function Get-AgentsAddingLaunchConfig ($Requested) {

	try {
		$state = Get-AgentsMountState
		if ( $state.Status -cne 'Pending' -or $state.Phase -cnotin 'Adding', 'NewExclusions' -or
			-not (Test-AgentsWorkerActive) -or $state.PolicyHash -cne (Get-AgentsPolicyHash $Requested) ) {
			return
		}

		$process = [Diagnostics.Process]::GetProcessById($state.WorkerPid)
		try {
			$started = [DateTimeOffset]$state.WorkerStartedUtc
			if ( $process.StartTime.ToUniversalTime().Ticks -ne $started.UtcTicks -or $process.HasExited ) { return }
		} finally {
			$process.Dispose()
		}

		$directory = [IO.Path]::GetDirectoryName((Get-AgentsConfigPath))
		$last = Join-Path $directory 'last-verified.psd1'
		$transaction = Join-Path $directory 'mount-transaction.json'
		$previous = Import-PowerShellDataFile -LiteralPath $last -ErrorAction Stop
		if ( $state.PriorHash -cne (Get-AgentsConfigRevision $last) -or
			-not (Test-AgentsOnlyAddedFolders $previous $Requested) ) { return }

		$owner = Get-AgentsOwner $Requested
		$priorOwner = Get-AgentsOwner $previous
		if ( $owner.Id -ne $state.OwnerId -or $owner.Id -ne $priorOwner.Id -or
			$owner.Token -cne $priorOwner.Token -or (Get-ToolField $owner 'PendingAction') ) { return }

		$journal = [IO.File]::ReadAllText($transaction) | ConvertFrom-Json -ErrorAction Stop
		if ( $journal.Phase -cne 'Adding' -or $journal.Owner -ne $owner.Id -or
			$journal.PriorHash -cne $state.PriorHash ) { return }

		$effective = $Requested.Clone()
		$effective.Folders = $previous.Folders
		return $effective
	} catch {
		# A missing or replaced worker, receipt or transaction needs the normal check.
		return
	}
}

function Get-AgentsAddingWorkspace ($Requested, $Effective, [string] $App) {

	$workspace = Get-AgentsRemoteWorkspace $Requested $App
	foreach ( $folder in $Requested.Folders ) {
		if ( $workspace -ceq $folder.Mount -or $workspace.StartsWith($folder.Mount + '/', [StringComparison]::Ordinal) ) {
			if ( $folder.Mount -cnotin @($Effective.Folders | ForEach-Object Mount) ) {
				return Get-AgentsRemoteWorkspace @{} $App
			}
			break
		}
	}
	return $workspace
}

function Get-AgentsNextFolderPolicy ($Previous, $Requested, [string[]] $Order) {

	$next         = $Requested.Clone()
	$next.Folders = $Previous.Folders

	# Changes to exclusions, inbox or other mount policy need one complete check.
	if ( (Get-AgentsPolicyHash $next) -cne (Get-AgentsPolicyHash $Previous) ) { return $Requested }

	$old        = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
	$changed    = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
	$downgrades = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)

	foreach ( $row in $Previous.Folders ) { $old.Add( $row.Mount, $row ) }
	$removed  = [Collections.Generic.HashSet[string]]::new( $old.Keys, [StringComparer]::Ordinal )
	$retained = @($Requested.Folders | Where-Object { $old.ContainsKey( $_.Mount ) })

	foreach ( $row in $Requested.Folders ) {
		if ( $old.ContainsKey( $row.Mount ) ) {
			[void]$removed.Remove( $row.Mount )
			$prior = $old[$row.Mount]

			if ( $row.Windows -cne $prior.Windows ) { return $Requested }
			if ( (Get-ToolField $row 'VolumeRoot') -cne (Get-ToolField $prior 'VolumeRoot') ) { return $Requested }

			if ( $row.Access -ceq $prior.Access ) { continue }

			if ( $row.Access -ceq 'read-only' ) { [void]$downgrades.Add( $row.Mount ) }
		}
		[void]$changed.Add($row.Mount)
	}
	$latest = $Order | Where-Object { $changed.Contains($_) } | Select-Object -First 1

	if ( $removed.Count ) {
		# Removing and changing a mount have distinct live transactions. Start
		# with the most recent revocation and keep grants at their effective modes.
		$first = $Order | Where-Object { $removed.Contains( $_ ) -or $downgrades.Contains( $_ ) } | Select-Object -First 1

		if ( $first -and $downgrades.Contains( $first ) ) {
			$next.Folders = @(foreach ( $row in $Previous.Folders ) {
				if ( $downgrades.Contains( $row.Mount ) ) {
					$readOnly        = $row.Clone()
					$readOnly.Access = 'read-only'
					$readOnly
				} else { $row }
			})
		} else {
			$next.Folders = @($retained | ForEach-Object { $old[$_.Mount] })
		}
	} elseif ( -not $Order ) {
		return $Requested
	} elseif ( $downgrades.Count -or ($latest -and $old.ContainsKey($latest)) ) {
		$next.Folders = $retained
	} elseif ( $latest ) {
		$next.Folders = @(foreach ( $row in $Requested.Folders ) {
			if ( $old.ContainsKey($row.Mount) ) { $old[$row.Mount] }
			elseif ( $row.Mount -ceq $latest ) { $row }
		})
	} else {
		return $Requested
	}
	# A provider setting can depend on a particular requested share.
	if ( (Test-SandboxConfig $next -AllowOfflineSavedFolders).Errors.Count ) { return $Requested }
	return $next
}

function Assert-AgentsFolderRequest ($Path, $ExpectedPolicyHash, $CurrentHash) {

	if ( -not $ExpectedPolicyHash ) { return }
	if ( -not $CurrentHash ) { $CurrentHash = Get-AgentsPolicyHash (Import-PowerShellDataFile -LiteralPath $Path) }
	if ( $CurrentHash -cne $ExpectedPolicyHash ) {
		$failure = [InvalidOperationException]::new('Folder settings changed before verification began. Using the latest requested access.')
		$failure.Data['WslExitCode'] = 78
		throw $failure
	}
}

function Update-AgentsLiveFolders {
	param($Owner, $Previous, $Config, [ValidateSet('Adding', 'Removing', 'ChangingAccess')][string] $Phase, [switch] $YieldToExplorer, [string] $YieldPolicyHash, $Addition)

	$old      = Get-AgentsGuestPolicyArguments $Previous
	$new      = Get-AgentsGuestPolicyArguments $Config
	$guest    = Join-Path (Split-Path -Parent $PSScriptRoot) 'guest'
	$programs = foreach ( $name in 'hide-secrets.sh', 'check-folders.py' ) {
		$text = [IO.File]::ReadAllText((Join-Path $guest $name)).Replace("`r`n", "`n")
		[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text))
	}

	switch ( $Phase ) {
		'Adding' {
			$action = 'live-add'
			foreach ( $row in $Addition.Progress ) { $row.Phase = 'Queued' }
			Set-AgentsMountPhase $Addition.Phase -Addition $Addition
		}
		'Removing' {
			$action = 'live-remove'
			Set-AgentsMountPhase $Phase
		}
		'ChangingAccess' {
			$action = 'live-access'
			Set-AgentsMountPhase $Phase
		}
	}
	$values = @($Owner.Token, $old.Fstab, $new.Fstab, $old.Roots, $new.Roots, $new.Globs) + $programs
	$bridge = if ( $Config['HiddenGlobs'] -and $Phase -ne 'Removing' ) {
		Start-AgentsIndexBridge $Owner.Id -Starting
	}
	try {
		Invoke-AgentsGuest $action $values -RegistrationId ([guid]$Owner.Id) -YieldToExplorer:$YieldToExplorer -YieldPolicyHash $YieldPolicyHash -Addition $Addition
	} finally {
		Stop-AgentsIndexBridge $bridge
	}
}

function Invoke-AgentsChecks {
	param($Config, $Owner)

	$id       = [guid]::NewGuid().ToString('N')
	$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
	$probe    = Join-Path $tempRoot ('agentswsl-probe-' + $id)

	if ( [IO.Directory]::Exists($probe) -or [IO.File]::Exists($probe) ) {
		throw 'Probe directory collision.'
	}
	$dirs         = @('approved-read', 'approved-write', 'unapproved')
	$inboxName    = 'agentswsl-probe-' + $id + '.txt'
	$inbox        = Get-AgentsInboxEntry $Config
	$inboxFile    = [IO.Path]::Combine((Get-AgentsMountSource $inbox), $inboxName)
	$inboxCreated = $false
	$guestInboxProbe = ''

	try {
		foreach ( $name in $dirs ) {
			[void][IO.Directory]::CreateDirectory((Join-Path $probe $name))
		}
		[IO.File]::WriteAllText((Join-Path $probe 'approved-read\allowed.txt'), $id + [char]10)
		[IO.File]::WriteAllText((Join-Path $probe 'unapproved\hidden.txt'), $id)
		[IO.File]::WriteAllText((Join-Path $probe 'approved-read\.agentswsl-probe-secret'), $id)
		[IO.File]::Copy((Join-Path ([Environment]::SystemDirectory) 'hostname.exe'), (Join-Path $probe 'approved-read\hostname.exe'), $false)
		if ( (Test-AgentsVolumeMatch $inbox) -and -not (Test-AgentsDriveOffline $Config.InboxWindows) ) {
			$stream       = [IO.File]::Open($inboxFile, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
			$inboxCreated = $true

			try {
				$bytes = [Text.Encoding]::ASCII.GetBytes($id)
				$stream.Write($bytes, 0, $bytes.Length)
			} finally {
				$stream.Dispose()
			}
			$guestInboxProbe = $Config.InboxMount + '/' + $inboxName
		}
		$drivePath = '/mnt/' + $probe.Substring(0, 1).ToLowerInvariant() + $probe.Substring(2).Replace('\', '/')
		Invoke-AgentsGuest probe @($Owner.Token, $probe, $id, $drivePath, $guestInboxProbe)

		if ( [IO.File]::ReadAllText((Join-Path $probe 'approved-write\result.txt')) -ne $id -or
			[IO.File]::Exists((Join-Path $probe 'approved-read\denied.txt')) -or
			[IO.File]::ReadAllText((Join-Path $probe 'approved-read\.agentswsl-probe-secret')) -ne $id -or
			($inboxCreated -and [IO.File]::ReadAllText($inboxFile) -ne $id) ) {
			throw 'Effective folder permissions did not match the probe.'
		}
	} finally {
		if ( $inboxCreated ) {
			[IO.File]::Delete($inboxFile)
		}

		foreach ( $name in @('approved-read\allowed.txt', 'approved-read\denied.txt', 'approved-read\.agentswsl-probe-secret', 'approved-read\hostname.exe', 'approved-write\result.txt', 'unapproved\hidden.txt') ) {
			if ( [IO.File]::Exists((Join-Path $probe $name)) ) {
				[IO.File]::Delete((Join-Path $probe $name))
			}
		}

		foreach ( $name in $dirs ) {
			$dir = Join-Path $probe $name

			if ( [IO.Directory]::Exists($dir) ) {
				[IO.Directory]::Delete($dir)
			}
		}

		if ( [IO.Directory]::Exists($probe) ) {
			[IO.Directory]::Delete($probe)
		}
	}
}

function Set-AgentsHeadlessSetting ( [bool] $Headless ) {

	# Share the provisioning lock so a folder rollback cannot overwrite wsl.conf.
	$worker = Enter-AgentsWorker
	try {
		$path = Get-AgentsConfigPath
		$lock = Enter-AgentsSettingsLock $path
		try {
			$revision = Get-AgentsConfigRevision $path
			$config   = Import-PowerShellDataFile -LiteralPath $path
			$owner    = Get-AgentsOwner $config
			$newGui   = (-not $Headless).ToString().ToLowerInvariant()
			$hasSetting = $config.Contains('Headless')
			$previous = $config['Headless']
			$config['Headless'] = $Headless
			$saved = Save-SandboxConfig $config $path -ExpectedHash $revision -PassThru
			try {
				Invoke-AgentsGuest display-mode @($owner.Token, $newGui) -RegistrationId ([guid]$owner.Id)
			} catch {
				if ( $hasSetting ) {
					$config['Headless'] = $previous
				} else {
					$config.Remove('Headless')
				}
				Save-SandboxConfig $config $path -ExpectedHash $saved
				throw
			}
		} finally {
			$lock.ReleaseMutex()
			$lock.Dispose()
		}
	} finally {
		$worker.ReleaseMutex()
		$worker.Dispose()
	}
}

function Install-ClipboardHelper ( $Config, $Owner ) {

	$clip = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\clipboard.sh'))
	$unit = @'
[Unit]
Description=AgentSubSystem clipboard image conversion
After=local-fs.target
ConditionPathIsSocket=/mnt/wslg/runtime-dir/wayland-0
[Service]
User=agent
ExecStart=/usr/local/bin/agentswsl-clipboard
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
UMask=0077
MemoryMax=256M
[Install]
WantedBy=multi-user.target
'@
	$commands = @('set -euo pipefail',
		(Write-AgentsGuestFileCommand '/usr/local/bin/agentswsl-clipboard' $clip '0755'),
		(Write-AgentsGuestFileCommand '/etc/systemd/system/agentswsl-clipboard.service' $unit),
		'systemctl daemon-reload')
	Invoke-WslRoot ($commands -join [char]10) -RegistrationId ([guid]$Owner.Id)
	$gui = (-not (Test-AgentsHeadless $Config)).ToString().ToLowerInvariant()
	Invoke-AgentsGuest display-mode @($Owner.Token, $gui) -RegistrationId ([guid]$Owner.Id)
}

function Write-AgentIdentity {
	param($Config)

	foreach ( $field in @('GitName', 'GitEmail') ) {
		if ( [string]$Config[$field] -match '[\x00-\x1f]' ) {
			throw 'The repository identity contains an unsupported control character.'
		}
	}
	$gitSettings = @('[credential]', '    helper =', '[safe]', '    directory =')

	foreach ( $folder in @($Config.Folders) ) {
		$gitSettings += ('    directory = ' + $folder.Mount)
	}
	$gitSettings += '[user]'

	foreach ( $field in @('name', 'email') ) {
		$key   = 'Git' + $field
		$value = ([string]$Config[$key]).Replace('\', '\\').Replace('"', '\"')
		$gitSettings += ('    ' + $field + ' = "' + $value + '"')
	}
	$tools = @(
		'set -euo pipefail'
		'install -d -o root -g root -m 0755 /usr/local/lib/agentswsl'
		(Write-AgentsGuestFileCommand '/usr/local/lib/agentswsl/provider-settings.py' ([IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\provider-settings.py'))))
		(Write-AgentsGuestFileCommand '/etc/agentswsl-gitconfig' (($gitSettings -join [char]10) + [char]10))
		'touch /etc/gitconfig'
		'if ! grep -Fxq "    path = /etc/agentswsl-gitconfig" /etc/gitconfig; then printf ''\n[include]\n    path = /etc/agentswsl-gitconfig\n'' >>/etc/gitconfig; fi'
		('runuser -u agent -- python3 /usr/local/lib/agentswsl/provider-settings.py ' + (ConvertTo-AgentsShellWord ([string]$Config.PlaywrightConfig)))
	)
	Invoke-WslRoot ($tools -join [char]10)
	$description = @(
		'For temporary downloads, builds and previews, use a private directory from `mktemp -d /tmp/agent.XXXXXXXX`. Keep requested deliverables in the agreed location.'
		'The Windows inbox is read-only. Files appear under the year and zero-padded day of year.'
		('Inbox: ' + $Config.InboxMount)
		('When asked for a recently deposited file, look for the newest item across the last {0} daily folders, starting with today. The preceding day on January 1 is in the previous year.' -f $Config.DumpRecentDays)
		@($Config.Folders | ForEach-Object { "$($_.Mount)  $($_.Access)" })
	) -join [char]10
	$commands = @('set -euo pipefail', 'cd /home/agent', 'umask 077',
		'test ! -L .cursor && test ! -L .cursor/rules || exit 1', 'mkdir -p .cursor/rules',
		'for old in .cursor/rules/agentswsl-extra-*.mdc; do if [ -f "$old" ]; then rm -- "$old"; fi; done')
	$index = 0

	foreach ( $entry in @($Config.ExtraRuleFiles) ) {
		if ( -not $entry ) { continue }

		$file = Get-FullPathSafe $entry

		if ( [IO.Path]::GetExtension($file) -notin @('.md', '.mdc') ) {
			throw 'Only explicitly selected Markdown rule files can be copied.'
		}
		$cursor = [IO.Path]::GetPathRoot($file)

		foreach ( $part in $file.Substring($cursor.Length).Split('\') ) {
			$cursor = Join-Path $cursor $part

			if ( ([IO.File]::GetAttributes($cursor) -band [IO.FileAttributes]::ReparsePoint) -ne 0 ) {
				throw 'Selected rule files must not cross reparse points.'
			}
		}
		$item = Get-Item -LiteralPath $file

		if ( $item.Length -gt 262144 ) {
			throw 'A selected rule file exceeds the 256 KiB limit.'
		}
		$index++
		$commands += Write-AgentsGuestFileCommand ".cursor/rules/agentswsl-extra-$index.mdc" ([IO.File]::ReadAllText($file)) '0600'
	}
	$encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($commands -join [char]10)))
	Invoke-WslRoot ("set -euo pipefail; printf '%s' '$encoded' | base64 -d | runuser -u agent -- /bin/bash -s" + [char]10 + (Get-AgentsGitRuleCommand $description))
}

function Restore-AgentsPreviousPolicy {
	param($Owner, [string] $Snapshot, [string] $ExpectedHash, [string] $Message, [switch] $Live, [switch] $AllowRecoveryRestart)

	if ( $Live ) {
		try {
			Invoke-AgentsGuest rollback-live @($Owner.Token) -RegistrationId ([guid]$Owner.Id)
		} catch {
			# The prior boot files are restored. A restart can be needed to restore the actual mount set.
			if ( -not $AllowRecoveryRestart -or $_.Exception.Data['WslExitCode'] -ne 75 ) { throw }
			Set-AgentsMountPhase Restarting RestoringAccess
			Stop-AgentsDistro
			Set-AgentsMountPhase Booting
			Invoke-AgentsGuest rollback-live @($Owner.Token) -RegistrationId ([guid]$Owner.Id)
		}
	} else {
		Invoke-AgentsGuest rollback @($Owner.Token)

		if ( [IO.File]::Exists($Snapshot) ) {
			Set-AgentsMountPhase Restarting RestoringPolicy
		}
		Stop-AgentsDistro
	}

	if ( -not [IO.File]::Exists($Snapshot) ) {
		if ( $ExpectedHash ) {
			throw 'The previously verified settings are missing.'
		}

		return
	}

	if ( $ExpectedHash -and (Get-AgentsConfigRevision $Snapshot) -ne $ExpectedHash ) {
		throw 'The previously verified settings have changed.'
	}
	$previous = Import-PowerShellDataFile -LiteralPath $Snapshot
	if ( -not $Live ) {
		Set-AgentsMountPhase Booting
	}
	Confirm-AgentsEffectivePolicy $Owner $previous -ReportProgress:(-not $Live) -AllowLegacy
	Write-AgentIdentity $previous
	Set-AgentsMountState Verified $Message $previous -Restarted:$script:mountRestarted
}

function Resume-AgentsTransaction {
	param($Owner, [string] $JournalPath, [string] $Snapshot, [switch] $AllowRecoveryRestart)

	Set-AgentsMountState Pending 'Recovering a previous sandbox update.' $null

	try {
		$journal = [IO.File]::ReadAllText($JournalPath) | ConvertFrom-Json

		if ( $journal.Owner -ne $Owner.Id ) {
			throw 'A pending transaction belongs to a different registration.'
		}

		if ( $journal.Phase -eq 'Verified' ) {
			$candidate = Join-Path ([IO.Path]::GetDirectoryName($JournalPath)) ([guid]::NewGuid().ToString('N') + '.psd1')

			try {
				Write-AgentsAtomicText $candidate $journal.Config -Bom
				$next = Import-PowerShellDataFile -LiteralPath $candidate
				Confirm-AgentsEffectivePolicy $Owner $next -ReportProgress -AllowLegacy
				Save-SandboxConfig $next $Snapshot
				Set-AgentsMountState Verified 'Recovered the verified folder policy.' $next -Restarted:$script:mountRestarted
			} finally {
				[IO.File]::Delete($candidate)
			}
		} elseif ( $journal.Phase -in 'Applying', 'Adding', 'Removing', 'ChangingAccess' ) {
			$expected = if ( $journal.PSObject.Properties['PriorHash'] ) { $journal.PriorHash } else { '' }
			Restore-AgentsPreviousPolicy $Owner $Snapshot $expected 'Recovered the previous verified folder permissions.' -Live:($journal.Phase -ne 'Applying') -AllowRecoveryRestart:$AllowRecoveryRestart
		} else {
			throw 'Unknown sandbox update checkpoint.'
		}
		Invoke-AgentsGuest commit @($Owner.Token)
		[IO.File]::Delete($JournalPath)
	} catch {
		Set-AgentsMountState Failed $script:applyMessages.RecoveryFailed $null
		throw
	}
}

function Invoke-AgentsUpdate {
	param([switch] $Full, [string] $ExpectedPolicyHash, [guid] $ExpectedOwnerId = [guid]::Empty, [switch] $AllowRecoveryRestart, [string] $PriorityMount)

	$guard = Enter-AgentsWorker
	$script:mountRestarted = $false

	try {
		$configPath = Get-AgentsConfigPath
		$config     = Import-PowerShellDataFile -LiteralPath $configPath

		$requestHash = Get-AgentsPolicyHash $config
		Assert-AgentsFolderRequest $configPath $ExpectedPolicyHash $requestHash
		$checks = Test-SandboxConfig $config -AllowOfflineSavedFolders

		if ( $checks.Errors.Count ) {
			throw ($checks.Errors -join ' ')
		}
		$directory = [IO.Path]::GetDirectoryName($configPath)
		$lastPath  = Join-Path $directory 'last-verified.psd1'
		$pending   = Join-Path $directory 'mount-transaction.json'

		if ( $ExpectedOwnerId -ne [guid]::Empty ) {
			$owner = Get-AgentsOwner $config

			if ( [guid]$owner.Id -ne $ExpectedOwnerId -or $owner.PSObject.Properties['PendingAction'] -or
				-not [IO.File]::Exists($lastPath) -or [IO.File]::Exists($pending) ) {
				throw 'Open Folder access and verify the current sandbox before sharing this folder.'
			}
			Invoke-AgentsGuest ownership @($owner.Token)
		} else {
			Write-AgentsLog Preparing
			$owner = Initialize-AgentsDistro $config
		}

		$recovering = [IO.File]::Exists($pending)

		if ( $recovering ) {
			Resume-AgentsTransaction $owner $pending $lastPath -AllowRecoveryRestart:$AllowRecoveryRestart
		}
		if ( $PriorityMount ) {
			$effective = Get-AgentsVerifiedLaunchConfig $config
			$selected = @($config.Folders | Where-Object Mount -CEQ $PriorityMount)
			if ( $Full -or -not $ExpectedPolicyHash -or $ExpectedOwnerId -eq [guid]::Empty -or -not $effective -or
				$selected.Count -ne 1 -or -not (Test-AgentsOnlyAddedFolders $effective $config) ) {
				throw 'The queued folder settings changed. Open the folder menu again.'
			}
			$mounts = @($effective.Folders | ForEach-Object Mount) + $PriorityMount
			$active = $config.Clone()
			$active.Folders = @($config.Folders | Where-Object { $_.Mount -cin $mounts })
			if ( -not (Test-AgentsOnlyAddedFolders $effective $active) ) { throw 'The selected folder is no longer queued for sharing.' }
			$config = $active
		}
		$firstApply = -not [IO.File]::Exists($lastPath)
		$priorHash  = Get-AgentsConfigRevision $lastPath
		$phase      = 'Applying'
		$partialMarkerRevision = ''
		$baselineVerified = $false

		if ( -not $Full -and -not $firstApply ) {
			$previous = Import-PowerShellDataFile -LiteralPath $lastPath

			# A foreground request may have finished the work this worker was queued for.
			if ( ($ExpectedPolicyHash -or $recovering) -and (Get-AgentsPolicyHash $previous) -ceq (Get-AgentsPolicyHash $config) -and (Test-AgentsLaunchPolicy $config) ) {
				return
			}

			$baselineVerified = Test-AgentsLaunchPolicy $previous
			if ( $ExpectedPolicyHash -and $ExpectedOwnerId -eq [guid]::Empty -and $baselineVerified -and -not ($AllowRecoveryRestart -or $recovering) ) {
				$order = @(Get-AgentsFolderEditOrder $configPath $ExpectedPolicyHash (Get-AgentsPolicyHash $previous))
				$config = Get-AgentsNextFolderPolicy $previous $config $order
				if ( (Get-AgentsPolicyHash $config) -cne $ExpectedPolicyHash ) {
					# Keep the entire approved request recoverable while this pass
					# checkpoints only the folder changes that can be handled first.
					if ( -not (Set-AgentsQueuedPolicy $configPath $ExpectedPolicyHash) ) { return }
					$partialMarkerRevision = Get-AgentsConfigRevision (Join-Path $directory 'queued-folder-policy.sha256')
				}
			}
			if ( Test-AgentsOnlyAddedFolders $previous $config ) {
				$phase = 'Adding'
			} elseif ( Test-AgentsOnlyAddedFolders $config $previous ) {
				$phase = 'Removing'
			} elseif ( $baselineVerified -and (Test-AgentsOnlyChangedAccess $previous $config) ) {
				$phase = 'ChangingAccess'
			}
		}
		Initialize-AgentsMountSources $config
		if ( (Test-AgentsVolumeMatch (Get-AgentsInboxEntry $config)) -and -not (Test-AgentsDriveOffline $config.InboxWindows) ) {
			[void][IO.Directory]::CreateDirectory($config.InboxWindows)
		}
		Set-AgentsMountPhase Applying
		$opened   = $false
		$verified = $false
		$changesStarted = $false
		$addition = $null

		try {
			# The removal helper checks its baseline directly. Starting the old exclusion
			# service here could traverse a folder the operator has just removed.
			if ( $phase -eq 'Adding' ) {
				$addition = New-AgentsAdditionProgress $previous $config $owner $requestHash $priorHash
				Set-AgentsMountPhase Checking CheckingExisting -Addition $addition
				Confirm-AgentsEffectivePolicy $owner $previous
			}
			Assert-AgentsFolderRequest $configPath $ExpectedPolicyHash
			Write-AgentsAtomicText $pending (@{ Owner = $owner.Id; Phase = $phase; PriorHash = $priorHash } | ConvertTo-Json)
			$opened = $true
			Invoke-AgentsGuest begin @($owner.Token)
			# The backup does not alter any mounts. A newer request saved while
			# the guest was making it can still take over without a restart.
			Assert-AgentsFolderRequest $configPath $ExpectedPolicyHash
			$changesStarted = $true

			if ( $phase -ne 'Applying' ) {
				try {
					$yieldHash = if ( $phase -eq 'Adding' -and -not $AllowRecoveryRestart ) { $ExpectedPolicyHash }
					$canYield = $yieldHash -and $ExpectedOwnerId -eq [guid]::Empty
					Update-AgentsLiveFolders $owner $previous $config $phase -YieldToExplorer:$canYield -YieldPolicyHash $yieldHash -Addition $addition
				} catch {
					$exitCode = $_.Exception.Data['WslExitCode']
					# Only an operator-confirmed helper upgrade may restart a live addition.
					if ( $exitCode -eq 76 -and ($phase -ne 'Adding' -or $AllowRecoveryRestart) ) {
						$restartEvent = 'UpdatingHelpers'
					} elseif ( $exitCode -eq 77 -and $phase -eq 'Removing' ) {
						$restartEvent = 'FinishingRemoval'
					} elseif ( $exitCode -eq 77 -and $phase -eq 'ChangingAccess' ) {
						$restartEvent = 'FinishingAccess'
					} else {
						throw
					}

					$current = Import-PowerShellDataFile -LiteralPath $configPath

					if ( (Get-AgentsPolicyHash $current) -cne $requestHash ) {
						throw 'Folder access changed during verification. Review the current settings before restarting agents.'
					}
					$currentOwner = Get-AgentsOwner $current

					if ( $currentOwner.Id -ne $owner.Id -or $currentOwner.Token -cne $owner.Token ) {
						throw 'The managed distro changed during verification. Review the current installation before restarting agents.'
					}
					Invoke-AgentsGuest ownership @($owner.Token) -RegistrationId ([guid]$owner.Id)
					Write-AgentsLog LiveUpdateFailed -Failure $_.Exception
					Write-AgentsAtomicText $pending (@{ Owner = $owner.Id; Phase = 'Applying'; PriorHash = $priorHash } | ConvertTo-Json)
					$phase = 'Applying'
					Set-AgentsMountPhase $phase $restartEvent
				}
			}

			if ( $phase -ne 'Applying' ) {
				Confirm-AgentsEffectivePolicy $owner $config
			} else {
				Set-AgentsGuestPolicy $config $owner
			}

			if ( $Full -or $firstApply ) {
				Set-AgentsMountPhase Installing
				Write-AgentsLog InstallingSoftware
				Install-GitGate $config $owner (New-SoftwareBash $config)
				Install-ClipboardHelper $config $owner
				Invoke-AgentsGuest repair-profile @($owner.Token)
				Write-AgentsLog TestingIsolation
				Set-AgentsMountPhase Checking
				Invoke-AgentsChecks $config $owner
				Install-AgentsCodexThreadPolicy $owner
			}
			Write-AgentIdentity $config
			Write-AgentsAtomicText $pending (@{ Owner = $owner.Id; Phase = 'Verified'; Config = (ConvertTo-AgentsDataLiteral $config) } | ConvertTo-Json)
			$verified = $true
			Save-SandboxConfig $config $lastPath
			Set-AgentsMountState Verified 'Folder permissions verified inside WSL.' $config -Restarted:$script:mountRestarted
			Invoke-AgentsGuest commit @($owner.Token)
			[IO.File]::Delete($pending)
			try {
				Remove-AgentsRetiredSources $config
			} catch {
				Write-AgentsLog CleanupFailed -Failure $_.Exception
			}
			Write-AgentsLog Verified
		} catch {
			$errorMessage = $_.Exception.Message
			$yielded = $ExpectedPolicyHash -and $_.Exception.Data['WslExitCode'] -eq 78 -and ($phase -eq 'Adding' -or -not $changesStarted)

			if ( $verified ) {
				throw "Verified folder update needs to finish checkpointing: $errorMessage"
			}
			if ( -not $yielded ) {
				if ( $partialMarkerRevision ) {
					try {
						[void](Clear-AgentsQueuedPolicy $configPath $ExpectedPolicyHash -MarkerRevision $partialMarkerRevision)
					} catch {
						Write-AgentsLog ClearRequestFailed
					}
				}
				Set-AgentsMountState Failed $script:applyMessages.MountsFailed $null
			} elseif ( -not $opened -and $baselineVerified ) {
				Set-AgentsMountState Verified 'Previous folder permissions still apply.' $previous -Restarted:$script:mountRestarted
			}

			if ( $opened ) {
				try {
					$liveRollback = $phase -ne 'Applying' -or ($yielded -and -not $changesStarted)
					Restore-AgentsPreviousPolicy $owner $lastPath $priorHash 'Previous folder permissions restored.' -Live:$liveRollback
					Invoke-AgentsGuest commit @($owner.Token)
					[IO.File]::Delete($pending)
				} catch {
					$failure = "Folder update failed: $errorMessage. Recovery needs attention: $($_.Exception.Message)"
					Set-AgentsMountState Failed $script:applyMessages.RecoveryFailed $null
					throw $failure
				}
			}
			if ( $yielded ) {
				if ( $ExpectedOwnerId -ne [guid]::Empty ) { throw }
				[void](Set-AgentsQueuedPolicy $configPath $ExpectedPolicyHash)
				Write-AgentsLog Paused
				return
			}
			throw
		}
	} finally {
		$guard.ReleaseMutex()
		$guard.Dispose()
	}
}

function Invoke-AgentsApply { Invoke-AgentsUpdate -Full }

function Invoke-AgentsMounts {
	param([string] $ExpectedPolicyHash, [guid] $ExpectedOwnerId = [guid]::Empty, [switch] $AllowRecoveryRestart, [string] $PriorityMount)
	Invoke-AgentsUpdate -ExpectedPolicyHash $ExpectedPolicyHash -ExpectedOwnerId $ExpectedOwnerId -AllowRecoveryRestart:$AllowRecoveryRestart -PriorityMount $PriorityMount
}

function Update-WslResourceConfig {
	param($Config, [switch]$PreserveUnspecifiedOptions)

	$path     = Join-Path $env:USERPROFILE '.wslconfig'
	$wsl2     = [ordered]@{ processors = [string]$Config.Processors; memory = [string]$Config.Memory }
	$sections = [ordered]@{ wsl2 = $wsl2 }

	if ( -not $PreserveUnspecifiedOptions -or $Config.Swap ) {
		$wsl2.swap = [string]$Config.Swap
	}

	if ( -not $PreserveUnspecifiedOptions -or $Config.AutoMemoryReclaim ) {
		$sections.experimental = [ordered]@{ autoMemoryReclaim = [string]$Config.AutoMemoryReclaim }

		if ( $sections.experimental.autoMemoryReclaim -notin @('', 'disabled', 'gradual', 'dropCache') ) {
			throw 'Invalid automatic memory reclaim mode.'
		}
	}

	if ( $wsl2.processors -eq '0' ) {
		$wsl2.processors = ''
	}

	if ( $wsl2.processors -and $wsl2.processors -notmatch '^[1-9]\d*$' ) {
		throw 'Enter a positive whole number of virtual CPUs, or 0 for the WSL default.'
	}

	foreach ( $name in 'memory', 'swap' ) {
		if ( $wsl2.Contains($name) -and -not (Test-AgentsResourceSize $wsl2[$name]) ) {
			throw 'Enter a memory size with a unit such as 8GB.'
		}
	}
	$lines = @()

	if ( [IO.File]::Exists($path) ) {
		$lines = [IO.File]::ReadAllLines($path)
	}
	$output  = New-Object 'Collections.Generic.List[string]'
	$seen    = @{}
	$section = ''

	foreach ( $line in $lines ) {
		if ( $line -match '^\s*\[([^\]]+)\]\s*(?:[#;].*)?$' ) {
			$section = $Matches[1].Trim()
			$output.Add($line)

			if ( $sections.Contains($section) -and -not $seen.ContainsKey($section) ) {
				$seen[$section] = $true

				foreach ( $entry in $sections[$section].GetEnumerator() ) {
					if ( $entry.Value ) {
						$output.Add(('{0}={1}' -f $entry.Key, $entry.Value))
					}
				}
			}
			continue
		}

		if ( $sections.Contains($section) -and $line -match '^\s*([A-Za-z0-9]+)\s*=' -and $sections[$section].Contains($Matches[1]) ) {
			continue
		}

		$output.Add($line)
	}

	foreach ( $name in $sections.Keys ) {
		if ( $seen.ContainsKey($name) ) { continue }

		$values = @($sections[$name].GetEnumerator() | Where-Object Value)

		if ( $values.Count ) {
			$output.Add("[$name]")

			foreach ( $entry in $values ) {
				$output.Add(('{0}={1}' -f $entry.Key, $entry.Value))
			}
		}
	}
	Write-AgentsAtomicText $path (($output.ToArray() -join [Environment]::NewLine) + [Environment]::NewLine)
}


