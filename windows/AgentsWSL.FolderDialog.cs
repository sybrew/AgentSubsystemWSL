// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Runtime.InteropServices;

public static class AgentsFolderDialog {
	[ComImport, Guid( "DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7" )]
	class FileOpenDialog {}

	[ComImport, Guid( "43826D1E-E718-42EE-BC55-A1E261C37BFE" ), InterfaceType( ComInterfaceType.InterfaceIsIUnknown )]
	interface IShellItem {
		void BindToHandler( IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv );

		void GetParent( out IShellItem ppsi );

		void GetDisplayName(
			uint sigdnName,
			[MarshalAs( UnmanagedType.LPWStr )] out string ppszName
		);

		void GetAttributes( uint sfgaoMask, out uint psfgaoAttribs );

		void Compare( IShellItem psi, uint hint, out int piOrder );
	}

	[ComImport, Guid( "b63ea76d-1f85-456f-a19c-48159efa858b" ), InterfaceType( ComInterfaceType.InterfaceIsIUnknown )]
	interface IShellItemArray {
		void BindToHandler(
			IntPtr context,
			ref Guid handler,
			ref Guid iid,
			out IntPtr result
		);

		void GetPropertyStore( int flags, ref Guid iid, out IntPtr result );

		void GetPropertyDescriptionList( IntPtr key, ref Guid iid, out IntPtr result );

		void GetAttributes( int flags, uint mask, out uint attributes );

		void GetCount( out uint count );

		void GetItemAt( uint index, out IShellItem item );
	}

	[ComImport, Guid( "d57c7288-d4ad-4768-be02-9d969532d960" ), InterfaceType( ComInterfaceType.InterfaceIsIUnknown )]
	interface IFileOpenDialog {
		[PreserveSig]
		int Show( IntPtr parent );

		void SetFileTypes( uint cFileTypes, IntPtr rgFilterSpec );

		void SetFileTypeIndex( uint iFileType );

		void GetFileTypeIndex( out uint piFileType );

		void Advise( IFileDialogEvents events, out uint cookie );

		void Unadvise( uint dwCookie );

		void SetOptions( uint fos );

		uint GetOptions();

		void SetDefaultFolder( IShellItem psi );

		void SetFolder( IShellItem psi );

		void GetFolder( out IShellItem ppsi );

		void GetCurrentSelection( out IShellItem ppsi );

		void SetFileName( [MarshalAs( UnmanagedType.LPWStr )] string pszName );

		void GetFileName( [MarshalAs( UnmanagedType.LPWStr )] out string pszName );

		void SetTitle( [MarshalAs( UnmanagedType.LPWStr )] string pszTitle );

		void SetOkButtonLabel( [MarshalAs( UnmanagedType.LPWStr )] string pszText );

		void SetFileNameLabel( [MarshalAs( UnmanagedType.LPWStr )] string pszLabel );

		void GetResult( out IShellItem ppsi );

		void AddPlace( IShellItem psi, int fdap );

		void SetDefaultExtension( [MarshalAs( UnmanagedType.LPWStr )] string pszDefaultExtension );

		void Close( int hr );

		void SetClientGuid( ref Guid guid );

		void ClearClientData();

		void SetFilter( IntPtr pFilter );

		void GetResults( out IShellItemArray items );

		void GetSelectedItems( out IntPtr ppsai );
	}

	[DllImport( "shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false )]
	static extern void SHCreateItemFromParsingName(
		string path,
		IntPtr pbc,
		ref Guid riid,
		[MarshalAs( UnmanagedType.Interface )] out IShellItem item );

	[ComImport, Guid( "00000114-0000-0000-C000-000000000046" ), InterfaceType( ComInterfaceType.InterfaceIsIUnknown )]
	interface IOleWindow {
		void GetWindow( out IntPtr hwnd );

		void ContextSensitiveHelp( [MarshalAs( UnmanagedType.Bool )] bool enterMode );
	}

	[ComVisible( true ), Guid( "973510DB-7D7F-452B-8975-74A85828D354" ), InterfaceType( ComInterfaceType.InterfaceIsIUnknown )]
	public interface IFileDialogEvents {
		[PreserveSig]
		int OnFileOk( IntPtr dialog );

		[PreserveSig]
		int OnFolderChanging( IntPtr dialog, IntPtr folder );

		[PreserveSig]
		int OnFolderChange( IntPtr dialog );

		[PreserveSig]
		int OnSelectionChange( IntPtr dialog );

		[PreserveSig]
		int OnShareViolation( IntPtr dialog, IntPtr item, out uint response );

		[PreserveSig]
		int OnTypeChange( IntPtr dialog );

		[PreserveSig]
		int OnOverwrite( IntPtr dialog, IntPtr item, out uint response );
	}

	[DllImport( "user32.dll", CharSet = CharSet.Unicode )]
	static extern int MessageBox( IntPtr owner, string message, string title, uint flags );

	[ComVisible( true ), ClassInterface( ClassInterfaceType.None )]
	sealed class SelectionEvents : IFileDialogEvents {
		readonly IFileOpenDialog dialog;
		readonly Func<string[], string> validate;
		internal Exception Failure;
		internal string[] AcceptedPaths;

		internal SelectionEvents(
			IFileOpenDialog dialog,
			Func<string[], string> validate
		) {

			this.dialog   = dialog;
			this.validate = validate;
		}

		public int OnFileOk( IntPtr unused ) {
			try {
				IShellItemArray items;
				dialog.GetResults( out items );
				string[] paths;

				try {
					uint count;
					items.GetCount( out count );
					paths = new string[count];

					for ( uint i = 0; i < count; i++ ) {
						IShellItem item;
						items.GetItemAt( i, out item );

						try {
							item.GetDisplayName( 0x80058000, out paths[i] );
						} // SIGDN_FILESYSPATH
						finally {
							Marshal.ReleaseComObject( item );
						}
					}
				} finally {
					Marshal.ReleaseComObject( items );
				}
				string reason = validate( paths );

				if ( String.IsNullOrEmpty( reason ) ) {
					AcceptedPaths = paths;

					return 0;
				}
				IntPtr hwnd;
				( (IOleWindow)dialog ).GetWindow( out hwnd );
				MessageBox(
					hwnd,
					reason,
					"Choose another folder",
					0x40
				); // MB_ICONINFORMATION

				return 1; // S_FALSE leaves the same dialog open for another selection.
			} catch ( Exception error ) {
				Failure = error;
				dialog.Close( unchecked( (int)0x80004005 ) );

				return 1;
			}
		}

		public int OnFolderChanging( IntPtr dialog, IntPtr folder ) {
			return 0;
		}

		public int OnFolderChange( IntPtr dialog ) {
			return 0;
		}

		public int OnSelectionChange( IntPtr dialog ) {
			return 0;
		}

		public int OnShareViolation( IntPtr dialog, IntPtr item, out uint response ) {

			response = 0;

			return 0;
		}

		public int OnTypeChange( IntPtr dialog ) {
			return 0;
		}

		public int OnOverwrite( IntPtr dialog, IntPtr item, out uint response ) {

			response = 0;

			return 0;
		}
	}

	public static string[] Pick(
		IntPtr owner,
		string title,
		string startPath,
		Func<string[], string> validate
	) {

		if ( validate == null )
			throw new ArgumentNullException( "validate" );

		IFileOpenDialog dialog = ( IFileOpenDialog ) new FileOpenDialog();

		try {
			const uint PickFolders = 0x20, ForceFileSystem = 0x40, MultiSelect = 0x200, PathMustExist = 0x800, DontAddToRecent = 0x02000000;
			dialog.SetOptions( dialog.GetOptions()
				| PickFolders
				| ForceFileSystem
				| MultiSelect
				| PathMustExist
				| DontAddToRecent );
			dialog.SetTitle( title );
			dialog.SetOkButtonLabel( "Add folders" );

			if ( !string.IsNullOrEmpty( startPath ) && System.IO.Directory.Exists( startPath ) ) {
				Guid iid = typeof( IShellItem ).GUID;
				IShellItem start;
				SHCreateItemFromParsingName( startPath, IntPtr.Zero, ref iid, out start );

				try {
					dialog.SetFolder( start );
				} finally {
					Marshal.ReleaseComObject( start );
				}
			}
			var events = new SelectionEvents( dialog, validate );
			uint cookie;
			dialog.Advise( events, out cookie );

			try {
				int hr = dialog.Show( owner );

				if ( events.Failure != null )
					throw new InvalidOperationException(
					"Could not check the folder selection.",
					events.Failure
				);

				if ( hr == unchecked( (int)0x800704C7 ) )
					return null;

				if ( hr < 0 )
					Marshal.ThrowExceptionForHR( hr );

				return events.AcceptedPaths;
			} finally {
				dialog.Unadvise( cookie );
			}
		} finally {
			Marshal.ReleaseComObject( dialog );
		}
	}
}
