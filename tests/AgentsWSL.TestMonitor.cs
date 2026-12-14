// Native event and paint helpers shared by the isolated WinForms fixtures.
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class AgentsTestMonitor {
	[StructLayout( LayoutKind.Sequential )]
	private struct Rect {
		public int Left, Top, Right, Bottom;
	}

	[StructLayout( LayoutKind.Sequential )]
	private struct ComboInfo {
		public int Size;
		public Rect Text, Button;
		public int State;
		public IntPtr Combo, Edit, List;
	}

	[DllImport( "user32.dll" )]
	private static extern IntPtr SendMessage(
		IntPtr hwnd,
		int message,
		IntPtr dpi,
		ref Rect suggested
	);

	[DllImport( "user32.dll" )]
	private static extern IntPtr SendMessage(
		IntPtr hwnd,
		int message,
		IntPtr wp,
		IntPtr lp
	);

	[DllImport( "user32.dll" )]
	private static extern bool GetComboBoxInfo( IntPtr combo, ref ComboInfo info );

	[DllImport( "user32.dll" )]
	private static extern int GetWindowLong( IntPtr window, int index );

	[StructLayout( LayoutKind.Sequential )]
	private struct ScrollInfo {
		public int Size, Mask, Min, Max, Page, Pos, Track;
	}

	[DllImport( "user32.dll" )]
	private static extern bool GetScrollInfo( IntPtr window, int bar, ref ScrollInfo info );

	public static string DescribeScroll( IntPtr window ) {
		var info = new ScrollInfo();
		info.Size = Marshal.SizeOf( info );
		info.Mask = 7;
		GetScrollInfo( window, 0, ref info );
		return string.Format( "page {0}, max {1}, pos {2}", info.Page, info.Max, info.Pos );
	}

	public static bool HasScrollBar( IntPtr window, bool vertical ) {
		return ( GetWindowLong( window, -16 ) & ( vertical ? 0x200000 : 0x100000 ) ) != 0;
	}

	[DllImport( "user32.dll" )]
	public static extern bool PrintWindow( IntPtr window, IntPtr dc, uint flags );

	// Send window messages only to our fixture. The desktop pointer stays where the user left it.
	public static void Click( IntPtr handle, int x, int y ) {

		IntPtr point = (IntPtr)( x | y << 16 );
		SendMessage( handle, 0x0201, (IntPtr)1, point );
		SendMessage( handle, 0x0202, IntPtr.Zero, point );
	}

	public static void RightClick( IntPtr handle, int x, int y ) {

		IntPtr point = (IntPtr)( x | y << 16 );
		SendMessage( handle, 0x0204, (IntPtr)2, point );
		SendMessage( handle, 0x0205, IntPtr.Zero, point );
	}

	public static void PressKey( IntPtr handle, int key ) {

		SendMessage( handle, 0x0100, (IntPtr)key, (IntPtr)1 );
		SendMessage( handle, 0x0101, (IntPtr)key, (IntPtr)0xc0000001L );
	}

	// Activate a button on the fixture independent of the desktop pointer and overlapping windows.
	public static void ClickButton( IntPtr handle ) {
		SendMessage( handle, 0x00F5, IntPtr.Zero, IntPtr.Zero );
	}

	public static void ClickChoice( IntPtr combo, int index ) {

		var info = new ComboInfo();
		info.Size = Marshal.SizeOf( info );
		var item = new Rect();

		if ( !GetComboBoxInfo( combo, ref info ) || SendMessage(
			info.List,
			0x0198,
			(IntPtr)index,
			ref item
		).ToInt32() < 0 ) {
			throw new InvalidOperationException( "The access choice has no list rectangle." );
		}

		Click( info.List, ( item.Left + item.Right ) / 2, ( item.Top + item.Bottom ) / 2 );
	}

	public static void MoveDialog( Form dialog, int previous, int next ) {

		double ratio = (double)next / previous;
		Change(
			dialog.Handle,
			next,
			dialog.Left,
			dialog.Top,
			(int)Math.Round( dialog.Width * ratio ),
			(int)Math.Round( dialog.Height * ratio )
		);
		Application.DoEvents();
	}

	public static void Change(
		IntPtr window,
		int dpi,
		int left,
		int top,
		int width,
		int height
	) {

		Rect suggested = new Rect { Left = left, Top = top, Right = left + width, Bottom = top + height };
		SendMessage( window, 0x02E0, (IntPtr)( ( dpi << 16 ) | dpi ), ref suggested );
	}

	// A control can have the correct bounds while Windows still paints a
	// startup-sized glyph. Measure just the ink before the caption.
	public static Rectangle MeasureCheckBox( CheckBox box, int inset ) {

		using ( var image = new Bitmap( box.Width, box.Height ) ) {
			box.DrawToBitmap( image, box.ClientRectangle );
			int face = image.GetPixel( 0, 0 ).ToArgb();
			int left = inset, top = box.Height, right = 0, bottom = 0;

			for ( int y = 0; y < box.Height; y++ )
				for ( int x = 0; x < inset; x++ )
					if ( image.GetPixel( x, y ).ToArgb() != face ) {
						left   = Math.Min( left, x );
						top    = Math.Min( top, y );
						right  = Math.Max( right, x + 1 );
						bottom = Math.Max( bottom, y + 1 );
					}

			return Rectangle.FromLTRB( left, top, right, bottom );
		}
	}

	// Keep native layout fixed. The two comparison renders identify glyph
	// and label pixels independently of colors, anti-aliasing and font size.
	public static int MeasureIconTextGap( Button button ) {

		var image  = button.Image;
		var color  = button.ForeColor;
		var bounds = button.ClientRectangle;

		using ( var original = new Bitmap( bounds.Width, bounds.Height ) ) using ( var label = new Bitmap( bounds.Width, bounds.Height ) ) using ( var tinted = new Bitmap( bounds.Width, bounds.Height ) ) using ( var blank = new Bitmap( image.Width, image.Height ) ) {
			try {
				button.DrawToBitmap( original, bounds );
				button.Image = blank;
				button.DrawToBitmap( label, bounds );
				button.ForeColor = Color.Magenta;
				button.DrawToBitmap( tinted, bounds );
			} finally {
				button.ForeColor = color;
				button.Image     = image;
			}
			int iconEnd = -1, textStart = bounds.Width;

			for ( int x = 0; x < bounds.Width; x++ )
				for ( int y = 0; y < bounds.Height; y++ ) {
					int fromLeading = button.RightToLeft == RightToLeft.Yes ? bounds.Width - 1 - x : x;
					int normal      = label.GetPixel( x, y ).ToArgb();

					if ( original.GetPixel( x, y ).ToArgb() != normal )
						iconEnd = Math.Max( iconEnd, fromLeading );

					if ( tinted.GetPixel( x, y ).ToArgb() != normal )
						textStart = Math.Min( textStart, fromLeading );
				}

			if ( iconEnd < 0 || textStart == bounds.Width )
				throw new Exception( "About glyph or label missing." );

			return textStart - iconEnd - 1;
		}
	}

	// Keep an otherwise empty title nonempty so Windows retains its image-before-text layout.
	public static int[] MeasureHomeInk( Button button ) {

		var bounds = button.ClientRectangle;

		using ( var original = new Bitmap( bounds.Width, bounds.Height ) ) using ( var iconOnly = new Bitmap( bounds.Width, bounds.Height ) ) {
			button.DrawToBitmap( original, bounds );
			string text = button.Text;

			try {
				button.Text = "\u00A0";
				button.DrawToBitmap( iconOnly, bounds );
			} finally {
				button.Text = text;
			}
			int textStart = bounds.Width, iconEnd = -1;

			for ( int y = 4; y < bounds.Height - 4; y++ )
				for ( int x = 4; x < textStart; x++ )
					if ( original.GetPixel( x, y ) != iconOnly.GetPixel( x, y ) ) {
						textStart = x;
						break;
					}

			for ( int y = 4; y < bounds.Height - 4; y++ ) {
				Color face = iconOnly.GetPixel( bounds.Width - 10, y );

				for ( int x = 4; x < textStart; x++ ) {
					Color ink = iconOnly.GetPixel( x, y );

					if ( Math.Abs( ink.R - face.R ) + Math.Abs( ink.G - face.G ) + Math.Abs( ink.B - face.B ) > 90 )
						iconEnd = Math.Max( iconEnd, x );
				}
			}

			if ( iconEnd < 0 || textStart == bounds.Width )
				throw new Exception( "Home glyph or label missing." );

			return new[] { iconEnd, textStart };
		}
	}
}
