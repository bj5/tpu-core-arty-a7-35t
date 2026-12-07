"""
Run Iris (4 -> 8 -> 3 MLP) inference on the Arty A7-35T TPU FPGA.
"""

from __future__ import annotations

import argparse
import os
import time

import numpy as np

from tpu_driver import (
    ACT_LEAKY_RELU,
    ACT_RELU,
    TPUDriver,
    pack_weight_matrix_to_bram,
)

DEFAULT_NPZ = os.path.join(
    os.path.dirname(__file__), "..", "tb", "top", "Iris", "iris_tpu_test.npz"
)


def run_iris(
    drv: TPUDriver,
    npz_path: str = DEFAULT_NPZ,
    weight_mode: str = "bram",
) -> dict[str, float | int]:
    data = np.load(npz_path)
    W1, W2 = data["W1"], data["W2"]
    b1, b2 = data["b1"], data["b2"]
    shift1 = int(data["shift1"])
    shift2 = int(data["shift2"])
    leak_shift = int(data["leak_shift"])
    X_test = data["X_test"]
    y_test = data["y_test"]
    y_ref = data["y_ref"]
    n_samples = len(y_test)

    drv.ping()
    drv.reset()
    _ = drv.read_cycles()

    l1_base_tile = 0
    l2_base_tile = 1
    if weight_mode == "bram":
        w1_bytes, l2_base_tile = pack_weight_matrix_to_bram(W1, base_tile=l1_base_tile)
        w2_bytes, _ = pack_weight_matrix_to_bram(W2, base_tile=l2_base_tile)
        drv.write_weight_bulk(0, w1_bytes + w2_bytes)

    ref_matches = 0
    true_matches = 0
    cycles_per_sample: list[int] = []
    t0 = time.perf_counter()

    for i in range(n_samples):
        x_row = X_test[i : i + 1]
        hidden = drv.run_layer_batch(
            x_row,
            W1,
            b1,
            shift=shift1,
            act_sel=ACT_RELU,
            leak_shift=0,
            weight_mode=weight_mode,
            bram_base_tile=l1_base_tile,
        )
        out = drv.run_layer_batch(
            hidden,
            W2,
            b2,
            shift=shift2,
            act_sel=ACT_LEAKY_RELU,
            leak_shift=leak_shift,
            weight_mode=weight_mode,
            bram_base_tile=l2_base_tile,
        )
        cycles = drv.read_cycles()
        cycles_per_sample.append(cycles)

        pred = int(np.argmax(out[0, :3].astype(np.int32)))
        ref_matches += int(pred == int(y_ref[i]))
        true_matches += int(pred == int(y_test[i]))

    wall_s = time.perf_counter() - t0
    if ref_matches != n_samples:
        raise AssertionError(
            f"Iris bit-exact mismatch: {ref_matches}/{n_samples} matched y_ref"
        )

    return {
        "samples": n_samples,
        "ref_matches": ref_matches,
        "true_matches": true_matches,
        "avg_cycles": float(np.mean(cycles_per_sample)),
        "min_cycles": int(np.min(cycles_per_sample)),
        "max_cycles": int(np.max(cycles_per_sample)),
        "wall_s": wall_s,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Run Iris inference on Arty A7-35T TPU")
    parser.add_argument("--port", required=True, help="Serial port (e.g. /dev/ttyUSB1 or COM4)")
    parser.add_argument("--baud", type=int, default=921600)
    parser.add_argument("--npz", default=DEFAULT_NPZ)
    parser.add_argument("--weight-mode", choices=("bram", "uart"), default="bram")
    args = parser.parse_args()

    drv = TPUDriver.open_serial(port=args.port, baud=args.baud)
    try:
        res = run_iris(drv, npz_path=args.npz, weight_mode=args.weight_mode)
    finally:
        drv.close()

    print(
        f"Iris PASS ({args.weight_mode}): "
        f"{res['ref_matches']}/{res['samples']} bit-exact vs y_ref, "
        f"{res['true_matches']}/{res['samples']} accuracy, "
        f"cycles={res['avg_cycles']:.1f} (min={res['min_cycles']}, max={res['max_cycles']}), "
        f"wall={res['wall_s']:.2f}s"
    )


if __name__ == "__main__":
    main()
