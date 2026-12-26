// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

// Cache only discovery. The guest still verifies and applies the masks on each mount.
public static class AgentsWSLExclusionCache {
	private const int MaxBytes = 64 * 1024 * 1024;
	private const int CheckpointInterval = 4 * 1024 * 1024;
	private const int MaxDirectories = 2000000;
	private const int MaxMatches = 65536;
	private const int MaxDirty = 4096;
	private const int DigestBytes = 32;
	private static readonly Encoding Utf8 = new UTF8Encoding( false, true );
	private static readonly char[] Invalid = { '\0', '/', '\\', ':', '\r', '\n' };

	public sealed class Result {
		public string[] Matches;
		public string[] Probes;
		public long Entries;
		public string Method;
		public int ChangedDirectories;

		internal Result( AgentsWSLExclusionIndex index, string method, int changed ) {
			Matches = Sorted( index.Matches );
			Probes = Sorted( index.Probes );
			Entries = index.Entries;
			Method = method;
			ChangedDirectories = changed;
		}

		private static string[] Sorted( HashSet<string> paths ) {
			var result = new string[paths.Count];
			paths.CopyTo( result );
			Array.Sort( result, StringComparer.Ordinal );

			return result;
		}
	}

	[DllImport( "kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true )]
	private static extern SafeFileHandle CreateFileW( string name, uint access, uint share, IntPtr security,
		uint disposition, uint flags, IntPtr template );

	[DllImport( "kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true )]
	private static extern uint GetFinalPathNameByHandleW( SafeFileHandle file, StringBuilder path, uint size, uint flags );

	[DllImport( "kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true )]
	private static extern bool GetVolumeInformationByHandleW( SafeFileHandle file,
		IntPtr label, uint labelSize, IntPtr serial, IntPtr maxComponent, IntPtr flags, StringBuilder name, uint size );

	[DllImport( "kernel32.dll", ExactSpelling = true )]
	private static extern bool DeviceIoControl( SafeFileHandle file, uint code, byte[] input, int inputSize,
		[Out] byte[] output, int outputSize, out int returned, IntPtr overlapped );

	private static string Volume( string root ) {

		var path = new StringBuilder( 32768 );

		using ( var file = CreateFileW( root, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero ) ) {
			if ( file.IsInvalid )
				throw new IOException( "The shared folder is unavailable." );

			var fileSystem = new StringBuilder( 32 );

			if ( !GetVolumeInformationByHandleW( file, IntPtr.Zero, 0, IntPtr.Zero, IntPtr.Zero,
				IntPtr.Zero, fileSystem, (uint) fileSystem.Capacity ) || fileSystem.ToString() != "NTFS" )
				throw new IOException( "A persistent index needs an NTFS volume." );

			// Resolve the actual volume, independent of drive letters.
			uint size = GetFinalPathNameByHandleW( file, path, (uint) path.Capacity, 1 );

			if ( size < 49 || size >= path.Capacity || path[48] != '\\'
				|| !path.ToString().StartsWith( @"\\?\Volume{", StringComparison.OrdinalIgnoreCase ) )
				throw new IOException( "No local volume identity is available." );
		}

		return path.ToString( 0, 48 );
	}

	private struct Position {
		public ulong Id;
		public long First, Next;

		public static Position Query( SafeFileHandle volume ) {

			int size;
			var data = new byte[128];

			if ( volume.IsInvalid || !DeviceIoControl( volume, 0x900f4, null, 0, data, data.Length, out size, IntPtr.Zero )
				|| size < 56 )
				throw new IOException( "The volume change journal is unavailable." );

			var position = new Position {
				Id    = BitConverter.ToUInt64( data, 0 ),
				First = Math.Max( BitConverter.ToInt64( data, 8 ), BitConverter.ToInt64( data, 24 ) ),
				Next  = BitConverter.ToInt64( data, 16 )
			};

			if ( position.Id == 0 || position.First < 0 || position.Next < position.First )
				throw new IOException( "Invalid volume change journal." );

			return position;
		}

		public void RequireContinuous( ulong id, long start ) {
			if ( id != Id || start < First || start > Next )
				throw new IOException( "The previous journal position is no longer available." );
		}
	}

	// USN_RECORD_V2 names can be redacted. Re-enumerate the actual parents in the
	// approved tree. Never open a file by ID or inspect a name elsewhere on the volume.
	private const uint HardLink = 0x10000;
	private const uint Reparse = 0x100000;
	private const uint Reasons = Reparse | HardLink | 0x3000 | 0x300; // Reparse, link, rename, create, delete.

	private static long Collect( AgentsWSLExclusionIndex index, HashSet<ulong> dirty,
		byte[] data, int length, long start, long stop ) {

		if ( length < 8 || length > data.Length )
			throw new IOException( "Missing change journal cursor." );

		long next = BitConverter.ToInt64( data, 0 );

		if ( next <= start )
			throw new IOException( "The change journal did not advance." );

		for ( int i = 8; i < length; ) {
			if ( length - i < 60 )
				throw new IOException( "Truncated change journal record." );

			int size = BitConverter.ToInt32( data, i );

			if ( size < 60 || size > length - i || BitConverter.ToUInt16( data, i + 4 ) != 2 )
				throw new IOException( "Unsupported change journal record." );

			ulong file = BitConverter.ToUInt64( data, i + 8 );
			ulong parent = BitConverter.ToUInt64( data, i + 16 );
			long usn = BitConverter.ToInt64( data, i + 24 );
			uint reason = BitConverter.ToUInt32( data, i + 40 );
			i += size;

			if ( usn < start || usn >= next )
				throw new IOException( "Invalid change journal sequence." );

			if ( usn >= stop || ( reason & Reasons ) == 0 )
				continue;

			// A hard-link record can identify a different link, even outside the share.
			if ( ( reason & HardLink ) != 0 || parent == 0 || file == 0 || file == index.RootId )
				throw new IOException( "The affected folders cannot be determined." );

			if ( index.Directories.ContainsKey( parent ) )
				dirty.Add( parent );

			AgentsWSLExclusionIndex.Node old;

			if ( index.Directories.TryGetValue( file, out old ) ) {
				dirty.Add( old.Parent );
				// A provider can change a directory in place without changing its ID.
				if ( ( reason & Reparse ) != 0 )
					dirty.Add( file );
			}

			if ( dirty.Count > MaxDirty )
				throw new IOException( "Too many folders changed for incremental discovery." );
		}

		return Math.Min( next, stop );
	}

	private static HashSet<ulong> Changes( SafeFileHandle volume, Position end, long cursor,
		AgentsWSLExclusionIndex index, CancellationToken cancellation ) {

		var dirty = new HashSet<ulong>();

		if ( cursor == end.Next )
			return dirty;

		// READ_USN_JOURNAL_DATA_V1, V2 records only. Read a bounded snapshot without waiting for closes.
		var request = new byte[48];
		var block = new byte[1024 * 1024];
		BitConverter.GetBytes( Reasons ).CopyTo( request, 8 );
		BitConverter.GetBytes( end.Id ).CopyTo( request, 32 );
		request[40] = request[42] = 2;

		while ( cursor < end.Next ) {
			cancellation.ThrowIfCancellationRequested();
			BitConverter.GetBytes( cursor ).CopyTo( request, 0 );
			int length;

			// FSCTL_READ_UNPRIVILEGED_USN_JOURNAL never requests administrator access.
			if ( !DeviceIoControl( volume, 0x903ab, request, request.Length, block, block.Length, out length, IntPtr.Zero ) )
				throw new IOException( "The volume change journal could not be read." );

			cursor = Collect( index, dirty, block, length, cursor, end.Next );
		}

		return dirty;
	}

	private static byte[] Hash( byte[] data, int length ) {
		using ( var sha = SHA256.Create() )
			return sha.ComputeHash( data, 0, length );
	}

	private static byte[] Fingerprint( string volume, string root, string[] patterns ) {
		using ( var data = new MemoryStream() )
		using ( var writer = new BinaryWriter( data, Utf8 ) ) {
			writer.Write( 1 ); // Cache format and matching rules.
			writer.Write( volume );
			writer.Write( root );

			foreach ( string pattern in patterns )
				writer.Write( pattern );

			return Hash( data.GetBuffer(), (int) data.Length );
		}
	}

	private static void Require( bool valid ) {
		if ( !valid )
			throw new InvalidDataException( "The saved exclusion index is incomplete or invalid." );
	}

	private static string ReadName( BinaryReader reader, int limit ) {
		int length = reader.ReadInt32();
		Require( length >= 0 && length <= limit );
		byte[] bytes = reader.ReadBytes( length );
		Require( bytes.Length == length );

		return Utf8.GetString( bytes );
	}

	private static void WriteName( BinaryWriter writer, string value ) {
		byte[] bytes = Utf8.GetBytes( value );
		writer.Write( bytes.Length );
		writer.Write( bytes );
		Require( writer.BaseStream.Position <= MaxBytes - DigestBytes );
	}

	private static bool Component( string name ) {
		return name.Length > 0 && name.Length <= 255 && name != "." && name != ".."
			&& name.IndexOfAny( Invalid ) < 0;
	}

	private static void ReadPaths( BinaryReader reader, HashSet<string> paths ) {
		int count = reader.ReadInt32();
		Require( count >= 0 && count <= MaxMatches );

		for ( int i = 0; i < count; ++i ) {
			string path = ReadName( reader, 131072 );

			foreach ( string name in path.Split( '/' ) )
				Require( Component( name ) );

			Require( paths.Add( path ) );
		}
	}

	private static void CheckTree( AgentsWSLExclusionIndex index ) {

		// Check parent chains once, including cycles, before any cached path is used.
		var valid = new HashSet<ulong> { index.RootId };
		var path = new List<ulong>();
		Require( index.Directories.ContainsKey( index.RootId ) );

		foreach ( ulong id in index.Directories.Keys ) {
			ulong current = id;
			path.Clear();

			while ( !valid.Contains( current ) ) {
				AgentsWSLExclusionIndex.Node node;

				if ( path.Count >= 16384 || !index.Directories.TryGetValue( current, out node ) )
					throw new InvalidDataException( "Invalid directory chain." );

				path.Add( current );
				current = node.Parent;
			}

			foreach ( ulong child in path )
				valid.Add( child );
		}
	}

	private static AgentsWSLExclusionIndex Load( string file, byte[] key, ulong rootId, Position end,
		out long cursor, CancellationToken cancellation ) {

		Require( ( File.GetAttributes( file ) & FileAttributes.ReparsePoint ) == 0 );
		byte[] data;

		using ( var stream = File.Open( file, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete ) )
		using ( var reader = new BinaryReader( stream ) ) {
			Require( stream.Length > DigestBytes && stream.Length <= MaxBytes );
			data = reader.ReadBytes( (int) stream.Length );
			Require( data.Length == stream.Length );
		}

		int length = data.Length - DigestBytes;
		byte[] digest = Hash( data, length );

		for ( int i = 0; i < DigestBytes; ++i )
			Require( digest[i] == data[length + i] );

		using ( var reader = new BinaryReader( new MemoryStream( data, 0, length, false ) ) ) {
			foreach ( byte value in key )
				Require( reader.ReadByte() == value );

			Require( reader.ReadUInt64() == rootId );
			ulong id = reader.ReadUInt64();
			cursor = reader.ReadInt64();
			end.RequireContinuous( id, cursor );
			var index = new AgentsWSLExclusionIndex { RootId = rootId };
			int count = reader.ReadInt32();
			Require( count > 0 && count <= MaxDirectories );

			for ( int i = 0; i < count; ++i ) {
				if ( ( i & 4095 ) == 0 )
					cancellation.ThrowIfCancellationRequested();

				ulong folder = reader.ReadUInt64();
				ulong parent = reader.ReadUInt64();
				int entries = reader.ReadInt32();
				string name = ReadName( reader, 1024 );
				Require( folder != 0 && entries >= 0 );
				Require( folder == rootId ? parent == 0 && name == "" : parent != 0 && Component( name ) );
				index.Directories.Add( folder, new AgentsWSLExclusionIndex.Node( parent, name ) { Entries = entries } );
				index.Entries += entries;
			}

			CheckTree( index );
			ReadPaths( reader, index.Matches );

			// Earlier checkpoints could only be saved for trees without links.
			// Keep those checkpoints valid on large, unaffected shares.
			if ( reader.BaseStream.Position < length ) {
				ReadPaths( reader, index.Probes );
				Require( !index.Matches.Overlaps( index.Probes ) );
			}

			Require( reader.BaseStream.Position == length );

			return index;
		}
	}

	private static void Save( string file, byte[] key, AgentsWSLExclusionIndex index, Position end,
		CancellationToken cancellation ) {

		Require( index.Directories.Count <= MaxDirectories && index.Matches.Count <= MaxMatches
			&& index.Probes.Count <= MaxMatches );

		using ( var data = new MemoryStream() )
		using ( var writer = new BinaryWriter( data, Utf8 ) ) {
			writer.Write( key );
			writer.Write( index.RootId );
			writer.Write( end.Id );
			writer.Write( end.Next );
			writer.Write( index.Directories.Count );
			int count = 0;

			foreach ( var pair in index.Directories ) {
				if ( ( ++count & 4095 ) == 0 )
					cancellation.ThrowIfCancellationRequested();

				writer.Write( pair.Key );
				writer.Write( pair.Value.Parent );
				writer.Write( pair.Value.Entries );
				WriteName( writer, pair.Value.Name );
			}

			writer.Write( index.Matches.Count );

			foreach ( string match in index.Matches )
				WriteName( writer, match );

			if ( index.Probes.Count > 0 ) {
				writer.Write( index.Probes.Count );

				foreach ( string probe in index.Probes )
					WriteName( writer, probe );
			}

			Require( data.Length <= MaxBytes - DigestBytes );
			writer.Write( Hash( data.GetBuffer(), (int) data.Length ) );
			cancellation.ThrowIfCancellationRequested();
			string temp = file + "." + Guid.NewGuid().ToString( "N" ) + ".tmp";

			try {
				using ( var stream = File.Open( temp, FileMode.CreateNew, FileAccess.Write, FileShare.None ) ) {
					data.WriteTo( stream );
					stream.Flush( true );
				}

				if ( File.Exists( file ) ) {
					Require( ( File.GetAttributes( file ) & FileAttributes.ReparsePoint ) == 0 );
					File.Replace( temp, file, null );
				} else {
					File.Move( temp, file );
				}
			} finally {
				File.Delete( temp );
			}
		}
	}

	private static bool Recoverable( Exception error ) {
		// In particular, let NotSupportedException reach the guest fallback.
		// Repeating a large walk cannot make a reparse point safe to index.
		return error is IOException || error is InvalidDataException || error is UnauthorizedAccessException
			|| error is Win32Exception || error is ArgumentException;
	}

	private static Result Reconcile( SafeFileHandle handle, string volume, string file, string root, string[] patterns,
		int workers, byte[] key, AgentsWSLExclusionIndex index, bool fresh, Position end, long cursor,
		CancellationToken cancellation ) {

		// Start *before* discovery. A rename into a directory already visited must
		// never be skipped by advancing the checkpoint to the end of a long scan.
		long initial = cursor;
		int changed = 0;

		for ( int pass = 0; pass < 4; ++pass ) {
			Position snapshot = Position.Query( handle );
			snapshot.RequireContinuous( end.Id, cursor );
			var dirty = Changes( handle, snapshot, cursor, index, cancellation );
			end = snapshot;
			cursor = snapshot.Next;

			if ( dirty.Count == 0 ) {
				Position.Query( handle ).RequireContinuous( end.Id, cursor );
				Require( Volume( root ) == volume && AgentsWSLExclusionIndex.GetRootId( root ) == index.RootId );

				try {
					// Avoid rewriting a large index when only unrelated files on the
					// volume changed. Periodically advance before the journal wraps.
					if ( fresh || changed != 0 || cursor - initial >= CheckpointInterval )
						Save( file, key, index, end, cancellation );
				} catch ( Exception error ) {
					// A read-only or full cache directory must not prevent a verified result.
					if ( !Recoverable( error ) && !( error is NotSupportedException ) )
						throw;
				}

				return new Result( index, fresh ? "scan" : changed == 0 ? "cache" : "journal", changed );
			}

			index.ApplyChanges( root, patterns, dirty, workers, cancellation );
			changed += dirty.Count;
		}

		throw new IOException( "The shared folder is changing too quickly for incremental discovery." );
	}

	private static Result DiscoverOnVolume( SafeFileHandle handle, string volume, string file, string root,
		string[] patterns, int workers, bool force, CancellationToken cancellation ) {

		byte[] key = Fingerprint( volume, root, patterns );
		ulong rootId = AgentsWSLExclusionIndex.GetRootId( root );
		Position end = Position.Query( handle );

		if ( !force && File.Exists( file ) ) {
			try {
				long cursor;
				var cached = Load( file, key, rootId, end, out cursor, cancellation );

				return Reconcile( handle, volume, file, root, patterns, workers, key, cached, false, end, cursor, cancellation );
			} catch ( Exception error ) {
				if ( !Recoverable( error ) )
					throw;

				// Replace a stale checkpoint, including a hard-link event, so the next run is incremental.
				end = Position.Query( handle );
			}
		}

		var index = AgentsWSLExclusionIndex.Scan( root, patterns, workers, cancellation );
		Require( index.RootId == rootId );

		return Reconcile( handle, volume, file, root, patterns, workers, key, index, true, end, end.Next, cancellation );
	}

	// A cancelled private mount closes the Linux relay. Stop its Windows
	// walk as well, even when the tray owns the relay for a different worker.
	public static Result DiscoverConnected( Process relay, string directory, string root, string[] patterns, int workers,
		bool force, CancellationToken cancellation ) {

		if ( relay == null )
			return Discover( directory, root, patterns, workers, force, cancellation );

		using ( var stop = CancellationTokenSource.CreateLinkedTokenSource( cancellation ) ) {
			EventHandler cancel = delegate {
				try { stop.Cancel(); } catch ( ObjectDisposedException ) { }
			};
			relay.Exited += cancel;

			try {
				relay.EnableRaisingEvents = true;
				if ( relay.HasExited ) stop.Cancel();
				stop.Token.ThrowIfCancellationRequested();

				return Discover( directory, root, patterns, workers, force, stop.Token );
			} finally {
				relay.Exited -= cancel;
			}
		}
	}

	public static Result Discover( string directory, string root, string[] patterns, int workers,
		bool force, CancellationToken cancellation ) {

		cancellation.ThrowIfCancellationRequested();

		// The host disables persistence if private storage overlaps a shared folder.
		if ( string.IsNullOrWhiteSpace( directory ) )
			return new Result( AgentsWSLExclusionIndex.Scan( root, patterns, workers, cancellation ), "scan", 0 );

		try {
			Directory.CreateDirectory( directory );
			Require( ( File.GetAttributes( directory ) & FileAttributes.ReparsePoint ) == 0 );
			byte[] name = Utf8.GetBytes( root );
			string key = BitConverter.ToString( Hash( name, name.Length ) ).Replace( "-", "" );
			string file = Path.Combine( directory, key + ".index" );
			string volume = Volume( root );

			using ( var handle = CreateFileW( volume, 0x20, 7, IntPtr.Zero, 3, 0, IntPtr.Zero ) ) {
				return DiscoverOnVolume( handle, volume, file, root, patterns, workers, force, cancellation );
			}
		} catch ( Exception error ) {
			if ( !Recoverable( error ) )
				throw;
		}

		// Unsupported volumes, a journal gap, or an ambiguous change all need a real scan.
		cancellation.ThrowIfCancellationRequested();

		return new Result( AgentsWSLExclusionIndex.Scan( root, patterns, workers, cancellation ), "scan", 0 );
	}
}
