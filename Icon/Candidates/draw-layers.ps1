param([string]$FontDir, [string]$Root)
# "plush" + winking face, no blush. Fredoka for reference, plus custom monoline lettering
# (round caps, a pure U-shaped u, p stem flush with its bowl) drawn from strokes.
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
function RoundPen($width) {
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::White), $width
    $pen.StartCap = 'Round'; $pen.EndCap = 'Round'; $pen.LineJoin = 'Round'
    $pen
}
# Winking face centered on (fx, fy); X sets its size, $stroke its line weight.
function Face($g, $fx, $fy, $X, $stroke) {
    $pen = RoundPen $stroke
    $e = 0.36 * $X
    $g.FillEllipse([System.Drawing.Brushes]::White, ($fx - 0.46 * $X - $e / 2), ($fy - 0.23 * $X - $e / 2), $e, $e)
    $r = 0.22 * $X
    $g.DrawArc($pen, ($fx + 0.46 * $X - $r), ($fy - 0.13 * $X - $r), (2 * $r), (2 * $r), 200, 140)
    $sr = 0.35 * $X
    $g.DrawArc($pen, ($fx - $sr), ($fy - 0.03 * $X - $sr), (2 * $sr), (2 * $sr), 35, 110)
}

# Places word + face so the pair is $width wide and centered; returns the face anchor.
function Layout($wordW, $x, $width) {
    $faceW = 1.5 * $x; $gap = 0.3 * $x
    $k = $width / ($wordW + $gap + $faceW)
    @{ k = $k; left = 512 - $width / 2; fx = 512 - $width / 2 + ($wordW + $gap + $faceW / 2) * $k }
}

# Fredoka, as before but without blush.
function FontLockup($icon, $fontFile, $width) {
    $pfc = New-Object System.Drawing.Text.PrivateFontCollection
    $pfc.AddFontFile((Join-Path $FontDir $fontFile)); $script:collections += $pfc
    $family = $pfc.Families[0]
    $word = New-Object System.Drawing.Drawing2D.GraphicsPath
    $word.AddString("plush", $family, 0, 300, (New-Object System.Drawing.PointF 0, 0), [System.Drawing.StringFormat]::GenericTypographic)
    $word.FillMode = 'Winding'
    $xp = New-Object System.Drawing.Drawing2D.GraphicsPath
    $xp.AddString("xuso", $family, 0, 300, (New-Object System.Drawing.PointF 0, 0), [System.Drawing.StringFormat]::GenericTypographic)
    $tb = $word.GetBounds(); $xb = $xp.GetBounds()
    $L = Layout $tb.Width $xb.Height $width
    $midY = $tb.Y + $tb.Height / 2
    $m = New-Object System.Drawing.Drawing2D.Matrix
    $m.Translate(-$tb.X, -$midY, 'Append'); $m.Scale($L.k, $L.k, 'Append'); $m.Translate($L.left, 512, 'Append')
    $word.Transform($m)
    $c = Canvas; $c[1].FillPath([System.Drawing.Brushes]::White, $word); Save $c $icon "Word"
    $X = $xb.Height * $L.k
    $fy = 512 + (($xb.Y + $xb.Height / 2) - $midY) * $L.k
    $c = Canvas; Face $c[1] $L.fx ($fy + 0.04 * $X) $X (0.19 * $X); Save $c $icon "Face"
}

# Custom monoline "plush". Units: x-height = 1, y grows down, 0 = x-height top, 1 = baseline.
function RoundedLockup($icon, $w, $width) {
    $yt = $w / 2; $yb = 1 - $w / 2; $r = (1 - $w) / 2
    $asc = -0.62 + $w / 2; $desc = 1.55 - $w / 2
    $gap = 0.15; $sRx = 0.31 + ($w - 0.24) * 0.8; $sRy = ($yb - $yt) / 4
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $x0 = 0
    # p: stem from the x-height down into the descender, full circle bowl.
    $p.StartFigure(); $p.AddLine(($x0 + $w / 2), $yt, ($x0 + $w / 2), $desc)
    $p.StartFigure(); $p.AddEllipse(($x0 + $w / 2), $yt, (2 * $r), (2 * $r))
    $x0 += $w + 2 * $r + $gap
    # l
    $p.StartFigure(); $p.AddLine(($x0 + $w / 2), $asc, ($x0 + $w / 2), $yb)
    $x0 += $w + $gap
    # u: a pure U, no right stem.
    $p.StartFigure()
    $p.AddLine(($x0 + $w / 2), $yt, ($x0 + $w / 2), 0.5)
    $p.AddArc(($x0 + $w / 2), (0.5 - $r), (2 * $r), (2 * $r), 180, -180)
    $p.AddLine(($x0 + $w / 2 + 2 * $r), 0.5, ($x0 + $w / 2 + 2 * $r), $yt)
    $x0 += $w + 2 * $r + $gap
    # s: two stacked half-ellipses.
    $sc = $x0 + $w / 2 + $sRx
    $p.StartFigure()
    $p.AddArc(($sc - $sRx), $yt, (2 * $sRx), (2 * $sRy), 330, -240)
    $p.AddArc(($sc - $sRx), ($yb - 2 * $sRy), (2 * $sRx), (2 * $sRy), 270, 240)
    $x0 += $w + 2 * $sRx + $gap
    # h: ascender stem plus an arch.
    $p.StartFigure(); $p.AddLine(($x0 + $w / 2), $asc, ($x0 + $w / 2), $yb)
    $p.StartFigure()
    $p.AddArc(($x0 + $w / 2), $yt, (2 * $r), (2 * $r), 180, 180)
    $p.AddLine(($x0 + $w / 2 + 2 * $r), (0.5 - 0.001), ($x0 + $w / 2 + 2 * $r), $yb)
    $wordW = $x0 + $w + 2 * $r

    $L = Layout $wordW 1 $width
    $midY = (-0.62 + 1.55) / 2
    $m = New-Object System.Drawing.Drawing2D.Matrix
    $m.Translate(0, -$midY, 'Append'); $m.Scale($L.k, $L.k, 'Append'); $m.Translate($L.left, 512, 'Append')
    $p.Transform($m)
    $c = Canvas; $c[1].DrawPath((RoundPen ($w * $L.k)), $p); Save $c $icon "Word"
    $X = $L.k
    $fy = 512 + (0.5 - $midY) * $L.k
    $c = Canvas; Face $c[1] $L.fx ($fy + 0.04 * $X) $X ($w * $L.k * 0.85); Save $c $icon "Face"
}

FontLockup "FredokaClean" "Fredoka-600.ttf" 740
RoundedLockup "RoundedBold" 0.24 740
RoundedLockup "RoundedRegular" 0.19 740
RoundedLockup "RoundedChunky" 0.30 760
"done"
