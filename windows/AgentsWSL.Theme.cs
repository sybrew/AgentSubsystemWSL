// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using CheckBoxState = System.Windows.Forms.VisualStyles.CheckBoxState;

namespace AgentsWSL {
	public static class AppTheme {
		public static readonly Color Surface        = Color.FromArgb( 32, 32, 32 );
		public static readonly Color Raised         = Color.FromArgb( 45, 45, 45 );
		public static readonly Color Text           = Color.FromArgb( 243, 243, 243 );
		public static readonly Color Border         = Color.FromArgb( 96, 96, 96 );
		public static readonly Color Selection      = Color.FromArgb( 57, 79, 99 );
		public static readonly Color SelectedText   = Color.White;
		public static readonly Color Accent         = Color.FromArgb( 142, 207, 249 );
		private static readonly Color Hover         = Color.FromArgb( 58, 58, 58 );
		internal static readonly Color DisabledText = Color.FromArgb( 178, 178, 178 );
		private static readonly ToolStripRenderer MenuRenderer = new DarkMenuRenderer();

		public static void Apply( Control root, bool dark ) {
			ApplyControl( root, dark && !SystemInformation.HighContrast );
		}

		[DllImport( "uxtheme.dll", CharSet = CharSet.Unicode, ExactSpelling = true )]
		internal static extern int SetWindowTheme(
			IntPtr window,
			string app,
			string classes
		);

		[StructLayout( LayoutKind.Sequential )]
		private struct NativeRect {
			public int Left, Top, Right, Bottom;
		}

		[StructLayout( LayoutKind.Sequential )]
		private struct ComboInfo {
			public int Size;
			public NativeRect Item, Button;
			public int ButtonState;
			public IntPtr Combo, Edit, List;
		}

		[DllImport( "user32.dll" )]
		private static extern bool GetComboBoxInfo( IntPtr combo, ref ComboInfo info );

		// Flat WinForms selectors use the light system color around a disabled
		// item. Repaint only that inset and leave the native value intact.
		internal static void FillDisabledChoiceFrame( Graphics graphics, ComboBox choice ) {

			var info = new ComboInfo { Size = Marshal.SizeOf( typeof( ComboInfo ) ) };
			if ( !GetComboBoxInfo( choice.Handle, ref info ) ) return;

			var item = info.Item;
			using ( var frame = new Region( choice.ClientRectangle ) )
			using ( var fill = new SolidBrush( choice.BackColor ) ) {
				frame.Exclude( Rectangle.FromLTRB( item.Left, item.Top, item.Right, item.Bottom ) );
				graphics.FillRegion( fill, frame );
			}
		}

		private static void ThemeScrollHandle( Control owner, bool dark ) {

			IntPtr handle = owner.Handle;

			if ( owner is ComboBox ) {
				if ( owner is ThemeChoiceBox )
					SetWindowTheme(
					handle,
					dark ? "DarkMode_CFD" : null,
					null
				);
				// The dropdown list owns its scrollbar in a separate popup window.
				var info = new ComboInfo { Size = Marshal.SizeOf( typeof( ComboInfo ) ) };

				if ( !GetComboBoxInfo( handle, ref info ) || info.List == IntPtr.Zero )
					return;

				handle = info.List;
			}
			SetWindowTheme( handle, dark ? "DarkMode_Explorer" : null, null );
		}

		private static void OnDarkScrollHandleCreated( object sender, EventArgs e ) {
			if ( !SystemInformation.HighContrast )
				ThemeScrollHandle( (Control)sender, true );
		}

		private static void SetScrollbarTheme( Control control, bool dark ) {

			// Windows paints the track outside the client area on scrolling panels,
			// lists and editors. Keep its native input, hit testing and sizing.
			control.HandleCreated -= OnDarkScrollHandleCreated;

			if ( dark )
				control.HandleCreated += OnDarkScrollHandleCreated;

			if ( control.IsHandleCreated )
				ThemeScrollHandle( control, dark );
		}

		private static void ApplyControl( Control control, bool dark ) {

			// The folder grid owns its cell styles and its inline editor.
			if ( control is DataGridView ) {
				foreach ( Control child in control.Controls )
					if ( child is ScrollBar )
						SetScrollbarTheme( child, dark );

				return;
			}
			ScrollableControl container = control as ScrollableControl;
			TextBoxBase editor          = control as TextBoxBase;
			TextEditorFrame frame       = control as TextEditorFrame;

			if ( ( container != null && container.AutoScroll )
				|| ( editor != null && editor.Multiline )
				|| control is ScrollBar || control is ListView || control is ComboBox ) {
				SetScrollbarTheme( control, dark );
			}
			ThemeTabControl tabs     = control as ThemeTabControl;
			ThemeListView list       = control as ThemeListView;
			TabPage page             = control as TabPage;
			Button button            = control as Button;
			ThemeButton themedButton = control as ThemeButton;
			ThemeChoiceBox choice    = control as ThemeChoiceBox;
			ThemeCheckBox check      = control as ThemeCheckBox;

			var link = control as LinkLabel;
			if ( link != null )
				link.LinkColor = link.ActiveLinkColor = link.VisitedLinkColor = dark ? Accent : SystemColors.HotTrack;

			if ( frame != null )
				frame.Dark = dark;

			if ( check != null )
				check.Dark = dark;

			if ( choice != null )
				choice.DarkMode = dark;

			if ( themedButton != null )
				themedButton.Dark = dark;

			if ( tabs != null )
				tabs.SetDark( dark );

			if ( list != null )
				list.SetDark( dark );

			if ( dark ) {
				bool field = frame != null || control is TextBoxBase || control is UpDownBase || choice != null || list != null;
				control.BackColor = field || button != null ? Raised : Surface;
				control.ForeColor = Text;
			} else {
				if ( frame != null || ( editor != null && editor.Parent is TextEditorFrame ) )
					control.BackColor = SystemColors.Window;
				else
					control.ResetBackColor();
				control.ResetForeColor();
			}

			if ( page != null )
				page.UseVisualStyleBackColor = !dark;

			if ( button != null ) {
				button.FlatStyle = dark ? FlatStyle.Flat : FlatStyle.Standard;
				button.FlatAppearance.BorderColor        = dark ? Border : Color.Empty;
				button.FlatAppearance.MouseOverBackColor = dark ? Hover : Color.Empty;
				button.FlatAppearance.MouseDownBackColor = dark ? Selection : Color.Empty;
				button.UseVisualStyleBackColor = !dark;
				var launch = button as HomeAppButton;

				if ( launch != null )
					launch.UpdateIconLayout();
			}

			if ( control is NumericUpDown ) {
				// UpDownBase propagates colors to its edit field. Its arrow
				// surface exposes Paint and keeps handling mouse/keyboard input.
				foreach ( Control part in control.Controls ) {
					if ( part is TextBoxBase ) continue;

					part.Paint -= PaintStepper;

					if ( dark )
						part.Paint += PaintStepper;
					part.Invalidate();
				}
			} else {
				foreach ( Control child in control.Controls )
					ApplyControl( child, dark );
			}
			control.Invalidate();
		}

		private static void PaintStepper( object sender, PaintEventArgs e ) {

			Control part = (Control)sender;
			int width    = part.ClientSize.Width, height = part.ClientSize.Height;

			if ( width < 4 || height < 6 ) return;

			e.Graphics.Clear( Raised );
			int half      = height / 2;
			Point pointer = part.PointToClient( Control.MousePosition );

			if ( part.Enabled && part.ClientRectangle.Contains( pointer ) )
				using ( Brush hot = new SolidBrush( part.Capture ? Selection : Hover ) )
					e.Graphics.FillRectangle(
						hot,
						0,
						pointer.Y < half ? 0 : half,
						width,
						half
					);

			using ( Pen edge = new Pen( Border ) ) {
				e.Graphics.DrawLine( edge, 0, half, width, half );
				e.Graphics.DrawLine( edge, 0, 0, 0, height );
			}
			int x  = width / 2, size = Math.Max( 1, Math.Min( width / 4, half / 3 ) );
			int up = half / 2, down = half + ( height - half ) / 2;

			using ( Brush ink = new SolidBrush( part.Enabled ? Text : DisabledText ) ) {
				e.Graphics.FillPolygon(
					ink,
					new Point[] {
						new Point( x - size, up + size / 2 ),
						new Point( x, up - size + size / 2 ),
						new Point( x + size, up + size / 2 )
					}
				);
				e.Graphics.FillPolygon(
					ink,
					new Point[] {
						new Point( x - size, down - size / 2 ),
						new Point( x, down + size - size / 2 ),
						new Point( x + size, down - size / 2 )
					}
				);
			}
		}

		public static void ApplyMenu( ContextMenuStrip menu, bool dark ) {

			if ( dark && !SystemInformation.HighContrast ) {
				menu.BackColor = Raised;
				menu.ForeColor = Text;
				menu.Renderer  = MenuRenderer;
			} else {
				menu.ResetBackColor();
				menu.ResetForeColor();
				menu.RenderMode = ToolStripRenderMode.ManagerRenderMode;
			}
			menu.Invalidate();
		}

		private sealed class DarkMenuRenderer : ToolStripProfessionalRenderer {
			public DarkMenuRenderer() : base( new DarkMenuColors() ) {
				RoundedEdges = false;
			}

			protected override void OnRenderItemText( ToolStripItemTextRenderEventArgs e ) {

				e.TextColor = e.Item.Enabled ? Text : DisabledText;
				base.OnRenderItemText( e );
			}
		}

		private sealed class DarkMenuColors : ProfessionalColorTable {
			public override Color ToolStripDropDownBackground {
				get { return Raised; }
			}

			public override Color ImageMarginGradientBegin {
				get { return Raised; }
			}

			public override Color ImageMarginGradientMiddle {
				get { return Raised; }
			}

			public override Color ImageMarginGradientEnd {
				get { return Raised; }
			}

			public override Color MenuItemSelected {
				get { return Selection; }
			}

			public override Color MenuItemBorder {
				get { return Accent; }
			}

			public override Color MenuBorder {
				get { return Border; }
			}

			public override Color SeparatorDark {
				get { return Border; }
			}

			public override Color SeparatorLight {
				get { return Raised; }
			}
		}
	}

	// Use RichEdit for its on-demand scrollbar, but accept only plain text.
	public sealed class PatternEditor : RichTextBox {
		[DllImport( "user32.dll" )]
		private static extern IntPtr SendMessage( IntPtr window, int message, IntPtr wp, IntPtr lp );

		public PatternEditor() {

			DetectUrls  = false;
			BorderStyle = BorderStyle.None;
			WordWrap    = true;
			ScrollBars  = RichTextBoxScrollBars.Vertical;
			Dock        = DockStyle.Fill;
		}

		protected override bool IsInputKey( Keys keyData ) {

			// A new pattern must never invoke the dialog's default Save button.
			return keyData == Keys.Enter || keyData == ( Keys.Shift | Keys.Enter ) || base.IsInputKey( keyData );
		}

		protected override void OnHandleCreated( EventArgs e ) {

			// Set the mode before WinForms restores the previous text.
			const int EM_SETTEXTMODE = 0x0459;
			const int TM_PLAINTEXT   = 1;
			SendMessage( Handle, EM_SETTEXTMODE, (IntPtr)TM_PLAINTEXT, IntPtr.Zero );
			base.OnHandleCreated( e );
		}
	}

	// Keep the native editor for keyboard, selection and accessibility. Only
	// the surrounding panel owns the outline, so focus never moves the text.
	public sealed class TextEditorFrame : Panel {
		private readonly TextBoxBase editor;
		private readonly int lines;
		internal bool Dark { get; set; }
		public bool FitToText { get; set; }

		public TextEditorFrame( TextBoxBase editor, int lines ) {

			this.editor = editor;
			this.lines  = lines;

			DoubleBuffered = true;
			ResizeRedraw   = true;
			TabStop        = false;
			AutoSizeMode   = AutoSizeMode.GrowAndShrink;
			AutoSize       = true;
			Dock           = editor.Dock;
			Margin         = editor.Margin;
			Padding        = editor.Multiline ? new Padding( 8 ) : new Padding( 6, 4, 6, 4 );

			editor.BorderStyle = BorderStyle.None;
			editor.Dock        = editor.Multiline ? DockStyle.Fill : DockStyle.Top;
			Controls.Add( editor );
		}

		public int PreferredHeight {
			get {
				int height = editor.Multiline ? lines * editor.Font.Height : editor.PreferredHeight;
				return height + Padding.Vertical;
			}
		}

		public override Size GetPreferredSize( Size proposedSize ) {

			if ( editor == null ) return base.GetPreferredSize( proposedSize );

			int height = PreferredHeight;

			// A read-only example can grow with wrapping. Keep editable fields
			// at their requested line count so typing never resizes the dialog.
			if ( FitToText && proposedSize.Width > Padding.Horizontal ) {
				var space = new Size( proposedSize.Width - Padding.Horizontal, 0 );
				height = Math.Max( height, editor.GetPreferredSize( space ).Height + Padding.Vertical );
			}

			// A long path must scroll within the field, never widen the form.
			return new Size( 1, height );
		}

		protected override void OnMouseDown( MouseEventArgs e ) {

			base.OnMouseDown( e );

			if ( e.Button == MouseButtons.Left )
				editor.Focus();
		}

		protected override void OnEnter( EventArgs e ) {
			base.OnEnter( e );
			Invalidate();
		}

		protected override void OnLeave( EventArgs e ) {
			base.OnLeave( e );
			Invalidate();
		}

		internal static void DrawOutline( Graphics graphics, Control field, bool dark ) {

			bool focused = field.ContainsFocus;
			Color edge   = dark ? AppTheme.Border : SystemColors.WindowFrame;
			int width    = 1;

			if ( focused ) {
				var form = field.FindForm() as MonitorAwareForm;
				int dpi  = form != null && form.MonitorDpi > 0 ? form.MonitorDpi : field.DeviceDpi;
				width    = Math.Max( 2, (int)Math.Round( 2 * dpi / 96.0 ) );
				edge     = dark ? AppTheme.Accent : SystemColors.Highlight;
			}
			ControlPaint.DrawBorder( graphics, field.ClientRectangle,
				edge, width, ButtonBorderStyle.Solid, edge, width, ButtonBorderStyle.Solid,
				edge, width, ButtonBorderStyle.Solid, edge, width, ButtonBorderStyle.Solid );
		}

		protected override void OnPaint( PaintEventArgs e ) {
			base.OnPaint( e );
			DrawOutline( e.Graphics, this, Dark );
		}
	}

	// The Framework derives disabled checkbox text from BackColor. Keep the
	// native checkbox states and interaction, using a legible dark caption.
	public class ThemeCheckBox : CheckBox {
		internal bool Dark { get; set; }

		protected override void OnPaint( PaintEventArgs e ) {

			if ( !Dark || Enabled || SystemInformation.HighContrast || Appearance != Appearance.Normal ) {
				base.OnPaint( e );
				return;
			}

			using ( var face = new SolidBrush( BackColor ) ) e.Graphics.FillRectangle( face, e.ClipRectangle );
			CheckBoxState state = CheckBoxState.UncheckedDisabled;

			if ( CheckState == CheckState.Indeterminate ) state = CheckBoxState.MixedDisabled;
			else if ( Checked ) state = CheckBoxState.CheckedDisabled;

			Size glyph       = CheckBoxRenderer.GetGlyphSize( e.Graphics, state );
			Rectangle bounds = Rectangle.FromLTRB(
				Padding.Left, Padding.Top, Width - Padding.Right, Height - Padding.Bottom
			);
			bool rtl = RightToLeft == RightToLeft.Yes;
			int x    = rtl ? bounds.Right - glyph.Width : bounds.Left;
			int y    = bounds.Top + Math.Max( 0, ( bounds.Height - glyph.Height - 1 ) / 2 );
			CheckBoxRenderer.DrawCheckBox( e.Graphics, new Point( x, y ), state );

			int inset = glyph.Width + (int)Math.Round( 3 * e.Graphics.DpiX / 96 );
			bounds.Width -= inset;

			if ( bounds.Width <= 0 ) return;
			if ( !rtl ) bounds.X += inset;

			DrawCaption( e.Graphics, bounds, AppTheme.DisabledText );
		}

		protected void DrawCaption( Graphics graphics, Rectangle bounds, Color color ) {

			var flags = TextFormatFlags.WordBreak | TextFormatFlags.PreserveGraphicsClipping;

			if ( RightToLeft == RightToLeft.Yes ) flags |= TextFormatFlags.RightToLeft | TextFormatFlags.Right;
			if ( !UseMnemonic ) flags |= TextFormatFlags.NoPrefix;
			else if ( !ShowKeyboardCues ) flags |= TextFormatFlags.HidePrefix;

			if ( Focused && ShowFocusCues )
				ControlPaint.DrawFocusRectangle( graphics, bounds, color, BackColor );

			Size text = TextRenderer.MeasureText( graphics, Text, Font, new Size( bounds.Width, int.MaxValue ), flags );
			bounds.Y += Math.Max( 0, ( bounds.Height - text.Height ) / 2 - 1 );
			TextRenderer.DrawText( graphics, Text, Font, bounds, color, flags );
		}
	}

	// Retain the native checkbox's keyboard, click and accessibility behavior.
	// The label and switch share one hit target and a stable preferred width.
	public sealed class ThemeToggle : ThemeCheckBox {
		private const TextFormatFlags Caption = TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix;

		public ThemeToggle() {

			AutoSize    = true;
			UseMnemonic = false;
			MouseEnter += delegate { Invalidate(); };
			MouseLeave += delegate { Invalidate(); };
		}

		private int TrackHeight {
			get {
				var form = FindForm() as MonitorAwareForm;
				int dpi  = form != null && form.MonitorDpi > 0 ? form.MonitorDpi : DeviceDpi;

				return (int)Math.Round( 20 * dpi / 96.0 );
			}
		}

		public override Size GetPreferredSize( Size proposedSize ) {

			int side  = TrackHeight;
			Size text = TextRenderer.MeasureText( Text, Font, Size.Empty, Caption );

			return new Size(
				Padding.Horizontal + text.Width + 2 * side + side / 2 + 4,
				Padding.Vertical + Math.Max( text.Height, side ) + 2 * ( side / 5 )
			);
		}

		protected override void OnPaint( PaintEventArgs e ) {

			int side       = TrackHeight;
			bool rtl       = RightToLeft == RightToLeft.Yes;
			bool contrast  = SystemInformation.HighContrast;
			bool hot       = Enabled && ClientRectangle.Contains( PointToClient( MousePosition ) );
			Color disabled = Dark && !contrast ? AppTheme.DisabledText : SystemColors.GrayText;
			Color ink      = Enabled ? ForeColor : disabled;
			Color outline  = Enabled && !hot && !contrast ? ( Dark ? AppTheme.DisabledText : SystemColors.ControlDarkDark ) : ink;
			Color accent   = contrast ? SystemColors.Highlight : Dark ? AppTheme.Accent : HeaderColors.Light.Accent;
			Color thumb    = contrast ? SystemColors.HighlightText : Dark ? AppTheme.Surface : Color.White;
			var bounds     = Rectangle.FromLTRB( Padding.Left + 2, Padding.Top, Width - Padding.Right - 2, Height - Padding.Bottom );
			int x          = rtl ? bounds.Left : bounds.Right - 2 * side;
			int y          = bounds.Top + ( bounds.Height - side ) / 2;
			e.Graphics.Clear( BackColor );

			var flags = Caption | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis;
			bounds.Width -= 2 * side + side / 2;

			if ( rtl ) {
				bounds.X = x + 2 * side + side / 2;
				flags |= TextFormatFlags.RightToLeft | TextFormatFlags.Right;
			}

			if ( bounds.Width > 0 )
				TextRenderer.DrawText( e.Graphics, Text, Font, bounds, ink, flags );

			// Scale the complete 40 × 20 track together, including the outline.
			GraphicsState state = e.Graphics.Save();

			try {
				e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
				e.Graphics.TranslateTransform( x, y );
				e.Graphics.ScaleTransform( side / 20f, side / 20f );

				using ( var track = new GraphicsPath() ) {
					track.AddArc( 0.5f, 0.5f, 19, 19, 90, 180 );
					track.AddArc( 20.5f, 0.5f, 19, 19, 270, 180 );
					track.CloseFigure();

					if ( Checked ) {
						using ( var fill = new SolidBrush( Enabled ? accent : disabled ) )
							e.Graphics.FillPath( fill, track );
					} else {
						using ( var pen = new Pen( outline ) )
							e.Graphics.DrawPath( pen, track );
					}
				}
				int radius = hot ? 7 : 6;
				int center = Checked != rtl ? 30 : 10;

				using ( var brush = new SolidBrush( !Checked ? outline : Enabled ? thumb : BackColor ) )
					e.Graphics.FillEllipse( brush, center - radius, 10 - radius, 2 * radius, 2 * radius );
			} finally {
				e.Graphics.Restore( state );
			}

			if ( Focused && ShowFocusCues )
				ControlPaint.DrawFocusRectangle( e.Graphics, ClientRectangle, ink, BackColor );
		}
	}

	// Framework CheckBoxRenderer measures the glyph at the host's startup DPI.
	// Keep the WinForms checkbox for input and accessibility, but ask Windows
	// for the button theme at the destination monitor's DPI.
	public sealed class ResourceCheckBox : ThemeCheckBox {
		private const int GlyphSize   = 13;
		public const int CaptionInset = GlyphSize + 3;

		[StructLayout( LayoutKind.Sequential )]
		private struct NativeRect {
			public int Left, Top, Right, Bottom;
		}

		[DllImport( "uxtheme.dll", CharSet = CharSet.Unicode, ExactSpelling = true )]
		private static extern IntPtr OpenThemeDataForDpi( IntPtr window, string name, int dpi );

		[DllImport( "uxtheme.dll" )]
		private static extern int GetThemePartSize(
			IntPtr theme, IntPtr dc, int part, CheckBoxState state, IntPtr bounds, int sizing, out Size size
		);

		[DllImport( "uxtheme.dll" )]
		private static extern int DrawThemeBackground(
			IntPtr theme, IntPtr dc, int part, CheckBoxState state, ref NativeRect bounds, IntPtr clip
		);

		[DllImport( "uxtheme.dll" )]
		private static extern int CloseThemeData( IntPtr theme );

		private int LayoutDpi {
			get {
				var form = FindForm() as MonitorAwareForm;

				return form != null && form.MonitorDpi > 0 ? form.MonitorDpi : DeviceDpi;
			}
		}

		private static int Pixels( int value, int dpi ) {
			return (int)Math.Round( value * dpi / 96.0 );
		}

		public override Size GetPreferredSize( Size proposedSize ) {

			int dpi       = LayoutDpi;
			int inset     = Pixels( CaptionInset, dpi );
			int available = proposedSize.Width > inset ? proposedSize.Width - inset : int.MaxValue;
			Size text     = TextRenderer.MeasureText(
				Text, Font, new Size( available, int.MaxValue ), TextFormatFlags.WordBreak
			);

			return new Size( inset + text.Width + 2, Math.Max( Pixels( GlyphSize, dpi ), text.Height ) + 4 );
		}

		private CheckBoxState GlyphState() {

			if ( !Enabled )
				return Checked ? CheckBoxState.CheckedDisabled : CheckBoxState.UncheckedDisabled;

			if ( !ClientRectangle.Contains( PointToClient( MousePosition ) ) )
				return Checked ? CheckBoxState.CheckedNormal : CheckBoxState.UncheckedNormal;

			if ( Capture )
				return Checked ? CheckBoxState.CheckedPressed : CheckBoxState.UncheckedPressed;

			return Checked ? CheckBoxState.CheckedHot : CheckBoxState.UncheckedHot;
		}

		private bool DrawGlyph( Graphics graphics, int dpi, Rectangle glyph ) {

			const int BP_CHECKBOX = 3, TS_TRUE = 1;
			IntPtr theme = OpenThemeDataForDpi( Handle, "BUTTON", dpi );

			if ( theme == IntPtr.Zero ) return false;

			try {
				// Windows can return the nearest loaded image while the display
				// configuration is changing. Use a sized system glyph in that case.
				CheckBoxState state = GlyphState();
				Size size;

				if ( GetThemePartSize( theme, IntPtr.Zero, BP_CHECKBOX, state, IntPtr.Zero, TS_TRUE, out size ) != 0
					|| size != glyph.Size )
					return false;

				var rect = new NativeRect {
					Left = glyph.Left, Top = glyph.Top, Right = glyph.Right, Bottom = glyph.Bottom
				};
				IntPtr dc = graphics.GetHdc();

				try {
					return DrawThemeBackground( theme, dc, BP_CHECKBOX, state, ref rect, IntPtr.Zero ) == 0;
				} finally {
					graphics.ReleaseHdc( dc );
				}
			} finally {
				CloseThemeData( theme );
			}
		}

		protected override void OnPaint( PaintEventArgs e ) {

			int dpi    = LayoutDpi;
			int side   = Pixels( GlyphSize, dpi );
			int inset  = Pixels( CaptionInset, dpi );
			bool rtl   = RightToLeft == RightToLeft.Yes;
			var glyph  = new Rectangle( rtl ? Width - side : 0, ( Height - side ) / 2, side, side );
			var bounds = new Rectangle( rtl ? 0 : inset, 0, Width - inset, Height );
			e.Graphics.Clear( BackColor );

			if ( !Application.RenderWithVisualStyles || !DrawGlyph( e.Graphics, dpi, glyph ) ) {
				ButtonState state = Checked ? ButtonState.Checked : ButtonState.Normal;

				if ( !Enabled ) state |= ButtonState.Inactive;
				ControlPaint.DrawCheckBox( e.Graphics, glyph, state );
			}

			if ( bounds.Width <= 0 ) return;
			Color disabled = Dark && !SystemInformation.HighContrast ? AppTheme.DisabledText : SystemColors.GrayText;
			DrawCaption( e.Graphics, bounds, Enabled ? ForeColor : disabled );
		}
	}

	// The native drop-down still handles keyboard, mouse, and accessibility.
	// WinForms' flat ComboBox always paints a light arrow on .NET Framework.
	// A bold label has an explicit font, so WinForms stops inheriting the
	// parent's font when a window moves to another display.
	public sealed class SectionHeading : Label {
		private Control source;
		private Font heading;

		public SectionHeading() {

			AutoSize    = true;
			Anchor      = AnchorStyles.Left;
			UseMnemonic = false;
		}

		protected override void OnParentChanged( EventArgs e ) {

			if ( source != null )
				source.FontChanged -= UpdateHeading;
			base.OnParentChanged( e );
			source = Parent;

			if ( source != null ) {
				source.FontChanged += UpdateHeading;
				UpdateHeading( source, EventArgs.Empty );
			}
		}

		private void UpdateHeading( object sender, EventArgs e ) {

			Font body = source.Font;
			Font next = new Font( body.FontFamily, body.SizeInPoints * 1.1f, FontStyle.Bold );

			if ( next.Equals( Font ) ) {
				next.Dispose();

				return;
			}
			Font previous = heading;
			Font = heading = next;

			if ( previous != null )
				previous.Dispose();
		}

		protected override void Dispose( bool disposing ) {

			if ( disposing && source != null )
				source.FontChanged -= UpdateHeading;
			base.Dispose( disposing );

			if ( disposing && heading != null ) {
				heading.Dispose();
				heading = null;
			}
		}
	}

	public sealed class ThemeChoiceBox : ComboBox {
		internal bool DarkMode {
			get { return FlatStyle == FlatStyle.Flat; }
			set { FlatStyle = value ? FlatStyle.Flat : FlatStyle.Standard; }
		}

		protected override void OnGotFocus( EventArgs e ) {

			base.OnGotFocus( e );
			if ( DropDownStyle == ComboBoxStyle.DropDown ) Invalidate();
		}

		protected override void OnLostFocus( EventArgs e ) {

			base.OnLostFocus( e );
			if ( DropDownStyle == ComboBoxStyle.DropDown ) Invalidate();
		}

		protected override void WndProc( ref Message message ) {

			base.WndProc( ref message );
			const int wmPaint = 0x000F, wmPrint = 0x0317, wmPrintClient = 0x0318;
			bool editable = DropDownStyle == ComboBoxStyle.DropDown;

			if ( ( !DarkMode && !editable ) || Width < 4 || Height < 4 ) return;

			bool print = message.Msg == wmPrint || message.Msg == wmPrintClient;

			if ( message.Msg != wmPaint && !print ) return;
			if ( print && message.WParam == IntPtr.Zero ) return;

			using ( Graphics graphics = print ? Graphics.FromHdc( message.WParam ) : Graphics.FromHwnd( Handle ) ) {
				if ( DarkMode ) {
					if ( !Enabled && DropDownStyle == ComboBoxStyle.DropDownList )
						AppTheme.FillDisabledChoiceFrame( graphics, this );

					Color ink = Enabled ? ForeColor : AppTheme.DisabledText;
					DrawDarkFrame( graphics, ClientRectangle, ArrowBounds( ClientRectangle ), BackColor, ink, Enabled && Focused );
				}

				if ( editable )
					TextEditorFrame.DrawOutline( graphics, this, DarkMode );
			}
		}

		internal static Rectangle ArrowBounds( Rectangle bounds ) {

			int width = Math.Min(
				bounds.Width - 2,
				SystemInformation.VerticalScrollBarWidth
			);

			return new Rectangle(
				bounds.Right - width - 1,
				bounds.Top + 1,
				width,
				bounds.Height - 2
			);
		}

		internal static void DrawDarkFrame(
			Graphics graphics,
			Rectangle bounds,
			Rectangle arrow,
			Color background,
			Color foreground,
			bool focused
		) {

			using ( var fill = new SolidBrush( background ) ) graphics.FillRectangle( fill, arrow );

			using ( var border = new Pen( focused ? AppTheme.Accent : AppTheme.Border ) )
				graphics.DrawRectangle(
					border,
					bounds.X,
					bounds.Y,
					bounds.Width - 1,
					bounds.Height - 1
				);
			int x    = arrow.Left + arrow.Width / 2, y = arrow.Top + arrow.Height / 2;
			int half = Math.Max( 2, arrow.Width / 5 );

			using ( var pen = new Pen( foreground, Math.Max( 1f, graphics.DpiX / 96f ) ) )
				graphics.DrawLines(
					pen,
					new[] {
						new Point( x - half, y - half / 2 ),
						new Point( x, y + half / 2 ),
						new Point( x + half, y - half / 2 )
					}
				);
		}
	}

	public class ThemeButton : Button {
		internal bool Dark { get; set; }

		public static int IconTextGap( int dpi ) {
			return (int)Math.Round( 9 * dpi / 96.0 );
		}

		protected override void OnPaint( PaintEventArgs e ) {

			if ( !Dark || Enabled ) {
				base.OnPaint( e );

				return;
			}
			// Framework's disabled flat button uses light-theme shadow text.
			Rectangle rect = ClientRectangle;

			if ( rect.Width < 1 || rect.Height < 1 ) return;

			e.Graphics.Clear( AppTheme.Raised );

			using ( Pen line = new Pen( AppTheme.Border ) ) {
				e.Graphics.DrawRectangle( line, 0, 0, rect.Width - 1, rect.Height - 1 );
			}
			TextFormatFlags flags = TextFormatFlags.HorizontalCenter
				| TextFormatFlags.VerticalCenter
				| TextFormatFlags.SingleLine
				| TextFormatFlags.EndEllipsis;

			if ( TextAlign == ContentAlignment.MiddleLeft ) {
				rect = Rectangle.FromLTRB(
					rect.Left + Padding.Left,
					rect.Top,
					Math.Max( rect.Left + Padding.Left, rect.Right - Padding.Right ),
					rect.Bottom
				);
				flags &= ~TextFormatFlags.HorizontalCenter;
			}

			if ( !UseMnemonic ) {
				flags |= TextFormatFlags.NoPrefix;
			} else if ( !ShowKeyboardCues ) {
				flags |= TextFormatFlags.HidePrefix;
			}
			TextRenderer.DrawText(
				e.Graphics,
				Text,
				Font,
				rect,
				AppTheme.DisabledText,
				flags
			);
		}
	}

	// The whole heading is a keyboard-accessible button. Its adjacent
	// toggle changes only the preference, never the expanded state.
	public sealed class InstructionHeading : ThemeButton {
		public bool Expanded { get; set; }

		protected override void OnPaint( PaintEventArgs e ) {

			base.OnPaint( e );
			float half = Math.Max( 3f, Font.Height * 0.3f );
			float x    = ClientSize.Width - Padding.Right / 2f - 1;
			float y    = ClientSize.Height / 2f;
			float rise = Expanded ? -half / 2 : half / 2;
			GraphicsState state = e.Graphics.Save();

			try {
				e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;

				using ( var pen = new Pen( ForeColor, Math.Max( 1.5f, half / 3 ) ) ) {
					e.Graphics.DrawLines( pen, new[] {
						new PointF( x - half, y - rise ), new PointF( x, y + rise ), new PointF( x + half, y - rise )
					} );
				}
			} finally {
				e.Graphics.Restore( state );
			}
		}
	}

	// Available apps use the same native image-before-text layout as About.
	// A pending launch keeps keyboard focus but can't be activated twice.
	public sealed class HomeAppButton : ThemeButton {
		private string iconSource;
		private string packageLogo;
		private string fallbackInitials;
		private bool isEditor;
		private int cachedSize;
		private bool cachedLightSurface;
		private Bitmap installedIcon;
		private Image disabledIcon;
		private Color imageSurface, imageInk;
		private Timer animation;
		private bool isLaunching;
		private bool preparingIcon;

		internal Rectangle InlineTitle { get; set; }

		internal int LeadingSpace {
			get {
				int size = IconSize( LayoutDpi );

				return size + 2 * IconTextGap( LayoutDpi );
			}
		}

		internal int IndicatorSpace {
			get {
				int dpi = LayoutDpi;

				return IndicatorSize( dpi ) + IconTextGap( dpi );
			}
		}

		internal int MinimumTileHeight {
			get { return IconSize( LayoutDpi ) + Pixels( 14, LayoutDpi ); }
		}

		internal Color TileSurface {
			get { return Dark ? AppTheme.Raised : SystemColors.Control; }
		}

		public HomeAppButton() {

			TextAlign    = ContentAlignment.MiddleLeft;
			ImageAlign   = ContentAlignment.MiddleLeft;
			TextImageRelation = TextImageRelation.ImageBeforeText;
			AutoEllipsis = true;
			UseMnemonic  = false;
		}

		public bool IsLaunching {
			get { return isLaunching; }
			set {
				if ( isLaunching == value ) return;

				isLaunching = value;
				UpdateIconLayout();
				UpdateAnimation();
				Invalidate();

				if ( IsHandleCreated )
					AccessibilityNotifyClients( AccessibleEvents.StateChange, -1 );
			}
		}

		private bool CanLaunch {
			get { return Enabled && !IsLaunching; }
		}

		protected override void OnClick( EventArgs e ) {
			if ( CanLaunch )
				base.OnClick( e );
		}

		private sealed class LaunchAccessibility : ButtonBaseAccessibleObject {
			private readonly HomeAppButton button;

			internal LaunchAccessibility( HomeAppButton owner ) : base( owner ) {
				button = owner;
			}

			public override AccessibleStates State {
				get {
					return button.IsLaunching
						? base.State | AccessibleStates.Busy | AccessibleStates.Unavailable
						: base.State;
				}
			}
		}

		protected override AccessibleObject CreateAccessibilityInstance() {
			return new LaunchAccessibility( this );
		}

		[DllImport( "user32.dll", EntryPoint = "SystemParametersInfoW", ExactSpelling = true )]
		private static extern bool ReadAnimationPreference(
			uint action,
			uint parameter,
			out int enabled,
			uint flags
		);

		private void UpdateAnimation() {

			const uint SPI_GETCLIENTAREAANIMATION = 0x1042;
			int enabled;
			bool animate = isLaunching
				&& IsHandleCreated
				&& Visible
				&& !Disposing
				&& !IsDisposed && ReadAnimationPreference(
				SPI_GETCLIENTAREAANIMATION,
				0,
				out enabled,
				0
			) && enabled != 0;

			if ( animate && animation == null ) {
				animation = new Timer { Interval = 30 };
				animation.Tick += delegate {
					Invalidate( IndicatorBounds );
				};
			}

			if ( animation != null )
				animation.Enabled = animate;
		}

		protected override void OnHandleCreated( EventArgs e ) {

			base.OnHandleCreated( e );
			UpdateIconLayout();
			UpdateAnimation();
		}

		protected override void OnEnabledChanged( EventArgs e ) {
			base.OnEnabledChanged( e );
			UpdateIconLayout();
		}

		protected override void OnFontChanged( EventArgs e ) {
			base.OnFontChanged( e );
			UpdateIconLayout();
		}

		protected override void OnDpiChangedAfterParent( EventArgs e ) {
			base.OnDpiChangedAfterParent( e );
			UpdateIconLayout();
		}

		protected override void OnSizeChanged( EventArgs e ) {
			base.OnSizeChanged( e );
			UpdateIconLayout();
		}

		protected override void OnHandleDestroyed( EventArgs e ) {

			if ( animation != null )
				animation.Stop();
			base.OnHandleDestroyed( e );
		}

		protected override void OnVisibleChanged( EventArgs e ) {

			base.OnVisibleChanged( e );
			UpdateAnimation();
		}

		public bool HasInstalledIcon {
			get { return installedIcon != null; }
		}

		public void Configure( string kind, string source ) {
			Configure( kind, source, null );
		}

		public void Configure( string kind, string source, string logo ) {
			Configure( kind, source, logo, null );
		}

		public void Configure( string kind, string source, string logo, string initials ) {

			isEditor         = String.Equals( kind, "IDE", StringComparison.OrdinalIgnoreCase );
			iconSource       = source;
			packageLogo      = logo;
			fallbackInitials = initials;
			cachedSize       = 0;
			UpdateIconLayout();
			Invalidate();
		}

		private int LayoutDpi {
			get {
				MonitorAwareForm form = FindForm() as MonitorAwareForm;

				return form != null && form.MonitorDpi > 0? form.MonitorDpi : IsHandleCreated ? DeviceDpi : 96;
			}
		}

		private static int Pixels( int value, int dpi ) {
			return (int)Math.Round( value * dpi / 96.0 );
		}

		private int IconSize( int dpi ) {
			return Math.Max( Pixels( 22, dpi ), Font.Height );
		}

		private int IndicatorSize( int dpi ) {
			return Math.Max( Pixels( 14, dpi ), Font.Height );
		}

		// Reserve the ring's end inset even while idle. Inline actions can
		// shorten the title row, but keep their own tighter edge spacing.
		private Rectangle TitleBounds {
			get {
				Rectangle area = InlineTitle.IsEmpty ? Rectangle.FromLTRB(
					LeadingSpace, 0, ClientSize.Width, ClientSize.Height
				) : InlineTitle;
				int side = Math.Min( IndicatorSize( LayoutDpi ), area.Height );
				int top  = area.Top + ( area.Height - side ) / 2;
				area.Width = Math.Max( 0, Math.Min( area.Right, ClientSize.Width - top ) - area.Left );

				return area;
			}
		}

		private Rectangle IndicatorBounds {
			get {
				Rectangle area = TitleBounds;
				int side = Math.Min( IndicatorSize( LayoutDpi ), Math.Min( area.Width, area.Height ) );

				if ( side < 4 )
					return Rectangle.Empty;

				return new Rectangle(
					area.Right - side,
					area.Top + ( area.Height - side ) / 2,
					side,
					side
				);
			}
		}

		public override Size GetPreferredSize( Size proposedSize ) {

			Size preferred = base.GetPreferredSize( proposedSize );
			preferred.Height = Math.Max( preferred.Height, MinimumTileHeight );

			return preferred;
		}

		// Padding and Image both ask WinForms to lay out the parent. Prepare
		// them when their inputs change, never while rendering a frame.
		internal void UpdateIconLayout() {

			if ( preparingIcon || Disposing || IsDisposed ) return;
			preparingIcon = true;

			try {
				PrepareIcon();
			} finally {
				preparingIcon = false;
			}
		}

		private void PrepareIcon() {

			int dpi  = LayoutDpi;
			int size = IconSize( dpi );
			int gap  = IconTextGap( dpi );
			// Reserve the trailing slot in both states so a launch never reflows the title.
			int right = Math.Max( gap, ClientSize.Width - TitleBounds.Right );
			// Preserve the native button's focus, hover and pressed states. Offset its
			// text center to the title row without squeezing the font against the border.
			int bottom      = InlineTitle.IsEmpty ? 0 : Math.Max(
				0,
				ClientSize.Height - 2 * InlineTitle.Top - InlineTitle.Height
			);
			// The WinForms standard and flat button adapters inset native image
			// groups by four and six device pixels respectively. The disabled
			// tile draws directly into its client rectangle.
			int nativeInset = FlatStyle == FlatStyle.Flat ? 6 : 4;
			Padding content = new Padding(
				Enabled ? Math.Max( 0, gap - nativeInset ) : LeadingSpace,
				0,
				right + IndicatorSpace,
				bottom
			);

			if ( Padding != content )
				Padding = content;

			bool lightSurface = !String.IsNullOrEmpty( packageLogo ) && TileSurface.GetBrightness() > 0.5f;

			if ( cachedSize != size || cachedLightSurface != lightSurface ) {
				ReleaseImages();
				cachedSize         = size;
				cachedLightSurface = lightSurface;
				installedIcon      = LoadPackageLogo( packageLogo, size, lightSurface ) ?? LoadInstalledIcon( iconSource, size );
			}

			if ( !CanLaunch ) {
				if ( installedIcon != null && disabledIcon == null )
					disabledIcon = ToolStripRenderer.CreateDisabledImage( installedIcon );
				return;
			}

			if ( Image != null && Image.Width == size + gap && imageSurface == BackColor && imageInk == ForeColor )
				return;
			var display = new Bitmap( size + gap, size );

			using ( Graphics graphics = Graphics.FromImage( display ) ) {
				DrawIcon( graphics, new Rectangle( 0, 0, size, size ) );
			}
			var previous = Image;
			Image        = display;
			imageSurface = BackColor;
			imageInk     = ForeColor;

			if ( previous != null )
				previous.Dispose();
		}

		private static Bitmap LoadPackageLogo( string logo, int size, bool lightSurface ) {

			if ( String.IsNullOrEmpty( logo ) ) return null;

			// Windows names the unplated variant for the background it sits on.
			// Prefer a downscaled frame and use the largest available if all are smaller.
			try {
				string prefix = Path.GetFileNameWithoutExtension( logo ) + ".targetsize-";
				string suffix = lightSurface ? "_altform-lightunplated.png" : "_altform-unplated.png";
				string best   = null;
				int bestSize  = 0;

				foreach ( string file in Directory.EnumerateFiles( Path.GetDirectoryName( logo ), prefix + "*" + suffix ) ) {
					string name = Path.GetFileName( file );
					int frame;

					if ( !Int32.TryParse( name.Substring( prefix.Length, name.Length - prefix.Length - suffix.Length ), out frame ) )
						continue;

					if ( bestSize < size ? frame > bestSize : frame >= size && frame < bestSize ) {
						best     = file;
						bestSize = frame;
					}
				}

				if ( best == null ) return null;

				// Detach the bitmap so a package update can replace its assets.
				using ( var image = Image.FromFile( best ) ) {
					return new Bitmap( image );
				}
			} catch ( IOException ) {
				return null;
			} catch ( UnauthorizedAccessException ) {
				return null;
			} catch ( ArgumentException ) {
				return null;
			} catch ( OutOfMemoryException ) {
				// GDI+ also reports malformed images this way.
				return null;
			}
		}

		[DllImport( "shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true )]
		private static extern int SHDefExtractIconW(
			string path,
			int index,
			uint flags,
			out IntPtr largeIcon,
			IntPtr smallIcon,
			uint sizes
		);

		[DllImport( "user32.dll" )]
		private static extern bool DestroyIcon( IntPtr icon );

		[StructLayout( LayoutKind.Sequential, CharSet = CharSet.Unicode )]
		private struct ShellFileInfo {
			public IntPtr Icon;
			public int Index;
			public uint Attributes;
			[MarshalAs( UnmanagedType.ByValTStr, SizeConst = 260 )]
			public string DisplayName;
			[MarshalAs( UnmanagedType.ByValTStr, SizeConst = 80 )]
			public string TypeName;
		}

		[DllImport( "shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true )]
		private static extern int SHParseDisplayName(
			string name, IntPtr context, out IntPtr item, uint mask, IntPtr attributes
		);

		[DllImport( "shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true )]
		private static extern IntPtr SHGetFileInfoW(
			IntPtr item, uint attributes, out ShellFileInfo info, uint size, uint flags
		);

		private static IntPtr GetPackagedAppIcon( string source ) {

			// Packaged apps publish a Start menu icon under their stable app ID.
			const uint SHGFI_PIDL = 0x8, SHGFI_ICON = 0x100;
			IntPtr item;

			if ( SHParseDisplayName( source, IntPtr.Zero, out item, 0, IntPtr.Zero ) != 0 )
				return IntPtr.Zero;

			try {
				ShellFileInfo info;
				IntPtr result = SHGetFileInfoW(
					item, 0, out info, (uint)Marshal.SizeOf( typeof( ShellFileInfo ) ), SHGFI_PIDL | SHGFI_ICON
				);

				return result != IntPtr.Zero ? info.Icon : IntPtr.Zero;
			} finally {
				Marshal.FreeCoTaskMem( item );
			}
		}

		private static Bitmap LoadInstalledIcon( string source, int size ) {

			if ( String.IsNullOrEmpty( source ) )
				return null;

			IntPtr handle = IntPtr.Zero;

			try {
				if ( source.StartsWith( "shell:AppsFolder\\", StringComparison.OrdinalIgnoreCase ) ) {
					handle = GetPackagedAppIcon( source );
				} else if ( File.Exists( source ) ) {
					SHDefExtractIconW( source, 0, 0, out handle, IntPtr.Zero, (uint)size );
				}

				if ( handle == IntPtr.Zero )
					return null;

				using ( Icon icon = Icon.FromHandle( handle ) ) {
					return icon.ToBitmap();
				}
			} catch ( ArgumentException ) {
				return null;
			} catch ( ExternalException ) {
				return null;
			} finally {
				if ( handle != IntPtr.Zero )
					DestroyIcon( handle );
			}
		}

		private void ReleaseImages() {

			var display = Image;
			Image = null;

			if ( display != null )
				display.Dispose();

			if ( installedIcon != null ) {
				installedIcon.Dispose();
				installedIcon = null;
			}

			if ( disabledIcon != null ) {
				disabledIcon.Dispose();
				disabledIcon = null;
			}
		}

		protected override void OnPaint( PaintEventArgs e ) {

			if ( CanLaunch ) {
				base.OnPaint( e );
			} else {
				// Only mute the launch surface. Setup and Info are siblings.
				e.Graphics.Clear( TileSurface );
				Color border = Dark ? AppTheme.Border : SystemInformation.HighContrast ? SystemColors.ControlText
																					   : SystemColors.ControlDark;
				ControlPaint.DrawBorder(
					e.Graphics,
					ClientRectangle,
					border,
					ButtonBorderStyle.Solid
				);
				Rectangle title = TitleBounds;
				// Match the native flat adapter's one-pixel text and image offsets.
				int offset = FlatStyle == FlatStyle.Flat ? 1 : 0;
				title.X -= offset;
				title.Width = Math.Max( 0, title.Width - IndicatorSpace );
				TextRenderer.DrawText(
					e.Graphics,
					Text,
					Font,
					title,
					DisabledInk,
					TextFormatFlags.Left
						| TextFormatFlags.VerticalCenter
						| TextFormatFlags.EndEllipsis
						| TextFormatFlags.SingleLine
						| TextFormatFlags.NoPrefix
				);
				DrawIcon( e.Graphics, new Rectangle(
					( LeadingSpace - cachedSize ) / 2,
					( ClientSize.Height - cachedSize ) / 2 + offset,
					cachedSize, cachedSize
				) );

				if ( Focused && ShowFocusCues )
					ControlPaint.DrawFocusRectangle(
						e.Graphics, Rectangle.Inflate( ClientRectangle, -3, -3 ), DisabledInk, TileSurface
					);
			}

			if ( isLaunching )
				DrawIndicator( e.Graphics );
		}

		private Color DisabledInk {
			get { return Dark && !SystemInformation.HighContrast ? AppTheme.DisabledText : SystemColors.GrayText; }
		}

		private void DrawIcon( Graphics graphics, Rectangle icon ) {

			if ( !HasInstalledIcon ) {
				DrawAppIcon( graphics, icon );
			} else if ( CanLaunch ) {
				graphics.DrawImage( installedIcon, icon );
			} else if ( disabledIcon != null ) {
				graphics.DrawImage( disabledIcon, icon );
			}
		}

		private void DrawIndicator( Graphics graphics ) {

			Rectangle bounds = IndicatorBounds;

			if ( bounds.IsEmpty ) return;

			float stroke    = Math.Max( 1.5f, bounds.Width / 7f );
			RectangleF ring = RectangleF.Inflate( bounds, -stroke, -stroke );
			bool moving     = animation != null && animation.Enabled;
			float angle     = moving ? ( unchecked( (uint)Environment.TickCount ) % 1000 ) * 0.36f - 90f : -90f;
			Color ink       = SystemInformation.HighContrast ? SystemColors.ControlText : Dark ? AppTheme.Accent
																								   : SystemColors.HotTrack;
			GraphicsState saved = graphics.Save();

			try {
				graphics.SmoothingMode = SmoothingMode.AntiAlias;

				using ( Pen pen = new Pen( ink, stroke ) ) {
					pen.StartCap = pen.EndCap = LineCap.Round;
					graphics.DrawArc( pen, ring, angle, 245f );
				}
			} finally {
				graphics.Restore( saved );
			}
		}

		private void DrawAppIcon( Graphics graphics, Rectangle icon ) {

			GraphicsState saved = graphics.Save();

			try {
				graphics.TranslateTransform( icon.Left, icon.Top );
				graphics.ScaleTransform( icon.Width / 24f, icon.Height / 24f );
				graphics.SmoothingMode = SmoothingMode.AntiAlias;
				Color ink = CanLaunch ? ForeColor : DisabledInk;

				if ( !String.IsNullOrEmpty( fallbackInitials ) ) {
					DrawInitials( graphics, ink );
					return;
				}

				using ( Pen pen = new Pen( ink, 1.6f ) ) {
					pen.LineJoin = LineJoin.Round;
					graphics.DrawRectangle( pen, 2, 4, 20, 16 );

					if ( isEditor ) {
						graphics.DrawLine( pen, 2, 8, 22, 8 );
						graphics.DrawLine( pen, 8, 8, 8, 20 );
					} else {
						graphics.DrawLines(
							pen,
							new Point[] { new Point( 6, 8 ), new Point( 10, 12 ), new Point( 6, 16 ) }
						);
						graphics.DrawLine( pen, 12, 16, 18, 16 );
					}
				}
			} finally {
				graphics.Restore( saved );
			}
		}

		private void DrawInitials( Graphics graphics, Color ink ) {

			// Use the tile's own foreground and cut the letters out of it.
			// The same geometry works on light, dark and high-contrast surfaces.
			using ( var letters = new GraphicsPath() )
			using ( var badge = new GraphicsPath( FillMode.Alternate ) )
			using ( var brush = new SolidBrush( ink ) )
			using ( var format = StringFormat.GenericTypographic )
			using ( var family = FontFamily.GenericSansSerif )
			using ( var center = new Matrix() ) {
				letters.AddString( fallbackInitials, family, (int)FontStyle.Bold, 11, Point.Empty, format );
				RectangleF bounds = letters.GetBounds();
				center.Translate( 12 - bounds.Width / 2 - bounds.Left, 12 - bounds.Height / 2 - bounds.Top );
				letters.Transform( center );

				badge.AddArc( 1, 1, 7, 7, 180, 90 );
				badge.AddArc( 16, 1, 7, 7, 270, 90 );
				badge.AddArc( 16, 16, 7, 7, 0, 90 );
				badge.AddArc( 1, 16, 7, 7, 90, 90 );
				badge.CloseFigure();
				badge.AddPath( letters, false );
				graphics.FillPath( brush, badge );
			}
		}

		protected override void Dispose( bool disposing ) {

			if ( disposing ) {
				if ( animation != null ) {
					animation.Dispose();
					animation = null;
				}
				ReleaseImages();
			}
			base.Dispose( disposing );
		}
	}

	// Keep the launch surface and its secondary buttons as sibling controls.
	// Disabling launch therefore never disables Info or hides the keyboard focus.
	public sealed class HomeActionTile : Panel {
		private readonly HomeAppButton launch;
		private readonly Button primary, info;
		private readonly string widestAction;
		public readonly Label Status;
		private bool hasActions;
		private ToolTip detailTip;
		private string detail = "";

		private sealed class StatusLabel : Label {
			private readonly HomeAppButton launch;

			internal StatusLabel( HomeAppButton owner ) {
				launch = owner;
			}

			protected override void OnPaintBackground( PaintEventArgs e ) {
				e.Graphics.Clear( launch.TileSurface );
			}
		}

		public HomeActionTile(
			HomeAppButton launchButton,
			Button primaryButton,
			Button infoButton,
			string widestActionText
		) {

			launch       = launchButton;
			primary      = primaryButton;
			info         = infoButton;
			widestAction = widestActionText;
			Status       = new StatusLabel( launch );
			Status.UseMnemonic  = false;
			Status.AutoEllipsis = true;
			Status.TextAlign    = ContentAlignment.MiddleLeft;
			launch.Dock     = DockStyle.None;
			launch.TabIndex = 0;
			Status.Visible = false;
			AutoSize     = true;
			AutoSizeMode = AutoSizeMode.GrowAndShrink;
			Controls.AddRange( new Control[] { Status, launch } );

			if ( primary != null ) {
				primary.AutoSize = info.AutoSize = false;
				primary.Padding  = info.Padding = Padding.Empty;
				primary.TabIndex = 1;
				info.TabIndex = 2;
				primary.Visible = info.Visible = false;
				Controls.AddRange( new Control[] { primary, info } );
			}
			launch.SendToBack();
		}

		public void SetContent( string status, bool actions ) {

			if ( Status.Text == status && hasActions == actions ) return;

			hasActions = actions;
			Status.Text    = status;
			Status.Visible = status.Length != 0;

			if ( primary != null )
				primary.Visible = info.Visible = actions;
			PerformLayout();
		}

		public void SetDetail( string text ) {

			if ( detail == text ) return;
			detail = text;

			if ( detailTip == null )
				detailTip = new ToolTip();
			detailTip.SetToolTip( this, detail );
			detailTip.SetToolTip( Status, detail );
			Status.AccessibleDescription = detail;
			TabStop = detail.Length != 0;
			SetStyle( ControlStyles.Selectable, TabStop );
		}

		protected override bool ProcessCmdKey( ref Message message, Keys keys ) {

			if ( keys != Keys.F1 || Status.Text.Length == 0 )
				return base.ProcessCmdKey( ref message, keys );

			if ( detailTip == null )
				detailTip = new ToolTip();
			detailTip.Show( detail.Length != 0 ? detail : Status.Text, this, Status.Left, Status.Bottom, 10000 );

			return true;
		}

		protected override void Dispose( bool disposing ) {

			if ( disposing && detailTip != null )
				detailTip.Dispose();
			base.Dispose( disposing );
		}

		private int Gap {
			get { return Math.Max( 3, Font.Height / 4 ); }
		}

		// The breakpoint uses the longest possible action. Changing Install to
		// Set up SSH may widen that button, but never changes the column count.
		internal int MinimumColumnWidth {
			get {
				int gap   = Gap;
				int width = launch.LeadingSpace
					+ TextRenderer.MeasureText( launch.Text, launch.Font ).Width
					+ launch.IndicatorSpace
					+ gap
					+ Margin.Horizontal;

				if ( primary != null )
					width += ActionSize( widestAction, primary.Font, gap ).Width
						+ ActionSize( info.Text, info.Font, gap ).Width
						+ 2 * gap;

				return width;
			}
		}

		public override Size GetPreferredSize( Size proposedSize ) {

			if ( launch == null )
				return base.GetPreferredSize( proposedSize );

			// Status fits below the title within the same hit target as any launcher.
			int height = Math.Max( launch.MinimumTileHeight, 2 * launch.Font.Height + 4 );

			return new Size( 1, height );
		}

		private static Size ActionSize( string text, Font font, int gap ) {

			Size label = TextRenderer.MeasureText(
				text,
				font,
				Size.Empty,
				TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding
			);

			return new Size(
				label.Width + 2 * gap + 4,
				Math.Max( font.Height, label.Height ) + 2 * gap + 2
			);
		}

		protected override void OnLayout( LayoutEventArgs e ) {

			base.OnLayout( e );

			if ( launch == null || Status == null ) return;

			int gap   = Gap, height = ClientSize.Height, width = ClientSize.Width;
			int left  = launch.LeadingSpace;
			int right = Math.Max( left, width - gap );

			if ( primary != null ) {
				Size first    = ActionSize( primary.Text, primary.Font, gap );
				Size second   = ActionSize( info.Text, info.Font, gap );
				int infoLeft  = Math.Max( left, right - second.Width );
				int firstLeft = Math.Max( left, infoLeft - gap - first.Width );
				info.SetBounds(
					infoLeft,
					( height - second.Height ) / 2,
					right - infoLeft,
					second.Height
				);
				primary.SetBounds(
					firstLeft,
					( height - first.Height ) / 2,
					Math.Max( 0, infoLeft - gap - firstLeft ),
					first.Height
				);

				if ( hasActions )
					right = Math.Max( left, firstLeft - gap );
			}
			int textWidth   = right - left;
			int line        = launch.Font.Height;
			int titleY      = Status.Text.Length == 0 ? ( height - line ) / 2 : ( height - 2 * line ) / 2;
			Rectangle title = new Rectangle( left, titleY, textWidth, line );

			bool titleChanged = launch.InlineTitle != title;

			if ( titleChanged ) {
				launch.InlineTitle = title;
				launch.Invalidate();
			}
			Status.SetBounds( left, ( height - 2 * line ) / 2 + line, textWidth, line );
			launch.SetBounds( 0, 0, width, height );

			if ( titleChanged )
				launch.UpdateIconLayout();
		}
	}

	public enum ToolbarSymbol { Refresh, Power, Help }

	// Keep the native button face, focus and input. Draw the symbols separately
	// so their typeface cannot change the measured height of the toolbar row.
	public sealed class ToolbarButton : ThemeButton {
		private readonly Button heightReference;
		private readonly ToolbarSymbol symbol;
		private readonly string label;
		private readonly ToolTip hint = new ToolTip { AutoPopDelay = 15000 };
		private bool cancelPending;

		public ToolbarButton( Button heightReference, ToolbarSymbol symbol, string label ) {
			this.heightReference = heightReference;
			this.symbol = symbol;
			this.label = label;
			AutoSize = true;
			AutoSizeMode = AutoSizeMode.GrowAndShrink;
			Anchor = AnchorStyles.Top | AnchorStyles.Right;
			AccessibleRole = symbol == ToolbarSymbol.Power ? AccessibleRole.ButtonMenu : AccessibleRole.PushButton;
			UpdateHelp();
		}

		public bool CancelPending {
			get { return cancelPending; }
			set {
				if ( value == cancelPending ) return;
				cancelPending = value;
				UpdateHelp();
				Invalidate();
			}
		}

		private void UpdateHelp() {
			AccessibleName = cancelPending ? "Cancel pending launch" : label;
			AccessibleDescription = symbol == ToolbarSymbol.Power ? "Power options for the agents distro only." : AccessibleName;
			hint.SetToolTip( this, AccessibleDescription );
		}

		protected override void OnHelpRequested( HelpEventArgs e ) {
			hint.Show( AccessibleDescription, this, 0, Height, hint.AutoPopDelay );
			e.Handled = true;
			base.OnHelpRequested( e );
		}

		public override Size GetPreferredSize( Size proposedSize ) {

			if ( heightReference == null )
				return base.GetPreferredSize( proposedSize );

			int height = heightReference.GetPreferredSize( Size.Empty ).Height;

			return new Size( symbol == ToolbarSymbol.Power ? height + (height + 1) / 2 : height, height );
		}

		protected override void OnPaint( PaintEventArgs e ) {
			base.OnPaint( e );
			float scale = Math.Min( Width, Height ) / 44f;

			if ( scale <= 0 ) return;

			// Coordinates are in a 24-unit icon box. The power icon and the
			// 11-unit chevron share the button face with an 8-unit gap.
			float width = symbol == ToolbarSymbol.Power ? 43 : 24;
			Graphics g = e.Graphics;
			GraphicsState state = g.Save();

			try {
				g.SmoothingMode = SmoothingMode.AntiAlias;
				g.TranslateTransform( (Width - width * scale) / 2f, (Height - 24 * scale) / 2f );
				g.ScaleTransform( scale, scale );
				Color ink = Enabled ? ForeColor : Dark ? AppTheme.DisabledText : SystemColors.GrayText;

				using ( var pen = new Pen( ink, 2 ) ) {
					pen.LineJoin = LineJoin.Round;
					pen.StartCap = pen.EndCap = LineCap.Round;

					if ( symbol == ToolbarSymbol.Power ) {
						g.DrawArc( pen, 2.5f, 3.5f, 19, 19, -54, 288 );
						g.DrawLine( pen, 12, 1.5f, 12, 12 );
						g.DrawLines( pen, new PointF[] { new PointF( 32, 9.5f ), new PointF( 37, 14.5f ), new PointF( 42, 9.5f ) } );
					} else if ( symbol == ToolbarSymbol.Help ) {
						g.DrawBezier( pen, 5.5f, 7, 6, 0, 18.5f, 0, 18.5f, 7 );
						g.DrawBezier( pen, 18.5f, 7, 18.5f, 12, 12, 11, 12, 16 );
						g.DrawLine( pen, 12, 21, 12, 21.5f );
					} else if ( cancelPending ) {
						g.DrawLine( pen, 5, 5, 19, 19 );
						g.DrawLine( pen, 19, 5, 5, 19 );
					} else {
						g.DrawArc( pen, 2.5f, 3, 18.5f, 18.5f, 30, 297 );
						g.DrawLines( pen, new PointF[] { new PointF( 13, 7.5f ), new PointF( 19.8f, 7.5f ), new PointF( 19.8f, 1 ) } );
					}
				}
			} finally {
				g.Restore( state );
			}
		}

		protected override void Dispose( bool disposing ) {
			if ( disposing ) hint.Dispose();
			base.Dispose( disposing );
		}
	}

	public sealed class CommandToolbar : TableLayoutPanel {
		private const int ColumnTotal = 4;

		// Keep the named commands together. At narrow widths the icons
		// and switch share a second line, leaving the full first line for labels.
		protected override void OnLayout( LayoutEventArgs e ) {

			if ( Controls.Count == ColumnTotal ) {
				int row = ClientSize.Width < GetPreferredSize( Size.Empty ).Width ? 1 : 0;

				if ( GetRow( Controls[1] ) != row ) {
					SuspendLayout();

					try {
						SetColumnSpan( Controls[0], row == 1 ? ColumnTotal : 1 );

						for ( int i = 1; i < ColumnTotal; ++i )
							SetRow( Controls[i], row );
					} finally {
						ResumeLayout( false );
					}
				}
			}
			base.OnLayout( e );
		}

		public override Size GetPreferredSize( Size proposedSize ) {

			if ( Controls.Count != ColumnTotal )
				return base.GetPreferredSize( proposedSize );

			Control actions = Controls[0];
			Size commands   = actions.GetPreferredSize( Size.Empty ) + actions.Margin.Size;
			Size fixedGroup = Size.Empty;

			for ( int i = 1; i < ColumnTotal; ++i ) {
				Control child = Controls[i];
				Size size     = child.GetPreferredSize( Size.Empty ) + child.Margin.Size;
				fixedGroup.Width += size.Width;
				fixedGroup.Height = Math.Max( fixedGroup.Height, size.Height );
			}

			int width = proposedSize.Width - Padding.Horizontal;

			if ( width > 1 && width < commands.Width + fixedGroup.Width ) {
				commands = actions.GetPreferredSize( new Size( width, 0 ) ) + actions.Margin.Size;

				return new Size( Math.Max( commands.Width, fixedGroup.Width ), commands.Height + fixedGroup.Height ) + Padding.Size;
			}

			return new Size( commands.Width + fixedGroup.Width, Math.Max( commands.Height, fixedGroup.Height ) ) + Padding.Size;
		}
	}

	// Keep the sections aligned and switch the whole catalog to one column
	// when an app's icon, title and actions no longer fit side by side.
	public sealed class HomeLauncherViewport : Panel {
		public readonly HomeLauncherGrid Grid = new HomeLauncherGrid();
		internal readonly Panel Filtered = new Panel { Visible = false, Size = Size.Empty };

		public HomeLauncherViewport() {
			AutoScroll = true;
			Controls.Add( Grid );
			Controls.Add( Filtered );
		}

		// Visibility cascades through every button when the tab reappears.
		// The viewport needs only the final sizes to decide whether to scroll.
		protected override void OnVisibleChanged( EventArgs e ) {

			BeginUpdate();

			try {
				base.OnVisibleChanged( e );
			} finally {
				EndUpdate();
			}
		}

		public void BeginUpdate() {

			SuspendLayout();
			Grid.SuspendLayout();

			foreach ( HomeLauncherSection section in Grid.Controls )
				section.SuspendLayout();
		}

		public void EndUpdate() {

			try {
				foreach ( HomeLauncherSection section in Grid.Controls )
					section.ResumeLayout( true );
			} finally {
				try {
					Grid.ResumeLayout( true );
				} finally {
					ResumeLayout( true );
				}
			}
		}
	}

	public sealed class HomeLauncherGrid : TableLayoutPanel {
		private int ColumnsFor( int width ) {

			int halfWidth = Math.Max( 0, width - Padding.Horizontal ) / 2;

			foreach ( HomeLauncherSection section in Controls )
				if ( section.MinimumColumnWidth > halfWidth )
					return 1;

			return 2;
		}

		public override Size GetPreferredSize( Size proposedSize ) {

			// AutoScroll can try multiple widths. Measure the possible wrap
			// without moving controls until the actual width is known.
			int width = proposedSize.Width > 1 ? proposedSize.Width : ClientSize.Width;
			int columns = ColumnsFor( width );
			int height = Padding.Vertical;

			foreach ( HomeLauncherSection section in Controls )
				height += section.MeasureHeight( width, columns );

			return new Size( 1, height );
		}

		protected override void OnLayout( LayoutEventArgs e ) {

			int columns = ColumnsFor( ClientSize.Width );

			foreach ( HomeLauncherSection section in Controls )
				section.SetLayoutColumns( columns );
			base.OnLayout( e );
		}
	}

	public sealed class HomeLauncherSection : TableLayoutPanel {
		private HomeActionTile[] tiles = new HomeActionTile[0];
		private int layoutColumns      = 2;
		private int minimumColumnWidth;

		public int LayoutColumns {
			get { return layoutColumns; }
		}

		internal int MinimumColumnWidth {
			get { return minimumColumnWidth; }
		}

		public bool HasTiles( HomeActionTile[] next ) {

			if ( tiles.Length != next.Length )
				return false;

			for ( int i = 0; i < next.Length; i++ )
				if ( tiles[i] != next[i] )
					return false;

			return true;
		}

		public void SetTiles( HomeActionTile[] next ) {

			// Even invisible controls keep their cell in GetControlFromPosition.
			// Park them outside the table while retaining their handles and DPI.
			var viewport = Parent.Parent as HomeLauncherViewport;

			foreach ( HomeActionTile old in tiles )
				if ( old.Parent == this && Array.IndexOf( next, old ) < 0 ) {
					old.Visible = false;
					viewport.Filtered.Controls.Add( old );
				}
			tiles = next;

			foreach ( HomeActionTile tile in tiles )
				if ( tile.Parent != this )
					Controls.Add( tile );
			UpdateTileMargins();
			UpdateMinimumWidth();
			PositionTiles();

			foreach ( HomeActionTile tile in tiles )
				tile.Visible = true;
		}

		private void UpdateTileMargins() {

			// Tiles added after the initial WinForms scaling pass need the same
			// device-pixel margins as the launchers that stayed in the grid.
			var form     = FindForm() as MonitorAwareForm;
			double scale = form != null && form.MonitorDpi > 0 ? form.MonitorDpi / 96.0 : 1.0;
			int inset    = (int)Math.Round( 4 * scale );
			var margin   = new Padding( inset, inset, (int)Math.Round( 8 * scale ), (int)Math.Round( 7 * scale ) );

			foreach ( HomeActionTile tile in tiles )
				tile.Margin = margin;
		}

		private void UpdateMinimumWidth() {

			minimumColumnWidth = 0;

			if ( tiles == null ) return;

			foreach ( HomeActionTile tile in tiles )
				minimumColumnWidth = Math.Max(
					minimumColumnWidth,
					tile.MinimumColumnWidth
				);
		}

		protected override void OnFontChanged( EventArgs e ) {

			base.OnFontChanged( e );
			// A host with managed DPI scaling disabled changes the font
			// after scaling. Recalculate from 96 DPI to avoid rounding drift.
			if ( tiles != null )
				UpdateTileMargins();
			UpdateMinimumWidth();
		}

		protected override void OnDpiChangedAfterParent( EventArgs e ) {

			base.OnDpiChangedAfterParent( e );
			UpdateTileMargins();
			UpdateMinimumWidth();
		}

		internal void SetLayoutColumns( int columns ) {

			if ( layoutColumns == columns ) return;

			layoutColumns = columns;
			SuspendLayout();

			try {
				PositionTiles();
			} finally {
				ResumeLayout( false );
			}
		}

		private void PositionTiles() {

			int rows = 1 + ( tiles.Length + layoutColumns - 1 ) / layoutColumns;

			while ( RowStyles.Count < rows )
				RowStyles.Add( new RowStyle( SizeType.AutoSize ) );

			for ( int i = 0; i < tiles.Length; i++ ) {
				HomeActionTile tile = tiles[i];
				int column          = i % layoutColumns, row = 1 + i / layoutColumns;

				if ( GetColumn( tile ) != column || GetRow( tile ) != row )
					SetCellPosition(
						tile,
						new TableLayoutPanelCellPosition( column, row )
					);
				int span = layoutColumns == 1 ? 2 : 1;

				if ( GetColumnSpan( tile ) != span )
					SetColumnSpan( tile, span );
				tile.TabIndex = i + 1;
			}

			if ( RowCount != rows )
				RowCount = rows;

			while ( RowStyles.Count > rows )
				RowStyles.RemoveAt( RowStyles.Count - 1 );
		}

		public override Size GetPreferredSize( Size proposedSize ) {

			if ( Parent == null || RowCount < 1 || tiles == null )
				return base.GetPreferredSize( proposedSize );

			int width     = Math.Max(
				1,
				Parent.ClientSize.Width - Parent.Padding.Horizontal - Margin.Horizontal - Padding.Horizontal
			);
			return new Size( 1, MeasureHeight( width, layoutColumns ) );
		}

		internal int MeasureHeight( int width, int columns ) {

			if ( tiles.Length == 0 ) return 0;
			Control heading = Controls[0];
			int height = Padding.Vertical + heading.Margin.Vertical + heading.GetPreferredSize(
				new Size( Math.Max( 1, width - heading.Margin.Horizontal ), 0 )
			).Height;

			// A tile reserves its full height even without a second line.
			for ( int i = 0; i < tiles.Length; i += columns ) {
				int row = 0;

				for ( int j = i; j < Math.Min( i + columns, tiles.Length ); j++ )
					row = Math.Max( row, tiles[j].GetPreferredSize( Size.Empty ).Height + tiles[j].Margin.Vertical );
				height += row;
			}

			return height;
		}
	}

	internal sealed class HeaderColors {
		internal static readonly HeaderColors Dark  = new HeaderColors( true );
		internal static readonly HeaderColors Light = new HeaderColors( false );

		internal readonly Color Strip, Surface, Inactive, Hover, Active, Rule, Text, InactiveText, Accent;

		private HeaderColors( bool dark ) {
			Strip        = dark ? Color.FromArgb( 24, 24, 24 ) : Color.FromArgb( 230, 230, 230 );
			Surface      = dark ? AppTheme.Surface : SystemColors.Control;
			Inactive     = dark ? Color.FromArgb( 38, 38, 38 ) : Color.FromArgb( 243, 243, 243 );
			Hover        = dark ? Color.FromArgb( 48, 48, 48 ) : Color.FromArgb( 250, 250, 250 );
			Active       = dark ? Color.FromArgb( 56, 56, 56 ) : Color.White;
			Rule         = dark ? Color.FromArgb( 64, 64, 64 ) : Color.FromArgb( 200, 200, 200 );
			Text         = dark ? AppTheme.Text : Color.FromArgb( 24, 24, 24 );
			InactiveText = dark ? Color.FromArgb( 211, 211, 211 ) : Color.FromArgb( 68, 68, 68 );
			Accent       = dark ? AppTheme.Accent : Color.FromArgb( 0, 103, 192 );
		}

		internal void PaintStrip( Graphics graphics, Rectangle bounds ) {
			using ( Brush track = new SolidBrush( Strip ) )
				graphics.FillRectangle( track, bounds );

			using ( Brush rule = new SolidBrush( Rule ) )
				graphics.FillRectangle( rule, bounds.Left, bounds.Bottom - 1, bounds.Width, 1 );
		}
	}

	// Continue the title bar through the layout padding without moving the tabs.
	public sealed class MainWindowLayout : TableLayoutPanel {
		private readonly ThemeTabControl tabs;
		private readonly Timer resizeTimer = new Timer { Interval = 32 };
		private readonly Form window;
		private Size layoutSize;

		public MainWindowLayout( ThemeTabControl tabs, Form window ) {
			this.tabs    = tabs;
			this.window  = window;
			ResizeRedraw = true;
			window.ResizeBegin += BeginResize;
			window.ResizeEnd += EndResize;
			resizeTimer.Tick += UpdateResize;
		}

		private void BeginResize( object sender, EventArgs e ) {

			if ( resizeTimer.Enabled ) return;
			layoutSize = ClientSize;
			SuspendLayout();
			resizeTimer.Start();
		}

		private void UpdateResize( object sender, EventArgs e ) {

			if ( layoutSize == ClientSize ) return;
			layoutSize = ClientSize;
			ResumeLayout( true );
			SuspendLayout();
		}

		private void EndResize( object sender, EventArgs e ) {

			if ( !resizeTimer.Enabled ) return;
			resizeTimer.Stop();
			// A quick drag can finish before the first timer tick.
			ResumeLayout( true );
		}

		protected override void Dispose( bool disposing ) {

			if ( disposing ) {
				window.ResizeBegin -= BeginResize;
				window.ResizeEnd -= EndResize;
				resizeTimer.Dispose();
			}
			base.Dispose( disposing );
		}

		protected override void OnPaintBackground( PaintEventArgs e ) {

			base.OnPaintBackground( e );

			if ( SystemInformation.HighContrast || !tabs.IsHandleCreated ) return;

			int bottom = tabs.Top + tabs.DisplayRectangle.Top;
			tabs.Colors.PaintStrip( e.Graphics, new Rectangle( 0, 0, ClientSize.Width, bottom ) );
		}
	}

	// Keep Windows tab navigation, hit testing and accessibility in every theme.
	public sealed class ThemeTabControl : TabControl {
		internal HeaderColors Colors { get; private set; }
		private int hotTab = -1;
		private bool? keyboardFocus;

		public ThemeTabControl() {

			// Wrap on very narrow screens rather than exposing a separate native scroll button.
			Multiline = true;
			SetHeaderPadding();
			SetDark( false );
		}

		private void SetHeaderPadding() {

			int em = Font.Height;
			Padding = new Point( Math.Max( 12, em * 4 / 5 ), Math.Max( 7, em / 2 ) );
		}

		protected override void OnFontChanged( EventArgs e ) {

			base.OnFontChanged( e );
			SetHeaderPadding();
		}

		internal void SetDark( bool value ) {

			Colors = value ? HeaderColors.Dark : HeaderColors.Light;
			hotTab = -1;
			SetStyle(
				ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer,
				!SystemInformation.HighContrast
			);
			Invalidate();
		}

		private Rectangle HeaderBounds {
			get { return Rectangle.FromLTRB(
				0,
				0,
				ClientSize.Width,
				Math.Min( ClientSize.Height, DisplayRectangle.Top )
			); }
		}

		private void InvalidateTab( int index ) {

			if ( index < 0 || index >= TabCount ) return;

			Rectangle bounds = Rectangle.Intersect( GetTabRect( index ), HeaderBounds );

			if ( !bounds.IsEmpty )
				Invalidate( bounds );
		}

		protected override void OnPaintBackground( PaintEventArgs e ) {

			if ( !GetStyle( ControlStyles.UserPaint ) ) {
				base.OnPaintBackground( e );

				return;
			}
			// TabControl's native background uses the Windows control color
			// in the inset around its page. Blend that inset into the page.
			GraphicsState state = e.Graphics.Save();

			try {
				e.Graphics.ExcludeClip( DisplayRectangle );

				using ( Brush surface = new SolidBrush( Colors.Surface ) )
					e.Graphics.FillRectangle( surface, e.ClipRectangle );
			} finally {
				e.Graphics.Restore( state );
			}
		}

		protected override void OnPaint( PaintEventArgs e ) {

			if ( !GetStyle( ControlStyles.UserPaint ) ) {
				base.OnPaint( e );

				return;
			}
			Graphics g       = e.Graphics;
			Rectangle header = HeaderBounds;

			if ( !e.ClipRectangle.IntersectsWith( header ) ) return;

			Colors.PaintStrip( g, header );
			MonitorAwareForm form = FindForm() as MonitorAwareForm;
			float scale           = ( form != null && form.MonitorDpi > 0 ? form.MonitorDpi : DeviceDpi ) / 96f;
			int gap               = Math.Max( 1, (int)Math.Round( 2 * scale ) );
			int barHeight         = Math.Max( 2, (int)Math.Round( 3 * scale ) );
			TextFormatFlags flags = TextFormatFlags.HorizontalCenter
				| TextFormatFlags.VerticalCenter
				| TextFormatFlags.SingleLine
				| TextFormatFlags.EndEllipsis;

			if ( !ShowKeyboardCues )
				flags |= TextFormatFlags.HidePrefix;

			for ( int i = 0; i < TabCount; i++ ) {
				Rectangle rect = GetTabRect( i );

				if ( !e.ClipRectangle.IntersectsWith( rect ) ) continue;

				rect.Inflate( -gap, -gap );

				if ( rect.Width < 2 * gap || rect.Height < 3 * gap ) continue;

				bool selected   = i == SelectedIndex;
				Color faceColor = selected ? Colors.Active : i == hotTab ? Colors.Hover : Colors.Inactive;
				Color textColor = selected || i == hotTab ? Colors.Text : Colors.InactiveText;

				using ( Brush face = new SolidBrush( faceColor ) ) g.FillRectangle( face, rect );
				TextRenderer.DrawText(
					g,
					TabPages[i].Text,
					Font,
					rect,
					textColor,
					flags
				);

				if ( selected ) {
					int width = Math.Min(
						rect.Width - 2 * gap,
						(int)Math.Round( 24 * scale )
					);

					using ( Brush accent = new SolidBrush( Colors.Accent ) ) {
						g.FillRectangle(
							accent,
							rect.Left + ( rect.Width - width ) / 2,
							rect.Bottom - barHeight,
							width,
							barHeight
						);
					}

					if ( Focused && ( keyboardFocus ?? ShowFocusCues ) ) {
						rect.Inflate( -gap, -gap );
						rect.Height -= barHeight;

						if ( rect.Width > 0 && rect.Height > 0 )
							ControlPaint.DrawFocusRectangle( g, rect, textColor, faceColor );
					}
				}
			}
		}

		private void SetKeyboardFocus( bool keyboard ) {

			if ( keyboardFocus == keyboard ) return;
			keyboardFocus = keyboard;
			InvalidateTab( SelectedIndex );
		}

		protected override void WndProc( ref Message message ) {

			// The native tab selects and takes focus during the button-down message.
			const int WM_LBUTTONDOWN = 0x0201, WM_LBUTTONDBLCLK = 0x0203;
			const int WM_KEYDOWN = 0x0100, WM_SYSKEYDOWN = 0x0104;

			if ( message.Msg == WM_LBUTTONDOWN || message.Msg == WM_LBUTTONDBLCLK )
				SetKeyboardFocus( false );
			else if ( message.Msg == WM_KEYDOWN || message.Msg == WM_SYSKEYDOWN )
				SetKeyboardFocus( true );
			base.WndProc( ref message );
		}

		protected override bool ProcessCmdKey( ref Message message, Keys keys ) {
			SetKeyboardFocus( true );

			return base.ProcessCmdKey( ref message, keys );
		}

		protected override void OnMouseMove( MouseEventArgs e ) {

			base.OnMouseMove( e );

			if ( !GetStyle( ControlStyles.UserPaint ) ) return;

			int index = -1;

			for ( int i = 0; i < TabCount; i++ )
				if ( GetTabRect( i ).Contains( e.Location ) ) {
					index = i;
					break;
				}

			if ( index != hotTab ) {
				InvalidateTab( hotTab );
				hotTab = index;
				InvalidateTab( hotTab );
			}
		}

		protected override void OnMouseLeave( EventArgs e ) {

			base.OnMouseLeave( e );
			InvalidateTab( hotTab );
			hotTab = -1;
		}

		protected override void OnSelectedIndexChanged( EventArgs e ) {

			// WinForms shows the incoming page before it hides the outgoing one.
			// Finish the outgoing transition first, once selection has been accepted.
			TabPage selected = SelectedTab;

			foreach ( TabPage page in TabPages )
				if ( page != selected && page.Visible )
					page.Hide();
			base.OnSelectedIndexChanged( e );

			if ( GetStyle( ControlStyles.UserPaint ) )
				Invalidate( HeaderBounds );
		}

		protected override void OnGotFocus( EventArgs e ) {

			base.OnGotFocus( e );

			if ( GetStyle( ControlStyles.UserPaint ) )
				InvalidateTab( SelectedIndex );
		}

		protected override void OnLostFocus( EventArgs e ) {

			keyboardFocus = null;
			base.OnLostFocus( e );

			if ( GetStyle( ControlStyles.UserPaint ) )
				InvalidateTab( SelectedIndex );
		}
	}

	public sealed class SoftwareListItem : ListViewItem {
		private bool canCheck;

		public SoftwareListItem( string text ) : base( text ) {}

		public string PackageSource { get; set; }
		public string UpdateInstructions { get; set; }
		public DateTimeOffset? AvailableSince { get; set; }

		internal bool UpdatingCheckBox { get; private set; }

		public bool CanCheck {
			get { return canCheck; }
			set {
				if ( canCheck == value ) return;

				canCheck = value;
				UpdateCheckBox();
			}
		}

		internal void UpdateCheckBox() {

			// State image -1 omits the native checkbox for a read-only entry.
			int image = !canCheck ? -1 : Checked ? 1
												 : 0;

			if ( StateImageIndex == image ) return;

			UpdatingCheckBox = true;

			try {
				StateImageIndex = image;
			} finally {
				UpdatingCheckBox = false;
			}
		}
	}

	public sealed class SoftwareListComparer : System.Collections.IComparer {
		public int Compare( object x, object y ) {

			var left  = (SoftwareListItem)x;
			var right = (SoftwareListItem)y;

			if ( left.AvailableSince.HasValue != right.AvailableSince.HasValue )
				return left.AvailableSince.HasValue ? -1 : 1;

			int order = Nullable.Compare( left.AvailableSince, right.AvailableSince );
			if ( order != 0 ) return order;

			order = StringComparer.CurrentCultureIgnoreCase.Compare( left.Text, right.Text );
			return order != 0 ? order : StringComparer.Ordinal.Compare( left.Name, right.Name );
		}
	}

	public sealed class ThemeListView : ListView {
		[StructLayout( LayoutKind.Sequential )]
		private struct Rect {
			public int Left, Top, Right, Bottom;
		}

		[DllImport( "user32.dll" )]
		private static extern bool GetClientRect( IntPtr window, out Rect rect );

		// Native scrollbars can change the viewport without resizing the control.
		public int ViewportWidth {
			get {
				Rect rect;
				return IsHandleCreated && GetClientRect( Handle, out rect ) ? rect.Right - rect.Left : ClientSize.Width;
			}
		}

		[StructLayout( LayoutKind.Sequential )]
		private struct NotifyHeader {
			public IntPtr Window, Id;
			public int Code;
		}

		[StructLayout( LayoutKind.Sequential )]
		private struct HeaderDraw {
			public NotifyHeader Header;
			public int Stage;
			public IntPtr Hdc;
		}

		[DllImport( "user32.dll" )]
		private static extern IntPtr SendMessage(
			IntPtr window,
			int message,
			IntPtr index,
			IntPtr data
		);

		[DllImport( "gdi32.dll" )]
		private static extern int SetTextColor( IntPtr dc, int color );
		private bool dark;
		private IntPtr header;

		public ThemeListView() {
			DoubleBuffered = true;
		}

		internal void SetDark( bool value ) {

			dark        = value;
			BorderStyle = dark ? BorderStyle.FixedSingle : BorderStyle.Fixed3D;

			if ( IsHandleCreated )
				ThemeHeader();
		}

		protected override void OnHandleCreated( EventArgs e ) {

			base.OnHandleCreated( e );
			ThemeHeader();
			UpdateCheckBoxes();
		}

		private void ThemeHeader() {

			header = SendMessage( Handle, 0x101f /* LVM_GETHEADER */, IntPtr.Zero, IntPtr.Zero );

			if ( header != IntPtr.Zero )
				AppTheme.SetWindowTheme(
				header,
				dark ? "DarkMode_ItemsView" : null,
				null
			);
		}

		public void UpdateCheckBoxes() {
			foreach ( ListViewItem row in Items ) {
				var software = row as SoftwareListItem;

				if ( software != null )
					software.UpdateCheckBox();
			}
		}

		protected override void OnItemCheck( ItemCheckEventArgs e ) {

			var row = Items[e.Index] as SoftwareListItem;

			// WinForms interprets removing a native state image as a check.
			if ( row != null && row.UpdatingCheckBox ) return;

			if ( row != null && !row.CanCheck ) {
				e.NewValue = e.CurrentValue;

				return;
			}
			base.OnItemCheck( e );
		}

		protected override void WndProc( ref Message m ) {

			// The dark native header draws its own dividers and background, but
			// inherits the light theme's text color in .NET Framework hosts.
			const int WM_NOTIFY           = 0x004e, NM_CUSTOMDRAW = -12;
			const int CDDS_PREPAINT       = 1, CDDS_ITEMPREPAINT = 0x10001;
			const int CDRF_NOTIFYITEMDRAW = 0x20, CDRF_NEWFONT = 2;

			if ( dark
				&& m.Msg == WM_NOTIFY
				&& m.LParam != IntPtr.Zero
				&& Marshal.ReadIntPtr( m.LParam ) == header
				&& Marshal.ReadInt32( m.LParam, 2 * IntPtr.Size ) == NM_CUSTOMDRAW ) {
				var draw = (HeaderDraw)Marshal.PtrToStructure( m.LParam, typeof( HeaderDraw ) );

				if ( draw.Stage == CDDS_PREPAINT ) {
					m.Result = (IntPtr)CDRF_NOTIFYITEMDRAW;

					return;
				}

				if ( draw.Stage == CDDS_ITEMPREPAINT ) {
					SetTextColor( draw.Hdc, ColorTranslator.ToWin32( AppTheme.Text ) );
					m.Result = (IntPtr)CDRF_NEWFONT;

					return;
				}
			}
			base.WndProc( ref m );
		}
	}
}
