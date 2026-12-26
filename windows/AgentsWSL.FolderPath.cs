// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace AgentsWSL {
	public enum FolderEntryKind { Missing,
		Ordinary,
		CloudFolder,
		UnsupportedReparsePoint }

	public static class FolderPath {
		private const uint BackupSemantics = 0x02000000;
		private const uint OpenReparse     = 0x00200000;
		private const uint MountPointTag   = 0xA0000003;

		[DllImport( "kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true )]
		private static extern SafeFileHandle CreateFileW( string name, uint access, uint share, IntPtr security,
			uint disposition, uint flags, IntPtr template );

		[DllImport( "kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true )]
		private static extern uint GetFinalPathNameByHandleW( SafeFileHandle file, StringBuilder path, uint size, uint flags );

		[DllImport( "kernel32.dll", ExactSpelling = true, SetLastError = true )]
		private static extern bool DeviceIoControl( SafeFileHandle file, uint code, byte[] input, int inputSize,
			[Out] byte[] output, int outputSize, out int returned, IntPtr overlapped );

		private static SafeFileHandle OpenDirectory( string name, uint access, uint flags ) {
			SafeFileHandle file = CreateFileW( name, access, 7, IntPtr.Zero, 3, BackupSemantics | flags, IntPtr.Zero );

			if ( file.IsInvalid )
				throw new Win32Exception( Marshal.GetLastWin32Error() );

			return file;
		}

		// VOLUME_NAME_GUID also resolves a substituted drive to its directory on the original volume.
		public static string VolumeRoot( string root ) {
			StringBuilder path = new StringBuilder( 32768 );

			using ( SafeFileHandle file = OpenDirectory( root, 0, 0 ) ) {
				uint size = GetFinalPathNameByHandleW( file, path, (uint) path.Capacity, 1 );

				if ( size == 0 || size >= path.Capacity )
					throw new Win32Exception( Marshal.GetLastWin32Error() );
			}

			return path.ToString().TrimEnd( '\\' ) + "\\";
		}

		// DrvFS accepts a drive path, but cannot mount a volume GUID directly. Use an
		// NTFS junction whose substitute name never consults the approved drive letter.
		private static byte[] JunctionData( string target ) {
			byte[] substitute = Encoding.Unicode.GetBytes( @"\??\" + target.Substring( 4 ) );
			byte[] display    = Encoding.Unicode.GetBytes( target );
			int length        = 12 + substitute.Length + display.Length;

			if ( length > 16384 - 8 )
				throw new PathTooLongException();

			using ( MemoryStream data = new MemoryStream() )
			using ( BinaryWriter writer = new BinaryWriter( data ) ) {
				writer.Write( MountPointTag );
				writer.Write( (ushort) length );
				writer.Write( (ushort) 0 );
				writer.Write( (ushort) 0 );
				writer.Write( (ushort) substitute.Length );
				writer.Write( (ushort) ( substitute.Length + 2 ) );
				writer.Write( (ushort) display.Length );
				writer.Write( substitute );
				writer.Write( (ushort) 0 );
				writer.Write( display );
				writer.Write( (ushort) 0 );
				return data.ToArray();
			}
		}

		public static void EnsureJunction( string link, string target ) {
			byte[] expected = JunctionData( target );
			int returned;

			if ( Inspect( link ) == FolderEntryKind.Missing ) {
				string stage = link + "." + Guid.NewGuid().ToString( "N" );
				Directory.CreateDirectory( stage );

				try {
					using ( SafeFileHandle file = OpenDirectory( stage, 0x40000000, OpenReparse ) ) {
						if ( !DeviceIoControl( file, 0x900A4, expected, expected.Length, null, 0, out returned, IntPtr.Zero ) )
							throw new Win32Exception( Marshal.GetLastWin32Error() );
					}

					Directory.Move( stage, link );
				} catch {
					Directory.Delete( stage, false );
					throw;
				}
			}

			VerifyJunction( link, expected );
		}

		public static void VerifyJunction( string link, string target ) {
			VerifyJunction( link, JunctionData( target ) );
		}

		private static void VerifyJunction( string link, byte[] expected ) {
			// Inspect the link itself, even while the target volume is unplugged.
			int returned;
			byte[] actual = new byte[16384];

			using ( SafeFileHandle file = OpenDirectory( link, 0, OpenReparse ) ) {
				if ( !DeviceIoControl( file, 0x900A8, null, 0, actual, actual.Length, out returned, IntPtr.Zero ) )
					throw new Win32Exception( Marshal.GetLastWin32Error() );
			}

			if ( returned != expected.Length )
				throw new IOException( "Unexpected folder mount source." );

			for ( int i = 0; i < returned; ++i ) {
				if ( actual[i] != expected[i] )
					throw new IOException( "Unexpected folder mount source." );
			}
		}

		[StructLayout( LayoutKind.Sequential, CharSet = CharSet.Unicode )]
		private struct FindData {
			public FileAttributes Attributes;
			public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
			public uint SizeHigh, SizeLow, ReparseTag, Reserved;
			[MarshalAs( UnmanagedType.ByValTStr, SizeConst = 260 )]
			public string Name;
			[MarshalAs( UnmanagedType.ByValTStr, SizeConst = 14 )]
			public string AlternateName;
		}

		private sealed class FindHandle : SafeHandleZeroOrMinusOneIsInvalid {
			private FindHandle() : base( true ) {}

			protected override bool ReleaseHandle() {
				return FindClose( handle );
			}
		}

		[DllImport( "kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true )]
		private static extern FindHandle FindFirstFileW( string path, out FindData data );

		[DllImport( "kernel32.dll", ExactSpelling = true )]
		private static extern bool FindClose( IntPtr handle );

		public static FolderEntryKind Classify( FileAttributes attributes, uint tag ) {

			if ( ( attributes & FileAttributes.ReparsePoint ) == 0 )
				return FolderEntryKind.Ordinary;

			// MS-FSCC 2.1.2.1 lists IO_REPARSE_TAG_CLOUD and CLOUD_1 through CLOUD_F.
			const uint cloudTag         = 0x9000001A;
			const uint cloudVariantBits = 0x0000F000;

			if ( ( attributes & FileAttributes.Directory ) != 0 && ( tag & ~cloudVariantBits ) == cloudTag )
				return FolderEntryKind.CloudFolder;

			return FolderEntryKind.UnsupportedReparsePoint;
		}

		// The caller supplies one validated absolute drive path, without wildcards.
		// FindFirstFileW returns the named entry's attributes and tag together.
		public static FolderEntryKind Inspect( string path ) {

			FindData data;

			using ( FindHandle find = FindFirstFileW( @"\\?\" + path, out data ) ) {
				if ( !find.IsInvalid )
					return Classify( data.Attributes, data.ReparseTag );

				int error = Marshal.GetLastWin32Error();

				if ( error == 2 || error == 3 )
					return FolderEntryKind.Missing;

				throw new Win32Exception( error );
			}
		}
	}
}
