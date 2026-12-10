# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot 'AgentsWSL.Wsl.ps1')

# Private, per-user state for each Windows SSH launcher.
function Get-AgentsSshConfigPath {
	param([Parameter(Mandatory)][ValidateSet('antigravity', 'grok-build', 'codex', 'vscode', 'claude')][string] $App)
	Join-Path ([IO.Path]::GetDirectoryName((Get-AgentsConfigPath))) ('ssh-' + $App.ToLowerInvariant() + '\config')
}

function Get-AgentsAntigravitySshConfigPath {
	Get-AgentsSshConfigPath antigravity
}

function Test-AgentsSshClientReady {
	param([Parameter(Mandatory)][ValidateSet('antigravity', 'grok-build', 'codex', 'vscode', 'claude')][string] $App)

	$path = Get-AgentsSshConfigPath $App

	if ( -not [IO.File]::Exists($path) ) {
		return $false
	}

	if ( $App -eq 'antigravity' ) {
		return $true
	}

	$dir = [IO.Path]::GetDirectoryName($path)

	foreach ( $file in '.ready', 'id_ed25519', 'known_hosts' ) {
		if ( -not [IO.File]::Exists((Join-Path $dir $file)) ) {
			return $false
		}
	}

	return ($App -cnotin @('codex', 'claude') -or [IO.File]::Exists((Join-Path $dir 'host.conf')))
}

function Get-AgentsWindowsSshTool {
	param([ValidateSet('ssh.exe', 'ssh-keygen.exe')][string] $Name)

	$path = Join-Path ([Environment]::SystemDirectory) ('OpenSSH\' + $Name)

	if ( -not [IO.File]::Exists($path) ) {
		throw "Install the Windows OpenSSH Client optional feature. Missing $Name."
	}
	$signature = Get-AuthenticodeSignature -LiteralPath $path

	if ( $signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(?:^|, )O=Microsoft Corporation(?:,|$)' ) {
		throw "The Windows OpenSSH Client signature could not be verified for $Name."
	}

	return $path
}

function New-AgentsSshSecurity {
	param([switch] $Directory)

	# Elevated tokens can default to the Administrators group as owner.
	# Specify the individual owner and private DACL in the creation request.
	$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User

	if ( $Directory ) {
		$acl     = [Security.AccessControl.DirectorySecurity]::new()
		$inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
	} else {
		$acl     = [Security.AccessControl.FileSecurity]::new()
		$inherit = [Security.AccessControl.InheritanceFlags]::None
	}
	$acl.SetOwner($sid)
	$acl.SetAccessRuleProtection($true, $false)
	$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', $inherit, 'None', 'Allow'))

	return $acl
}

function New-AgentsSshTextFile {
	param([string] $Path, [string] $Text)

	$acl    = New-AgentsSshSecurity
	$rights = [Security.AccessControl.FileSystemRights]::Write

	if ( $PSVersionTable.PSEdition -eq 'Desktop' ) {
		$stream = [IO.FileStream]::new($Path, 'CreateNew', $rights, 'None', 4096, 'None', $acl)
	} else {
		$stream = [IO.FileSystemAclExtensions]::Create([IO.FileInfo]::new($Path), 'CreateNew', $rights, 'None', 4096, 'None', $acl)
	}

	try {
		$bytes = [Text.Encoding]::UTF8.GetBytes($Text)
		$stream.Write($bytes, 0, $bytes.Length)
	} finally {
		$stream.Dispose()
	}
	Protect-AgentsSshPath $Path
}

function Protect-AgentsSshPath {
	param([string] $Path)

	$item = Get-Item -Force -LiteralPath $Path -ErrorAction Stop

	if ( $item.Attributes -band [IO.FileAttributes]::ReparsePoint ) {
		throw 'The managed SSH location contains a redirected file or directory.'
	}
	$sid       = [Security.Principal.WindowsIdentity]::GetCurrent().User
	$sections  = [Security.AccessControl.AccessControlSections]'Access,Owner'
	$framework = $PSVersionTable.PSEdition -eq 'Desktop'
	$acl       = if ( $framework ) { $item.GetAccessControl($sections) } else { [IO.FileSystemAclExtensions]::GetAccessControl($item, $sections) }

	if ( $acl.GetOwner([Security.Principal.SecurityIdentifier]) -ne $sid ) {
		throw 'The managed SSH location belongs to another Windows account.'
	}
	$acl.SetAccessRuleProtection($true, $false)

	foreach ( $rule in @($acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier])) ) {
		[void] $acl.RemoveAccessRuleSpecific($rule)
	}
	$inherit = if ( $item.PSIsContainer ) { [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit' } else { [Security.AccessControl.InheritanceFlags]::None }
	$rule    = New-Object Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', $inherit, 'None', 'Allow')
	$acl.AddAccessRule($rule)

	if ( $framework ) {
		$item.SetAccessControl($acl)
	} else {
		[IO.FileSystemAclExtensions]::SetAccessControl($item, $acl)
	}
	$current = if ( $framework ) { $item.GetAccessControl($sections) } else { [IO.FileSystemAclExtensions]::GetAccessControl($item, $sections) }
	$rules   = @($current.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))

	if ( $current.GetOwner([Security.Principal.SecurityIdentifier]) -ne $sid -or
		-not $current.AreAccessRulesProtected -or $rules.Count -ne 1 -or $rules[0].IdentityReference -ne $sid -or
		$rules[0].AccessControlType -ne 'Allow' -or $rules[0].FileSystemRights -ne 'FullControl' ) {
		throw 'Windows could not restrict the managed SSH location to the current account.'
	}
}

function ConvertTo-AgentsEd25519Key {
	param([Parameter(Mandatory)][string] $Key)

	$match = [regex]::Match($Key.TrimEnd([char[]]"`r`n"), '\Assh-ed25519[ \t]+([A-Za-z0-9+/]{68})(?:[ \t]+[^\r\n\x00]*)?\z')

	if ( -not $match.Success ) {
		throw 'Expected a single Ed25519 public key.'
	}
	$encoded = $match.Groups[1].Value
	$bytes   = [Convert]::FromBase64String($encoded)

	# SSH wire encoding uses two length-prefixed fields, algorithm and 32-byte key.
	if ( $bytes.Length -ne 51 -or [BitConverter]::ToString($bytes, 0, 19) -cne '00-00-00-0B-73-73-68-2D-65-64-32-35-35-31-39-00-00-00-20' ) {
		throw 'Invalid Ed25519 public key encoding.'
	}

	return ('ssh-ed25519 ' + $encoded)
}

function Invoke-AgentsSshTool {
	param([string] $Executable, [string] $Arguments, [string] $InputText, [int] $TimeoutSeconds = 30)

	$start                       = New-AgentsProcessStartInfo -Program $Executable -Arguments $Arguments
	$start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
	$process                     = New-Object Diagnostics.Process
	$process.StartInfo           = $start

	try {
		[void] $process.Start()
		$stdout = $process.StandardOutput.ReadToEndAsync()
		$stderr = $process.StandardError.ReadToEndAsync()

		if ( $InputText ) {
			$bytes = [Text.Encoding]::UTF8.GetBytes($InputText.Replace("`r`n", "`n"))
			$process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
		}
		$process.StandardInput.Close()

		if ( -not $process.WaitForExit($TimeoutSeconds * 1000) ) {
			$process.Kill()
			throw 'The remote connection check timed out.'
		}
		$result = $stdout.GetAwaiter().GetResult()
		$detail = $stderr.GetAwaiter().GetResult()

		if ( $process.ExitCode -ne 0 ) {
			throw ("{0} failed ({1}). {2}" -f [IO.Path]::GetFileName($Executable), $process.ExitCode, $detail.Trim())
		}

		return $result.TrimEnd([char[]]"`r`n")
	} finally {
		$process.Dispose()
	}
}

function Initialize-AgentsSshIdentity {
	param([ValidateSet('antigravity', 'grok-build', 'codex', 'vscode', 'claude')][string] $App = 'antigravity', [switch] $Existing)

	$app    = $App.ToLowerInvariant()
	$config = Get-AgentsSshConfigPath $app
	$dir    = [IO.Path]::GetDirectoryName($config)
	$ssh    = Get-AgentsWindowsSshTool 'ssh.exe'
	$keygen = Get-AgentsWindowsSshTool 'ssh-keygen.exe'

	if ( -not [IO.Directory]::Exists($dir) ) {
		$folder = [IO.DirectoryInfo]::new($dir)
		$acl    = New-AgentsSshSecurity -Directory

		if ( $PSVersionTable.PSEdition -eq 'Desktop' ) {
			$folder.Create($acl)
		} else {
			[IO.FileSystemAclExtensions]::Create($folder, $acl)
		}
	}
	Protect-AgentsSshPath $dir
	$private = Join-Path $dir 'id_ed25519'

	if ( -not [IO.File]::Exists($private) ) {
		if ( $Existing ) {
			throw "The $app SSH identity is missing. Run SSH enrollment for this app."
		}
		$temp = Join-Path $dir ('.identity-' + [guid]::NewGuid().ToString('N'))

		try {
			[void](Invoke-AgentsSshTool $keygen ('-q -t ed25519 -N "" -C AgentsWSL-' + $app + ' -f "' + $temp + '"'))
			# Only ssh-keygen creates its own file. Normalize its fresh, random
			# output inside our private directory before publishing the key.
			$token = [Security.Principal.WindowsIdentity]::GetCurrent()

			if ( $token.Owner.IsWellKnown([Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid) ) {
				$item = Get-Item -Force -LiteralPath $temp -ErrorAction Stop

				if ( $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) ) {
					throw 'The generated SSH key is not a regular file.'
				}
				$acl = Get-Acl -LiteralPath $temp -ErrorAction Stop

				if ( $acl.GetOwner([Security.Principal.SecurityIdentifier]) -eq $token.Owner ) {
					$acl.SetOwner($token.User)
					Set-Acl -LiteralPath $temp -AclObject $acl -ErrorAction Stop
				}
			}
			Protect-AgentsSshPath $temp

			try {
				[IO.File]::Move($temp, $private)
			} catch [IO.IOException] {
				if ( -not [IO.File]::Exists($private) ) {
					throw
				}
			}
		} finally {
			[IO.File]::Delete($temp)
			[IO.File]::Delete($temp + '.pub')
		}
	}
	Protect-AgentsSshPath $private
	# Derive the public key every time. A stale public sidecar cannot authorize another key.
	$public = ConvertTo-AgentsEd25519Key (Invoke-AgentsSshTool $keygen ('-y -P "" -f "' + $private + '"'))

	return [pscustomobject]@{ App = $app; Alias = ('agentswsl-' + $app); SshExe = $ssh; PublicKey = $public; PrivateKeyPath = $private;
		KnownHostsPath = (Join-Path $dir 'known_hosts'); ConfigPath = $config }
}

function ConvertTo-AgentsSshConfigPath {
	param([string] $Path)

	$full = [IO.Path]::GetFullPath($Path)

	if ( $full -match '["\r\n]|\$\{' ) {
		throw 'This path contains an unsupported OpenSSH configuration character.'
	}

	return '"' + $full.Replace('\', '/').Replace('%', '%%') + '"'
}

function Set-AgentsSshTrust {
	param([Parameter(Mandatory)] $Identity, [Parameter(Mandatory)][string] $HostPublicKey)

	$key = ConvertTo-AgentsEd25519Key $HostPublicKey
	$pin = $Identity.Alias + ' ' + $key

	# Publish a new pin without ever overwriting an existing one, including during concurrent setup.
	if ( -not [IO.File]::Exists($Identity.KnownHostsPath) ) {
		$temp = $Identity.KnownHostsPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'

		try {
			New-AgentsSshTextFile $temp ($pin + "`n")

			try {
				[IO.File]::Move($temp, $Identity.KnownHostsPath)
			} catch [IO.IOException] {
				if ( -not [IO.File]::Exists($Identity.KnownHostsPath) ) {
					throw
				}
			}
		} finally {
			[IO.File]::Delete($temp)
		}
	}
	Protect-AgentsSshPath $Identity.KnownHostsPath

	if ( [IO.File]::ReadAllText($Identity.KnownHostsPath).TrimEnd([char[]]"`r`n") -cne $pin ) {
		throw 'The sandbox SSH host key differs from the saved pin. Verify the distro identity before resetting trust.'
	}
	$proxy = Join-Path (Split-Path -Parent $PSScriptRoot) 'AgentsWSL.SshProxy.ps1'

	if ( -not [IO.File]::Exists($proxy) ) {
		throw 'The managed WSL SSH proxy is missing from this installation.'
	}

	# Encode the fixed invocation. Installation paths can contain shell/SSH metacharacters.
	if ( $Identity.App -cnotin @('antigravity', 'grok-build', 'codex', 'vscode', 'claude') -or $Identity.Alias -cne ('agentswsl-' + $Identity.App) ) {
		throw 'Unknown SSH launcher.'
	}
	$invokeProxy = "& '" + $proxy.Replace("'", "''") + "' " + $Identity.App + "; exit `$LASTEXITCODE"
	$encoded     = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($invokeProxy))
	$powershell  = ConvertTo-AgentsSshConfigPath (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe')
	$hostBlock   = @(
		('Host ' + $Identity.Alias)
		('    HostName ' + $Identity.Alias)
		'    User agent'
		('    HostKeyAlias ' + $Identity.Alias)
		('    IdentityFile ' + (ConvertTo-AgentsSshConfigPath $Identity.PrivateKeyPath))
		('    UserKnownHostsFile ' + (ConvertTo-AgentsSshConfigPath $Identity.KnownHostsPath))
		'    GlobalKnownHostsFile none'
		'    StrictHostKeyChecking yes'
		'    UpdateHostKeys no'
		'    CheckHostIP no'
		'    VerifyHostKeyDNS no'
		'    HostKeyAlgorithms ssh-ed25519'
		'    IdentitiesOnly yes'
		'    IdentityAgent none'
		'    PreferredAuthentications publickey'
		'    BatchMode yes'
		'    ForwardAgent no'
		'    ForwardX11 no'
		'    ControlMaster no'
		'    ControlPath none'
		'    ControlPersist no'
		"    ProxyCommand $powershell -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
	) -join "`n"
	$config = $hostBlock + "`nHost *`n    ProxyCommand $powershell -NoLogo -NoProfile -NonInteractive -Command `"exit 1`""
	Write-AgentsSshConfigFile $Identity.ConfigPath $config $Identity $encoded

	if ( $Identity.App -cin @('codex', 'claude') ) {
		# These desktop clients discover hosts from the user's default SSH config. Keep the
		# isolation profile's catch-all out of the user's other SSH sessions.
		$fragment = Join-Path ([IO.Path]::GetDirectoryName($Identity.ConfigPath)) 'host.conf'
		Write-AgentsSshConfigFile $fragment $hostBlock $Identity $encoded
	}
}

function Write-AgentsSshConfigFile {
	param([string] $Path, [string] $Config, $Identity, [string] $Encoded)

	$temp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'

	try {
		New-AgentsSshTextFile $temp ($Config + "`n")
		$effective = Invoke-AgentsSshTool $Identity.SshExe ('-F "' + $temp + '" -G ' + $Identity.Alias)

		if ( $effective -notmatch '(?m)^user agent\r?$' -or $effective -notmatch '(?m)^stricthostkeychecking (?:true|yes)\r?$' -or
			$effective -notmatch [regex]::Escape($encoded) ) {
			throw 'Windows OpenSSH did not accept the managed profile.'
		}

		if ( [IO.File]::Exists($Path) ) {
			Protect-AgentsSshPath $Path
			[IO.File]::Replace($temp, $Path, [NullString]::Value)
		} else {
			[IO.File]::Move($temp, $Path)
		}
		Protect-AgentsSshPath $Path
	} finally {
		[IO.File]::Delete($temp)
	}
}
