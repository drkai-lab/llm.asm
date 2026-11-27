#!/usr/bin/env python3
"""Unit-test the Phase B2 INT8 KV kernels (kv8_store_row / kv8_dot /
kv8_saxpy in shared/transformer.asm) against a NumPy reference.

Usage: python3 scripts/test_kv8.py [path-to-test_kv8-binary]
Build: link test_kv8.o with syscalls.o + transformer.o (transformer.o
needs its externs satisfied: math.o, matmul.o, threads.o, tokenizer.o).
"""
import struct
import subprocess
import sys

import numpy as np

N = 128


def main():
    bin_path = sys.argv[1] if len(sys.argv) > 1 else "build/test_kv8"
    rng = np.random.default_rng(20261127)
    x = rng.normal(0.0, 1.7, size=N).astype(np.float32)
    x[3] = 0.0
    x[17] = 25.0  # amax outlier
    q = rng.normal(0.0, 1.0, size=N).astype(np.float32)
    out0 = rng.normal(0.0, 0.5, size=N).astype(np.float32)
    kraw = rng.integers(-127, 128, size=N).astype(np.int8)

    inp = x.tobytes() + q.tobytes() + out0.tobytes() + kraw.tobytes()
    res = subprocess.run([bin_path], input=inp, capture_output=True, check=True)
    out = res.stdout
    assert len(out) == N + 4 + 4 + N * 4, f"bad output size {len(out)}"
    kq = np.frombuffer(out[:N], dtype=np.int8).astype(np.int32)
    scale = struct.unpack("<f", out[N:N + 4])[0]
    dot = struct.unpack("<f", out[N + 4:N + 8])[0]
    sax = np.frombuffer(out[N + 8:], dtype=np.float32)

    # Reference store: scale = amax/127, q = round(x/scale) clipped
    amax = float(np.max(np.abs(x)))
    ref_scale = amax / 127.0
    ref_kq = np.clip(np.rint(x / ref_scale), -127, 127).astype(np.int32)
    print(f"scale: asm={scale:.8g} ref={ref_scale:.8g}")
    n_bad = int(np.sum(kq != ref_kq))
    max_off = int(np.max(np.abs(kq - ref_kq))) if N else 0
    print(f"store_row: mismatched lanes={n_bad}/{N} max_off={max_off}")

    ref_dot = float(np.dot(q.astype(np.float64), kraw.astype(np.float64)))
    print(f"dot: asm={dot:.6f} ref={ref_dot:.6f} diff={abs(dot - ref_dot):.2e}")

    ref_sax = out0 + np.float32(0.375) * kraw.astype(np.float32)
    sax_diff = float(np.max(np.abs(sax - ref_sax)))
    print(f"saxpy: max_abs_diff={sax_diff:.2e}")

    ok = (abs(scale - ref_scale) < 1e-7 and n_bad == 0
          and abs(dot - ref_dot) < 1e-3 and sax_diff < 1e-5)
    print("PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
