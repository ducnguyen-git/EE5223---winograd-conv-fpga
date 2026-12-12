# Synthesis, Timing & Benchmarking Results
- `fpga_summary.csv`: One row per top: LUT, FF, DSP, BRAM, WNS/WHS, Fmax, power breakdown
- `utilization/`: Post-synthesis and post-route utilization reports (flat and hierarchical)
- `timing/`: Timing summaries and the worst setup path per top
- `power/`: Vectorless post-route power reports
- `benchmark_summary.txt`: Python accuracy benchmark

## FPGA flow

Regenerate with Vivado from the repository root:

```
vivado -mode batch -source synth/run_vivado.tcl
```

Optional arguments: `-tclargs <part> <top> [<top> ...]`. The default part is
`xc7a100tcsg324-1` (Nexys A7-100T); for the Nexys A7-50T use `xc7a50ticsg324-1L`.
Each top is synthesized and implemented out-of-context with identical settings
and `synth/nexys_a7_clk.xdc` (100 MHz clock, zero I/O delay so port-to-register
logic is timed). Both tile cores use `MAX_CHANNELS=4`; `winograd_stream_top`
keeps its defaults (8x8 image, 1 channel, 1 filter). Fmax = 1 / (period - WNS).
Hold failures reported on input ports are an out-of-context artifact of zero
input delay; `whs_reg2reg_ns` is the internal hold slack.

## Results (Vivado 2026.1, xc7a100tcsg324-1, 100 MHz target)

| Metric | direct_conv_top | winograd_top | winograd_stream_top |
|---|---:|---:|---:|
| DSP48E1 | 36 | 16 | 16 |
| LUT | 290 | 2,762 | 3,156 |
| FF | 225 | 3,270 | 3,205 |
| BRAM tiles | 0 | 0 | 0 |
| WNS (ns) | -7.581 | +0.143 | -5.530 |
| Fmax (MHz) | 56.9 | 101.5 | 64.4 |
| Total / dynamic power (mW) | 130 / 46 | 148 / 64 | 138 / 54 |
| DSP / logic+signals power (mW) | 36 / 8 | 17 / 37 | 15 / 30 |

The baseline's critical path is a 9-product sum in one stage (input port into an
8-deep DSP48 cascade). Winograd's is the output transform row stage with
rounding and saturation. The stream wrapper's is the `out_row`/`out_col`
division logic, not the Winograd datapath.
