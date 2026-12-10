$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing, PresentationCore
$root = Split-Path -Parent $PSScriptRoot

function Assert-IconRing ( [Drawing.Icon] $Icon, [string] $Color, [string] $Name ) {

	# Read the native HICON passed to Windows. Framework Icon.ToBitmap() can
	# misinterpret compressed PNG frames as uncompressed bitmap data.
	$native = [Drawing.Icon]::FromHandle( $Icon.Handle )
	$image  = $native.ToBitmap()

	try {
		$middle = $image.Width / 2
		$sample = [Math]::Floor( $image.Width * 0.58 )

		if ( $image.GetPixel( $middle, $middle ).A -ne 0 -or $image.GetPixel( $sample, $middle ).Name -ne $Color ) {
			throw "Unexpected center or ring in $Name."
		}
	} finally {
		$image.Dispose()
		$native.Dispose()
	}
}

foreach ( $file in 'AgentsWSL.ico', 'AgentsWSL.Light.ico' ) {
	$path    = Join-Path $root "assets\$file"
	$decoder = [Windows.Media.Imaging.IconBitmapDecoder]::new( [uri] $path, 'None', 'OnLoad' )
	$sizes   = @( $decoder.Frames | ForEach-Object { $_.PixelWidth } | Sort-Object )

	if ( ( $sizes -join ',' ) -ne '16,20,24,28,32,40,48,64,96,128,256' ) {
		throw "Missing Windows icon sizes in $file."
	}

	$icon = [Drawing.Icon]::new( $path, 32, 32 )

	try {
		$ring = if ( $file -eq 'AgentsWSL.ico' ) { 'ffffffff' } else { 'ff354354' }
		Assert-IconRing $icon $ring $file
	} finally {
		$icon.Dispose()
	}
}

$launcher = Join-Path $root 'AgentsWSL.exe'

if ( [IO.File]::Exists( $launcher ) ) {
	$icon = [Drawing.Icon]::ExtractAssociatedIcon( $launcher )

	try {
		Assert-IconRing $icon 'ffffffff' 'the launcher'
	} finally {
		$icon.Dispose()
	}
}

$preview = [Drawing.Bitmap]::FromFile( ( Join-Path $root 'assets\AgentsWSL.png' ) )

try {
	if ( $preview.GetPixel( 128, 128 ).A -ne 0 -or $preview.GetPixel( 148, 128 ).Name -ne 'ffffffff' ) {
		throw 'The default PNG must have a white ring and a transparent center.'
	}
} finally {
	$preview.Dispose()
}

Write-Output 'PASS  Adaptive icon sizes, native center rings and white fallback artwork.'
