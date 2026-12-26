// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

// An index represents one NTFS tree and one pattern set. Never publish or reuse
// partial results if enumeration, journal replay or root validation fails.
public sealed class AgentsWSLExclusionIndex {
	public sealed class Node {
		public ulong Parent;
		public string Name;
		public int Entries;

		public Node( ulong parent, string name ) {
			Parent = parent;
			Name   = name;
		}
	}

	public Dictionary<ulong, Node> Directories = new Dictionary<ulong, Node>();
	public HashSet<string> Matches = new HashSet<string>( StringComparer.Ordinal );
	public HashSet<string> Probes = new HashSet<string>( StringComparer.Ordinal );
	public long Entries;
	public ulong RootId;

	[StructLayout( LayoutKind.Sequential )]
	private struct FileIdentity {
		public FileAttributes Attributes;
		public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
		public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
		public ulong Id { get { return ( (ulong) IndexHigh << 32 ) | IndexLow; } }
	}

	[DllImport( "kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true )]
	private static extern SafeFileHandle CreateFileW( string name, uint access, uint share, IntPtr security,
		uint disposition, uint flags, IntPtr template );

	[DllImport( "kernel32.dll", ExactSpelling = true, SetLastError = true )]
	private static extern bool GetFileInformationByHandle( SafeFileHandle file, out FileIdentity identity );

	[DllImport( "kernel32.dll", ExactSpelling = true, SetLastError = true )]
	private static extern bool GetFileInformationByHandleEx( SafeFileHandle file, int type, [Out] byte[] buffer, uint size );

	private static string RootPath( string root ) {

		if ( string.IsNullOrEmpty( root ) || root.Length < 3 || root[1] != ':' || root[2] != '\\'
			|| !string.Equals( root, Path.GetFullPath( root ), StringComparison.OrdinalIgnoreCase ) )
			throw new ArgumentException( "Expected a full local folder path." );

		return @"\\?\" + ( root.Length == 3 ? root : root.TrimEnd( '\\' ) );
	}

	private static bool CloudTag( uint tag ) {
		// MS-FSCC 2.1.2.1 lists IO_REPARSE_TAG_CLOUD and CLOUD_1 through CLOUD_F.
		return ( tag & ~0x0000F000u ) == 0x9000001Au;
	}

	private static bool NeedsProbe( uint tag, bool excluded ) {
		// Cloud placeholders occupy their own path. Links can look different
		// under DrvFS, so let the guest inspect them without following targets.
		if ( CloudTag( tag ) ) return false;

		const uint mountPoint = 0xA0000003;
		const uint symlink    = 0xA000000C;
		const uint lxSymlink  = 0xA000001D;

		if ( !excluded && ( tag == mountPoint || tag == symlink || tag == lxSymlink ) )
			return true;

		throw new NotSupportedException( "This reparse point needs guest indexing." );
	}

	private static bool CloudDirectory( SafeFileHandle file ) {
		// Query the actual non-following handle. The directory entry may have
		// been replaced since its parent was read.
		const int fileAttributeTagInfo = 9;
		byte[] info = new byte[8];

		if ( !GetFileInformationByHandleEx( file, fileAttributeTagInfo, info, (uint) info.Length ) )
			throw new Win32Exception( Marshal.GetLastWin32Error() );

		const FileAttributes required = FileAttributes.Directory | FileAttributes.ReparsePoint;
		return ( (FileAttributes) BitConverter.ToInt32( info, 0 ) & required ) == required
			&& CloudTag( BitConverter.ToUInt32( info, 4 ) );
	}

	private static SafeFileHandle Open( string path, out FileIdentity identity ) {

		const uint backupSemantics = 0x02000000;
		const uint openReparse     = 0x00200000;
		const uint listAndInspect  = 0x81;
		SafeFileHandle file = CreateFileW( path, listAndInspect, 7, IntPtr.Zero, 3,
			backupSemantics | openReparse, IntPtr.Zero );

		try {
			if ( file.IsInvalid || !GetFileInformationByHandle( file, out identity ) )
				throw new Win32Exception( Marshal.GetLastWin32Error() );

			if ( ( identity.Attributes & FileAttributes.Directory ) == 0 || identity.Id == 0
				|| ( ( identity.Attributes & FileAttributes.ReparsePoint ) != 0 && !CloudDirectory( file ) ) )
				throw new IOException( "A directory cannot be indexed safely." );

			return file;
		} catch {
			file.Dispose();
			throw;
		}
	}

	private static FileIdentity ReadRoot( string path ) {

		FileIdentity identity;

		// OPEN_REPARSE_POINT protects only the final path component. A newly
		// redirected parent must also invalidate the host fast path.
		const int afterDrive = 7; // Extended drive prefix and separator.

		for ( int i = path.IndexOf( '\\', afterDrive ); i >= 0; i = path.IndexOf( '\\', i + 1 ) ) {
			using ( Open( path.Substring( 0, i ), out identity ) ) { }
		}

		using ( Open( path, out identity ) )
			return identity;
	}

	public static ulong GetRootId( string root ) {
		return ReadRoot( RootPath( root ) ).Id;
	}

	// Handle the portable subset of find -iname. Leave richer glob syntax or
	// locale-dependent patterns to the guest instead of approximating them.
	private sealed class Pattern {
		private readonly string[] parts;
		private const StringComparison Fold = StringComparison.OrdinalIgnoreCase;

		public Pattern( string glob ) {

			if ( string.IsNullOrEmpty( glob ) || glob.IndexOfAny( "?[]/\\\0".ToCharArray() ) >= 0 )
				throw new NotSupportedException( "This pattern needs guest matching." );

			foreach ( char c in glob ) {
				if ( c < 32 || c >= 127 )
					throw new NotSupportedException( "This pattern needs guest matching." );
			}

			parts = glob.Split( '*' );
		}

		public bool Matches( string name ) {

			if ( parts.Length == 1 )
				return name.Equals( parts[0], Fold );

			int last = parts.Length - 1;
			int at   = parts[0].Length;
			int end  = name.Length - parts[last].Length;

			if ( at > end || !name.StartsWith( parts[0], Fold ) || !name.EndsWith( parts[last], Fold ) )
				return false;

			for ( int i = 1; i < last; ++i ) {
				int found = name.IndexOf( parts[i], at, end - at, Fold );

				if ( found < 0 )
					return false;

				at = found + parts[i].Length;
			}

			return true;
		}
	}

	private sealed class Folder {
		public readonly ulong Id;
		public readonly string Path;

		public Folder( ulong id, string path ) {
			Id   = id;
			Path = path;
		}
	}

	private static string Join( string parent, string name ) {
		return parent.Length == 0 ? name : parent + "/" + name;
	}

	private sealed class Listing {
		public readonly Dictionary<ulong, string> Children = new Dictionary<ulong, string>();
		public readonly List<string> Matches = new List<string>();
		public readonly List<string> Probes = new List<string>();
		public int Entries;
	}

	private sealed class Reader {
		private static readonly Encoding Utf16 = new UnicodeEncoding( false, false, true );
		private static readonly char[] Invalid = { '\0', '/', '\\', ':', '\r', '\n' };
		private readonly string root;
		private readonly string prefix;
		private readonly FileIdentity identity;
		private readonly Pattern[] patterns;
		public readonly CancellationToken Cancellation;

		public Reader( string path, string[] globs, CancellationToken cancellation ) {

			cancellation.ThrowIfCancellationRequested();
			Cancellation = cancellation;
			patterns     = Array.ConvertAll( globs, glob => new Pattern( glob ) );
			root         = RootPath( path );
			prefix       = root.TrimEnd( '\\' ) + "\\";
			identity     = ReadRoot( root );
		}

		public ulong RootId { get { return identity.Id; } }

		public void Verify() {

			Cancellation.ThrowIfCancellationRequested();
			FileIdentity current = ReadRoot( root );

			if ( current.Volume != identity.Volume || current.Id != identity.Id )
				throw new IOException( "The shared folder changed during indexing." );
		}

		private bool Matches( string name ) {

			// In the guest's UTF-8 locale these two letters lowercase to ASCII.
			if ( name.IndexOf( '\u0130' ) >= 0 || name.IndexOf( '\u212A' ) >= 0 )
				name = name.Replace( '\u0130', 'i' ).Replace( '\u212A', 'k' );

			foreach ( Pattern pattern in patterns ) {
				if ( pattern.Matches( name ) )
					return true;
			}

			return false;
		}

		public void Read( Folder folder, byte[] buffer, Listing listing ) {

			const int fileIdBothDirectoryInfo = 10;
			const int noMoreFiles = 18;
			Cancellation.ThrowIfCancellationRequested();
			listing.Entries = 0;
			listing.Children.Clear();
			listing.Matches.Clear();
			listing.Probes.Clear();
			string path = folder.Path.Length == 0 ? root : prefix + folder.Path.Replace( '/', '\\' );
			FileIdentity current;

			using ( SafeFileHandle file = Open( path, out current ) ) {
				if ( current.Id != folder.Id || current.Volume != identity.Volume )
					throw new IOException( "A folder changed before it could be indexed." );

				while ( GetFileInformationByHandleEx( file, fileIdBothDirectoryInfo, buffer, (uint) buffer.Length ) ) {
					Cancellation.ThrowIfCancellationRequested();
					int offset = 0;

					// FILE_ID_BOTH_DIR_INFO records contain the child ID and name
					// together, avoiding a separate handle per file.
					while ( true ) {
						int next   = BitConverter.ToInt32( buffer, offset );
						int length = BitConverter.ToInt32( buffer, offset + 60 );

						if ( length <= 0 || length > buffer.Length - offset - 104
							|| ( next != 0 && ( next < 104 + length || next > buffer.Length - offset - 104 ) ) )
							throw new IOException( "Invalid directory data." );

						string name = Utf16.GetString( buffer, offset + 104, length );

						if ( name != "." && name != ".." ) {
							var attributes = (FileAttributes) BitConverter.ToInt32( buffer, offset + 56 );

							if ( name.IndexOfAny( Invalid ) >= 0 )
								throw new NotSupportedException( "This entry needs guest indexing." );

							++listing.Entries;
							bool excluded = Matches( name );

							// MS-FSA 2.1.5.6.3.8 stores the reparse tag in EaSize when flagged.
							if ( ( attributes & FileAttributes.ReparsePoint ) != 0
								&& NeedsProbe( BitConverter.ToUInt32( buffer, offset + 64 ), excluded ) ) {
								listing.Probes.Add( Join( folder.Path, name ) );
							} else if ( excluded ) {
								listing.Matches.Add( Join( folder.Path, name ) );
							} else if ( ( attributes & FileAttributes.Directory ) != 0 ) {
								ulong id = BitConverter.ToUInt64( buffer, offset + 96 );

								if ( id == 0 )
									throw new IOException( "A folder has no file ID." );

								listing.Children.Add( id, name );
							}
						}

						if ( next == 0 ) break;
						offset += next;
					}
				}

				int error = Marshal.GetLastWin32Error();

				if ( error != noMoreFiles )
					throw new Win32Exception( error );
			}
		}
	}

	// Keep only pending subtrees on the stack. Each worker owns its native
	// buffer and does all I/O and matching outside the scheduling lock.
	private sealed class Walk {
		private readonly AgentsWSLExclusionIndex index;
		private readonly Reader reader;
		private readonly Stack<Folder> pending;
		private int active, waiting;
		private Exception failure;

		public Walk( AgentsWSLExclusionIndex index, Reader reader, Stack<Folder> pending ) {
			this.index   = index;
			this.reader  = reader;
			this.pending = pending;
		}

		private void Work() {

			try {
				byte[] buffer = new byte[65536];
				var listing   = new Listing();

				while ( true ) {
					Folder folder;

					lock ( pending ) {
						while ( pending.Count == 0 && active != 0 && failure == null ) {
							++waiting;
							Monitor.Wait( pending );
							--waiting;
						}

						if ( failure != null || pending.Count == 0 ) return;
						folder = pending.Pop();
						++active;
					}

					reader.Read( folder, buffer, listing );

					lock ( pending ) {
						index.Entries += listing.Entries;
						index.Directories[folder.Id].Entries = listing.Entries;
						index.Matches.UnionWith( listing.Matches );
						index.Probes.UnionWith( listing.Probes );

						foreach ( var child in listing.Children ) {
							index.AddChild( folder, child, pending );
						}

						--active;

						if ( waiting > 0 && ( pending.Count != 0 || active == 0 ) )
							Monitor.PulseAll( pending );
					}
				}
			} catch ( Exception error ) {
				lock ( pending ) {
					if ( failure == null )
						failure = error;

					Monitor.PulseAll( pending );
				}
			}
		}

		public void Run( int workers ) {

			var threads = new Thread[workers - 1];
			int started = 0;

			try {
				for ( ; started < threads.Length; ++started ) {
					threads[started] = new Thread( Work ) { IsBackground = true };
					threads[started].Start();
				}

				Work();
			} finally {
				for ( int i = 0; i < started; ++i ) {
					threads[i].Join();
				}
			}

			if ( failure != null )
				throw failure;

			reader.Verify();
		}
	}

	private void AddChild( Folder parent, KeyValuePair<ulong, string> child, Stack<Folder> pending ) {
		Directories.Add( child.Key, new Node( parent.Id, child.Value ) );
		pending.Push( new Folder( child.Key, Join( parent.Path, child.Value ) ) );
	}

	public static AgentsWSLExclusionIndex Scan( string root, string[] patterns, int workers, CancellationToken cancellation ) {

		if ( workers < 1 || workers > 16 )
			throw new ArgumentOutOfRangeException( "workers" );

		var reader  = new Reader( root, patterns, cancellation );
		var index   = new AgentsWSLExclusionIndex { RootId = reader.RootId };
		var pending = new Stack<Folder>();
		index.Directories.Add( index.RootId, new Node( 0, "" ) );
		pending.Push( new Folder( index.RootId, "" ) );
		new Walk( index, reader, pending ).Run( workers );

		return index;
	}

	private string PathOf( ulong id ) {

		var parts = new Stack<string>();
		int length = 0;

		while ( id != RootId ) {
			Node node;

			if ( !Directories.TryGetValue( id, out node ) || string.IsNullOrEmpty( node.Name )
				|| node.Name == "." || node.Name == ".." || node.Name.IndexOfAny( "\\/:\0".ToCharArray() ) >= 0
				|| ( length += node.Name.Length + 1 ) > 32767 || parts.Count >= Directories.Count )
				throw new InvalidDataException( "Invalid directory in the exclusion index." );

			parts.Push( node.Name );
			id = node.Parent;
		}

		return string.Join( "/", parts );
	}

	private static bool Under( string path, HashSet<string> removed ) {

		if ( removed.Count == 0 )
			return false;

		for ( int i = path.IndexOf( '/' ); i >= 0; i = path.IndexOf( '/', i + 1 ) ) {
			if ( removed.Contains( path.Substring( 0, i ) ) )
				return true;
		}

		return false;
	}

	// Only topology changes require the reverse map. Remove the old branch
	// before scanning a renamed or moved-in directory with the same file ID.
	private void Retire( Stack<ulong> ids, CancellationToken cancellation ) {

		if ( ids.Count == 0 ) return;
		var children = new Dictionary<ulong, List<ulong>>();

		foreach ( var entry in Directories ) {
			cancellation.ThrowIfCancellationRequested();
			List<ulong> list;
			ulong parent = entry.Value.Parent;

			if ( !children.TryGetValue( parent, out list ) )
				children.Add( parent, list = new List<ulong>() );

			list.Add( entry.Key );
		}

		while ( ids.Count > 0 ) {
			cancellation.ThrowIfCancellationRequested();
			ulong id = ids.Pop();
			List<ulong> list;
			Entries -= Directories[id].Entries;
			Directories.Remove( id );

			if ( children.TryGetValue( id, out list ) ) {
				foreach ( ulong child in list ) {
					ids.Push( child );
				}
			}
		}
	}

	// dirty contains old and new parent IDs from the journal. Unknown parents
	// are either outside this tree, pruned by a pattern, or in a newly added
	// branch that will be enumerated from its first known parent.
	public void ApplyChanges( string root, string[] patterns, HashSet<ulong> dirty, CancellationToken cancellation ) {
		ApplyChanges( root, patterns, dirty, 1, cancellation );
	}

	public void ApplyChanges( string root, string[] patterns, HashSet<ulong> dirty, int workers,
		CancellationToken cancellation ) {

		if ( workers < 1 || workers > 16 )
			throw new ArgumentOutOfRangeException( "workers" );

		var reader = new Reader( root, patterns, cancellation );

		if ( reader.RootId != RootId || !Directories.ContainsKey( RootId ) )
			throw new IOException( "The shared folder no longer matches the index." );

		var folders = new List<Folder>();
		var before  = new Dictionary<ulong, List<ulong>>();

		foreach ( ulong id in dirty ) {
			cancellation.ThrowIfCancellationRequested();

			if ( Directories.ContainsKey( id ) ) {
				folders.Add( new Folder( id, PathOf( id ) ) );
				before.Add( id, new List<ulong>() );
			}
		}

		if ( folders.Count == 0 ) return;

		foreach ( var entry in Directories ) {
			cancellation.ThrowIfCancellationRequested();
			List<ulong> children;

			if ( before.TryGetValue( entry.Value.Parent, out children ) )
				children.Add( entry.Key );
		}

		// Read parents before children so we never walk a stale descendant
		// path after its ancestor moved or disappeared.
		folders.Sort( ( a, b ) => a.Path.Length.CompareTo( b.Path.Length ) );
		var changed = new HashSet<string>( StringComparer.Ordinal );
		var removed = new HashSet<string>( StringComparer.Ordinal );
		var retired = new Stack<ulong>();
		var added   = new Dictionary<ulong, Node>();
		var matches = new List<string>();
		var probes  = new List<string>();
		var listing = new Listing();
		byte[] buffer = new byte[65536];

		foreach ( Folder folder in folders ) {
			if ( removed.Contains( folder.Path ) || Under( folder.Path, removed ) ) continue;
			reader.Read( folder, buffer, listing );
			changed.Add( folder.Path );
			matches.AddRange( listing.Matches );
			probes.AddRange( listing.Probes );
			Node parent = Directories[folder.Id];
			Entries += listing.Entries - parent.Entries;
			parent.Entries = listing.Entries;

			foreach ( ulong child in before[folder.Id] ) {
				string name;
				string old = Directories[child].Name;

				if ( listing.Children.TryGetValue( child, out name ) && name == old ) {
					listing.Children.Remove( child );
				} else {
					removed.Add( Join( folder.Path, old ) );
					retired.Push( child );
				}
			}

			foreach ( var child in listing.Children ) {
				added.Add( child.Key, new Node( folder.Id, child.Value ) );
			}
		}

		Retire( retired, cancellation );
		Predicate<string> stale = path => {
			int slash = path.LastIndexOf( '/' );

			return changed.Contains( slash < 0 ? "" : path.Substring( 0, slash ) ) || Under( path, removed );
		};
		Matches.RemoveWhere( stale );
		Probes.RemoveWhere( stale );
		Matches.UnionWith( matches );
		Probes.UnionWith( probes );

		if ( added.Count != 0 ) {
			var pending = new Stack<Folder>();

			foreach ( var child in added ) {
				Directories.Add( child.Key, child.Value );
				pending.Push( new Folder( child.Key, PathOf( child.Key ) ) );
			}

			// A single new directory can contain a whole project tree.
			new Walk( this, reader, pending ).Run( workers );
		} else {
			reader.Verify();
		}
	}
}
