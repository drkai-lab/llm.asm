/* ============================================================================
 * kernels.S — AArch64 (NEON + SDOT) compute kernels for the ARM64 port.
 *
 * Function-for-function port of ../../shared/matmul.asm and
 * ../../shared/math.asm (x86-64 AVX2/FMA). The x86 kernels use 256-bit
 * vectors; here each 8-lane operation is a pair of 128-bit NEON vectors
 * ("lo" = lanes 0..3, "hi" = lanes 4..7) and the floating-point
 * accumulation/reduction order of the x86 code is mirrored exactly, so
 * results match the x86 build bit-for-bit in the Q8/Q4 matmuls (integer
 * dots are exact) and to the same order everywhere else.
 *
 * AAPCS64 argument mapping is identical in order to the x86 SysV originals.
 * Vector registers v8..v15 are never used (their low halves are
 * callee-saved in AAPCS64); kernels keep live state in v16..v31.
 *
 * Requires FEAT_DotProd (SDOT): present on all Cortex cores in the target
 * devices (X3/X4, A510..A720) and on ARMv8.2-A+dotprod / ARMv9 baselines.
 * ==========================================================================*/

    .text

/* Load a broadcast fp32 constant: LDF vN.4s, symbol (clobbers x17) */
    .macro LDF dst, sym
    adrp    x17, \sym
    add     x17, x17, :lo12:\sym
    ld1r    {\dst}, [x17]
    .endm

/* ------------------------------------------------------------------ globals */
    .global matmul_set_fp16
    .global matmul_set_quant
    .global matmul_get_quant
    .global quantize_x_q8_0
    .global dequant_row_q8_0
    .global dequant_row_q4_0
    .global matmul_q8_0_range
    .global matmul_q4_0_range
    .global dot_f32
    .global saxpy_f32
    .global rmsnorm
    .global softmax
    .global silu_mul
    .global vec_add
    .global rope_apply

/* ============================================================================
 * void matmul_set_fp16(uint64 is_fp16)   /   matmul_set_quant / get_quant
 * ==========================================================================*/
matmul_set_fp16:
    adrp    x1, g_fp16_scales
    cmp     x0, #0
    cset    w0, ne
    str     w0, [x1, #:lo12:g_fp16_scales]
    ret

matmul_set_quant:
    adrp    x1, g_quant
    str     w0, [x1, #:lo12:g_quant]
    ret

matmul_get_quant:
    adrp    x0, g_quant
    ldr     w0, [x0, #:lo12:g_quant]
    ret

/* ============================================================================
 * void quantize_x_q8_0(const float *x, uint64 K)
 * Per 32-block: scale = amax * (1/127); q = round_nearest_even(x * 127/amax)
 * saturated to [-127,127] (mirrors quantize_x_q8_0 in matmul.asm).
 * Output globals: q8_xq (int8[K]), q8_xs (float[K/32]).
 * ==========================================================================*/
quantize_x_q8_0:
    mov     x2, x0                  /* x base */
    lsr     x3, x1, #5              /* nb = K / 32 */
    adrp    x4, q8_xq
    add     x4, x4, #:lo12:q8_xq
    adrp    x5, q8_xs
    add     x5, x5, #:lo12:q8_xs
    mov     x6, xzr                 /* b = 0 */
    movi    v31.16b, #0x81          /* -127 in every byte */
    adrp    x7, q8_inv127
    ldr     s26, [x7, #:lo12:q8_inv127]
    adrp    x7, q8_f127
    ldr     s27, [x7, #:lo12:q8_f127]
.q8q_lp:
    cmp     x6, x3
    b.hs    .q8q_done
    /* load 32 floats */
    ldr     q0, [x2], #16
    ldr     q1, [x2], #16
    ldr     q2, [x2], #16
    ldr     q3, [x2], #16
    ldr     q16, [x2], #16
    ldr     q17, [x2], #16
    ldr     q18, [x2], #16
    ldr     q19, [x2], #16
    /* amax over |x| (max is exact, order-free) */
    fabs    v20.4s, v0.4s
    fabs    v21.4s, v1.4s
    fmax    v20.4s, v20.4s, v21.4s
    fabs    v21.4s, v2.4s
    fabs    v22.4s, v3.4s
    fmax    v21.4s, v21.4s, v22.4s
    fabs    v22.4s, v16.4s
    fabs    v23.4s, v17.4s
    fmax    v22.4s, v22.4s, v23.4s
    fabs    v23.4s, v18.4s
    fabs    v24.4s, v19.4s
    fmax    v23.4s, v23.4s, v24.4s
    fmax    v20.4s, v20.4s, v21.4s
    fmax    v22.4s, v22.4s, v23.4s
    fmax    v20.4s, v20.4s, v22.4s
    fmaxv   s28, v20.4s             /* amax */
    fmul    s29, s28, s26            /* scale = amax * (1/127) */
    str     s29, [x5], #4
    /* inv = (amax == 0) ? 0 : 127 / amax */
    fdiv    s30, s27, s28
    fcmp    s28, #0.0
    b.ne    1f
    movi    d30, #0                 /* amax == 0 -> inv = 0 */
1:
    dup     v12.4s, v30.s[0]        /* inv broadcast */
    /* quantize 8 vectors of 4 -> 32 int8 */
    fmul    v0.4s, v0.4s, v12.4s
    fmul    v1.4s, v1.4s, v12.4s
    fmul    v2.4s, v2.4s, v12.4s
    fmul    v3.4s, v3.4s, v12.4s
    fmul    v16.4s, v16.4s, v12.4s
    fmul    v17.4s, v17.4s, v12.4s
    fmul    v18.4s, v18.4s, v12.4s
    fmul    v19.4s, v19.4s, v12.4s
    frinti  v0.4s, v0.4s
    frinti  v1.4s, v1.4s
    frinti  v2.4s, v2.4s
    frinti  v3.4s, v3.4s
    frinti  v16.4s, v16.4s
    frinti  v17.4s, v17.4s
    frinti  v18.4s, v18.4s
    frinti  v19.4s, v19.4s
    fcvtzs  v0.4s, v0.4s
    fcvtzs  v1.4s, v1.4s
    fcvtzs  v2.4s, v2.4s
    fcvtzs  v3.4s, v3.4s
    fcvtzs  v16.4s, v16.4s
    fcvtzs  v17.4s, v17.4s
    fcvtzs  v18.4s, v18.4s
    fcvtzs  v19.4s, v19.4s
    /* narrow s32 -> s16 -> s8 with saturation (== packssdw/packsswb) */
    sqxtn   v20.4h, v0.4s
    sqxtn2  v20.8h, v1.4s
    sqxtn   v21.4h, v2.4s
    sqxtn2  v21.8h, v3.4s
    sqxtn   v22.4h, v16.4s
    sqxtn2  v22.8h, v17.4s
    sqxtn   v23.4h, v18.4s
    sqxtn2  v23.8h, v19.4s
    sqxtn   v24.8b, v20.8h
    sqxtn2  v24.16b, v21.8h
    sqxtn   v25.8b, v22.8h
    sqxtn2  v25.16b, v23.8h
    smax    v24.16b, v24.16b, v31.16b   /* clamp >= -127 */
    smax    v25.16b, v25.16b, v31.16b
    str     q24, [x4], #16
    str     q25, [x4], #16
    add     x6, x6, #1
    b       .q8q_lp
.q8q_done:
    ret

/* ============================================================================
 * void dequant_row_q8_0(const void *row_ptr, float *out, uint64 K)
 * Scales sit after the K int8 values: fp32 (v1) or fp16 (v2) per g_fp16_scales.
 * ==========================================================================*/
dequant_row_q8_0:
    add     x3, x0, x2              /* scales ptr = row + K */
    lsr     x4, x2, #5              /* nb */
    mov     x5, xzr                 /* b */
    adrp    x6, g_fp16_scales
    ldr     w6, [x6, #:lo12:g_fp16_scales]
.dq8_lp:
    cmp     x5, x4
    b.hs    .dq8_done
    cbz     w6, 1f
    ldr     h0, [x3, x5, lsl #1]    /* fp16 scale */
    fcvt    s0, h0
    b       2f
1:
    ldr     s0, [x3, x5, lsl #2]    /* fp32 scale */
2:
    dup     v4.4s, v0.s[0]
    mov     x7, x5, lsl #5          /* byte offset = b*32 */
    add     x8, x0, x7              /* src int8 ptr */
    add     x9, x1, x7, lsl #2      /* dst float ptr */
    /* 32 int8 -> 32 float * scale */
    ldr     q0, [x8]
    ldr     q1, [x8, #16]
    sxtl    v16.8h, v0.8b
    sxtl2   v17.8h, v0.16b
    sxtl    v18.8h, v1.8b
    sxtl2   v19.8h, v1.16b
    sxtl    v20.4s, v16.4h
    sxtl2   v21.4s, v16.8h
    sxtl    v22.4s, v17.4h
    sxtl2   v23.4s, v17.8h
    sxtl    v24.4s, v18.4h
    sxtl2   v25.4s, v18.8h
    sxtl    v26.4s, v19.4h
    sxtl2   v27.4s, v19.8h
    scvtf   v20.4s, v20.4s
    scvtf   v21.4s, v21.4s
    scvtf   v22.4s, v22.4s
    scvtf   v23.4s, v23.4s
    scvtf   v24.4s, v24.4s
    scvtf   v25.4s, v25.4s
    scvtf   v26.4s, v26.4s
    scvtf   v27.4s, v27.4s
    fmul    v20.4s, v20.4s, v4.4s
    fmul    v21.4s, v21.4s, v4.4s
    fmul    v22.4s, v22.4s, v4.4s
    fmul    v23.4s, v23.4s, v4.4s
    fmul    v24.4s, v24.4s, v4.4s
    fmul    v25.4s, v25.4s, v4.4s
    fmul    v26.4s, v26.4s, v4.4s
    fmul    v27.4s, v27.4s, v4.4s
    str     q20, [x9]
    str     q21, [x9, #16]
    str     q22, [x9, #32]
    str     q23, [x9, #48]
    str     q24, [x9, #64]
    str     q25, [x9, #80]
    str     q26, [x9, #96]
    str     q27, [x9, #112]
    add     x5, x5, #1
    b       .dq8_lp
.dq8_done:
    ret

/* ============================================================================
 * Q4_0 helpers. One 8-value subgroup: v6.8b holds nibbles 0..15, v4.4s the
 * block scale, v20.4s the constant 8.0, x9 = x subgroup ptr.
 * Computes deq = (nibble - 8) * scale (separate sub+mul, like the x86 code)
 * and FMLA-accumulates into (v16, v17) with x[0..3] / x[4..7].
 * Clobbers v6..v7, v18, v19.
 * ==========================================================================*/
    .macro Q4_ACC
    ushll   v7.8h, v6.8b, #0
    ushll   v18.4s, v7.4h, #0
    ushll2  v19.4s, v7.8h, #0
    scvtf   v18.4s, v18.4s
    scvtf   v19.4s, v19.4s
    fsub    v18.4s, v18.4s, v20.4s
    fsub    v19.4s, v19.4s, v20.4s
    fmul    v18.4s, v18.4s, v4.4s
    fmul    v19.4s, v19.4s, v4.4s
    ldr     q7, [x9]
    fmla    v16.4s, v18.4s, v7.4s
    ldr     q7, [x9, #16]
    fmla    v17.4s, v19.4s, v7.4s
    .endm

/* ============================================================================
 * void dequant_row_q4_0(const void *row_ptr, float *out, uint64 K)
 * GGUF Q4_0 blocks of 18 bytes: [fp16 scale][16 nibble bytes] per 32 values.
 * value[j] = low nibble of byte j, value[j+16] = high nibble of byte j.
 * ==========================================================================*/
dequant_row_q4_0:
    lsr     x3, x2, #5              /* nb */
    mov     x4, xzr                 /* b */
    adrp    x5, q4_eight
    add     x5, x5, :lo12:q4_eight
    ld1r    {v20.4s}, [x5]
    movi    v21.16b, #0x0F
.dq4_lp:
    cmp     x4, x3
    b.hs    .dq4_done
    mov     x6, #18
    madd    x6, x4, x6, x0          /* blk = row + b*18 */
    mov     x7, x4, lsl #7
    add     x7, x1, x7              /* out + b*128 bytes */
    ldr     h0, [x6]
    fcvt    s0, h0
    dup     v4.4s, v0.s[0]          /* scale */
    /* elems 0..7: low nibbles of bytes 0..7 -> out[0..7] */
    ldr     d6, [x6, #2]
    and     v6.8b, v6.8b, v21.8b
    mov     x9, x7
    ushll   v7.8h, v6.8b, #0
    ushll   v18.4s, v7.4h, #0
    ushll2  v19.4s, v7.8h, #0
    scvtf   v18.4s, v18.4s
    scvtf   v19.4s, v19.4s
    fsub    v18.4s, v18.4s, v20.4s
    fsub    v19.4s, v19.4s, v20.4s
    fmul    v18.4s, v18.4s, v4.4s
    fmul    v19.4s, v19.4s, v4.4s
    str     q18, [x9]
    str     q19, [x9, #16]
    /* elems 8..15: low nibbles of bytes 8..15 */
    ldr     d6, [x6, #10]
    and     v6.8b, v6.8b, v21.8b
    ushll   v7.8h, v6.8b, #0
    ushll   v18.4s, v7.4h, #0
    ushll2  v19.4s, v7.8h, #0
    scvtf   v18.4s, v18.4s
    scvtf   v19.4s, v19.4s
    fsub    v18.4s, v18.4s, v20.4s
    fsub    v19.4s, v19.4s, v20.4s
    fmul    v18.4s, v18.4s, v4.4s
    fmul    v19.4s, v19.4s, v4.4s
    str     q18, [x7, #32]
    str     q19, [x7, #48]
    /* elems 16..23: high nibbles of bytes 0..7 */
    ldr     d6, [x6, #2]
    ushr    v6.8b, v6.8b, #4
    ushll   v7.8h, v6.8b, #0
    ushll   v18.4s, v7.4h, #0
    ushll2  v19.4s, v7.8h, #0
    scvtf   v18.4s, v18.4s
    scvtf   v19.4s, v19.4s
    fsub    v18.4s, v18.4s, v20.4s
    fsub    v19.4s, v19.4s, v20.4s
    fmul    v18.4s, v18.4s, v4.4s
    fmul    v19.4s, v19.4s, v4.4s
    str     q18, [x7, #64]
    str     q19, [x7, #80]
    /* elems 24..31: high nibbles of bytes 8..15 */
    ldr     d6, [x6, #10]
    ushr    v6.8b, v6.8b, #4
    ushll   v7.8h, v6.8b, #0
    ushll   v18.4s, v7.4h, #0
    ushll2  v19.4s, v7.8h, #0
    scvtf   v18.4s, v18.4s
    scvtf   v19.4s, v19.4s
    fsub    v18.4s, v18.4s, v20.4s
    fsub    v19.4s, v19.4s, v20.4s
    fmul    v18.4s, v18.4s, v4.4s
    fmul    v19.4s, v19.4s, v4.4s
    str     q18, [x7, #96]
    str     q19, [x7, #112]
    add     x4, x4, #1
    b       .dq4_lp
.dq4_done:
    ret

/* ============================================================================
 * void matmul_q4_0_range(const void *W, const float *x, float *out,
 *                        uint64 K, uint64 r0, uint64 r1)
 * Q4_0 x FP32 GEMV (accuracy-first, FP32 activations), row stride (K/32)*18.
 * Single 8-lane accumulator pair, subgroups in x86 order:
 *   low(bytes 0..7), low(bytes 8..15), high(bytes 0..7), high(bytes 8..15).
 * ==========================================================================*/
matmul_q4_0_range:
    sub     x6, x5, x4              /* rows_left = r1 - r0 */
    cmp     x6, #0
    b.le    .mq4_ret
    add     x2, x2, x4, lsl #2      /* out_ptr = out + r0*4 */
    lsr     x7, x3, #5
    mov     x8, #18
    mul     x7, x7, x8              /* row_stride */
    madd    x14, x4, x7, x0         /* w_cur = W + r0*row_stride */
    lsr     x10, x3, #5             /* nb */
    adrp    x11, q4_eight
    add     x11, x11, :lo12:q4_eight
    ld1r    {v20.4s}, [x11]
    movi    v21.16b, #0x0F
.mq4_row:
    eor     v16.16b, v16.16b, v16.16b
    eor     v17.16b, v17.16b, v17.16b
    mov     x11, x14                /* blk_ptr */
    mov     x12, x1                 /* x_ptr (advances 128B per block) */
    mov     x13, x10                /* blocks left */
.mq4_blk:
    cbz     x13, .mq4_reduce
    ldr     h0, [x11]
    fcvt    s0, h0
    dup     v4.4s, v0.s[0]          /* scale */
    /* sub 0: low nibbles bytes 0..7, x + 0 */
    ldr     d6, [x11, #2]
    and     v6.8b, v6.8b, v21.8b
    mov     x9, x12
    Q4_ACC
    /* sub 1: low nibbles bytes 8..15, x + 32 */
    ldr     d6, [x11, #10]
    and     v6.8b, v6.8b, v21.8b
    add     x9, x12, #32
    Q4_ACC
    /* sub 2: high nibbles bytes 0..7, x + 64 */
    ldr     d6, [x11, #2]
    ushr    v6.8b, v6.8b, #4
    add     x9, x12, #64
    Q4_ACC
    /* sub 3: high nibbles bytes 8..15, x + 96 */
    ldr     d6, [x11, #10]
    ushr    v6.8b, v6.8b, #4
    add     x9, x12, #96
    Q4_ACC
    add     x11, x11, #18
    add     x12, x12, #128
    sub     x13, x13, #1
    b       .mq4_blk
.mq4_reduce:
    /* ((l0+l1)+(l2+l3)) + ((l4+l5)+(l6+l7)) — same tree as x86 vhaddps x2 */
    faddp   v16.4s, v16.4s, v17.4s
    faddp   v16.4s, v16.4s, v16.4s
    faddp   s0, v16.2s
    str     s0, [x2], #4
    add     x14, x14, x7
    sub     x6, x6, #1
    cbnz    x6, .mq4_row
.mq4_ret:
    ret

/* ============================================================================
 * Q8_0 SDOT block body: one 32-element block.
 *   x10 = q8_xq block ptr, x11 = weight block ptr (both advanced by 32)
 *   v26 = [sw0*sx0, sw1*sx1, sw2*sx2, sw3*sx3]; \lane selects this block's
 *   scale product. Accumulates into the (\alo, \ahi) pair.
 * The SDOT lane layout matches the x86 vpmaddubsw+vpmaddwd partials exactly:
 * lane j of the low result = dot of elements 4j..4j+3 (elements 0..15),
 * lane j of the high result = elements 16+4j..16+4j+3.
 * ==========================================================================*/
    .macro Q8_BLK alo, ahi, lane
    ldr     q28, [x10]
    ldr     q29, [x10, #16]
    ldr     q30, [x11]
    ldr     q31, [x11, #16]
    dup     v27.4s, v26.s[\lane]
    eor     v6.16b, v6.16b, v6.16b
    sdot    v6.4s, v28.16b, v30.16b
    eor     v7.16b, v7.16b, v7.16b
    sdot    v7.4s, v29.16b, v31.16b
    scvtf   v6.4s, v6.4s
    scvtf   v7.4s, v7.4s
    fmla    \alo\().4s, v6.4s, v27.4s
    fmla    \ahi\().4s, v7.4s, v27.4s
    add     x10, x10, #32
    add     x11, x11, #32
    .endm

/* Reduce the 4 accumulator pairs ((A0+A1)+(A2+A3)) and the 8 lanes with the
 * x86 hadd tree ((l0+l1)+(l2+l3)) + ((l4+l5)+(l6+l7)); store to [x2], #4. */
    .macro Q8_REDUCE_STORE
    fadd    v16.4s, v16.4s, v18.4s
    fadd    v17.4s, v17.4s, v19.4s
    fadd    v20.4s, v20.4s, v22.4s
    fadd    v21.4s, v21.4s, v23.4s
    fadd    v16.4s, v16.4s, v20.4s
    fadd    v17.4s, v17.4s, v21.4s
    faddp   v16.4s, v16.4s, v17.4s
    faddp   v16.4s, v16.4s, v16.4s
    faddp   s0, v16.2s
    str     s0, [x2], #4
    .endm

    .macro Q8_ZERO_ACC
    eor     v16.16b, v16.16b, v16.16b
    eor     v17.16b, v17.16b, v17.16b
    eor     v18.16b, v18.16b, v18.16b
    eor     v19.16b, v19.16b, v19.16b
    eor     v20.16b, v20.16b, v20.16b
    eor     v21.16b, v21.16b, v21.16b
    eor     v22.16b, v22.16b, v22.16b
    eor     v23.16b, v23.16b, v23.16b
    .endm

/* ============================================================================
 * void matmul_q8_0_range(const void *W, const float *x, float *out,
 *                        uint64 K, uint64 r0, uint64 r1)
 * FAST_Q8 path: activations pre-quantized by quantize_x_q8_0 into the
 * q8_xq/q8_xs globals. INT8xINT8 via SDOT; dispatches to Q4 when g_quant==1.
 * Mirrors the x86 1-row x 4-block structure (4 accumulator pairs, tail
 * blocks into pair 0) so FP accumulation order matches the x86 build.
 * ==========================================================================*/
matmul_q8_0_range:
    adrp    x6, g_quant
    ldr     w6, [x6, #:lo12:g_quant]
    cmp     w6, #1
    b.eq    matmul_q4_0_range
    subs    x6, x5, x4              /* rows_left */
    b.le    .mq8_ret
    add     x2, x2, x4, lsl #2      /* out_ptr */
    and     x13, x3, #~127          /* K128 = K & ~127 */
    adrp    x15, q8_xq
    add     x15, x15, #:lo12:q8_xq
    adrp    x16, q8_xs
    add     x16, x16, #:lo12:q8_xs
    adrp    x7, g_fp16_scales
    ldr     w7, [x7, #:lo12:g_fp16_scales]
    cbnz    w7, .mq8_fp16

    /* ---- v1: FP32 scales, row_stride = K + (K >> 3) ---- */
    add     x7, x3, x3, lsr #3
    madd    x14, x4, x7, x0         /* w_cur */
.mq8_row32:
    add     x17, x14, x7            /* w_next */
    add     x8, x14, x3             /* s_cur = w_cur + K */
    Q8_ZERO_ACC
    mov     x9, xzr                 /* b_q */
    mov     x12, xzr                /* b_s (scale byte offset) */
.mq8_chk32:
    cmp     x9, x13
    b.hs    .mq8_tail32
    ldr     q24, [x8, x12]          /* 4 fp32 weight scales */
    ldr     q25, [x16, x12]         /* 4 fp32 activation scales */
    fmul    v26.4s, v24.4s, v25.4s
    add     x10, x15, x9
    add     x11, x14, x9
    Q8_BLK  v16, v17, 0
    Q8_BLK  v18, v19, 1
    Q8_BLK  v20, v21, 2
    Q8_BLK  v22, v23, 3
    add     x9, x9, #128
    add     x12, x12, #16
    b       .mq8_chk32
.mq8_tail32:
    cmp     x9, x3
    b.hs    .mq8_red32
    ldr     s24, [x8, x12]
    ldr     s25, [x16, x12]
    fmul    s26, s24, s25
    dup     v26.4s, v26.s[0]
    add     x10, x15, x9
    add     x11, x14, x9
    Q8_BLK  v16, v17, 0
    add     x9, x9, #32
    add     x12, x12, #4
    b       .mq8_tail32
.mq8_red32:
    Q8_REDUCE_STORE
    mov     x14, x17
    sub     x6, x6, #1
    cbnz    x6, .mq8_row32
    ret

    /* ---- v2: FP16 scales, row_stride = K + (K >> 4) ---- */
.mq8_fp16:
    add     x7, x3, x3, lsr #4
    madd    x14, x4, x7, x0         /* w_cur */
.mq8_row16:
    add     x17, x14, x7            /* w_next */
    add     x8, x14, x3             /* s_cur = w_cur + K */
    Q8_ZERO_ACC
    mov     x9, xzr                 /* b_q */
    mov     x12, xzr                /* b_s (fp16 scale byte offset) */
.mq8_chk16:
    cmp     x9, x13
    b.hs    .mq8_tail16
    ldr     d24, [x8, x12]          /* 4 fp16 weight scales */
    fcvtl   v24.4s, v24.4h
    add     x1, x16, x12, lsl #1    /* fp32 act-scale addr (index = b_s/2) */
    ldr     q25, [x1]               /* 4 fp32 activation scales */
    fmul    v26.4s, v24.4s, v25.4s
    add     x10, x15, x9
    add     x11, x14, x9
    Q8_BLK  v16, v17, 0
    Q8_BLK  v18, v19, 1
    Q8_BLK  v20, v21, 2
    Q8_BLK  v22, v23, 3
    add     x9, x9, #128
    add     x12, x12, #8
    b       .mq8_chk16
.mq8_tail16:
    cmp     x9, x3
    b.hs    .mq8_red16
    ldr     h24, [x8, x12]
    fcvt    s24, h24
    add     x1, x16, x12, lsl #1
    ldr     s25, [x1]
    fmul    s26, s24, s25
    dup     v26.4s, v26.s[0]
    add     x10, x15, x9
    add     x11, x14, x9
    Q8_BLK  v16, v17, 0
    add     x9, x9, #32
    add     x12, x12, #2
    b       .mq8_tail16
.mq8_red16:
    Q8_REDUCE_STORE
    mov     x14, x17
    sub     x6, x6, #1
    cbnz    x6, .mq8_row16
.mq8_ret:
    ret

/* ============================================================================
 * float dot_f32(const float *a, const float *b, uint64 n)
 * Mirrors dot_f32_avx2: 4 accumulator pairs over 32-element chunks, same
 * combine + hadd reduction tree. n is a multiple of 32 in-contract
 * (head_dim); a scalar tail covers other n.
 * ==========================================================================*/
dot_f32:
    Q8_ZERO_ACC
    mov     x5, x0                  /* a ptr */
    mov     x6, x1                  /* b ptr */
    mov     x4, x2                  /* remaining */
    eor     v26.16b, v26.16b, v26.16b                  /* scalar tail sum */
.dt32:
    cmp     x4, #32
    b.lo    .dt_tail
    /* group 0: elements 0..7 -> acc pair (v16, v17) */
    ldr     q0, [x5]
    ldr     q1, [x5, #16]
    ldr     q24, [x6]
    ldr     q25, [x6, #16]
    fmla    v16.4s, v0.4s, v24.4s
    fmla    v17.4s, v1.4s, v25.4s
    /* group 1: elements 8..15 -> acc pair (v18, v19) */
    ldr     q0, [x5, #32]
    ldr     q1, [x5, #48]
    ldr     q24, [x6, #32]
    ldr     q25, [x6, #48]
    fmla    v18.4s, v0.4s, v24.4s
    fmla    v19.4s, v1.4s, v25.4s
    /* group 2: elements 16..23 -> acc pair (v20, v21) */
    ldr     q0, [x5, #64]
    ldr     q1, [x5, #80]
    ldr     q24, [x6, #64]
    ldr     q25, [x6, #80]
    fmla    v20.4s, v0.4s, v24.4s
    fmla    v21.4s, v1.4s, v25.4s
    /* group 3: elements 24..31 -> acc pair (v22, v23) */
    ldr     q0, [x5, #96]
    ldr     q1, [x5, #112]
    ldr     q24, [x6, #96]
    ldr     q25, [x6, #112]
    fmla    v22.4s, v0.4s, v24.4s
    fmla    v23.4s, v1.4s, v25.4s
    add     x5, x5, #128
    add     x6, x6, #128
    sub     x4, x4, #32
    b       .dt32
.dt_tail:
    cbz     x4, .dt_red
    ldr     s0, [x5], #4
    ldr     s1, [x6], #4
    fmadd   s26, s0, s1, s26
    sub     x4, x4, #1
    b       .dt_tail
.dt_red:
    fadd    v16.4s, v16.4s, v18.4s
    fadd    v17.4s, v17.4s, v19.4s
    fadd    v20.4s, v20.4s, v22.4s
    fadd    v21.4s, v21.4s, v23.4s
    fadd    v16.4s, v16.4s, v20.4s
    fadd    v17.4s, v17.4s, v21.4s
    faddp   v16.4s, v16.4s, v17.4s
    faddp   v16.4s, v16.4s, v16.4s
    faddp   s0, v16.2s
    fadd    s0, s0, s26
    ret

/* ============================================================================
 * void saxpy_f32(float *dst, const float *src, uint64 n, float alpha)
 * dst[i] += alpha * src[i]
 * ==========================================================================*/
saxpy_f32:
    dup     v4.4s, v0.s[0]
    mov     x3, x2
.sx_lp:
    cmp     x3, #4
    b.lo    .sx_tail
    ldr     q5, [x0]
    ldr     q6, [x1], #16
    fmla    v5.4s, v4.4s, v6.4s
    str     q5, [x0], #16
    sub     x3, x3, #4
    b       .sx_lp
.sx_tail:
    cbz     x3, .sx_done
    ldr     s5, [x0]
    ldr     s6, [x1], #4
    fmadd   s5, s0, s6, s5
    str     s5, [x0], #4
    sub     x3, x3, #1
    b       .sx_tail
.sx_done:
    ret

/* ============================================================================
 * fast_expf_neon — internal. v0.4s -> v0.4s, clobbers v1..v5 and x17 only.
 * Bit-faithful port of fast_expf_avx2: clamp, round(x*log2e), Cody-Waite
 * reduction, degree-6 Horner, 2^k via exponent bits, underflow flush mask.
 * ==========================================================================*/
fast_expf_neon:
    LDF     v4.4s, f_exp_lo
    fcmge   v5.4s, v0.4s, v4.4s         /* mask = (x >= exp_lo) */
    fmax    v0.4s, v0.4s, v4.4s
    LDF     v4.4s, f_exp_hi
    fmin    v0.4s, v0.4s, v4.4s
    LDF     v4.4s, f_log2e
    fmul    v1.4s, v0.4s, v4.4s
    frinti  v1.4s, v1.4s                /* k_f = round_nearest_even */
    fcvtzs  v2.4s, v1.4s                /* k_i (k_f already integral) */
    LDF     v4.4s, f_ln2_hi
    fmls    v0.4s, v1.4s, v4.4s         /* r = x - k*ln2_hi */
    LDF     v4.4s, f_ln2_lo
    fmls    v0.4s, v1.4s, v4.4s         /* r -= k*ln2_lo */
    /* Horner: p = c6; p = p*r + c  (as c + p*r via FMLA) */
    LDF     v3.4s, f_exp_c6
    LDF     v4.4s, f_exp_c5
    fmla    v4.4s, v3.4s, v0.4s
    orr     v3.16b, v4.16b, v4.16b
    LDF     v4.4s, f_exp_c4
    fmla    v4.4s, v3.4s, v0.4s
    orr     v3.16b, v4.16b, v4.16b
    LDF     v4.4s, f_exp_c3
    fmla    v4.4s, v3.4s, v0.4s
    orr     v3.16b, v4.16b, v4.16b
    LDF     v4.4s, f_exp_c2
    fmla    v4.4s, v3.4s, v0.4s
    orr     v3.16b, v4.16b, v4.16b
    LDF     v4.4s, f_one
    fmla    v4.4s, v3.4s, v0.4s
    orr     v3.16b, v4.16b, v4.16b
    LDF     v4.4s, f_one
    fmla    v4.4s, v3.4s, v0.4s
    orr     v3.16b, v4.16b, v4.16b
    /* 2^k via (k + 127) << 23 exponent bits */
    movi    v4.4s, #127
    add     v2.4s, v2.4s, v4.4s
    shl     v2.4s, v2.4s, #23
    fmul    v0.4s, v3.4s, v2.4s
    and     v0.16b, v0.16b, v5.16b      /* flush underflowed lanes to 0 */
    ret

/* ============================================================================
 * void rmsnorm(float *out, const float *x, const float *w, uint64 n, float eps)
 * Mirrors rmsnorm_avx2: sum-of-squares with 4 accumulator pairs over
 * 32-element chunks, fp32 mean/eps/sqrt/div, then out = (x*inv)*w.
 * Supports in-place (out == x). n is a multiple of 32 in-contract.
 * ==========================================================================*/
rmsnorm:
    mov     v24.16b, v0.16b             /* save eps (lane 0) */
    Q8_ZERO_ACC
    mov     x5, x1                      /* x ptr */
    mov     x4, x3                      /* remaining */
    eor     v25.16b, v25.16b, v25.16b                      /* scalar tail ss */
.rn32:
    cmp     x4, #32
    b.lo    .rn_tail
    ldr     q0, [x5]
    ldr     q1, [x5, #16]
    fmla    v16.4s, v0.4s, v0.4s
    fmla    v17.4s, v1.4s, v1.4s
    ldr     q0, [x5, #32]
    ldr     q1, [x5, #48]
    fmla    v18.4s, v0.4s, v0.4s
    fmla    v19.4s, v1.4s, v1.4s
    ldr     q0, [x5, #64]
    ldr     q1, [x5, #80]
    fmla    v20.4s, v0.4s, v0.4s
    fmla    v21.4s, v1.4s, v1.4s
    ldr     q0, [x5, #96]
    ldr     q1, [x5, #112]
    fmla    v22.4s, v0.4s, v0.4s
    fmla    v23.4s, v1.4s, v1.4s
    add     x5, x5, #128
    sub     x4, x4, #32
    b       .rn32
.rn_tail:
    cmp     x4, #4
    b.lo    .rn_tail1
    ldr     q0, [x5], #16
    fmla    v16.4s, v0.4s, v0.4s
    sub     x4, x4, #4
    b       .rn_tail
.rn_tail1:
    cbz     x4, .rn_red
    ldr     s0, [x5], #4
    fmadd   s25, s0, s0, s25
    sub     x4, x4, #1
    b       .rn_tail1
.rn_red:
    fadd    v16.4s, v16.4s, v18.4s
    fadd    v17.4s, v17.4s, v19.4s
    fadd    v20.4s, v20.4s, v22.4s
    fadd    v21.4s, v21.4s, v23.4s
    fadd    v16.4s, v16.4s, v20.4s
    fadd    v17.4s, v17.4s, v21.4s
    faddp   v16.4s, v16.4s, v17.4s
    faddp   v16.4s, v16.4s, v16.4s
    faddp   s26, v16.2s
    fadd    s26, s26, s25                  /* total ss */
    scvtf   s27, x3                     /* (float)n */
    fdiv    s26, s26, s27                 /* mean(x^2) */
    fadd    s26, s26, s24                 /* + eps */
    fsqrt   s26, s26
    adrp    x9, f_one
    ldr     s27, [x9, #:lo12:f_one]
    fdiv    s26, s27, s26                 /* inv_rms = 1/rms */
    dup     v4.4s, v26.s[0]
    mov     x5, x1                      /* x ptr */
    mov     x6, x0                      /* out ptr */
    mov     x7, x2                      /* w ptr */
    mov     x4, x3                      /* remaining */
.rn_sc:
    cmp     x4, #4
    b.lo    .rn_sc1
    ldr     q0, [x5], #16
    ldr     q1, [x7], #16
    fmul    v0.4s, v0.4s, v4.4s
    fmul    v0.4s, v0.4s, v1.4s
    str     q0, [x6], #16
    sub     x4, x4, #4
    b       .rn_sc
.rn_sc1:
    cbz     x4, .rn_done
    ldr     s0, [x5], #4
    ldr     s1, [x7], #4
    fmul    s0, s0, s26
    fmul    s0, s0, s1
    str     s0, [x6], #4
    sub     x4, x4, #1
    b       .rn_sc1
.rn_done:
    ret

/* ============================================================================
 * void softmax(float *x, uint64 n)
 * Mirrors softmax_avx2: scalar max, 8-wide exp via fast_expf_neon with the
 * same lane-wise sum accumulation, scalar tail, normalize by 1/sum.
 * ==========================================================================*/
softmax:
    stp     x19, x20, [sp, #-16]!
    str     x30, [sp, #-16]!            /* save LR: we call fast_expf_neon */
    mov     x19, x0
    mov     x20, x1
    ldr     s6, [x19]
    mov     x2, #1
.sm_max:
    cmp     x2, x20
    b.hs    .sm_maxdone
    ldr     s7, [x19, x2, lsl #2]
    fmax    s6, s6, s7
    add     x2, x2, #1
    b       .sm_max
.sm_maxdone:
    dup     v16.4s, v6.s[0]             /* max broadcast */
    eor     v17.16b, v17.16b, v17.16b   /* sum lanes 0..3 */
    eor     v18.16b, v18.16b, v18.16b   /* sum lanes 4..7 */
    mov     x2, xzr
.sm_exp8:
    add     x3, x2, #8
    cmp     x3, x20
    b.hi    .sm_reduce
    add     x10, x19, x2, lsl #2
    ldr     q0, [x10]
    fsub    v0.4s, v0.4s, v16.4s
    bl      fast_expf_neon
    str     q0, [x10]
    fadd    v17.4s, v17.4s, v0.4s
    add     x10, x10, #16
    ldr     q0, [x10]
    fsub    v0.4s, v0.4s, v16.4s
    bl      fast_expf_neon
    str     q0, [x10]
    fadd    v18.4s, v18.4s, v0.4s
    add     x2, x2, #8
    b       .sm_exp8
.sm_reduce:
    faddp   v17.4s, v17.4s, v18.4s
    faddp   v17.4s, v17.4s, v17.4s
    faddp   s17, v17.2s                 /* scalar sum */
.sm_tail:
    cmp     x2, x20
    b.hs    .sm_norm
    ldr     s0, [x19, x2, lsl #2]
    fsub    s0, s0, s6
    dup     v0.4s, v0.s[0]
    bl      fast_expf_neon
    str     s0, [x19, x2, lsl #2]
    fadd    s17, s17, s0
    add     x2, x2, #1
    b       .sm_tail
.sm_norm:
    adrp    x9, f_one
    ldr     s0, [x9, #:lo12:f_one]
    fdiv    s0, s0, s17                 /* inv_sum = 1/sum */
    dup     v19.4s, v0.s[0]
    mov     x2, xzr
.sm_n8:
    add     x3, x2, #8
    cmp     x3, x20
    b.hi    .sm_ntail
    add     x10, x19, x2, lsl #2
    ldr     q0, [x10]
    ldr     q1, [x10, #16]
    fmul    v0.4s, v0.4s, v19.4s
    fmul    v1.4s, v1.4s, v19.4s
    str     q0, [x10]
    str     q1, [x10, #16]
    add     x2, x2, #8
    b       .sm_n8
.sm_ntail:
    cmp     x2, x20
    b.hs    .sm_done
    ldr     s0, [x19, x2, lsl #2]
    fmul    s0, s0, s19
    str     s0, [x19, x2, lsl #2]
    add     x2, x2, #1
    b       .sm_ntail
.sm_done:
    ldr     x30, [sp], #16
    ldp     x19, x20, [sp], #16
    ret

/* ============================================================================
 * void silu_mul(float *gate_inout, const float *up, uint64 n)
 * Mirrors silu_mul_avx2: e = exp(-|x|); num = (x<0) ? e : 1;
 * out = (x * num / (1 + e)) * up   (mul, div, mul — same rounding order).
 * ==========================================================================*/
silu_mul:
    stp     x19, x20, [sp, #-16]!
    stp     x21, x30, [sp, #-16]!       /* x30 saved: we call fast_expf_neon */
    mov     x19, x0                     /* gate ptr */
    mov     x20, x1                     /* up ptr */
    mov     x21, x2                     /* remaining */
    LDF     v16.4s, i_abs_mask
    LDF     v17.4s, f_one
.sl_lp:
    cmp     x21, #4
    b.lo    .sl_tail
    ldr     q18, [x19]                  /* x */
    ldr     q19, [x20], #16             /* up */
    and     v0.16b, v18.16b, v16.16b    /* |x| */
    fneg    v0.4s, v0.4s                /* -|x| */
    bl      fast_expf_neon              /* v0 = e */
    movi    v2.4s, #0
    fcmgt   v2.4s, v2.4s, v18.4s        /* mask = (0 > x) */
    bsl     v2.16b, v0.16b, v17.16b     /* num = x<0 ? e : 1.0 */
    fadd    v1.4s, v0.4s, v17.4s        /* 1 + e */
    fmul    v2.4s, v18.4s, v2.4s        /* x * num */
    fdiv    v2.4s, v2.4s, v1.4s         /* silu(x) */
    fmul    v2.4s, v2.4s, v19.4s        /* * up */
    str     q2, [x19], #16
    sub     x21, x21, #4
    b       .sl_lp
.sl_tail:
    cbz     x21, .sl_done
    ldr     s0, [x19]
    orr     v18.16b, v0.16b, v0.16b     /* keep x in v18 lane 0 */
    and     v0.16b, v0.16b, v16.16b
    fneg    v0.4s, v0.4s
    bl      fast_expf_neon              /* v0 = e */
    movi    v2.4s, #0
    fcmgt   v2.4s, v2.4s, v18.4s
    bsl     v2.16b, v0.16b, v17.16b     /* num */
    fadd    v1.4s, v0.4s, v17.4s        /* 1 + e */
    ldr     s19, [x20], #4              /* up */
    fmul    s2, s18, s2
    fdiv    s2, s2, s1
    fmul    s2, s2, s19
    str     s2, [x19], #4
    sub     x21, x21, #1
    b       .sl_tail
.sl_done:
    ldp     x21, x30, [sp], #16
    ldp     x19, x20, [sp], #16
    ret

/* ============================================================================
 * void vec_add(float *dst_inout, const float *src, uint64 n)
 * ==========================================================================*/
vec_add:
    mov     x3, x2
.va_16:
    cmp     x3, #16
    b.lo    .va_4
    ldr     q0, [x0]
    ldr     q16, [x1], #16
    fadd    v0.4s, v0.4s, v16.4s
    str     q0, [x0], #16
    ldr     q0, [x0]
    ldr     q16, [x1], #16
    fadd    v0.4s, v0.4s, v16.4s
    str     q0, [x0], #16
    ldr     q0, [x0]
    ldr     q16, [x1], #16
    fadd    v0.4s, v0.4s, v16.4s
    str     q0, [x0], #16
    ldr     q0, [x0]
    ldr     q16, [x1], #16
    fadd    v0.4s, v0.4s, v16.4s
    str     q0, [x0], #16
    sub     x3, x3, #16
    b       .va_16
.va_4:
    cmp     x3, #4
    b.lo    .va_1
    ldr     q0, [x0]
    ldr     q16, [x1], #16
    fadd    v0.4s, v0.4s, v16.4s
    str     q0, [x0], #16
    sub     x3, x3, #4
    b       .va_4
.va_1:
    cbz     x3, .va_done
    ldr     s0, [x0]
    ldr     s16, [x1], #4
    fadd    s0, s0, s16
    str     s0, [x0], #4
    sub     x3, x3, #1
    b       .va_1
.va_done:
    ret

/* ============================================================================
 * void rope_apply(float *vec, const float *cos_b, const float *sin_b,
 *                 uint64 n_heads, uint64 head_dim)
 * Split-half (NeoX) RoPE, mirrors rope_apply_avx2:
 *   out1 = x1*cos - x2*sin ; out2 = x2*cos + x1*sin  (mul then FMA, as x86)
 * ==========================================================================*/
rope_apply:
    lsr     x5, x4, #1                  /* half (elements) */
    lsl     x6, x5, #2                  /* half_bytes */
    lsl     x7, x4, #2                  /* head_bytes */
.rp_head:
    cbz     x3, .rp_done
    mov     x8, xzr                     /* byte offset within half */
.rp_dim:
    sub     x10, x6, x8                 /* remaining bytes in half */
    cmp     x10, #32
    b.lo    .rp_dim4chk
    add     x9, x0, x6                  /* x2 base */
    ldr     q0, [x0, x8]                /* x1[0..3] */
    add     x10, x8, #16
    ldr     q1, [x0, x10]               /* x1[4..7] */
    ldr     q2, [x9, x8]                /* x2[0..3] */
    ldr     q3, [x9, x10]               /* x2[4..7] */
    ldr     q4, [x1, x8]                /* cos[0..3] */
    ldr     q5, [x1, x10]               /* cos[4..7] */
    ldr     q6, [x2, x8]                /* sin[0..3] */
    ldr     q7, [x2, x10]               /* sin[4..7] */
    fmul    v16.4s, v0.4s, v4.4s
    fmls    v16.4s, v2.4s, v6.4s        /* out1[0..3] */
    fmul    v17.4s, v1.4s, v5.4s
    fmls    v17.4s, v3.4s, v7.4s        /* out1[4..7] */
    fmul    v18.4s, v2.4s, v4.4s
    fmla    v18.4s, v0.4s, v6.4s        /* out2[0..3] */
    fmul    v19.4s, v3.4s, v5.4s
    fmla    v19.4s, v1.4s, v7.4s        /* out2[4..7] */
    str     q16, [x0, x8]
    str     q17, [x0, x10]
    str     q18, [x9, x8]
    str     q19, [x9, x10]
    add     x8, x8, #32
    b       .rp_dim
.rp_dim4chk:
    cmp     x10, #16
    b.lo    .rp_next
    add     x9, x0, x6
    ldr     q0, [x0, x8]
    ldr     q2, [x9, x8]
    ldr     q4, [x1, x8]
    ldr     q6, [x2, x8]
    fmul    v16.4s, v0.4s, v4.4s
    fmls    v16.4s, v2.4s, v6.4s
    fmul    v18.4s, v2.4s, v4.4s
    fmla    v18.4s, v0.4s, v6.4s
    str     q16, [x0, x8]
    str     q18, [x9, x8]
    add     x8, x8, #16
    b       .rp_dim
.rp_next:
    add     x0, x0, x7
    sub     x3, x3, #1
    b       .rp_head
.rp_done:
    ret

/* ============================================================================
 * Constants (identical decimal values to shared/{matmul,math}.asm so the
 * float32 bit patterns match).
 * ==========================================================================*/
    .section .rodata
    .align 4
f_one:      .float 1.0
f_exp_hi:   .float 88.3762626647949
f_exp_lo:   .float -87.3365447504000
f_log2e:    .float 1.4426950408889634
f_ln2_hi:   .float 0.693359375
f_ln2_lo:   .float -0.000212194440
f_exp_c2:   .float 0.5
f_exp_c3:   .float 0.1666666716337204
f_exp_c4:   .float 0.0416666679084301
f_exp_c5:   .float 0.008333333767950535
f_exp_c6:   .float 0.0013888889225199819
i_abs_mask: .word 0x7FFFFFFF
q4_eight:   .float 8.0
q8_f127:    .float 127.0
q8_inv127:  .float 0.007874015748031496

    .section .bss
    .align 6
g_fp16_scales: .skip 4
g_quant:       .skip 4
    .align 6
q8_xq:         .skip 16384              /* Q8_MAX_K int8 */
    .align 6
q8_xs:         .skip 2048               /* (Q8_MAX_K/32) fp32 scales */
