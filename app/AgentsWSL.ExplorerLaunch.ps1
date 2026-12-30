# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Explorer opens the selected folder without replacing the saved SSH workspace.
. ( Join-Path $PSScriptRoot 'AgentsWSL.Portable.ps1' )
. ( Join-Path $PSScriptRoot 'AgentsWSL.Apply.ps1' )
. ( Join-Path $PSScriptRoot 'AgentsWSL.Diagnostics.ps1' )
. ( Join-Path $PSScriptRoot 'AgentsWSL.SshKeys.ps1' )
. ( Join-Path $PSScriptRoot 'AgentsWSL.NativeIDE.ps1' )
. ( Join-Path $PSScriptRoot 'AgentsWSL.SshEditors.ps1' )
. ( Join-Path $PSScriptRoot 'AgentsWSL.SshCodex.ps1' )
. ( Join-Path $PSScriptRoot 'AgentsWSL.ExplorerShareDialog.ps1' )

function Get-AgentsExplorerWorkspace( $Config, [string] $Folder, [switch] $AllowUnshared ) {

	$selected      = Get-FullPathSafe $Folder
	$inbox         = Get-AgentsInboxEntry $Config
	$source        = ''
	$mount         = ''
	$containsShare = $false

	foreach ( $entry in @( $Config.Folders ) + @( $inbox ) ) {
		if ( -not $entry -or -not $entry.Windows ) { continue }
		$root = Get-FullPathSafe $entry.Windows

		if ( $root.Length -gt $source.Length -and ( Test-PathUnder $selected $root ) ) {
			if ( -not (Test-AgentsVolumeMatch $entry) ) {
				throw 'Reconnect the original drive or remove this share and choose the folder again.'
			}
			$source = $root
			$mount  = $entry.Mount
		} elseif ( Test-PathUnder $root $selected ) {
			$containsShare = $true
		}
	}

	if ( $source -and -not [IO.Directory]::Exists([IO.Path]::GetPathRoot($source)) ) {
		throw 'The drive for this shared folder is offline. AgentSubSystem will mount the folder when its drive is available.'
	}
	$reason = Get-RefusedReason $selected $Config.VhdxDirectory

	if ( $reason ) { throw $reason }

	if ( -not [IO.Directory]::Exists( $selected ) ) {
		throw 'The selected folder no longer exists or cannot be opened.'
	}

	if ( -not $source ) {
		if ( $containsShare ) { throw 'This folder contains a shared folder or the inbox. Choose a separate folder.' }
		if ( $AllowUnshared ) { return }
		throw 'This folder is outside your shared folders.'
	}

	if ( -not ( Test-AgentsLinuxPath $mount ) ) {
		throw 'Open Folder access and check the WSL path for this folder.'
	}
	$relative = $selected.Substring( $source.Length ).TrimStart( '\' ).Replace( '\', '/' )

	return Get-AgentsWorkspacePath ( $mount + '/' + $relative )
}

function Wait-AgentsExplorerAccess( [string] $Path, [string] $Folder, [guid] $OwnerId, [switch] $Share, [switch] $IfReady ) {

	$elapsed = [Diagnostics.Stopwatch]::StartNew()
	$idle    = [Diagnostics.Stopwatch]::new()
	$waiting = $null
	$queued  = Join-Path ([IO.Path]::GetDirectoryName( $Path )) 'queued-folder-policy.sha256'
	# Keep other Explorer launches from starting a mount transaction between
	# our guest probe and the final handoff. The ordinary worker remains free.
	$turn = [Threading.Mutex]::new($false, ((Get-AgentsWorkerMutexName) + '.ExplorerTurn'))
	$locked = $handedOff = $false

	try {
		do {
			if ( $waiting -and $waiting.IsCancelled ) { return }

			if ( -not $locked ) {
				try {
					$locked = $turn.WaitOne(0)
				} catch [Threading.AbandonedMutexException] {
					$locked = $true
				}
			}
			if ( -not $locked -or (Test-AgentsWorkerActive) ) {
				$idle.Reset()
			} else {
				$current = Import-PowerShellDataFile -LiteralPath $Path
				if ( [guid]( Get-AgentsOwner $current ).Id -ne $OwnerId ) {
					throw 'The managed distro changed. Open the folder menu again.'
				}

				$verified = Get-AgentsVerifiedLaunchConfig $current

				if ( $verified ) {
					# Reading an existing share should never look like an active mount update.
					$needsMount = $Share -or ((Get-AgentsExplorerWorkspace $current $Folder -AllowUnshared) -and
						-not (Get-AgentsExplorerWorkspace $verified $Folder -AllowUnshared))
					if ( -not $needsMount ) {
						$handedOff = $true
						return @{ Config = $current; Guard = $null; Turn = $turn }
					}
					$guard = Enter-AgentsWorker -IfAvailable
					if ( $guard ) {
						$handedOff = $true
						return @{ Config = $current; Guard = $guard; Turn = $turn }
					}
					$idle.Reset()
				} else {
					# Home may be between two queued workers. Leave the mutex free for its next timer tick.
					$idle.Start()
					$state = Get-AgentsMountState
					if ( $idle.Elapsed.TotalSeconds -ge 5 -or ($state.Status -eq 'Failed' -and -not [IO.File]::Exists( $queued )) ) {
						if ( $state.Status -in 'Failed', 'Pending' ) {
							throw 'The last folder check did not finish successfully. On Folder access, choose Retry folder check, then open the folder again.'
						}
						throw 'The saved folder settings need verification. On Folder access, choose Verify changes, then open the folder again.'
					}
				}
			}

			if ( $IfReady ) { return }
			if ( -not $waiting ) { $waiting = Start-AgentsExplorerShareProgress -Folder $Folder -Waiting }
			Start-Sleep -Milliseconds 400
		} while ( $elapsed.Elapsed.TotalHours -lt 4 )

		throw 'The current folder check is taking too long. Review its status on Folder access, then open the folder again.'
	} finally {
		if ( -not $handedOff ) {
			if ( $locked ) { $turn.ReleaseMutex() }
			$turn.Dispose()
		}
		if ( $waiting ) { $waiting.Dispose() }
	}
}

function Mount-AgentsExplorerFolder( $Requested, $Verified, [string] $Folder, [guid] $OwnerId ) {

	# A queued request may be for a subdirectory of the selected mount.
	$entry = @($Requested.Folders | Where-Object { Test-PathUnder $Folder (Get-FullPathSafe $_.Windows) })
	if ( $entry.Count -ne 1 ) { throw 'The selected share changed. Open the folder menu again.' }
	$hash = Get-AgentsPolicyHash $Requested
	$options = @{ ExpectedPolicyHash = $hash; ExpectedOwnerId = $OwnerId }

	if ( @($Requested.Folders).Count -gt (@($Verified.Folders).Count + 1) ) {
		$options.PriorityMount = $entry[0].Mount
	}
	try {
		Invoke-AgentsMounts @options | Out-Null
	} catch {
		if ( $_.Exception.Data['WslExitCode'] -eq 78 ) {
			$_.Exception.Data['DeferredShare'] = $entry[0]
		}
		throw
	}
	$current  = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	$verified = Get-AgentsVerifiedLaunchConfig $current

	if ( -not $verified -or ( Get-AgentsPolicyHash $current ) -cne $hash -or
		[guid]( Get-AgentsOwner $current ).Id -ne $OwnerId -or
		( Get-AgentsExplorerWorkspace $verified $Folder -AllowUnshared ) -cne ( Get-AgentsExplorerWorkspace $Requested $Folder ) ) {
		throw 'Folder access changed during verification. Review the current setting on Folder access and try again.'
	}
	return $verified
}

function Add-AgentsExplorerShare( [string] $Path, [string] $Folder, [string] $Access, [guid] $OwnerId, $ApprovedConfig ) {

	if ( $Access -cnotin @( 'read-only', 'read-write' ) ) { throw 'Choose read-only or read-write access.' }

	# Explorer owns the worker mutex here. Folder access may still edit the saved settings.
	$revision = Get-AgentsConfigRevision $Path
	$previous = Import-PowerShellDataFile -LiteralPath $Path

	$verified = Get-AgentsVerifiedLaunchConfig $previous
	if ( -not $verified -or [guid]( Get-AgentsOwner $previous ).Id -ne $OwnerId ) {
		throw 'Folder access changed. Wait for the current settings to be verified and try again.'
	}
	$existing = Get-AgentsExplorerWorkspace $previous $Folder -AllowUnshared

	if ( $existing ) {
		foreach ( $entry in $previous.Folders ) {
			if ( ( Get-FullPathSafe $entry.Windows ) -eq $Folder -and $entry.Access -ceq $Access ) {
				if ( Get-AgentsExplorerWorkspace $verified $Folder -AllowUnshared ) { return $verified }
				return Mount-AgentsExplorerFolder $previous $verified $Folder $OwnerId
			}
		}
		throw 'This folder was shared with different settings while the dialog was open. Review it on Folder access.'
	}
	if ( ( Get-AgentsPolicyHash $previous ) -cne ( Get-AgentsPolicyHash $ApprovedConfig ) -and
		-not ( Test-AgentsOnlyAddedFolders $ApprovedConfig $previous ) ) {
		throw 'Folder access changed after you chose to share. Open the folder menu again to confirm the new settings.'
	}
	$next         = $previous.Clone()
	$mount        = Get-MountName $Folder $next.Folders
	$next.Folders = @( $next.Folders ) + @( @{ Windows = $Folder; Mount = $mount; Access = $Access } )
	Set-AgentsDriveBinding $next.Folders[-1]
	$validation   = Test-SandboxConfig $next -PickerSelectionCount 1 -AllowOfflineSavedFolders

	if ( $validation.Errors.Count ) { throw ( $validation.Errors -join [Environment]::NewLine ) }

	$queued = ( Get-AgentsPolicyHash $previous ) -cne ( Get-AgentsPolicyHash $verified )
	$saved  = Save-SandboxConfig $next $Path -ExpectedHash $revision -PassThru -QueuePolicy:$queued

	try {
		return Mount-AgentsExplorerFolder $next $verified $Folder $OwnerId
	} catch {
		if ( $_.Exception.Data['DeferredShare'] ) { throw }
		$reason   = $_.Exception.Message
		$restored = $false

		if ( $_.Exception.Data['WslExitCode'] -eq 76 -and ( Get-AgentsConfigRevision $Path ) -ceq $saved -and ( Test-AgentsLaunchPolicy $verified ) ) {
			# Retain the operator's request for the explicit helper upgrade.
			throw 'The folder is saved and waiting for updated WSL folder helpers. On Folder access, choose Verify changes to restart agents, then open the folder again.'
		}

		# Restore the request only when the old permissions are effective and our
		# write is still current. Preserve newer edits and incomplete recovery.
		if ( Test-AgentsLaunchPolicy $verified ) {
			try {
				Save-SandboxConfig $previous $Path -ExpectedHash $saved -QueuePolicy:$queued
				$restored = $true
			} catch { }
		}

		if ( $restored ) { throw "The app did not open. The previous folder settings were restored. $reason" }
		throw "The app did not open. Review requested and verified access on Folder access. $reason"
	}
}

function Open-AgentsDeferredExplorerFolder( $App, $Folder, $Share, $Owner ) {

	# A more recent UI edit interrupted private staging. Wait without a priority
	# reservation so the folder worker can apply that edit and resume this share.
	$path     = Get-AgentsConfigPath
	$queued   = Join-Path ([IO.Path]::GetDirectoryName($path)) 'queued-folder-policy.sha256'
	$elapsed  = [Diagnostics.Stopwatch]::StartNew()
	$idle     = [Diagnostics.Stopwatch]::new()
	$progress = Start-AgentsExplorerShareProgress -Folder $Folder -Waiting

	try {
		if ( $progress ) { $progress.SetStatus('Waiting for updated folder access...') }

		do {
			if ( $progress -and $progress.IsCancelled ) { return }
			$current = Import-PowerShellDataFile -LiteralPath $path
			$row = @($current.Folders | Where-Object Mount -CEQ $Share.Mount)
			if ( [guid](Get-AgentsOwner $current).Id -ne $Owner -or $row.Count -ne 1 -or
				$row[0].Windows -ine $Share.Windows -or $row[0].Access -cne $Share.Access ) {
				throw 'Access for this folder changed. Open its folder menu again to use the new setting.'
			}
			$effective = Get-AgentsVerifiedLaunchConfig $current
			if ( $effective -and (Get-AgentsExplorerWorkspace $effective $Folder -AllowUnshared) ) {
				$priority = New-AgentsExplorerPriority
				$ready = $null

				try {
					$ready = Wait-AgentsExplorerAccess $path $Folder $Owner -IfReady
					# A concurrent change can invalidate the receipt while acquiring the turn.
					if ( $ready -and -not $ready.Guard -and (Get-AgentsPolicyHash $ready.Config) -ceq (Get-AgentsPolicyHash $current) ) {
						if ( $progress ) { $progress.SetStatus('Opening the app...') }
						Invoke-AgentsExplorerApp $App $Folder (Get-AgentsExplorerWorkspace $effective $Folder) $effective $Owner
						return
					}
				} finally {
					if ( $ready -and $ready.Guard ) { $ready.Guard.ReleaseMutex(); $ready.Guard.Dispose() }
					if ( $ready ) { $ready.Turn.ReleaseMutex(); $ready.Turn.Dispose() }
					$priority.Dispose()
				}
			}
			if ( (Test-AgentsWorkerActive) -or (Test-AgentsQueuedPolicy $queued (Get-AgentsPolicyHash $current)) ) {
				$idle.Reset()
			} else {
				$idle.Start()
				if ( $idle.Elapsed.TotalSeconds -ge 5 ) { throw 'Folder verification stopped. Review the current setting on Folder access.' }
			}
			Start-Sleep -Milliseconds 400
		} while ( $elapsed.Elapsed.TotalHours -lt 4 )
		throw 'Folder access is still pending. Review its status on Folder access.'
	} finally {
		if ( $progress ) { $progress.Dispose() }
	}
}

function Invoke-AgentsExplorerLaunch( [string] $App, [string] $Folder ) {

	$script:DistroName = 'agents'
	$script:WorkPrefix = '/work'
	$ssh = $App -cin @( 'ssh:antigravity', 'ssh:codex', 'ssh:claude', 'ssh:grok-build', 'ssh:vscode' )

	if ( -not $ssh -and $App -cnotin @( 'grok', 'codex', 'agy', 'claude', 'opencode', 'bash' ) ) {
		throw 'Unknown Explorer command. Open Home to review the folder menu.'
	}
	$path          = Get-AgentsConfigPath
	$script:LogDir = [IO.Path]::GetDirectoryName( $path )
	$config        = Import-PowerShellDataFile -LiteralPath $path
	if ( $ssh ) { Assert-AgentsSshAllowed $config $App.Substring( 4 ) }
	$Folder        = Get-FullPathSafe $Folder
	$folderPath    = Get-AgentsExplorerWorkspace $config $Folder -AllowUnshared

	$owner  = [guid]( Get-AgentsOwner $config ).Id
	$access = $null

	# The saved request determines whether to show the sharing dialog, even if
	# the last verified mount still includes a folder that was just removed.
	if ( -not $folderPath ) {
		$access = Show-AgentsExplorerShareDialog -App $App -Folder $Folder
		if ( -not $access ) { return }
		$approvedConfig = Import-PowerShellDataFile -LiteralPath $path
	}

	if ( $ssh ) {
		$editor = $App.Substring( 4 )

		if ( -not ( Test-AgentsSshClientReady $editor ) ) {
			throw 'This SSH connection needs setup. Open Home and refresh the app list.'
		}
	}
	$progress         = $null
	$ready            = $null
	$deferred         = $null
	$previousProgress = $script:mountProgressChanged
	$priority         = New-AgentsExplorerPriority

	try {
		$ready = Wait-AgentsExplorerAccess $path $Folder $owner -Share:([bool] $access)
		if ( -not $ready ) { return }

		if ( $ready.Guard ) {
			try {
				$progress = Start-AgentsExplorerShareProgress -Folder $Folder
				if ( $progress ) {
					$script:mountProgressChanged = [Action[string]]{ param($message) [void]$progress.SetStatus( $message ) }.GetNewClosure()
				}
				if ( $access ) {
					if ( $ssh ) { Assert-AgentsSshAllowed (Import-PowerShellDataFile -LiteralPath $path) $editor }
					$config = Add-AgentsExplorerShare $path $Folder $access $owner $approvedConfig
				} else {
					$current = Import-PowerShellDataFile -LiteralPath $path
					$verified = Get-AgentsVerifiedLaunchConfig $current

					if ( -not $verified -or [guid](Get-AgentsOwner $current).Id -ne $owner -or
						(Get-AgentsPolicyHash $current) -cne (Get-AgentsPolicyHash $config) -or
						(Get-AgentsExplorerWorkspace $current $Folder -AllowUnshared) -cne $folderPath ) {
						throw 'Folder access changed while the app was waiting. Open the folder menu again to use the current setting.'
					}
					$config = Mount-AgentsExplorerFolder $current $verified $Folder $owner
				}
				$folderPath = Get-AgentsExplorerWorkspace $config $Folder
				if ( $progress ) { [void]$progress.SetStatus( 'Opening the app...' ) }
			} finally {
				$ready.Guard.ReleaseMutex()
				$ready.Guard.Dispose()
			}
		} else {
			$current  = $ready.Config
			$selected = Get-AgentsExplorerWorkspace $current $Folder -AllowUnshared
			if ( -not $selected ) {
				throw 'This folder was removed from Folder access. Open its folder menu again to choose whether to share it.'
			}
			if ( ( Get-AgentsPolicyHash $current ) -cne ( Get-AgentsPolicyHash $config ) -or $selected -cne $folderPath ) {
				throw 'Folder access changed while the app was waiting. Open the folder menu again to use the current setting.'
			}
			$config = Get-AgentsVerifiedLaunchConfig $current
			if ( -not $config -or (Get-AgentsExplorerWorkspace $config $Folder -AllowUnshared) -cne $folderPath ) {
				throw 'Folder access changed while the app was waiting. Open the folder menu again to use the current setting.'
			}
		}

		try {
			Invoke-AgentsExplorerApp $App $Folder $folderPath $config $owner
		} catch {
			if ( $access ) {
				$reason = $_.Exception.Message
				$shared = $false

				try {
					$current = Import-PowerShellDataFile -LiteralPath $path
					$shared  = -not ( Test-AgentsWorkerActive ) -and ( Test-AgentsLaunchPolicy $current ) -and
						[guid]( Get-AgentsOwner $current ).Id -eq $owner -and
						( Get-AgentsPolicyHash $current ) -ceq ( Get-AgentsPolicyHash $config )
				} catch { }

				if ( $shared ) { throw "The folder is shared as $access, but the app could not open. $reason" }
				throw $reason
			}
			throw
		}
	} catch {
		$deferred = $_.Exception.Data['DeferredShare']
		if ( -not $deferred ) { throw }
	} finally {
		$script:mountProgressChanged = $previousProgress
		if ( $ready ) {
			$ready.Turn.ReleaseMutex()
			$ready.Turn.Dispose()
		}
		$priority.Dispose()
		if ( $progress ) { $progress.Dispose() }
	}
	if ( $deferred ) { Open-AgentsDeferredExplorerFolder $App $Folder $deferred $owner }
}

function Get-AgentsExplorerHandoff( [string] $App, [string] $Folder, [string] $FolderPath, [string] $Hash, [guid] $Owner ) {

	$requested = Import-PowerShellDataFile -LiteralPath ( Get-AgentsConfigPath )
	$config = Get-AgentsVerifiedLaunchConfig $requested

	if ( ( Test-AgentsWorkerActive ) -or -not $config -or
		( Get-AgentsPolicyHash $config ) -cne $Hash -or [guid]( Get-AgentsOwner $config ).Id -ne $Owner -or
		( Get-AgentsExplorerWorkspace $config $Folder ) -cne $FolderPath ) {
		throw 'Folder access changed while the app was opening. Try the folder menu again.'
	}

	if ( $App.StartsWith( 'ssh:', [StringComparison]::Ordinal ) ) {
		Assert-AgentsSshAllowed $requested $App.Substring( 4 )
	}
	return $config
}

function Invoke-AgentsExplorerApp( [string] $App, [string] $Folder, [string] $FolderPath, $Config, [guid] $Owner ) {

	$hash = Get-AgentsPolicyHash $Config
	$wsl  = Join-Path ( [Environment]::SystemDirectory ) 'wsl.exe'
	$ssh  = $App.StartsWith( 'ssh:', [StringComparison]::Ordinal )

	# Change directory inside the guest, after its verified mounts are ready.
	# The Windows selection has already been validated and cannot contain a quote.
	$arguments = '--distribution-id {0:B} -u agent --cd / --exec /usr/local/bin/agentswsl-launch /usr/bin/env --chdir "{1}"' -f $owner, $folderPath

	if ( $ssh ) {
		[void]( Invoke-AgentsSshTool $wsl ( $arguments + ' /usr/bin/true' ) '' 14445 )
	} else {
		$probe  = $arguments + ' ' + ( Get-AgentsInventoryArguments )
		$lookup = ConvertTo-Json -InputObject @( $App ) -Compress
		$found  = ( Invoke-AgentsSshTool $wsl $probe $lookup 14445 ) | ConvertFrom-Json

		if ( $App -cnotin @( $found.available ) ) {
			throw 'This app is no longer available in agents. Open Home and refresh the app list.'
		}
	}

	# A cold boot can take time. Recheck the selection, owner and policy at handoff.
	$config = Get-AgentsExplorerHandoff $App $Folder $FolderPath $hash $Owner
	if ( $App -ceq 'ssh:vscode' ) {
		# Explorer can be the first launch, with no tray running. VS Code
		# stores these settings on the remote host, outside the selected folder.
		. ( Join-Path $PSScriptRoot 'AgentsWSL.Workspaces.ps1' )
		$plan = @{
			defaultEditor = $true
			launcher      = 'vscode'
			writeRoots    = @( Get-AgentsWriteRoots $config )
			permissions   = @{}
		}
		[void]( Invoke-AgentsWorkspaceHelper ( Get-AgentsOwner $config ) $plan )
		$config = Get-AgentsExplorerHandoff $App $Folder $FolderPath $hash $Owner
	}

	if ( $ssh ) {
		Invoke-AgentsEditorLaunch $App.Substring( 4 ) $config $folderPath
		return
	}
	$arguments += if ( $App -ceq 'bash' ) { ' /bin/bash -l' } else { Get-AgentsGuestAppArguments $App }

	Start-AgentsWslTerminal $arguments -DirectClient $App
}

if ( $MyInvocation.InvocationName -ne '.' ) {
	$ErrorActionPreference = 'Stop'
	$app                   = $env:AgentsWSL_ExplorerApp
	$selected              = $env:AgentsWSL_ExplorerFolder
	[Environment]::SetEnvironmentVariable( 'AgentsWSL_ExplorerApp', $null )
	[Environment]::SetEnvironmentVariable( 'AgentsWSL_ExplorerFolder', $null )

	try {
		Invoke-AgentsExplorerLaunch $app $selected
	} catch {
		$message   = $_.Exception.Message
		$reference = Write-AgentsDiagnostic -Operation 'Explorer launch' -Failure $_ -Directory ( Join-Path $env:LOCALAPPDATA 'AgentsWSL' )
		$message   = Format-AgentsDiagnosticMessage $message $reference
		Add-Type -AssemblyName System.Windows.Forms
		[void][Windows.Forms.MessageBox]::Show( $message, 'Open with AgentSubSystem', 'OK', 'Information' )
		exit 1
	}
}
