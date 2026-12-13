# Nexys A7 board build with a UART link

`nexys_a7_top.sv` puts `winograd_stream_top` on the Nexys A7-100T and connects
it to the board's USB-UART, so a PC can load weights, stream an image and read
the convolution result back (`python/uart_test.py`).

```
PC (pyserial) ── USB ── FT2232 ── UART_TXD_IN ──> uart_rx ─┐
                                                           ├─ uart_winograd_bridge ── winograd_stream_top
PC            <─────────────────── UART_RXD_OUT <── uart_tx ┘        └─ tile_fifo (one frame of output tiles)
```

| File | Purpose |
|------|---------|
| `../rtl/uart/` | UART from [lthnh/TangNano20k-UART](https://github.com/lthnh/TangNano20k-UART), ported to Artix-7 |
| `uart_winograd_bridge.sv` | byte protocol (below) and output FIFO drain |
| `tile_fifo.sv` | block-RAM FIFO; the core has no output backpressure, so it holds a whole frame |
| `nexys_a7_top.sv` | clock, reset synchronizer, UART, bridge, core, LEDs |
| `nexys_a7.xdc` | pins (Digilent master XDC), 100 MHz clock, config voltage |
| `build_bitstream.tcl` | synthesis + implementation + bitstream, fails if timing is not met |
| `program_board.tcl` | programs the board over USB-JTAG |

Default build: 32x32 image, 3 channels, 8 filters, `SHIFT_BITS=6` (the CIFAR-10
setup of `python/cifar10_verify.py`), 115200 baud 8N1.

## Build, program, test

```powershell
C:\AMDDesignTools\2026.1\Vivado\bin\vivado.bat -mode batch -source board/build_bitstream.tcl
C:\AMDDesignTools\2026.1\Vivado\bin\vivado.bat -mode batch -source board/program_board.tcl
uv run python/uart_test.py
```

Other settings are generics: `-tclargs BAUD_RATE=921600 OVERSAMPLING_RATE=12 FILTERS=4`
(then `--baud 921600` on the Python side). The baud generator refuses
settings whose receive sample period is more than 2% off the baud rate: at 100 MHz,
921600 baud needs `OVERSAMPLING_RATE=12` (9 cycles x 12 = 108 vs 108.5).

## Changes to the Tang Nano 20K UART

- **Clock enables instead of derived clocks.** `uart_clk` produced `tx_clk` and
  `rx_clk` from counters and the RX/TX logic was clocked by them. On Artix-7
  such clocks run on fabric routing and Vivado does not time them against the
  100 MHz clock. `uart_baud_gen` makes the same pulses, used as enables; every
  flop is on `CLK100MHZ`.
- **valid/ready handshakes.** With a single clock domain the four-phase
  `rx_finish`/`rx_ack` mailbox and its synchronizers are no longer needed. RX
  holds a byte until `rx_ready` and still flags `rx_overrun` if the next one is
  lost; TX takes a byte on `tx_valid && tx_ready`.
- RX synchronizer runs at 100 MHz; the majority vote, the start-edge handling and
  the early-start carry-over in the stop bit are unchanged.
- Plain ports instead of `uart_if`; `OVERSAMPLING_RATE` is a module parameter;
  `calc_parity` returns 0 instead of `'Z` when parity is off.
- There were no Gowin primitives, so nothing else was vendor-specific.

## Protocol

All values little-endian; pixels, weights and outputs are int16.

| Host sends | Board replies |
|------------|---------------|
| `P` | `P` W H C F (u16 each) SHIFT (u8) |
| `W` f c U[0][0] .. U[3][3] | `K`, or `E 01` if f/c is out of range |
| `S`, then H·W·C pixels (row, column, channel) | `S`, then 8 bytes per output tile (y00 y01 y10 y11), then `D` status; or `E 02` if a weight tile is missing |
| other | `E 03` |
| stops sending for 0.5 s inside a command | `E 04`; inside a frame this also resets the core (weights must be reloaded) |

`U` is the transformed weight tile `G g Gᵀ` scaled by 2^SHIFT, as the core expects.
Tiles come in `winograd_stream_top` order (tile row, tile column, filter); on
odd output sizes the masked border elements are 0. Status bits: 0 output FIFO
overflow, 1 UART RX overrun, 2 framing error during the frame.

LEDs: 0 frame running, 1 weights loaded, 2 FIFO overflow, 3 RX overrun,
4 framing error, 5 RX activity, 6 TX activity, 7 heartbeat. `CPU_RESET` resets everything.

## Simulation

```powershell
pwsh -File sim/run_uart_sim.ps1          # add -Gui to open uart_board_tb in xsim
uv run python/uart_test.py --check-sim sim/out/uart/uart_frame_dump.txt
```

- `tb/uart_loopback_tb.sv`: RX at nominal and ±2.5% baud, with and without gaps;
  64 TX bytes back to back; overrun.
- `tb/uart_board_tb.sv`: the whole board top through its UART pins (1 Mbaud to
  keep it short), 7x8 image, 2 channels, 2 filters. Every reply byte is checked,
  including the error codes and both timeouts, and the frame bytes are compared
  with a second `winograd_stream_top` fed the same data directly. The last frame
  is dumped so the Python decoder and golden model can be checked on it.

The dump contains bytes decoded from the simulated UART RX line, including the
frame reply and status byte. The nonzero-reference check uses an explicit loop:
Vivado 2026.1 `xelab` hangs after static elaboration on the equivalent queue
`sum() with (int'(item != 0))` expression, even with the dump block removed.
