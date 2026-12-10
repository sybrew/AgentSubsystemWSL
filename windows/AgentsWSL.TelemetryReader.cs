// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

using System;
using System.Collections.Generic;
using System.Diagnostics;

namespace AgentsWSL {
	public sealed class TelemetryLine {
		public readonly double Received;
		public readonly string Text;

		internal TelemetryLine( string text ) {

			Received = Stopwatch.GetTimestamp() / (double)Stopwatch.Frequency;
			Text     = text;
		}
	}

	// Keep draining WSL's pipe even when the Windows message pump is busy.
	// Both the arrival timestamp and the UI's chart clock are Windows QPC.
	public sealed class TelemetryReader {
		private readonly Queue<TelemetryLine> lines = new Queue<TelemetryLine>();
		private bool closed;

		public TelemetryReader( Process process ) {

			process.OutputDataReceived += Receive;
			process.BeginOutputReadLine();
		}

		private void Receive( object sender, DataReceivedEventArgs args ) {
			lock ( lines ) {
				if ( args.Data == null ) {
					closed = true;

					return;
				}

				if ( lines.Count >= 61 )
					lines.Dequeue();
				lines.Enqueue( new TelemetryLine( args.Data ) );
			}
		}

		public bool Closed {
			get {
				lock ( lines ) {
					return closed;
				}
			}
		}

		public TelemetryLine[] Drain() {
			lock ( lines ) {
				TelemetryLine[] received = lines.ToArray();
				lines.Clear();

				return received;
			}
		}
	}
}
