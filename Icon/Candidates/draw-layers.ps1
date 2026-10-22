param([string]$FontDir, [string]$Root)
# Draws "plush" + winking-face lockups as icon layers (1024 canvas, transparent).
Add-Type -AssemblyName System.Drawing
$S = 1024
$script:collections = @()

function Color($hex) { [System.Drawing.ColorTranslator]::FromHtml($hex) }
function Canvas { $b = New-Object System.Drawing.Bitmap $S, $S, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb); $g = [System.Drawing.Graphics]::FromImage($b); $g.SmoothingMode = 'AntiAlias'; $g.Clear([System.Drawing.Color]::Transparent); @($b, $g) }
function Save($pair, $icon, $name) {
    $pair[1].Dispose()
    $dir = Join-Path $Root "$icon.icon\Assets"
    New-Item -ItemType Directory -Force $dir | Out-Null
    $pair[0].Save((Join-Path $dir "$name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
    $pair[0].Dispose()
}
function Family($file) {
    $pfc = New-Object System.Drawing.Text.PrivateFontCollection
    $pfc.AddFontFile((Join-Path $FontDir $file))
    $script:collections += $pfc
    $pfc.Families[0]
}
function RawPath($family, $text) {
    $style = if ($family.IsStyleAvailable([System.Drawing.FontStyle]::Regular)) { 0 } else { 1 }
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $p.AddString($text, $family, $style, 300, (New-Object System.Drawing.PointF 0, 0), [System.Drawing.StringFormat]::GenericTypographic)
    # Variable-font instances keep overlapping contours; even-odd fill would punch holes where they cross.
    $p.FillMode = 'Winding'
    $p
}
# Winking face: open eye on the left, happy closed eye on the right, smile, blush.
function Face($g, $fx, $fy, $X, $ink, $blush) {
    $brush = New-Object System.Drawing.SolidBrush (Color $ink)
    $pen = New-Object System.Drawing.Pen (Color $ink), (0.13 * $X)
    $pen.StartCap = 'Round'; $pen.EndCap = 'Round'
    if ($blush) {
        $bb = New-Object System.Drawing.SolidBrush (Color $blush)
        $g.FillEllipse($bb, ($fx - 0.62 * $X), ($fy + 0.04 * $X), (0.26 * $X), (0.15 * $X))
        $g.FillEllipse($bb, ($fx + 0.36 * $X), ($fy + 0.04 * $X), (0.26 * $X), (0.15 * $X))
    }
    $e = 0.25 * $X
    $g.FillEllipse($brush, ($fx - 0.32 * $X - $e / 2), ($fy - 0.16 * $X - $e / 2), $e, $e)
    $r = 0.15 * $X
    $g.DrawArc($pen, ($fx + 0.32 * $X - $r), ($fy - 0.09 * $X - $r), (2 * $r), (2 * $r), 200, 140)
    $sr = 0.24 * $X
    $g.DrawArc($pen, ($fx - $sr), ($fy - 0.02 * $X - $sr), (2 * $sr), (2 * $sr), 35, 110)
}

# kind: line (white face), sticker (white disc with a pink face), text (";)" in the same font).
function Lockup($icon, $fontFile, $kind, $width) {
    $family = Family $fontFile
    $word = RawPath $family "plush"
    $tb = $word.GetBounds()
    $xb = (RawPath $family "xuso").GetBounds()
    $x = $xb.Height
    switch ($kind) {
        "line"    { $faceW = 1.9 * $x; $gap = 0.22 * $x }
        "sticker" { $faceW = 1.75 * $x; $gap = 0.25 * $x }
        "text"    { $wink = RawPath $family ";)"; $fb = $wink.GetBounds(); $faceW = $fb.Width; $gap = 0.32 * $x }
    }
    $k = $width / ($tb.Width + $gap + $faceW)
    $left = 512 - $width / 2
    $midY = $tb.Y + $tb.Height / 2
    $m = New-Object System.Drawing.Drawing2D.Matrix
    $m.Translate(-$tb.X, -$midY, 'Append'); $m.Scale($k, $k, 'Append'); $m.Translate($left, 512, 'Append')
    $word.Transform($m)
    $c = Canvas; $c[1].FillPath([System.Drawing.Brushes]::White, $word); Save $c $icon "Word"

    $faceLeft = $left + ($tb.Width + $gap) * $k
    $fx = $faceLeft + $faceW * $k / 2
    $fy = 512 + (($xb.Y + $xb.Height / 2) - $midY) * $k
    $X = $x * $k
    switch ($kind) {
        "line" {
            $c = Canvas; Face $c[1] $fx ($fy + 0.04 * $X) (1.45 * $X) "#FFFFFF" "#FFA3B6"; Save $c $icon "Face"
        }
        "sticker" {
            $d = 1.75 * $X
            $c = Canvas; $c[1].FillEllipse([System.Drawing.Brushes]::White, ($fx - $d / 2), ($fy - $d / 2), $d, $d); Save $c $icon "Sticker"
            $c = Canvas; Face $c[1] $fx ($fy + 0.06 * $X) (1.15 * $X) "#FF6B87" "#FFC6D2"; Save $c $icon "Face"
        }
        "text" {
            $m2 = New-Object System.Drawing.Drawing2D.Matrix
            $m2.Translate(-$fb.X, -$midY, 'Append'); $m2.Scale($k, $k, 'Append'); $m2.Translate($faceLeft, 512, 'Append')
            $wink.Transform($m2)
            $c = Canvas; $c[1].FillPath([System.Drawing.Brushes]::White, $wink); Save $c $icon "Face"
        }
    }
}

Lockup "FredokaFace" "Fredoka-600.ttf" "line" 740
Lockup "FredokaSticker" "Fredoka-600.ttf" "sticker" 760
Lockup "BalooFace" "Baloo2-800.ttf" "line" 740
Lockup "NunitoFace" "Nunito-900.ttf" "line" 740
Lockup "SnigletSticker" "Sniglet-ExtraBold.ttf" "sticker" 760
Lockup "FredokaWink" "Fredoka-600.ttf" "text" 700
"done"
