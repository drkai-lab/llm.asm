; ============================================================================
; math_sse.asm — SSE (legacy encoding, NO VEX) math primitives.
;
; Drop-in replacement for math.asm when building with SSE_ONLY=1 for CPUs
; without AVX (e.g. Intel Atom Z3735D / Bay Trail, SSE4.2 max). Exports the
; exact same global symbols as math.asm so callers are unchanged.
;
; Porting notes (vs math.asm):
;   - All VEX ymm ops become legacy xmm ops (4-wide instead of 8-wide).
;   - All VEX scalar ops (vmovss/vfmadd213sd/...) become legacy SSE/SSE2 ops;
;     FMA/FNMA are decomposed into mul+add / mul+sub (one extra rounding,
;     same as documented in T100-DESIGN.md section 3-2).
;   - fast_expf_avx2 keeps its register contract in xmm form: input/output
;     in xmm0, clobbers xmm0..xmm5 only (softmax/silu keep state in
;     xmm6..xmm11 across the call, exactly like the ymm6.. version).
;   - argmax_f32 is a scalar implementation: it runs once per generated
;     token over the vocab, is not the bottleneck next to the GEMV, and the
;     scalar form makes the first-index tie-breaking trivially exact.
;
; Functions (same signatures as math.asm):
;   fast_expf_avx2 / fast_expf_scalar / fast_sincos_f64 / fast_sincosf
;   log_f64 / exp_f64 / init_rope_freqs / compute_rope_cs
;   rope_apply_avx2 / rmsnorm_avx2 / softmax_avx2 / silu_mul_avx2
;   vec_add_avx2 / argmax_f32 / sample_top_p   (names kept for compat)
; ============================================================================

bits 64
default rel

section .text

global fast_expf_avx2
global fast_expf_scalar
global fast_sincos_f64
global fast_sincosf
global log_f64
global exp_f64
global init_rope_freqs
global compute_rope_cs
global rope_apply_avx2
global rmsnorm_avx2
global softmax_avx2
global silu_mul_avx2
global vec_add_avx2
global argmax_f32
global sample_top_p

; ----------------------------------------------------------------------------
; xmm0 = fast_expf_avx2(xmm0)   [SSE: 4-wide]
; Clobbers ONLY xmm0..xmm5. Same algorithm as math.asm (Cody-Waite +
; degree-6 Taylor), FMA decomposed into mulps/addps/subps.
; ----------------------------------------------------------------------------
fast_expf_avx2:
    movss   xmm4, [rel f_exp_lo]
    shufps  xmm4, xmm4, 0
    movaps  xmm5, xmm0
    cmpps   xmm5, xmm4, 13              ; _CMP_GE_OS: mask = (x >= exp_lo)
    maxps   xmm0, xmm4
    movss   xmm4, [rel f_exp_hi]
    shufps  xmm4, xmm4, 0
    minps   xmm0, xmm4

    movss   xmm4, [rel f_log2e]
    shufps  xmm4, xmm4, 0
    movaps  xmm1, xmm0
    mulps   xmm1, xmm4
    roundps xmm1, xmm1, 0               ; k_f = round_nearest_even(x * log2e)
    cvtps2dq xmm2, xmm1                 ; k_i

    ; r = (x - k_f*ln2_hi) - k_f*ln2_lo
    movss   xmm4, [rel f_ln2_hi]
    shufps  xmm4, xmm4, 0
    movaps  xmm3, xmm1
    mulps   xmm3, xmm4
    subps   xmm0, xmm3
    movss   xmm4, [rel f_ln2_lo]
    shufps  xmm4, xmm4, 0
    movaps  xmm3, xmm1
    mulps   xmm3, xmm4
    subps   xmm0, xmm3

    ; Horner degree-6: 1 + r*(1 + r*(c2 + r*(c3 + r*(c4 + r*(c5 + r*c6)))))
    movss   xmm3, [rel f_exp_c6]
    shufps  xmm3, xmm3, 0
    movss   xmm4, [rel f_exp_c5]
    shufps  xmm4, xmm4, 0
    mulps   xmm3, xmm0
    addps   xmm3, xmm4
    movss   xmm4, [rel f_exp_c4]
    shufps  xmm4, xmm4, 0
    mulps   xmm3, xmm0
    addps   xmm3, xmm4
    movss   xmm4, [rel f_exp_c3]
    shufps  xmm4, xmm4, 0
    mulps   xmm3, xmm0
    addps   xmm3, xmm4
    movss   xmm4, [rel f_exp_c2]
    shufps  xmm4, xmm4, 0
    mulps   xmm3, xmm0
    addps   xmm3, xmm4
    movss   xmm4, [rel f_one]
    shufps  xmm4, xmm4, 0
    mulps   xmm3, xmm0
    addps   xmm3, xmm4
    mulps   xmm3, xmm0
    addps   xmm3, xmm4                  ; xmm4 still holds broadcast(1.0)

    ; Reconstruct 2^k: (k + 127) << 23
    movdqa  xmm4, [rel i_127x4]
    paddd   xmm2, xmm4
    pslld   xmm2, 23
    movaps  xmm0, xmm3
    mulps   xmm0, xmm2
    andps   xmm0, xmm5                  ; flush underflowed lanes to 0.0
    ret

; ----------------------------------------------------------------------------
; xmm0 = fast_expf_scalar(xmm0)
; ----------------------------------------------------------------------------
fast_expf_scalar:
    shufps  xmm0, xmm0, 0               ; broadcast scalar to all lanes
    call    fast_expf_avx2
    ret

; ----------------------------------------------------------------------------
; (xmm0=sin, xmm1=cos) = fast_sincos_f64(xmm0=angle_f64)
; Same Cody-Waite FP64 algorithm as math.asm, legacy SSE2 + mul/add.
; Clobbers rax, xmm0..xmm5.
; ----------------------------------------------------------------------------
fast_sincos_f64:
    movsd   xmm1, xmm0
    mulsd   xmm1, [rel d_inv_pio2]
    roundsd xmm1, xmm1, 0               ; q_d = round(x * 2/pi)
    cvtsd2si rax, xmm1                  ; q

    ; r = (x - q_d * pio2_hi) - q_d * pio2_lo
    movsd   xmm2, [rel d_pio2_hi]
    mulsd   xmm2, xmm1
    subsd   xmm0, xmm2
    movsd   xmm2, [rel d_pio2_lo]
    mulsd   xmm2, xmm1
    subsd   xmm0, xmm2                  ; xmm0 = r

    movapd  xmm2, xmm0
    mulsd   xmm2, xmm0                  ; xmm2 = r^2
    ; sin(r) = r * (1 + r2*(s1 + r2*(s2 + r2*(s3 + r2*(s4 + r2*s5)))))
    movsd   xmm3, [rel d_sin_s5]
    mulsd   xmm3, xmm2
    addsd   xmm3, [rel d_sin_s4]
    mulsd   xmm3, xmm2
    addsd   xmm3, [rel d_sin_s3]
    mulsd   xmm3, xmm2
    addsd   xmm3, [rel d_sin_s2]
    mulsd   xmm3, xmm2
    addsd   xmm3, [rel d_sin_s1]
    mulsd   xmm3, xmm2
    addsd   xmm3, [rel d_one]
    mulsd   xmm3, xmm0                  ; sin(r)

    ; cos(r) = 1 + r2*(c1 + r2*(c2 + r2*(c3 + r2*(c4 + r2*c5))))
    movsd   xmm4, [rel d_cos_c5]
    mulsd   xmm4, xmm2
    addsd   xmm4, [rel d_cos_c4]
    mulsd   xmm4, xmm2
    addsd   xmm4, [rel d_cos_c3]
    mulsd   xmm4, xmm2
    addsd   xmm4, [rel d_cos_c2]
    mulsd   xmm4, xmm2
    addsd   xmm4, [rel d_cos_c1]
    mulsd   xmm4, xmm2
    addsd   xmm4, [rel d_one]           ; cos(r)

    and     eax, 3
    jz      .q0
    cmp     eax, 1
    je      .q1
    cmp     eax, 2
    je      .q2
    ; q == 3: sin = -cos_r, cos = sin_r
    movapd  xmm0, xmm4
    xorpd   xmm0, [rel d_sign_mask]
    movapd  xmm1, xmm3
    ret
.q0:
    movapd  xmm0, xmm3
    movapd  xmm1, xmm4
    ret
.q1:
    movapd  xmm0, xmm4
    movapd  xmm1, xmm3
    xorpd   xmm1, [rel d_sign_mask]
    ret
.q2:
    movapd  xmm0, xmm3
    xorpd   xmm0, [rel d_sign_mask]
    movapd  xmm1, xmm4
    xorpd   xmm1, [rel d_sign_mask]
    ret

; ----------------------------------------------------------------------------
; (xmm0=sin_f32, xmm1=cos_f32) = fast_sincosf(xmm0=angle_f32)
; ----------------------------------------------------------------------------
fast_sincosf:
    cvtss2sd xmm0, xmm0
    call    fast_sincos_f64
    cvtsd2ss xmm0, xmm0
    cvtsd2ss xmm1, xmm1
    ret

; ----------------------------------------------------------------------------
; xmm0 = log_f64(xmm0 = x > 0)   (same algorithm as math.asm, legacy ops)
; ----------------------------------------------------------------------------
log_f64:
    movq    rax, xmm0
    mov     rcx, rax
    shr     rcx, 52
    and     ecx, 0x7FF
    sub     rcx, 1023                   ; exponent e

    mov     rdx, 0x000FFFFFFFFFFFFF
    and     rax, rdx
    mov     rdx, 0x3FF0000000000000
    or      rax, rdx
    movq    xmm0, rax                   ; m in [1.0, 2.0)

    ucomisd xmm0, [rel d_sqrt2]
    jb      .reduced
    mulsd   xmm0, [rel d_half]
    inc     rcx
.reduced:
    ; u = (m - 1) / (m + 1)
    movsd   xmm1, [rel d_one]
    movapd  xmm2, xmm0
    subsd   xmm2, xmm1
    movapd  xmm3, xmm0
    addsd   xmm3, xmm1
    movapd  xmm0, xmm2
    divsd   xmm0, xmm3                  ; u
    movapd  xmm2, xmm0
    mulsd   xmm2, xmm0                  ; u^2

    ; Horner: 1 + u^2*(1/3 + u^2*(1/5 + ... + u^2/13))
    movsd   xmm3, [rel d_inv13]
    mulsd   xmm3, xmm2
    addsd   xmm3, [rel d_inv11]
    mulsd   xmm3, xmm2
    addsd   xmm3, [rel d_inv9]
    mulsd   xmm3, xmm2
    addsd   xmm3, [rel d_inv7]
    mulsd   xmm3, xmm2
    addsd   xmm3, [rel d_inv5]
    mulsd   xmm3, xmm2
    addsd   xmm3, [rel d_inv3]
    mulsd   xmm3, xmm2
    addsd   xmm3, [rel d_one]
    mulsd   xmm3, xmm0
    addsd   xmm3, xmm3                  ; ln(m)

    cvtsi2sd xmm4, rcx                  ; (double)e
    mulsd   xmm4, [rel d_ln2_full]
    addsd   xmm3, xmm4
    movapd  xmm0, xmm3
    ret

; ----------------------------------------------------------------------------
; xmm0 = exp_f64(xmm0 = x)   (same algorithm as math.asm, legacy ops)
; ----------------------------------------------------------------------------
exp_f64:
    movsd   xmm1, xmm0
    mulsd   xmm1, [rel d_log2e]
    roundsd xmm1, xmm1, 0               ; k_d
    cvtsd2si rax, xmm1                  ; k

    movsd   xmm2, [rel d_ln2_hi]
    mulsd   xmm2, xmm1
    subsd   xmm0, xmm2
    movsd   xmm2, [rel d_ln2_lo]
    mulsd   xmm2, xmm1
    subsd   xmm0, xmm2                  ; r

    ; Degree-10 Horner
    movsd   xmm3, [rel d_e10]
    mulsd   xmm3, xmm0
    addsd   xmm3, [rel d_e9]
    mulsd   xmm3, xmm0
    addsd   xmm3, [rel d_e8]
    mulsd   xmm3, xmm0
    addsd   xmm3, [rel d_e7]
    mulsd   xmm3, xmm0
    addsd   xmm3, [rel d_e6]
    mulsd   xmm3, xmm0
    addsd   xmm3, [rel d_e5]
    mulsd   xmm3, xmm0
    addsd   xmm3, [rel d_e4]
    mulsd   xmm3, xmm0
    addsd   xmm3, [rel d_e3]
    mulsd   xmm3, xmm0
    addsd   xmm3, [rel d_half]
    mulsd   xmm3, xmm0
    addsd   xmm3, [rel d_one]
    mulsd   xmm3, xmm0
    addsd   xmm3, [rel d_one]

    add     rax, 1023
    shl     rax, 52
    movq    xmm2, rax                   ; 2^k
    movapd  xmm0, xmm3
    mulsd   xmm0, xmm2                  ; poly(r) * 2^k
    ret

; ----------------------------------------------------------------------------
; void init_rope_freqs(double *out, uint64 head_dim, float rope_theta)
; ----------------------------------------------------------------------------
init_rope_freqs:
    push    rbx
    push    r12
    push    r13
    sub     rsp, 16

    mov     r12, rdi
    mov     r13, rsi
    cvtss2sd xmm0, xmm0
    call    log_f64
    cvtsi2sd xmm1, r13
    divsd   xmm0, xmm1
    xorpd   xmm0, [rel d_sign_mask]
    movsd   [rsp], xmm0                 ; step

    shr     r13, 1
    xor     ebx, ebx
.lp:
    cmp     rbx, r13
    jae     .done
    lea     rax, [rbx + rbx]
    cvtsi2sd xmm0, rax
    mulsd   xmm0, [rsp]
    call    exp_f64
    movsd   [r12 + rbx*8], xmm0
    inc     rbx
    jmp     .lp
.done:
    add     rsp, 16
    pop     r13
    pop     r12
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void compute_rope_cs(float *cos_out, float *sin_out, const double *inv_freq,
;                      uint64 half_dim, uint64 pos)
; ----------------------------------------------------------------------------
compute_rope_cs:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 16

    mov     r12, rdi
    mov     r13, rsi
    mov     r14, rdx
    mov     r15, rcx
    cvtsi2sd xmm0, r8
    movsd   [rsp], xmm0

    xor     ebx, ebx
.lp:
    cmp     rbx, r15
    jae     .done
    movsd   xmm0, [rsp]
    mulsd   xmm0, [r14 + rbx*8]
    call    fast_sincos_f64
    cvtsd2ss xmm0, xmm0
    cvtsd2ss xmm1, xmm1
    movss   [r13 + rbx*4], xmm0
    movss   [r12 + rbx*4], xmm1
    inc     rbx
    jmp     .lp
.done:
    add     rsp, 16
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void rope_apply_avx2(float *vec, const float *cos_b, const float *sin_b,
;                      uint64 n_heads, uint64 head_dim)   [SSE impl]
; Split-half RoPE: out1 = x1*cos - x2*sin ; out2 = x2*cos + x1*sin
; ----------------------------------------------------------------------------
rope_apply_avx2:
    mov     r9, r8
    shr     r9, 1
    shl     r9, 2                       ; half_bytes
    lea     r10, [r9 + r9]              ; head_bytes
.head_lp:
    test    rcx, rcx
    jz      .done
    lea     r11, [rdi + r9]
    xor     eax, eax
.dim_lp:
    cmp     rax, r9
    jae     .next_head
    movups  xmm0, [rdi + rax]           ; x1
    movups  xmm1, [r11 + rax]           ; x2
    movups  xmm2, [rsi + rax]           ; cos
    movups  xmm3, [rdx + rax]           ; sin
    movaps  xmm4, xmm0
    mulps   xmm4, xmm2                  ; x1 * cos
    movaps  xmm5, xmm1
    mulps   xmm5, xmm3                  ; x2 * sin
    subps   xmm4, xmm5                  ; out1
    mulps   xmm1, xmm2                  ; x2 * cos
    mulps   xmm0, xmm3                  ; x1 * sin
    addps   xmm1, xmm0                  ; out2
    movups  [rdi + rax], xmm4
    movups  [r11 + rax], xmm1
    add     rax, 16
    jmp     .dim_lp
.next_head:
    add     rdi, r10
    dec     rcx
    jmp     .head_lp
.done:
    ret

; ----------------------------------------------------------------------------
; void rmsnorm_avx2(float *out, const float *x, const float *w, uint64 n,
;                   float eps)   [SSE impl; n multiple of 32 in callers]
; ----------------------------------------------------------------------------
rmsnorm_avx2:
    xorps   xmm1, xmm1
    xorps   xmm2, xmm2
    xorps   xmm3, xmm3
    xorps   xmm4, xmm4
    shl     rcx, 2                      ; n_bytes
    xor     eax, eax
.ss_lp:
    cmp     rax, rcx
    jae     .ss_red
    movups  xmm5, [rsi + rax]
    movaps  xmm6, xmm5
    mulps   xmm5, xmm6
    addps   xmm1, xmm5
    movups  xmm5, [rsi + rax + 16]
    movaps  xmm6, xmm5
    mulps   xmm5, xmm6
    addps   xmm2, xmm5
    movups  xmm5, [rsi + rax + 32]
    movaps  xmm6, xmm5
    mulps   xmm5, xmm6
    addps   xmm3, xmm5
    movups  xmm5, [rsi + rax + 48]
    movaps  xmm6, xmm5
    mulps   xmm5, xmm6
    addps   xmm4, xmm5
    add     rax, 64
    jmp     .ss_lp
.ss_red:
    addps   xmm1, xmm2
    addps   xmm3, xmm4
    addps   xmm1, xmm3
    movaps  xmm2, xmm1
    shufps  xmm2, xmm2, 0x4E            ; swap halves
    addps   xmm1, xmm2
    haddps  xmm1, xmm1                  ; low = sum of squares (haddps legacy ok)

    mov     r8, rcx
    shr     r8, 2
    cvtsi2ss xmm2, r8
    divss   xmm1, xmm2                  ; mean(x^2)
    addss   xmm1, xmm0                  ; + eps
    sqrtss  xmm1, xmm1
    movss   xmm2, [rel f_one]
    divss   xmm2, xmm1                  ; inv_rms in xmm2
    movaps  xmm1, xmm2
    shufps  xmm1, xmm1, 0               ; broadcast inv_rms

    xor     eax, eax
.scale_lp:
    cmp     rax, rcx
    jae     .done
    movups  xmm2, [rsi + rax]
    mulps   xmm2, xmm1
    mulps   xmm2, [rdx + rax]
    movups  [rdi + rax], xmm2
    movups  xmm3, [rsi + rax + 16]
    mulps   xmm3, xmm1
    mulps   xmm3, [rdx + rax + 16]
    movups  [rdi + rax + 16], xmm3
    add     rax, 32
    jmp     .scale_lp
.done:
    ret

; ----------------------------------------------------------------------------
; void softmax_avx2(float *x, uint64 n)   [SSE impl]
; Register contract mirrors math.asm: max in xmm6, sum in xmm7, both
; preserved across fast_expf_avx2 (which clobbers xmm0..xmm5 only).
; ----------------------------------------------------------------------------
softmax_avx2:
    push    rbx
    push    r12
    mov     r12, rdi
    mov     rbx, rsi

    movss   xmm6, [r12]
    mov     rcx, 1
.max_lp:
    cmp     rcx, rbx
    jae     .max_done
    maxss   xmm6, [r12 + rcx*4]
    inc     rcx
    jmp     .max_lp
.max_done:
    shufps  xmm6, xmm6, 0               ; broadcast max
    xorps   xmm7, xmm7                  ; sum accumulator
    xor     ecx, ecx

.exp4_lp:
    lea     rax, [rcx + 4]
    cmp     rax, rbx
    ja      .exp_tail_prep
    movups  xmm0, [r12 + rcx*4]
    subps   xmm0, xmm6
    call    fast_expf_avx2
    movups  [r12 + rcx*4], xmm0
    addps   xmm7, xmm0
    add     rcx, 4
    jmp     .exp4_lp

.exp_tail_prep:
    ; horizontal sum of xmm7 -> low lane
    movaps  xmm0, xmm7
    shufps  xmm0, xmm0, 0x4E
    addps   xmm7, xmm0
    haddps  xmm7, xmm7
    ; scalar tail (also handles n < 4 entirely)
.tail_lp:
    cmp     rcx, rbx
    jae     .norm
    movss   xmm0, [r12 + rcx*4]
    subss   xmm0, xmm6
    call    fast_expf_scalar
    movss   [r12 + rcx*4], xmm0
    addss   xmm7, xmm0
    inc     rcx
    jmp     .tail_lp

.norm:
    movss   xmm0, [rel f_one]
    divss   xmm0, xmm7                  ; inv_sum
    movaps  xmm7, xmm0
    shufps  xmm7, xmm7, 0
    xor     ecx, ecx
.norm4_lp:
    lea     rax, [rcx + 4]
    cmp     rax, rbx
    ja      .norm1_lp
    movups  xmm0, [r12 + rcx*4]
    mulps   xmm0, xmm7
    movups  [r12 + rcx*4], xmm0
    add     rcx, 4
    jmp     .norm4_lp
.norm1_lp:
    cmp     rcx, rbx
    jae     .done
    movss   xmm0, [r12 + rcx*4]
    mulss   xmm0, xmm7
    movss   [r12 + rcx*4], xmm0
    inc     rcx
    jmp     .norm1_lp
.done:
    pop     r12
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void silu_mul_avx2(float *gate_inout, const float *up, uint64 n)  [SSE impl]
; n multiple of 8 in callers; loop steps 4 and callers pass multiples of 4
; (intermediate sizes are multiples of 1024). Same branchless formulation:
;   e = exp(-|x|); num = (x < 0) ? e : 1.0; out = x*num/(1+e) * up
; The blend is done with cmpps + and/andn/or (legacy blendvps would need
; xmm0 as implicit mask, but xmm0 carries e).
; State preserved across fast_expf_avx2: xmm8=|mask|, xmm9=sign, xmm10=one,
; xmm11=zero — exp clobbers xmm0..xmm5 only.
; ----------------------------------------------------------------------------
silu_mul_avx2:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    mov     r13, rsi
    shl     rdx, 2
    mov     rbx, rdx

    movdqa  xmm8, [rel i_abs_mask4]
    movdqa  xmm9, [rel i_sign_mask4]
    movss   xmm10, [rel f_one]
    shufps  xmm10, xmm10, 0
    xorps   xmm11, xmm11

    xor     ecx, ecx
.lp:
    cmp     rcx, rbx
    jae     .done
    movups  xmm6, [r12 + rcx]           ; x
    movups  xmm7, [r13 + rcx]           ; up
    movaps  xmm0, xmm6
    andps   xmm0, xmm8                  ; |x|
    xorps   xmm0, xmm9                  ; -|x|
    call    fast_expf_avx2              ; xmm0 = e
    movaps  xmm1, xmm6
    cmpps   xmm1, xmm11, 1              ; mask = (x < 0)  (_CMP_LT_OS)
    movaps  xmm2, xmm1
    andps   xmm2, xmm0                  ; mask & e
    andnps  xmm1, xmm10                 ; ~mask & 1.0
    orps    xmm1, xmm2                  ; num (xmm0 still holds e: num used xmm1/xmm2 only)
    addps   xmm0, xmm10                 ; 1.0 + e
    mulps   xmm1, xmm6                  ; x * num
    divps   xmm1, xmm0                  ; silu(x)
    mulps   xmm1, xmm7                  ; * up
    movups  [r12 + rcx], xmm1
    add     rcx, 16
    jmp     .lp
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void vec_add_avx2(float *dst, const float *src, uint64 n)   [SSE impl]
; ----------------------------------------------------------------------------
vec_add_avx2:
    shl     rdx, 2
    xor     eax, eax
.lp:
    cmp     rax, rdx
    jae     .done
    movups  xmm0, [rdi + rax]
    addps   xmm0, [rsi + rax]
    movups  [rdi + rax], xmm0
    movups  xmm1, [rdi + rax + 16]
    addps   xmm1, [rsi + rax + 16]
    movups  [rdi + rax + 16], xmm1
    movups  xmm2, [rdi + rax + 32]
    addps   xmm2, [rsi + rax + 32]
    movups  [rdi + rax + 32], xmm2
    movups  xmm3, [rdi + rax + 48]
    addps   xmm3, [rsi + rax + 48]
    movups  [rdi + rax + 48], xmm3
    add     rax, 64
    jmp     .lp
.done:
    ret

; ----------------------------------------------------------------------------
; uint64 argmax_f32(const float *x, uint64 n)   [scalar SSE impl]
; First index on ties (strict > comparison), same semantics as math.asm.
; ----------------------------------------------------------------------------
argmax_f32:
    xor     eax, eax                    ; best_idx = 0
    movss   xmm0, [rdi]                 ; best_val = x[0]
    mov     rcx, 1
.lp:
    cmp     rcx, rsi
    jae     .done
    movss   xmm1, [rdi + rcx*4]
    ucomiss xmm1, xmm0
    jbe     .next
    movss   xmm0, xmm1
    mov     rax, rcx
.next:
    inc     rcx
    jmp     .lp
.done:
    ret

; ----------------------------------------------------------------------------
; uint64 sample_top_p(float *logits, float *probs, uint64 vocab,
;                     float temp, float topp, uint64 *rng_state)
; Same algorithm as math.asm (softmax + xorshift64* + min-p style filter),
; with the logit scaling loop in 4-wide SSE and legacy scalar ops elsewhere.
; ----------------------------------------------------------------------------
sample_top_p:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 24

    mov     r12, rdi
    mov     r13, rsi
    mov     r14, rdx
    mov     rbx, rcx
    movss   [rsp], xmm1                 ; save topp

    movss   xmm2, [rel f_one]
    divss   xmm2, xmm0                  ; inv_temp
    shufps  xmm2, xmm2, 0
    xor     eax, eax
.sc_lp:
    lea     rcx, [rax + 4]
    cmp     rcx, r14
    ja      .sc_tail
    movups  xmm3, [r12 + rax*4]
    mulps   xmm3, xmm2
    movups  [r13 + rax*4], xmm3
    add     rax, 4
    jmp     .sc_lp
.sc_tail:
    cmp     rax, r14
    jae     .do_sm
    movss   xmm3, [r12 + rax*4]
    mulss   xmm3, xmm2
    movss   [r13 + rax*4], xmm3
    inc     rax
    jmp     .sc_tail

.do_sm:
    mov     rdi, r13
    mov     rsi, r14
    call    softmax_avx2

    ; xorshift64* -> uniform u in [0, 1)
    mov     rax, [rbx]
    mov     rdx, rax
    shr     rdx, 12
    xor     rax, rdx
    mov     rdx, rax
    shl     rdx, 25
    xor     rax, rdx
    mov     rdx, rax
    shr     rdx, 27
    xor     rax, rdx
    mov     [rbx], rax
    mov     rdx, 0x2545F4914F6CDD1D
    imul    rax, rdx
    shr     rax, 40
    cvtsi2ss xmm0, eax
    mulss   xmm0, [rel f_inv_2p24]

    movss   xmm4, [rsp]                 ; topp
    movss   xmm5, [rel f_one]
    subss   xmm5, xmm4                  ; 1 - topp
    ucomiss xmm5, [rel f_tiny]
    jbe     .full_cdf

    movss   xmm3, [r13]
    mov     rcx, 1
.mp_lp:
    cmp     rcx, r14
    jae     .mp_done
    maxss   xmm3, [r13 + rcx*4]
    inc     rcx
    jmp     .mp_lp
.mp_done:
    mulss   xmm3, [rel f_min_p]
    mulss   xmm3, xmm5                  ; threshold
    xorps   xmm6, xmm6
    xor     ecx, ecx
.sum_lp:
    cmp     rcx, r14
    jae     .sum_done
    movss   xmm7, [r13 + rcx*4]
    ucomiss xmm7, xmm3
    jb      .sum_skip
    addss   xmm6, xmm7
.sum_skip:
    inc     rcx
    jmp     .sum_lp
.sum_done:
    mulss   xmm0, xmm6                  ; target = u * kept_sum
    xorps   xmm6, xmm6
    xor     eax, eax
    xor     edx, edx
.cdf_filt:
    cmp     rax, r14
    jae     .ret_last
    movss   xmm7, [r13 + rax*4]
    ucomiss xmm7, xmm3
    jb      .cf_next
    mov     rdx, rax
    addss   xmm6, xmm7
    ucomiss xmm6, xmm0
    jae     .ret_rax
.cf_next:
    inc     rax
    jmp     .cdf_filt
.ret_last:
    mov     rax, rdx
    jmp     .ret_rax

.full_cdf:
    xorps   xmm6, xmm6
    xor     eax, eax
.cdf_lp:
    cmp     rax, r14
    jae     .ret_end
    addss   xmm6, [r13 + rax*4]
    ucomiss xmm6, xmm0
    jae     .ret_rax
    inc     rax
    jmp     .cdf_lp
.ret_end:
    lea     rax, [r14 - 1]
.ret_rax:
    add     rsp, 24
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

section .rodata
align 16
i_127x4:     dd 127, 127, 127, 127
i_abs_mask4: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
i_sign_mask4: dd 0x80000000, 0x80000000, 0x80000000, 0x80000000
f_one:       dd 1.0
f_exp_hi:    dd 88.3762626647949
f_exp_lo:    dd -87.3365447504000
f_log2e:     dd 1.4426950408889634
f_ln2_hi:    dd 0.693359375
f_ln2_lo:    dd -0.000212194440
f_exp_c2:    dd 0.5
f_exp_c3:    dd 0.1666666716337204
f_exp_c4:    dd 0.0416666679084301
f_exp_c5:    dd 0.008333333767950535
f_exp_c6:    dd 0.0013888889225199819
f_inv_2p24:  dd 5.960464477539063e-8
f_tiny:      dd 1.0e-5
f_min_p:     dd 1.0

align 16
d_one:       dq 1.0
d_half:      dq 0.5
d_sqrt2:     dq 1.4142135623730951
d_ln2_full:  dq 0.69314718055994530942
d_log2e:     dq 1.44269504088896340736
d_ln2_hi:    dq 0.69314718055994530942
d_ln2_lo:    dq 0.0
d_inv_pio2:  dq 0.63661977236758134308
d_pio2_hi:   dq 0x3FF921FB54400000
d_pio2_lo:   dq 0x3DD0B4611A626331
d_sign_mask: dq 0x8000000000000000, 0

d_sin_s1:    dq -0.16666666666666666667
d_sin_s2:    dq  0.00833333333333333333
d_sin_s3:    dq -0.00019841269841269841
d_sin_s4:    dq  0.00000275573192239859
d_sin_s5:    dq -0.00000002505210838544

d_cos_c1:    dq -0.5
d_cos_c2:    dq  0.04166666666666666667
d_cos_c3:    dq -0.00138888888888888889
d_cos_c4:    dq  0.00002480158730158730
d_cos_c5:    dq -0.00000027557319223986

d_inv3:      dq 0.33333333333333333333
d_inv5:      dq 0.2
d_inv7:      dq 0.14285714285714285714
d_inv9:      dq 0.11111111111111111111
d_inv11:     dq 0.09090909090909090909
d_inv13:     dq 0.07692307692307692308

d_e3:        dq 0.16666666666666666667
d_e4:        dq 0.04166666666666666667
d_e5:        dq 0.00833333333333333333
d_e6:        dq 0.00138888888888888889
d_e7:        dq 0.00019841269841269841
d_e8:        dq 0.00002480158730158730
d_e9:        dq 0.00000275573192239859
d_e10:       dq 0.00000027557319223986
