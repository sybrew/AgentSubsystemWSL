$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.SshKeys.ps1')
. (Join-Path $PSScriptRoot '..\AgentsWSL.SshProxy.ps1')

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('agentswsl-ssh-test ' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)

function Get-AgentsConfigPath { Join-Path $testRoot 'fixture.psd1' }

function Assert ($Condition, $Message) { if ( -not $Condition ) { throw $Message } }

function Assert-PrivateSshPath ([string] $Path) {
	$acl   = Get-Acl -LiteralPath $Path
	$sid   = [Security.Principal.WindowsIdentity]::GetCurrent().User
	$rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
	Assert ($acl.GetOwner([Security.Principal.SecurityIdentifier]) -eq $sid) 'The SSH owner must be the individual account.'
	Assert ($acl.AreAccessRulesProtected -and $rules.Count -eq 1 -and $rules[0].IdentityReference -eq $sid -and
		$rules[0].AccessControlType -eq 'Allow' -and $rules[0].FileSystemRights -eq 'FullControl') 'Unexpected SSH access rules.'
}

function Assert-PrivateSshProfile ($Identity) {
	$folder = [IO.Path]::GetDirectoryName($Identity.ConfigPath)
	Assert-PrivateSshPath $folder
	Assert-PrivateSshPath $Identity.PrivateKeyPath
	Assert-PrivateSshPath $Identity.KnownHostsPath
	Assert-PrivateSshPath $Identity.ConfigPath

	if ( $Identity.App -cin @('codex', 'claude', 't3') ) {
		Assert-PrivateSshPath (Join-Path $folder 'host.conf')
	}
	Assert (-not [IO.Directory]::GetFiles($folder, '.identity-*').Length) 'Key generation left staging files behind.'
	Assert (-not [IO.Directory]::GetFiles($folder, '*.tmp').Length) 'Profile setup left staging files behind.'
}

try {
	& {
		. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Apply.ps1')
		. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Apps.ps1')
		function Get-AgentsConfigPath { Join-Path $testRoot 'fixture.psd1' }
		function Get-AgentsOwner { return $fixtureOwner }
		function Test-AgentsWorkerActive { return $workerActive }
		function New-AgentsExplorerPriority { return 'priority' }

		$fixtureOwner = [pscustomobject]@{ Id = [guid]::NewGuid().ToString('B'); Token = [guid]::NewGuid().ToString('N') }
		$workerActive = $true
		$old = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '..\config\sandbox.psd1')
		$old.Folders = @(@{ Windows = (Join-Path $testRoot 'Existing'); Mount = '/work/existing'; Access = 'read-only' })
		$request = $old.Clone()
		$request.Folders += @{ Windows = (Join-Path $testRoot 'Queued'); Mount = '/work/queued'; Access = 'read-only' }
		Save-SandboxConfig $old (Join-Path $testRoot 'last-verified.psd1')
		Save-SandboxConfig $request (Get-AgentsConfigPath)
		[void](Set-AgentsQueuedPolicy (Get-AgentsConfigPath) (Get-AgentsPolicyHash $request))
		Set-AgentsMountState Pending 'Private staging.' $null 'Adding'
		$waits = [Collections.Generic.List[int]]::new()

		function Start-Sleep ([int] $Milliseconds) {
			$waits.Add($Milliseconds)
			Assert ($waits.Count -eq 1) 'The SSH transport kept waiting for an ineligible policy.'
			& $afterWait
		}

		# A restriction saved during a wait must take precedence even when a
		# usable, older folder receipt is about to become available.
		$afterWait = {
			$restricted = $request.Clone()
			$restricted.BlockedSshClients = @('codex')
			Save-SandboxConfig $restricted (Get-AgentsConfigPath)
			Set-AgentsMountState Verified 'Previous settings verified.' $old
		}
		$denied = $false
		try { Get-AgentsSshLaunchConfig $fixtureOwner -Client codex } catch {
			$denied = $_.Exception.Message -like 'SSH access for Codex desktop is off*'
		}
		Assert ($denied -and $waits.Count -eq 1) 'A reconnect missed a restriction change while waiting.'
		Save-SandboxConfig $request (Get-AgentsConfigPath)
		Set-AgentsMountState Pending 'Private staging.' $null 'Adding'
		$waits.Clear()
		$afterWait = { Set-AgentsMountState Verified 'Previous settings verified.' $old }
		$effective = Get-AgentsSshLaunchConfig $fixtureOwner -Client codex
		Assert ($waits.Count -eq 1 -and $effective -and (Get-AgentsPolicyHash $effective) -ceq (Get-AgentsPolicyHash $old)) 'The SSH transport did not wait for the strictly additive update to yield its verified subset.'
		# A Home launch may reuse the verified subset only while this worker
		# owns an add-only transaction. Existing SSH transports must not wait.
		$waits.Clear()
		$last = Join-Path $testRoot 'last-verified.psd1'
		$journalPath = Join-Path $testRoot 'mount-transaction.json'
		$journal = @{ Owner = $fixtureOwner.Id; PriorHash = (Get-AgentsConfigRevision $last); Phase = 'Adding' }
		$addition = New-AgentsAdditionProgress $old $request $fixtureOwner (Get-AgentsPolicyHash $request) $journal.PriorHash
		foreach ( $phase in 'Checking', 'Adding', 'NewExclusions' ) {
			Set-AgentsMountState Pending 'Private staging.' $null $phase -Addition $addition
			Assert (-not (New-AgentsSshPriority $request)) 'An SSH connection interrupted a live folder addition.'
			Assert (-not (Get-AgentsAddingLaunchConfig $request)) 'A missing transaction enabled an early launch.'
		}
		Write-AgentsAtomicText $journalPath ($journal | ConvertTo-Json)
		$effective = Get-AgentsSshLaunchConfig $fixtureOwner -TimeoutSeconds 0
		Assert ($waits.Count -eq 0 -and $effective.Folders.Count -eq 1 -and $effective.Folders[0].Mount -ceq '/work/existing') 'The SSH transport waited for a purely additive scan or included the private mount.'

		$pending = Get-AgentsMountState
		foreach ( $field in 'WorkerStartedUtc', 'WorkerPid', 'OwnerId', 'PolicyHash', 'PriorHash', 'Phase' ) {
			$bad = $pending.PSObject.Copy()
			$bad.$field = switch ($field) {
				'WorkerStartedUtc' { [DateTime]::UtcNow.AddDays(-1).ToString('o') }
				'WorkerPid' { -1 }
				'Phase' { 'Removing' }
				default { '0' * 64 }
			}
			Write-AgentsAtomicText (Get-AgentsStatePath) ($bad | ConvertTo-Json -Depth 7)
			Assert (-not (Get-AgentsAddingLaunchConfig $request)) "Stale $field admitted an early SSH launch."
		}

		$pending.Phase = 'Adding'
		Write-AgentsAtomicText (Get-AgentsStatePath) ($pending | ConvertTo-Json -Depth 7)
		foreach ( $field in 'Owner', 'PriorHash', 'Phase' ) {
			$bad = $journal.Clone()
			$bad[$field] = 'Changed'
			Write-AgentsAtomicText $journalPath ($bad | ConvertTo-Json)
			Assert (-not (Get-AgentsAddingLaunchConfig $request)) "The $field of the active transaction was ignored."
		}

		Write-AgentsAtomicText $journalPath ($journal | ConvertTo-Json)
		$workerActive = $false
		Assert (-not (Get-AgentsAddingLaunchConfig $request)) 'A dead worker still allowed early launch.'
		$workerActive = $true
		$changed = $request.Clone()
		$changed.Folders = @($old.Folders[0].Clone(), $request.Folders[1])
		$changed.Folders[0].Access = 'read-write'
		$pending.PolicyHash = Get-AgentsPolicyHash $changed
		Write-AgentsAtomicText (Get-AgentsStatePath) ($pending | ConvertTo-Json -Depth 7)
		Assert (-not (Get-AgentsAddingLaunchConfig $changed)) 'A simultaneous access grant admitted an early SSH launch.'
		Assert ((New-AgentsSshPriority $changed) -ceq 'priority') 'A permission change lost its existing scheduling behavior.'
		[IO.File]::Delete($journalPath)
		$request.Folders = @($request.Folders[1])
		Save-SandboxConfig $request (Get-AgentsConfigPath)
		[void](Set-AgentsQueuedPolicy (Get-AgentsConfigPath) (Get-AgentsPolicyHash $request))
		$afterWait = { Set-AgentsMountState Verified 'Removed share revoked on this boot.' $request }
		foreach ( $phase in 'Removing', 'Restarting', 'Booting', 'Exclusions' ) {
			$waits.Clear()
			Set-AgentsMountState Pending 'Applying the new permissions.' $null $phase
			$effective = Get-AgentsSshLaunchConfig $fixtureOwner
			Assert ($waits.Count -eq 1 -and $effective -and (Get-AgentsPolicyHash $effective) -ceq (Get-AgentsPolicyHash $request)) 'A reconnect must wait for the new verified policy before handing off SSH.'
		}

		$waits.Clear()
		Set-AgentsMountState Pending 'Restarting the managed distro.' $null 'Restarting'
		$expired = $false
		try { Get-AgentsSshLaunchConfig $fixtureOwner -TimeoutSeconds 0 } catch { $expired = $_.Exception.Message -like 'Timed out waiting*' }
		Assert ($expired -and $waits.Count -eq 0) 'A pending restart needs a finite SSH connection deadline.'
		$otherOwner = [pscustomobject]@{ Id = $fixtureOwner.Id; Token = [guid]::NewGuid().ToString('N') }
		$rejected = $false
		try { Get-AgentsSshLaunchConfig $otherOwner } catch { $rejected = $_.Exception.Message -like 'Distro ownership changed*' }
		Assert ($rejected -and $waits.Count -eq 0) 'A reconnect accepted a different ownership record.'
		Set-AgentsMountState Failed 'Fixture verification failed.' $null
		Assert (-not (Get-AgentsSshLaunchConfig $fixtureOwner) -and $waits.Count -eq 0) 'A failed verification must stop the reconnect.'
		$workerActive = $false
		[void](Clear-AgentsQueuedPolicy (Get-AgentsConfigPath) (Get-AgentsPolicyHash $request))
		Set-AgentsMountState Pending 'The worker exited.' $null 'Booting'
		Assert (-not (Get-AgentsSshLaunchConfig $fixtureOwner) -and $waits.Count -eq 0) 'An abandoned update must not open an SSH session.'
	}
	$identity = Initialize-AgentsSshIdentity
	Assert ($identity.PublicKey -ceq (Initialize-AgentsSshIdentity).PublicKey) 'Repeated setup changed the user key.'
	Assert-PrivateSshPath $identity.PrivateKeyPath
	# Create a separate fixture host key. No network connections or key scans are involved.
	$keygen   = Get-AgentsWindowsSshTool 'ssh-keygen.exe'
	$hostPath = Join-Path $testRoot 'host'
	[void](Invoke-AgentsSshTool $keygen ('-q -t ed25519 -N "" -f "' + $hostPath + '"'))
	$hostPublic = [IO.File]::ReadAllText($hostPath + '.pub')
	Set-AgentsSshTrust $identity $hostPublic
	Assert-PrivateSshProfile $identity
	Set-AgentsSshTrust $identity $hostPublic
	Assert-PrivateSshProfile $identity
	$storedPin = [IO.File]::ReadAllText($identity.KnownHostsPath)

	foreach ( $badKey in @($identity.PublicKey, ($hostPublic.Trim() + "`nssh-ed25519 forged"), 'ssh-rsa invalid') ) {
		$rejected = $false

		try {
			Set-AgentsSshTrust $identity $badKey
		} catch {
			$rejected = $true
		}
		Assert $rejected 'An unexpected or malformed host key was accepted.'
		Assert ([IO.File]::ReadAllText($identity.KnownHostsPath) -ceq $storedPin) 'An unexpected host key modified the pin.'
	}
	$effective = Invoke-AgentsSshTool $identity.SshExe ('-F "' + $identity.ConfigPath + '" -G agentswsl-antigravity')

	foreach ( $pattern in @('^user agent$', '^identityagent none$', '^stricthostkeychecking (true|yes)$', '^forwardagent (false|no)$',
			'^controlmaster (false|no)$', '^hostkeyalgorithms ssh-ed25519$', '^identitiesonly (true|yes)$') ) {
		Assert (($effective -split '\r?\n' -match $pattern).Count -gt 0) ('Missing SSH setting ' + $pattern)
	}
	$other = Invoke-AgentsSshTool $identity.SshExe ('-F "' + $identity.ConfigPath + '" -G unrelated-host')
	Assert ($other -match '(?m)^proxycommand .*exit 1') 'An unexpected host can use this profile to connect.'
	$keys            = @{ $identity.PublicKey = $true }
	$originalProfile = [IO.File]::ReadAllText($identity.ConfigPath)

	foreach ( $app in 'grok-build', 'codex', 'vscode', 'claude', 't3' ) {
		$client = Initialize-AgentsSshIdentity $app
		Assert (-not $keys.ContainsKey($client.PublicKey)) "The $app identity shares a key."
		$keys[$client.PublicKey] = $true
		Assert ((Initialize-AgentsSshIdentity $app -Existing).PublicKey -ceq $client.PublicKey) "Repair changed the $app key."
		Set-AgentsSshTrust $client $hostPublic
		Assert-PrivateSshProfile $client
		Set-AgentsSshTrust $client $hostPublic
		Assert-PrivateSshProfile $client
		Assert (-not (Test-AgentsSshClientReady $app)) 'Partially initialized client was published as ready.'
		$marker = Join-Path ([IO.Path]::GetDirectoryName($client.ConfigPath)) '.ready'
		New-AgentsSshTextFile $marker $client.Alias
		Assert-PrivateSshPath $marker
		Assert (Test-AgentsSshClientReady $app) 'Completed SSH profile was not ready.'
		$rejected = $false

		try {
			New-AgentsSshTextFile $marker 'overwritten'
		} catch [IO.IOException] {
			$rejected = $true
		}
		Assert ($rejected -and [IO.File]::ReadAllText($marker) -ceq $client.Alias) 'A new SSH file replaced an existing file.'
		$effective = Invoke-AgentsSshTool $client.SshExe ('-F "' + $client.ConfigPath + '" -G ' + $client.Alias)
		$proxyLine = @($effective -split '\r?\n' | Where-Object { $_ -match '^proxycommand ' })[0]
		$encoded   = ($proxyLine -split ' ')[-1]
		$command   = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encoded))
		Assert ($command -match ("' " + [regex]::Escape($app) + '; exit' )) "The proxy did not select the $app gate."
		Assert ($effective -match ('(?m)^hostkeyalias ' + [regex]::Escape($client.Alias) + '\r?$')) 'The alias uses another host-key name.'
		$fragment = Join-Path ([IO.Path]::GetDirectoryName($client.ConfigPath)) 'host.conf'

		if ( $app -cin @('codex', 'claude', 't3') ) {
			$unrelated = Invoke-AgentsSshTool $client.SshExe ('-F "' + $fragment + '" -G unrelated-host')
			Assert ($unrelated -notmatch '(?m)^proxycommand ') 'The desktop include changes unrelated hosts.'
			$exact = Invoke-AgentsSshTool $client.SshExe ('-F "' + $fragment + '" -G ' + $client.Alias)
			Assert ($exact -ceq $effective) 'The desktop discovers different settings in the default configuration.'
		}
	}
	Assert ([IO.File]::ReadAllText($identity.ConfigPath) -ceq $originalProfile -and (Initialize-AgentsSshIdentity).PublicKey -ceq $identity.PublicKey) 'Other clients changed the original Antigravity profile.'

	# A redirected profile must fail before setup can change anything at the target.
	& {
		$redirectRoot = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'redirect'))
		$target       = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'target'))
		$link         = Join-Path $redirectRoot.FullName 'ssh-vscode'
		function Get-AgentsConfigPath { Join-Path $redirectRoot.FullName 'fixture.psd1' }
		$before = (Get-Acl -LiteralPath $target.FullName).Sddl
		[void](New-Item -ItemType Junction -Path $link -Target $target.FullName)

		try {
			$rejected = $false

			try {
				[void](Initialize-AgentsSshIdentity vscode)
			} catch {
				$rejected = $_.Exception.Message -like '*redirected file or directory*'
			}
			Assert ($rejected -and (Get-Acl -LiteralPath $target.FullName).Sddl -ceq $before -and
				-not $target.GetFileSystemInfos().Length) 'Enrollment followed a redirected profile.'
		} finally {
			[IO.Directory]::Delete($link)
		}
	}

	# Elevated Windows runners can assign a group owner to fixtures. Even there,
	# a pre-existing group-owned key, pin, profile or directory must never be adopted.
	$token = [Security.Principal.WindowsIdentity]::GetCurrent()

	if ( [Security.Principal.WindowsPrincipal]::new($token).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) ) {
		$admins = [Security.Principal.SecurityIdentifier]::new([Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)

		foreach ( $path in $identity.ConfigPath, $identity.KnownHostsPath, $identity.PrivateKeyPath, ([IO.Path]::GetDirectoryName($identity.ConfigPath)) ) {
			$acl = Get-Acl -LiteralPath $path
			$acl.SetOwner($admins)
			Set-Acl -LiteralPath $path -AclObject $acl
			$before   = (Get-Acl -LiteralPath $path).Sddl
			$rejected = $false

			try {
				[void](Initialize-AgentsSshIdentity)
				Set-AgentsSshTrust $identity $hostPublic
			} catch {
				$rejected = $_.Exception.Message -like '*belongs to another Windows account*'
			}
			Assert ($rejected -and (Get-Acl -LiteralPath $path).Sddl -ceq $before) 'An existing group-owned SSH location was trusted or changed.'
		}
		Write-Output 'PASS: elevated enrollment and rejection of pre-existing Administrators-owned SSH locations.'
	}

	'PASS: six distinct SSH identities, repeat enrollment, ACLs, per-client pinning and scoped desktop discovery.'
} finally {
	$expectedParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')

	if ( [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($testRoot)) -eq $expectedParent -and
		[IO.Path]::GetFileName($testRoot) -match '^agentswsl-ssh-test [a-f0-9]{32}$' ) {
		Remove-Item -LiteralPath $testRoot -Recurse -Force
	}
}
