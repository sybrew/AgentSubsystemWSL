# Tests that create ordinary projects or profiles need a physical parent.
# Resolve the runner's temp directory or an explicit test-owned substitute.
param( [string] $TemporaryDirectory = [IO.Path]::GetTempPath() )

$ErrorActionPreference = 'Stop'
$root = [IO.DirectoryInfo]::new( $TemporaryDirectory )

# Avoid compiling the native helper on the usual, unredirected path.
for ( $part = $root; $null -ne $part; $part = $part.Parent ) {
	if ( -not $part.Exists ) { throw 'The test temporary directory is unavailable.' }
	if ( $part.Attributes -band [IO.FileAttributes]::ReparsePoint ) { break }
}

if ( $null -eq $part ) {
	return $root.FullName.TrimEnd( '\' ) + '\'
}

if ( -not ( 'FixtureDirectory' -as [type] ) ) {
	Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

public static class FixtureDirectory {
	[DllImport( "kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true )]
	private static extern SafeFileHandle CreateFileW( string name, uint access, uint share, IntPtr security,
		uint disposition, uint flags, IntPtr template );

	[DllImport( "kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true )]
	private static extern uint GetFinalPathNameByHandleW( SafeFileHandle file, StringBuilder path, uint size, uint flags );

	public static string Resolve( string directory ) {

		const uint openExisting = 3;
		const uint backupSemantics = 0x02000000;
		var path = new StringBuilder( 32768 );

		using ( var file = CreateFileW( directory, 0, 7, IntPtr.Zero, openExisting, backupSemantics, IntPtr.Zero ) ) {
			if ( file.IsInvalid )
				throw new Win32Exception( Marshal.GetLastWin32Error() );

			uint size = GetFinalPathNameByHandleW( file, path, (uint) path.Capacity, 0 );

			if ( size == 0 || size >= path.Capacity )
				throw new Win32Exception( Marshal.GetLastWin32Error() );
		}

		return path.ToString();
	}
}
'@
}

$physical = [FixtureDirectory]::Resolve( $root.FullName )

if ( $physical -notmatch '^\\\\\?\\[A-Za-z]:\\' ) {
	throw 'The Windows tests need a temporary directory on a local drive.'
}

return $physical.Substring( 4 ).TrimEnd( '\' ) + '\'
