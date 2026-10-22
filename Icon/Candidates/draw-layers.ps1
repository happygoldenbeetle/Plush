param([string]$Font, [string]$Root)
# Draws the layer PNGs (1024 canvas, transparent) for each icon concept.
Add-Type -AssemblyName System.Drawing
$fonts = New-Object System.Drawing.Text.PrivateFontCollection
$fonts.AddFontFile($Font)
$family = $fonts.Families[0]
$S = 1024

function Color($hex) { [System.Drawing.ColorTranslator]::FromHtml($hex) }
function Canvas { $b = New-Object System.Drawing.Bitmap $S, $S, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb); $g = [System.Drawing.Graphics]::FromImage($b); $g.SmoothingMode = 'AntiAlias'; $g.Clear([System.Drawing.Color]::Transparent); @($b, $g) }
function Save($pair, $icon, $name) {
    $pair[1].Dispose()
    $dir = Join-Path $Root "$icon.icon\Assets"
    New-Item -ItemType Directory -Force $dir | Out-Null
    $pair[0].Save((Join-Path $dir "$name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
    $pair[0].Dispose()
}
function GradBrush($rect, $top, $bottom) { New-Object System.Drawing.Drawing2D.LinearGradientBrush $rect, (Color $top), (Color $bottom), 90 }
# Text path scaled to a target height (cap height of the glyphs), centered on (cx, cy).
function TextPath($text, $height, $cx, $cy) {
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $p.AddString($text, $family, 0, 300, (New-Object System.Drawing.PointF 0, 0), [System.Drawing.StringFormat]::GenericTypographic)
    $b = $p.GetBounds(); $k = $height / $b.Height
    $m = New-Object System.Drawing.Drawing2D.Matrix
    $m.Translate(-$b.X - $b.Width / 2, -$b.Y - $b.Height / 2, 'Append'); $m.Scale($k, $k, 'Append'); $m.Translate($cx, $cy, 'Append')
    $p.Transform($m); $p
}
function PlayPoints($cx, $cy, $side) {
    $w = $side * 0.866
    [System.Drawing.PointF[]]@(
        (New-Object System.Drawing.PointF ($cx - $w / 3), ($cy - $side / 2)),
        (New-Object System.Drawing.PointF ($cx - $w / 3), ($cy + $side / 2)),
        (New-Object System.Drawing.PointF ($cx + 2 * $w / 3), $cy))
}
function RoundRect($x, $y, $w, $h, $r) {
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = 2 * $r
    $p.AddArc($x, $y, $d, $d, 180, 90); $p.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
    $p.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90); $p.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
    $p.CloseFigure(); $p
}
function SoftPlay($g, $cx, $cy, $side, $brush, $round) {
    $pts = PlayPoints $cx $cy $side
    $pen = New-Object System.Drawing.Pen $brush, $round
    $pen.LineJoin = 'Round'
    $g.FillPolygon($brush, $pts); $g.DrawPolygon($pen, $pts)
}

# 1 Wordmark: Viki-style "Plush" (the shipped icon).
$c = Canvas
$c[1].FillPath([System.Drawing.Brushes]::White, (TextPath "Plush" 194 512 512))
Save $c "Wordmark" "Plush"

# 2 Monogram: a big pink "P" on black, Netflix / Max style.
$c = Canvas
$p = TextPath "P" 560 520 512
$c[1].FillPath((GradBrush $p.GetBounds() "#FF7AB6" "#E0105E"), $p)
Save $c "Monogram" "P"

# 3 Pillow Play: a soft, cushion-cornered play button, YouTube / Infuse style.
$c = Canvas
SoftPlay $c[1] 540 512 430 ([System.Drawing.Brushes]::White) 150
Save $c "PillowPlay" "Play"

# 4 Trio: three overlapping glass discs, Letterboxd style.
foreach ($dot in @(@("Left", 312, "#FF3D8B"), @("Middle", 512, "#B57BFF"), @("Right", 712, "#FFB27A"))) {
    $c = Canvas
    $d = 290
    $c[1].FillEllipse((New-Object System.Drawing.SolidBrush (Color $dot[2])), ($dot[1] - $d / 2), (512 - $d / 2), $d, $d)
    Save $c "Trio" $dot[0]
}

# 5 Screens: two stacked rounded screens, the front one with a play cut-out, Apple TV style.
$c = Canvas
$c[1].FillPath((New-Object System.Drawing.SolidBrush (Color "#FFC2DC")), (RoundRect 262 250 560 400 90))
Save $c "Screens" "Back"
$c = Canvas
$front = RoundRect 202 374 560 400 90
$front.FillMode = 'Alternate'
$front.AddPolygon((PlayPoints 492 574 170))
$c[1].FillPath([System.Drawing.Brushes]::White, $front)
Save $c "Screens" "Front"

# 6 Heart Play: a white heart with a pink play button floating on it.
$c = Canvas
$hb = [System.Drawing.Brushes]::White
$R = 170; $dy = -28
$c[1].FillEllipse($hb, (362 - $R), (430 + $dy - $R), 2 * $R, 2 * $R)
$c[1].FillEllipse($hb, (662 - $R), (430 + $dy - $R), 2 * $R, 2 * $R)
$c[1].FillPolygon($hb, [System.Drawing.PointF[]]@(
    (New-Object System.Drawing.PointF 242, (550 + $dy)), (New-Object System.Drawing.PointF 362, (430 + $dy)),
    (New-Object System.Drawing.PointF 512, (350 + $dy)), (New-Object System.Drawing.PointF 662, (430 + $dy)),
    (New-Object System.Drawing.PointF 782, (550 + $dy)), (New-Object System.Drawing.PointF 512, (820 + $dy))))
Save $c "HeartPlay" "Heart"
$c = Canvas
SoftPlay $c[1] 524 500 170 (New-Object System.Drawing.SolidBrush (Color "#FF3D8B")) 50
Save $c "HeartPlay" "Play"

# 7 Ticket: a cinema ticket with a "P" punched through, tilted.
$c = Canvas
$t = New-Object System.Drawing.Region (RoundRect 192 322 640 380 70)
$notches = New-Object System.Drawing.Drawing2D.GraphicsPath
$notches.AddEllipse(150, 470, 84, 84); $notches.AddEllipse(790, 470, 84, 84)
$t.Exclude($notches)
$t.Exclude((TextPath "P" 220 512 512))
$m = New-Object System.Drawing.Drawing2D.Matrix
$m.RotateAt(-12, (New-Object System.Drawing.PointF 512, 512))
$t.Transform($m)
$c[1].FillRegion([System.Drawing.Brushes]::White, $t)
Save $c "Ticket" "Ticket"
"done"
