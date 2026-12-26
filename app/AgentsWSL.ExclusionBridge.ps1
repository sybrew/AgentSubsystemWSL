# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

param( [hashtable] $IndexControl )

function Initialize-AgentsIndex {

	if ( 'AgentsWSLExclusionCache' -as [type] ) { return }
	$windows = Join-Path (Split-Path -Parent $PSScriptRoot) 'windows'
	$files   = @(
		(Join-Path $windows 'AgentsWSL.ExclusionIndex.cs')
		(Join-Path $windows 'AgentsWSL.ExclusionCache.cs')
	)
	Add-Type -Path $files -ErrorAction Stop
}

function Resolve-AgentsIndexRequest ( $Owner, $Request ) {

	# Never treat a path or a glob received from WSL as authority. Only the
	# current Windows policy can supply a directory to open.
	$path    = Get-AgentsConfigPath
	$config  = Import-PowerShellDataFile -LiteralPath $path
	$current = Get-AgentsOwner $config

	if ( $current.Id -ne $Owner.Id -or $current.Token -cne $Owner.Token -or
		-not $config['HiddenGlobs'] -or $Request.globs -isnot [array] -or
		$Request.globs.Count -ne $config.HiddenGlobs.Count ) { throw 'Index policy changed.' }

	for ( $i = 0; $i -lt $Request.globs.Count; ++$i ) {
		if ( $Request.globs[$i] -isnot [string] -or
			-not $Request.globs[$i].Equals( $config.HiddenGlobs[$i], [StringComparison]::Ordinal ) ) {
			throw 'Index patterns changed.'
		}
	}

	$state     = [IO.Path]::GetDirectoryName( $path )
	$directory = Join-Path $state 'ExclusionIndex'
	$selected  = $null

	foreach ( $entry in @((Get-AgentsInboxEntry $config)) + @($config.Folders) ) {
		$root = Get-FullPathSafe $entry.Windows

		if ( (Test-PathUnder $directory $root) -or (Test-PathUnder $root $directory) ) { $directory = '' }
		if ( -not $Request.leaf.Equals( $entry.Mount.Split('/')[-1], [StringComparison]::Ordinal ) ) { continue }

		$source = Get-AgentsMountSource $entry
		if ( -not $Request.source.Equals( $source, [StringComparison]::OrdinalIgnoreCase ) ) { continue }
		if ( $selected -or -not (Test-AgentsVolumeMatch $entry) ) { throw 'The folder identity changed.' }
		$volume = Get-ToolField $entry 'VolumeRoot'

		if ( $volume ) {
			Initialize-AgentsFolderPath
			[AgentsWSL.FolderPath]::VerifyJunction( $source, $volume + $root.Substring(3) )
		} elseif ( -not (Test-AgentsSystemDrive $root) ) {
			throw 'A secondary drive requires a volume binding.'
		}
		$selected = $root
	}

	if ( -not $selected ) { throw 'The requested folder is unavailable.' }
	if ( [IO.File]::GetAttributes( $state ) -band [IO.FileAttributes]::ReparsePoint ) { $directory = '' }

	return @{ Root = $selected; Patterns = [string[]] $config.HiddenGlobs; Directory = $directory }
}

function Get-AgentsIndexResult ( $Owner, $Request, [Threading.CancellationToken] $Cancellation, $Relay ) {

	if ( $Request.id -isnot [string] -or $Request.id -cnotmatch '\A[a-f0-9]{32}\z' -or
		$Request.leaf -isnot [string] -or $Request.source -isnot [string] -or $Request.force -isnot [bool] -or
		$Request.workers -notin (0..16) ) { throw 'Invalid index request.' }

	$selection = Resolve-AgentsIndexRequest $Owner $Request
	$workers   = [Math]::Max( 1, [Math]::Min( 16, [Environment]::ProcessorCount - 2 ) )
	if ( $Request.workers ) { $workers = [Math]::Min( $workers, [int] $Request.workers ) }

	Initialize-AgentsIndex
	$rootId = [AgentsWSLExclusionIndex]::GetRootId( $selection.Root )
	$result = [AgentsWSLExclusionCache]::DiscoverConnected(
		$Relay, $selection.Directory, $selection.Root, $selection.Patterns, $workers, $Request.force, $Cancellation
	)

	# A share can be removed, rebound or replaced during a long scan.
	$current = Resolve-AgentsIndexRequest $Owner $Request
	if ( $current.Root -cne $selection.Root -or $rootId -ne [AgentsWSLExclusionIndex]::GetRootId( $current.Root ) ) {
		throw 'The folder changed during discovery.'
	}
	return $result
}

function Send-AgentsIndexLine ( $Stream, [string] $Line, [Threading.CancellationToken] $Cancellation ) {

	$bytes = [Text.Encoding]::UTF8.GetBytes( $Line + [char]10 )
	if ( $bytes.Length -gt 16MB ) { throw 'Index response is too large.' }
	if ( -not $Stream.WriteAsync( $bytes, 0, $bytes.Length ).Wait( 30000, $Cancellation ) ) {
		throw 'The guest stopped reading.'
	}
	$Stream.Flush()
}

function New-AgentsIndexReply ( $Request, $Result ) {

	$reply = @{ id = $Request.id; matches = $Result.Matches; entries = $Result.Entries }
	if ( $Result.Probes.Length ) {
		# An older guest would silently discard the extra paths. Require
		# explicit support before relying on it to verify links on Linux.
		$capability = $Request.PSObject.Properties['probes']
		if ( -not $capability -or $capability.Value -isnot [bool] -or -not $capability.Value ) {
			throw 'The guest cannot check links separately.'
		}
		$reply.probes = $Result.Probes
	}

	return $reply
}

function Invoke-AgentsIndexBridge ( $Control ) {

	$config = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	if ( -not $config['HiddenGlobs'] ) { return }
	$owner = Get-AgentsOwner $config
	if ( $Control.Id -ne [guid]::Empty -and $Control.Id -ne [guid] $owner.Id ) { return }

	# Only an explicit boot or folder operation may wake a stopped workspace.
	if ( -not $Control.Starting -and -not (Test-AgentsWorkspaceRunning) ) { return }
	$stop = $Control.Stop.Token
	$stop.ThrowIfCancellationRequested()
	$start = New-AgentsProcessStartInfo
	$start.Arguments = '--distribution-id ' + ([guid] $owner.Id).ToString('B') +
		' -u root --cd / --exec /usr/bin/python3 -IB -u -c "' + $script:agentsIndexProgram + '"'
	$start.RedirectStandardOutput = $start.RedirectStandardError = $true
	$start.StandardOutputEncoding = $start.StandardErrorEncoding = [Text.UTF8Encoding]::new( $false )
	$process = Start-AgentsPipeProcess $start

	try {
		$errors = $process.StandardError.ReadToEndAsync()
		$stream = $process.StandardInput.BaseStream
		Send-AgentsIndexLine $stream $owner.Token $stop

		while ( -not $stop.IsCancellationRequested ) {
			$read = $process.StandardOutput.ReadLineAsync()
			$read.Wait( $stop )
			$line = $read.GetAwaiter().GetResult()
			if ( -not $line -or $line.Length -gt 256KB ) { break }

			$request = ConvertFrom-Json -InputObject $line
			try {
				$result = Get-AgentsIndexResult $owner $request $stop $process
				$reply  = New-AgentsIndexReply $request $result
				$Control.LastMethod = $result.Method
			} catch {
				$stop.ThrowIfCancellationRequested()
				$reply = @{ id = $request.id; fallback = $true }
				$Control.LastMethod = 'fallback'
			}
			Send-AgentsIndexLine $stream (ConvertTo-Json -InputObject $reply -Depth 3 -Compress) $stop
		}
	} finally {
		try {
			$process.StandardInput.Close()
			if ( -not $process.WaitForExit( 300 ) ) { $process.Kill() }
		} finally {
			$process.Dispose()
		}
	}
}

function Start-AgentsIndexBridge ( [guid] $Id = [guid]::Empty, [switch] $Starting ) {

	$control = [hashtable]::Synchronized( @{
		Stop     = [Threading.CancellationTokenSource]::new()
		Id       = $Id
		Starting = [bool] $Starting
	} )
	$pipeline = [PowerShell]::Create()

	try {
		$worker = Join-Path $PSScriptRoot 'AgentsWSL.ExclusionBridge.ps1'
		[void] $pipeline.AddCommand( $worker ).AddParameter( 'IndexControl', $control )
		$pending = $pipeline.BeginInvoke()
		return @{ Control = $control; Pipeline = $pipeline; Pending = $pending }
	} catch {
		$pipeline.Dispose()
		$control.Stop.Dispose()
	}
}

function Stop-AgentsIndexBridge ( $Job ) {

	if ( -not $Job ) { return }
	$Job.Control.Stop.Cancel()
	try { [void] $Job.Pipeline.EndInvoke( $Job.Pending ) } catch { }
	$Job.Pipeline.Dispose()
	$Job.Control.Stop.Dispose()
}

# Check the managed identity before accepting requests. Credentials and file
# names travel over private pipes, never through the process command line.
$script:agentsIndexProgram = @'
import os, stat, sys
from pathlib import Path
state = Path('/var/lib/agentswsl')
owner = state / 'owner'
helper = Path('/usr/local/sbin/agentswsl-watch-exclusions')
for path, mode in ((state, stat.S_IFDIR | 0o700), (owner, stat.S_IFREG | 0o600), (helper, stat.S_IFREG | 0o700)):
    info = path.lstat()
    if info.st_uid != 0 or info.st_mode != mode:
        sys.exit(1)
if owner.read_text().strip() != input():
    sys.exit(1)
os.execv(sys.executable, [sys.executable, '-IB', '-u', str(helper), '--broker'])
'@
$script:agentsIndexProgram = $script:agentsIndexProgram.Replace( [string] [char]13, '' )

if ( $IndexControl ) {
	$bridgeSettings = $IndexControl
	$ErrorActionPreference = 'Stop'
	$script:DistroName = 'agents'
	. (Join-Path $PSScriptRoot 'AgentsWSL.Portable.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.Apply.ps1')
	. (Join-Path $PSScriptRoot 'AgentsWSL.WorkspacePower.ps1')
	Invoke-AgentsIndexBridge $bridgeSettings
}
