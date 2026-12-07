"""
Run MNIST (784 -> 64 -> 10 MLP) inference on the Arty A7-35T TPU FPGA.
"""

from __future__ import annotations

import argparse
import os
import time

import numpy as np

from tpu_driver import (
    ACT_BYPASS,
    ACT_RELU,
    ROWS,
    TPUDriver,
    pack_weight_matrix_to_bram,
)

DEFAULT_NPZ = os.path.join(
    os.path.dirname(__file__), "..", "tb", "top", "MNIST", "mnist_tpu_test.npz"
)
CUSTOM_NPZ = os.path.join(
    os.path.dirname(__file__), "..", "tb", "top", "MNIST", "mnist_custom_test.npz"
)


def run_mnist(
    drv: TPUDriver,
    npz_path: str = DEFAULT_NPZ,
    mode: str = "batch",
    max_samples: int | None = None,
) -> dict[str, float | int]:
    data = np.load(npz_path)
    W1, W2 = data["W1"], data["W2"]
    b1, b2 = data["b1"], data["b2"]
    shift1 = int(data["shift1"])
    shift2 = int(data["shift2"])
    X_test = data["X_test"]
    y_test = data["y_test"]
    y_ref = data["y_ref"]

    n_samples = len(y_test) if max_samples is None else min(len(y_test), max_samples)
    X_test = X_test[:n_samples]
    y_test = y_test[:n_samples]
    y_ref = y_ref[:n_samples]

    drv.ping()
    drv.reset()
    _ = drv.read_cycles()

    l1_base_tile = 0
    w1_bytes, l2_base_tile = pack_weight_matrix_to_bram(W1, base_tile=l1_base_tile)
    w2_bytes, total_tiles = pack_weight_matrix_to_bram(W2, base_tile=l2_base_tile)
    all_weights = w1_bytes + w2_bytes

    t_upload = time.perf_counter()
    drv.write_weight_bulk(0, all_weights)
    upload_s = time.perf_counter() - t_upload

    ref_matches = 0
    true_matches = 0
    batch_cycles: list[int] = []
    t0 = time.perf_counter()

    step = ROWS if mode == "batch" else 1
    for start in range(0, n_samples, step):
        end = min(start + step, n_samples)
        X_chunk = X_test[start:end]

        hidden = drv.run_layer_batch(
            X_chunk,
            W1,
            b1,
            shift=shift1,
            act_sel=ACT_RELU,
            weight_mode="bram",
            bram_base_tile=l1_base_tile,
        )
        out = drv.run_layer_batch(
            hidden,
            W2,
            b2,
            shift=shift2,
            act_sel=ACT_BYPASS,
            weight_mode="bram",
            bram_base_tile=l2_base_tile,
        )
        cycles = drv.read_cycles()
        batch_cycles.append(cycles)

        for j in range(end - start):
            idx = start + j
            pred = int(np.argmax(out[j, :10].astype(np.int32)))
            ref_matches += int(pred == int(y_ref[idx]))
            true_matches += int(pred == int(y_test[idx]))

    wall_s = time.perf_counter() - t0
    if ref_matches != n_samples:
        raise AssertionError(
            f"MNIST bit-exact mismatch: {ref_matches}/{n_samples} matched y_ref"
        )

    total_cycles = int(sum(batch_cycles))
    avg_cycles_sample = total_cycles / n_samples

    return {
        "samples": n_samples,
        "tiles": total_tiles,
        "weight_bytes": len(all_weights),
        "upload_s": upload_s,
        "ref_matches": ref_matches,
        "true_matches": true_matches,
        "total_cycles": total_cycles,
        "avg_cycles_per_sample": avg_cycles_sample,
        "min_batch_cycles": int(min(batch_cycles)),
        "max_batch_cycles": int(max(batch_cycles)),
        "compute_ms_100mhz": (avg_cycles_sample / 100_000.0),
        "wall_s": wall_s,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Run MNIST inference on Arty A7-35T TPU")
    parser.add_argument("--port", required=True, help="Serial port (e.g. /dev/ttyUSB1 or COM4)")
    parser.add_argument("--baud", type=int, default=921600)
    parser.add_argument("--npz", default=None)
    parser.add_argument("--custom", action="store_true", help="Use mnist_custom_test.npz")
    parser.add_argument("--mode", choices=("batch", "single"), default="batch")
    parser.add_argument("--samples", type=int, default=None)
    args = parser.parse_args()

    npz_path = args.npz or (CUSTOM_NPZ if args.custom else DEFAULT_NPZ)
    drv = TPUDriver.open_serial(port=args.port, baud=args.baud)
    try:
        res = run_mnist(drv, npz_path=npz_path, mode=args.mode, max_samples=args.samples)
    finally:
        drv.close()

    print(
        f"MNIST PASS ({args.mode}, {res['samples']} samples): "
        f"{res['ref_matches']}/{res['samples']} bit-exact vs y_ref, "
        f"acc={res['true_matches']}/{res['samples']}, "
        f"avg_cycles/sample={res['avg_cycles_per_sample']:.1f} "
        f"({res['compute_ms_100mhz']:.4f} ms @ 100 MHz), "
        f"batch_cycles=[{res['min_batch_cycles']}, {res['max_batch_cycles']}], "
        f"bram_upload={res['weight_bytes']}B in {res['upload_s']:.2f}s, "
        f"infer_wall={res['wall_s']:.2f}s"
    )


if __name__ == "__main__":
    main()
