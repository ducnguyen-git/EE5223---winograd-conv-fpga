"""Run Winograd and direct-convolution RTL checks with isolated builds and generated vectors."""
import os
from pathlib import Path
try:
    import resource  # POSIX only; used to disable core dumps of expected-failure runs
except ImportError:
    resource = None
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))
from generate_vectors import generate_verification_suite


def main():
    # Expected-failure checks should not leave simulator core dumps behind.
    if resource is not None:
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    with tempfile.TemporaryDirectory(prefix="winograd-regression-") as directory:
        temp = Path(directory)
        env = {**os.environ, "CCACHE_DIR": str(temp / "ccache")}
        sources = sorted(str(p) for p in (ROOT / "rtl").glob("*.sv"))
        sources += sorted(str(p) for p in (ROOT / "baseline").glob("*.sv"))
        cases = [("input_transform_tb", {}), ("output_transform_tb", {}), ("parameter_widths_tb", {}), ("input_reuse_tb", {}),
                 ("input_reuse_tb", {"CACHE_CHANNELS": 5})]
        cases += [("line_buffer_tb", {}), ("stream_top_tb", {}),
                  ("stream_top_tb", {"IMAGE_WIDTH": 4, "IMAGE_HEIGHT": 4, "CHANNELS": 1, "FILTERS": 1}),
                  ("stream_top_tb", {"IMAGE_WIDTH": 8, "IMAGE_HEIGHT": 6, "CHANNELS": 2, "FILTERS": 2}),
                  # Odd output sizes: border tiles must cover the last row/column.
                  ("stream_top_tb", {"IMAGE_WIDTH": 5, "IMAGE_HEIGHT": 8, "CHANNELS": 2, "FILTERS": 1}),
                  ("stream_top_tb", {"IMAGE_WIDTH": 8, "IMAGE_HEIGHT": 5, "CHANNELS": 1, "FILTERS": 2})]
        # Direct-convolution baseline: random groups plus full-range sums.
        cases += [("direct_conv_tb", {"CIN": cin, "SHIFT_BITS": shift})
                  for cin, shift in [(1, 6), (4, 6), (64, 0), (64, 20)]]
        cases += [("width_guard_tb", {"GUARD": 0})]
        cases += [("winograd_core_tb", {"CIN": cin, "INSERT_GAPS": gaps})
                  for cin, gaps in [(1, 0), (4, 0), (4, 1), (64, 1)]]
        cases += [("winograd_core_tb", {"CIN": 1, "INSERT_GAPS": 0, "PARALLEL_DSPS": dsps})
                  for dsps in (4, 8)]
        # Expected failures: each configuration must stop with this message.
        expected_failures = {
            ("winograd_core_tb", 4): "supports only PARALLEL_DSPS=16",
            ("winograd_core_tb", 8): "supports only PARALLEL_DSPS=16",
            ("width_guard_tb", 1): "Accumulator width must cover MAX_CHANNELS",
            ("width_guard_tb", 2): "Invalid Winograd input/product widths",
            ("width_guard_tb", 3): "Invalid output transform widths or shift",
            ("width_guard_tb", 4): "Direct baseline accumulator width must cover",
        }
        cases += [("width_guard_tb", {"GUARD": guard}) for guard in (1, 2, 3, 4)]
        for index, (top, parameters) in enumerate(cases):
            build = temp / f"build-{index}"
            command = ["verilator", "--binary", "--assert", "--timing", "-Wno-fatal",
                       "--top-module", top, "--Mdir", str(build)]
            command += [f"-G{k}={v}" for k, v in parameters.items()]
            command += sources + [str(ROOT / "tb" / f"{top}.sv")]
            result = subprocess.run(command, cwd=ROOT, env=env, capture_output=True, text=True)
            if result.returncode:
                sys.exit(result.stdout + result.stderr)
            run = [str(build / f"V{top}")]
            if top == "winograd_core_tb":
                vectors = temp / f"vectors-{index}"
                generate_verification_suite(num_tiles=50, cin=parameters["CIN"], tb_dir=str(vectors))
                run.append(f"+VECTOR_DIR={vectors}")
            result = subprocess.run(run, cwd=ROOT, capture_output=True, text=True, timeout=30)
            key = (top, parameters.get("PARALLEL_DSPS", parameters.get("GUARD")))
            if key in expected_failures:
                message = expected_failures[key]
                if result.returncode == 0 or message not in result.stdout + result.stderr:
                    sys.exit(f"FAIL: {top} {parameters} was not rejected with '{message}'")
                print(f"PASS: rejected {top} {parameters}")
                continue
            if result.returncode:
                sys.exit(result.stdout + result.stderr)
            print(f"PASS: {top} {parameters}")
            if top == "winograd_core_tb" and parameters == {"CIN": 1, "INSERT_GAPS": 0}:
                expected = vectors / "expected_output.hex"
                lines = expected.read_text().splitlines()
                lines[0] = f"{int(lines[0], 16) ^ 1:04x}"
                expected.write_text("\n".join(lines) + "\n")
                result = subprocess.run(run, cwd=ROOT, capture_output=True, text=True, timeout=30)
                if result.returncode == 0 or "Mismatches detected" not in result.stdout + result.stderr:
                    sys.exit("FAIL: corrupted expected output did not fail the simulation")
                print("PASS: corrupted expected output returns failure")
        print("All RTL regressions passed.")


if __name__ == "__main__":
    main()
