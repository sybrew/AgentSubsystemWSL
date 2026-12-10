# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Render the vector mark with Windows PowerShell and the built-in WPF imaging stack.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName WindowsBase, PresentationCore

# One arm in a 256-unit view box, centered on the origin. Rotate it for each figure.
$arm = [Windows.Media.Geometry]::Parse( @"
M 80.77601 -84.64181
A 117 117 0 0 1 80.77601 84.64181
A 17.5 17.5 0 0 1 56.61224 59.32161
A 82 82 0 0 0 58.48654 57.47456
C 60.34649 55.58186 62.16105 53.66036 64.22979 51.89635
C 66.29852 50.13234 68.60214 48.48931 71.05898 46.81029
C 73.51582 45.13127 76.11175 43.40341 78.63855 41.48333
C 81.16536 39.56325 83.6159 37.45006 85.81496 35.10783
C 88.01402 32.7656 89.96012 30.1977 91.57371 27.45166
C 93.18731 24.70561 94.47011 21.7849 95.43397 18.76665
C 96.39783 15.74839 97.04534 12.63463 97.4454 9.49022
C 97.84546 6.34581 98 3.17141 98 0
C 98 -3.17141 97.84546 -6.34581 97.4454 -9.49022
C 97.04534 -12.63463 96.39783 -15.74839 95.43397 -18.76665
C 94.47011 -21.7849 93.18731 -24.70561 91.57371 -27.45166
C 89.96012 -30.1977 88.01402 -32.7656 85.81496 -35.10783
C 83.6159 -37.45006 81.16536 -39.56325 78.63855 -41.48333
C 76.11175 -43.40341 73.51582 -45.13127 71.05898 -46.81029
C 68.60214 -48.48931 66.29852 -50.13234 64.22979 -51.89635
C 62.16105 -53.66036 60.34649 -55.58186 58.48654 -57.47456
A 82 82 0 0 0 56.61224 -59.32161
A 17.5 17.5 0 0 1 80.77601 -84.64181 Z
"@ )

function New-MarkBitmap ( [Windows.Media.Brush] $Center ) {

	$visual = [Windows.Media.DrawingVisual]::new()
	$canvas = $visual.RenderOpen()
	$colors = [Windows.Media.Brush[]] @( '#289253', '#2979F5', '#E52E24' )
	$head   = [Windows.Point]::new( 65, 0 )
	$origin = [Windows.Point]::new( 0, 0 )

	try {
		$canvas.PushTransform( [Windows.Media.TranslateTransform]::new( 128, 128 ) )

		for ( $i = 0; $i -lt 3; $i++ ) {
			$canvas.PushTransform( [Windows.Media.RotateTransform]::new( 210 + 120 * $i ) )
			$canvas.DrawGeometry( $colors[$i], $null, $arm )
			$canvas.DrawEllipse( $colors[($i + 1) % 3], $null, $head, 25, 25 )
			$canvas.Pop()
		}

		# Outer radius 29, inner radius 12. The opening shows the underlying surface.
		$canvas.DrawEllipse( $null, [Windows.Media.Pen]::new( $Center, 17 ), $origin, 20.5, 20.5 )
		$canvas.Pop()
	} finally {
		$canvas.Close()
	}

	# Supersample before producing the small Windows caption and taskbar sizes.
	$bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new(
		1024, 1024, 384, 384, [Windows.Media.PixelFormats]::Pbgra32
	)
	$bitmap.Render( $visual )

	return $bitmap
}

function Get-MarkFrame ( $Bitmap, [int] $Size ) {

	$scale   = $Size / $Bitmap.PixelWidth
	$resize  = [Windows.Media.ScaleTransform]::new( $scale, $scale )
	$frame   = [Windows.Media.Imaging.TransformedBitmap]::new( $Bitmap, $resize )
	$encoder = [Windows.Media.Imaging.PngBitmapEncoder]::new()
	$encoder.Frames.Add( [Windows.Media.Imaging.BitmapFrame]::Create( $frame ) )
	$stream = [IO.MemoryStream]::new()

	try {
		$encoder.Save( $stream )

		return ,$stream.ToArray()
	} finally {
		$stream.Dispose()
	}
}

function Save-IconFile ( [string] $Name, [string] $Center ) {

	$master = New-MarkBitmap $Center
	$sizes  = @( 256, 128, 96, 64, 48, 40, 32, 28, 24, 20, 16 )
	$frames = [Collections.Generic.List[byte[]]]::new()

	foreach ( $size in $sizes ) {
		$frames.Add( ( Get-MarkFrame $master $size ) )
	}

	if ( $Name -eq 'AgentsWSL' ) {
		[IO.File]::WriteAllBytes( ( Join-Path $assets 'AgentsWSL.png' ), $frames[0] )
	}

	$writer = [IO.BinaryWriter]::new( [IO.File]::Create( ( Join-Path $assets "$Name.ico" ) ) )

	try {
		$writer.Write( [uint16] 0 )
		$writer.Write( [uint16] 1 )
		$writer.Write( [uint16] $frames.Count )
		$offset = 6 + 16 * $frames.Count

		for ( $i = 0; $i -lt $frames.Count; $i++ ) {
			# ICO stores a 256-pixel dimension as a zero byte.
			$side = [byte] ( $sizes[$i] % 256 )
			$writer.Write( $side )
			$writer.Write( $side )
			$writer.Write( [uint16] 0 )
			$writer.Write( [uint16] 1 )
			$writer.Write( [uint16] 32 )
			$writer.Write( [uint32] $frames[$i].Length )
			$writer.Write( [uint32] $offset )
			$offset += $frames[$i].Length
		}

		foreach ( $frame in $frames ) {
			$writer.Write( $frame )
		}
	} finally {
		$writer.Dispose()
	}
}

$assets = Join-Path ( Split-Path -Parent $PSScriptRoot ) 'assets'
Save-IconFile 'AgentsWSL'       '#FFFFFF'
Save-IconFile 'AgentsWSL.Light' '#354354'
