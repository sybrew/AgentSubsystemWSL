# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

function Get-AgentsEditorLocation ( $Location ) {

	if ( $null -eq $Location ) { return '' }

	foreach ( $number in $Location.line, $Location.column ) {
		if ( ( $number -isnot [int] -and $number -isnot [long] ) -or $number -lt 1 -or $number -gt [int]::MaxValue ) {
			throw 'Codex supplied an invalid line or column.'
		}
	}

	return ':{0}:{1}' -f $Location.line, $Location.column
}

# Resolve workspace links inside the registered guest. A workspace member name
# can differ from its directory name, including when two members share a name.
function Get-AgentsEditorFileLocation ( [guid] $Registration, [string] $File ) {
	if ( $Registration -eq [guid]::Empty -or $File.Contains( '"' ) ) { return }
	$File = Get-AgentsWorkspacePath $File

	$probe = @'
import os, sys
path = os.path.realpath(sys.argv[1], strict=True)
if not os.path.isfile(path) or not os.access(path, os.R_OK):
    sys.exit(1)
mount = os.path.dirname(path)
while not os.path.ismount(mount):
    mount = os.path.dirname(mount)
sys.stdout.buffer.write((mount + '\n' + path).encode('utf-8'))
'@
	# Pass the file as a separate argument, never as part of the Python source.
	$arguments = '--distribution-id {0} -u agent --cd / --exec /usr/bin/python3 -IS -c "{1}" "{2}"' -f
		$Registration.ToString( 'B' ), $probe.Replace( "`r", '' ), $File
	$start                        = New-AgentsProcessStartInfo -Arguments $arguments
	$start.RedirectStandardOutput = $true
	$start.StandardOutputEncoding = [Text.UTF8Encoding]::new( $false, $true )
	$process                      = [Diagnostics.Process]::Start( $start )

	try {
		$output = $process.StandardOutput.ReadToEndAsync()
		if ( -not $process.WaitForExit( 5000 ) ) {
			try { $process.Kill() } catch [InvalidOperationException] { }
			return
		}
		if ( $process.ExitCode -ne 0 ) { return }
		$parts = $output.GetAwaiter().GetResult().Split( [char] 10 )
		if ( $parts.Count -ne 2 ) { return }

		return @{ Mount = $parts[0]; File = $parts[1] }
	} finally {
		$process.Dispose()
	}
}

function ConvertTo-AgentsEditorFile ( $Location, $Config, $State ) {
	if ( -not $Location ) { return }
	$file  = Get-AgentsWorkspacePath $Location.File
	$mount = $Location.Mount

	# Avoid Win32 device names, alternate streams, ambiguous components and
	# files that VS Code interprets as workspace or extension requests.
	if ( $file -cmatch '[:*?"<>|]|[. ](?:/|$)' -or $file -match '\.(code-workspace|vsix|lnk)$' -or
		$file -match '/(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|/|$)' ) { return }

	if ( $mount -ceq '/' ) {
		# WSL exposes the existing Linux file as the distro's default user.
		# Never turn a guest-supplied host or distro name into a network path.
		return '\\wsl.localhost\agents' + $file.Replace( '/', '\' )
	}

	if ( -not ( Test-AgentsLinuxPath $mount ) -or -not $file.StartsWith( $mount + '/', [StringComparison]::Ordinal ) ) { return }
	foreach ( $entry in $Config.Folders ) {
		if ( $entry.Mount -cne $mount ) { continue }
		$root   = Get-FullPathSafe $entry.Windows
		$active = @($State.Folders | Where-Object { $_.Mount -ceq $mount -and $_.Windows -eq $root })
		if ( $active.Count -ne 1 -or -not ( Test-AgentsVolumeMatch $entry ) ) { return }

		$relative = $file.Substring( $mount.Length + 1 ).Replace( '/', '\' )
		$path     = Get-FullPathSafe ( [IO.Path]::Combine( $root, $relative ) )
		if ( -not ( Test-PathUnder $path $root ) -or ( Get-RefusedReason $path $Config.VhdxDirectory ) ) { return }
		return $path
	}
}

function Get-AgentsEditorOwner ( $Config ) {
	. ( Join-Path $PSScriptRoot 'AgentsWSL.Apply.ps1' )
	$script:DistroName = 'agents'
	return Get-AgentsOwner $Config
}

function Resolve-AgentsLocalEditorFile ( [string] $File, $Config ) {
	if ( -not $Config -or $Config['OpenCodexFilesLocally'] -isnot [bool] -or -not $Config['OpenCodexFilesLocally'] ) { return }

	$owner = Get-AgentsEditorOwner $Config
	$state = Get-AgentsMountState
	if ( $owner.PSObject.Properties['PendingAction'] -or $state.Status -cne 'Verified' -or
		$state.OwnerId -ne $owner.Id -or $state.PolicyHash -ne ( Get-AgentsPolicyHash $Config ) ) { return }

	$location = Get-AgentsEditorFileLocation $owner.Id $File
	$path     = ConvertTo-AgentsEditorFile $location $Config $state
	if ( $path -and [IO.File]::Exists( $path ) ) { return $path }
}

function Set-AgentsNativeEditorFile ( $Info, [string] $File, [string] $Position ) {
	[void] $Info.EnvironmentVariables.Remove( 'VSCODE_IPC_HOOK_CLI' )
	$Info.WorkingDirectory = [IO.Path]::GetDirectoryName( $Info.FileName )
	if ( $Position ) {
		$Info.Arguments = '--goto "{0}{1}"' -f $File, $Position
	} else {
		# Double a drive root's final backslash before the closing quote.
		$Info.Arguments = '"{0}"' -f ( $File -replace '\\$', '\\' )
	}
}

function New-AgentsCodexEditorStartInfo {
	param(
		[Parameter(Mandatory)] $Request,
		$Config,
		[string] $ExecutablePath = ( Get-AgentsSshEditorExecutable 'vscode' ),
		[string] $ProfileDirectory = ( Join-Path $env:LOCALAPPDATA 'AgentsWSL\Native-vscode' ),
		[string] $SshConfigPath,
		[string] $VendorExtensions
	)

	$connection = $Request.hostConfig
	$root       = $Request.remoteWorkspaceRoot
	$file       = $Request.remotePath
	$position   = Get-AgentsEditorLocation $Request.location

	if ( $null -ne $connection -and $connection.kind -isnot [string] ) {
		throw 'Codex supplied an invalid editor host.'
	}

	$info                  = [Diagnostics.ProcessStartInfo]::new()
	$info.FileName         = $ExecutablePath
	$info.UseShellExecute  = $false
	[void] $info.EnvironmentVariables.Remove( 'ELECTRON_RUN_AS_NODE' )

	# An explicitly selected custom editor may also receive ordinary Windows links.
	if ( $null -eq $connection -or $connection.kind -ceq 'local' ) {
		if ( $null -ne $root -or $null -ne $file -or $Request.path -isnot [string] ) {
			throw 'Cannot open a remote path as a Windows file.'
		}
		Set-AgentsNativeEditorFile $info ( Get-FullPathSafe $Request.path ) $position
		return $info
	}

	# Use the host only for identification. Never run the supplied SSH command.
	if ( $connection.kind -cne 'ssh' -or $connection.terminal_command -isnot [array] -or
		$connection.terminal_command.Length -lt 2 -or $connection.terminal_command[-1] -isnot [string] -or
		$connection.terminal_command[-1] -cne 'agentswsl-codex' ) {
		throw 'This editor connection requires the AgentSubSystem Codex SSH host.'
	}
	# Check both ends before resolving even an opt-in Windows file mapping.
	Assert-AgentsSshAllowed $Config 'codex'
	Assert-AgentsSshAllowed $Config 'vscode'

	foreach ( $path in $root, $file ) {
		if ( $null -ne $path -and ( $path -isnot [string] -or $path.Contains( '"' ) ) ) {
			throw 'Codex supplied an invalid Linux path.'
		}
		if ( $null -ne $path ) { [void] ( Get-AgentsWorkspacePath $path ) }
	}

	if ( $null -ne $file ) {
		try {
			$localFile = Resolve-AgentsLocalEditorFile $file $Config
		} catch {
			# If local access cannot be established, use the normal gated SSH route.
			$localFile = $null
		}
		if ( $localFile ) {
			Set-AgentsNativeEditorFile $info $localFile $position
			return $info
		}
	}

	# Windows Electron rejects further arguments after a standalone URI. Keep
	# each URI attached to its flag, as the Windows VS Code CLI does.
	$authority = 'ssh-remote+agentswsl-vscode'
	$target    = ''

	if ( $null -ne $root ) {
		$target += ' --folder-uri=vscode-remote://{0}{1}' -f $authority, ( ConvertTo-AgentsWorkspaceUriPath $root )
	}

	if ( $position ) {
		$target += ' --remote {0} --goto "{1}{2}"' -f $authority, ( Get-AgentsWorkspacePath $file ), $position
	} elseif ( $null -ne $file ) {
		$target += ' --file-uri=vscode-remote://{0}{1}' -f $authority, ( ConvertTo-AgentsWorkspaceUriPath $file )
	} elseif ( $null -eq $root ) {
		throw 'Codex did not supply a remote file or workspace.'
	}

	if ( -not $SshConfigPath ) {
		if ( -not ( Test-AgentsSshClientReady 'vscode' ) ) {
			throw 'Set up the VS Code SSH connection in AgentSubSystem first.'
		}
		$SshConfigPath = Get-AgentsSshConfigPath 'vscode'
	}

	# Validate the managed route on every launch. The resolver is only seeded once.
	$profile  = [IO.Path]::GetFullPath( $ProfileDirectory )
	$settings = @{
		App              = 'vscode'
		SshConfigPath    = $SshConfigPath
		ProfileDirectory = $profile
		ExecutablePath   = $ExecutablePath
		VendorExtensions = $VendorExtensions
		Preferences      = $Config
	}
	Initialize-AgentsSshEditor @settings
	Clear-AgentsEditorOverrides $info
	$info.WorkingDirectory = $profile
	$info.Arguments        = '--user-data-dir "{0}\Data" --extensions-dir "{0}\Extensions"' -f $profile.TrimEnd( '\' )
	$info.Arguments       += $target

	return $info
}
