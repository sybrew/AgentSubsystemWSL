// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Runtime.InteropServices;

namespace AgentsWSL {
	// The Shell pumps its own progress window while the mount worker waits for WSL.
	public sealed class ExplorerProgress : IDisposable {
		[ComImport, Guid( "F8383852-FCD3-11D1-A6B9-006097DF5BD4" )]
		private class ShellProgressDialog {}

		[ComImport, Guid( "EBBC7C04-315E-11D2-B62F-006097DF5BD4" ), InterfaceType( ComInterfaceType.InterfaceIsIUnknown )]
		private interface IProgressDialog {
			void StartProgressDialog( IntPtr parent, IntPtr enableModeless, uint flags, IntPtr reserved );
			void StopProgressDialog();
			void SetTitle( [MarshalAs( UnmanagedType.LPWStr )] string title );
			void SetAnimation( IntPtr instance, uint resource );
			[PreserveSig] int HasUserCancelled();
			void SetProgress( uint completed, uint total );
			void SetProgress64( ulong completed, ulong total );
			void SetLine( uint line, [MarshalAs( UnmanagedType.LPWStr )] string text, bool compactPath, IntPtr reserved );
		}

		private IProgressDialog dialog;

		public ExplorerProgress( string folder, bool waiting ) {

			const uint noTime = 0x04, marquee = 0x20, noCancel = 0x40;
			dialog = (IProgressDialog)new ShellProgressDialog();

			try {
				dialog.SetTitle( "Open with AgentSubSystem" );
				dialog.SetLine( 1, waiting ? "Prioritizing this folder..." : "Preparing folder access...", false, IntPtr.Zero );
				dialog.SetLine( 2, folder, true, IntPtr.Zero );
				dialog.StartProgressDialog( IntPtr.Zero, IntPtr.Zero, noTime | marquee | ( waiting ? 0u : noCancel ), IntPtr.Zero );
			} catch {
				Marshal.ReleaseComObject( dialog );
				throw;
			}
		}

		public bool IsCancelled {
			get {
				try {
					return dialog == null || dialog.HasUserCancelled() != 0;
				} catch ( COMException ) {
					return true;
				}
			}
		}

		public void SetStatus( string text ) {

			if ( dialog == null ) return;

			try {
				dialog.SetLine( 1, text, false, IntPtr.Zero );
			} catch ( COMException ) {
				// Losing the Shell progress window must not interrupt a folder update.
			}
		}

		public void Dispose() {

			if ( dialog == null ) return;

			try {
				dialog.StopProgressDialog();
			} catch ( COMException ) {
				// Explorer may already have closed the progress window.
			} finally {
				Marshal.ReleaseComObject( dialog );
				dialog = null;
			}
		}
	}
}
