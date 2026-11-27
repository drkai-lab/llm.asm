#!/usr/bin/env python3
"""Unit-test the pure-asm Q4_0 kernels (matmul_q4_0_range dispatch +
dequant_row_q4_0) against a NumPy reference dequantization.

Usage: python3 scripts/test_q4.py [path-to-test_q4-binary]
Build the binary with: nasm/ld as in the Makefile-style commands in the
repo README, or simply: make test-q4 (if wired) — see test_q4.asm header.
"""

import subprocess
import sys

import numpy as np

sys.path.insert(0, "scripts")
from export_weights import dequantize_matrix_q4_0, quantize_matrix_q4_0


def main():
    bin_path = sys.argv[1] if len(sys.argv) > 1 else "build/test_q4"
    rng = np.random.default_rng(20261127)

    K = 64
    M = 8
    x = rng.normal(0.0, 1.5, size=K).astype(np.float32)
    w_f32 = rng.normal(0.0, 0.5, size=(M, K)).astype(np.float32)
    # Include edge cases: an all-zero row and a row with one huge value
    w_f32[0, :] = 0.0
    w_f32[1, 17] = 40.0

    w_q4 = quantize_matrix_q4_0(w_f32)
    assert len(w_q4) == M * (K // 32) * 18
    w_dq = dequantize_matrix_q4_0(w_q4, M, K)

    row_bytes = w_q4[3 * 36:4 * 36]  # standalone row for dequant test = W row 3
    payload = x.tobytes() + w_q4 + row_bytes

    proc = subprocess.run([bin_path], input=payload, capture_output=True)
    if proc.returncode != 0:
        print(f"FAIL: test binary exited {proc.returncode}: {proc.stderr.decode(errors='replace')}")
        return 1
    out = np.frombuffer(proc.stdout, dtype=np.float32)
    expected_len = 8 + 64 + 8
    if len(out) != expected_len:
        print(f"FAIL: expected {expected_len} floats, got {len(out)}")
        return 1

    mm_out = out[0:8]
    dq_out = out[8:72]
    sub_out = out[72:80]

    ref_mm = w_dq @ x
    ref_dq = w_dq[3]

    ok = True
    d_mm = float(np.max(np.abs(mm_out - ref_mm)))
    print(f"matmul_q4_0_range full : max_abs_diff = {d_mm:.3e}")
    if d_mm > 2e-4:
        print(f"  FAIL: got {mm_out}, expected {ref_mm}")
        ok = False

    d_sub = float(np.max(np.abs(sub_out[2:6] - ref_mm[2:6])))
    print(f"matmul_q4_0_range sub  : max_abs_diff = {d_sub:.3e} (rows 2..6)")
    if d_sub > 2e-4 or np.any(sub_out[[0, 1, 6, 7]] != 0.0):
        print(f"  FAIL: got {sub_out}, expected rows 2..6 of {ref_mm}, rest 0")
        ok = False

    d_dq = float(np.max(np.abs(dq_out - ref_dq)))
    print(f"dequant_row_q4_0       : max_abs_diff = {d_dq:.3e}")
    if d_dq > 1e-6:
        print(f"  FAIL: got {dq_out}, expected {ref_dq}")
        ok = False

    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
