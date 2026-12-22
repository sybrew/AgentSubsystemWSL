# Verify the MSI byte-for-byte against the release runtime without provisioning WSL.
[CmdletBinding()]
param(
	[Parameter(Mandatory)][string] $MsiPath,
	[Parameter(Mandatory)][string] $PayloadDirectory,
	[Parameter(Mandatory)][string] $Version,
	[switch] $Lifecycle,
	[string] $SameVersionMsiPath,
	[string] $SetupPath
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$package  = ( Get-Item -LiteralPath $MsiPath ).FullName
$payload  = ( Get-Item -LiteralPath $PayloadDirectory ).FullName
$tempRoot = [IO.Path]::GetFullPath( [IO.Path]::GetTempPath() ).TrimEnd( '\' )
$work     = Join-Path $tempRoot ( 'agents-msi-test-' + [guid]::NewGuid().ToString( 'N' ) )

if ( ( [bool] $SameVersionMsiPath -ne [bool] $SetupPath ) -or ( $SetupPath -and -not $Lifecycle ) ) {
	throw 'Use -Lifecycle, -SameVersionMsiPath and -SetupPath together to test an independent rebuild.'
}

if ( Test-Path -LiteralPath $work ) {
	throw 'The temporary test directory already exists.'
}

function Assert-Msi( $Condition, $Message ) {
	if ( -not $Condition ) {
		throw "MSI: $Message"
	}
}

# Exercise the packaged launch decision without creating a privileged window station.
function Test-DesktopLaunchPolicy( [string] $Runtime ) {

	Add-Type -Path ( Join-Path $Runtime 'windows/AgentsWSL.SetupLaunch.cs' )
	$canOpen = [OpenInstalledUserApp].GetMethod( 'CanOpenDesktop', [Reflection.BindingFlags]'Static,NonPublic' )

	foreach ( $session in 0, 1 ) {
		foreach ( $interactive in $false, $true ) {
			$expected = $session -eq 1 -and $interactive
			$actual   = $canOpen.Invoke( $null, @( $session, $interactive ) )
			Assert-Msi ( $actual -eq $expected ) "incorrect launch decision for session $session, interactive desktop: $interactive"
		}
	}
	Write-Output 'PASS  All four session and window-station combinations use the expected launch policy.'
}

function Wait-LaunchReceipt( [string] $Directory ) {

	$receipt = Join-Path $Directory 'launch-probe.txt'
	$elapsed = [Diagnostics.Stopwatch]::StartNew()

	while ( $elapsed.Elapsed.TotalSeconds -lt 15 ) {
		if ( [IO.File]::Exists( $receipt ) ) {
			try {
				return [IO.File]::ReadAllText( $receipt )
			} catch [UnauthorizedAccessException] {
				# The rename can be visible just before the writer releases the file.
			}
		}
		Start-Sleep -Milliseconds 50
	}
	throw 'MSI: the interactive launcher did not start.'
}

# An elevated installer must still open the app as the same user, without elevation.
function Test-UnelevatedLaunch( [string] $Runtime ) {

	if ( -not ( 'OpenInstalledUserApp' -as [type] ) ) {
		Add-Type -Path ( Join-Path $Runtime 'windows/AgentsWSL.SetupLaunch.cs' )
	}
	if ( -not [OpenInstalledUserApp]::HasInteractiveDesktop ) {
		$script:canOpenUnelevated = $false
		return
	}

	$dir = Join-Path $work 'unelevated-launch'
	[void] [IO.Directory]::CreateDirectory( $dir )
	Grant-FixtureDirectory $dir
	$source = Join-Path $work 'LaunchProbe.cs'
	$binary = Join-Path $dir 'LaunchProbe.exe'
	$code = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Security.Principal;
using System.Threading;

internal static class LaunchProbe {
	private static void WaitFor( string path ) {

		for ( int i = 0; i < 600; ++i ) {
			if ( File.Exists( path ) ) return;
			Thread.Sleep( 25 );
		}
		throw new TimeoutException();
	}

	private static int Main( string[] args ) {

		try {
			using ( var current = Process.GetCurrentProcess() )
			using ( var user = WindowsIdentity.GetCurrent() ) {
				string executable = current.MainModule.FileName;
				string folder = Path.GetDirectoryName( executable );
				string ready = Path.Combine( folder, "job-ready" );

				if ( args.Length == 1 && args[0] == "--setup" ) {
					WaitFor( ready );
					OpenInstalledUserApp.Start( executable, folder );
					return 0;
				}
				bool admin = new WindowsPrincipal( user ).IsInRole( WindowsBuiltInRole.Administrator );
				string pending = Path.Combine( folder, current.Id + ".tmp" );
				File.WriteAllText( pending, user.User.Value + " " + admin + " " + current.SessionId );
				if ( File.Exists( ready ) ) File.WriteAllText( Path.Combine( folder, "child.pid" ), current.Id.ToString() );
				File.Move( pending, Path.Combine( folder, "launch-probe.txt" ) );

				if ( File.Exists( ready ) ) {
					WaitFor( Path.Combine( folder, "ping" ) );
					File.WriteAllText( Path.Combine( folder, "pong" ), "ok" );
				}
			}
		} catch ( Exception ) {
			return 1;
		}
		return 0;
	}
}
'@
	[IO.File]::WriteAllText( $source, $code )
	$launcher = Join-Path $Runtime 'windows/AgentsWSL.SetupLaunch.cs'
	& "$env:SystemRoot/Microsoft.NET/Framework64/v4.0.30319/csc.exe" /nologo /target:winexe /platform:x64 "/out:$binary" $source $launcher | Out-Null
	Assert-Msi ( $LASTEXITCODE -eq 0 ) 'could not build the unelevated launch probe'

	$ordinary = [OpenInstalledUserApp].GetMethod( 'HasOrdinaryUserToken', [Reflection.BindingFlags]'Static,NonPublic' )
	try {
		[OpenInstalledUserApp]::Start( $binary, $dir )
	} catch [ComponentModel.Win32Exception] {
		if ( $_.Exception.NativeErrorCode -ne 5 -or $ordinary.Invoke( $null, @() ) ) { throw }
		$script:canOpenUnelevated = $false
		Write-Output 'PASS  This elevated session has no ordinary user token, so the launcher leaves the app closed.'
		return
	}
	$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
	try {
		$expected = $identity.User.Value + ' False ' + [Diagnostics.Process]::GetCurrentProcess().SessionId
		Assert-Msi ( ( Wait-LaunchReceipt $dir ) -ceq $expected ) 'the launcher stayed elevated or changed Windows user or session'
		$admin = [Security.Principal.WindowsPrincipal]::new( $identity ).IsInRole( [Security.Principal.WindowsBuiltInRole]::Administrator )
	} finally { $identity.Dispose() }
	$script:canOpenUnelevated = $true
	Write-Output 'PASS  An interactive launch opens as the installing user without elevation.'
	if ( -not $admin ) { Test-SetupLifetime $binary $expected }
}

# Each disposable job owns only a test installer. The runner, desktop and live app are untouched.
function Test-SetupLifetime( [string] $Probe, [string] $Expected ) {

	Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class SetupLifetimeFixture {
	[DllImport( "kernel32.dll", SetLastError = true )]
	private static extern SafeFileHandle CreateJobObject( IntPtr attributes, string name );
	[DllImport( "kernel32.dll", SetLastError = true )]
	private static extern bool SetInformationJobObject( SafeFileHandle job, int kind, byte[] info, int size );
	[DllImport( "kernel32.dll", SetLastError = true )]
	private static extern bool AssignProcessToJobObject( SafeFileHandle job, IntPtr process );

	public static SafeFileHandle Bind( IntPtr process, bool independent ) {

		// x64 JOBOBJECT_EXTENDED_LIMIT_INFORMATION. Only LimitFlags is set.
		byte[] limits = new byte[144];
		BitConverter.GetBytes( independent ? 0x2800 : 0x2000 ).CopyTo( limits, 16 );
		var job = CreateJobObject( IntPtr.Zero, null );
		if ( job.IsInvalid || !SetInformationJobObject( job, 9, limits, limits.Length )
			|| !AssignProcessToJobObject( job, process ) ) {
			var error = new Win32Exception();
			job.Dispose();
			throw error;
		}
		return job;
	}
}
'@
	foreach ( $allowed in $false, $true ) {
		$dir = Join-Path $work "setup job $allowed"
		[void] [IO.Directory]::CreateDirectory( $dir )
		$binary = Join-Path $dir 'Test launcher.exe'
		[IO.File]::Copy( $Probe, $binary )
		$session = Start-Process -FilePath $binary -ArgumentList '--setup' -WindowStyle Hidden -PassThru
		$job = $null
		$child = $null

		try {
			$job = [SetupLifetimeFixture]::Bind( $session.Handle, $allowed )
			[IO.File]::WriteAllText( ( Join-Path $dir 'job-ready' ), '' )
			Assert-Msi ( $session.WaitForExit( 10000 ) -and $session.ExitCode -eq 0 ) 'test setup failed to launch'
			Assert-Msi ( ( Wait-LaunchReceipt $dir ) -ceq $Expected ) 'job launch changed account, elevation or session'
			$childId = [int] [IO.File]::ReadAllText( ( Join-Path $dir 'child.pid' ) )
			$child = [Diagnostics.Process]::GetProcessById( $childId )
			Assert-Msi ( $child.MainModule.FileName -eq $binary -and -not $child.HasExited ) 'test app closed before host cleanup'
			$job.Dispose()

			# Only a surviving app can answer a fresh challenge after setup and its job are gone.
			if ( $allowed ) { [IO.File]::WriteAllText( ( Join-Path $dir 'ping' ), '' ) }
			Assert-Msi ( $child.WaitForExit( 10000 ) ) 'test launcher outlived its required job'
			Assert-Msi ( [IO.File]::Exists( ( Join-Path $dir 'pong' ) ) -eq $allowed ) 'desktop launch ignored the host job lifetime policy'
		} finally {
			if ( $child ) { $child.Dispose() }
			if ( $job ) { $job.Dispose() }
			$session.Dispose()
		}
	}
	Write-Output 'PASS  The tray survives installer cleanup only when the host job permits it.'
}

# CI temp directories can inherit access through Administrators, and an elevated
# creator marks them so a normal user cannot write. The unelevated tray writes here.
function Grant-FixtureDirectory( [string] $Directory ) {

	$user = [Security.Principal.WindowsIdentity]::GetCurrent()
	try {
		if ( -not [Security.Principal.WindowsPrincipal]::new( $user ).IsInRole( [Security.Principal.WindowsBuiltInRole]::Administrator ) ) { return }
		$acl = Get-Acl -LiteralPath $Directory
		$acl.AddAccessRule( [Security.AccessControl.FileSystemAccessRule]::new(
			$user.User, 'Modify', 'ContainerInherit, ObjectInherit', 'None', 'Allow' ) )
		Set-Acl -LiteralPath $Directory -AclObject $acl
		& "$env:SystemRoot\System32\icacls.exe" $Directory /setintegritylevel '(OI)(CI)M' | Out-Null
		Assert-Msi ( $LASTEXITCODE -eq 0 ) 'could not let the unelevated launcher write its receipts'
	} finally { $user.Dispose() }
}

function Get-DbValue( $Database, [string] $Sql ) {

	$view = $Database.OpenView( $Sql )
	[void] $view.Execute()

	try {
		$first = $view.Fetch()

		if ( $first ) {
			return $first.StringData(1)
		}
	} finally {
		[void] $view.Close()
		[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $view )
	}
}

function Get-FixtureFile( $Database, [string] $FileName ) {

	$view = $Database.OpenView( 'SELECT `File`, `Component_`, `FileName` FROM `File`' )
	[void] $view.Execute()
	try {
		while ( $record = $view.Fetch() ) {
			if ( $record.StringData(3).EndsWith( '|' + $FileName, [StringComparison]::Ordinal ) ) {
				return @{ Id = $record.StringData(1); Component = $record.StringData(2) }
			}
		}
		throw "Missing package file $FileName."
	} finally {
		[void] $view.Close()
		[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $view )
	}
}

function Invoke-DbQuery( $Database, [string] $Sql ) {

	$view = $Database.OpenView( $Sql )
	[void] $view.Execute()
	[void] $view.Close()
	[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $view )
}

# Exercise the shipping action sequence and return handling with a known failure.
# Record the desktop from inside the action, which can run on a different window
# station from the PowerShell process that invoked Windows Installer.
function Set-FixtureOpenFailure( $Database ) {

	$source = Join-Path $work 'FailedOpen.cs'
	$binary = Join-Path $work 'FailedOpen.exe'
	$code = @'
using System;
using System.Diagnostics;
using System.IO;

internal static class FailedOpen {
	private static int Main( string[] args ) {
		if ( args.Length != 2 || args[0] != "--open" || !Path.IsPathRooted( args[1] ) ) return 1;
		const int failure = 37;
		using ( var current = Process.GetCurrentProcess() ) {
			File.WriteAllText( Path.Combine( args[1], "open-attempt.txt" ),
				String.Format( "{0} {1} {2}", current.SessionId, Environment.UserInteractive, failure ) );
		}
		return failure;
	}
}
'@
	[IO.File]::WriteAllText( $source, $code )
	& "$env:SystemRoot/Microsoft.NET/Framework64/v4.0.30319/csc.exe" /nologo /target:winexe /platform:x64 "/out:$binary" $source | Out-Null
	Assert-Msi ( $LASTEXITCODE -eq 0 ) 'could not build the failing launch fixture'

	$view   = $Database.OpenView( 'INSERT INTO `Binary` (`Name`, `Data`) VALUES (?, ?)' )
	$record = $installer.CreateRecord( 2 )
	try {
		$record.StringData(1) = 'FailedOpenExe'
		[void] $record.SetStream( 2, $binary )
		[void] $view.Execute( $record )
	} finally {
		[void] $view.Close()
		[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $record )
		[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $view )
	}
	Invoke-DbQuery $Database 'UPDATE `CustomAction` SET `Source`=''FailedOpenExe'' WHERE `Action`=''OpenInstalledApp'''
}

function Write-LaunchDiagnostics {

	Select-String -LiteralPath $script:lastInstallerLog -Pattern 'Action .* (CloseRunningTray|CheckRuntimeFiles|OpenInstalledApp)\.|Skipping action: OpenInstalledApp|CustomAction OpenInstalledApp returned actual error code' |
		Select-Object -Last 12 | ForEach-Object { Write-Warning $_.Line }
}

# Drive the Windows Installer Cancel button against the private package without desktop automation.
function Test-CancelInstall( [string] $Fixture, [string] $Directory ) {

	Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CancelMsiFixture {
	delegate int Handler( IntPtr context, uint type, IntPtr message );
	[DllImport( "msi", CharSet = CharSet.Unicode )]
	static extern IntPtr MsiSetExternalUI( Handler callback, uint filter, IntPtr context );
	[DllImport( "msi" )]
	static extern uint MsiSetInternalUI( uint level, IntPtr owner );
	[DllImport( "msi", CharSet = CharSet.Unicode )]
	static extern uint MsiInstallProduct( string package, string properties );

	public static uint Run( string package, string directory ) {
		const uint Progress = 1u << 10;
		Handler cancel = delegate { return 2; }; // IDCANCEL on a progress message
		uint previous = MsiSetInternalUI( 2, IntPtr.Zero );
		MsiSetExternalUI( cancel, Progress, IntPtr.Zero );
		try {
			return MsiInstallProduct( package, "REBOOT=ReallySuppress INSTALLDIR=\"" + directory + "\"" );
		} finally {
			MsiSetExternalUI( null, 0, IntPtr.Zero );
			MsiSetInternalUI( previous, IntPtr.Zero );
			GC.KeepAlive( cancel );
		}
	}
}
'@
	Assert-Msi ( [CancelMsiFixture]::Run( $Fixture, $Directory ) -eq 1602 ) 'expected Windows Installer to report user cancellation'
	Assert-Msi ( @(Get-ChildItem -LiteralPath $Directory -Filter 'started-*').Count -eq 0 ) 'canceling setup opened the app'
}

function Invoke-Installer( [string] $Options, [int] $Expected = 0, [string] $BusyMessage ) {

	$log     = Join-Path $work ( [guid]::NewGuid().ToString( 'N' ) + '.log' )
	$elapsed = [Diagnostics.Stopwatch]::StartNew()
	$script:lastInstallerLog = $log

	# Windows Installer serializes transactions across the whole machine.
	do {
		$run = Start-Process -FilePath "$env:SystemRoot/System32/msiexec.exe" -WindowStyle Hidden -PassThru -ArgumentList "$Options /qn /norestart /l*v `"$log`""

		[void] $run.WaitForExit()

		if ( $run.ExitCode -ne 1618 -or $elapsed.Elapsed.TotalSeconds -ge 90 ) { break }
		Start-Sleep -Seconds 3
	} while ( $true )

	if ( $run.ExitCode -ne $Expected ) {
		Select-String -LiteralPath $log -Pattern 'CustomAction .* returned actual error code|Action ended .*Return value 3|(?:DEBUG: )?Error 17[0-9]{2}' | Select-Object -Last 10 | ForEach-Object Line
		throw "Windows Installer returned $($run.ExitCode), expected $Expected."
	}

	if ( $Options.Contains( 'TESTROLLBACK=1' ) ) {
		Assert-Msi ( Select-String -LiteralPath $log -SimpleMatch 'Test rollback' -Quiet ) 'the installer failed before reaching the rollback injection'
	}

	if ( $BusyMessage ) {
		Assert-Msi ( Select-String -LiteralPath $log -SimpleMatch $BusyMessage -Quiet ) 'missing instructions for releasing the busy file'
		Assert-Msi ( -not ( Select-String -LiteralPath $log -Pattern '^Action start .*: InstallInitialize\.' -Quiet ) ) 'a locked runtime should be reported before the installation transaction'
	}
}

# In every MSI fixture the packaged entry script is installed under a different name.
# The real launcher always finds this inert script, including on fresh install and repair.
function Initialize-FixtureTray( [string] $Directory ) {

	[void] [IO.Directory]::CreateDirectory( $Directory )
	Grant-FixtureDirectory $Directory

	$script = @'
param( [switch] $Startup )
$ErrorActionPreference = 'Stop'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$elevated = [Security.Principal.WindowsPrincipal]::new( $identity ).IsInRole( [Security.Principal.WindowsBuiltInRole]::Administrator )
$launch = "$Startup $($identity.User.Value) $elevated"
# Windows can reuse a PID between the install, repair and upgrade.
$instance = "$PID-$([guid]::NewGuid().ToString( 'N' ))"
$ready = Join-Path $PSScriptRoot "started-$instance"
$stop  = Join-Path $PSScriptRoot 'finish-fixture'
$limit = [Diagnostics.Stopwatch]::StartNew()
if ( Test-Path -LiteralPath ( Join-Path $PSScriptRoot 'legacy-tray' ) ) {
	Add-Type -AssemblyName System.Windows.Forms
	$form = [Windows.Forms.Form]::new()
	$form.Text = 'AgentSubSystem'
	$form.ShowInTaskbar = $false
	$form.Opacity = 0
	$form.Add_FormClosing({
		param($sender,$eventArgs)
		if ( $eventArgs.CloseReason -eq 'UserClosing' ) { $eventArgs.Cancel = $true; $sender.Hide() }
	})
	$timer = [Windows.Forms.Timer]::new()
	$timer.Interval = 250
	$timer.Add_Tick({
		if ( (Test-Path -LiteralPath $stop) -or $limit.Elapsed.TotalMinutes -gt 3 ) { [Windows.Forms.Application]::Exit() }
	})
	$timer.Start()
	[void] $form.Handle
	[IO.File]::WriteAllText( $ready, $launch )
	[Windows.Forms.Application]::Run( $form )
	$form.Dispose()
	$timer.Dispose()
} else {
	$event = [Threading.EventWaitHandle]::new( $false, [Threading.EventResetMode]::AutoReset, "Local\AgentSubSystem.Setup.Close.$PID" )
	try {
		[IO.File]::WriteAllText( $ready, $launch )
		while ( -not (Test-Path -LiteralPath $stop) -and $limit.Elapsed.TotalMinutes -lt 3 ) {
			if ( $event.WaitOne( 150 ) ) { break }
		}
	} finally { $event.Dispose() }
}
[IO.File]::WriteAllText( ( Join-Path $PSScriptRoot "closed-$instance" ), '' )
'@
	[IO.File]::WriteAllText( ( Join-Path $Directory 'AgentsWSL.ps1' ), $script )
}

function Wait-FixtureTray( [string] $Directory, [int] $Count, [string] $Previous, [switch] $Manual ) {

	if ( ( -not $actionHasDesktop -or -not $script:canOpenUnelevated ) -and -not $Manual ) {
		$starts = @( Get-ChildItem -LiteralPath $Directory -Filter 'started-*' -File )
		Assert-Msi ( $starts.Count -eq $Count - 1 ) 'an unattended installation launched a user interface'
		if ( $Previous ) {
			Assert-Msi ( [IO.File]::Exists( ( Join-Path $Directory "closed-$Previous" ) ) ) 'the preceding fixture tray was not closed'
		}
		# An interactive caller can still exercise the real non-elevated launcher.
		# A service runner, or an auto-elevated session with no ordinary token, starts the inert fixture.
		$launcher = Join-Path $Directory 'AgentsWSL.exe'
		if ( $callerHasDesktop -and $script:canOpenUnelevated ) {
			[OpenInstalledUserApp]::Start( $launcher, $Directory )
		} else {
			Start-Process -FilePath $launcher -WindowStyle Hidden
			$Manual = $true
		}
	}
	$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
	$elevated = $Manual -and [Security.Principal.WindowsPrincipal]::new( $identity ).IsInRole( [Security.Principal.WindowsBuiltInRole]::Administrator )
	$expected = "False $($identity.User.Value) $elevated"
	$elapsed = [Diagnostics.Stopwatch]::StartNew()
	do {
		$starts = @( Get-ChildItem -LiteralPath $Directory -Filter 'started-*' -File )
		$active = @( $starts | Where-Object { -not [IO.File]::Exists( ( Join-Path $Directory ( $_.Name -replace '^started-', 'closed-' ) ) ) } )
		if ( $starts.Count -eq $Count -and $active.Count -eq 1 ) {
			$instance = $active[0].Name.Substring( 8 )
			if ( $instance -cne $Previous -and [IO.File]::ReadAllText( $active[0].FullName ) -ceq $expected ) {
				if ( -not $actionHasDesktop -and $callerSession -ne $actionSession -and $Directory -ceq $location ) {
					# The MSI cannot close a caller-launched tray in a different Windows session.
					# Release this test-owned launcher before the next maintenance transaction.
					$childId = [int] $instance.Split( '-' )[0]
					$child = Get-CimInstance Win32_Process -Filter "ProcessId=$childId" -ErrorAction Stop
					$wrapper = Get-Process -Id $child.ParentProcessId -ErrorAction Stop
					try {
						Stop-FixtureTray $Directory
						Assert-Msi ( $wrapper.WaitForExit( 10000 ) ) 'the caller-session fixture launcher did not exit'
					} finally { $wrapper.Dispose() }
					[IO.File]::Delete( ( Join-Path $Directory 'finish-fixture' ) )
				}
				return $instance
			}
		}
		Start-Sleep -Milliseconds 100
	} while ( $elapsed.Elapsed.TotalSeconds -lt 15 )

	Write-LaunchDiagnostics
	throw "Expected one new fixture tray with the installing user's identity and expected elevation on launch $Count. Found $($starts.Count) starts and $($active.Count) unclosed receipts."
}

function Stop-FixtureTray( [string] $Directory ) {

	if ( -not [IO.Directory]::Exists( $Directory ) ) { return }
	[IO.File]::WriteAllText( ( Join-Path $Directory 'finish-fixture' ), '' )
	$elapsed = [Diagnostics.Stopwatch]::StartNew()
	while ( $true ) {
		$pending = @( Get-ChildItem -LiteralPath $Directory -Filter 'started-*' | Where-Object {
			$instance = $_.Name.Substring( 8 )
			-not [IO.File]::Exists( ( Join-Path $Directory "closed-$instance" ) ) -and
				( Get-Process -Id ( [int] $instance.Split( '-' )[0] ) -ErrorAction SilentlyContinue )
		} )
		if ( -not $pending.Count ) { return }
		if ( $elapsed.Elapsed.TotalSeconds -gt 10 ) { throw 'Fixture tray did not release its executable.' }
		Start-Sleep -Milliseconds 100
	}
}

function Start-FixtureTransport( [string] $Directory ) {

	$code = @'
using System;
public static class Echo {
	public static void Main() {
		string line;
		while ( ( line = Console.ReadLine() ) != null ) Console.WriteLine( line );
	}
}
'@
	$source = Join-Path $work 'Echo.cs'
	$testExe = Join-Path $work 'Echo.exe'
	[IO.File]::WriteAllText( $source, $code )
	& "$env:SystemRoot/Microsoft.NET/Framework64/v4.0.30319/csc.exe" /nologo /target:exe /platform:x64 "/out:$testExe" $source | Out-Null
	Assert-Msi ($LASTEXITCODE -eq 0) 'could not build the local transport fixture'
	$adapter = Join-Path $Directory 'AgentsWSL-OpenSSH.exe'
	[IO.File]::Copy( $testExe, $adapter, $true )
	$start = [Diagnostics.ProcessStartInfo]::new( $adapter )
	$start.UseShellExecute = $false
	$start.CreateNoWindow = $true
	$start.RedirectStandardInput = $start.RedirectStandardOutput = $true

	return [Diagnostics.Process]::Start( $start )
}

function Assert-FixtureRoundTrip( $Process, [string] $Line ) {

	$Process.StandardInput.WriteLine( $Line )
	$Process.StandardInput.Flush()
	$reply = $Process.StandardOutput.ReadLineAsync()
	Assert-Msi ( $reply.Wait(5000) -and $reply.Result -ceq $Line ) 'the ongoing session stopped responding during the upgrade'
}

function New-TestId {
	return [guid]::NewGuid().ToString( 'B' ).ToUpperInvariant()
}

function Get-MsiIdentity( $Database ) {

	$product = Get-DbValue $Database 'SELECT `Value` FROM `Property` WHERE `Property`=''ProductCode'''
	$family  = Get-DbValue $Database 'SELECT `Value` FROM `Property` WHERE `Property`=''UpgradeCode'''
	$number  = Get-DbValue $Database 'SELECT `Value` FROM `Property` WHERE `Property`=''ProductVersion'''
	$older   = Get-DbValue $Database 'SELECT `VersionMax` FROM `Upgrade` WHERE `ActionProperty`=''OLDERPRODUCTS'' AND `Attributes`=513'
	$newer   = Get-DbValue $Database 'SELECT `VersionMin` FROM `Upgrade` WHERE `ActionProperty`=''NEWERPRODUCTS'' AND `Attributes`=2'
	$execute = Get-DbValue $Database 'SELECT `Sequence` FROM `InstallExecuteSequence` WHERE `Action`=''InstallExecute'''
	$remove  = Get-DbValue $Database 'SELECT `Sequence` FROM `InstallExecuteSequence` WHERE `Action`=''RemoveExistingProducts'''
	$copy    = Get-DbValue $Database 'SELECT `Sequence` FROM `InstallExecuteSequence` WHERE `Action`=''InstallFiles'''
	$publish = Get-DbValue $Database 'SELECT `Sequence` FROM `InstallExecuteSequence` WHERE `Action`=''RegisterProduct'''
	Assert-Msi ( $number -ceq $Version ) 'version does not match the tag'
	Assert-Msi ( $older -ceq $number -and $newer -ceq $number ) 'upgrades must include the same version and reject higher versions'
	Assert-Msi ( $copy -and [int] $copy -lt [int] $execute -and [int] $execute -lt 4150 -and
		4150 -lt [int] $remove -and [int] $remove -lt [int] $publish ) 'the old product must remain registered while the new files are installed'
	$info = $Database.SummaryInformation( 0 )

	try {
		return @{ Product = $product; Family = $family; Package = $info.Property(9) }
	} finally {
		[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $info )
	}
}

# Exercise the compiled setup code in a private cache, without running its entry point.
function Test-SetupCache( $Launcher ) {

	$cache    = Join-Path $work 'Installer Cache'
	$method   = $Launcher.GetMethod( 'CacheInstaller', [Reflection.BindingFlags]'Static,NonPublic' )
	$digest   = ( Get-FileHash -LiteralPath $package ).Hash
	$expected = Join-Path ( Join-Path $cache $digest ) ( [IO.Path]::GetFileName( $package ) )

	foreach ( $attempt in 1, 2, 3 ) {
		if ( $attempt -eq 3 ) {
			# Check the failure path, then let setup refill its private cache.
			[IO.File]::WriteAllBytes( $expected, [byte[]]@( 0 ) )

			try {
				$method.Invoke( $null, @( [string] $cache ) ).Dispose()
				throw 'Setup accepted a corrupted cached MSI.'
			} catch {
				if ( $_.Exception.GetBaseException() -isnot [IO.InvalidDataException] ) { throw }
			}
			[IO.File]::Delete( $expected )
		}

		$source = $method.Invoke( $null, @( [string] $cache ) )

		try {
			Assert-Msi ( $source.Name -ceq $expected ) 'setup changed the original MSI filename or cache location'
			$source.Position = 0
			Assert-Msi ( ( Get-FileHash -InputStream $source ).Hash -ceq $digest ) 'setup cached a different MSI'
		} finally {
			$source.Dispose()
		}
	}

	return $expected
}

# Make throwaway installer identities so the lifecycle test also works for a developer
# who already has the production package. Keep the actual product and user files untouched.
function New-FixtureMsi( $Name, $Number, $Product, $Source = $package ) {

	$folder = [IO.Directory]::CreateDirectory( ( Join-Path $work $Name ) )
	$copy   = Join-Path $folder.FullName ( [IO.Path]::GetFileName( $Source ) )
	[IO.File]::Copy( $Source, $copy )
	$db = $installer.OpenDatabase( $copy, 1 )

	try {
		$properties = @{
			ProductCode    = $Product
			ProductName    = "AgentSubSystem installer test $token"
			ProductVersion = $Number
			UpgradeCode    = $upgrade
		}

		foreach ( $entry in $properties.GetEnumerator() ) {
			Invoke-DbQuery $db ( "UPDATE ``Property`` SET ``Value``='{0}' WHERE ``Property``='{1}'" -f $entry.Value, $entry.Key )
		}

		Invoke-DbQuery $db 'DELETE FROM `Upgrade`'
		Invoke-DbQuery $db "INSERT INTO ``Upgrade`` (``UpgradeCode``, ``VersionMax``, ``Attributes``, ``ActionProperty``) VALUES ('$upgrade', '$Number', 513, 'OLDERPRODUCTS')"
		Invoke-DbQuery $db "INSERT INTO ``Upgrade`` (``UpgradeCode``, ``VersionMin``, ``Attributes``, ``ActionProperty``) VALUES ('$upgrade', '$Number', 2, 'NEWERPRODUCTS')"
		# Use a unique Start entry, registry key and component family for this test.
		Invoke-DbQuery $db "UPDATE ``Shortcut`` SET ``Name``='AWSLTEST|MSI test $token' WHERE ``Shortcut``='SetupShortcut'"
		Invoke-DbQuery $db "UPDATE ``Registry`` SET ``Key``='Software\Sybrew\InstallerTests\$token' WHERE ``Registry``='SetupLinkKey'"
		$view = $db.OpenView( 'SELECT `Component` FROM `Component`' )
		[void] $view.Execute()

		while ( $record = $view.Fetch() ) {
			$key = $record.StringData(1)

			if ( -not $componentIds.ContainsKey( $key ) ) {
				$componentIds[$key] = New-TestId
			}

			Invoke-DbQuery $db "UPDATE ``Component`` SET ``ComponentId``='$($componentIds[$key])' WHERE ``Component``='$key'"
		}

		[void] $view.Close()
		# Hosted Windows runners use Server. On the supported client, also run the real OS check.
		$system = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'

		if ( $system.InstallationType -ne 'Client' ) {
			Invoke-DbQuery $db "DELETE FROM ``LaunchCondition`` WHERE ``Description``='Install AgentSubSystem for the current user on Windows 11 x64.'"
		}

		# Keep every real launcher and install action; put the production script aside
		# so successful auto-launches can only reach the inert, test-owned tray.
		$entry = ( Get-FixtureFile $db 'AgentsWSL.ps1' ).Id
		Invoke-DbQuery $db "UPDATE ``File`` SET ``FileName``='FXENTRY|Fixture.Payload.ps1' WHERE ``File``='$entry'"

		if ( $Name -ceq 'no-launch' ) {
			Set-FixtureOpenFailure $db
		}

		if ( $Name -ceq 'new' ) {
			$readme = ( Get-FixtureFile $db 'README.md' ).Component

			# One file changes its destination in the upgrade fixture. Give it a new component.
			Invoke-DbQuery $db "UPDATE ``File`` SET ``FileName``='TESTNEW|README.UpdateTest.md' WHERE ``Component_``='$readme'"
			Invoke-DbQuery $db "UPDATE ``Component`` SET ``ComponentId``='$( New-TestId )' WHERE ``Component``='$readme'"
		}

		if ( $Name -ceq 'rebuilt' ) {
			# Fail after writing the new files, before retiring the installed product.
			Invoke-DbQuery $db 'INSERT INTO `CustomAction` (`Action`, `Type`, `Target`) VALUES (''TestRollback'', 19, ''Test rollback'')'
			Invoke-DbQuery $db 'INSERT INTO `InstallExecuteSequence` (`Action`, `Condition`, `Sequence`) VALUES (''TestRollback'', ''TESTROLLBACK'', 4150)'
		}
		$summary = $db.SummaryInformation( 1 )
		$summary.Property(9) = New-TestId
		[void] $summary.Persist()
		[void] $db.Commit()
	} finally {
		foreach ( $var in 'summary','view','record','db' ) {
			$value = Get-Variable -Name $var -ValueOnly -ErrorAction SilentlyContinue

			if ( $value -and [Runtime.InteropServices.Marshal]::IsComObject( $value ) ) {
				[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $value )
			}
		}
	}

	return $copy
}

$installer = New-Object -ComObject WindowsInstaller.Installer
$db        = $installer.OpenDatabase( $package, 0 )
$summary   = $null
$cleaned   = $true

try {
	[void] [IO.Directory]::CreateDirectory( $work )
	$identity = Get-MsiIdentity $db
	$name     = Get-DbValue $db "SELECT ``Value`` FROM ``Property`` WHERE ``Property``='ProductName'"
	$link     = Get-DbValue $db "SELECT ``Name`` FROM ``Shortcut`` WHERE ``Shortcut``='SetupShortcut'"
	Assert-Msi ( $name -ceq 'AgentSubSystem' -and $link -ceq 'AWSLSET|Set up AgentSubSystem' ) 'incorrect product or setup shortcut display name'
	$scope = Get-DbValue $db "SELECT ``Condition`` FROM ``LaunchCondition`` WHERE ``Description``='Install AgentSubSystem for the current user on Windows 11 x64.'"
	Assert-Msi ( $scope -cmatch 'NOT ALLUSERS' -and $scope -cmatch 'SYSTEMBUILD >= 22000' ) 'missing per-user Windows 11 requirement'
	$cleanup = Get-DbValue $db "SELECT ``Condition`` FROM ``InstallExecuteSequence`` WHERE ``Action``='ClearStartup'"
	Assert-Msi ( $cleanup -ceq 'REMOVE~="ALL" AND NOT UPGRADINGPRODUCTCODE' ) 'uninstall registration cleanup would also run on an upgrade'
	$openType = Get-DbValue $db "SELECT ``Type`` FROM ``CustomAction`` WHERE ``Action``='OpenInstalledApp'"
	Assert-Msi ( [int] $openType -eq 66 ) 'failure to open a GUI after a successful install must be nonfatal'
	$checkType = Get-DbValue $db "SELECT ``Type`` FROM ``CustomAction`` WHERE ``Action``='CheckRuntimeFiles'"
	Assert-Msi ( [int] $checkType -eq 1 ) 'pre-install file and active-session checks must still fail closed'
	$summary = $db.SummaryInformation( 0 )
	Assert-Msi ( $summary.Property(7) -ceq 'x64;1033' -and $summary.Property(15) -eq 10 ) 'expected x64 per-user embedded cabinet'

	$image = Join-Path $work 'image'
	Invoke-Installer "/a `"$package`" TARGETDIR=`"$image`""
	$expanded = ( Get-ChildItem -LiteralPath $image -Filter 'Setup.cmd' -File -Recurse ).DirectoryName
	Assert-Msi ( $expanded -and ( @( $expanded ).Count -eq 1 ) ) 'administrative image missing a unique runtime directory'
	$files = @( Get-ChildItem -LiteralPath $payload -Recurse -File -Force )
	Assert-Msi ( @( Get-ChildItem -LiteralPath $expanded -Recurse -File -Force ).Count -eq $files.Count ) 'payload count mismatch'

	foreach ( $file in $files ) {
		$target = Join-Path $expanded ( $file.FullName.Substring( $payload.Length + 1 ) )
		Assert-Msi ( ( Get-FileHash -LiteralPath $target ).Hash -ceq ( Get-FileHash -LiteralPath $file.FullName ).Hash ) "file mismatch for $($file.Name)"
	}

	Write-Output "PASS  MSI metadata and all $($files.Count) runtime files match the portable release."

	if ( $Lifecycle ) {
		Test-DesktopLaunchPolicy $payload
		$script:canOpenUnelevated = $false
		Test-UnelevatedLaunch $payload
		$callerHasDesktop = [OpenInstalledUserApp]::HasInteractiveDesktop
		$callerSession    = [Diagnostics.Process]::GetCurrentProcess().SessionId
		Write-Output "Installer test session $callerSession, interactive desktop: $callerHasDesktop."
		$token        = [guid]::NewGuid().ToString( 'N' )
		$upgrade      = New-TestId
		$oldProduct   = New-TestId
		$newProduct   = New-TestId
		$componentIds = @{}
		$location     = Join-Path $work 'installed'
		$shortcut     = Join-Path ( [Environment]::GetFolderPath( 'Programs' ) ) "MSI test $token.lnk"
		$sentinel     = Join-Path $location 'operator-file.txt'
		$noLaunchId   = New-TestId
		$products     = @( $oldProduct, $newProduct, $noLaunchId )
		$priorBuild   = $package
		$expectedAdapter = ( Get-FileHash -LiteralPath ( Join-Path $payload 'AgentsWSL-OpenSSH.exe' ) ).Hash

		if ( $SameVersionMsiPath ) {
			$priorBuild = ( Get-Item -LiteralPath $SameVersionMsiPath ).FullName
			$priorDb    = $installer.OpenDatabase( $priorBuild, 0 )

			try {
				$prior = Get-MsiIdentity $priorDb
				Assert-Msi ( $prior.Family -eq $identity.Family ) 'independent builds must share an upgrade code'
				Assert-Msi ( $prior.Package -ne $identity.Package -and $prior.Product -ne $identity.Product ) 'independent builds need distinct package and product codes'
			} finally {
				[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $priorDb )
			}

			# Independently compiled releases can carry different, equally versioned executables.
			$priorImage = Join-Path $work 'comparison-image'
			Invoke-Installer "/a `"$priorBuild`" TARGETDIR=`"$priorImage`""
			$priorAdapters = @( Get-ChildItem -LiteralPath $priorImage -Filter 'AgentsWSL-OpenSSH.exe' -File -Recurse )
			Assert-Msi ( $priorAdapters.Count -eq 1 ) 'comparison build is missing its adapter'
			$expectedAdapter = ( Get-FileHash -LiteralPath $priorAdapters[0].FullName ).Hash

			$setup      = ( Get-Item -LiteralPath $SetupPath ).FullName
			$launcher   = [Reflection.Assembly]::Load( [IO.File]::ReadAllBytes( $setup ) ).GetType( 'SetupLauncher', $true )
			$options    = $launcher.GetMethod( 'GetInstallerArguments', [Reflection.BindingFlags]'Static,NonPublic' )
			$cached     = Test-SetupCache $launcher
			$rebuiltId  = New-TestId
			$products  += $rebuiltId
			$rebuilt    = New-FixtureMsi 'rebuilt' '0.0.2' $rebuiltId $cached
		}

		$first = New-FixtureMsi 'old' '0.0.1' $oldProduct
		$next  = New-FixtureMsi 'new' '0.0.2' $newProduct $priorBuild
		$noLaunch = New-FixtureMsi 'no-launch' '0.0.1' $noLaunchId
		Initialize-FixtureTray $location
		$other = Join-Path $work 'another install'
		Initialize-FixtureTray $other
		$legacy = Join-Path $location 'legacy-tray'
		$cleaned = $false
		[GC]::Collect()
		[GC]::WaitForPendingFinalizers()

		try {
			Invoke-Installer "/i `"$noLaunch`" INSTALLDIR=`"$location`""
			$receipt = Join-Path $location 'open-attempt.txt'
			if ( -not [IO.File]::Exists( $receipt ) -or [IO.File]::ReadAllText( $receipt ) -cnotmatch '^(\d+) (True|False) 37$' ) {
				Write-LaunchDiagnostics
				throw 'MSI: the failed launch action did not record its attempt.'
			}
			$actionSession    = [int] $Matches[1]
			$actionHasDesktop = $actionSession -ne 0 -and $Matches[2] -ceq 'True'
			Write-Output "Installer action session $actionSession, visible window station: $($Matches[2])."
			Assert-Msi ( $installer.ProductState( $noLaunchId ) -eq 5 -and
				[IO.File]::Exists( ( Join-Path $location 'AgentsWSL.exe' ) ) -and
				@( Get-ChildItem -LiteralPath $location -Filter 'started-*' ).Count -eq 0 ) 'a failed final launch invalidated a completed install or started another tray'
			Invoke-Installer "/x $noLaunchId INSTALLDIR=`"$location`""
			Assert-Msi ( $installer.ProductState( $noLaunchId ) -eq -1 ) 'uninstall failed after a launch error'
			Write-Output 'PASS  Windows Installer reports a successful installation even when the final launch fails.'

			if ( $actionHasDesktop ) { [IO.File]::WriteAllText( $legacy, '' ) }
			$adapter = Join-Path $location 'AgentsWSL-OpenSSH.exe'
			[IO.File]::WriteAllText( $adapter, 'held by another program' )
			$locked = [IO.File]::OpenRead( $adapter )
			try {
				Invoke-Installer "/i `"$first`" INSTALLDIR=`"$location`"" 1603 'Setup could not replace the SSH adapter'
				Assert-Msi ( $installer.ProductState( $oldProduct ) -eq -1 ) 'a blocked install registered the app'
				Assert-Msi ( [IO.File]::ReadAllText( $adapter ) -ceq 'held by another program' ) 'a blocked install changed the locked file'
			} finally { $locked.Dispose() }
			[IO.File]::Delete( $adapter )

			Test-CancelInstall $first $location
			Invoke-Installer "/i `"$first`" INSTALLDIR=`"$location`""
			$launches = 1
			$trayInstance = Wait-FixtureTray $location $launches
			[IO.File]::Delete( $legacy )
			Assert-Msi ( [IO.File]::Exists( $shortcut ) ) 'installer did not create its Start shortcut'
			[IO.File]::WriteAllText( $sentinel, 'operator-owned' )
			[IO.File]::Delete( ( Join-Path $location 'Setup.cmd' ) )
			Invoke-Installer "/fa `"$first`" INSTALLDIR=`"$location`""
			Assert-Msi ( [IO.File]::Exists( ( Join-Path $location 'Setup.cmd' ) ) ) 'repair failed to restore a missing file'
			$trayInstance = Wait-FixtureTray $location (++$launches) $trayInstance
			$maintenance = "/i `"$first`" INSTALLDIR=`"$location`""
			Invoke-Installer "$maintenance REINSTALL=ALL AGENTSUBSYSTEM_DEFEROPEN=1"
			Assert-Msi ( [IO.File]::Exists( ( Join-Path $location "closed-$trayInstance" ) ) -and
				@(Get-ChildItem -LiteralPath $location -Filter 'started-*').Count -eq $launches ) 'source setup must defer opening until provisioning finishes'
			Invoke-Installer $maintenance
			$trayInstance = Wait-FixtureTray $location (++$launches) $trayInstance
			$upgradeArgs = "/i `"$next`" INSTALLDIR=`"$location`""
			[IO.File]::Copy( ( Join-Path $location 'AgentsWSL.exe' ), ( Join-Path $other 'AgentsWSL.exe' ) )
			$unrelated = Start-Process -FilePath ( Join-Path $other 'AgentsWSL.exe' ) -WindowStyle Hidden -PassThru

			try {
				$null = Wait-FixtureTray $other 1 -Manual
				$transport = Start-FixtureTransport $location
				try {
					Assert-FixtureRoundTrip $transport 'before'
					Invoke-Installer $upgradeArgs
					Assert-FixtureRoundTrip $transport 'after'
					$trayInstance = Wait-FixtureTray $location (++$launches) $trayInstance
					Assert-Msi ( -not $unrelated.HasExited ) 'upgrading one installation closed a launcher in another directory'
					Assert-Msi ( (Get-FileHash -LiteralPath $adapter).Hash -ceq $expectedAdapter ) 'new sessions would still use the old adapter'
					Write-Output 'PASS  Fresh install, repair and upgrade follow desktop launch policy; the previous transport still exchanges data on the same connection.'
				} finally {
					$transport.StandardInput.Close()
					Assert-Msi ( $transport.WaitForExit( 10000 ) ) 'inert session failed to finish'
					$transport.Dispose()
				}
			} finally {
				Stop-FixtureTray $other
				$unrelated.Dispose()
			}
			Assert-Msi ( $installer.ProductState( $oldProduct ) -eq -1 -and $installer.ProductState( $newProduct ) -eq 5 ) 'major upgrade failed to replace the old product'
			Assert-Msi ( ( Test-Path -LiteralPath ( Join-Path $location 'README.UpdateTest.md' ) ) -and
				-not ( Test-Path -LiteralPath ( Join-Path $location 'README.md' ) ) ) 'upgrade did not replace the old application files'
			$current = $newProduct

			if ( $SameVersionMsiPath ) {
				$install = $options.Invoke( $null, @( [string] $rebuilt ) )
				Assert-Msi ( $install -ceq "/i `"$rebuilt`"" ) 'setup chose repair for an independent build'
				Invoke-Installer "$install INSTALLDIR=`"$location`" TESTROLLBACK=1" 1603
				Assert-Msi ( @(Get-ChildItem -LiteralPath $location -Filter 'started-*').Count -eq $launches ) 'rolling back an upgrade launched an app'
				Assert-Msi ( $installer.ProductState( $newProduct ) -eq 5 -and $installer.ProductState( $rebuiltId ) -eq -1 -and
					[IO.File]::Exists( ( Join-Path $location 'README.UpdateTest.md' ) ) -and
					-not [IO.File]::Exists( ( Join-Path $location 'README.md' ) ) ) 'a failed rebuild did not restore the previous installation'

				Invoke-Installer "$install INSTALLDIR=`"$location`""
				$trayInstance = Wait-FixtureTray $location (++$launches) $trayInstance
				$current = $rebuiltId
				Assert-Msi ( $installer.ProductState( $newProduct ) -eq -1 -and $installer.ProductState( $current ) -eq 5 ) 'same-version upgrade failed to replace the first build'
				Assert-Msi ( [IO.File]::Exists( ( Join-Path $location 'README.md' ) ) -and
					-not [IO.File]::Exists( ( Join-Path $location 'README.UpdateTest.md' ) ) ) 'same-version upgrade left stale files'

				foreach ( $file in $files ) {
					$target = Join-Path $location ( $file.FullName.Substring( $payload.Length + 1 ) )
					if ( $file.DirectoryName -eq $payload -and $file.Name -ceq 'AgentsWSL.ps1' ) { $target = Join-Path $location 'Fixture.Payload.ps1' }
					Assert-Msi ( ( Get-FileHash -LiteralPath $target ).Hash -ceq ( Get-FileHash -LiteralPath $file.FullName ).Hash ) "rebuild left a stale $($file.Name)"
				}

				# Reinstall the identical product from a new cache with the setup EXE's original filename.
				# Keep the second cache outside the digest directory to avoid exceeding MSI path limits.
				$requested = Join-Path $work 'Other Cache'
				[void] [IO.Directory]::CreateDirectory( $requested )
				$copy = Join-Path $requested ( [IO.Path]::GetFileName( $cached ) )
				[IO.File]::Copy( $rebuilt, $copy )
				$repair = $options.Invoke( $null, @( [string] $copy ) )
				Assert-Msi ( $repair -ceq "/i `"$copy`" REINSTALL=ALL REINSTALLMODE=vamus" ) 'setup omitted repair flags for the installed package'
				$setupFile = Join-Path $location 'Setup.cmd'
				$expected  = ( Get-FileHash -LiteralPath $setupFile ).Hash
				$code      = $installer.ProductInfo( $current, 'PackageCode' )
				[IO.File]::Delete( $setupFile )
				Invoke-Installer "$repair INSTALLDIR=`"$location`""
				$trayInstance = Wait-FixtureTray $location (++$launches) $trayInstance
				Assert-Msi ( ( Get-FileHash -LiteralPath $setupFile ).Hash -ceq $expected -and
					$installer.ProductInfo( $current, 'PackageCode' ) -eq $code ) 'reinstall failed to restore the file and retain the same package'
				Write-Output 'PASS  Independent same-version MSI builds, rollback, setup cache and cross-directory reinstall.'
			}

			Invoke-Installer "/i `"$first`" INSTALLDIR=`"$location`"" 1603
			Assert-Msi ( $installer.ProductState( $current ) -eq 5 -and [IO.File]::Exists( $shortcut ) ) 'the rejected downgrade damaged the installed build'
			Invoke-Installer "/x $current INSTALLDIR=`"$location`""
			Assert-Msi ( @(Get-ChildItem -LiteralPath $location -Filter 'started-*').Count -eq $launches ) 'a failed upgrade, downgrade or uninstall opened an extra app'
			Assert-Msi ( -not [IO.File]::Exists( $shortcut ) ) 'Start shortcut survived uninstall'
			Assert-Msi ( -not [IO.File]::Exists( ( Join-Path $location 'AgentsWSL.exe' ) ) ) 'application file survived uninstall'
			Assert-Msi ( -not [IO.Directory]::Exists( ( Join-Path $location '.agentswsl-ssh-update' ) ) ) 'the released adapter backup survived uninstall'
			Assert-Msi ( [IO.File]::ReadAllText( $sentinel ) -ceq 'operator-owned' ) 'uninstall removed an unrelated file'
			Write-Output 'PASS  Isolated MSI install, repair, upgrade, downgrade rejection and uninstall.'
		} finally {
			Stop-FixtureTray $location
			foreach ( $product in $products ) {
				if ( $installer.ProductState( $product ) -in 1, 5 ) {
					Invoke-Installer "/x $product INSTALLDIR=`"$location`""
				}
				Assert-Msi ( $installer.ProductState( $product ) -eq -1 ) 'the fixture is still registered'
			}
			$cleaned = $true
		}
	}
} finally {
	foreach ( $object in $summary, $db, $installer ) {
		if ( $object ) {
			[void] [Runtime.InteropServices.Marshal]::FinalReleaseComObject( $object )
		}
	}

	[GC]::Collect()
	[GC]::WaitForPendingFinalizers()

	# Keep the original MSI source if Windows still needs it for cleanup.
	if ( $cleaned -and [IO.Directory]::Exists( $work ) -and ( Split-Path -Parent ( Resolve-Path -LiteralPath $work ).Path ) -eq $tempRoot ) {
		[IO.Directory]::Delete( $work, $true )
	}
}
