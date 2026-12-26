// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

// Buffer name changes on the Windows side. Callbacks run on the thread pool,
// never in a PowerShell runspace, and do no file I/O or guest work.
public sealed class AgentsWSLExclusionWatcher : IDisposable {
	private const int MaxTargets = 4096;
	private const int MaxBytes   = 256 * 1024;
	private static readonly Encoding Utf8 = new UTF8Encoding( false, true );

	[StructLayout( LayoutKind.Sequential )]
	private struct FileIdentity {
		public FileAttributes Attributes;
		public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
		public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
	}

	[DllImport( "kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true )]
	private static extern SafeFileHandle CreateFileW( string name, uint access, uint share, IntPtr security,
		uint disposition, uint flags, IntPtr template );

	[DllImport( "kernel32.dll", ExactSpelling = true )]
	private static extern bool GetFileInformationByHandle( SafeFileHandle file, out FileIdentity identity );

	private static FileIdentity ReadIdentity( string path ) {
		// Follow the approved mount source junction and allow sharing, including delete.
		const uint backupSemantics = 0x02000000;

		using ( SafeFileHandle file = CreateFileW( path, 0, 7, IntPtr.Zero, 3, backupSemantics, IntPtr.Zero ) ) {
			FileIdentity identity;

			if ( file.IsInvalid || !GetFileInformationByHandle( file, out identity )
				|| ( identity.Attributes & FileAttributes.Directory ) == 0 )
				throw new IOException( "A watched folder is unavailable." );

			return identity;
		}
	}

	private sealed class Root {
		public readonly string Path;
		public readonly FileIdentity Identity;
		public readonly FileSystemWatcher Watcher;
		public readonly HashSet<string> Targets = new HashSet<string>( StringComparer.Ordinal );

		public Root( string path ) {

			Path     = path;
			Identity = ReadIdentity( path );
			Watcher  = new FileSystemWatcher( path, "*" ) {
				IncludeSubdirectories = true,
				NotifyFilter          = NotifyFilters.FileName | NotifyFilters.DirectoryName,
				InternalBufferSize    = 64 * 1024
			};
		}

		// Renaming a watched root can leave the directory handle active at the old location.
		public bool Current() {

			try {
				FileIdentity now = ReadIdentity( Path );

				return Watcher.EnableRaisingEvents && now.Volume == Identity.Volume
					&& now.IndexHigh == Identity.IndexHigh && now.IndexLow == Identity.IndexLow;
			} catch ( IOException ) {
				return false;
			}
		}
	}

	private readonly List<Root> roots = new List<Root>();
	private readonly object gate = new object();
	private int count, bytes;
	private bool lost, disposed;

	public AgentsWSLExclusionWatcher( string[] paths ) {

		try {
			foreach ( string path in paths ) {
				Root root = new Root( path );
				roots.Add( root );
				root.Watcher.Created += ( sender, args ) => Record( root, args.Name );
				root.Watcher.Renamed += ( sender, args ) => Record( root, args.Name );
				root.Watcher.Error   += ( sender, args ) => Invalidate();
				root.Watcher.EnableRaisingEvents = true;

				if ( !root.Current() )
					throw new IOException( "A folder changed while monitoring was starting." );
			}
		} catch {
			Dispose();
			throw;
		}
	}

	private void Invalidate() {
		lock ( gate ) {
			lost = true;
		}
	}

	private void Record( Root root, string name ) {
		lock ( gate ) {
			if ( lost ) return;

			if ( String.IsNullOrEmpty( name ) ) {
				lost = true;
				return;
			}

			string path = name.Replace( '\\', '/' );

			// A directory event schedules its entire subtree, including moved-in files.
			for ( int i = path.IndexOf( '/' ); i >= 0; i = path.IndexOf( '/', i + 1 ) ) {
				if ( root.Targets.Contains( path.Substring( 0, i ) ) ) return;
			}

			if ( !root.Targets.Add( path ) ) return;

			try {
				++count;
				bytes += Utf8.GetByteCount( root.Path ) + Utf8.GetByteCount( path );
				lost   = count > MaxTargets || bytes > MaxBytes;
			} catch ( EncoderFallbackException ) {
				lost = true;
			}
		}
	}

	public bool Pending {
		get {
			lock ( gate ) {
				return lost || count != 0;
			}
		}
	}

	// Drain only on a change or heartbeat. Null is sticky until the caller
	// reattaches and reconciles. An empty array confirms healthy idle roots.
	public string[][] Snapshot() {

		lock ( gate ) {
			if ( lost )
				return null;
		}

		foreach ( Root root in roots ) {
			if ( !root.Current() ) {
				Invalidate();

				return null;
			}
		}

		lock ( gate ) {
			if ( lost )
				return null;

			string[][] batch = new string[count][];
			int index        = 0;

			foreach ( Root root in roots ) {
				foreach ( string path in root.Targets )
					batch[index++] = new string[] { root.Path, path };

				root.Targets.Clear();
			}
			count = bytes = 0;

			return batch;
		}
	}

	public void Dispose() {

		lock ( gate ) {
			if ( disposed ) return;
			disposed = lost = true;
		}

		foreach ( Root root in roots )
			root.Watcher.Dispose();
	}
}
