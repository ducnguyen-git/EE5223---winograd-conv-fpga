# Render sim/out/wave.csv (from run_waveform.ps1) as a slide-ready SVG timing
# diagram, and a PNG via headless Edge when it is installed.
#   powershell -File sim/render_waveform.ps1 [-First 2] [-Last 15]
param(
    [int]$First = 2,     # first CSV cycle to draw
    [int]$Last = 15,     # last CSV cycle to draw
    [int]$Tile0 = 4,     # cycle in which the first tile is accepted (highlighted)
    [string]$Edge = "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"
)
$ErrorActionPreference = "Stop"
$out = Join-Path $PSScriptRoot "out"
$rows = Import-Csv (Join-Path $out "wave.csv") | Where-Object { [int]$_.cycle -ge $First -and [int]$_.cycle -le $Last }

# Palette follows the deck (project/deck.css).
$ink = "#14213D"; $muted = "#4A5568"; $line = "#C9D2E0"; $paper = "#FAF8F3"
$acc = "#C2410C"; $accFill = "#FBE3D3"; $blue = "#1D4ED8"; $blueFill = "#DCE6FB"

# label, csv column, kind (clk|bit|bus), stage colour, highlight cycle offset from $Tile0
$sig = @(
    @("clk",              "",          "clk", $ink,  $null),
    @("rst_n",            "rst_n",     "bit", $ink,  $null),
    @("in_valid",         "in_valid",  "bit", $ink,  $null),
    @("in_ready",         "in_ready",  "bit", $ink,  $null),
    @("d_tile[0][0]",     "d00",       "bus", $ink,  0),
    @("u_tile[0][0]",     "u00",       "bus", $ink,  0),
    @("v_trans_valid",    "v_valid",   "bit", $blue, $null),
    @("V[0][0] = BᵀdB",   "v00",       "bus", $blue, 1),
    @("mult_valid",       "m_valid",   "bit", $blue, $null),
    @("M[0][0] = U⊙V",    "m00",       "bus", $blue, 2),
    @("accum_valid",      "acc_valid", "bit", $blue, $null),
    @("ΣM[0][0]",         "acc00",     "bus", $blue, 3),
    @("out_valid",        "out_valid", "bit", $acc,  $null),
    @("y_tile[0][0]",     "y00",       "bus", $acc,  5),
    @("y_tile[1][1]",     "y11",       "bus", $acc,  5)
)

$W = 1664; $labelW = 300; $top = 64; $rowH = 46; $hi = 30   # hi = waveform height
$n = $rows.Count; $cw = ($W - $labelW - 8) / $n
$H = $top + $sig.Count * $rowH + 70
function X([double]$i) { return [math]::Round($labelW + $i * $cw, 1) }
$sb = [System.Text.StringBuilder]::new()
function Add([string]$s) { [void]$sb.AppendLine($s) }

Add "<svg xmlns='http://www.w3.org/2000/svg' width='$W' height='$H' viewBox='0 0 $W $H' font-family='JetBrains Mono, Consolas, monospace'>"
Add "<rect width='100%' height='100%' fill='$paper'/>"
# cycle grid and numbers (cycle 0 = first tile accepted)
for ($i = 0; $i -le $n; $i++) {
    Add "<line x1='$(X $i)' y1='$($top-14)' x2='$(X $i)' y2='$($top + $sig.Count*$rowH)' stroke='$line' stroke-width='1'/>"
}
for ($i = 0; $i -lt $n; $i++) {
    $c = [int]$rows[$i].cycle - $Tile0
    Add "<text x='$(X ($i+0.5))' y='$($top-22)' font-size='18' fill='$muted' text-anchor='middle'>$c</text>"
}
Add "<text x='0' y='$($top-22)' font-size='18' fill='$muted' font-family='Inter, Segoe UI, sans-serif'>cycle</text>"

for ($s = 0; $s -lt $sig.Count; $s++) {
    $label, $col, $kind, $color, $hiOff = $sig[$s]
    $y0 = $top + $s * $rowH + ($rowH - $hi) / 2; $y1 = $y0 + $hi; $ym = ($y0 + $y1) / 2
    Add "<text x='0' y='$($ym+7)' font-size='21' fill='$color' font-weight='600'>$label</text>"
    if ($kind -eq "clk") {
        $p = "M $(X 0) $y1"
        for ($i = 0; $i -lt $n; $i++) { $p += " L $(X $i) $y0 L $(X ($i+0.5)) $y0 L $(X ($i+0.5)) $y1 L $(X ($i+1)) $y1" }
        Add "<path d='$p' fill='none' stroke='$ink' stroke-width='2.5'/>"
    } elseif ($kind -eq "bit") {
        $p = ""
        for ($i = 0; $i -lt $n; $i++) {
            $y = if ($rows[$i].$col -eq "1") { $y0 } else { $y1 }
            $p += if ($i -eq 0) { "M $(X 0) $y" } else { " L $(X $i) $y" }
            $p += " L $(X ($i+1)) $y"
        }
        Add "<path d='$p' fill='none' stroke='$color' stroke-width='2.5'/>"
    } else {
        # bus: one hexagon per run of equal values
        $i = 0; $k = 4
        while ($i -lt $n) {
            $j = $i; while ($j + 1 -lt $n -and $rows[$j+1].$col -eq $rows[$i].$col) { $j++ }
            $v = $rows[$i].$col
            $a = X $i; $b = X ($j + 1)
            $isHi = ($hiOff -ne $null) -and ($i -eq $j) -and ([int]$rows[$i].cycle -eq $Tile0 + $hiOff)
            $fill = if ($v -eq "X") { "#E2E2E2" } elseif ($isHi) { $accFill } else { "none" }
            $stroke = if ($isHi) { $acc } else { $color }
            $sw = if ($isHi) { 3 } else { 2 }
            Add "<path d='M $a $ym L $($a+$k) $y0 L $($b-$k) $y0 L $b $ym L $($b-$k) $y1 L $($a+$k) $y1 Z' fill='$fill' stroke='$stroke' stroke-width='$sw'/>"
            $txt = if ($v -eq "X") { "x" } else { $v -replace '^-', '−' }
            $tc = if ($isHi) { $acc } else { $ink }
            $fw = if ($isHi) { "700" } else { "400" }
            Add "<text x='$((($a+$b)/2))' y='$($ym+6)' font-size='18' fill='$tc' font-weight='$fw' text-anchor='middle'>$txt</text>"
            $i = $j + 1
        }
    }
}

# Latency bracket under the plot: tile 0 accepted (cycle 0) to out_valid (cycle 5).
$i0 = [array]::IndexOf(($rows | ForEach-Object { [int]$_.cycle }), $Tile0)
$by = $top + $sig.Count * $rowH + 14
$xa = X $i0; $xb = X ($i0 + 5)
Add "<path d='M $xa $by L $xa $($by+10) L $xb $($by+10) L $xb $by' fill='none' stroke='$acc' stroke-width='2.5'/>"
Add "<text x='$(($xa+$xb)/2)' y='$($by+40)' font-size='22' fill='$acc' font-weight='600' text-anchor='middle' font-family='Inter, Segoe UI, sans-serif'>5-cycle latency, then one 2×2 tile per clock</text>"
Add "</svg>"

$svg = Join-Path $out "winograd_core_waveform.svg"
[IO.File]::WriteAllText($svg, $sb.ToString(), [Text.UTF8Encoding]::new($false))
Write-Host "Wrote $svg"

if (Test-Path $Edge) {
    $png = Join-Path $out "winograd_core_waveform.png"
    $html = Join-Path $out "wave_render.html"
    $body = "<html><body style='margin:0;background:$paper'>" + $sb.ToString() + "</body></html>"
    [IO.File]::WriteAllText($html, $body, [Text.UTF8Encoding]::new($false))
    $prof = Join-Path $env:TEMP "edge-wave-profile"
    Start-Process -Wait -FilePath $Edge -ArgumentList @("--headless", "--disable-gpu", "--user-data-dir=$prof",
        "--force-device-scale-factor=2", "--hide-scrollbars", "--window-size=$W,$H",
        "--screenshot=$png", "file:///$($html -replace '\\','/')")
    Write-Host "Wrote $png"
}
