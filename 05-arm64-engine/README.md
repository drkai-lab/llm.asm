# asm-llm ARM64 port (05-arm64-engine)

AArch64 port of the llm.asm Qwen3 inference engine (`01-inference-engine/` +
`shared/`). It reads the same `.asmbin` files (v1 / v2 / v3, Q8_0 and Q4_0,
tied or untied lm_head) and generates **token-identical** output to the
x86-64 build. This is the shared foundation for the Pixel routes in
`~/workspace/llm-os/PIXEL-DESIGN.md` (E1–E2): the static binary drops
straight into the stock Pixel Linux terminal (Debian VM, route B), and the
same engine code is what a route-A bare-metal build would carry.

## Build

```sh
make            # -> build/asm-llm-arm64 (static aarch64 ELF, cross gcc)
make verify     # qemu-aarch64 token-parity checks vs recorded x86 output
```

Requires `gcc-aarch64-linux-gnu` and `qemu-user` on the host. The binary is
statically linked so it does not depend on the target VM's libc.

## Port structure and decisions

The x86 engine's internal interfaces were kept; only implementations moved:

| Part | x86 original | ARM64 port | Why |
|---|---|---|---|
| Compute kernels (matmul, math) | `shared/matmul.asm`, `shared/math.asm` (AVX2/FMA asm) | `src/kernels.S` — GNU as, NEON + SDOT | The kernels are the hot path and their FP accumulation order defines the numerics. Each 256-bit x86 op becomes a pair of 128-bit NEON ops in the same order; Q8 integer dots use SDOT (exact integer math), so matmul results track the x86 build bit-for-bit. |
| fp64 helpers (log/exp/sincos, RoPE tables, sampling) | inside `shared/math.asm` / `transformer.asm` | `src/fp64.c` | Same polynomials, same evaluation order as the x86 asm, compiled `-ffp-contract=off` with explicit `fma()` where the x86 code fuses. |
| Transformer, loader | `shared/transformer.asm` | `src/transformer.c` | Control flow only; every heavy operation calls the asm kernels. Same header parsing (v1/v2/v3), same arena layout order, same layer pointer walk. |
| Tokenizer (BPE + chat template) | `shared/tokenizer.asm` | `src/tokenizer.c` | Same Fibonacci-hash merge table probing and merge order. |
| Thread pool | `shared/threads.asm` | `src/threads.c` (pthreads) | Same ceiling-balanced partitioning; each output row/head is computed by exactly one thread with the same kernel, so results are thread-count independent. |
| CLI / generation loop | `01-inference-engine/main.asm` | `src/main.c` | Same flags, defaults, stats format and exit codes. |

Requires FEAT_DotProd (SDOT): present on Tensor G3/G4 (X3/X4, A510+) and
any ARMv8.2-A+dotprod / ARMv9 target. Build flags:
`-march=armv8.2-a+dotprod+fp16 -ffp-contract=off`.

## Verification (2026-11-28, qemu-aarch64 8.2.2 `-cpu max`, greedy, `-t 4`)

Reference = the x86-64 `build/asm-llm` on the same models/prompts.

| Model | Mode | Prompt | Result |
|---|---|---|---|
| Qwen3-0.6B Q8_0 (v2, fp16 scales) | chat | "The capital of France is", n=24 | **exact** — text `The capital of France is **Paris**.`, GEN_TOKENS `785,6722,315,9625,374,3070,59604,334,13` |
| Qwen3-0.6B Q8_0 (v2) | chat / raw | "Hi" | **exact** — GEN `9707,0,2585,646,358,7789` / `14582,198,32313,11,773,358,1184,311` |
| Qwen3-0.6B Q8_0 (v1, fp32 scales) | raw | "Hi" | **exact** — same GEN as v2 |
| Qwen3-0.6B Q4_0 (v3) | chat / raw | "Hi" | **exact** — GEN `9707,0,2585,646,358,7789` / `11,358,2776,264,5458,304,279,220` |
| Qwen3-4B Q4_0 (v3) | raw | "Hi", n=3, ctx 1024 | **exact** — GEN `804,11,323` (prefix of the x86 n=4 run) |
| Qwen3-0.6B Q8_0 | `--dump-logits` | "Hi" | max \|Δlogit\| = 5.7e-06 over 151,936 lanes, argmax identical (14582) |

Prompt tokenization also matches exactly in every run (PROMPT_TOKENS).
Kernel-level unit tests (dot/softmax/rmsnorm/silu/rope/Q8+Q4 matmul and
dequant against scalar references) pass under qemu.

### Bugs found by the unit tests (fixed)
- `softmax` / `silu_mul` called `fast_expf_neon` without saving LR (x30) —
  the return address was overwritten and the function re-entered itself.
- `dot_f32` kept its scalar tail sum in v25, which the vector chunk loop
  also used as a load register.
- Q4 kernels read the constant 8.0 via `adrp` without the `:lo12:` offset.

## Not ported / not verified

- **INT8 KV cache (`-kv8`)**: not ported. The ARM64 build always uses the
  FP32 KV cache and `model_init` fails with -5 if `-kv8` is given. This is
  the Phase-B2 feature of the x86 build; porting it is follow-up work.
- **Untied lm_head with a real model**: the code path (v3 `lm_head` section)
  is implemented and the loader handles it, but no untied model small
  enough for this VM was run end-to-end (native untied starts at
  Qwen3-8B, whose Q4 file does not fit this VM's RAM under TCG). Tied
  models exercise the identical matmul path with `emb` as the fallback.
- **Sampling paths** (`--temp`/`--topp`, `--chat` interactive loop):
  ported logic-for-logic (same xorshift64* PRNG) but only greedy decoding
  was token-compared.
- **Speed**: qemu-user/TCG numbers are *not* indicative of hardware. For
  reference only, on this throttled VM (≈1.5 effective cores): 0.6B Q8
  decode ≈ 0.44 tok/s, 0.6B Q4 ≈ 0.07 tok/s under TCG (Q4's FP32-activation
  GEMV translates poorly). Real-device expectations stay as the desk
  estimates in PIXEL-DESIGN.md; nothing here changes them.
- **Real hardware**: not yet run on a Pixel (route A or B). The static
  binary + a model file are all that route B needs; that check is next.
