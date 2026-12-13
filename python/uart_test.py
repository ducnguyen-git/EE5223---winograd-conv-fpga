# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "pyserial>=3.5", "matplotlib"]
# ///
"""
Interactive UART test for the Winograd accelerator on the Nexys A7.

Talks to board/nexys_a7_top.sv (protocol in board/uart_winograd_bridge.sv):
asks the board for its image size, loads transformed weights, streams an image,
receives the output tiles and compares every value with the Python fixed-point
golden model (the same model python/cifar10_verify.py checks the RTL against).

Run from the repository root (uv fetches Python and the packages):
  uv run python/uart_test.py                      # pick a COM port, then a prompt
  uv run python/uart_test.py --port COM5 --run    # one random frame, exit code = result
  uv run python/uart_test.py --port COM5 --run --cifar 7 --plot
  uv run python/uart_test.py --selftest           # golden model only, no board

Prompt commands:
  ping                     read the board's dimensions
  weights [SEED]           quantize and load a filter bank (Sobel, Laplacian, ... + random)
  frame [random [SEED] | cifar IDX | ramp]   stream one image and check the result
  loop N                   N random frames back to back
  plot on|off              show input / FPGA output / difference after each frame
  save FILE.npz            keep the last image, weights, FPGA and golden outputs
  help, quit
"""

import argparse
import sys
import threading
import time
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))
from fixed_point import input_transform_2d, output_transform_2d  # noqa: E402

ERRORS = {1: "filter/channel index out of range", 2: "not every weight tile is loaded",
          3: "unknown command", 4: "timeout in the middle of a command (frame aborted, weights cleared)"}
CMD_TIMEOUT_S = 0.6          # the board abandons a half-sent command after 0.5 s


class BoardError(RuntimeError):
    pass


# --------------------------------------------------------------------- golden model
def golden_tiles(d, U_int, shift):
    """Expected output tiles in the order the board sends them.

    d: (H, W, C) signed pixels, U_int: (F, C, 4, 4). Returns (T, 2, 2) int64 with
    T = tile_rows * tile_cols * F (tile-major, filter-minor), masked border
    elements set to 0, exactly as winograd_stream_top drives y_tile. When an
    output dimension is odd the last tile is computed one pixel earlier and only
    its new row/column is kept.
    """
    h, w, c = d.shape
    f_count = U_int.shape[0]
    oh, ow = h - 2, w - 2
    tile_rows, tile_cols = (oh + 1) // 2, (ow + 1) // 2
    out = np.zeros((tile_rows * tile_cols * f_count, 2, 2), dtype=np.int64)
    k = 0
    for t in range(tile_rows * tile_cols):
        out_row, out_col = (t // tile_cols) * 2, (t % tile_cols) * 2
        partial_row = oh % 2 == 1 and out_row == oh - 1
        partial_col = ow % 2 == 1 and out_col == ow - 1
        r0, c0 = out_row - partial_row, out_col - partial_col
        V = [input_transform_2d(d[r0:r0 + 4, c0:c0 + 4, ch].astype(np.int64)) for ch in range(c)]
        for f in range(f_count):
            raw = sum(output_transform_2d(V[ch] * U_int[f, ch]) for ch in range(c))
            if shift > 0:
                raw = np.right_shift(raw + (1 << (shift - 1)), shift)
            y = np.clip(raw, -32768, 32767)
            for r in range(2):
                for cc in range(2):
                    if not ((partial_row and r == 1) or (partial_col and cc == 1)):
                        out[k, r, cc] = y[1 if partial_row else r, 1 if partial_col else cc]
            k += 1
    return out


def tiles_to_maps(tiles, h, w, f_count):
    """(T, 2, 2) board tiles -> (F, H-2, W-2) feature maps."""
    oh, ow = h - 2, w - 2
    tile_cols = (ow + 1) // 2
    maps = np.zeros((f_count, oh, ow), dtype=np.int64)
    for k, tile in enumerate(tiles):
        f, t = k % f_count, k // f_count
        out_row, out_col = (t // tile_cols) * 2, (t % tile_cols) * 2
        for r in range(2):
            for c in range(2):
                if out_row + r < oh and out_col + c < ow:
                    maps[f, out_row + r, out_col + c] = tile[r, c]
    return maps


def make_weights(f_count, c_count, shift, seed):
    """Float 3x3 kernels and their quantized transforms U = round(G g G^T * 2^shift)."""
    from cifar10_verify import filter_bank, quantize_weights
    if c_count == 3:
        names, kernels = filter_bank(f_count, seed)
    else:
        rng = np.random.default_rng(seed)
        kernels = rng.uniform(-0.5, 0.5, size=(f_count, c_count, 3, 3))
        names = [f"random #{i}" for i in range(f_count)]
    return names, kernels, quantize_weights(kernels, shift)


_cifar = None


def cifar_image(index, h, w, c):
    """CIFAR-10 test image as signed pixels (uint8 - 128), cropped to the board size."""
    global _cifar
    if _cifar is None:
        from cifar10_verify import download_cifar, load_cifar
        _cifar = load_cifar(download_cifar(ROOT / "data" / "cifar10"), "test")
    images, labels = _cifar
    img = images[index].astype(np.int64) - 128
    if img.shape[0] < h or img.shape[1] < w or img.shape[2] < c:
        raise ValueError(f"CIFAR images are 32x32x3; the board wants {h}x{w}x{c}")
    return img[:h, :w, :c], int(labels[index])


def selftest():
    """Golden-model checks that need no board."""
    from cifar10_verify import golden_fixed_point
    rng = np.random.default_rng(1)
    for h, w, c, f in [(32, 32, 3, 8), (8, 6, 2, 2), (10, 12, 1, 3)]:   # even outputs
        d = rng.integers(-128, 128, size=(h, w, c))
        _, _, U = make_weights(f, c, 6, seed=h)
        ref = golden_fixed_point(d[None], U, 6)[0]
        got = tiles_to_maps(golden_tiles(d, U, 6), h, w, f)
        assert np.array_equal(ref, got), (h, w, c, f)
    # Odd output sizes: every interior value still matches a whole-image model
    # wherever the shifted border tile is not involved.
    d = rng.integers(-128, 128, size=(7, 9, 2))
    _, _, U = make_weights(2, 2, 6, seed=3)
    tiles = golden_tiles(d, U, 6)
    assert tiles.shape == (3 * 4 * 2, 2, 2)
    ref = golden_fixed_point(d[None, :6, :8], U, 6)[0]              # 4x6 even part
    assert np.array_equal(tiles_to_maps(tiles, 7, 9, 2)[:, :4, :6], ref)
    print("selftest passed: tile-order golden model matches cifar10_verify.golden_fixed_point")


def check_sim(path):
    """Decode a frame captured by tb/uart_board_tb.sv exactly as from the board."""
    # The header line has 5 numbers and every later line 1, so read tokens, not columns.
    nums = np.array(Path(path).read_text().split(), dtype=np.int64)
    w, h, c, f, shift = (int(v) for v in nums[:5])
    pos = 5
    U = nums[pos:pos + f * c * 16].reshape(f, c, 4, 4)
    pos += U.size
    d = nums[pos:pos + h * w * c].reshape(h, w, c)
    pos += d.size
    raw = bytes(int(v) for v in nums[pos:])
    tiles = ((h - 1) // 2) * ((w - 1) // 2) * f
    if raw[:1] != b"S" or raw[1 + tiles * 8:1 + tiles * 8 + 1] != b"D":
        sys.exit("capture does not look like an 'S' ... 'D' frame")
    fpga = np.frombuffer(raw[1:1 + tiles * 8], dtype="<i2").astype(np.int64).reshape(tiles, 2, 2)
    golden = golden_tiles(d, U, shift)
    dims = dict(width=w, height=h, channels=c, filters=f, shift=shift)
    ok = compare(fpga, golden, [f"filter {i}" for i in range(f)], raw[-1], 0.0, dims)
    sys.exit(0 if ok else 1)


# ---------------------------------------------------------------------- serial link
class Board:
    def __init__(self, port, baud):
        import serial
        self.baud = baud
        self.ser = serial.Serial(port, baudrate=baud, bytesize=8, parity="N", stopbits=1,
                                 timeout=0.1, write_timeout=5)
        if hasattr(self.ser, "set_buffer_size"):              # Windows driver buffers
            self.ser.set_buffer_size(rx_size=1 << 20, tx_size=1 << 16)
        self.dims = None

    def close(self):
        self.ser.close()

    def byte_time(self, n):
        return n * 10.0 / self.baud

    def read_exact(self, n, timeout):
        data = bytearray()
        deadline = time.monotonic() + timeout
        while len(data) < n:
            chunk = self.ser.read(min(n - len(data), max(1, self.ser.in_waiting)))
            data += chunk
            if not chunk and time.monotonic() > deadline:
                raise BoardError(f"timeout: received {len(data)} of {n} bytes")
        return bytes(data)

    def check_reply(self, first, expected):
        if first == b"E":
            code = self.read_exact(1, 1.0)[0]
            raise BoardError(f"board error {code}: {ERRORS.get(code, 'unknown')}")
        if first != expected:
            raise BoardError(f"unexpected reply {first!r}, wanted {expected!r}")

    def resync(self):
        """Let any half-received command time out, then drop stale bytes."""
        time.sleep(CMD_TIMEOUT_S)
        self.ser.reset_input_buffer()

    def ping(self):
        self.ser.write(b"P")
        self.check_reply(self.read_exact(1, 1.0), b"P")
        raw = self.read_exact(9, 1.0)
        w, h, c, f = np.frombuffer(raw[:8], dtype="<u2")
        self.dims = dict(width=int(w), height=int(h), channels=int(c), filters=int(f), shift=raw[8])
        return self.dims

    def load_weights(self, U_int):
        f_count, c_count = U_int.shape[:2]
        for f in range(f_count):
            for c in range(c_count):
                payload = bytes([ord("W"), f, c]) + U_int[f, c].astype("<i2").tobytes()
                self.ser.write(payload)
                self.check_reply(self.read_exact(1, 1.0 + self.byte_time(len(payload))), b"K")

    def run_frame(self, d):
        """Stream one image; returns ((T, 2, 2) tiles, status byte, seconds)."""
        dims = self.dims
        h, w, c, f = dims["height"], dims["width"], dims["channels"], dims["filters"]
        tiles = ((h - 1) // 2) * ((w - 1) // 2) * f
        payload = d.astype("<i2").tobytes()           # row, column, channel order
        t0 = time.monotonic()
        self.ser.write(b"S")
        self.check_reply(self.read_exact(1, 1.0), b"S")

        # Write pixels from a thread while this one collects output tiles: the
        # board starts sending before the image is complete and has no flow control.
        write_error = []

        def writer():
            try:
                for i in range(0, len(payload), 256):
                    self.ser.write(payload[i:i + 256])
            except Exception as exc:  # noqa: BLE001 - reported below
                write_error.append(exc)

        thread = threading.Thread(target=writer, daemon=True)
        thread.start()
        budget = 2.0 + 1.5 * self.byte_time(len(payload) + tiles * 8 + 2)
        try:
            raw = self.read_exact(tiles * 8, budget)
            tail = self.read_exact(1, 1.0)
        finally:
            thread.join(timeout=budget)
        if write_error:
            raise BoardError(f"write failed: {write_error[0]}")
        if tail == b"E":
            code = self.read_exact(1, 1.0)[0]
            raise BoardError(f"board error {code}: {ERRORS.get(code, 'unknown')}")
        if tail != b"D":
            raise BoardError(f"expected end of frame 'D', got {tail!r}")
        status = self.read_exact(1, 1.0)[0]
        values = np.frombuffer(raw, dtype="<i2").astype(np.int64).reshape(tiles, 2, 2)
        return values, status, time.monotonic() - t0


# ----------------------------------------------------------------------- reporting
def compare(fpga, golden, names, status, seconds, dims):
    mism = fpga != golden
    f_count = dims["filters"]
    print(f"  {fpga.size} values in {seconds:.2f} s; status byte 0x{status:02x}"
          + ("" if status == 0 else "  (" + ", ".join(
              s for b, s in [(1, "FIFO overflow"), (2, "RX overrun"), (4, "RX framing error")]
              if status & b) + ")"))
    for f in range(f_count):
        sel = np.arange(fpga.shape[0]) % f_count == f
        bad = int(mism[sel].sum())
        diff = int(np.abs(fpga[sel] - golden[sel]).max())
        print(f"  filter {f} {names[f]:<22} {'OK' if bad == 0 else f'{bad} mismatches'}"
              + ("" if bad == 0 else f", max |diff| {diff}"))
    ok = not mism.any() and status == 0
    print("  PASS: FPGA output is bit-exact with the golden model" if ok else
          f"  FAIL: {int(mism.sum())} of {fpga.size} values differ")
    return ok


def show_plot(d, fpga_maps, golden_maps, names, title):
    import matplotlib.pyplot as plt
    f_show = min(4, fpga_maps.shape[0])
    fig, ax = plt.subplots(f_show, 3, figsize=(9, 2.8 * f_show), squeeze=False)
    for f in range(f_show):
        lim = max(1, np.abs(golden_maps[f]).max())
        ax[f, 0].imshow(golden_maps[f], cmap="gray", vmin=-lim, vmax=lim)
        ax[f, 0].set_title(f"{names[f]}\ngolden model", fontsize=9)
        ax[f, 1].imshow(fpga_maps[f], cmap="gray", vmin=-lim, vmax=lim)
        ax[f, 1].set_title("FPGA over UART", fontsize=9)
        diff = fpga_maps[f] - golden_maps[f]
        im = ax[f, 2].imshow(diff, cmap="coolwarm", vmin=-max(1, np.abs(diff).max()),
                             vmax=max(1, np.abs(diff).max()))
        ax[f, 2].set_title("FPGA - golden", fontsize=9)
        fig.colorbar(im, ax=ax[f, 2], fraction=0.046)
        for a in ax[f]:
            a.set_xticks([])
            a.set_yticks([])
    fig.suptitle(title)
    fig.tight_layout()
    plt.show()


# --------------------------------------------------------------------------- session
class Session:
    def __init__(self, board, seed, plot):
        self.board, self.seed, self.plot = board, seed, plot
        self.names = self.U = self.last = None

    def ping(self):
        dims = self.board.ping()
        print(f"  board: {dims['height']}x{dims['width']} image, {dims['channels']} channel(s), "
              f"{dims['filters']} filter(s), output shift {dims['shift']}")

    def weights(self, seed=None):
        if self.board.dims is None:
            self.ping()
        dims = self.board.dims
        seed = self.seed if seed is None else seed
        self.names, _, self.U = make_weights(dims["filters"], dims["channels"], dims["shift"], seed)
        t0 = time.monotonic()
        self.board.load_weights(self.U)
        print(f"  loaded {self.U.shape[0] * self.U.shape[1]} weight tiles in "
              f"{time.monotonic() - t0:.2f} s: {', '.join(self.names)}")

    def image(self, kind, arg):
        dims = self.board.dims
        h, w, c = dims["height"], dims["width"], dims["channels"]
        if kind == "cifar":
            d, label = cifar_image(int(arg), h, w, c)
            return d, f"CIFAR-10 test #{arg} (class {label})"
        if kind == "ramp":
            r, cc, ch = np.meshgrid(np.arange(h), np.arange(w), np.arange(c), indexing="ij")
            return ((r * 7 + cc * 3 + ch * 50) % 256 - 128).astype(np.int64), "ramp"
        seed = int(arg) if arg is not None else int(np.random.default_rng().integers(1 << 31))
        return np.random.default_rng(seed).integers(-128, 128, size=(h, w, c)), f"random seed {seed}"

    def frame(self, kind="random", arg=None):
        if self.U is None:
            self.weights()
        d, title = self.image(kind, arg)
        print(f"  frame: {title}")
        fpga, status, seconds = self.board.run_frame(d)
        dims = self.board.dims
        golden = golden_tiles(d, self.U, dims["shift"])
        ok = compare(fpga, golden, self.names, status, seconds, dims)
        h, w, f = dims["height"], dims["width"], dims["filters"]
        self.last = dict(image=d, U=self.U, fpga=tiles_to_maps(fpga, h, w, f),
                         golden=tiles_to_maps(golden, h, w, f))
        if self.plot:
            show_plot(d, self.last["fpga"], self.last["golden"], self.names, title)
        return ok

    def repl(self):
        print("Type 'help' for commands.")
        while True:
            try:
                words = input("winograd> ").split()
            except EOFError:
                return
            if not words:
                continue
            cmd, args = words[0].lower(), words[1:]
            try:
                if cmd in ("quit", "exit", "q"):
                    return
                elif cmd == "help":
                    print(__doc__.split("Prompt commands:")[1])
                elif cmd == "ping":
                    self.ping()
                elif cmd == "weights":
                    self.weights(int(args[0]) if args else None)
                elif cmd == "frame":
                    self.frame(args[0] if args else "random", args[1] if len(args) > 1 else None)
                elif cmd == "loop":
                    n = int(args[0]) if args else 10
                    passed = sum(self.frame() for _ in range(n))
                    print(f"  {passed}/{n} frames bit-exact")
                elif cmd == "plot":
                    self.plot = bool(args) and args[0] == "on"
                    print(f"  plotting {'on' if self.plot else 'off'}")
                elif cmd == "save":
                    if self.last is None:
                        print("  no frame yet")
                    else:
                        np.savez(args[0] if args else "uart_frame.npz", **self.last)
                        print(f"  saved {args[0] if args else 'uart_frame.npz'}")
                else:
                    print(f"  unknown command {cmd!r}; type 'help'")
            except BoardError as exc:
                print(f"  {exc}; resynchronizing")
                self.board.resync()
                if "weights cleared" in str(exc):
                    self.U = None
            except (ValueError, IndexError) as exc:
                print(f"  {exc}")


def choose_port():
    from serial.tools import list_ports
    ports = sorted(list_ports.comports(), key=lambda p: p.device)
    if not ports:
        sys.exit("No COM ports found. Connect the Nexys A7 (USB PROG/UART) and try again.")
    for i, p in enumerate(ports, start=1):
        print(f"{i}: {p.device} - {p.description}")
    # The FT2232 shows two ports; the UART is usually the second (higher) one.
    choice = input(f"Select port number [{len(ports)}]: ").strip() or str(len(ports))
    return ports[int(choice) - 1].device


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", help="serial port, e.g. COM5 (asks if omitted)")
    parser.add_argument("--baud", type=int, default=115200, help="must match the bitstream (default 115200)")
    parser.add_argument("--seed", type=int, default=2026, help="filter bank seed (default 2026)")
    parser.add_argument("--run", action="store_true", help="ping, load weights, one frame, then exit")
    parser.add_argument("--cifar", type=int, help="with --run: CIFAR-10 test image index instead of random")
    parser.add_argument("--frames", type=int, default=1, help="with --run: number of frames")
    parser.add_argument("--plot", action="store_true", help="plot each frame")
    parser.add_argument("--selftest", action="store_true", help="check the golden model only (no board)")
    parser.add_argument("--check-sim", type=Path, metavar="DUMP",
                        help="decode sim/out/uart/uart_frame_dump.txt from tb/uart_board_tb.sv")
    args = parser.parse_args()

    if args.selftest:
        selftest()
        return
    if args.check_sim:
        check_sim(args.check_sim)
    board = Board(args.port or choose_port(), args.baud)
    print(f"Opened {board.ser.port} at {args.baud} baud (8N1)")
    session = Session(board, args.seed, args.plot)
    try:
        board.resync()
        session.ping()
        if not args.run:
            session.repl()
            return
        session.weights()
        ok = all(session.frame("cifar" if args.cifar is not None else "random",
                               None if args.cifar is None else args.cifar + i)
                 for i in range(args.frames))
        sys.exit(0 if ok else 1)
    except BoardError as exc:
        sys.exit(f"Board error: {exc}")
    finally:
        board.close()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nDisconnected.")
