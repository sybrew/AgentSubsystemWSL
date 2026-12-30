# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Render the application with illustrative data. Run in a fresh Windows PowerShell STA process.
[CmdletBinding()]
param( [string] $OutputDirectory )

$ErrorActionPreference = 'Stop'

if ( [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA' ) {
	throw 'Run this script with powershell.exe -STA -NoProfile -File.'
}

$root = Split-Path -Parent $PSScriptRoot

if ( -not $OutputDirectory ) {
	$OutputDirectory = Join-Path $root '.github/assets'
}

Add-Type -AssemblyName System.Windows.Forms,System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class ReadmeDisplay {
	[DllImport( "user32.dll" )]
	public static extern IntPtr SetThreadDpiAwarenessContext( IntPtr value );

	[DllImport( "user32.dll" )]
	private static extern bool PrintWindow( IntPtr window, IntPtr context, uint flags );

	[DllImport( "user32.dll" )]
	private static extern bool ShowWindow( IntPtr window, int command );

	[DllImport( "dwmapi.dll" )]
	private static extern int DwmSetWindowAttribute( IntPtr window, int attribute, ref int value, int size );

	public static void ShowFixture( Form form ) {
		const int SW_SHOWNOACTIVATE = 4;
		ShowWindow( form.Handle, SW_SHOWNOACTIVATE );
	}

	private static void RemovePrintSeam( Bitmap window, int clientTop ) {

		// PrintWindow adds a frame pixel where the matching caption and tab backgrounds meet.
		// Only replace a solid stripe if both of its neighbors are the same solid color.
		if ( clientTop <= 0 || clientTop >= window.Height - 1 ) return;
		Color background = window.GetPixel( 0, clientTop + 1 );
		Color stripe = window.GetPixel( 0, clientTop );
		if ( stripe == background ) return;

		for ( int x = 0; x < window.Width; ++x ) {
			if ( window.GetPixel( x, clientTop ) != stripe
				|| window.GetPixel( x, clientTop - 1 ) != background
				|| window.GetPixel( x, clientTop + 1 ) != background )
				return;
		}

		for ( int x = 0; x < window.Width; ++x )
			window.SetPixel( x, clientTop, background );
	}

	public static void SaveWindow( Form form, string path ) {

		// Print the fixture window with its child controls in native stacking order.
		const uint RenderFullContent = 2;
		const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
		int square = 1; // DWMWCP_DONOTROUND
		Marshal.ThrowExceptionForHR( DwmSetWindowAttribute(
			form.Handle, DWMWA_WINDOW_CORNER_PREFERENCE, ref square, sizeof( int )
		) );

		using ( var image = new Bitmap( form.Width, form.Height ) ) {
			using ( var graphics = Graphics.FromImage( image ) ) {
				var context = graphics.GetHdc();

				try {
					if ( !PrintWindow( form.Handle, context, RenderFullContent ) ) {
						throw new InvalidOperationException( "Windows could not render the example window." );
					}
				} finally {
					graphics.ReleaseHdc( context );
				}
			}

			// Keep the caption and client area, excluding the native resize frame.
			Rectangle visible = form.RectangleToScreen( form.ClientRectangle );
			visible.Offset( -form.Left, -form.Top );

			visible = Rectangle.FromLTRB( visible.Left, SystemInformation.BorderSize.Height, visible.Right, visible.Bottom );

			using ( var window = image.Clone( visible, image.PixelFormat ) ) {
				RemovePrintSeam( window, window.Height - form.ClientSize.Height );
				window.Save( path, ImageFormat.Png );
			}
		}
	}
}
'@ -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll'
# Use native pixels. Printing a DPI-virtualized window blurs the controls.
$previousDpi = [ReadmeDisplay]::SetThreadDpiAwarenessContext( [IntPtr]::new( -4 ) )
[Windows.Forms.Application]::EnableVisualStyles()
[Windows.Forms.Application]::SetUnhandledExceptionMode( 'ThrowException' )
[Windows.Forms.Application]::SetCompatibleTextRenderingDefault( $false )
$controls = ( Get-ChildItem -LiteralPath ( Join-Path $root 'windows' ) -Filter 'AgentsWSL.*.cs' -File ).FullName
Add-Type -Path $controls -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. ( Join-Path $root 'app/AgentsWSL.Policy.ps1' )
. ( Join-Path $root 'app/AgentsWSL.Apps.ps1' )
. ( Join-Path $root 'app/AgentsWSL.Updates.ps1' )
. ( Join-Path $root 'app/AgentsWSL.Window.ps1' )

# Give the catalog a fixed set of installed apps, independent of the computer used to render it.
function Test-UiSshEnrolled ( $App ) { return $App -in 'grok-build','codex','vscode' }

function Test-UiNativeAntigravity { return $true }

function Get-UiT3DesktopState { return 'Missing' }

function Get-UiClaudeDesktopState { return 'Missing' }

function Get-UiHostMemoryBytes { return 16GB }

function Get-UiProcessorCount { return 8 }

function Get-AgentsSignInState { return @{ Enabled = $true; Blocked = $false } }

# Render one full minute from example counters without querying a running distro.
function Get-ReadmeResourceSamples {

	$total = ( Get-UiHostMemoryBytes ) / 2
	$cpu   = @( 3, 4, 3, 2, 4, 5, 6, 4, 4, 5, 4, 3, 3, 4, 5, 4, 3, 3, 4 )

	for ( $second = 0; $second -le 60; $second++ ) {
		$receive = [Math]::Max( 0, 1 - [Math]::Abs( $second - 22 ) / 3 )
		$write   = [Math]::Max( 0, 1 - [Math]::Abs( $second - 23 ) / 2 )
		$read    = [Math]::Max( 0, 1 - [Math]::Abs( $second - 5 ) / 2 )
		$used    = 1GB + [Math]::Min( $second, 25 ) * 8MB

		[AgentsWSL.ResourceSample]@{
			Time              = $second
			CpuPercent        = $cpu[ $second % $cpu.Count ] + 12 * $read + 30 * $write
			MemoryUsedPercent = 100 * $used / $total
			MemoryUsedBytes   = $used
			MemoryTotalBytes  = $total
			PsiSomePercent    = 0
			PsiFullPercent    = 0
			NetRx             = 420 + 280KB * $receive
			NetTx             = 12KB * $receive
			DiskRead          = 192KB * $read
			DiskWrite         = 576KB * $write
		}
	}
}

function Test-AgentsLaunchPolicy { return $true }

function Test-UiExternalWorker { return $false }

function Test-UiProtectionReady { return $true }

function Start-UiSoftwareInventory {}

# Never read live environments or open a connection while capturing examples.
function New-UiServiceReader { throw 'README images must use example servers.' }

function Set-ReadmeServers {

	$session = '0123456789abcdef'
	$sites   = foreach ( $number in 1, 2 ) {
		@{
			Workspace = 'WordPress comparison'
			Session   = $session
			Worker    = $number
			State     = 'Running'
			Site      = "/home/agent/.local/share/agentswsl/services/$session/$number/site"
			Url       = "http://127.0.0.1:$( 41000 + $number )/"
			Database  = "agents${session}w$number"
			Tables    = 12
			Bytes     = ( 2MB + $number * 256KB )
			Mysql     = $true
			Php       = $true
			Http      = $true
			Redis     = $false
			Keep      = $true
		}
	}
	Set-UiServicesView -Rows $sites -Tools @( 'mysql', 'php', 'nginx', 'phpmyadmin' ) -ServersEnabled $true -SelectSession $session

	$view = $script:servicesView

	if ( $view.List.Rows.Count -ne $sites.Count -or $view.Path.Text -cne $sites[0].Site -or
		$view.Database.Text -cne $sites[0].Database -or -not $view.Inspect.Enabled ) {
		throw 'The Servers page does not match the example environment.'
	}

	foreach ( $item in $view.List.Rows ) {
		$site = $sites[$item.Index]

		if ( $item.Tag -ne $site -or $item.Cells['Site'].Value -cne $site.Url -or
			$item.Cells['Site'] -isnot [Windows.Forms.DataGridViewLinkCell] ) {
			throw 'Unexpected site on the Servers page.'
		}
	}
}

function Get-UiThemeMode { return 'Dark' }

$pages = [ordered]@{
	'Home'          = 'home.png'
	'Folder access' = 'folder-access.png'
	'Inbox'         = 'inbox.png'
	'Servers'       = 'servers.png'
	'WSL resources' = 'wsl-resources.png'
}
$script:config              = Import-PowerShellDataFile -LiteralPath ( Join-Path $root 'config/sandbox.psd1' )
$script:config.InboxWindows = 'C:\Examples\Inbox'
$script:config.Folders      = @(
	@{ Windows = 'C:\Examples\Reference'; Mount = '/work/reference'; Access = 'read-only' }
	@{ Windows = 'C:\Examples\Website';   Mount = '/work/website';   Access = 'read-write' }
)
$script:config['NamedWorkspaces'] = @(@{
	Name    = 'Website and reference'
	Folders = @($script:config.Folders)
})
$script:config['ActiveWorkspace'] = 'Website and reference'
$script:mountState      = [pscustomobject]@{ Status = 'Verified'; Folders = $script:config.Folders }
$script:mountProcess    = $null
$script:mountBusy       = $false
$script:protectionState = 'Ready'
$script:uiFont          = [Drawing.Font]::new( 'Segoe UI', 9 )

foreach ( $command in 'grok','codex','agy','bash','claude','opencode' ) {
	[void] $script:homeChecked.Add( $command )

	if ( $command -ne 'claude' ) {
		[void] $script:homeAvailable.Add( $command )
	}
}

$fixture = Join-Path ( [IO.Path]::GetTempPath() ) ( 'agentswsl-readme-' + [guid]::NewGuid().ToString( 'N' ) )
[void] [IO.Directory]::CreateDirectory( $fixture )
$script:configPath = Join-Path $fixture 'fixture.psd1'
$script:form       = $null

try {
	New-AgentsMainForm
	$script:form.ShowInTaskbar = $false
	$script:form.Opacity       = 0
	$scale = $script:form.CurrentAutoScaleDimensions.Width / 96.0
	$script:form.ClientSize    = [Drawing.Size]::new( [int]( 840 * $scale ), [int]( 555 * $scale ) )
	$script:form.StartPosition = 'Manual'
	$script:form.Location      = [Drawing.Point]::new( -16000, -16000 )
	[ReadmeDisplay]::ShowFixture( $script:form )
	$script:folders.UpdateMetrics( [int]$script:form.MonitorDpi )
	# The nonactivating fixture bypasses the normal Load handlers.
	Set-UiResourceLayout $script:resourceCharts.Parent $script:form.MonitorDpi
	Set-UiVmIndicator 'Online'

	if ( $script:folders.Rows.Count -ne $script:config.Folders.Count -or
		$script:inboxBox.Text -cne $script:config.InboxWindows ) {
		throw 'The folder list or inbox does not match the example configuration.'
	}

	for ( $i = 0; $i -lt $script:config.Folders.Count; $i++ ) {
		$row    = $script:folders.Rows[$i]
		$folder = $script:config.Folders[$i]

		if ( $row.Cells['Windows'].Value -cne $folder.Windows -or $row.Cells['Mount'].Value -cne $folder.Mount ) {
			throw 'An unexpected path is visible on the Folder access page.'
		}
	}

	foreach ( $entry in $pages.GetEnumerator() ) {
		$script:tabs.SelectTab( $entry.Key )
		[Windows.Forms.Application]::DoEvents()

		if ( $script:tabs.SelectedTab.Name -cne $entry.Key ) {
			throw "Could not render $($entry.Key)."
		}

		if ( $entry.Key -eq 'Servers' ) {
			Set-ReadmeServers
			[Windows.Forms.Application]::DoEvents()
			foreach ( $field in 'Database', 'Detail', 'Storage' ) {
				if ( $script:servicesView[$field].Left -ne $script:servicesView.Path.Left ) {
					throw "Misaligned Servers detail ($field) in the example window."
				}
			}
		} elseif ( $entry.Key -eq 'WSL resources' ) {
			$script:form.ClientSize = [Drawing.Size]::new( [int]( 840 * $scale ), [int]( 630 * $scale ) )
			$samples = @( Get-ReadmeResourceSamples )
			Update-UiResourceCharts @{ Now = 60; State = 'Running'; Samples = $samples }
			[Windows.Forms.Application]::DoEvents()
		}
		[ReadmeDisplay]::SaveWindow( $script:form, ( Join-Path $fixture $entry.Value ) )
	}

	$output = [IO.Directory]::CreateDirectory( $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath( $OutputDirectory ) )

	foreach ( $file in $pages.Values ) {
		[IO.File]::Copy( ( Join-Path $fixture $file ), ( Join-Path $output.FullName $file ), $true )
	}

	if ( $output.FullName.TrimEnd( '\' ) -eq [IO.Path]::GetFullPath( ( Join-Path $root '.github/assets' ) ) ) {
		& python -B ( Join-Path $PSScriptRoot 'readme-images.py' ) --record

		if ( $LASTEXITCODE ) {
			throw 'Could not record the refreshed README images.'
		}
	}
} finally {
	if ( $script:form ) {
		$script:form.Dispose()
	}
	$script:uiFont.Dispose()
	[void] [ReadmeDisplay]::SetThreadDpiAwarenessContext( $previousDpi )

	foreach ( $file in $pages.Values ) {
		[IO.File]::Delete( ( Join-Path $fixture $file ) )
	}
	[IO.Directory]::Delete( $fixture )
}
