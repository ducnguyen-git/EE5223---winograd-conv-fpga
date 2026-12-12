"""
CIFAR-10 end-to-end check: RTL (Verilator) vs Python golden model vs float convolution.

Each CIFAR-10 image (32x32 RGB) is quantized the same way as the existing test
vectors (signed INT16 pixels in -128..127, U = G g G^T quantized as round(U*64),
output shifted right by 6 with rounding and INT16 saturation). A bank of 3x3x3
filters is applied with:

  1. the RTL streaming accelerator (rtl/winograd_stream_top.sv, via
     tb/cifar_stream_tb.sv and Verilator),
  2. the Python fixed-point golden model (python/fixed_point.py transforms),
  3. a float64 direct convolution with the unquantized kernels.

It prints a per-image table and an overall verdict, and writes a CSV, a text
summary and PNG figures to the output directory.

Examples (run from the repository root):
  python3 python/cifar10_verify.py                       # 10 test images, 8 filters
  python3 python/cifar10_verify.py --num-images 100 --gaps
  python3 python/cifar10_verify.py --no-rtl              # Python only (no Verilator)
  python3 python/cifar10_verify.py --show                # also open the figures
"""

import argparse
import csv
import hashlib
import io
import os
import pickle
import re
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.request
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))
from fixed_point import input_transform_2d, output_transform_2d, transform_weight_offline  # noqa: E402

CIFAR_FILE = "cifar-10-python.tar.gz"
CIFAR_MD5 = "c58f30108f718f92721af3b95e74349a"
CIFAR_URLS = [
    "https://www.cs.toronto.edu/~kriz/cifar-10-python.tar.gz",  # official
    "https://storage.googleapis.com/tensorflow/tf-keras-datasets/cifar-10-python.tar.gz",  # Keras mirror
]
CLASSES = ["airplane", "automobile", "bird", "cat", "deer",
           "dog", "frog", "horse", "ship", "truck"]

U_SCALE_BITS = 6          # default: U stored as round(U * 2^6), RTL SHIFT_BITS = 6 (--frac-bits)
PIXEL_OFFSET = 128        # uint8 0..255 -> signed -128..127, like the random vectors
BT = np.array([[1, 0, -1, 0], [0, 1, 1, 0], [0, -1, 1, 0], [0, 1, 0, -1]], dtype=np.int64)
AT = np.array([[1, 1, 1, 0], [0, 1, -1, -1]], dtype=np.int64)


# --------------------------------------------------------------------------- data
def download_cifar(data_dir):
    data_dir.mkdir(parents=True, exist_ok=True)
    archive = data_dir / CIFAR_FILE
    if archive.exists() and md5(archive) == CIFAR_MD5:
        return archive
    for url in CIFAR_URLS:
        try:
            print(f"Downloading CIFAR-10 (163 MB) from {url} ...")
            tmp = archive.with_suffix(".part")
            urllib.request.urlretrieve(url, tmp)
            if md5(tmp) != CIFAR_MD5:
                print("  checksum mismatch, trying next source")
                tmp.unlink()
                continue
            tmp.replace(archive)
            return archive
        except OSError as error:
            print(f"  failed: {error}")
    sys.exit(f"Could not download CIFAR-10. Put {CIFAR_FILE} into {data_dir} manually.")


def md5(path):
    digest = hashlib.md5()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


class _SafeUnpickler(pickle.Unpickler):
    """CIFAR batches are pickled dicts of bytes, lists and ndarrays; allow only those."""
    ALLOWED = {("numpy", "ndarray"), ("numpy", "dtype"),
               ("numpy.core.multiarray", "_reconstruct"), ("numpy._core.multiarray", "_reconstruct")}

    def find_class(self, module, name):
        if (module, name) in self.ALLOWED:
            return super().find_class(module, name)
        raise pickle.UnpicklingError(f"blocked pickle global {module}.{name}")


def load_cifar(archive, split):
    """Returns images (N, 32, 32, 3) uint8 and labels (N,)."""
    members = ["test_batch"] if split == "test" else [f"data_batch_{i}" for i in range(1, 6)]
    images, labels = [], []
    with tarfile.open(archive, "r:gz") as tar:
        for name in members:
            raw = tar.extractfile(f"cifar-10-batches-py/{name}").read()
            batch = _SafeUnpickler(io.BytesIO(raw), encoding="bytes").load()
            images.append(np.asarray(batch[b"data"], dtype=np.uint8).reshape(-1, 3, 32, 32))
            labels.append(np.asarray(batch[b"labels"]))
    return np.concatenate(images).transpose(0, 2, 3, 1), np.concatenate(labels)


# ------------------------------------------------------------------------ filters
def filter_bank(count, seed):
    """Named 3x3x3 kernels (float, shape (F, C=3, 3, 3)) plus seeded random ones."""
    luma = np.array([0.299, 0.587, 0.114])
    sobel_x = np.array([[-1, 0, 1], [-2, 0, 2], [-1, 0, 1]], float)
    laplace = np.array([[0, 1, 0], [1, -4, 1], [0, 1, 0]], float)
    gauss = np.array([[1, 2, 1], [2, 4, 2], [1, 2, 1]], float) / 16
    sharpen = np.array([[0, -1, 0], [-1, 5, -1], [0, -1, 0]], float)
    emboss = np.array([[-2, -1, 0], [-1, 1, 1], [0, 1, 2]], float)
    per_channel = lambda k, w: np.stack([wc * k for wc in w])  # noqa: E731
    named = [
        ("sobel_x (luma)", per_channel(sobel_x, luma)),
        ("sobel_y (luma)", per_channel(sobel_x.T, luma)),
        ("laplacian (luma)", per_channel(laplace, luma)),
        ("gaussian blur (avg)", per_channel(gauss, [1 / 3] * 3)),
        ("sharpen (R)", per_channel(sharpen, [1, 0, 0])),
        ("emboss (G)", per_channel(emboss, [0, 1, 0])),
    ]
    rng = np.random.default_rng(seed)
    while len(named) < count:
        named.append((f"random #{len(named) - 5}", rng.uniform(-0.5, 0.5, size=(3, 3, 3))))
    named = named[:count]
    return [n for n, _ in named], np.stack([k for _, k in named])


def quantize_weights(kernels, frac_bits):
    """U_int = round((G g G^T) * 2^frac_bits) as INT16, shape (F, C, 4, 4)."""
    U = np.array([[transform_weight_offline(g) for g in f] for f in kernels])
    U_int = np.round(U * (1 << frac_bits))
    if np.abs(U_int).max() > 32767:
        sys.exit("Transformed weights overflow INT16; use smaller kernels")
    return U_int.astype(np.int64)


# -------------------------------------------------------------------- golden model
def golden_fixed_point(d, U_int, frac_bits):
    """Bit-accurate Winograd model of the RTL for whole images.

    d: (N, H, W, C) int64 signed pixels; U_int: (F, C, 4, 4).
    Returns (N, F, H-2, W-2) int64 outputs after round/shift/saturate.
    Same arithmetic as fixed_point.py (V = B^T d B, M = U*V summed over channels,
    Y = A^T M A, (Y + 2^(s-1)) >> s, clip to INT16), vectorized over all tiles.
    """
    n, h, w, c = d.shape
    oh, ow = h - 2, w - 2
    if oh % 2 or ow % 2:
        raise ValueError("golden model expects an even output size")
    th, tw = oh // 2, ow // 2
    rows = (np.arange(th) * 2)[:, None] + np.arange(4)[None, :]      # (th, 4)
    cols = (np.arange(tw) * 2)[:, None] + np.arange(4)[None, :]      # (tw, 4)
    tiles = d[:, rows[:, None, :, None], cols[None, :, None, :], :]  # (N, th, tw, 4, 4, C)
    V = np.einsum("ij,ntwjkc,lk->ntwcil", BT, tiles, BT)              # B^T d B
    M = np.einsum("ntwcij,fcij->ntwfij", V, U_int)                    # sum over channels
    Y = np.einsum("ai,ntwfij,bj->ntwfab", AT, M, AT)                  # A^T M A
    if frac_bits > 0:
        Y = np.right_shift(Y + (1 << (frac_bits - 1)), frac_bits)
    Y = np.clip(Y, -32768, 32767)
    return Y.transpose(0, 3, 1, 4, 2, 5).reshape(n, -1, oh, ow)


def cross_check_with_fixed_point(d, U_int, golden, frac_bits, samples, seed):
    """Recompute random tiles with the per-tile functions from fixed_point.py."""
    rng = np.random.default_rng(seed)
    n, f_count = golden.shape[:2]
    th, tw = golden.shape[2] // 2, golden.shape[3] // 2
    for _ in range(samples):
        i, f, tr, tc = rng.integers(n), rng.integers(f_count), rng.integers(th), rng.integers(tw)
        raw = np.zeros((2, 2), dtype=np.int64)
        for ch in range(d.shape[3]):
            tile = d[i, 2 * tr:2 * tr + 4, 2 * tc:2 * tc + 4, ch]
            raw += output_transform_2d(input_transform_2d(tile) * U_int[f, ch])
        if frac_bits > 0:
            raw = np.right_shift(raw + (1 << (frac_bits - 1)), frac_bits)
        y = np.clip(raw, -32768, 32767)
        if not np.array_equal(y, golden[i, f, 2 * tr:2 * tr + 2, 2 * tc:2 * tc + 2]):
            sys.exit("Internal error: vectorized golden model disagrees with fixed_point.py")


def float_direct_conv(d, kernels):
    """float64 valid cross-correlation (same orientation as the RTL), (N, F, H-2, W-2)."""
    n, h, w, c = d.shape
    out = np.zeros((n, kernels.shape[0], h - 2, w - 2))
    x = d.astype(np.float64)
    for kr in range(3):
        for kc in range(3):
            patch = x[:, kr:kr + h - 2, kc:kc + w - 2, :]             # (N, oh, ow, C)
            out += np.einsum("nhwc,fc->nfhw", patch, kernels[:, :, kr, kc])
    return out


# ---------------------------------------------------------------------------- RTL
def verilator_version(binary):
    try:
        text = subprocess.run([binary, "--version"], capture_output=True, text=True).stdout
    except OSError:
        return None
    match = re.search(r"Verilator (\d+)\.(\d+)", text)
    return (int(match.group(1)), int(match.group(2))) if match else None


def to_hex16(values):
    return "\n".join(f"{int(v) & 0xFFFF:04x}" for v in values) + "\n"


def run_rtl(d, U_int, frac_bits, work, verilator, gaps):
    n, h, w, c = d.shape
    f_count = U_int.shape[0]
    version = verilator_version(verilator)
    if version is None:
        sys.exit(f"'{verilator}' not found. Install Verilator >= 5.050 or use --no-rtl.")
    if version < (5, 50):
        print(f"WARNING: Verilator {version[0]}.{version[1]:03d} found; this design needs >= 5.050 "
              "(5.020 from Ubuntu apt is known to fail).")
    vectors = work / "vectors"
    build = work / "rtl_build"
    vectors.mkdir(parents=True, exist_ok=True)
    (vectors / "pixels.hex").write_text(to_hex16(d.reshape(-1)))          # image, row, col, ch
    (vectors / "weights.hex").write_text(to_hex16(U_int.reshape(-1)))     # filter, ch, 4x4

    sources = sorted(str(p) for p in (ROOT / "rtl").glob("*.sv"))
    command = [verilator, "--binary", "--assert", "--timing", "-Wno-fatal", "-O3",
               "--top-module", "cifar_stream_tb", "--Mdir", str(build),
               f"-GIMAGE_WIDTH={w}", f"-GIMAGE_HEIGHT={h}", f"-GCHANNELS={c}", f"-GFILTERS={f_count}",
               f"-GSHIFT_BITS={frac_bits}"]
    command += sources + [str(ROOT / "tb" / "cifar_stream_tb.sv")]
    print("Building RTL with Verilator ...")
    t0 = time.time()
    result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True)
    if result.returncode:
        sys.exit("Verilator build failed:\n" + result.stdout[-4000:] + result.stderr[-4000:])
    print(f"  built in {time.time() - t0:.0f} s")
    print(f"Simulating {n} image(s) x {f_count} filter(s) ...")
    t0 = time.time()
    run = [str(build / "Vcifar_stream_tb"), f"+VECTOR_DIR={vectors}", f"+NUM_IMAGES={n}",
           f"+GAPS={int(gaps)}"]
    result = subprocess.run(run, cwd=ROOT, capture_output=True, text=True)
    if result.returncode:
        sys.exit("RTL simulation failed:\n" + result.stdout[-4000:] + result.stderr[-4000:])
    done = [line for line in result.stdout.splitlines() if line.startswith("DONE")]
    print(f"  {done[0] if done else 'simulation finished'} ({time.time() - t0:.1f} s wall)")

    out = np.full((n, f_count, h - 2, w - 2), np.iinfo(np.int64).min, dtype=np.int64)
    seen = np.zeros(out.shape, dtype=np.int64)
    data = np.loadtxt(vectors / "rtl_output.txt", dtype=np.int64, ndmin=2)
    img, flt, row, col, val = data.T
    out[img, flt, row, col] = val
    np.add.at(seen, (img, flt, row, col), 1)
    if (seen != 1).any():
        missing, dup = int((seen == 0).sum()), int((seen > 1).sum())
        sys.exit(f"RTL output coverage error: {missing} missing, {dup} duplicated pixels")
    return out


# ------------------------------------------------------------------------ metrics
def snr_db(reference, test):
    err = np.sum((test - reference) ** 2)
    sig = np.sum(reference ** 2)
    return float("inf") if err == 0 else 10 * np.log10(sig / err)


def make_figures(out_dir, images, labels, names, ref, golden, rtl, metrics, plot_images, show):
    try:
        import warnings
        import matplotlib
        warnings.filterwarnings("ignore", category=RuntimeWarning, module="matplotlib")
        if not show:
            matplotlib.use("Agg")
        import matplotlib.pyplot as plt
    except ImportError:
        print("matplotlib not installed: skipping figures (pip install matplotlib)")
        return []
    test = rtl if rtl is not None else golden
    test_name = "RTL" if rtl is not None else "Python fixed-point"
    files = []

    # Summary: error histogram, per-image SNR, per-filter SNR.
    fig, ax = plt.subplots(1, 3, figsize=(15, 4))
    err = (test - ref).ravel()
    ax[0].hist(err, bins=60, color="#3366aa")
    ax[0].set_title(f"{test_name} - float conv error (all pixels)")
    ax[0].set_xlabel("error (output LSB)")
    ax[0].set_yscale("log")
    ax[1].bar(range(len(metrics)), [m["snr_db"] for m in metrics], color="#3366aa")
    ax[1].set_title(f"SNR vs float per image ({test_name})")
    ax[1].set_xlabel("image index")
    ax[1].set_ylabel("dB")
    per_filter = [snr_db(ref[:, f], test[:, f]) for f in range(ref.shape[1])]
    finite = [v for v in per_filter if np.isfinite(v)]
    cap = (max(finite) if finite else 60) + 10
    ax[2].barh(range(len(names)), [v if np.isfinite(v) else cap for v in per_filter],
               color=["#3366aa" if np.isfinite(v) else "#33aa66" for v in per_filter])
    for k, v in enumerate(per_filter):
        if not np.isfinite(v):
            ax[2].text(cap, k, " exact", va="center", fontsize=8)
    ax[2].set_yticks(range(len(names)), names)
    ax[2].invert_yaxis()
    ax[2].set_title("SNR vs float per filter")
    ax[2].set_xlabel("dB")
    if rtl is not None:
        exact = 100 * np.mean(rtl == golden)
        fig.suptitle(f"RTL vs Python golden model: {exact:.4f}% bit-exact over {rtl.size:,} outputs")
    fig.tight_layout()
    path = out_dir / "summary.png"
    fig.savefig(path, dpi=110)
    files.append(path)

    # Side-by-side feature maps for the first few images.
    show_filters = min(4, ref.shape[1])
    for i in range(min(plot_images, images.shape[0])):
        cols = 4 if rtl is not None else 3
        fig, ax = plt.subplots(show_filters, cols + 1, figsize=(3 * (cols + 1), 2.8 * show_filters),
                               squeeze=False)
        for f in range(show_filters):
            ax[f, 0].imshow(images[i]) if f == 0 else ax[f, 0].axis("off")
            if f == 0:
                ax[f, 0].set_title(f"#{metrics[i]['index']} {CLASSES[labels[i]]}")
            lim = np.abs(ref[i, f]).max() or 1
            panels = [("float conv", ref[i, f], "gray", lim),
                      (test_name, test[i, f], "gray", lim),
                      (f"{test_name} - float", test[i, f] - ref[i, f], "coolwarm", None)]
            if rtl is not None:
                panels.append(("RTL - Python", rtl[i, f] - golden[i, f], "coolwarm", None))
            for j, (title, img, cmap, vlim) in enumerate(panels, start=1):
                if vlim is None:
                    vlim = max(np.abs(img).max(), 1)
                    im = ax[f, j].imshow(img, cmap=cmap, vmin=-vlim, vmax=vlim)
                    fig.colorbar(im, ax=ax[f, j], fraction=0.046)
                else:
                    ax[f, j].imshow(img, cmap=cmap, vmin=-vlim, vmax=vlim)
                ax[f, j].set_title(f"{names[f]}\n{title}" if j == 1 else title, fontsize=9)
            for a in ax[f]:
                a.set_xticks([])
                a.set_yticks([])
        fig.tight_layout()
        path = out_dir / f"feature_maps_img{metrics[i]['index']:05d}.png"
        fig.savefig(path, dpi=100)
        files.append(path)
    if show:
        plt.show()
    plt.close("all")
    return files


# --------------------------------------------------------------------------- main
def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--num-images", type=int, default=10, help="images to test (default 10)")
    parser.add_argument("--start", type=int, default=0, help="first image index (default 0)")
    parser.add_argument("--random", action="store_true", help="pick random images instead of a range")
    parser.add_argument("--split", choices=["test", "train"], default="test")
    parser.add_argument("--filters", type=int, default=8, help="number of filters (default 8)")
    parser.add_argument("--seed", type=int, default=2026)
    parser.add_argument("--frac-bits", type=int, default=U_SCALE_BITS,
                        help="fractional bits of U and RTL SHIFT_BITS (default 6, as in the repo vectors)")
    parser.add_argument("--data-dir", type=Path, default=ROOT / "data" / "cifar10")
    parser.add_argument("--out-dir", type=Path, default=ROOT / "results" / "cifar10")
    parser.add_argument("--verilator", default=os.environ.get("VERILATOR", "verilator"))
    parser.add_argument("--no-rtl", action="store_true", help="skip Verilator; compare Python vs float only")
    parser.add_argument("--gaps", action="store_true", help="insert random idle cycles in the pixel stream")
    parser.add_argument("--plot-images", type=int, default=3, help="feature-map figures to save (default 3)")
    parser.add_argument("--show", action="store_true", help="open the figures in a window")
    args = parser.parse_args()

    images, labels = load_cifar(download_cifar(args.data_dir), args.split)
    if args.random:
        index = np.sort(np.random.default_rng(args.seed).choice(len(images), args.num_images, replace=False))
    else:
        index = np.arange(args.start, min(args.start + args.num_images, len(images)))
    images, labels = images[index], labels[index]
    print(f"CIFAR-10 {args.split}: {len(index)} image(s), indices {index[0]}..{index[-1]}")

    names, kernels = filter_bank(args.filters, args.seed)
    d = images.astype(np.int64) - PIXEL_OFFSET                    # (N, 32, 32, 3), -128..127
    U_int = quantize_weights(kernels, args.frac_bits)

    golden = golden_fixed_point(d, U_int, args.frac_bits)
    cross_check_with_fixed_point(d, U_int, golden, args.frac_bits, samples=200, seed=args.seed)
    ref = float_direct_conv(d, kernels)
    rtl = None
    args.out_dir.mkdir(parents=True, exist_ok=True)
    if not args.no_rtl:
        if shutil.which(args.verilator) is None and not Path(args.verilator).exists():
            sys.exit(f"Verilator not found ('{args.verilator}'). Install it or run with --no-rtl.")
        rtl = run_rtl(d, U_int, args.frac_bits, args.out_dir / "work", args.verilator, args.gaps)

    test = rtl if rtl is not None else golden
    metrics = []
    for i in range(len(index)):
        m = {"index": int(index[i]), "label": CLASSES[labels[i]],
             "outputs": int(golden[i].size),
             "mse": float(np.mean((test[i] - ref[i]) ** 2)),
             "max_abs_err": float(np.abs(test[i] - ref[i]).max()),
             "snr_db": snr_db(ref[i], test[i]),
             "saturated": int(np.sum(np.abs(golden[i]) >= 32767))}
        if rtl is not None:
            m["rtl_mismatches"] = int(np.sum(rtl[i] != golden[i]))
            m["rtl_max_abs_diff"] = int(np.abs(rtl[i] - golden[i]).max())
        metrics.append(m)

    # ---- report
    test_name = "RTL" if rtl is not None else "Python fixed-point"
    lines = [f"Quantization: pixels uint8-128 (INT16), U = round(G g G^T * 2^{args.frac_bits}) (INT16), "
             f"output (Y + round) >> {args.frac_bits}, saturate to INT16", ""]
    head = f"{'img':>6} {'class':<11}"
    if rtl is not None:
        head += f" {'RTL==Py':>9} {'mismatch':>8}"
    head += f" {'MSE vs float':>12} {'max|err|':>9} {'SNR dB':>7}"
    lines += [head, "-" * len(head)]
    for m in metrics:
        row = f"{m['index']:>6} {m['label']:<11}"
        if rtl is not None:
            row += f" {'yes' if m['rtl_mismatches'] == 0 else 'NO':>9} {m['rtl_mismatches']:>8}"
        row += f" {m['mse']:>12.4f} {m['max_abs_err']:>9.3f} {m['snr_db']:>7.2f}"
        lines.append(row)
    lines.append("")
    lines.append(f"Per filter ({test_name} vs float):")
    for f, name in enumerate(names):
        snr = snr_db(ref[:, f], test[:, f])
        lines.append(f"  {name:<22} max |err| {np.abs(test[:, f] - ref[:, f]).max():7.3f}   "
                     f"SNR {'exact' if not np.isfinite(snr) else f'{snr:6.2f} dB'}")
    lines.append(f"Outputs compared: {golden.size:,} ({len(index)} images x {len(names)} filters x "
                 f"{golden.shape[2]}x{golden.shape[3]} pixels)")
    lines.append(f"{test_name} vs float conv: MSE {np.mean((test - ref) ** 2):.4f}, "
                 f"max |err| {np.abs(test - ref).max():.3f} LSB, SNR {snr_db(ref, test):.2f} dB, "
                 f"saturated outputs {int(np.sum(np.abs(golden) >= 32767))}")
    if rtl is not None:
        mism = int(np.sum(rtl != golden))
        lines.append(f"RTL vs Python golden: {golden.size - mism:,}/{golden.size:,} bit-exact "
                     f"({100 * (golden.size - mism) / golden.size:.4f}%), max |diff| "
                     f"{int(np.abs(rtl - golden).max())}")
        verdict = "PASS: RTL output is bit-exact with the Python golden model" if mism == 0 else \
            f"FAIL: {mism} RTL outputs differ from the Python golden model"
    else:
        verdict = "Python-only run (no RTL comparison; rerun without --no-rtl on Linux/WSL)"
    lines += ["", verdict]
    report = "\n".join(lines)
    print()
    print(report)

    (args.out_dir / "summary.txt").write_text(report + "\n")
    with open(args.out_dir / "per_image.csv", "w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=list(metrics[0].keys()))
        writer.writeheader()
        writer.writerows(metrics)
    files = make_figures(args.out_dir, images, labels, names, ref, golden, rtl, metrics,
                         args.plot_images, args.show)
    print(f"\nWrote {args.out_dir / 'summary.txt'}, per_image.csv"
          + (f" and {len(files)} figure(s)" if files else ""))
    sys.exit(0 if rtl is None or np.array_equal(rtl, golden) else 1)


if __name__ == "__main__":
    main()
