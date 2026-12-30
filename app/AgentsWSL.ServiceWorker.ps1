# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

param(
	[Parameter(Mandatory)][ValidateSet('Refresh', 'Enable', 'Disable', 'Install', 'Create', 'Start', 'Stop', 'Keep', 'Export',
		'Preview', 'Inspect', 'Purge', 'PurgeInactive')][string] $Action,
	[string] $Request = 'e30=',
	[string] $Destination,
	[hashtable] $Reader
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentsWSL.Portable.ps1')
. (Join-Path $PSScriptRoot 'AgentsWSL.Apply.ps1')
$script:DistroName = 'agents'

function Get-AgentsServiceBundle {
	$guest = Join-Path (Split-Path -Parent $PSScriptRoot) 'guest'
	$files = @{}

	foreach ( $file in 'ass_services.py', 'ass_runtime.py', 'install-services.sh' ) {
		$files[$file] = [IO.File]::ReadAllText((Join-Path $guest $file)).Replace([string][char]13, '')
	}
	$hash = [Security.Cryptography.SHA256]::Create()

	try {
		$text = $files['ass_services.py'] + $files['ass_runtime.py'] + $files['install-services.sh']
		$bytes = $hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))
		$files.Version = [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
	} finally {
		$hash.Dispose()
	}

	return $files
}

function Get-AgentsServiceSelection ( [string] $Encoded ) {
	$json = [Text.UTF8Encoding]::new( $false, $true ).GetString( [Convert]::FromBase64String( $Encoded ) )
	$options = $json | ConvertFrom-Json
	$names = 'mysql', 'php', 'nginx', 'redis', 'phpmyadmin'
	$selection = @{ Tools = ''; Remove = ''; Affected = '-' }

	foreach ( $field in 'Tools', 'Remove' ) {
		if ( $field -eq 'Remove' -and -not $options.PSObject.Properties[$field] ) { continue }
		if ( $options.$field -isnot [array] ) { throw 'Expected a server tool selection.' }
		foreach ( $tool in $options.$field ) {
			if ( $tool -isnot [string] -or $tool -cnotin $names ) { throw 'Unknown server tool.' }
		}

		# Construct the privileged selection only from known constants.
		$selection[$field] = ( $names | Where-Object { $_ -cin $options.$field } ) -join ','
	}

	if ( $selection.Remove ) {
		if ( $options.Affected -isnot [array] ) { throw 'Review the affected environments.' }
		foreach ( $key in $options.Affected ) {
			if ( $key -isnot [string] -or $key -cnotmatch '\A[0-9a-f]{16}\z' ) { throw 'Invalid environment ID.' }
		}
		if ( $options.Affected.Count ) { $selection.Affected = $options.Affected -join ',' }
	} elseif ( -not $selection.Tools -and -not ( $options.PSObject.Properties['Maintenance'] -and
		$options.Maintenance -is [bool] -and $options.Maintenance ) ) {
		throw 'Select server tools first.'
	}

	return $selection
}

function Install-AgentsServices ( $Bundle, [guid] $Id ) {
	$selection = Get-AgentsServiceSelection $Request
	# The installer handles trusted package files and validated tool and session IDs.
	# Only the unprivileged workspace controller reads site metadata.
	$commands = @(
		'set -euo pipefail'
		'export PATH=/usr/sbin:/usr/bin:/sbin:/bin'
		'launcher=/usr/local/bin/agents-services'
		'if [[ -e "$launcher" || -L "$launcher" ]]; then'
		'  [[ -f "$launcher" && ! -L "$launcher" && -O "$launcher" ]] && grep -Fxq "# AgentSubSystem services" "$launcher" || exit 1'
		'fi'
		'stage=$(mktemp -d /tmp/agents-services.XXXXXXXX)'
		'trap ''rm -f -- "$stage/ass_runtime.py" "$stage/ass_services.py" "$stage/entry"; rmdir -- "$stage"'' EXIT'
		'export AGENTS_SERVER_STAGE="$stage"'
		"export AGENTS_SERVER_TOOLS=$($selection.Tools)"
		"export AGENTS_SERVER_REMOVE=$($selection.Remove)"
		"export AGENTS_SERVER_AFFECTED=$($selection.Affected)"
		'umask 022'
	)

	foreach ( $file in 'ass_services.py', 'ass_runtime.py' ) {
		$encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Bundle[$file]))
		$commands += 'echo ' + $encoded + ' | base64 -d > "$stage/' + $file + '"'
	}
	$commands += @(
		'chmod 755 "$stage"'
		$Bundle['install-services.sh']
		'cd /opt/agentswsl-services'
		'for name in ass_runtime.py ass_services.py; do mv -fT "$stage/$name" "$name"; done'
		'cat > "$stage/entry" <<''ENTRY'''
		'#!/bin/sh'
		'# AgentSubSystem services'
		('# ' + $Bundle.Version)
		'exec /usr/bin/python3 -IB /opt/agentswsl-services/ass_services.py "$@"'
		'ENTRY'
		'chmod 755 "$stage/entry"'
		'mv -fT "$stage/entry" "$launcher"'
	)
	Invoke-WslRoot ($commands -join [char]10) -RegistrationId $Id -TimeoutSeconds 900
}

function Set-AgentsServerAvailability ( [guid] $Id, [bool] $Enabled, $Bundle ) {

	# Keep the switch outside tool generations so updates cannot reset it.
	# Only the fixed marker needs privilege. Environment data belongs to agent.
	$commands = @(
		'set -euo pipefail'
		'export PATH=/usr/sbin:/usr/bin:/sbin:/bin'
		'base=/opt/agentswsl-services'
		'if [[ ! -e "$base" ]]; then mkdir -m 755 "$base"; fi'
		'[[ -d "$base" && ! -L "$base" && -O "$base" ]]'
		'(( (8#$(stat -c %a "$base") & 022) == 0 ))'
		'cd "$base"'
		'[[ ! -L .disabled && ( ! -e .disabled || ( -f .disabled && -O .disabled ) ) ]]'
		'if [[ -e current || -L current ]]; then'
		( '  grep -Fxq ''# ' + $Bundle.Version + ''' /usr/local/bin/agents-services' )
		'  test -f ass_services.py && test -f ass_runtime.py || exit 1'
		'fi'
	)

	if ( $Enabled ) {
		$commands += 'rm -f -- .disabled'
	} else {
		$commands += @(
			'if [[ ! -e .disabled ]]; then ( set -C; umask 022; : > .disabled ); fi'
			'if [[ -e current ]]; then'
			'  runuser -u agent -- /usr/bin/python3 -IB /opt/agentswsl-services/ass_services.py _stop_all </dev/null'
			'fi'
		)
	}

	Invoke-WslRoot ( $commands -join [char]10 ) -RegistrationId $Id -TimeoutSeconds 360
}

function Read-AgentsServiceMonitor ( $Process, $Channel ) {

	# Consume one line at a time, keeping only the newest complete snapshot.
	# A heartbeat also arrives while an installer or environment change holds the lock.
	$stop = $Channel.Stop.Token

	while ( -not $stop.IsCancellationRequested ) {
		$pending = $Process.StandardOutput.ReadLineAsync()
		if ( -not $pending.Wait( 15000, $stop ) ) { throw 'Server monitor stopped responding.' }

		$line = $pending.GetAwaiter().GetResult()
		if ( $null -eq $line ) { return }
		if ( -not $line ) { continue }

		# Before Python starts, the tool probe may return a generation
		# name or the disabled marker without a trailing newline.
		if ( -not $line.StartsWith( '{' ) ) { return $line }
		$Channel.Latest = $line
	}
}

function Invoke-AgentsServiceRequest ( [guid] $Id, $Bundle, $Channel ) {
	$operation = if ( $Action -in 'Install', 'Enable', 'Disable' ) { 'Refresh' } else { $Action }
	$utf8      = [Text.UTF8Encoding]::new($false, $true)
	$options   = $utf8.GetString([Convert]::FromBase64String($Request)) | ConvertFrom-Json
	$json      = @{ Action = $operation; Options = $options } | ConvertTo-Json -Compress -Depth 5
	$inputData = $utf8.GetBytes($json)
	$start     = New-AgentsProcessStartInfo
	$watch     = $Channel -and $Channel.Watch
	$command   = 'cd / && exec /usr/local/bin/agents-services _request'

	if ( $watch ) {
		$path    = Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\service-monitor.py'
		$source  = [Convert]::ToBase64String( [IO.File]::ReadAllBytes( $path ) )
		$command = "cd / && exec /usr/bin/python3 -IBu -c 'import sys,base64;exec(base64.b64decode(sys.argv[1]))' $source"
	}
	# Legacy installations predate the tool list and contain all five tools.
	# Report them even when the launcher itself needs to be updated.
	$probe = @(
		'policy() { test ! -e /opt/agentswsl-services/.disabled || printf off:; }'
		'cd /opt/agentswsl-services/current || { policy; exit 78; }'
		'generation() { policy; readlink /opt/agentswsl-services/current | cut -d- -f3; }'
		'update() { generation; exit 79; }'
		'repair() { generation; exit 80; }'
		'test -x /usr/local/bin/agents-services || { test -x /usr/local/bin/ass-services && update; repair; }'
		( 'grep -Fxq ''# ' + $Bundle.Version + ''' /usr/local/bin/agents-services || update' )
		'test -s .tools && test -f ../ass_services.py && test -f ../ass_runtime.py || repair'
		'if grep -qw mysql .tools; then test -x bin/mysql && test -x bin/mysqld && test -x bin/mysqldump || repair; fi'
		'if grep -qw nginx .tools; then test -x bin/nginx || repair; fi'
		'if grep -qw redis .tools; then test -x bin/redis-server && test -x bin/redis-cli || repair; fi'
		'if grep -qw phpmyadmin .tools; then test -f usr/share/phpmyadmin/index.php || repair; fi'
		( 'if grep -qw php .tools; then test -x bin/php && test -x bin/php-fpm && test ! -L /usr/local/bin/agents-php' +
			' && test -f /usr/local/bin/agents-php && test -x /usr/local/bin/agents-php' +
			' && grep -Fxq ''# AgentSubSystem PHP CLI'' /usr/local/bin/agents-php || repair; fi' )
		$command
	)
	$start.Arguments = '--distribution-id ' + $Id.ToString('B') + ' -u agent --cd / --exec ' +
		'/bin/sh -c "' + ( $probe -join '; ' ) + '"'
	$start.RedirectStandardOutput = $start.RedirectStandardError = $true
	$start.StandardOutputEncoding = $utf8
	$process = Start-AgentsPipeProcess $start
	$file = $temporary = $null

	try {
		$errors = $process.StandardError.ReadToEndAsync()
		if ( $operation -eq 'Export' ) {
			$target = $utf8.GetString([Convert]::FromBase64String($Destination))
			if ( [IO.Path]::GetExtension($target) -ine '.sql' -or [IO.File]::Exists($target) ) {
				throw 'Choose a new SQL file.'
			}
			$path = Join-Path ([IO.Path]::GetDirectoryName($target)) ([IO.Path]::GetRandomFileName())
			$file = [IO.File]::Open($path, 'CreateNew', 'Write', 'None')
			$temporary = $path
			$reader = $process.StandardOutput.BaseStream.CopyToAsync($file)
		} elseif ( -not $watch ) {
			$reader = $process.StandardOutput.ReadToEndAsync()
		}
		if ( $watch ) {
			$jsonResult = [string] ( Read-AgentsServiceMonitor $process $Channel )
			if ( $Channel.Stop.IsCancellationRequested ) { return }
		} else {
			$send = $process.StandardInput.BaseStream.WriteAsync($inputData, 0, $inputData.Length)
			if ( -not $send.Wait(30000) ) { throw 'WSL did not respond.' }
		}
		$process.StandardInput.Close()
		$timeout = if ( $watch ) { 3000 } else { 360000 }
		if ( -not $process.WaitForExit($timeout) ) { throw 'Service operation timed out.' }
		if ( -not $watch ) { $jsonResult = $reader.GetAwaiter().GetResult() }
		if ( $process.ExitCode -in 78, 79, 80 -and $operation -eq 'Refresh' ) {
			$tools = @()
			if ( $process.ExitCode -in 79, 80 ) {
				$known = 'mysql', 'php', 'nginx', 'redis', 'phpmyadmin'
				$generation = $jsonResult.Trim() -creplace '^off:', ''
				$tools = if ( $generation -cmatch '^[0-9a-f]{8}$' ) {
					$known
				} else {
					$known | Where-Object { $_ -cin $generation.Split( ',' ) }
				}
				$tools = @( $tools | Where-Object { $_ } )
			}
			return @{
				ServersEnabled = -not $jsonResult.StartsWith( 'off:' )
				NeedsInstall   = $true
				NeedsUpdate    = $process.ExitCode -eq 79
				NeedsRepair    = $process.ExitCode -eq 80
				Tools          = $tools
				Rows           = @()
			} | ConvertTo-Json -Compress
		}
		if ( $process.ExitCode -in 75, 76 -and $operation -in 'Create', 'Start', 'Inspect' ) {
			# Pass only a known error code across the Windows boundary.
			return @{ MemoryError = $process.ExitCode } | ConvertTo-Json -Compress
		}
		if ( $watch -or $process.ExitCode ) { throw 'The service request failed.' }

		if ( $file ) {
			if ( -not $file.Length ) { throw 'Empty database export.' }
			$file.Dispose()
			[IO.File]::Move($temporary, $target)
			$temporary = $null
			return '{}'
		}
		return $jsonResult
	} finally {
		if ( $watch ) {
			try { $process.StandardInput.Close() } catch [IO.IOException] { }
		}
		if ( -not $process.HasExited ) { $process.Kill() }
		$process.Dispose()
		if ( $file ) { $file.Dispose() }
		if ( $temporary ) { [IO.File]::Delete($temporary) }
	}
}

$guard = $null
try {
	if ( $Action -in 'Install', 'Enable', 'Disable' ) { $guard = Enter-AgentsWorker }
	$config = Import-PowerShellDataFile -LiteralPath (Get-AgentsConfigPath)
	$owner  = Get-AgentsOwner $config
	$id     = [guid] $owner.Id
	if ( $Reader -and $Reader.Watch ) {
		# The UI's last observation may predate a shutdown outside the app.
		. (Join-Path $PSScriptRoot 'AgentsWSL.WorkspacePower.ps1')
		if ( -not (Test-AgentsWorkspaceRunning) -or $Reader.Stop.IsCancellationRequested ) { return }
	}
	Invoke-AgentsGuest ownership @($owner.Token) -RegistrationId $id -TimeoutSeconds 30
	if ( $Reader -and $Reader.Stop.IsCancellationRequested ) { return }
	$bundle = Get-AgentsServiceBundle
	if ( $Action -eq 'Install' ) { Install-AgentsServices $bundle $id }
	if ( $Action -in 'Enable', 'Disable' ) { Set-AgentsServerAvailability $id ( $Action -eq 'Enable' ) $bundle }
	$result = Invoke-AgentsServiceRequest $id $bundle $Reader
	if ( $Reader ) { return $result }
	[Console]::Out.WriteLine([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($result)))
} catch {
	# Never forward guest stderr, SQL or inspection credentials to diagnostics.
	if ( $Reader ) {
		if ( $Reader.Stop.IsCancellationRequested ) { return }
		throw 'Could not load server inventory.'
	}
	[Console]::Error.WriteLine("Servers $Action failed (HRESULT $($_.Exception.HResult)).")
	exit 1
} finally {
	if ( $guard ) {
		$guard.ReleaseMutex()
		$guard.Dispose()
	}
}
