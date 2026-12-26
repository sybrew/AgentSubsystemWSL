$ErrorActionPreference = 'Stop'

if ( -not [Environment]::UserInteractive ) {
	Write-Output 'SKIP Native folder picker requires a Windows desktop session.'

	return
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -Path (Join-Path $PSScriptRoot '..\windows\AgentsWSL.FolderDialog.cs')
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class FolderPickerTestWindow {
	[DllImport( "user32.dll" )]
	static extern IntPtr GetDlgItem( IntPtr dialog, int id );

	[DllImport( "user32.dll" )]
	static extern bool PostMessage( IntPtr handle, uint message, IntPtr wp, IntPtr lp );

	[DllImport( "user32.dll" )]
	static extern bool IsWindowEnabled( IntPtr handle );
	delegate bool EnumCallback( IntPtr hwnd, IntPtr data );

	[DllImport( "user32.dll" )]
	static extern bool EnumThreadWindows( uint tid, EnumCallback callback, IntPtr data );

	[DllImport( "kernel32.dll" )]
	static extern uint GetCurrentThreadId();

	[DllImport( "user32.dll", CharSet = CharSet.Unicode )]
	static extern int GetWindowText( IntPtr hwnd, StringBuilder s, int n );

	[DllImport( "user32.dll" )]
	static extern bool IsWindowVisible( IntPtr handle );

	[DllImport( "user32.dll", CharSet = CharSet.Unicode )]
	static extern bool SetDlgItemText( IntPtr dialog, int id, string text );

	// edt1 is the common dialog's native filename field. The initial hidden
	// field is replaced while Explorer initializes the folder view.
	const int FileNameEdit = 0x480;

	public static bool EnterFolders( IntPtr dialog, string paths ) {

		IntPtr field = GetDlgItem( dialog, FileNameEdit );

		return field != IntPtr.Zero && IsWindowVisible( field ) && IsWindowEnabled( field )
			&& SetDlgItemText( dialog, FileNameEdit, paths );
	}

	public static bool HasEnteredFolders( IntPtr dialog, string paths ) {

		var actual = new StringBuilder( paths.Length + 2 );
		GetWindowText( GetDlgItem( dialog, FileNameEdit ), actual, actual.Capacity );

		return actual.ToString() == paths;
	}

	public static IntPtr OwnDialog( string title ) {

		IntPtr found = IntPtr.Zero;
		EnumThreadWindows( GetCurrentThreadId(), delegate( IntPtr hwnd, IntPtr data ) {
			var caption = new StringBuilder( 160 );
			GetWindowText( hwnd, caption, caption.Capacity );

			if ( caption.ToString() != title )
				return true;

			found = hwnd;

			return false;
		}, IntPtr.Zero );

		return found;
	}

	public static bool Click( IntPtr dialog, int id ) {

		IntPtr button = GetDlgItem( dialog, id );

		return button != IntPtr.Zero && IsWindowEnabled( button ) && PostMessage(
			button,
			0xf5,
			IntPtr.Zero,
			IntPtr.Zero
		); // BM_CLICK
	}

	public static bool Dismiss( IntPtr dialog ) {
		return dialog != IntPtr.Zero && PostMessage(
			dialog,
			0x10,
			IntPtr.Zero,
			IntPtr.Zero
		); // WM_CLOSE
	}
}
'@
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Apply.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')
$title                = 'AgentSubSystem folder picker test ' + [guid]::NewGuid().ToString('N')
$fixtureParent        = & "$PSScriptRoot\Get-FixtureRoot.ps1"
$area                 = [IO.Directory]::CreateDirectory((Join-Path $fixtureParent $title))
$projects             = $area.CreateSubdirectory('Projects')
$fixture              = $projects.CreateSubdirectory('Example')
$other                = $projects.CreateSubdirectory('Other')
$script:configPath    = Join-Path $area.FullName 'settings.psd1'
$script:WorkPrefix    = '/work'
$script:mountBusy     = $false
$script:inboxBox      = @{ Text = '' }
$script:confirmations = 0
$script:syncs         = 0

function Test-UiExternalWorker { return $false }

function Confirm-UiAction { $script:confirmations++; return $true }

function Start-UiSync { $script:syncs++ }

function Show-UiFolderNotice ($Message) { throw $Message }

function Remove-PickerFixture {

	$current = Get-Item -LiteralPath $area.FullName -Force

	if ( $current.Name -cne $title -or $current.Parent.FullName.TrimEnd('\') -ne $fixtureParent.TrimEnd('\') -or $current.LinkType ) {
		throw 'Unexpected folder picker fixture path.'
	}
	Remove-Item -LiteralPath $current.FullName -Recurse -Force
}
$inputPaths  = '"{0}" "{1}"' -f $fixture.FullName, $other.FullName
$firstDialog = [IntPtr]::Zero
$stage       = 'Select'
$calls       = 0
$watch       = [Diagnostics.Stopwatch]::StartNew()
$validator   = {
	param($paths)
	if ( $paths.Count -ne 2 -or $paths -notcontains $fixture.FullName -or $paths -notcontains $other.FullName ) {
		throw "Expected two test folders, received $($paths.Count)."
	}
	$script:calls++

	if ( $calls -eq 1 ) {
		return 'Choose another fixture.'
	}

	return (Get-UiFolderSelectionMessage $paths)
}
$timer          = New-Object Windows.Forms.Timer
$timer.Interval = 200
$timer.Add_Tick({
	$dialog  = [FolderPickerTestWindow]::OwnDialog($title)
	$warning = [FolderPickerTestWindow]::OwnDialog('Choose another folder')

	if ( $watch.Elapsed.TotalSeconds -gt 25 ) {
		[Console]::Error.WriteLine("Folder picker stopped during $stage after $calls validation calls.")
		Remove-PickerFixture
		[Environment]::Exit(1)
	}

	switch ( $script:stage ) {
		'Select' {
			if ( $dialog -ne [IntPtr]::Zero -and [FolderPickerTestWindow]::EnterFolders($dialog, $inputPaths) ) {
				$script:firstDialog = $dialog
				$script:stage       = 'ConfirmSelection'
			}
		}
		'ConfirmSelection' {
			if ( -not [FolderPickerTestWindow]::HasEnteredFolders($dialog, $inputPaths) ) {
				$script:stage = 'Select'
			} elseif ( [FolderPickerTestWindow]::Click($dialog, 1) ) {
				$script:stage = 'Acknowledge'
			}
		}
		'Acknowledge' {
			if ( [FolderPickerTestWindow]::Dismiss($warning) ) {
				$script:stage = 'Retry'
			}
		}
		'Retry' {
			if ( $warning -eq [IntPtr]::Zero -and $dialog -eq $script:firstDialog -and [FolderPickerTestWindow]::Click($dialog, 1) ) {
				$script:stage = 'Accepted'
			}
		}
		'Cancel' {
			if ( [FolderPickerTestWindow]::Click($dialog, 2) ) {
				$script:stage = 'Cancelled'
			}
		}
	}
})

try {
	$settings               = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '..\config\sandbox.psd1')
	$settings.InboxWindows  = Join-Path $area.FullName 'Inbox'
	$settings.VhdxDirectory = Join-Path $area.FullName 'Distro'
	Save-SandboxConfig $settings $script:configPath
	$timer.Start()
	$result = [AgentsFolderDialog]::Pick([IntPtr]::Zero, $title, $projects.FullName, $validator)

	if ( $result.Count -ne 2 -or $result -notcontains $fixture.FullName -or $result -notcontains $other.FullName -or $calls -ne 2 -or $stage -ne 'Accepted' ) {
		throw "Folder picker validation failed during $stage after $calls calls."
	}
	Add-UiFolder $result
	$saved = Read-UiConfig

	if ( $saved.Folders.Count -ne 2 -or @($saved.Folders | Where-Object { $_.Access -cne 'read-only' }).Count -ne 0 -or
		$script:syncs -ne 1 -or $script:confirmations -ne 0 ) {
		throw 'Adding two projects must save one read-only batch without another prompt.'
	}
	$mounts     = @((New-FstabText $saved) -split '\n' | Where-Object { $_ -match ' drvfs ' })
	$inboxEntry = (ConvertTo-FstabPath $settings.InboxWindows) + ' /dump drvfs ro,'

	if ( $mounts.Count -ne 3 -or -not $mounts[0].StartsWith($inboxEntry) ) {
		throw 'Unexpected mount table after adding a batch.'
	}

	foreach ( $project in $fixture, $other ) {
		# The Shell can normalize the casing of a Windows parent directory.
		$selectedPath = $result | Where-Object { [string]::Equals($_, $project.FullName, [StringComparison]::OrdinalIgnoreCase) }
		$entry        = (ConvertTo-FstabPath $selectedPath) + ' /work/' + $project.Name + ' drvfs ro,'

		if ( @($mounts | Where-Object { $_.StartsWith($entry, [StringComparison]::Ordinal) }).Count -ne 1 ) {
			throw 'A selected folder is missing from the mount table.'
		}
	}
	$script:stage = 'Cancel'
	$watch.Restart()
	$cancelled = [AgentsFolderDialog]::Pick([IntPtr]::Zero, $title, $fixture.FullName, $validator)

	if ( $cancelled -or $calls -ne 2 -or $stage -ne 'Cancelled' ) {
		throw 'Cancelling the picker must leave the selection empty without another validation.'
	}
	Write-Output 'PASS Native picker validates two folders, preserves the selection on retry, applies once, and cancels without writing.'
} finally {
	$timer.Stop()
	$timer.Dispose()
	Remove-PickerFixture
}
