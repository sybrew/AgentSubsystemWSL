// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using System.Windows.Forms.VisualStyles;

namespace AgentsWSL {
	// Framework WinForms hosted in Windows PowerShell can suppress its managed
	// DpiChanged event through the host's .config. Honor the native transition
	// exactly once, including when a newer host scales the form itself.
	public class MonitorAwareForm : Form {
		[StructLayout( LayoutKind.Sequential )]
		private struct NativeRect {
			public int Left, Top, Right, Bottom;
		}

		[DllImport( "user32.dll" )]
		private static extern uint GetDpiForWindow( IntPtr handle );

		[DllImport( "user32.dll" )]
		private static extern bool IsWindowEnabled( IntPtr handle );

		// Native folder pickers and message boxes disable the owner outside WinForms.
		public bool HasModalDialog {
			get { return IsHandleCreated && !IsWindowEnabled( Handle ); }
		}

		[DllImport( "dwmapi.dll" )]
		private static extern int DwmSetWindowAttribute(
			IntPtr window,
			int attribute,
			ref int value,
			int size
		);
		private bool darkTitleBar;

		public bool DarkTitleBar {
			get { return darkTitleBar; }
			set {
				darkTitleBar = value;

				if ( IsHandleCreated )
					UpdateTitleBar();
			}
		}

		private void UpdateTitleBar() {

			const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
			const int DWMWA_CAPTION_COLOR           = 35;
			const int DWMWA_TEXT_COLOR              = 36;
			const int DWMWA_COLOR_DEFAULT           = -1;

			bool contrast = SystemInformation.HighContrast;
			var colors    = darkTitleBar ? HeaderColors.Dark : HeaderColors.Light;
			int enabled   = darkTitleBar && !contrast ? 1 : 0;
			int caption   = contrast ? DWMWA_COLOR_DEFAULT : ColorTranslator.ToWin32( colors.Strip );
			int text      = contrast ? DWMWA_COLOR_DEFAULT : ColorTranslator.ToWin32( colors.Text );

			// Keep the native frame, caption buttons and resizing. Windows owns contrast themes.
			DwmSetWindowAttribute( Handle, DWMWA_USE_IMMERSIVE_DARK_MODE, ref enabled, sizeof( int ) );

			if ( DwmSetWindowAttribute( Handle, DWMWA_CAPTION_COLOR, ref caption, sizeof( int ) ) >= 0 )
				DwmSetWindowAttribute( Handle, DWMWA_TEXT_COLOR, ref text, sizeof( int ) );
		}

		protected override void OnSystemColorsChanged( EventArgs e ) {

			base.OnSystemColorsChanged( e );

			if ( IsHandleCreated )
				UpdateTitleBar();
		}

		public event EventHandler MonitorMetricsChanging;
		public event EventHandler MonitorMetricsChanged;
		public event EventHandler MinimizedChanged;
		private bool minimized;

		protected override void OnResize( EventArgs e ) {

			base.OnResize( e );
			bool next = WindowState == FormWindowState.Minimized;

			if ( next == minimized ) return;
			minimized = next;

			if ( MinimizedChanged != null )
				MinimizedChanged( this, EventArgs.Empty );
		}

		public int MonitorDpi { get; private set; }
		private bool managedTransition;
		private int baselineDpi;
		private Font baselineFont, scaledFont;

		protected override void OnHandleCreated( EventArgs e ) {

			base.OnHandleCreated( e );
			MonitorDpi = Math.Max( 96, (int)GetDpiForWindow( Handle ) );
			UpdateTitleBar();
		}

		protected override void OnDpiChanged( DpiChangedEventArgs e ) {

			managedTransition = true;
			base.OnDpiChanged( e );
		}

		protected override void OnLoad( EventArgs e ) {

			// A dialog first shown on another monitor can start there without
			// WM_DPICHANGED. Framework may still have laid it out at system DPI.
			if ( AutoScaleMode == AutoScaleMode.Dpi && baselineFont == null && !managedTransition ) {
				int initial = (int)Math.Round( CurrentAutoScaleDimensions.Width );

				if ( initial >= 96 && MonitorDpi >= 96 && initial != MonitorDpi )
					ScaleForMonitor( initial, MonitorDpi, null );
			}
			base.OnLoad( e );
		}

		private void ScaleForMonitor( int previous, int next, Rectangle? bounds ) {

			if ( baselineFont == null ) {
				baselineFont = (Font)Font.Clone();
				baselineDpi  = previous;
			}
			SuspendLayout();

			try {
				float factor = (float)next / previous;
				Scale( new SizeF( factor, factor ) );
				Font old = scaledFont;
				scaledFont = new Font(
					baselineFont.FontFamily,
					baselineFont.SizeInPoints * next / baselineDpi,
					baselineFont.Style
				);
				Font = scaledFont;

				if ( old != null )
					old.Dispose();

				if ( bounds.HasValue )
					Bounds = bounds.Value;
			} finally {
				ResumeLayout( true );
			}
		}

		protected override void WndProc( ref Message message ) {

			if ( message.Msg != 0x02E0 || message.LParam == IntPtr.Zero ) {
				base.WndProc( ref message );

				return;
			}
			int next     = message.WParam.ToInt32() & 65535;
			int previous = MonitorDpi;

			if ( next < 96 || previous <= 0 ) {
				base.WndProc( ref message );

				return;
			}
			var rect = (NativeRect)Marshal.PtrToStructure( message.LParam, typeof( NativeRect ) );

			managedTransition = false;

			if ( MonitorMetricsChanging != null )
				MonitorMetricsChanging( this, EventArgs.Empty );
			MonitorDpi = next;
			base.WndProc( ref message );

			if ( !managedTransition && previous != next )
				ScaleForMonitor( previous, next, Rectangle.FromLTRB( rect.Left, rect.Top, rect.Right, rect.Bottom ) );

			if ( MonitorMetricsChanged != null )
				MonitorMetricsChanged( this, EventArgs.Empty );
		}

		protected override void Dispose( bool disposing ) {

			base.Dispose( disposing );

			if ( disposing ) {
				if ( scaledFont != null )
					scaledFont.Dispose();

				if ( baselineFont != null )
					baselineFont.Dispose();
			}
		}
	}

	public sealed class FolderActionCell : DataGridViewButtonCell {
		protected override AccessibleObject CreateAccessibilityInstance() {
			return new ActionAccessibility( this );
		}

		private sealed class ActionAccessibility : DataGridViewButtonCellAccessibleObject {
			private readonly FolderActionCell cell;

			public ActionAccessibility( FolderActionCell cell ) : base( cell ) {
				this.cell = cell;
			}

			public override string Name {
				get {
					if ( cell.OwningRow == null )
						return base.Name;

					string path = Convert.ToString( cell.OwningRow.Cells["Windows"].Value );

					return "Remove folder " + path;
				}
				set { base.Name = value; }
			}

			public override void DoDefaultAction() {

				var grid = cell.DataGridView as FolderGrid;

				if ( grid != null && grid.Enabled && cell.RowIndex >= 0 )
					grid.RequestRemoval( cell.RowIndex );
			}
		}
	}

	public sealed class RequestedAccessCell : DataGridViewComboBoxCell {
		protected override Rectangle GetContentBounds(
			Graphics graphics,
			DataGridViewCellStyle style,
			int rowIndex
		) {

			var grid = DataGridView as FolderGrid;

			if ( grid == null || rowIndex < 0 )
				return Rectangle.Empty;

			return grid.AccessBounds( new Rectangle( Point.Empty, GetSize( rowIndex ) ) );
		}

		protected override void Paint(
			Graphics graphics,
			Rectangle clip,
			Rectangle cellBounds,
			int rowIndex,
			DataGridViewElementStates state,
			object value,
			object formattedValue,
			string errorText,
			DataGridViewCellStyle style,
			DataGridViewAdvancedBorderStyle borders,
			DataGridViewPaintParts parts
		) {

			var surface = parts & ( DataGridViewPaintParts.Background
				| DataGridViewPaintParts.SelectionBackground
				| DataGridViewPaintParts.Border );
			base.Paint(
				graphics,
				clip,
				cellBounds,
				rowIndex,
				state,
				value,
				formattedValue,
				errorText,
				style,
				borders,
				surface
			);
			var grid = (FolderGrid)DataGridView;

			if ( ( parts & DataGridViewPaintParts.ContentForeground ) != 0 )
				grid.PaintAccessSelector(
					graphics,
					grid.AccessBounds( cellBounds ),
					Convert.ToString( formattedValue ),
					grid.Focused && grid.CurrentCell == this
				);
		}

		protected override AccessibleObject CreateAccessibilityInstance() {
			return new AccessAccessibility( this );
		}

		private sealed class AccessAccessibility : DataGridViewCellAccessibleObject {
			private readonly RequestedAccessCell cell;

			public AccessAccessibility( RequestedAccessCell cell ) : base( cell ) {
				this.cell = cell;
			}

			public override AccessibleRole Role {
				get { return AccessibleRole.ComboBox; }
			}

			public override string Name {
				get {
					if ( cell.OwningRow == null )
						return base.Name;

					return "Requested access for " + Convert.ToString( cell.OwningRow.Cells["Windows"].Value );
				}
				set { base.Name = value; }
			}

			public override string DefaultAction {
				get { return "Choose access"; }
			}

			public override void DoDefaultAction() {

				var grid = cell.DataGridView as FolderGrid;

				if ( grid != null && grid.Enabled && cell.RowIndex >= 0 )
					grid.BeginAccessEdit( cell.RowIndex );
			}
		}
	}

	public sealed class FolderActionEventArgs : EventArgs {
		public string Mount { get; private set; }

		public string WindowsPath { get; private set; }

		public string Access { get; private set; }

		public FolderActionEventArgs( DataGridViewRow row, string access ) {

			Mount       = (string)row.Tag;
			WindowsPath = (string)row.Cells["Windows"].Value;
			Access      = access;
		}
	}

	// Both tables use the same Windows palette and defer scrolling on hidden tabs.
	public abstract class WorkspaceGrid : DataGridView {
		private int pendingFirstRow = -1;

		protected void ApplyGridPalette( bool darkMode ) {

			Color surface       = darkMode ? AppTheme.Raised : SystemColors.Window;
			Color header        = darkMode ? AppTheme.Surface : SystemColors.Control;
			Color text          = darkMode
				? ( Enabled ? AppTheme.Text : AppTheme.DisabledText )
				: SystemColors.WindowText;
			Color selected      = darkMode ? AppTheme.Selection : SystemColors.Highlight;
			Color selectionText = darkMode
				? ( Enabled ? AppTheme.SelectedText : AppTheme.DisabledText )
				: SystemColors.HighlightText;
			BackgroundColor = surface;
			BorderStyle     = darkMode ? BorderStyle.FixedSingle : BorderStyle.Fixed3D;
			GridColor       = darkMode ? AppTheme.Border : SystemColors.ControlLight;
			DefaultCellStyle.BackColor          = surface;
			DefaultCellStyle.ForeColor          = text;
			DefaultCellStyle.SelectionBackColor = selected;
			DefaultCellStyle.SelectionForeColor = selectionText;
			EnableHeadersVisualStyles = !darkMode;
			ColumnHeadersBorderStyle  = darkMode
				? DataGridViewHeaderBorderStyle.Single
				: DataGridViewHeaderBorderStyle.Raised;
			ColumnHeadersDefaultCellStyle.BackColor          = header;
			ColumnHeadersDefaultCellStyle.ForeColor          = text;
			ColumnHeadersDefaultCellStyle.SelectionBackColor = darkMode ? header : SystemColors.Highlight;
			ColumnHeadersDefaultCellStyle.SelectionForeColor = darkMode ? text : SystemColors.HighlightText;
		}

		// A second scale change or a row rebuild can arrive before the folder
		// tab is shown. Carry the original position through the whole change.
		public int CaptureScrollPosition() {

			int first = pendingFirstRow >= 0 ? pendingFirstRow : FirstDisplayedScrollingRowIndex;
			pendingFirstRow = -1;

			return first;
		}

		public void RestoreScrollPosition( int first ) {

			pendingFirstRow = Math.Min( first, Rows.Count - 1 );
			ApplyPendingScroll();
		}

		private void ApplyPendingScroll() {

			// A hidden tab can have rows but no space below its column headers.
			if ( pendingFirstRow < 0 || !IsHandleCreated || Disposing || IsDisposed || !Visible )
				return;

			if ( ClientSize.Height <= ColumnHeadersHeight || DisplayedRowCount( false ) == 0 )
				return;

			// Scrolling can trigger layout again. Consume the request first.
			int first = pendingFirstRow;
			pendingFirstRow = -1;

			if ( first != FirstDisplayedScrollingRowIndex )
				FirstDisplayedScrollingRowIndex = first;
		}

		protected override void OnVisibleChanged( EventArgs e ) {

			base.OnVisibleChanged( e );
			ApplyPendingScroll();
		}

		protected override void OnResize( EventArgs e ) {

			base.OnResize( e );
			ApplyPendingScroll();
		}
	}

	// Keep links in the native grid so keyboard and accessibility clients can
	// activate the same cell as a mouse user. Unavailable sites are plain text.
	public sealed class ServiceGrid : WorkspaceGrid {
		private bool dark;
		private bool sizing;
		private DataGridViewLinkCell highlighted;

		public ServiceGrid() {

			AccessibleName        = "Sites by environment";
			AccessibleDescription = "Select a site with the arrow keys. Press Enter to open its preview.";
			DoubleBuffered        = true;
			Dock                  = DockStyle.Fill;
			ReadOnly              = true;
			StandardTab           = true;
			MultiSelect           = false;
			RowHeadersVisible     = false;
			AllowUserToResizeColumns = AllowUserToResizeRows = false;
			AllowUserToAddRows = AllowUserToDeleteRows = false;
			CellBorderStyle    = DataGridViewCellBorderStyle.None;
			SelectionMode      = DataGridViewSelectionMode.FullRowSelect;
			ColumnHeadersHeightSizeMode = DataGridViewColumnHeadersHeightSizeMode.AutoSize;
			ColumnHeadersDefaultCellStyle.WrapMode = DataGridViewTriState.False;
			ClipboardCopyMode = DataGridViewClipboardCopyMode.Disable;

			foreach ( string title in new[] { "Workspace", "Session", "Worker", "Site", "Tables", "Size", "State" } ) {
				var column = new DataGridViewTextBoxColumn {
					Name = title, HeaderText = title, SortMode = DataGridViewColumnSortMode.NotSortable
				};

				if ( title == "Worker" || title == "Tables" || title == "Size" )
					column.HeaderCell.Style.Alignment = column.DefaultCellStyle.Alignment = DataGridViewContentAlignment.MiddleRight;
				Columns.Add( column );
			}
			Columns["Workspace"].HeaderText   = "Environment";
			Columns["Session"].HeaderText     = "ID";
			Columns["Worker"].HeaderText      = "Site";
			Columns["Site"].HeaderText        = "Preview";
			Columns["Workspace"].AutoSizeMode = DataGridViewAutoSizeColumnMode.Fill;
			Columns["Session"].ToolTipText    = "First eight characters of the environment ID.";
			Columns["Site"].ToolTipText       = "Open a running HTTP site in your Windows browser.";
			SetDarkMode( false );
			FitColumns();
		}

		private void SetLinkColor( DataGridViewLinkCell link ) {

			if ( link == null || link.DataGridView != this ) return;

			Color normal = dark ? AppTheme.Accent : SystemColors.HotTrack;
			Color color  = link.Selected ? DefaultCellStyle.SelectionForeColor : normal;
			link.LinkColor = link.ActiveLinkColor = link.VisitedLinkColor = color;
		}

		public void SetDarkMode( bool value ) {

			dark = value && !SystemInformation.HighContrast;
			ApplyGridPalette( dark );

			foreach ( DataGridViewRow row in Rows )
				SetLinkColor( row.Cells["Site"] as DataGridViewLinkCell );
		}

		protected override void OnSelectionChanged( EventArgs e ) {

			base.OnSelectionChanged( e );
			if ( !Columns.Contains( "Site" ) ) return;

			SetLinkColor( highlighted );
			highlighted = SelectedRows.Count == 0 ? null : SelectedRows[0].Cells["Site"] as DataGridViewLinkCell;
			SetLinkColor( highlighted );
		}

		public void SetSite( DataGridViewRow row, string text, bool available ) {

			var cell = row.Cells["Site"];

			if ( available != ( cell is DataGridViewLinkCell ) ) {
				cell = available
					? (DataGridViewCell)new DataGridViewLinkCell { TrackVisitedState = false, LinkBehavior = LinkBehavior.AlwaysUnderline }
					: new DataGridViewTextBoxCell();
				row.Cells["Site"] = cell;
			}
			cell.Value = text;
			var link = cell as DataGridViewLinkCell;

			if ( row.Selected )
				highlighted = link;
			SetLinkColor( link );
		}

		protected override bool ProcessCmdKey( ref Message message, Keys keys ) {

			if ( keys == Keys.Enter && CurrentRow != null && CurrentRow.Selected ) {
				var cell = CurrentRow.Cells["Site"] as DataGridViewLinkCell;

				if ( cell != null )
					OnCellContentClick( new DataGridViewCellEventArgs( cell.ColumnIndex, cell.RowIndex ) );

				return true;
			}

			return base.ProcessCmdKey( ref message, keys );
		}

		private int Measure( string text ) {
			return TextRenderer.MeasureText( text, Font ).Width + Font.Height;
		}

		private void FitColumns() {

			if ( sizing || Columns.Count != 7 || ClientSize.Width < 1 ) return;

			sizing = true;

			try {
				int height = Font.Height + Math.Max( 6, Font.Height / 2 );
				int gap    = Math.Max( 2, Font.Height / 5 );
				DefaultCellStyle.Padding = ColumnHeadersDefaultCellStyle.Padding = new Padding( gap, 0, gap, 0 );

				if ( RowTemplate.Height != height ) {
					RowTemplate.Height = height;

					foreach ( DataGridViewRow row in Rows )
						row.Height = height;
				}

				int room = ClientSize.Width - VerticalScrollBar.Width;
				string[] samples = { "", "00000000", "8", "http://127.0.0.1:55555/", "Tables", "888 MiB", "Stopped" };

				for ( int i = 1; i < samples.Length; ++i ) {
					int width = Math.Max( Measure( samples[i] ), Measure( Columns[i].HeaderText ) ) + gap;

					if ( Columns[i].Width != width )
						Columns[i].Width = width;
					room -= width;
				}
				// Full environment and database identifiers remain in the details below.
				Columns["Session"].Visible = room >= Measure( Columns["Workspace"].HeaderText );
			} finally {
				sizing = false;
			}
		}

		protected override void OnResize( EventArgs e ) {

			base.OnResize( e );
			FitColumns();
		}

		protected override void OnFontChanged( EventArgs e ) {

			base.OnFontChanged( e );
			FitColumns();
		}
	}

	// The access selector and Remove action occupy stable columns throughout verification.
	public sealed class FolderGrid : WorkspaceGrid {
		public event EventHandler<FolderActionEventArgs> AccessChanged;
		public event EventHandler<FolderActionEventArgs> RemoveRequested;
		public event Action<string> CopyPathRequested;
		private readonly ThemeChoiceBox access      = new ThemeChoiceBox();
		private readonly ContextMenuStrip pathMenu  = new ContextMenuStrip();
		private readonly ToolStripMenuItem copyItem = new ToolStripMenuItem();
		private bool darkMode;
		private int hotRow = -1;
		private DataGridViewRow editing;
		private DataGridViewRow pressedSelector;

		public string EditingMount {
			get { return editing == null ? null : (string)editing.Tag; }
		}

		public ComboBox AccessEditor {
			get { return access; }
		}

		public void SetDarkMode( bool dark ) {

			dark = dark && !SystemInformation.HighContrast;

			if ( darkMode == dark ) return;

			darkMode = dark;
			ApplyGridColors();
		}

		private void ApplyGridColors() {

			ApplyGridPalette( darkMode );
			Color surface = DefaultCellStyle.BackColor;
			Color text    = DefaultCellStyle.ForeColor;
			var flat = darkMode ? FlatStyle.Flat : FlatStyle.Standard;
			( (DataGridViewButtonColumn)Columns["Remove"] ).FlatStyle      = flat;
			( (DataGridViewComboBoxColumn)Columns["Requested"] ).FlatStyle = flat;
			access.BackColor = surface;
			access.ForeColor = text;
			access.DarkMode  = darkMode;
			AppTheme.ApplyMenu( pathMenu, darkMode );
			Invalidate( true );
		}

		// The native DropDownList fixes its own height. Use its actual size for
		// both the resting selector and the editor so opening it moves neither.
		internal Rectangle AccessBounds( Rectangle cell ) {

			int height = Math.Min( cell.Height, access.Height );

			return new Rectangle(
				cell.X + 1,
				cell.Y + ( cell.Height - height ) / 2,
				Math.Max( 0, cell.Width - 2 ),
				height
			);
		}

		internal void PaintAccessSelector(
			Graphics graphics,
			Rectangle bounds,
			string text,
			bool focused
		) {

			if ( bounds.Width < 4 || bounds.Height < 4 ) return;

			Rectangle arrow  = ThemeChoiceBox.ArrowBounds( bounds );
			Color foreground = Enabled
				? access.ForeColor
				: ( darkMode ? AppTheme.DisabledText : SystemColors.GrayText );

			if ( !darkMode && ComboBoxRenderer.IsSupported && !SystemInformation.HighContrast ) {
				var state = Enabled ? ComboBoxState.Normal : ComboBoxState.Disabled;
				ComboBoxRenderer.DrawTextBox( graphics, bounds, state );
				ComboBoxRenderer.DrawDropDownButton( graphics, arrow, state );
			} else {
				using ( var fill = new SolidBrush( access.BackColor ) ) graphics.FillRectangle( fill, bounds );

				if ( darkMode ) {
					ThemeChoiceBox.DrawDarkFrame(
						graphics,
						bounds,
						arrow,
						access.BackColor,
						foreground,
						focused
					);
				} else {
					ControlPaint.DrawBorder(
						graphics,
						bounds,
						SystemColors.WindowText,
						ButtonBorderStyle.Solid
					);
					ControlPaint.DrawComboButton(
						graphics,
						arrow,
						Enabled ? ButtonState.Normal : ButtonState.Inactive
					);
				}
			}
			int inset = Math.Max( 3, Font.Height / 4 );
			var label = new Rectangle(
				bounds.Left + inset,
				bounds.Top + 1,
				Math.Max( 0, arrow.Left - bounds.Left - inset ),
				bounds.Height - 2
			);
			TextRenderer.DrawText(
				graphics,
				text,
				Font,
				label,
				foreground,
				TextFormatFlags.Left
					| TextFormatFlags.VerticalCenter
					| TextFormatFlags.NoPadding
					| TextFormatFlags.NoPrefix
					| TextFormatFlags.SingleLine
					| TextFormatFlags.EndEllipsis
			);

			if ( focused && !darkMode && ShowFocusCues )
				ControlPaint.DrawFocusRectangle(
				graphics,
				label,
				foreground,
				access.BackColor
			);
		}

		protected override void OnEnabledChanged( EventArgs e ) {

			base.OnEnabledChanged( e );

			if ( darkMode )
				ApplyGridColors();
		}

		public FolderGrid() {

			AccessibleName        = "Allowed folders";
			AccessibleDescription = "Right-click a Windows folder or WSL path to copy it. Use the arrow keys to reach a path and Ctrl+C to copy. F2 opens the access choices. Delete removes a folder.";
			Dock               = DockStyle.Fill;
			AllowUserToAddRows = AllowUserToDeleteRows = AllowUserToResizeRows = false;
			AllowUserToResizeColumns = false;
			RowHeadersVisible        = false;
			ReadOnly          = true;
			MultiSelect       = false;
			SelectionMode     = DataGridViewSelectionMode.CellSelect;
			ClipboardCopyMode = DataGridViewClipboardCopyMode.Disable;
			EditMode          = DataGridViewEditMode.EditProgrammatically;
			StandardTab       = true;
			BackgroundColor   = SystemColors.Window;
			BorderStyle       = BorderStyle.Fixed3D;
			CellBorderStyle   = DataGridViewCellBorderStyle.None;
			GridColor         = SystemColors.ControlLight;
			ColumnHeadersHeightSizeMode = DataGridViewColumnHeadersHeightSizeMode.AutoSize;
			DefaultCellStyle.WrapMode = DataGridViewTriState.False;
			AddText( "Windows", "Windows folder", 52 );
			AddText( "Mount", "WSL path", 48 );
			var requested = new DataGridViewComboBoxColumn { CellTemplate = new RequestedAccessCell(),
				Name       = "Requested",
				HeaderText = "Requested access",
				SortMode   = DataGridViewColumnSortMode.NotSortable };
			requested.Items.AddRange( "read-only", "read-write" );
			Columns.Add( requested );
			AddText( "Effective", "Verified access", 0 );
			Columns.Add( new DataGridViewButtonColumn { CellTemplate = new FolderActionCell(),
				Name       = "Remove",
				HeaderText = "",
				SortMode   = DataGridViewColumnSortMode.NotSortable } );
			access.DropDownStyle = ComboBoxStyle.DropDownList;
			access.DrawMode      = DrawMode.OwnerDrawFixed;
			access.DrawItem += DrawAccessChoice;
			access.AccessibleName = "Requested folder access";
			access.Items.AddRange( new object[] { "read-only", "read-write" } );
			access.Visible = false;
			Controls.Add( access );
			access.MouseEnter += delegate {
				if ( editing != null )
					SetHotRow( editing.Index );
			};
			access.MouseLeave += delegate {
				SetHotRow( -1 );
			};
			access.SelectionChangeCommitted += delegate {
				CommitAccessChoice();
			};
			access.DropDownClosed += delegate {
				EndAccessEdit( false );
			};
			access.KeyDown += delegate( object sender, KeyEventArgs e ) {
				if ( e.KeyCode == Keys.Escape || e.KeyCode == Keys.Enter ) {
					e.Handled = e.SuppressKeyPress = true;

					if ( e.KeyCode == Keys.Escape ) {
						CancelAccessEdit();
					} else {
						CommitAccessChoice();
					}
				}
			};
			pathMenu.ShowImageMargin = false;
			pathMenu.Items.Add( copyItem );
			copyItem.ShortcutKeys = Keys.Control | Keys.C;
			copyItem.Click += delegate {
				CopyPath( (string)copyItem.Tag );
			};
			UpdateMetrics( 96 );
		}

		protected override void Dispose( bool disposing ) {

			if ( disposing )
				pathMenu.Dispose();
			base.Dispose( disposing );
		}

		protected override void SetSelectedCellCore(
			int columnIndex,
			int rowIndex,
			bool selected
		) {
			// CurrentCell remains the target for arrows, F2 and Delete.
			if ( !selected )
				base.SetSelectedCellCore( columnIndex, rowIndex, false );
		}

		private static bool IsPathCell( DataGridViewCell cell ) {
			return cell != null && ( cell.OwningColumn.Name == "Windows" || cell.OwningColumn.Name == "Mount" );
		}

		private void CopyPath( string path ) {
			if ( CopyPathRequested != null )
				CopyPathRequested( path );
		}

		private void ShowPathMenu( DataGridViewCell cell, Point location ) {

			if ( !Enabled || !IsPathCell( cell ) ) return;

			copyItem.Text = cell.OwningColumn.Name == "Windows" ? "Copy Windows path" : "Copy WSL path";
			// Capture the value when the menu opens. A folder refresh can replace its row.
			copyItem.Tag = (string)cell.Value;
			pathMenu.Show( this, location );
		}

		private void ShowCurrentPathMenu() {

			if ( !IsPathCell( CurrentCell ) ) return;

			Rectangle bounds = GetCellDisplayRectangle(
				CurrentCell.ColumnIndex,
				CurrentCell.RowIndex,
				true
			);
			ShowPathMenu( CurrentCell, new Point( bounds.Left, bounds.Bottom ) );

			if ( pathMenu.Visible )
				copyItem.Select();
		}

		protected override void WndProc( ref Message message ) {

			const int wmContextMenu = 0x007B;

			if ( message.Msg != wmContextMenu || message.WParam != Handle ) {
				base.WndProc( ref message );

				return;
			}

			if ( message.LParam == new IntPtr( -1 ) ) {
				ShowCurrentPathMenu();

				return;
			}
			int packed      = unchecked( (int)message.LParam.ToInt64() );
			Point location  = PointToClient( new Point(
				unchecked( (short)packed ),
				unchecked( (short)( packed >> 16 ) )
			) );
			HitTestInfo hit = HitTest( location.X, location.Y );

			if ( hit.Type == DataGridViewHitTestType.Cell )
				ShowPathMenu(
				Rows[hit.RowIndex].Cells[hit.ColumnIndex],
				location
			);
		}

		private void DrawAccessChoice( object sender, DrawItemEventArgs e ) {

			bool selected = ( e.State & DrawItemState.Selected ) != 0;
			Color back    = selected ? DefaultCellStyle.SelectionBackColor : access.BackColor;
			Color fore    = selected ? DefaultCellStyle.SelectionForeColor : access.ForeColor;

			if ( !access.Enabled )
				fore = darkMode ? AppTheme.DisabledText : SystemColors.GrayText;

			using ( var brush = new SolidBrush( back ) ) e.Graphics.FillRectangle( brush, e.Bounds );

			if ( e.Index >= 0 ) {
				var area = e.Bounds;
				area.Inflate( -2, 0 );
				TextRenderer.DrawText(
					e.Graphics,
					Convert.ToString( access.Items[e.Index] ),
					e.Font,
					area,
					fore,
					TextFormatFlags.Left
						| TextFormatFlags.VerticalCenter
						| TextFormatFlags.NoPadding
						| TextFormatFlags.NoPrefix
						| TextFormatFlags.SingleLine
						| TextFormatFlags.EndEllipsis
				);
			}

			if ( ( e.State & DrawItemState.Focus ) != 0 )
				ControlPaint.DrawFocusRectangle( e.Graphics, e.Bounds, fore, back );
		}

		private void AddText( string name, string title, int weight ) {

			var column = new DataGridViewTextBoxColumn {
				Name = name,
				HeaderText = title,
				SortMode = DataGridViewColumnSortMode.NotSortable
			};

			if ( weight > 0 ) {
				column.AutoSizeMode = DataGridViewAutoSizeColumnMode.Fill;
				column.FillWeight   = weight;
			}
			Columns.Add( column );
		}

		public void UpdateMetrics( int dpi ) {

			if ( Columns.Count < 5 ) return;

			int margin = Math.Max( 6, (int)Math.Ceiling( 8 * dpi / 96.0 ) );
			var inset  = new Padding( margin / 2, 0, margin / 2, 0 );
			ColumnHeadersDefaultCellStyle.Padding = inset;
			Columns["Windows"].DefaultCellStyle.Padding   = inset;
			Columns["Mount"].DefaultCellStyle.Padding     = inset;
			Columns["Effective"].DefaultCellStyle.Padding = inset;
			access.ItemHeight = Font.Height + Math.Max( 2, margin / 4 );
			int height = Math.Max( access.Height + margin, Font.Height + margin * 2 );
			RowTemplate.Height = height;

			foreach ( DataGridViewRow row in Rows )
				row.Height = height;
			Columns["Windows"].MinimumWidth = Columns["Mount"].MinimumWidth = margin * 4;
			Columns["Requested"].Width                                      = Math.Max(
				TextRenderer.MeasureText( "Requested access", Font ).Width,
				TextRenderer.MeasureText( "read-write", Font ).Width + SystemInformation.VerticalScrollBarWidth
			) + margin * 2;
			Columns["Effective"].Width                                      = Math.Max(
				TextRenderer.MeasureText( "Verified access", Font ).Width,
				TextRenderer.MeasureText( "Waiting to mount", Font ).Width
			) + margin * 2;
			Columns["Remove"].Width                                         = TextRenderer.MeasureText( "Remove", Font ).Width
				+ margin * 2;
			Columns["Remove"].DefaultCellStyle.Padding                      = new Padding(
				Math.Max( 2, margin / 4 ),
				1,
				Math.Max( 2, margin / 4 ),
				1
			);
			SetEditorBounds();
		}

		protected override void OnFontChanged( EventArgs e ) {

			base.OnFontChanged( e );

			if ( IsHandleCreated && access != null )
				using ( Graphics g = CreateGraphics() ) UpdateMetrics( (int)g.DpiX );
		}

		public void AddFolder(
			string windows,
			string mount,
			string requested,
			string effective
		) {

			int i = Rows.Add( windows, mount, requested, effective, "Remove" );
			Rows[i].Tag = mount;
			Rows[i].Cells["Windows"].ToolTipText   = windows;
			Rows[i].Cells["Mount"].ToolTipText     = mount;
			Rows[i].Cells["Requested"].ToolTipText = "Choose requested access for " + windows + " (F2)";
			Rows[i].Cells["Remove"].ToolTipText    = "Remove folder (Delete)";
		}

		public void BeginAccessEdit( int index ) {

			if ( index < 0 || index >= Rows.Count ) return;

			if ( editing != null )
				CancelAccessEdit();
			editing     = Rows[index];
			CurrentCell = editing.Cells["Requested"];
			access.SelectedItem   = editing.Cells["Requested"].Value;
			access.AccessibleName = "Requested access for " + editing.Cells["Windows"].Value;
			SetEditorBounds();
			access.BringToFront();
			access.Focus();

			if ( access.Visible )
				access.DroppedDown = true;
		}

		private void SetEditorBounds() {

			if ( editing == null ) return;

			int column       = Columns["Requested"].Index;
			Rectangle bounds = AccessBounds( GetCellDisplayRectangle( column, editing.Index, false ) );

			if ( bounds.Width < 10 || !GetCellDisplayRectangle( column, editing.Index, true ).Contains( bounds ) ) {
				access.Visible = false;

				return;
			}
			access.Bounds  = bounds;
			access.Visible = true;
		}

		private void EndAccessEdit( bool focusGrid ) {

			if ( editing == null ) return;

			editing = null;
			access.DroppedDown = false;
			access.Hide();

			if ( focusGrid )
				Focus();
		}

		public void CancelAccessEdit() {
			EndAccessEdit( true );
		}

		private void CommitAccessChoice() {

			if ( editing == null ) return;

			string oldAccess = (string)editing.Cells["Requested"].Value;
			string choice    = (string)access.SelectedItem;
			var change       = new FolderActionEventArgs( editing, choice );
			EndAccessEdit( true );

			if ( choice != null && choice != oldAccess && AccessChanged != null )
				AccessChanged( this, change );
		}

		protected override bool ProcessCmdKey( ref Message msg, Keys keyData ) {

			if ( editing == null && ( keyData == ( Keys.Shift | Keys.F10 ) || keyData == Keys.Apps ) ) {
				ShowCurrentPathMenu();

				return true;
			}

			if ( editing == null && keyData == ( Keys.Control | Keys.C ) && IsPathCell( CurrentCell ) ) {
				CopyPath( (string)CurrentCell.Value );

				return true;
			}

			if ( editing != null && keyData == Keys.Escape ) {
				CancelAccessEdit();

				return true;
			}

			if ( editing != null && keyData == Keys.Enter ) {
				CommitAccessChoice();

				return true;
			}

			if ( editing == null
				&& CurrentRow != null
				&& ( keyData == Keys.F2
					|| keyData == Keys.Enter
					|| ( ( keyData == Keys.Space || keyData == ( Keys.Alt | Keys.Down ) )
						&& CurrentCell.OwningColumn.Name == "Requested" ) ) ) {
				if ( keyData == Keys.Enter && CurrentCell.OwningColumn.Name == "Remove" ) {
					if ( hotRow == CurrentRow.Index )
						RequestRemoval( CurrentRow.Index );
				} else {
					BeginAccessEdit( CurrentRow.Index );
				}

				return true;
			}

			if ( editing == null && CurrentRow != null && keyData == Keys.Delete ) {
				if ( ( msg.LParam.ToInt64() & ( 1L << 30 ) ) == 0 )
					RequestRemoval( CurrentRow.Index );

				return true;
			}

			return base.ProcessCmdKey( ref msg, keyData );
		}

		internal void RequestRemoval( int index ) {
			if ( RemoveRequested != null )
				RemoveRequested(
				this,
				new FolderActionEventArgs( Rows[index], null )
			);
		}

		protected override void OnCellContentClick( DataGridViewCellEventArgs e ) {

			base.OnCellContentClick( e );

			if ( e.RowIndex < 0 || e.ColumnIndex < 0 ) return;

			string col = Columns[e.ColumnIndex].Name;

			if ( col == "Remove" && e.RowIndex == hotRow )
				RequestRemoval( e.RowIndex );
		}

		protected override void OnCellMouseDown( DataGridViewCellMouseEventArgs e ) {

			base.OnCellMouseDown( e );
			pressedSelector = e.Button == MouseButtons.Left
				&& e.RowIndex >= 0
				&& e.ColumnIndex == Columns["Requested"].Index
				? Rows[e.RowIndex]
				: null;
		}

		protected override void OnCellMouseUp( DataGridViewCellMouseEventArgs e ) {

			base.OnCellMouseUp( e );
			var pressed = pressedSelector;
			pressedSelector = null;

			if ( e.Button == MouseButtons.Left
				&& e.RowIndex >= 0
				&& e.ColumnIndex == Columns["Requested"].Index
				&& pressed == Rows[e.RowIndex] ) {
				BeginAccessEdit( e.RowIndex );
			}
		}

		protected override void OnCurrentCellChanged( EventArgs e ) {

			base.OnCurrentCellChanged( e );

			if ( editing != null && CurrentCell != editing.Cells["Requested"] )
				EndAccessEdit( false );
		}

		private void SetHotRow( int index ) {

			if ( index == hotRow ) return;

			int old = hotRow;
			hotRow = index;

			if ( old >= 0 && old < Rows.Count )
				InvalidateRow( old );

			if ( index >= 0 && index < Rows.Count )
				InvalidateRow( index );
		}

		protected override void OnCellMouseEnter( DataGridViewCellEventArgs e ) {

			base.OnCellMouseEnter( e );
			SetHotRow( e.RowIndex );
		}

		protected override void OnCellMouseLeave( DataGridViewCellEventArgs e ) {

			base.OnCellMouseLeave( e );
			SetHotRow( -1 );
		}

		protected override void OnMouseLeave( EventArgs e ) {

			base.OnMouseLeave( e );
			SetHotRow( -1 );
		}

		protected override void OnScroll( ScrollEventArgs e ) {

			base.OnScroll( e );
			Point pointer = PointToClient( MousePosition );
			SetHotRow( HitTest( pointer.X, pointer.Y ).RowIndex );
			SetEditorBounds();
		}

		protected override void OnResize( EventArgs e ) {

			base.OnResize( e );
			SetEditorBounds();
		}

		protected override void OnCellPainting( DataGridViewCellPaintingEventArgs e ) {

			if ( e.RowIndex >= 0 && e.ColumnIndex == Columns["Remove"].Index && e.RowIndex != hotRow ) {
				e.Paint(
					e.ClipBounds,
					DataGridViewPaintParts.Background
						| DataGridViewPaintParts.SelectionBackground
						| DataGridViewPaintParts.Border
				);
				e.Handled = true;
			}
			base.OnCellPainting( e );
		}
	}
}
