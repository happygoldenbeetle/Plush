param([string]$Path, [string]$Hex)
# Repaints a layer PNG in one solid color, keeping its alpha (shape and antialiasing).
Add-Type -AssemblyName System.Drawing
$c = [System.Drawing.ColorTranslator]::FromHtml($Hex)
$src = [System.Drawing.Image]::FromFile($Path)
$out = New-Object System.Drawing.Bitmap $src.Width, $src.Height, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$m = New-Object System.Drawing.Imaging.ColorMatrix
$m.Matrix00 = 0; $m.Matrix11 = 0; $m.Matrix22 = 0; $m.Matrix33 = 1
$m.Matrix40 = $c.R / 255; $m.Matrix41 = $c.G / 255; $m.Matrix42 = $c.B / 255
$attrs = New-Object System.Drawing.Imaging.ImageAttributes
$attrs.SetColorMatrix($m)
$g = [System.Drawing.Graphics]::FromImage($out)
$g.DrawImage($src, (New-Object System.Drawing.Rectangle 0, 0, $src.Width, $src.Height), 0, 0, $src.Width, $src.Height, 'Pixel', $attrs)
$g.Dispose(); $src.Dispose()
$out.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
$out.Dispose()
