; ============================================================================
; matmul_sse.asm — SSE (legacy encoding, NO VEX) Q8_0 matmul kernels.
;
; Drop-in replacement for matmul.asm when building with SSE_ONLY=1 for CPUs
; without AVX (e.g. Intel Atom Z3735D / Bay Trail, SSE4.2 max). Exports the
; exact same global symbols as matmul.asm so callers (transformer.asm,
; threads.asm) are unchanged. Always the Q8_0 x FP32-activation path
; (equivalent of FAST_Q8=0): no activation quantization, no FMA, no F16C.
;
; Weight layout (per-row split Q8_0, block size = 32) — same as matmul.asm:
;   v1 (FP32 scales): row_stride = K + (K / 32) * 4 = K + (K >> 3)
;   v2 (FP16 scales): row_stride = K + (K / 32) * 2 = K + (K >> 4)
; v2 FP16 scales are converted with a scalar bit-twiddling helper
; (f16_bits_to_f32) because F16C does not exist on the target CPUs.
; The recommended input for SSE builds is .asmbin v1 (--scale-dtype fp32);
; v2 works too, at the cost of one scalar conversion per block.
;
; Q4_0 (.asmbin v3): dequant_row_q4_0 and matmul_q4_0_range are provided as
; correct scalar implementations (the FP16 block scale still goes through
; f16_bits_to_f32). A vectorized SSE Q4 kernel is future work; Q8_0 is the
; T100 T1 target format.
;
; Functions (same signatures as matmul.asm):
;   matmul_set_fp16 / matmul_set_quant / matmul_get_quant
;   dequant_row_q8_0 / dequant_row_q4_0
;   matmul_q8_0_range / matmul_q4_0_range
;   dot_f32_avx2 / saxpy_f32_avx2   (symbol names kept for caller compat)
; ============================================================================

bits 64
default rel

section .text

global matmul_set_fp16
global matmul_set_quant
global matmul_get_quant
global dequant_row_q8_0
global dequant_row_q4_0
global matmul_q4_0_range
global matmul_q8_0_range
global dot_f32_avx2
global saxpy_f32_avx2

; ----------------------------------------------------------------------------
; void matmul_set_fp16(uint64 is_fp16)
; ----------------------------------------------------------------------------
matmul_set_fp16:
    xor     eax, eax
    test    rdi, rdi
    setnz   al
    mov     [rel g_fp16_scales], eax
    ret

; ----------------------------------------------------------------------------
; void matmul_set_quant(uint64 quant) / uint64 matmul_get_quant(void)
; ----------------------------------------------------------------------------
matmul_set_quant:
    mov     [rel g_quant], edi
    ret

matmul_get_quant:
    mov     eax, [rel g_quant]
    ret

; ----------------------------------------------------------------------------
; f16_bits_to_f32: eax = fp16 bits -> eax = fp32 bits (scalar, no F16C)
; Handles zero / subnormal / normal / inf / nan. Clobbers ecx, edx only.
; ----------------------------------------------------------------------------
f16_bits_to_f32:
    mov     ecx, eax
    and     ecx, 0x7C00                 ; exponent field
    mov     edx, eax
    and     edx, 0x03FF                 ; mantissa
    and     eax, 0x8000
    shl     eax, 16                     ; sign -> bit 31
    test    ecx, ecx
    jz      .exp_zero
    cmp     ecx, 0x7C00
    je      .exp_inf
    ; normal: rebias exponent (-15 + 127 = +112 in field units)
    add     ecx, (112 << 10)
    shl     ecx, 13                     ; exponent -> fp32 position
    shl     edx, 13                     ; mantissa -> fp32 position
    or      eax, ecx
    or      eax, edx
    ret
.exp_inf:
    mov     ecx, 0xFF
    shl     ecx, 23
    shl     edx, 13
    or      eax, ecx
    or      eax, edx                    ; inf (mant=0) or nan (mant!=0)
    ret
.exp_zero:
    test    edx, edx
    jz      .ret                        ; signed zero: eax already sign-only
    ; subnormal: normalize mantissa (value = mant * 2^-24 in fp16 terms)
    ; Track exponent: start at 1 (biased), decrement per shift.
    mov     ecx, 1
.norm_lp:
    test    edx, 0x0400
    jnz     .norm_done
    shl     edx, 1
    dec     ecx
    jmp     .norm_lp
.norm_done:
    and     edx, 0x03FF                 ; drop implicit leading 1
    add     ecx, 112                    ; rebias: exp_f32 = exp_f16 - 15 + 127
    shl     ecx, 23
    shl     edx, 13
    or      eax, ecx
    or      eax, edx
.ret:
    ret

; ----------------------------------------------------------------------------
; load_scale_f32: block index in rax, scales base in r8 ->
;   xmm4 = scale broadcast to 4 lanes. Clobbers eax(temporary copy in r10d),
;   ecx, edx (via helper). Preserves rax, r8.
; ----------------------------------------------------------------------------
; (inlined at call sites instead — see dequant/matmul below)

; ----------------------------------------------------------------------------
; void dequant_row_q8_0(const void *row_ptr, float *out, uint64 K)
; rdi = row_ptr, rsi = out, rdx = K (multiple of 32)
; ----------------------------------------------------------------------------
dequant_row_q8_0:
    push    rbx
    push    r12
    lea     r8, [rdi + rdx]             ; scales_ptr = row_ptr + K
    mov     rcx, rdx
    shr     rcx, 5                      ; nb = K / 32
    mov     r12d, [rel g_fp16_scales]
    xor     ebx, ebx                    ; b = 0
.lp:
    cmp     rbx, rcx
    jae     .done
    test    r12d, r12d
    jnz     .sc_f16
    movss   xmm4, [r8 + rbx*4]          ; v1 fp32 scale[b]
    jmp     .sc_ok
.sc_f16:
    movzx   eax, word [r8 + rbx*2]      ; v2 fp16 scale[b]
    call    f16_bits_to_f32
    movd    xmm4, eax
.sc_ok:
    shufps  xmm4, xmm4, 0               ; broadcast scale
    mov     r9, rbx
    shl     r9, 5                       ; b * 32 (q byte offset)
    mov     r10, rbx
    shl     r10, 7                      ; b * 128 (out byte offset)
    ; 32 int8 values = 8 groups of 4 bytes; pmovsxbd converts 4 x i8 -> 4 x i32
    xor     eax, eax                    ; group g = 0..7
.g_lp:
    cmp     eax, 8
    jae     .next_blk
    mov     r11, rax
    shl     r11, 2                      ; g * 4 (byte offset within block)
    add     r11, r9
    pmovsxbd xmm0, dword [rdi + r11]
    cvtdq2ps xmm0, xmm0
    mulps   xmm0, xmm4
    mov     r11, rax
    shl     r11, 4                      ; g * 16 (out byte offset within block)
    add     r11, r10
    movups  [rsi + r11], xmm0
    inc     eax
    jmp     .g_lp
.next_blk:
    inc     rbx
    jmp     .lp
.done:
    pop     r12
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void dequant_row_q4_0(const void *row_ptr, float *out, uint64 K)
; Scalar implementation. GGUF Q4_0 blocks of 32 values: [fp16 scale][16B].
; value[j] = low nibble of byte j, value[j+16] = high nibble; (nib - 8) * s.
; ----------------------------------------------------------------------------
dequant_row_q4_0:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi                    ; row_ptr
    mov     r13, rsi                    ; out
    mov     rbx, rdx
    shr     rbx, 5                      ; nb
    xor     ecx, ecx                    ; b = 0
.blk_lp:
    cmp     rcx, rbx
    jae     .done
    mov     rax, rcx
    imul    rax, 18                     ; block byte offset
    movzx   eax, word [r12 + rax]       ; fp16 scale (rax reused below via stack)
    push    rcx
    call    f16_bits_to_f32
    movd    xmm4, eax                   ; xmm4 = scale (scalar)
    pop     rcx
    mov     rax, rcx
    imul    rax, 18
    lea     r8, [r12 + rax + 2]         ; nibble bytes
    mov     r9, rcx
    shl     r9, 5                       ; out element offset = b * 32
    xor     edx, edx                    ; j = 0..15
.j_lp:
    cmp     edx, 16
    jae     .blk_next
    movzx   eax, byte [r8 + rdx]        ; packed byte
    mov     r10d, eax
    and     eax, 0x0F                   ; low nibble -> value j
    shr     r10d, 4                     ; high nibble -> value j+16
    sub     eax, 8
    cvtsi2ss xmm0, eax
    mulss   xmm0, xmm4
    movss   [r13 + r9*4], xmm0
    sub     r10d, 8
    cvtsi2ss xmm0, r10d
    mulss   xmm0, xmm4
    mov     eax, edx
    add     eax, 16
    lea     r11, [r9 + rax]
    movss   [r13 + r11*4], xmm0
    inc     rdx
    inc     r9
    jmp     .j_lp
.blk_next:
    inc     rcx
    jmp     .blk_lp
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void matmul_q8_0_range(const void *W, const float *x, float *out,
;                        uint64 K, uint64 r0, uint64 r1)
; rdi = W, rsi = x, rdx = out, rcx = K, r8 = r0, r9 = r1
; SSE Q8_0 x FP32 GEMV. Per block of 32 weights: 8 x (pmovsxbd 4 -> cvtdq2ps
; -> mulps x -> addps acc); horizontal sum * block scale accumulated into
; the row total. Auto-detects v1 FP32 vs v2 FP16 scales via g_fp16_scales.
; ----------------------------------------------------------------------------
matmul_q8_0_range:
    cmp     dword [rel g_quant], 1      ; QUANT_Q4_0 (.asmbin v3)?
    je      matmul_q4_0_range
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15

    mov     r15, r9
    sub     r15, r8                     ; rows_left = r1 - r0
    jle     .exit

    lea     rdx, [rdx + r8 * 4]         ; out_ptr = out + r0 * 4
    mov     rbp, rsi                    ; x (FP32)
    mov     r13, rcx                    ; K
    ; row_stride = K + (K >> 3) for v1, K + (K >> 4) for v2
    mov     r14, rcx
    cmp     dword [rel g_fp16_scales], 0
    jne     .stride_f16
    shr     r14, 3
    jmp     .stride_ok
.stride_f16:
    shr     r14, 4
.stride_ok:
    add     r14, rcx                    ; r14 = row_stride
    mov     rax, r8
    imul    rax, r14
    add     rax, rdi                    ; w_cur = W + r0 * row_stride
    mov     rbx, rax

align 16
.row_lp:
    xorps   xmm5, xmm5                  ; row total (scalar in low lane)
    lea     r12, [rbx + r13]            ; scales ptr for this row
    xor     r8d, r8d                    ; weight byte offset (b * 32)
    xor     ecx, ecx                    ; block index b
    mov     rax, r13
    shr     rax, 5                      ; nb
.blk_lp:
    cmp     rcx, rax
    jae     .row_done
    xorps   xmm0, xmm0                  ; block accumulator (4 partials)
    ; 8 groups of 4 weights
    pmovsxbd xmm1, dword [rbx + r8]
    cvtdq2ps xmm1, xmm1
    mulps   xmm1, [rbp + r8 * 4]
    addps   xmm0, xmm1
    pmovsxbd xmm1, dword [rbx + r8 + 4]
    cvtdq2ps xmm1, xmm1
    mulps   xmm1, [rbp + r8 * 4 + 16]
    addps   xmm0, xmm1
    pmovsxbd xmm1, dword [rbx + r8 + 8]
    cvtdq2ps xmm1, xmm1
    mulps   xmm1, [rbp + r8 * 4 + 32]
    addps   xmm0, xmm1
    pmovsxbd xmm1, dword [rbx + r8 + 12]
    cvtdq2ps xmm1, xmm1
    mulps   xmm1, [rbp + r8 * 4 + 48]
    addps   xmm0, xmm1
    pmovsxbd xmm1, dword [rbx + r8 + 16]
    cvtdq2ps xmm1, xmm1
    mulps   xmm1, [rbp + r8 * 4 + 64]
    addps   xmm0, xmm1
    pmovsxbd xmm1, dword [rbx + r8 + 20]
    cvtdq2ps xmm1, xmm1
    mulps   xmm1, [rbp + r8 * 4 + 80]
    addps   xmm0, xmm1
    pmovsxbd xmm1, dword [rbx + r8 + 24]
    cvtdq2ps xmm1, xmm1
    mulps   xmm1, [rbp + r8 * 4 + 96]
    addps   xmm0, xmm1
    pmovsxbd xmm1, dword [rbx + r8 + 28]
    cvtdq2ps xmm1, xmm1
    mulps   xmm1, [rbp + r8 * 4 + 112]
    addps   xmm0, xmm1
    ; horizontal sum of xmm0 -> low lane
    haddps  xmm0, xmm0
    haddps  xmm0, xmm0
    ; multiply by block scale
    cmp     dword [rel g_fp16_scales], 0
    jne     .blk_f16
    mulss   xmm0, [r12 + rcx*4]
    jmp     .blk_acc
.blk_f16:
    push    rax
    push    rcx
    movzx   eax, word [r12 + rcx*2]
    call    f16_bits_to_f32
    movd    xmm1, eax
    pop     rcx
    pop     rax
    mulss   xmm0, xmm1
.blk_acc:
    addss   xmm5, xmm0
    add     r8, 32
    inc     rcx
    jmp     .blk_lp
.row_done:
    movss   [rdx], xmm5
    add     rdx, 4
    add     rbx, r14
    dec     r15
    jnz     .row_lp
.exit:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void matmul_q4_0_range(const void *W, const float *x, float *out,
;                        uint64 K, uint64 r0, uint64 r1)
; Scalar implementation (correctness-first; see header note).
; Row stride = (K / 32) * 18 bytes.
; ----------------------------------------------------------------------------
matmul_q4_0_range:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8

    mov     r15, r9
    sub     r15, r8                     ; rows_left
    jle     .exit
    lea     rdx, [rdx + r8 * 4]         ; out_ptr
    mov     [rsp], rdx
    mov     rbp, rsi                    ; x
    mov     r13, rcx                    ; K
    mov     r14, rcx
    shr     r14, 5
    imul    r14, 18                     ; row_stride
    mov     rax, r8
    imul    rax, r14
    add     rax, rdi
    mov     rbx, rax                    ; w_cur
.row_lp:
    xorps   xmm5, xmm5                  ; row total
    xor     r12d, r12d                  ; element index i = 0..K-1
.elem_lp:
    cmp     r12, r13
    jae     .row_done
    ; block = i / 32, within = i % 32
    mov     rax, r12
    shr     rax, 5
    imul    rax, 18                     ; block byte offset
    movzx   eax, word [rbx + rax]       ; fp16 scale — converted per element
    push    rax                         ; (scalar path: simplicity over speed)
    push    r12
    call    f16_bits_to_f32
    movd    xmm4, eax                   ; scale
    pop     r12
    pop     rax
    mov     rcx, r12
    shr     rcx, 5
    imul    rcx, 18
    mov     edx, r12d
    and     edx, 31                     ; within-block index
    cmp     edx, 16
    jae     .hi_nib
    lea     r10, [rcx + rdx + 2]
    movzx   eax, byte [rbx + r10]
    and     eax, 0x0F
    jmp     .nib_ok
.hi_nib:
    sub     edx, 16
    lea     r10, [rcx + rdx + 2]
    movzx   eax, byte [rbx + r10]
    shr     eax, 4
.nib_ok:
    sub     eax, 8
    cvtsi2ss xmm0, eax
    mulss   xmm0, xmm4
    mulss   xmm0, [rbp + r12*4]
    addss   xmm5, xmm0
    inc     r12
    jmp     .elem_lp
.row_done:
    mov     rax, [rsp]
    movss   [rax], xmm5
    add     qword [rsp], 4
    add     rbx, r14
    dec     r15
    jnz     .row_lp
.exit:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; float dot_f32_avx2(const float *a, const float *b, uint64 n) -> xmm0
; (SSE implementation; symbol name kept.) n is a multiple of 32 in callers,
; but any n works: the loop steps 4 elements and callers pass exact counts
; that are multiples of 4 (head_dim = 128).
; ----------------------------------------------------------------------------
dot_f32_avx2:
    xorps   xmm0, xmm0
    xorps   xmm1, xmm1
    shl     rdx, 2                      ; n_bytes
    xor     eax, eax
.lp:
    cmp     rax, rdx
    jae     .red
    movups  xmm2, [rdi + rax]
    mulps   xmm2, [rsi + rax]
    addps   xmm0, xmm2
    movups  xmm3, [rdi + rax + 16]
    mulps   xmm3, [rsi + rax + 16]
    addps   xmm1, xmm3
    add     rax, 32
    jmp     .lp
.red:
    addps   xmm0, xmm1
    haddps  xmm0, xmm0
    haddps  xmm0, xmm0
    ret

; ----------------------------------------------------------------------------
; void saxpy_f32_avx2(float *dst, const float *src, uint64 n, float alpha)
; (SSE implementation; symbol name kept.) dst[i] += alpha * src[i]
; ----------------------------------------------------------------------------
saxpy_f32_avx2:
    movss   xmm1, xmm0
    shufps  xmm1, xmm1, 0               ; broadcast alpha
    shl     rdx, 2
    xor     eax, eax
.lp:
    cmp     rax, rdx
    jae     .done
    movups  xmm2, [rsi + rax]
    mulps   xmm2, xmm1
    movups  xmm3, [rdi + rax]
    addps   xmm3, xmm2
    movups  [rdi + rax], xmm3
    movups  xmm2, [rsi + rax + 16]
    mulps   xmm2, xmm1
    movups  xmm3, [rdi + rax + 16]
    addps   xmm3, xmm2
    movups  [rdi + rax + 16], xmm3
    add     rax, 32
    jmp     .lp
.done:
    ret

section .bss
alignb 16
g_fp16_scales: resd 1
g_quant:       resd 1                   ; QUANT_*: 0 = Q8_0 (default), 1 = Q4_0
