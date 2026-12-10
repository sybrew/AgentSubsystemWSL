// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace AgentsWSL {
	public static class WindowsProcessors {
		[DllImport( "kernel32.dll" )]
		private static extern uint GetActiveProcessorCount( ushort group );

		public static int Count {
			get {
				// WSL uses logical processors from every Windows processor group.
				return (int)GetActiveProcessorCount( ushort.MaxValue );
			}
		}
	}

	public sealed class ResourceSample {
		public double Time { get; set; }

		public double? CpuPercent { get; set; }

		public double? MemoryUsedPercent { get; set; }

		public double? PsiSomePercent { get; set; }

		public double? PsiFullPercent { get; set; }

		public double? MemoryUsedBytes { get; set; }

		public double? MemoryTotalBytes { get; set; }

		public double? DiskRead { get; set; }

		public double? DiskWrite { get; set; }

		public double? NetRx { get; set; }

		public double? NetTx { get; set; }
	}

	// Both charts share a 60-second horizontal scale, even while the first minute fills.
	public sealed class ResourceChartPair : Panel {
		public ResourceHistoryChart Memory { get; private set; }

		public ResourceHistoryChart Throughput { get; private set; }

		public ResourceChartPair() {

			Margin     = Padding.Empty;
			Memory     = new ResourceHistoryChart( false );
			Throughput = new ResourceHistoryChart( true );
			Controls.AddRange( new Control[] { Memory, Throughput } );
		}

		private int Gap {
			get { return Math.Max( 6, Font.Height * 3 / 4 ); }
		}

		private bool SideBySide( int width ) {
			return width >= 2 * Memory.TwoColumnWidth + Gap;
		}

		public override Size GetPreferredSize( Size proposed ) {

			int width = proposed.Width > 0 && proposed.Width < 32000 ? proposed.Width : ClientSize.Width;

			if ( Memory == null )
				return new Size( width, 0 );

			bool paired = SideBySide( width );
			int height  = Memory.HeightForWidth( paired ? ( width - Gap ) / 2 : width );

			return new Size( width, paired ? height : 2 * height + Gap );
		}

		protected override void OnLayout( LayoutEventArgs e ) {

			base.OnLayout( e );

			if ( Memory == null || Throughput == null ) return;

			int w = ClientSize.Width, h = ClientSize.Height;

			if ( SideBySide( w ) ) {
				int left = ( w - Gap ) / 2;
				Memory.SetBounds( 0, 0, left, h );
				Throughput.SetBounds( left + Gap, 0, w - left - Gap, h );
			} else {
				int available = Math.Max( 0, h - Gap );
				int top       = available / 2;
				Memory.SetBounds( 0, 0, w, top );
				Throughput.SetBounds( 0, top + Gap, w, available - top );
			}
		}

		public void SetHistory( double now, ResourceSample[] samples, string message ) {

			Memory.SetHistory( now, samples, message );
			Throughput.SetHistory( now, samples, message );
		}
	}

	public sealed class ResourceHistoryChart : Control {
		private readonly bool rates;
		private readonly string[] labels;
		private readonly Func<ResourceSample, double?>[] readers;
		private static readonly Color[] DarkInk = {
			Color.FromArgb( 110, 202, 249 ),
			Color.FromArgb( 242, 174, 85 ),
			Color.FromArgb( 175, 151, 244 ),
			Color.FromArgb( 111, 209, 157 )
		};
		private static readonly Color[] LightInk = {
			Color.FromArgb( 0, 96, 153 ),
			Color.FromArgb( 158, 74, 0 ),
			Color.FromArgb( 103, 65, 167 ),
			Color.FromArgb( 0, 110, 69 )
		};
		private static readonly DashStyle[] Styles = {
			DashStyle.Solid,
			DashStyle.Dash,
			DashStyle.Dot,
			DashStyle.DashDot
		};
		private static readonly string[] ByteUnits = { "B", "KiB", "MiB", "GiB", "TiB" };
		private const TextFormatFlags Flags        = TextFormatFlags.NoPadding
			| TextFormatFlags.NoPrefix
			| TextFormatFlags.SingleLine
			| TextFormatFlags.VerticalCenter
			| TextFormatFlags.EndEllipsis;
		private ResourceSample[] history           = new ResourceSample[0];
		private double end;
		private string empty = "Waiting for samples";
		private string scope;
		private readonly string[] readings = new string[4];
		private double maximum             = 100;

		// Below this width, stack the legend so that names and rates remain readable.
		internal int TwoColumnWidth {
			get { return 21 * Font.Height; }
		}

		internal int HeightForWidth( int width ) {
			return Font.Height * ( width >= TwoColumnWidth ? 13 : 16 );
		}

		public ResourceHistoryChart( bool throughput ) {

			rates = throughput;
			SetStyle(
				ControlStyles.UserPaint
					| ControlStyles.AllPaintingInWmPaint
					| ControlStyles.OptimizedDoubleBuffer
					| ControlStyles.ResizeRedraw
					| ControlStyles.Selectable,
				true
			);
			TabStop        = true;
			AccessibleRole = AccessibleRole.Graphic;
			Name           = rates ? "ThroughputHistory" : "MemoryHistory";
			AccessibleName = rates ? "Disk and network throughput" : "CPU and memory pressure";
			labels         = rates ? new[] { "Receive", "Send", "Disk read", "Disk write" }
								   : new[] { "CPU", "RAM used", "Some stalls", "Full stalls" };
			readers = rates
				? new Func<ResourceSample, double?>[] { s => s.NetRx, s => s.NetTx, s => s.DiskRead, s => s.DiskWrite }
				: new Func<ResourceSample, double?>[] {
					s => s.CpuPercent,
					s => s.MemoryUsedPercent,
					s => s.PsiSomePercent,
					s => s.PsiFullPercent
				};
			SetHistory( 0, history, empty );
		}

		private static bool Valid( double? value ) {
			return value.HasValue
				&& !double.IsNaN( value.Value )
				&& !double.IsInfinity( value.Value )
				&& value.Value >= 0;
		}

		private static string Bytes( double value, bool rate ) {

			if ( rate && value > 0 && value < 1 )
				return "<1 B/s";

			int n = 0;

			while ( value >= 1024 && n < ByteUnits.Length - 1 ) {
				value /= 1024;
				n++;
			}

			return value.ToString(
				n == 0 ? "0" : "0.#",
				CultureInfo.CurrentCulture
			) + " " + ByteUnits[n] + ( rate ? "/s" : "" );
		}

		private static double RateCeiling( double value ) {

			if ( value <= 1 )
				return 1;

			double unit = 1;

			while ( value / unit >= 1024 )
				unit *= 1024;
			double step     = Math.Pow( 10, Math.Floor( Math.Log10( value / unit ) ) );
			double mantissa = value / ( unit * step );
			double nice     = mantissa <= 1 ? 1 : mantissa <= 2 ? 2
					: mantissa <= 5                             ? 5
																: 10;
			double ceiling = Math.Min( 1024, nice * step ) * unit;

			return double.IsInfinity( ceiling ) ? value : ceiling;
		}

		private string ReadingText( double? value ) {

			if ( !Valid( value ) )
				return "\u2014";

			if ( rates )
				return Bytes( value.Value, true );

			if ( value.Value > 0 && value.Value < 0.1 )
				return "<" + 0.1.ToString( "0.0", CultureInfo.CurrentCulture ) + "%";

			return value.Value.ToString( "0.#", CultureInfo.CurrentCulture ) + "%";
		}

		public void SetHistory( double now, ResourceSample[] samples, string status ) {

			end     = now;
			history = samples ?? new ResourceSample[0];
			empty   = status ?? String.Empty;
			ResourceSample latest = null;
			double peak           = 0;
			bool hasValue         = false;

			foreach ( ResourceSample sample in history ) {
				if ( !InWindow( sample ) ) continue;

				if ( latest == null || sample.Time >= latest.Time )
					latest = sample;

				foreach ( var read in readers ) {
					double? v = read( sample );

					if ( Valid( v ) ) {
						hasValue = true;
						peak     = Math.Max( peak, v.Value );
					}
				}
			}
			maximum = rates ? RateCeiling( peak ) : 100;

			if ( hasValue ) {
				empty = String.Empty;
			} else if ( String.IsNullOrEmpty( empty ) ) {
				empty = history.Length <= 1 ? "Waiting for samples" : "Counters unavailable";
			}
			bool fresh = latest != null && latest.Time >= end - 2.5;
			scope = rates ? "Root disk and network in agents" : "WSL 2 virtual machine";

			if ( !rates && fresh && Valid( latest.MemoryUsedBytes ) && Valid( latest.MemoryTotalBytes ) )
				scope += "  \u00b7  "
					+ Bytes( latest.MemoryUsedBytes.Value, false )
					+ " / "
					+ Bytes( latest.MemoryTotalBytes.Value, false );
			string[] legend = new string[labels.Length];

			for ( int i = 0; i < labels.Length; i++ ) {
				double? value = fresh ? readers[i]( latest ) : null;
				readings[i] = ReadingText( value );
				legend[i]   = labels[i] + "  " + readings[i];
			}
			AccessibleDescription = scope
				+ ". Last 60 seconds. "
				+ String.Join( ", ", legend )
				+ ". "
				+ empty
				+ ( rates
					? ""
					: " Memory pressure is the share of time some or all active tasks waited for memory." );
			Invalidate();
		}

		private bool InWindow( ResourceSample sample ) {
			return sample != null && sample.Time >= end - 60 && sample.Time <= end;
		}

		protected override void OnGotFocus( EventArgs e ) {

			base.OnGotFocus( e );
			Invalidate();
		}

		protected override void OnLostFocus( EventArgs e ) {

			base.OnLostFocus( e );
			Invalidate();
		}

		protected override void OnPaint( PaintEventArgs e ) {

			base.OnPaint( e );
			Graphics g = e.Graphics;
			bool high  = SystemInformation.HighContrast;
			bool dark  = BackColor.GetBrightness() < 0.45f;
			Color face = high ? SystemColors.Window : dark ? Color.FromArgb( 40, 40, 40 )
																: Color.White;
			Color ink       = high ? SystemColors.WindowText : ForeColor;
			Color secondary = high ? ink : dark ? Color.FromArgb( 202, 202, 202 )
												: Color.FromArgb( 83, 83, 83 );
			Color edge = high ? ink : dark ? Color.FromArgb( 81, 81, 81 )
												: Color.FromArgb( 199, 199, 199 );
			Color grid = high ? SystemColors.GrayText : dark ? Color.FromArgb( 64, 64, 64 )
																  : Color.FromArgb( 226, 226, 226 );
			g.Clear( face );
			int w = ClientSize.Width, h = ClientSize.Height, line = Font.Height, pad = Math.Max( 6, line * 3 / 4 );

			if ( w < pad * 4 || h < line * 8 ) return;

			using ( Pen border = new Pen( edge ) ) g.DrawRectangle( border, 0, 0, w - 1, h - 1 );

			using ( Font title = new Font( Font, Font.Style | FontStyle.Bold ) ) {
				TextRenderer.DrawText(
					g,
					AccessibleName,
					title,
					new Rectangle( pad, pad, w - 2 * pad, line + 2 ),
					ink,
					Flags
				);
			}
			TextRenderer.DrawText(
				g,
				scope,
				Font,
				new Rectangle( pad, pad + line + 2, w - 2 * pad, line + 2 ),
				secondary,
				Flags
			);
			int columns   = w >= TwoColumnWidth ? 2 : 1;
			int rowHeight = line + Math.Max( 2, line / 4 );
			int legendY   = h - pad - ( labels.Length / columns ) * rowHeight;
			// Both plots use the same fixed gutter, even when throughput changes
			// unit. This keeps corresponding samples at the same relative x position.
			string top     = rates ? Bytes( maximum, true ) : "100%";
			int axis       = TextRenderer.MeasureText(
				g,
				"1000 MiB/s",
				Font,
				Size.Empty,
				TextFormatFlags.NoPadding
			).Width;
			Rectangle plot = Rectangle.FromLTRB(
				pad + axis + pad / 2,
				pad + 3 * line,
				w - pad - 1,
				legendY - line - pad
			);

			if ( plot.Width <= 1 || plot.Height <= 1 ) return;

			using ( Pen rule = new Pen( grid ) ) {
				for ( int j = 0; j <= 2; j++ ) {
					int row = plot.Top + j * plot.Height / 2;
					g.DrawLine( rule, plot.Left, row, plot.Right, row );
				}
			}
			TextRenderer.DrawText(
				g,
				top,
				Font,
				new Rectangle( pad, plot.Top - line / 2, axis, line + 1 ),
				secondary,
				Flags | TextFormatFlags.Right
			);
			TextRenderer.DrawText(
				g,
				"0",
				Font,
				new Rectangle( pad, plot.Bottom - line / 2, axis, line + 1 ),
				secondary,
				Flags | TextFormatFlags.Right
			);
			TextRenderer.DrawText(
				g,
				"60 s ago",
				Font,
				new Rectangle( plot.Left, plot.Bottom + 2, plot.Width, line ),
				secondary,
				Flags
			);
			TextRenderer.DrawText(
				g,
				"Now",
				Font,
				new Rectangle( plot.Left, plot.Bottom + 2, plot.Width, line ),
				secondary,
				Flags | TextFormatFlags.Right
			);

			int gutter = pad;
			int cell   = ( w - 2 * pad - ( columns - 1 ) * gutter ) / columns;
			int swatch = line;

			for ( int i = 0; i < labels.Length; i++ ) {
				Color color = high ? SystemColors.WindowText : ( dark ? DarkInk[i] : LightInk[i] );

				using ( Pen pen = new Pen( color, Math.Max( 1.5f, line * 0.13f ) ) ) {
					pen.DashStyle = Styles[i];
					pen.DashCap   = DashCap.Round;
					DrawTrace( g, plot, pen, i );
					Rectangle bounds = new Rectangle( pad + ( i % columns ) * ( cell + gutter ),
						legendY + ( i / columns ) * rowHeight,
						cell,
						rowHeight );
					DrawLegendItem( g, bounds, pen, ink, i, swatch, pad / 2 );
				}
			}

			if ( !String.IsNullOrEmpty( empty ) )
				TextRenderer.DrawText(
				g,
				empty,
				Font,
				plot,
				secondary,
				TextFormatFlags.HorizontalCenter
					| TextFormatFlags.VerticalCenter
					| TextFormatFlags.WordBreak
					| TextFormatFlags.NoPrefix
			);

			if ( Focused && ShowFocusCues )
				ControlPaint.DrawFocusRectangle(
				g,
				new Rectangle( 2, 2, w - 4, h - 4 ),
				ink,
				face
			);
		}

		private void DrawLegendItem(
			Graphics g,
			Rectangle bounds,
			Pen pen,
			Color ink,
			int index,
			int swatch,
			int gap
		) {

			int center = bounds.Top + bounds.Height / 2;
			g.DrawLine( pen, bounds.Left, center, bounds.Left + swatch, center );
			int nameX       = bounds.Left + swatch + gap;
			int valueWidth  = TextRenderer.MeasureText(
				g,
				readings[index],
				Font,
				Size.Empty,
				TextFormatFlags.NoPadding
			).Width;
			int valueX      = Math.Max( nameX, bounds.Right - valueWidth );
			Rectangle name  = Rectangle.FromLTRB(
				nameX,
				bounds.Top,
				Math.Max( nameX, valueX - gap ),
				bounds.Bottom
			);
			Rectangle value = Rectangle.FromLTRB(
				valueX,
				bounds.Top,
				bounds.Right,
				bounds.Bottom
			);
			TextRenderer.DrawText( g, labels[index], Font, name, ink, Flags );
			TextRenderer.DrawText(
				g,
				readings[index],
				Font,
				value,
				ink,
				Flags | TextFormatFlags.Right
			);
		}

		private void DrawTrace( Graphics g, Rectangle plot, Pen pen, int index ) {

			var state = g.Save();

			try {
				g.SetClip(
					new Rectangle(
						plot.Left - 1,
						plot.Top - 1,
						plot.Width + 3,
						plot.Height + 3
					),
					CombineMode.Intersect
				);
				g.SmoothingMode = SmoothingMode.AntiAlias;
				PointF? last    = null;
				double previous = 0;

				foreach ( ResourceSample sample in history ) {
					if ( !InWindow( sample ) ) {
						last = null;
						continue;
					}
					double? value = readers[index]( sample );

					if ( !Valid( value ) ) {
						last = null;
						continue;
					}
					PointF point = new PointF( plot.Right - (float)( ( end - sample.Time ) * plot.Width / 60.0 ),
						plot.Bottom - (float)( Math.Min( maximum, value.Value ) / maximum * plot.Height ) );

					if ( last.HasValue && sample.Time > previous && sample.Time - previous <= 2.5 ) {
						g.DrawLine( pen, last.Value, point );
					} else {
						g.DrawEllipse( pen, point.X - 0.6f, point.Y - 0.6f, 1.2f, 1.2f );
					}
					last     = point;
					previous = sample.Time;
				}
			} finally {
				g.Restore( state );
			}
		}
	}
}
