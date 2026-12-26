using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Windows.Forms;

// Form.SetBoundsCore caps even unparented child forms at the real desktop's
// maximum tracking size. Give the fixture its simulated monitor's full area.
public sealed class AgentsTestForm : AgentsWSL.MonitorAwareForm {
	private const uint SWP_NOZORDER = 0x0004;
	private const uint SWP_NOACTIVATE = 0x0010;

	[DllImport( "user32.dll", SetLastError = true )]
	private static extern bool SetWindowPos(
		IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags
	);

	protected override void SetBoundsCore( int x, int y, int width, int height, BoundsSpecified specified ) {

		if ( TopLevel || !IsHandleCreated || FormBorderStyle != FormBorderStyle.None ) {
			base.SetBoundsCore( x, y, width, height, specified );

			return;
		}

		// Native size messages still drive the real layout and scrollbar events.
		if ( !SetWindowPos( Handle, IntPtr.Zero, x, y, width, height, SWP_NOZORDER | SWP_NOACTIVATE ) )
			throw new Win32Exception( Marshal.GetLastWin32Error() );
	}
}
