// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace AgentsWSL {
	// Keep a single line in the form layout even when no status is available.
	public sealed class StatusRow : Panel {
		private readonly ToolTip tips = new ToolTip { ShowAlways = true, AutoPopDelay = 15000 };
		private readonly StatusItem vm;
		private readonly StatusItem folder;
		private readonly StatusItem resource;
		private readonly StatusItem action;
		private readonly Timer copyTimer = new Timer { Interval = 3000 };
		private string actionText   = String.Empty;
		private string actionDetail = String.Empty;
		private string actionKind   = "Info";
		private string downloadText = String.Empty;

		public StatusRow() {

			Name           = "StatusRow";
			AccessibleName = "Status";
			AccessibleRole = AccessibleRole.StatusBar;
			Margin         = Padding.Empty;
			AutoSize       = true;
			AutoSizeMode   = AutoSizeMode.GrowAndShrink;
			vm             = new StatusItem( Indicator.Vm, tips, 0 );
			folder         = new StatusItem( Indicator.Folder, tips, 1 );
			resource       = new StatusItem( Indicator.Resource, tips, 2 );
			action         = new StatusItem( Indicator.Action, tips, 1 );
			Controls.AddRange( new Control[] { vm, folder, resource, action } );
			copyTimer.Tick += delegate {
				copyTimer.Stop();
				RefreshAction();
			};
		}

		public string VmText {
			get { return vm.Text; }
		}

		public string FolderText {
			get { return folder.Text; }
		}

		public string ResourceText {
			get { return resource.Text; }
		}

		public string ActionText {
			get { return action.Text; }
		}

		public void SetVm( string text, string detail, string kind ) {
			UpdateItem( vm, text, detail, kind );
		}

		public void SetFolder( string text, string detail, string kind ) {
			UpdateItem( folder, text, detail, kind );
		}

		public void SetResource( string text, string detail, string kind ) {
			UpdateItem( resource, text, detail, kind );
		}

		public void SetAction( string text, string detail, string kind ) {

			// A refresh can report the same underlying action while a receipt is visible.
			if ( actionText == text && actionDetail == detail && actionKind == kind ) return;

			copyTimer.Stop();
			actionText   = text;
			actionDetail = detail;
			actionKind   = kind;
			RefreshAction();
		}

		public void SetDownloadProgress( string text ) {

			if ( downloadText == text ) return;
			downloadText = text;

			if ( !copyTimer.Enabled && String.IsNullOrEmpty( actionText ) )
				RefreshAction();
		}

		private void RefreshAction() {

			if ( String.IsNullOrEmpty( actionText ) && !String.IsNullOrEmpty( downloadText ) ) {
				UpdateItem( action, downloadText, downloadText, "Busy" );
			} else {
				UpdateItem( action, actionText, actionDetail, actionKind );
			}
		}

		public void ShowCopyFeedback( string text ) {

			copyTimer.Stop();
			UpdateItem( action, text, text, "Ready" );
			copyTimer.Start();
		}

		private void UpdateItem(
			StatusItem item,
			string text,
			string detail,
			string kind
		) {

			if ( !item.SetStatus( text, detail, kind ) ) return;

			SuspendLayout();

			try {
				bool showAction = action.Text.Length != 0;
				vm.Visible = vm.Text.Length != 0;
				action.Visible = showAction;
				folder.Visible = !showAction && folder.Text.Length != 0;
				resource.Visible = !showAction && resource.Text.Length != 0;
			} finally {
				ResumeLayout( false );
			}
			PerformLayout();
			item.NotifyStatusChanged();
		}

		public override Size GetPreferredSize( Size proposed ) {

			// Text length must never change the tab viewport or its scrollbars.
			int height = Font.Height + Math.Max( 6, Font.Height / 2 ) + Padding.Vertical;

			return new Size( Padding.Horizontal + 1, height );
		}

		protected override void OnSystemColorsChanged( EventArgs e ) {

			base.OnSystemColorsChanged( e );
			PerformLayout();
			Invalidate( true );
		}

		protected override void OnLayout( LayoutEventArgs e ) {

			base.OnLayout( e );

			if ( action == null ) return;

			Rectangle area = DisplayRectangle;
			int inset      = Math.Min( Math.Max( 2, Font.Height / 4 ), area.Width / 2 );
			area.Inflate( -inset, 0 );

			if ( vm.Text.Length != 0 ) {
				int width = Math.Min(
					vm.GetPreferredSize( area.Size ).Width,
					area.Width / 2
				);
				vm.SetBounds( area.X, area.Y, width, area.Height );
				int used = Math.Min( area.Width, width + inset );
				area.X += used;
				area.Width -= used;
			}

			if ( action.Text.Length != 0 ) {
				action.Bounds = area;

				return;
			}
			int gap   = folder.Text.Length != 0 && resource.Text.Length != 0 ? inset : 0;
			int space = Math.Max( 0, area.Width - gap );

			if ( folder.Text.Length != 0 ) {
				int reserve = resource.Text.Length == 0 ? 0 : Math.Min( area.Height, space / 2 );
				int width   = Math.Min(
					folder.GetPreferredSize( area.Size ).Width,
					space - reserve
				);
				folder.SetBounds( area.X, area.Y, width, area.Height );
				area.X += width + gap;
				space -= width;
			}

			if ( resource.Text.Length != 0 )
				resource.SetBounds(
					area.X,
					area.Y,
					Math.Min( resource.GetPreferredSize( area.Size ).Width, space ),
					area.Height
				);
		}

		protected override void Dispose( bool disposing ) {

			if ( disposing ) {
				copyTimer.Dispose();
				tips.Dispose();
			}
			base.Dispose( disposing );
		}

		private enum Indicator { Vm,
			Folder,
			Resource,
			Action }

		private sealed class StatusItem : Control {
			private readonly ToolTip tips;
			private readonly Indicator indicator;
			private string kind        = "Info";
			private string explanation = String.Empty;

			public StatusItem( Indicator indicator, ToolTip tips, int tabIndex ) {

				this.tips      = tips;
				this.indicator = indicator;
				Name           = indicator + "Status";
				AccessibleRole = AccessibleRole.StaticText;
				TabIndex       = tabIndex;
				TabStop        = true;
				Visible        = false;
				SetStyle(
					ControlStyles.Selectable
						| ControlStyles.UserPaint
						| ControlStyles.ResizeRedraw
						| ControlStyles.OptimizedDoubleBuffer
						| ControlStyles.AllPaintingInWmPaint,
					true
				);
			}

			public bool SetStatus( string text, string detail, string kind ) {

				text   = ( text ?? String.Empty ).Trim();
				detail = ( detail ?? String.Empty ).Trim();
				string caption = text.Replace( "\r\n", " " ).Replace( '\r', ' ' ).Replace( '\n', ' ' );
				string tooltip = detail.Length == 0 || detail == text ? text : text + Environment.NewLine + detail;

				if ( Text == caption && this.kind == kind && explanation == tooltip )
					return false;

				this.kind = kind;
				explanation    = tooltip;
				Text           = caption;
				AccessibleName = caption;
				AccessibleDescription = detail;
				tips.SetToolTip( this, tooltip );
				Invalidate();

				return true;
			}

			public void NotifyStatusChanged() {
				if ( IsHandleCreated && Visible )
					AccessibilityNotifyClients( AccessibleEvents.NameChange, -1 );
			}

			private void ShowExplanation() {
				if ( Visible && explanation.Length != 0 )
					tips.Show( explanation, this, 0, -Font.Height, tips.AutoPopDelay );
			}

			protected override void OnGotFocus( EventArgs e ) {

				base.OnGotFocus( e );

				if ( ShowFocusCues )
					ShowExplanation();
				Invalidate();
			}

			protected override void OnLostFocus( EventArgs e ) {

				base.OnLostFocus( e );

				if ( !Disposing && !IsDisposed )
					tips.Hide( this );
				Invalidate();
			}

			protected override void OnKeyDown( KeyEventArgs e ) {
				if ( e.KeyCode == Keys.F1 ) {
					ShowExplanation();
					e.Handled = true;
				} else {
					base.OnKeyDown( e );
				}
			}

			private bool ShowCaption {
				get { return indicator == Indicator.Action || kind != "Ready" || SystemInformation.HighContrast; }
			}

			public override Size GetPreferredSize( Size proposed ) {

				int size  = Font.Height + Math.Max( 6, Font.Height / 2 );
				int label = ShowCaption ? TextRenderer.MeasureText(
					Text,
					Font,
					Size.Empty,
					TextFormatFlags.NoPadding
				).Width + size / 4 : 0;

				return new Size( size + label, size );
			}

			private Color IconColor {
				get {
					if ( SystemInformation.HighContrast )
						return ForeColor;

					bool dark = BackColor.GetBrightness() < 0.5f;

					if ( kind == "Ready" )
						return dark
						? Color.FromArgb( 52, 168, 83 )
						: Color.FromArgb( 24, 128, 56 );

					if ( kind == "Error" || kind == "Warning" )
						return dark
						? Color.FromArgb( 234, 67, 53 )
						: Color.FromArgb( 179, 38, 30 );

					return dark ? Color.FromArgb( 66, 133, 244 ) : Color.FromArgb( 24, 90, 188 );
				}
			}

			private void DrawIcon( Graphics graphics, Rectangle bounds ) {

				var previous = graphics.Save();

				try {
					graphics.SmoothingMode = SmoothingMode.AntiAlias;
					graphics.TranslateTransform( bounds.X, bounds.Y );
					graphics.ScaleTransform( bounds.Width / 18f, bounds.Height / 18f );

					using ( var pen = new Pen( IconColor, 1.8f ) ) using ( var fill = new SolidBrush( IconColor ) ) {
						pen.LineJoin = LineJoin.Round;

						if ( indicator == Indicator.Vm ) {
							graphics.DrawRectangle( pen, 1.5f, 2.5f, 15, 10.5f );
							graphics.DrawLine( pen, 9, 13, 9, 16 );
							graphics.DrawLine( pen, 5, 16, 13, 16 );

							if ( kind == "Ready" ) {
								graphics.DrawLines(
									pen,
									new[] { new Point( 5, 7 ), new Point( 8, 10 ), new Point( 13, 5 ) }
								);
							} else if ( kind == "Error" ) {
								graphics.DrawLine( pen, 5, 8, 13, 8 );
							} else {
								for ( int x = 5; x <= 11; x += 3 )
									graphics.FillEllipse( fill, x, 7, 2, 2 );
							}
						} else if ( indicator == Indicator.Folder ) {
							graphics.DrawBezier( pen, 1, 9, 6, 1, 12, 1, 17, 9 );
							graphics.DrawBezier( pen, 1, 9, 6, 17, 12, 17, 17, 9 );
							graphics.FillEllipse( fill, 6.5f, 6.5f, 5, 5 );
						} else if ( indicator == Indicator.Resource ) {
							graphics.DrawLines(
								pen,
								new[] { new Point( 2, 2 ), new Point( 2, 15 ), new Point( 17, 15 ) }
							);
							graphics.DrawLines(
								pen,
								new[] {
									new Point( 4, 11 ),
									new Point( 8, 7 ),
									new Point( 11, 9 ),
									new Point( 16, 3 )
								}
							);
						} else if ( kind == "Ready" ) {
							graphics.DrawLines(
								pen,
								new[] { new Point( 2, 9 ), new Point( 7, 14 ), new Point( 16, 4 ) }
							);
						} else {
							graphics.DrawEllipse( pen, 2, 2, 14, 14 );

							if ( kind == "Busy" ) {
								graphics.DrawLines(
									pen,
									new[] { new Point( 9, 4 ), new Point( 9, 9 ), new Point( 13, 11 ) }
								);
							} else if ( kind == "Error" || kind == "Warning" ) {
								graphics.DrawLine( pen, 9, 5, 9, 10 );
								graphics.FillEllipse( fill, 8, 12, 2, 2 );
							} else {
								graphics.FillEllipse( fill, 8, 5, 2, 2 );
								graphics.DrawLine( pen, 9, 8, 9, 13 );
							}
						}
					}
				} finally {
					graphics.Restore( previous );
				}
			}

			protected override void OnPaint( PaintEventArgs e ) {

				base.OnPaint( e );

				if ( Text.Length == 0 || Width <= 0 || Height <= 0 ) return;

				int size = Math.Min( Font.Height, Math.Min( Width, Height ) );
				int slot = Math.Min( Width, Height );
				DrawIcon(
					e.Graphics,
					new Rectangle( ( slot - size ) / 2, ( Height - size ) / 2, size, size )
				);
				int textLeft = slot + slot / 4;

				if ( ShowCaption && Width > textLeft ) {
					var bounds = new Rectangle( textLeft, 0, Width - textLeft, Height );
					TextRenderer.DrawText(
						e.Graphics,
						Text,
						Font,
						bounds,
						ForeColor,
						TextFormatFlags.NoPadding
							| TextFormatFlags.NoPrefix
							| TextFormatFlags.SingleLine
							| TextFormatFlags.VerticalCenter
							| TextFormatFlags.EndEllipsis
					);
				}

				if ( Focused && ShowFocusCues )
					ControlPaint.DrawFocusRectangle(
					e.Graphics,
					ClientRectangle,
					ForeColor,
					BackColor
				);
			}
		}
	}
}
