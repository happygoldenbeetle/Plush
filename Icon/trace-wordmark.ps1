param([string]$Font, [string]$Out)
# Traces "plush" from the font into a Swift Shape (flat command list), so the app needs no font file.
Add-Type -AssemblyName System.Drawing
$pfc = New-Object System.Drawing.Text.PrivateFontCollection
$pfc.AddFontFile($Font)
$family = $pfc.Families[0]
$fmt = [System.Drawing.StringFormat]::GenericTypographic
function Text($s) { $p = New-Object System.Drawing.Drawing2D.GraphicsPath; $p.AddString($s, $family, 0, 1000, (New-Object System.Drawing.PointF 0, 0), $fmt); $p }
$word = Text "plush"
$tb = $word.GetBounds()
$xb = (Text "xuso").GetBounds()
$H = $tb.Height
$inv = [System.Globalization.CultureInfo]::InvariantCulture
function N($v) { [string]::Format($inv, "{0:0.####}", $v) }
function X($v) { N (($v - $tb.X) / $H) }
function Y($v) { N (($v - $tb.Y) / $H) }

$pts = $word.PathPoints; $types = $word.PathTypes
$cmds = New-Object System.Collections.Generic.List[string]
$i = 0
while ($i -lt $pts.Length) {
    $t = $types[$i] -band 7
    if ($t -eq 0) { $cmds.Add("0, $(X $pts[$i].X), $(Y $pts[$i].Y)"); $last = $i; $i++ }
    elseif ($t -eq 1) { $cmds.Add("1, $(X $pts[$i].X), $(Y $pts[$i].Y)"); $last = $i; $i++ }
    else {
        $cmds.Add("2, $(X $pts[$i].X), $(Y $pts[$i].Y), $(X $pts[$i+1].X), $(Y $pts[$i+1].Y), $(X $pts[$i+2].X), $(Y $pts[$i+2].Y)")
        $last = $i + 2; $i += 3
    }
    if ($types[$last] -band 0x80) { $cmds.Add("3") }
}

$lines = New-Object System.Collections.Generic.List[string]
$row = ""
foreach ($c in $cmds) {
    if (($row.Length + $c.Length) -gt 108) { $lines.Add("        $row"); $row = "" }
    $row += "$c, "
}
if ($row) { $lines.Add("        $row") }

$swift = @"
import SwiftUI

/// "plush" in Fredoka SemiBold (SIL Open Font License), traced from the font into a vector so the
/// app ships no font file. Units are the word's height, from the top of the l and h to the bottom
/// of the p. Generated from Icon/trace-wordmark.ps1.
struct PlushWordmark: Shape {
    /// Width over height.
    static let aspect: CGFloat = $(N ($tb.Width / $H))
    /// Top of the x-height and the baseline, for lining things up with the lowercase letters.
    static let xHeightTop: CGFloat = $(N (($xb.Y - $tb.Y) / $H))
    static let baseline: CGFloat = $(N (($xb.Y + $xb.Height - $tb.Y) / $H))

    func path(in rect: CGRect) -> Path {
        let scale = rect.height
        let origin = CGPoint(x: rect.midX - Self.aspect * scale / 2, y: rect.minY)
        func point(_ i: Int) -> CGPoint {
            CGPoint(x: origin.x + Self.commands[i] * scale, y: origin.y + Self.commands[i + 1] * scale)
        }
        var path = Path()
        var i = 0
        while i < Self.commands.count {
            switch Self.commands[i] {
            case 0: path.move(to: point(i + 1)); i += 3
            case 1: path.addLine(to: point(i + 1)); i += 3
            case 2: path.addCurve(to: point(i + 5), control1: point(i + 1), control2: point(i + 3)); i += 7
            default: path.closeSubpath(); i += 1
            }
        }
        return path
    }

    /// 0 move, 1 line, 2 curve (two controls, then the end point), 3 close.
    private static let commands: [CGFloat] = [
$($lines -join "`n")
    ]
}
"@
[System.IO.File]::WriteAllText($Out, $swift.Replace("`r`n", "`n"))
"$($cmds.Count) commands, aspect $(N ($tb.Width / $H))"
