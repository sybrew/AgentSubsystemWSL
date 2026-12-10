# Opt-in Windows PowerShell 5.1 live test. The Linux profiles, display windows
# and terminal sessions belong to the test and disappear when each sandbox exits.
param([string]$AppDirectory,
	  [ValidateRange(1, 14400)][int]$ReadinessTimeoutSeconds = 180,
	  [ValidateSet('Home', 'Tray')][string]$Surface = 'Home')
$ErrorActionPreference = 'Stop'

if ( -not $AppDirectory ) {
	$AppDirectory = Split-Path -Parent $PSScriptRoot
}
Set-StrictMode -Version 2

if ( [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA' ) {
	throw 'Run this test with Windows PowerShell -STA.'
}
$app               = (Get-Item -LiteralPath $AppDirectory).FullName
$script:DistroName = 'agents'
$script:WorkPrefix = '/work'
$script:LogDir     = Join-Path $env:LOCALAPPDATA 'AgentsWSL'
. (Join-Path $app 'app\AgentsWSL.Portable.ps1')
. (Join-Path $app 'app\AgentsWSL.Apply.ps1')
. (Join-Path $app 'app\AgentsWSL.Window.ps1')
$script:configPath   = Get-AgentsConfigPath
$script:config       = Read-UiConfig
$script:mountState   = Get-AgentsMountState
$script:mountBusy    = $false
$script:mountProcess = $null

if ( -not (Test-UiCanLaunch) ) {
	throw 'The verified folder policy does not allow launching apps.'
}
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$nativeFiles = 'AgentsWSL.FolderDialog.cs', 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs', 'AgentsWSL.ResourceCharts.cs', 'AgentsWSL.StatusRow.cs', 'AgentsWSL.TelemetryReader.cs', 'AgentsWSL.WindowPlacement.cs'
Add-Type -Path @($nativeFiles | ForEach-Object { Join-Path (Join-Path $app 'windows') $_ }) -ReferencedAssemblies @('System.Windows.Forms.dll', 'System.Drawing.dll', 'System.dll', 'Accessibility.dll')
$script:uiFont   = [Drawing.SystemFonts]::MessageBoxFont
$script:quitting = $true
$script:form     = $script:tray = $null
$commands        = [ordered]@{ 'Shell' = ''; 'Grok Build' = 'grok-build'; 'Codex' = 'codex'; 'Antigravity' = 'antigravity' }

if ( $Surface -ceq 'Home' ) {
	$commands['Grok'] = 'grok'
	$commands['Antigravity CLI'] = 'agy'
}

if ( Test-UiSshEnrolled 'grok-build' ) {
	$commands['Grok Build'] = 'ssh:grok-build'
}

foreach ( $pair in @{ vscode = 'VS Code'; codex = 'Codex desktop' }.GetEnumerator() ) {
	if ( Test-UiSshEnrolled $pair.Key ) {
		$commands[$pair.Value] = 'ssh:' + $pair.Key
	}
}
$commands['Claude desktop'] = 'ssh:claude'
$commands['Claude Code'] = 'claude'
$source        = [IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'Test-LiveHome.py'))
$profilePrefix = '-d agents -u agent --cd /home/agent -- '

# Capture the final Windows launch. The test runs the corresponding guarded
# Linux or SSH command below, without opening the real terminal or native IDE.
function Start-UiEditorWorker ($App, $PolicyHash) {

	$config = Read-UiConfig

	if ( $PolicyHash -cne (Get-AgentsPolicyHash $config) ) {
		throw 'Editor request has a stale policy.'
	}
	Invoke-AgentsEditorLaunch $App $config
	$process = [pscustomobject]@{ HasExited = $true; ExitCode = 0 }
	$process | Add-Member ScriptMethod Dispose {}
	$stream = [Threading.Tasks.TaskCompletionSource[string]]::new()
	$stream.SetResult('')

	return @{ Process = $process; Errors = $stream.Task; Output = $stream.Task }
}

function Start-AgentsNativeAntigravity ($SshConfigPath, $HostAlias, $RemoteFolder) {

	if ( $HostAlias -cne 'agentswsl-antigravity' -or $RemoteFolder -cne (Get-AgentsRemoteWorkspace $script:config 'antigravity') ) {
		throw 'Unexpected Antigravity host or workspace.'
	}
	$script:nativeLaunches += @{ Config = $SshConfigPath; App = 'antigravity' }
}

function Start-AgentsSshEditor ($App, $SshConfigPath, $RemoteFolder) { $script:nativeLaunches += @{ Config = $SshConfigPath; App = $App } }

function Start-AgentsSshCodex ($SshConfigPath, $RemoteFolder) { $script:nativeLaunches += @{ Config = $SshConfigPath; App = 'codex' } }

function Start-AgentsSshClaude ($SshConfigPath, $RemoteFolder) { $script:nativeLaunches += @{ Config = $SshConfigPath; App = 'claude' } }

function Show-UiError ($Message) { $script:clickError = $Message }

function Test-NativeSshStartup ($Request, [string]$Id) {

	if ( $Request.App -cne $Id -or $Request.Config -cne (Get-AgentsSshConfigPath $Id) ) {
		throw "$Surface requested the wrong $Id SSH profile."
	}
	$ssh       = Get-AgentsWindowsSshTool 'ssh.exe'
	$arguments = '-F "' + $Request.Config + '" -o BatchMode=yes -o ConnectTimeout=60 -T agentswsl-' + $Id + ' /usr/bin/id -un'
	$account   = Invoke-AgentsSshTool -Executable $ssh -Arguments $arguments -TimeoutSeconds 75

	if ( $account -cne 'agent' ) {
		throw "The $Id SSH connection returned the wrong Linux user."
	}

	return "PASS $Surface requested the expected native client and agentswsl-$Id connected as agent."
}

function Start-AgentsWslTerminal ([string] $Arguments, [switch] $PreferTerminal) {

	if ( $script:dispatched ) {
		throw 'A single click requested multiple launches.'
	}
	$target = ($profilePrefix + '/usr/local/bin/agentswsl-launch ' + $script:targetCommand).TrimEnd()

	if ( -not $PreferTerminal -or $Arguments -cne $target ) {
		throw 'Unexpected WSL launch request.'
	}
	$script:dispatched = $true
}

function Test-GuestStartup ([string]$Tool) {

	$start = New-AgentsProcessStartInfo
	# Bubblewrap uses fresh PID and network namespaces for each app. Its private
	# home hides the agent's real configuration, credentials and editor sessions.
	# The read-only root keeps the launch guard in /usr/local/bin and the boot receipt.
	# Hide administrative commands whether or not the optional wrapper is installed.
	$nativeBinary                 = if ( $Tool -ceq 'claude' ) { ' --ro-bind-try /home/agent/.local/bin/claude /tmp/test-claude' } else { '' }
	$start.Arguments              = $profilePrefix + '/usr/bin/timeout -k 3s 100s /usr/bin/bwrap --die-with-parent --unshare-user --unshare-pid --unshare-net --ro-bind / / --proc /proc --dev /dev --tmpfs /tmp --ro-bind /tmp/.X11-unix /tmp/.X11-unix' + $nativeBinary + ' --tmpfs /home/agent --tmpfs /work --tmpfs /run/dbus --ro-bind /etc/passwd /usr/bin/git --tmpfs /usr/lib/git-core --tmpfs /usr/local/sbin --chdir /home/agent -- /usr/bin/python3 -I -B - ' + $Tool + ' ' + $Surface
	$start.RedirectStandardInput  = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
	$start.StandardOutputEncoding = $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
	$process                      = [Diagnostics.Process]::Start($start)

	try {
		$stdout = $process.StandardOutput.ReadToEndAsync()
		$stderr = $process.StandardError.ReadToEndAsync()
		$process.StandardInput.BaseStream.Write($source, 0, $source.Length)
		$process.StandardInput.Close()

		if ( -not $process.WaitForExit(115000) ) {
			$process.Kill()
			throw "Windows timed out waiting for $Tool startup."
		}
		$output = $stdout.GetAwaiter().GetResult().Trim()
		$errors = $stderr.GetAwaiter().GetResult().Trim()

		if ( $process.ExitCode -ne 0 ) {
			throw "$Tool startup failed (exit $($process.ExitCode)). $output $errors"
		}

		if ( -not $output.StartsWith('PASS ') ) {
			throw "$Tool returned no startup evidence."
		}
		Write-Output $output
	} finally {
		$process.Dispose()
	}
}

function Invoke-UiAppSetup ([string]$Action) {
	# Intercept before any installer, browser or enrollment process starts.
	$script:setupActions += $Action
}

function Test-ClaudeSetup ($Tile, [string]$Status, [string]$Action, [string]$InfoAction) {

	$label = if ( $Action -ceq 'EnrollDesktop' ) { 'Set up SSH' } else { 'Install' }

	if ( $Tile.Launch.Enabled -or $Tile.Caption.Visible -ne [bool]$Status -or $Tile.Caption.Text -cne $Status -or
		-not $Tile.Setup.Visible -or -not $Tile.Setup.Enabled -or -not $Tile.Setup.TabStop -or
		$Tile.Setup.Text -cne $label -or -not $Tile.Info.Visible -or -not $Tile.Info.Enabled -or -not $Tile.Info.TabStop ) {
		throw "Missing or inaccessible '$Status', '$label' or Info on Home."
	}
	$script:setupActions = @()
	$Tile.Setup.PerformClick()
	$Tile.Info.PerformClick()

	if ( ($script:setupActions -join ',') -cne "$Action,$InfoAction" -or $script:dispatched ) {
		throw 'A secondary action selected the wrong target.'
	}
}

function Get-TestHomeTile ($Catalog, $Tiles, [string]$Route, [string]$Name, [bool]$ShowMissing) {

	$entries = @($Catalog | Where-Object { $_.Command -ceq $Route })

	if ( $entries.Count -ne 1 -or $entries[0].Name -cne $Name ) {
		throw "Missing or incorrect catalog entry for $Name."
	}
	$routeTiles = @($Tiles | Where-Object { $_.Launch.Tag.Command -ceq $Route })

	if ( -not $ShowMissing -and $entries[0].Missing ) {
		if ( $routeTiles.Count ) {
			throw "Home displayed $Name while missing apps were hidden."
		}

		return
	}

	if ( $routeTiles.Count -ne 1 -or $routeTiles[0].Launch.Tag.Name -cne $Name ) {
		throw "Missing or duplicate built-in $Name."
	}

	return $routeTiles[0]
}

try {
	New-AgentsMainForm

	if ( $Surface -ceq 'Tray' ) {
		New-UiTray -Hidden
	}
	$script:form.Opacity       = 0
	$script:form.ShowInTaskbar = $false
	$script:form.Show()

	if ( $script:tabs.SelectedTab.Name -cne 'Home' ) {
		throw 'Home was not selected.'
	}
	$script:explicitAppRefresh = $true
	Start-UiAppCheck
	$readinessClock = [Diagnostics.Stopwatch]::StartNew()

	do {
		Update-UiProtectionSession
		Update-UiAppProbe
		[Windows.Forms.Application]::DoEvents()

		if ( $script:protectionState -eq 'Failed' ) {
			throw $script:protectionMessage
		}

		if ( $script:homeProbe -and $script:homeProbe.Clock.Elapsed.TotalSeconds -gt 50 ) {
			throw 'Home app inventory timed out.'
		}

		if ( Test-UiProtectionReady ) {
			if ( -not $script:homeProbe ) { break }
		} elseif ( $readinessClock.Elapsed.TotalSeconds -ge $ReadinessTimeoutSeconds ) {
			throw ("Home timed out waiting for folder protection. " + $script:statusRow.ActionText)
		}
		Start-Sleep -Milliseconds 100
	} while ( $true )
	Update-UiAvailability

	if ( $Surface -ceq 'Home' ) {
		$catalog     = @(Get-UiHomeApps)
		$showMissing = $script:config['ShowMissingApps'] -ne $false
		$builtIns    = @($script:homeAppTiles)
	}
	$failures = [Collections.Generic.List[string]]::new()

	foreach ( $label in $commands.Keys ) {
		try {
			$route                 = $commands[$label]
			$script:dispatched     = $false
			$script:nativeLaunches = @()
			$script:clickError     = ''

			if ( $Surface -ceq 'Home' ) {
				$tile = Get-TestHomeTile $catalog $builtIns $route $label $showMissing

				if ( $null -eq $tile ) {
					Write-Output "PASS Home hid the missing $label app. SKIP startup (missing)."
					continue
				}

				$control = $tile.Launch
			} else {
				$items = @($script:launchItems | Where-Object { $_.Name -ceq $label })

				if ( $items.Count -ne 1 -or $items[0].Tag -cne $route ) {
					throw "Missing or incorrect $label tray action."
				}
				$control = $items[0]
			}

			$linuxEditor = $route -ceq 'grok-build' -or ($route -ceq 'antigravity' -and -not (Test-UiNativeAntigravity))
			if ( $linuxEditor -and (Test-AgentsHeadless $script:config) ) {
				if ( $control.Enabled ) { throw "$Surface offered a Linux GUI app in headless mode." }
				Write-Output "PASS $Surface disabled the $label Linux GUI in headless mode."
				continue
			}

			if ( $route -ceq 'claude' -and -not $script:homeAvailable.Contains('claude') ) {
				if ( -not $script:homeChecked.Contains('claude') ) {
					throw 'Linux Claude availability was never checked.'
				}

				if ( $Surface -ceq 'Home' ) {
					Test-ClaudeSetup $tile '' 'CliInstall' 'CliGuide'
				} elseif ( $control.Available -or $control.Enabled ) {
					throw 'The tray offered a missing Claude Code executable.'
				}
				Write-Output "PASS $Surface missing-app state for Claude Code. SKIP Linux executable startup (missing)."
				continue
			}

			if ( $route -ceq 'ssh:claude' ) {
				$state = Get-UiClaudeDesktopState

				if ( $state -cne 'Installed' -or -not (Test-UiSshEnrolled 'claude') ) {
					if ( $Surface -ceq 'Home' ) {
						switch ( $state ) {
							'Missing' {
							Test-ClaudeSetup $tile '' 'DesktopInstall' 'DesktopGuide'
						}
							'Incompatible' {
							Test-ClaudeSetup $tile 'Requires the direct-download Claude app and Windows OpenSSH 9.4 or newer.' 'DesktopInstall' 'DesktopGuide'
						}
							'Installed' {
							Test-ClaudeSetup $tile 'SSH connection needs setup' 'EnrollDesktop' 'DesktopGuide'
						}
							default {
							throw "Unknown Claude desktop detection result: $state"
						}
						}
					} elseif ( $control.Available -or $control.Enabled ) {
						throw 'The tray offered an unavailable Claude desktop route.'
					}
					Write-Output "PASS $Surface availability for Claude desktop. SKIP SSH route (Windows status $state, connection unavailable)."
					continue
				}
			}

			if ( $script:homeProfileIssues.ContainsKey($route) ) {
				throw ($label + ': ' + $script:homeProfileIssues[$route])
			}

			if ( -not $control.Enabled ) {
				throw "$Surface has no enabled $label action. $($script:statusRow.ActionText)"
			}
			$script:targetCommand = if ( $route -ceq 'claude' ) { '/usr/bin/env -S "PATH=${HOME}/.local/bin:${PATH} claude"' } else { $route }
			$control.PerformClick()
			Update-UiEditorLaunchJobs

			if ( $script:clickError ) {
				throw $script:clickError
			}
			$nativeId = if ( $route -clike 'ssh:*' ) { $route.Substring(4) } elseif ( $route -ceq 'antigravity' -and (Test-UiNativeAntigravity) ) { 'antigravity' }

			if ( $nativeId ) {
				if ( $script:dispatched -or $script:nativeLaunches.Count -ne 1 ) {
					throw "$Surface did not request exactly one native launch for $label."
				}
				Test-NativeSshStartup $script:nativeLaunches[0] $nativeId
				continue
			}

			if ( $script:nativeLaunches.Count -or -not $script:dispatched ) {
				throw "$Surface did not dispatch the expected Linux command for $label."
			}
			$tool = if ( $route ) { $route } else { 'shell' }
			Test-GuestStartup $tool
		} catch {
			$failures.Add($_.Exception.Message)
			Write-Output ("FAIL " + $_.Exception.Message)
		}
	}

	if ( $failures.Count ) {
		throw ("Failed {0} of {1} {2} checks." -f $failures.Count, $commands.Count, $Surface)
	}
} finally {
	Stop-UiAppProbe
	Stop-UiProtectionMonitor

	foreach ( $item in @($script:tray, $script:form) ) {
		if ( $null -ne $item ) {
			$item.Dispose()
		}
	}
}
