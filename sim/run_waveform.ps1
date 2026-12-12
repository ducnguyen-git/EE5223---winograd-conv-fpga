# Simulate winograd_core_tb with Vivado xsim and capture a waveform.
#   powershell -File sim/run_waveform.ps1 [-Vivado C:\AMDDesignTools\2026.1\Vivado\bin] [-Cycles 16]
# Outputs in sim/out/: winograd_core.wdb (open in Vivado), wave.csv (per-cycle
# samples), and the xsim logs. sim/view_waveform.tcl opens the run in the xsim GUI.
param(
    [string]$Vivado = "C:\AMDDesignTools\2026.1\Vivado\bin",
    [int]$Cycles = 16
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$out = Join-Path $PSScriptRoot "out"
New-Item -ItemType Directory -Force $out | Out-Null
Push-Location $out
try {
    $srcs = @(Get-ChildItem "$root\rtl\*.sv" | ForEach-Object FullName) +
        "$root\tb\winograd_core_tb.sv" + "$root\tb\stream_top_tb.sv"
    & "$Vivado\xvlog.bat" -sv @srcs -log xvlog.log
    if ($LASTEXITCODE) { throw "xvlog failed" }
    & "$Vivado\xelab.bat" winograd_core_tb -debug typical -s winograd_core -log xelab.log
    if ($LASTEXITCODE) { throw "xelab failed" }
    # Snapshot for sim/view_stream_waveform.tcl (out_mask on odd-size borders).
    & "$Vivado\xelab.bat" stream_top_tb -debug typical -s stream_top -log xelab_stream.log
    if ($LASTEXITCODE) { throw "xelab (stream_top_tb) failed" }
    $env:WAVE_CSV = (Join-Path $out "wave.csv") -replace '\\', '/'
    $env:WAVE_CYCLES = $Cycles
    # The testbench reads its vectors from "tb/" by default; a +VECTOR_DIR=...
    # plusarg gets split at "=" by the xsim.bat wrapper, so copy them instead.
    New-Item -ItemType Directory -Force tb | Out-Null
    Copy-Item "$root\tb\input.hex", "$root\tb\weight.hex", "$root\tb\expected_output.hex" tb
    & "$Vivado\xsim.bat" winograd_core -wdb winograd_core.wdb -tclbatch (("$PSScriptRoot/waveform.tcl") -replace '\\', '/') -log xsim.log
    if ($LASTEXITCODE) { throw "xsim failed" }
} finally { Pop-Location }
