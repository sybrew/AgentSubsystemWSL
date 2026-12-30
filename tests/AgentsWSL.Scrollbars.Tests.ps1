# Inspect the native non-client track, which Control.DrawToBitmap omits.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
$windows = Join-Path $PSScriptRoot '..\windows'
Add-Type -Path @((Join-Path $windows 'AgentsWSL.Theme.cs'), (Join-Path $windows 'AgentsWSL.FolderGrid.cs')) -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
Add-Type -TypeDefinition @'
using System;
using System.Drawing;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class ScrollbarFixture {
	[StructLayout( LayoutKind.Sequential )]
	private struct Rect {
		public int Left, Top, Right, Bottom;
	}

	[StructLayout( LayoutKind.Sequential )]
	private struct ScrollBarInfo {
		public int Size;
		public Rect Bounds;
		public int ArrowSize, ThumbStart, ThumbEnd, Reserved;
		[MarshalAs( UnmanagedType.ByValArray, SizeConst = 6 )]
		public int[] State;
	}

	[DllImport( "user32.dll" )]
	private static extern bool GetWindowRect( IntPtr window, out Rect bounds );

	[StructLayout( LayoutKind.Sequential )]
	private struct ComboInfo {
		public int Size;
		public Rect Item, Button;
		public int State;
		public IntPtr Combo, Edit, List;
	}

	[DllImport( "user32.dll" )]
	private static extern bool GetComboBoxInfo( IntPtr combo, ref ComboInfo info );

	[DllImport( "user32.dll" )]
	private static extern bool GetScrollBarInfo(
		IntPtr window,
		int id,
		ref ScrollBarInfo info
	);

	[DllImport( "user32.dll" )]
	private static extern bool PrintWindow( IntPtr window, IntPtr dc, uint options );

	[DllImport( "user32.dll" )]
	public static extern IntPtr SendMessage(
		IntPtr window,
		int message,
		IntPtr value,
		IntPtr data
	);

	[DllImport( "user32.dll" )]
	private static extern IntPtr GetDC( IntPtr window );

	[DllImport( "user32.dll" )]
	private static extern int ReleaseDC( IntPtr window, IntPtr dc );

	[DllImport( "gdi32.dll" )]
	private static extern bool BitBlt(
		IntPtr target,
		int x,
		int y,
		int width,
		int height,
		IntPtr source,
		int sourceX,
		int sourceY,
		uint operation
	);

	[StructLayout( LayoutKind.Sequential )]
	private struct ToolInfo {
		public int Size, Flags;
		public IntPtr Window, Id;
		public Rect Bounds;
		public IntPtr Instance, Text, Data, Reserved;
	}

	[DllImport( "user32.dll", EntryPoint = "SendMessageW" )]
	private static extern IntPtr ToolMessage(
		IntPtr tip,
		int message,
		IntPtr value,
		ref ToolInfo tool );

	[DllImport( "user32.dll" )]
	private static extern bool IsWindowVisible( IntPtr window );

	private static Rectangle CellTextBounds( ListViewItem item, int column ) {
		return column == 0 ? item.GetBounds( ItemBoundsPortion.Label ) : item.SubItems[column].Bounds;
	}

	// PrintWindow would repaint the row and hide a transient direct-to-window draw.
	private static int[] TextPixels( ListViewItem item, int column ) {

		Rectangle box = CellTextBounds( item, column );
		box.Width = Math.Min( 90, box.Width );

		using ( var image = new Bitmap( box.Width, box.Height ) ) using ( var graphics = Graphics.FromImage( image ) ) {
			IntPtr target = graphics.GetHdc(), window = item.ListView.Handle, source = GetDC( window );

			try {
				if ( !BitBlt( target, 0, 0, box.Width, box.Height, source, box.Left, box.Top, 0x00cc0020 /* SRCCOPY */ ) )
					throw new Exception( "Could not read the package text surface." );
			} finally {
				ReleaseDC( window, source );
				graphics.ReleaseHdc( target );
			}
			var pixels = new int[box.Width * box.Height];

			for ( int y = 0; y < box.Height; y++ )
				for ( int x = 0; x < box.Width; x++ )
					pixels[y * box.Width + x] = image.GetPixel( x, y ).ToArgb();

			if ( pixels.All( pixel => pixel == pixels[0] ) )
				throw new Exception( "Test cell text is not visible." );

			return pixels;
		}
	}

	private static void HoverCell( ListView list, int index, int column ) {

		Rectangle cell = CellTextBounds( list.Items[index], column );
		int x          = cell.Left + 5, y = cell.Top + cell.Height / 2;
		SendMessage( list.Handle, 0x200 /* WM_MOUSEMOVE */, IntPtr.Zero, (IntPtr)( x | ( y << 16 ) ) );
	}

	private static void CheckTooltipTransition( ListView list, ListViewItem row ) {

		// Use the list's native tooltip. A tracked tool produces actual show,
		// overlap and dismiss events without moving the operator's pointer.
		const int getToolTips   = 0x104e, addTool = 0x432, deleteTool = 0x433;
		const int trackPosition = 0x412, trackActivate = 0x411;
		var tooltip             = SendMessage(
			list.Handle,
			getToolTips,
			IntPtr.Zero,
			IntPtr.Zero
		);
		var tool                = new ToolInfo { Size = Marshal.SizeOf( typeof( ToolInfo ) ), Window = list.Handle, Id = (IntPtr)17, Flags = 0x20 | 0x80 /* TRACK | ABSOLUTE */, Text = Marshal.StringToHGlobalUni( "Fixture tooltip." ) };
		var before              = Enumerable.Range( 0, list.Columns.Count ).Select( column => TextPixels( row, column ) ).ToArray();

		try {
			if ( tooltip == IntPtr.Zero || ToolMessage(
				tooltip,
				addTool,
				IntPtr.Zero,
				ref tool
			) == IntPtr.Zero ) {
				throw new Exception( "The Software tooltip is unavailable." );
			}

			var label      = CellTextBounds( row, 0 );
			Point location = list.PointToScreen( new Point( label.Left + 2, label.Top + 2 ) );
			SendMessage(
				tooltip,
				trackPosition,
				IntPtr.Zero,
				(IntPtr)( ( location.X & 65535 ) | ( location.Y << 16 ) )
			);
			ToolMessage( tooltip, trackActivate, (IntPtr)1, ref tool );
			Application.DoEvents();

			if ( !IsWindowVisible( tooltip ) )
				throw new Exception( "The native row tooltip did not appear." );

			Rect bounds;

			if ( !GetWindowRect( tooltip, out bounds ) )
				throw new Exception( "The tooltip bounds are unavailable." );

			var popup = Rectangle.FromLTRB(
				bounds.Left,
				bounds.Top,
				bounds.Right,
				bounds.Bottom
			);

			if ( !popup.IntersectsWith( list.RectangleToScreen( row.Bounds ) ) )
				throw new Exception( "The fixture tooltip did not cover the hovered package." );

			for ( int column = 0; column < before.Length; column++ )
				if ( !popup.IntersectsWith( list.RectangleToScreen( CellTextBounds( row, column ) ) ) && !before[column].SequenceEqual( TextPixels( row, column ) ) )
					throw new Exception( "Showing the tooltip changed uncovered text in column " + column + "." );

			ToolMessage( tooltip, trackActivate, IntPtr.Zero, ref tool );
			// Windows can finish dismissing an animated tooltip on a later message.
			var dismissal = System.Diagnostics.Stopwatch.StartNew();
			Application.DoEvents();

			while ( IsWindowVisible( tooltip ) && dismissal.ElapsedMilliseconds < 1000 ) {
				System.Threading.Thread.Sleep( 10 );
				Application.DoEvents();
			}

			if ( IsWindowVisible( tooltip ) )
				throw new Exception( "The native row tooltip did not close." );

			for ( int column = 0; column < before.Length; column++ )
				if ( !before[column].SequenceEqual( TextPixels( row, column ) ) )
					throw new Exception( "Closing the tooltip changed the text in column " + column + "." );
		} finally {
			if ( tooltip != IntPtr.Zero )
				ToolMessage(
				tooltip,
				deleteTool,
				IntPtr.Zero,
				ref tool
			);
			Marshal.FreeHGlobal( tool.Text );
		}
	}

	public static void CheckSoftwareHover( ListView list, int freshRow ) {

		list.Focus();
		ListViewItem selected = list.Items[0];
		selected.Focused = selected.Selected = true;
		list.EnsureVisible( freshRow + 1 );
		list.Update();

		// Compare visible text at first entry, after the popup, and on revisit.
		for ( int row = freshRow; row <= freshRow + 1; row++ ) {
			for ( int column = 0; column < list.Columns.Count; column++ ) {
				var beforeHover = TextPixels( list.Items[row], column );
				HoverCell( list, row, column );

				if ( !beforeHover.SequenceEqual( TextPixels( list.Items[row], column ) ) )
					throw new Exception( "Pointer movement changed the rendered text in column " + column + "." );
			}
			CheckTooltipTransition( list, list.Items[row] );
		}
		HoverCell( list, freshRow, 0 );
		ListViewItem hovered   = list.Items[freshRow + 1];
		string originalVersion = hovered.SubItems[1].Text;
		var before             = TextPixels( hovered, 1 );
		hovered.SubItems[1].Text = "Updated";
		list.Update();

		if ( before.SequenceEqual( TextPixels( hovered, 1 ) ) )
			throw new Exception( "A real change to the hovered version was not painted." );

		hovered.SubItems[1].Text = originalVersion;
		selected.EnsureVisible();
		long styles = SendMessage( list.Handle, 0x1037 /* LVM_GETEXTENDEDLISTVIEWSTYLE */, IntPtr.Zero, IntPtr.Zero ).ToInt64();

		if ( ( styles & 0x10000 /* LVS_EX_DOUBLEBUFFER */ ) == 0 )
			throw new Exception( "The native package list does not buffer its row paints." );

		if ( !selected.Focused || !selected.Selected || list.CheckedItems.Count != 0 )
			throw new Exception( "Hovering changed the selected, focused, or checked package." );

		SendMessage( list.Handle, 0x100 /* WM_KEYDOWN */, (IntPtr)Keys.Space, IntPtr.Zero );

		if ( !selected.Checked )
			throw new Exception( "Space did not check the focused package." );

		int x = selected.GetBounds( ItemBoundsPortion.Label ).Left / 2, y = selected.Bounds.Top + selected.Bounds.Height / 2;

		if ( list.HitTest( x, y ).Location != ListViewHitTestLocations.StateImage )
			throw new Exception( "The package checkbox is outside its native hit target." );

		IntPtr click = (IntPtr)( x | ( y << 16 ) );
		SendMessage( list.Handle, 0x201 /* WM_LBUTTONDOWN */, (IntPtr)1, click );
		SendMessage( list.Handle, 0x202 /* WM_LBUTTONUP */, IntPtr.Zero, click );

		if ( selected.Checked )
			throw new Exception( "Clicking the package checkbox did not uncheck it." );
	}

	private static double LinearChannel( byte value ) {

		double channel = value / 255.0;

		return channel <= 0.04045 ? channel / 12.92 : Math.Pow( ( channel + 0.055 ) / 1.055, 2.4 );
	}

	private static double Luminance( Color color ) {
		return 0.2126 * LinearChannel( color.R ) + 0.7152 * LinearChannel( color.G ) + 0.0722 * LinearChannel( color.B );
	}

	public static void CheckDisabledCaption( CheckBox box, bool dark ) {

		if ( box.Enabled || box.AccessibilityObject.Role != AccessibleRole.CheckButton ||
			( box.AccessibilityObject.State & AccessibleStates.Unavailable ) == 0 )
			throw new Exception( "The pending control must remain a disabled, accessible checkbox." );

		if ( !dark || SystemInformation.HighContrast ) return;

		using ( var pixels = new Bitmap( box.Width, box.Height ) ) using ( var graphics = Graphics.FromImage( pixels ) ) {
			// WM_PRINTCLIENT must cover the old surface even when the owner was showing a different window.
			graphics.Clear( Color.Fuchsia );
			IntPtr dc = graphics.GetHdc();

			try {
				SendMessage( box.Handle, 0x0318 /* WM_PRINTCLIENT */, dc, (IntPtr)0x0c );
			} finally {
				graphics.ReleaseHdc( dc );
			}
			double face = Luminance( box.BackColor );
			int ink = 0;

			for ( int y = 0; y < box.Height; y++ ) {
				for ( int x = 0; x < box.Width; x++ ) {
					Color pixel = pixels.GetPixel( x, y );

					if ( pixel.ToArgb() == Color.Fuchsia.ToArgb() )
						throw new Exception( "The disabled checkbox left part of its client area unpainted." );
					// Sample the caption only. Ignore the checkbox glyph and its border.
					if ( x >= box.Width / 4 && ( Luminance( pixel ) + 0.05 ) / ( face + 0.05 ) >= 4.5 ) ++ink;
				}
			}

			if ( ink < 20 ) throw new Exception( "The disabled checkbox caption disappeared into its dark surface." );
		}
	}

	public static void CheckOutline( Control field, Color edge ) {

		// Read client pixels before Windows scales a non-DPI-aware test
		// process's PrintWindow output to the monitor.
		using ( var pixels = new Bitmap( field.Width, field.Height ) ) {
			field.DrawToBitmap( pixels, field.ClientRectangle );

			int x = field.Width / 2, y = field.Height / 2;
			int inset = field.ContainsFocus ? 1 : 0;

			foreach ( var point in new[] {
				new Point( x, inset ), new Point( x, field.Height - inset - 1 ),
				new Point( inset, y ), new Point( field.Width - inset - 1, y )
			} ) {
				Color pixel = pixels.GetPixel( point.X, point.Y );

				if ( pixel.ToArgb() != edge.ToArgb() )
					throw new Exception( string.Format(
						"{0} outline at {1} should be {2}, got {3}. Focused: {4}.",
						field.GetType().Name, point, edge, pixel, field.ContainsFocus
					) );
			}
		}
	}

	public static void CheckChoiceFace( ComboBox choice ) {

		var native = new ComboInfo { Size = Marshal.SizeOf( typeof( ComboInfo ) ) };

		if ( !GetComboBoxInfo( choice.Handle, ref native ) )
			throw new Exception( "Test selector has no native button." );

		using ( var pixels = new Bitmap( choice.Width, choice.Height ) ) using ( var graphics = Graphics.FromImage( pixels ) ) {
			graphics.Clear( Color.Magenta );
			IntPtr dc = graphics.GetHdc();

			try {
				if ( !PrintWindow( choice.Handle, dc, 2 ) )
					throw new Exception( "Could not render test selector." );
			} finally {
				graphics.ReleaseHdc( dc );
			}
			var arrow = native.Button;
			int y     = choice.Height / 2;

			if ( pixels.GetPixel( arrow.Left - 6, y ).GetBrightness() > 0.30 || pixels.GetPixel( arrow.Right - 4, y - 4 ).GetBrightness() > 0.30 )
				throw new Exception( "The closed selector or its arrow button has a light face." );

			bool label = false;

			for ( int x = 2; x < arrow.Left - 2 && !label; x++ )
				for ( int row = 3; row < choice.Height - 3; row++ )
					if ( pixels.GetPixel( x, row ).GetBrightness() > 0.70 ) {
						label = true;
						break;
					}

			if ( !label )
				throw new Exception( "The selected item has no visible text." );

			// At fractional display scales, every chevron pixel can be blended.
			// Check for visible ink at 3:1 contrast against the rendered button.
			double face = Luminance( pixels.GetPixel( arrow.Right - 3, arrow.Top + 2 ) );
			int ink     = 0;
			int inset   = Math.Max( 2, ( arrow.Bottom - arrow.Top ) / 4 );

			for ( int x = arrow.Left + 2; x < arrow.Right - 2; x++ )
				for ( int row = arrow.Top + inset; row < arrow.Bottom - inset; row++ )
					if ( ( Luminance( pixels.GetPixel( x, row ) ) + 0.05 ) / ( face + 0.05 ) >= 3.0 && ++ink >= 3 )
						return;
			throw new Exception( "The selector arrow has no contrasting glyph." );
		}
	}

	public static Color Track( Control owner, bool horizontal ) {

		IntPtr handle = owner.Handle;

		if ( owner is ComboBox ) {
			var popup = new ComboInfo { Size = Marshal.SizeOf( typeof( ComboInfo ) ) };

			if ( !GetComboBoxInfo( handle, ref popup ) || popup.List == IntPtr.Zero )
				throw new Exception( "Test dropdown is unavailable." );

			handle = popup.List;
		}
		var bar = new ScrollBarInfo { Size = Marshal.SizeOf( typeof( ScrollBarInfo ) ) };
		Rect window;
		int id = owner is ScrollBar ? -4 : horizontal ? -6
													  : -5;

		if ( !GetWindowRect( handle, out window ) || !GetScrollBarInfo( handle, id, ref bar ) || ( bar.State[0] & 0x8000 ) != 0 )
			throw new Exception( "Test scrollbar is not visible." );

		Rect r     = bar.Bounds;
		int length = horizontal ? r.Right - r.Left : r.Bottom - r.Top;
		int track  = ( length - bar.ArrowSize + bar.ThumbEnd ) / 2;

		if ( track <= bar.ThumbEnd || track >= length - bar.ArrowSize )
			throw new Exception( "Expected track below thumb." );

		int x = ( horizontal ? r.Left + track : ( r.Left + r.Right ) / 2 ) - window.Left;
		int y = ( horizontal ? ( r.Top + r.Bottom ) / 2 : r.Top + track ) - window.Top;

		using ( var pixels = new Bitmap(
			window.Right - window.Left,
			window.Bottom - window.Top
		) ) using ( var graphics = Graphics.FromImage( pixels ) ) {
			graphics.Clear( Color.Magenta );
			IntPtr dc = graphics.GetHdc();

			try {
				if ( owner is ComboBox ) {
					// PrintWindow may return an all-black frame while the popup animates.
					// Paint its client and non-client areas directly into this bitmap.
					SendMessage( handle, 0x0317 /* WM_PRINT */, dc, (IntPtr)0x0e /* PRF_NONCLIENT | PRF_CLIENT | PRF_ERASEBKGND */ );
				} else if ( !PrintWindow( handle, dc, 2 ) ) {
					throw new Exception( "Could not render test window." );
				}
			} finally {
				graphics.ReleaseHdc( dc );
			}
			var sample = pixels.GetPixel( x, y );

			if ( sample.ToArgb() == Color.Magenta.ToArgb() )
				throw new Exception( "No scrollbar pixel was painted." );

			if ( owner is ComboBox ) {
				int first = pixels.GetPixel( 3, 3 ).ToArgb();
				bool ink  = false;

				for ( int row = 3; row < Math.Min( 32, pixels.Height - 1 ) && !ink; row++ )
					for ( int col = 3; col < Math.Min( 64, x ) && !ink; col++ )
						ink = pixels.GetPixel( col, row ).ToArgb() != first;

				if ( !ink )
					throw new Exception( "The dropdown contents were not rendered." );
			}
			return sample;
		}
	}
}
'@ -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','System.Core.dll','Accessibility.dll'

function Test-InputOutline ( $Tabs ) {

	$page = [Windows.Forms.TabPage]::new( 'Text input' )
	$Tabs.TabPages.Add( $page )
	$Tabs.SelectedTab = $page
	$other = [Windows.Forms.Button]::new()
	$other.Dock = 'Bottom'
	$page.Controls.Add( $other )

	try {
		foreach ( $kind in 'Single', 'Multiline', 'ReadOnly', 'Exclusions', 'EditableCombo' ) {
			if ( $kind -eq 'EditableCombo' ) {
				$inputBox = $field = [AgentsWSL.ThemeChoiceBox]::new()
				$inputBox.DropDownStyle = 'DropDown'
				[void] $inputBox.Items.Add( '/work/example' )
			} else {
				if ( $kind -eq 'Exclusions' ) {
					$inputBox = [AgentsWSL.PatternEditor]::new()
				} else {
					$inputBox = [Windows.Forms.TextBox]::new()
					$inputBox.Multiline = $kind -eq 'Multiline'
					$inputBox.ReadOnly  = $kind -eq 'ReadOnly'
				}
				$lines = if ( $inputBox.Multiline ) { 4 } else { 1 }
				$field = [AgentsWSL.TextEditorFrame]::new( $inputBox, $lines )
				if ( $field.TabStop -or $inputBox.BorderStyle -ne 'None' ) { throw "Duplicate focus target or border on $kind." }
			}
			$field.Dock = 'Top'
			$inputBox.Text = '/work/example'
			$page.Controls.Add( $field )

			foreach ( $dark in $false, $true, $false ) {
				[AgentsWSL.AppTheme]::Apply( $page, $dark )
				$custom = $dark -and -not [Windows.Forms.SystemInformation]::HighContrast
				$rest   = if ( $custom ) { [AgentsWSL.AppTheme]::Border } else { [Drawing.SystemColors]::WindowFrame }
				$focus  = if ( $custom ) { [AgentsWSL.AppTheme]::Accent } else { [Drawing.SystemColors]::Highlight }
				[void] $other.Focus()
				[Windows.Forms.Application]::DoEvents()
				[ScrollbarFixture]::CheckOutline( $field, $rest )
				if ( $field.BackColor.ToArgb() -ne $inputBox.BackColor.ToArgb() ) { throw "Mismatched padding color on $kind." }
				$bounds = $inputBox.Bounds
				$handle = $inputBox.Handle
				if ( -not $inputBox.Focus() ) { throw "Could not focus $kind." }
				$inputBox.Select( 1, 4 )
				[Windows.Forms.Application]::DoEvents()
				[ScrollbarFixture]::CheckOutline( $field, $focus )
				if ( $inputBox.SelectedText -cne 'work' -or $inputBox.Handle -ne $handle -or $inputBox.Bounds -ne $bounds ) {
					throw "Focus disrupted editing in $kind."
				}
				[void] $other.Focus()
				[Windows.Forms.Application]::DoEvents()
				[ScrollbarFixture]::CheckOutline( $field, $rest )
			}
			$field.Dispose()
		}
		Write-Output 'PASS  Focus outlines on all four edges preserve native text selection and geometry.'
	} finally {
		$page.Dispose()
	}
}

$form               = [Windows.Forms.Form]::new()
$form.Opacity       = 0
$form.ShowInTaskbar = $false
$form.ClientSize    = [Drawing.Size]::new(480, 240)
$tabs               = [Windows.Forms.TabControl]::new()
$tabs.Dock          = 'Fill'
$form.Controls.Add($tabs)
$panel                   = [Windows.Forms.Panel]::new()
$panel.AutoScroll        = $true
$panel.AutoScrollMinSize = [Drawing.Size]::new(1200, 1200)
$rich                    = [Windows.Forms.RichTextBox]::new()
$rich.Lines              = [string[]](1..80)
$text                    = [Windows.Forms.TextBox]::new()
$text.Multiline          = $true
$text.ScrollBars         = 'Vertical'
$text.Lines              = $rich.Lines
$list                    = [AgentsWSL.ThemeListView]::new()
$list.View               = 'Details'
$list.CheckBoxes         = $true
$list.FullRowSelect      = $true
$list.MultiSelect        = $false
$list.HideSelection      = $false

foreach ( $heading in 'Software', 'Managed', 'Latest', 'Status', 'Location' ) {
	[void]$list.Columns.Add($heading, 80)
}
$grid                  = [AgentsWSL.FolderGrid]::new()
$combo                 = [Windows.Forms.ComboBox]::new()
$combo.DropDownHeight  = 120
$choice                = [AgentsWSL.ThemeChoiceBox]::new()
$choice.DropDownStyle  = 'DropDownList'
$choice.DropDownHeight = 120

foreach ( $number in 1..80 ) {
	$item = $list.Items.Add("Item $number")
	[void]$item.SubItems.Add("1.$number")
	[void]$item.SubItems.Add("2.$number")
	[void]$item.SubItems.Add('Available')
	[void]$item.SubItems.Add('/bin/tool')
	[void]$combo.Items.Add("Folder $number")
	[void]$choice.Items.Add([string]$number)
	$grid.AddFolder("C:\Example\$number", "/work/$number", 'read-only', 'read-only')
}
$choice.SelectedIndex = 0
$owners               = [ordered]@{ Home = $panel; Feedback = $rich; Exclusions = $text; Software = $list; Folders = $grid; Workspace = $combo; Limits = $choice }

foreach ( $key in $owners.Keys ) {
	$page      = [Windows.Forms.TabPage]::new($key)
	$page.Name = $key
	$owners[$key].Dock = 'Fill'
	$page.Controls.Add($owners[$key])
	$tabs.TabPages.Add($page)
}
$page                   = [Windows.Forms.TabPage]::new('Resources')
$page.Name              = 'Resources'
$page.AutoScroll        = $true
$page.AutoScrollMinSize = [Drawing.Size]::new(0, 1200)
$tabs.TabPages.Add($page)
$owners['Resources'] = $page

try {
	$form.Show()
	Test-InputOutline $tabs
	$check = [AgentsWSL.ThemeCheckBox]::new()
	$check.Text = 'Restrict Git commands'
	$check.AutoSize = $true
	$check.UseCompatibleTextRendering = $false
	$panel.Controls.Add($check)

	foreach ( $size in 9, 18 ) {
		$font = [Drawing.Font]::new('Segoe UI', $size)
		try {
			$check.Font = $font
			foreach ( $dark in $false, $true, $false ) {
				[AgentsWSL.AppTheme]::Apply($check, $dark)
				$bounds = $check.Bounds
				$check.Enabled = $false
				foreach ( $state in 'Unchecked', 'Checked', 'Indeterminate' ) {
					$check.CheckState = $state
					[ScrollbarFixture]::CheckDisabledCaption($check, $dark)
				}
				$check.Enabled = $true
				if ( $check.Bounds -ne $bounds ) { throw 'Disabling the setting moved or resized it.' }
			}
		} finally {
			$check.ResetFont()
			$font.Dispose()
		}
	}
	$check.Dispose()
	$restored = @{}

	foreach ( $phase in 'Native', 'Dark', 'Restored' ) {
		[AgentsWSL.AppTheme]::Apply($form, $phase -ceq 'Dark')
		$grid.SetDarkMode($phase -ceq 'Dark')

		foreach ( $key in $owners.Keys ) {
			$tabs.SelectTab($key)
			[Windows.Forms.Application]::DoEvents()
			$owner = $owners[$key]

			if ( $owner -eq $list ) {
				$freshRow = @{ Native = 1; Dark = 3; Restored = 5 }[$phase]
				[ScrollbarFixture]::CheckSoftwareHover($list, $freshRow)
			}

			if ( $owner -eq $grid ) {
				$owner = @($grid.Controls | Where-Object { $_ -is [Windows.Forms.VScrollBar] })[0]
			}

			if ( $owner -eq $choice -and $phase -ceq 'Dark' -and -not [Windows.Forms.SystemInformation]::HighContrast ) {
				[void]$tabs.Focus()
				[ScrollbarFixture]::CheckChoiceFace($choice)
			}

			if ( $owner -is [Windows.Forms.ComboBox] ) {
				$owner.DroppedDown = $true
				[Windows.Forms.Application]::DoEvents()
			}
			$axes = if ( $owner -eq $panel ) { @($false, $true) } else { @($false) }

			foreach ( $horizontal in $axes ) {
				$id    = "$key horizontal=$horizontal"
				$color = [ScrollbarFixture]::Track($owner, $horizontal)

				if ( $phase -ceq 'Native' ) {
					$restored[$id] = $color.ToArgb()
				} elseif ( $phase -ceq 'Restored' -or [Windows.Forms.SystemInformation]::HighContrast ) {
					if ( $color.ToArgb() -ne $restored[$id] ) {
						throw "Windows' configured scrollbar colors were not restored for $id."
					}
				} elseif ( $color.GetBrightness() -gt 0.30 ) {
					throw "$id has a bright dark-mode track ($color)."
				}
			}

			if ( $owner -is [Windows.Forms.ComboBox] ) {
				$owner.DroppedDown = $false
			}
		}

		if ( $phase -ceq 'Dark' ) {
			$tabs.SelectTab('Home')
			[void][ScrollbarFixture]::SendMessage($panel.Handle, 0x20a, [IntPtr](-120 * 65536), [IntPtr]::Zero)

			if ( $panel.AutoScrollPosition.Y -ge 0 ) {
				throw 'The themed viewport did not respond to the mouse wheel.'
			}
			$panel.AutoScrollPosition = [Drawing.Point]::Empty
			$tabs.SelectTab('Software')
			$list.Items[0].Focused = $true
			[void][ScrollbarFixture]::SendMessage($list.Handle, 0x100, [IntPtr]0x23, [IntPtr]::Zero)

			if ( -not $list.Items[$list.Items.Count-1].Focused -or $list.TopItem.Index -lt 1 ) {
				throw 'End did not scroll the native list.'
			}
			$list.EnsureVisible(0)
			$tabs.SelectTab('Feedback')
			$rich.GetType().GetMethod('RecreateHandle', [Reflection.BindingFlags]'Instance,NonPublic').Invoke($rich, @())

			if ( -not [Windows.Forms.SystemInformation]::HighContrast -and [ScrollbarFixture]::Track($rich, $false).GetBrightness() -gt 0.30 ) {
				throw 'The recreated editor lost its dark scrollbar.'
			}
		}
	}
	'PASS  Windows scroll tracks, restored colors, new handles, mouse wheel and keyboard. Software text across all five columns survives native tooltip show and dismissal. Version updates, focus and checkboxes work, including readable disabled captions.'
} finally {
	$form.Dispose()
}
