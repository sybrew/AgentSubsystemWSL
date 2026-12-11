// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security;
using System.Windows.Forms;
using Microsoft.Win32;

namespace AgentsWSL {
	// GetWindowPlacement and SetWindowPlacement use workspace coordinates for
	// ordinary top-level windows. Store offsets from the monitor's workspace
	// origin so moving the taskbar or rearranging displays does not cause drift.
	public sealed class MainWindowPlacement {
		public const string UserKey = @"Software\AgentsWSL\Window";
		// Logical dimensions of the visible frame, including the Windows title bar.
		public static readonly Size DefaultVisibleSize = new Size( 796, 564 );
		private const string ValueName     = "PlacementV1";
		private const int SW_SHOWMAXIMIZED = 3, SW_SHOWMINIMIZED = 2, SW_RESTORE = 9;

		[StructLayout( LayoutKind.Sequential )]
		private struct Rect {
			public int Left, Top, Right, Bottom;
		}

		[StructLayout( LayoutKind.Sequential )]
		private struct Placement {
			public int Length, Flags, Show;
			public Point MinPosition, MaxPosition;
			public Rect Normal;
		}

		[DllImport( "user32.dll" )]
		private static extern bool GetWindowPlacement( IntPtr hwnd, ref Placement placement );

		[DllImport( "user32.dll" )]
		private static extern bool SetWindowPlacement( IntPtr hwnd, ref Placement placement );

		[DllImport( "user32.dll" )]
		private static extern bool SetWindowPos(
			IntPtr hwnd,
			IntPtr after,
			int x,
			int y,
			int width,
			int height,
			uint flags
		);

		[DllImport( "user32.dll" )]
		private static extern uint GetDpiForWindow( IntPtr hwnd );

		[DllImport( "dwmapi.dll" )]
		private static extern int DwmGetWindowAttribute(
			IntPtr hwnd,
			int attribute,
			out Rect rect,
			int size
		);

		[DllImport( "user32.dll" )]
		private static extern bool ShowWindow( IntPtr hwnd, int command );

		private readonly Form form;
		private readonly string keyPath;
		private readonly Timer timer = new Timer { Interval = 400 };
		private string[] pending;
		private bool started;
		private bool sizing;

		public MainWindowPlacement( Form window, string registryPath ) {

			form    = window;
			keyPath = registryPath;
			form.Load += delegate {
				if ( !TryRestore() )
					ApplyDefault();
			};
			form.Shown += delegate {
				started = true;
				Queue();
			};
			form.SizeChanged += delegate {
				Queue();
			};
			form.LocationChanged += delegate {
				Queue();
			};
			form.ResizeBegin += delegate {
				sizing = true;
			};
			form.ResizeEnd += delegate {
				sizing = false;
				Queue();
				Flush();
			};
			form.VisibleChanged += delegate {
				if ( !form.Visible )
					Flush();
			};
			form.FormClosing += delegate {
				Queue();
				Flush();
			};
			form.Disposed += delegate {
				Flush();
				timer.Dispose();
			};
			timer.Tick += delegate {
				Flush();
			};
		}

		public static void RestoreIfMinimized( Form window ) {
			if ( window.WindowState == FormWindowState.Minimized )
				ShowWindow( window.Handle, SW_RESTORE );
		}

		private static string[] Capture( IntPtr handle ) {

			var placement = new Placement { Length = Marshal.SizeOf( typeof( Placement ) ) };

			if ( !GetWindowPlacement( handle, ref placement ) || placement.Show == SW_SHOWMINIMIZED )
				return null;

			Rect rect = placement.Normal;

			if ( rect.Right <= rect.Left || rect.Bottom <= rect.Top )
				return null;

			Screen screen = Screen.FromHandle( handle );

			return new string[] {
				screen.DeviceName,
				GetDpiForWindow( handle ).ToString( CultureInfo.InvariantCulture ),
				( rect.Left - screen.Bounds.Left ).ToString( CultureInfo.InvariantCulture ),
				( rect.Top - screen.Bounds.Top ).ToString( CultureInfo.InvariantCulture ),
				( rect.Right - rect.Left ).ToString( CultureInfo.InvariantCulture ),
				( rect.Bottom - rect.Top ).ToString( CultureInfo.InvariantCulture ),
				placement.Show == SW_SHOWMAXIMIZED ? "1" : "0"
			};
		}

		private void Queue() {

			if ( !started || sizing || !form.Visible || !form.IsHandleCreated ) return;

			string[] current = Capture( form.Handle );

			if ( current == null ) return; // Keep the last normal or maximized placement when minimized.

			pending = current;
			timer.Stop();
			timer.Start();
		}

		private void Flush() {

			timer.Stop();

			if ( pending == null ) return;

			Write( keyPath, pending );
			pending = null;
		}

		public static bool SaveFromHandle( IntPtr handle, string registryPath ) {

			string[] current = Capture( handle );

			return current != null && Write( registryPath, current );
		}

		private static bool Write( string path, string[] value ) {
			try {
				using ( RegistryKey key = Registry.CurrentUser.CreateSubKey( path ) )
					key.SetValue( ValueName, value, RegistryValueKind.MultiString );

				return true;
			} catch ( IOException ) {
				return false;
			} catch ( UnauthorizedAccessException ) {
				return false;
			} catch ( SecurityException ) {
				return false;
			}
		}

		private static string[] Read( string path ) {
			try {
				using ( RegistryKey key = Registry.CurrentUser.OpenSubKey( path ) ) {
					if ( key == null )
						return null;

					return key.GetValue(
						ValueName,
						null,
						RegistryValueOptions.DoNotExpandEnvironmentNames
					) as string[];
				}
			} catch ( IOException ) {
				return null;
			} catch ( UnauthorizedAccessException ) {
				return null;
			} catch ( SecurityException ) {
				return null;
			}
		}

		// The returned rectangle is in native WINDOWPLACEMENT workspace coordinates.
		internal static Rectangle Fit(
			Rectangle offsets,
			int savedDpi,
			int dpi,
			Rectangle bounds,
			Size work,
			Size minimum
		) {

			double scale = (double)dpi / savedDpi;
			int width    = Math.Min(
				work.Width,
				Math.Max( minimum.Width, (int)Math.Round( offsets.Width * scale ) )
			);
			int height   = Math.Min(
				work.Height,
				Math.Max( minimum.Height, (int)Math.Round( offsets.Height * scale ) )
			);
			int x        = Math.Max(
				0,
				Math.Min( work.Width - width, (int)Math.Round( offsets.X * scale ) )
			);
			int y        = Math.Max(
				0,
				Math.Min( work.Height - height, (int)Math.Round( offsets.Y * scale ) )
			);

			return new Rectangle( bounds.Left + x, bounds.Top + y, width, height );
		}

		private void ApplyDefault() {

			IntPtr hwnd    = form.Handle;
			Rectangle work = Screen.FromHandle( hwnd ).WorkingArea;

			if ( work.Width <= 0 || work.Height <= 0 ) return;

			Size hiddenBorders = Size.Empty;
			Rect frame;
			const int DWMWA_EXTENDED_FRAME_BOUNDS = 9;

			if ( DwmGetWindowAttribute(
				hwnd,
				DWMWA_EXTENDED_FRAME_BOUNDS,
				out frame,
				Marshal.SizeOf( typeof( Rect ) )
			) == 0 && frame.Right > frame.Left && frame.Bottom > frame.Top ) {
				// WinForms includes invisible resize handles in Size. DWM reports
				// the visible frame in device pixels at the window's native DPI.
				hiddenBorders = new Size( Math.Max(
					0,
					form.Width - ( frame.Right - frame.Left )
				),
					Math.Max( 0, form.Height - ( frame.Bottom - frame.Top ) ) );
			}
			int dpi = (int)GetDpiForWindow( hwnd );
			FitMinimumTo( work.Size );
			form.Bounds = CenterDefault(
				work,
				dpi > 0 ? dpi : 96,
				hiddenBorders,
				form.MinimumSize
			);
		}

		internal static Rectangle CenterDefault(
			Rectangle work,
			int dpi,
			Size hiddenBorders,
			Size minimum
		) {

			int width  = (int)Math.Round( DefaultVisibleSize.Width * dpi / 96.0 ) + hiddenBorders.Width;
			int height = (int)Math.Round( DefaultVisibleSize.Height * dpi / 96.0 ) + hiddenBorders.Height;
			width  = Math.Min( work.Width, Math.Max( width, minimum.Width ) );
			height = Math.Min( work.Height, Math.Max( height, minimum.Height ) );

			return new Rectangle(
				work.Left + ( work.Width - width ) / 2,
				work.Top + ( work.Height - height ) / 2,
				width,
				height
			);
		}

		private void FitMinimumTo( Size work ) {
			form.MinimumSize = new Size(
				Math.Min( form.MinimumSize.Width, work.Width ),
				Math.Min( form.MinimumSize.Height, work.Height )
			);
		}

		private bool TryRestore() {

			string[] values = Read( keyPath );

			if ( values == null
				|| values.Length != 7
				|| String.IsNullOrEmpty( values[0] )
				|| values[0].Length > 64 ) {
				return false;
			}

			var numbers = new int[6];

			for ( int i = 0; i < numbers.Length; i++ )
				if ( !Int32.TryParse(
					values[i + 1],
					NumberStyles.Integer,
					CultureInfo.InvariantCulture,
					out numbers[i]
				) || Math.Abs( (long)numbers[i] ) > 131072 ) {
					return false;
				}
			int savedDpi = numbers[0];

			if ( savedDpi < 48
				|| savedDpi > 960
				|| numbers[3] < 1
				|| numbers[4] < 1
				|| ( numbers[5] != 0 && numbers[5] != 1 ) ) {
				return false;
			}

			IntPtr hwnd    = form.Handle;
			Screen current = Screen.FromHandle( hwnd );
			Screen target  = current;

			foreach ( Screen screen in Screen.AllScreens )
				if ( String.Equals(
					screen.DeviceName,
					values[0],
					StringComparison.OrdinalIgnoreCase
				) ) {
					target = screen;
					break;
				}
			Rectangle work = target.WorkingArea;

			if ( work.Width <= 0 || work.Height <= 0 )
				return false;

			if ( target.DeviceName != current.DeviceName ) {
				// Move the still-hidden window onto its target before querying
				// its per-monitor DPI or using its scaled minimum track size.
				const uint SWP_NOZORDER = 4, SWP_NOACTIVATE = 16;

				if ( !SetWindowPos(
					hwnd,
					IntPtr.Zero,
					work.Left,
					work.Top,
					work.Width,
					work.Height,
					SWP_NOZORDER | SWP_NOACTIVATE
				) ) {
					return false;
				}
			}
			int dpi = (int)GetDpiForWindow( hwnd );

			if ( dpi <= 0 )
				return false;

			FitMinimumTo( work.Size );
			Rectangle offsets   = new Rectangle(
				numbers[1],
				numbers[2],
				numbers[3],
				numbers[4]
			);
			Rectangle fitted    = Fit(
				offsets,
				savedDpi,
				dpi,
				target.Bounds,
				work.Size,
				form.MinimumSize
			);
			Placement placement = new Placement { Length = Marshal.SizeOf( typeof( Placement ) ) };

			if ( !GetWindowPlacement( hwnd, ref placement ) )
				return false;

			placement.Normal = new Rect {
				Left = fitted.Left,
				Top = fitted.Top,
				Right = fitted.Right,
				Bottom = fitted.Bottom
			};
			placement.Flags  = 0;
			placement.Show   = 0; // SW_HIDE: WinForms will show the fully laid-out form.

			if ( !SetWindowPlacement( hwnd, ref placement ) )
				return false;

			if ( numbers[5] == 1 )
				form.WindowState = FormWindowState.Maximized;

			return true;
		}
	}
}
