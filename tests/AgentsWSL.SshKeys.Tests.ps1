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

	if ( $Identity.App -cin @('codex', 'claude') ) {
		Assert-PrivateSshPath (Join-Path $folder 'host.conf')
	}
	Assert (-not [IO.Directory]::GetFiles($folder, '.identity-*').Length) 'Key generation left staging files behind.'
	Assert (-not [IO.Directory]::GetFiles($folder, '*.tmp').Length) 'Profile setup left staging files behind.'
}

try {
	& {
		. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Apply.ps1')
		function Get-AgentsConfigPath { Join-Path $testRoot 'fixture.psd1' }
		function Get-AgentsOwner { return $fixtureOwner }
		function Test-AgentsWorkerActive { return $workerActive }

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
		$afterWait = { Set-AgentsMountState Verified 'Previous settings verified.' $old }

		function Start-Sleep ([int] $Milliseconds) {
			$waits.Add($Milliseconds)
			Assert ($waits.Count -eq 1) 'The SSH transport kept waiting for an ineligible policy.'
			& $afterWait
		}

		$effective = Get-AgentsSshLaunchConfig $fixtureOwner
		Assert ($waits.Count -eq 1 -and $effective -and (Get-AgentsPolicyHash $effective) -ceq (Get-AgentsPolicyHash $old)) 'The SSH transport did not wait for the strictly additive update to yield its verified subset.'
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

	foreach ( $app in 'grok-build', 'codex', 'vscode', 'claude' ) {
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

		if ( $app -cin @('codex', 'claude') ) {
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

	# Run the production byte pump in Windows PowerShell, with a binary echo process as its child.
	$psExe     = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
	$echoBytes = '[Console]::OpenStandardInput().CopyTo([Console]::OpenStandardOutput())'
	$echoArg   = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($echoBytes))
	$pump      = '. ' + "'" + (Join-Path $PSScriptRoot '..\AgentsWSL.SshProxy.ps1').Replace("'", "''") + "'" + "`n" +
		'$s = New-Object Diagnostics.ProcessStartInfo' + "`n" + "`$s.FileName = '$psExe'" + "`n" +
		"`$s.Arguments = '-NoLogo -NoProfile -NonInteractive -EncodedCommand $echoArg'" + "`n" + 'exit (Invoke-AgentsSshByteStream $s)'
	$start                       = New-Object Diagnostics.ProcessStartInfo
	$start.FileName              = $psExe
	$start.Arguments             = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($pump))
	$start.UseShellExecute       = $false
	$start.CreateNoWindow        = $true
	$start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
	$child                       = [Diagnostics.Process]::Start($start)
	$capture                     = New-Object IO.MemoryStream

	try {
		$bytes = New-Object byte[] 262144
		(New-Object Random 17).NextBytes($bytes)
		$header     = [Text.Encoding]::ASCII.GetBytes("SSH-2.0-fixture`r`n")
		$reply      = New-Object byte[] $header.Length
		$readHeader = $child.StandardOutput.BaseStream.ReadAsync($reply, 0, $reply.Length)
		$child.StandardInput.BaseStream.Write($header, 0, $header.Length)
		$child.StandardInput.BaseStream.Flush()
		Assert ($readHeader.Wait(8000)) 'The interactive SSH banner was buffered until EOF.'
		Assert ($readHeader.Result -eq $header.Length -and [Convert]::ToBase64String($reply) -ceq [Convert]::ToBase64String($header)) 'Wrong response to interactive SSH banner.'
		$copy  = $child.StandardOutput.BaseStream.CopyToAsync($capture)
		$write = $child.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length)
		Assert ($write.Wait(15000)) 'The binary SSH input stalled.'
		$child.StandardInput.BaseStream.Close()
		Assert ($child.WaitForExit(15000)) 'The managed SSH stream did not close after EOF.'
		[void]$copy.GetAwaiter().GetResult()
		Assert ($child.ExitCode -eq 0) ('The byte transport failed. ' + $child.StandardError.ReadToEnd())
		Assert ([Convert]::ToBase64String($capture.ToArray()) -ceq [Convert]::ToBase64String($bytes)) 'The SSH stream changed binary data.'
	} finally {
		if ( -not $child.HasExited ) {
			$child.Kill()
		}
		$child.Dispose()
		$capture.Dispose()
	}
	'PASS: five distinct SSH identities, repeat enrollment, ACLs, per-client pinning and transport, scoped desktop discovery, and 256 KiB binary stdio.'
} finally {
	$expectedParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')

	if ( [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($testRoot)) -eq $expectedParent -and
		[IO.Path]::GetFileName($testRoot) -match '^agentswsl-ssh-test [a-f0-9]{32}$' ) {
		Remove-Item -LiteralPath $testRoot -Recurse -Force
	}
}
