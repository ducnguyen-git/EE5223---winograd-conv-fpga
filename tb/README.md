# Testbenches & Verification
- `input_transform_tb.sv`: Unit test for input transform
- `output_transform_tb.sv`: Unit test for output transform
- `winograd_core_tb.sv`: Full regression testbench for Winograd top-level
- `direct_conv_tb.sv`: Self-checking baseline testbench. Random channel groups of
  1 to `CIN` channels with gaps, plus full-range (-32768) groups over `CIN`
  channels. Checks the exact channel sums inside the accumulator (catches overflow)
  and every requantized output; `$fatal` on mismatches, missing/extra outputs and
  a watchdog timeout. Run for `CIN` 1, 4 and 64 and shifts 0, 6 and 20.
- `width_guard_tb.sv`: Negative tests for the width guards. `GUARD=0` builds every
  guarded module with legal widths and must pass; `GUARD=1..4` make the Winograd
  accumulator, `V_WIDTH`, the output-transform intermediate width, or the baseline
  accumulator too narrow, and each must stop with its own `$fatal` message.

- `parameter_widths_tb.sv`: Derived widths, 64-channel full-range accumulation,
  zero-shift output, and signed 8-bit saturation. Run with assertions enabled:

```sh
verilator --binary --assert --timing -Wno-fatal --top-module parameter_widths_tb --Mdir /tmp/winograd_widths_obj rtl/*.sv tb/parameter_widths_tb.sv
/tmp/winograd_widths_obj/Vparameter_widths_tb
```

Run the complete regression from the repository root:

```sh
python3 tb/run_regression.py
```

Requires Python with NumPy, Verilator, and a C++ toolchain. The runner generates
vectors and builds in temporary directories, leaving checked-in hex files intact.
It checks 50 tiles each with 1 channel, 4 channels without gaps, 4 channels with
input gaps, and 64 channels with gaps. Tiles are sent without draining the pipeline;
invalid cycles deliberately carry channel markers to check that they are ignored.
It also runs the parameter-width test and 21 output-transform cases covering
positive/negative rounding ties, saturation boundaries, and zero-shift operation.
A deliberately corrupted expected pixel must produce a nonzero simulator exit.

`winograd_core_tb` accepts `CIN` and `INSERT_GAPS` parameters and a
`+VECTOR_DIR=<directory>` argument (default `tb`). Generate matching vectors when
changing `CIN`. Mismatches, extra outputs, and watchdog timeouts use `$fatal`.

The regression also verifies that `PARALLEL_DSPS=4` and `8` fail at startup, and
that each too-narrow width configuration in `width_guard_tb` fails with the
expected message. `direct_conv_tb` and `width_guard_tb` are both in the runner.

- `input_reuse_tb.sv`: Compares cached replay against normal transforms for multiple
  filters, 1/4/64-channel groups, input gaps, replacement tiles, and reset during
  replay. Changes `d_tile` during replay to detect accidental recomputation and
  counts input transforms. Checks backpressure for empty/partial caches, mismatched
  channel counts, and restarting an unfinished replay. Included in `run_regression.py`.

- `line_buffer_tb.sv`: Checks every overlapping window in a two-channel image,
  source gaps, output stalls, and stability while stalled.
- `stream_top_tb.sv`: Compares complete streamed images against direct spatial
  convolution with exact transformed integer kernels, and checks that every output
  pixel, including the border of odd output sizes, is reported exactly once with
  the right `out_mask`. Covers odd/even dimensions (7x7, 5x8, 8x5, 4x4, 8x6),
  single/multiple channels and filters, input stalls, reset during a frame, blocked
  weight writes, invalid addresses, missing weights, and weight reuse across two
  frames. Both tests are included in `python3 tb/run_regression.py`.

- `cifar_stream_tb.sv`: File-driven harness for real images. Reads `pixels.hex` and
  `weights.hex` from `+VECTOR_DIR`, streams `+NUM_IMAGES` frames through
  `winograd_stream_top` and writes `rtl_output.txt`. Driven by
  `python/cifar10_verify.py`, which does the checking.
