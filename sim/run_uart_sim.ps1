# Run the UART-path testbenches with Vivado xsim.
#   pwsh -File sim/run_uart_sim.ps1 [-Vivado C:\AMDDesignTools\2026.1\Vivado\bin] [-Gui]
#   tb/uart_loopback_tb.sv  uart_rx/uart_tx at nominal and +/-2.5% baud, overrun
#   tb/uart_board_tb.sv     nexys_a7_top over its UART pins vs a reference core
# Logs go to sim/out/uart/. -Gui opens uart_board_tb in the xsim waveform viewer.
param(
    [string]$Vivado = "C:\AMDDesignTools\2026.1\Vivado\bin",
    [switch]$Gui
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$out = Join-Path $PSScriptRoot "out\uart"
New-Item -ItemType Directory -Force $out | Out-Null
Push-Location $out
try {
    $srcs = @("$root\rtl\uart\uart_pkg.sv") +
        @(Get-ChildItem "$root\rtl\uart\*.sv" -Exclude uart_pkg.sv | ForEach-Object FullName) +
        @(Get-ChildItem "$root\rtl\*.sv" | ForEach-Object FullName) +
        @(Get-ChildItem "$root\board\*.sv" | ForEach-Object FullName) +
        "$root\tb\uart_loopback_tb.sv" + "$root\tb\uart_board_tb.sv"
    & "$Vivado\xvlog.bat" -sv @srcs -log xvlog.log
    if ($LASTEXITCODE) { throw "xvlog failed" }
    $failed = @()
    foreach ($tb in "uart_loopback_tb", "uart_board_tb") {
        & "$Vivado\xelab.bat" $tb -debug typical -s $tb -log "xelab_$tb.log"
        if ($LASTEXITCODE) { throw "xelab $tb failed" }
        if ($Gui -and $tb -eq "uart_board_tb") {
            & "$Vivado\xsim.bat" $tb -gui -log "xsim_$tb.log"
            continue
        }
        & "$Vivado\xsim.bat" $tb -R -log "xsim_$tb.log"
        $log = Get-Content "xsim_$tb.log" -Raw
        if ($LASTEXITCODE -or $log -notmatch "TEST PASSED") { $failed += $tb }
    }
    if ($failed) { throw "FAILED: $($failed -join ', ')" }
    Write-Host "All UART testbenches passed." -ForegroundColor Green
} finally { Pop-Location }
