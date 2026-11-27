; ============================================================================
; transformer.asm — Full Qwen3-0.6B Transformer Forward Pass & Model Loader
;
; Implements exact Qwen3 architecture:
;   - Q8_0 tied embeddings + LM head
;   - 28 layers: RMSNorm -> Q/K/V (shared Q8_0 activation quant) -> per-head
;     QK-Norm -> split-half NeoX RoPE -> KV-cache -> GQA Attention (16Q/8KV)
;     -> O-proj + residual -> RMSNorm -> SwiGLU MLP + residual
;   - Final RMSNorm -> tied LM head logits
; ============================================================================

bits 64
default rel

%include "constants.inc"

%ifndef FAST_Q8
%define FAST_Q8 1
%endif

%ifndef BARE_METAL
extern sys_openat_ro
extern sys_close
extern sys_fstat
extern sys_mmap_file
%endif
extern sys_mmap_anon
extern sys_munmap

extern init_rope_freqs
extern compute_rope_cs
extern rope_apply_avx2
extern rmsnorm_avx2
extern softmax_avx2
extern silu_mul_avx2
extern vec_add_avx2

extern matmul_set_fp16
extern matmul_set_quant
extern dequant_row_q8_0
extern dequant_row_q4_0
extern dot_f32_avx2
extern saxpy_f32_avx2

extern tp_matmul_q8_0
%if FAST_Q8
extern tp_gqa_attn
%endif

section .text

global g_ctx
global g_kv8_mode
global kv8_store_row
global kv8_dot
global kv8_saxpy
global model_init
global model_free
global transformer_forward
%if FAST_Q8
global gqa_attn_range
%endif

; Helper macro: align reg up to 64 bytes
%macro ALIGN64 1
    add     %1, 63
    and     %1, -64
%endmacro

; ----------------------------------------------------------------------------
; Linux:      int64 model_init(const char *path, uint64 max_seq_override)
; Bare-Metal: int64 model_init(const void *base, uint64 size, uint64 max_seq_override)
; Returns 0 on success, negative error code on failure.
; ----------------------------------------------------------------------------
model_init:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, STAT_SIZE + 8          ; 6 pushes (48) + 152 + 8(ret) = 208 (16B aligned)

    lea     rbx, [rel g_ctx]
    ; Phase B2: latch the runtime KV-precision selection (set by the
    ; frontend via g_kv8_mode BEFORE model_init; default 0 = FP32 KV).
    mov     eax, [rel g_kv8_mode]
    mov     [rbx + CTX_KV8], eax
%ifdef BARE_METAL
    mov     r15, rdi                    ; base ptr in physical RAM
    mov     r14, rsi                    ; size
    mov     r12, rdx                    ; max_seq_override
%else
    mov     r12, rsi                    ; max_seq_override

    ; Open .asmbin read-only
    call    sys_openat_ro
    test    rax, rax
    js      .err
    mov     r13, rax                    ; fd

    ; fstat to get file size
    mov     rdi, r13
    mov     rsi, rsp
    call    sys_fstat
    test    rax, rax
    js      .err_close
    mov     r14, [rsp + STAT_ST_SIZE]   ; file size

    ; mmap entire .asmbin read-only
    mov     rdi, r14
    mov     rsi, r13
    call    sys_mmap_file
    mov     r15, rax                    ; mmap_base

    ; Close fd (mmap keeps mapping alive)
    mov     rdi, r13
    call    sys_close

    test    r15, r15
    js      .err_mmap
%endif

    ; Verify header magic and version (v1 fp32 scales, v2 fp16 scales, v3 quant+lm_head)
    cmp     dword [r15 + HDR_MAGIC], ASMBIN_MAGIC
    jne     .err_bad_hdr
    mov     eax, [r15 + HDR_VERSION]
    cmp     eax, ASMBIN_VERSION
    je      .ver_ok
    cmp     eax, ASMBIN_VERSION_V2
    je      .ver_ok
    cmp     eax, ASMBIN_VERSION_V3
    jne     .err_bad_hdr
.ver_ok:
    ; v3 header extension (reserved tail of v1/v2 header): quant type and
    ; optional untied lm_head offset. v1/v2 files keep the Q8_0/tied defaults.
    mov     dword [rbx + CTX_QUANT], 0
    mov     qword [rbx + CTX_LM_HEAD_PTR], 0
    cmp     eax, ASMBIN_VERSION_V3
    jne     .ver_ext_done
    mov     eax, [r15 + HDR_QUANT]
    mov     [rbx + CTX_QUANT], eax
    mov     rax, [r15 + HDR_OFF_LM_HEAD]
    test    rax, rax
    jz      .ver_ext_done
    add     rax, r15
    mov     [rbx + CTX_LM_HEAD_PTR], rax
.ver_ext_done:
    mov     edi, [rbx + CTX_QUANT]
    call    matmul_set_quant
    mov     eax, [r15 + HDR_VERSION]    ; restore version for scale-mode logic below
    xor     ecx, ecx
    test    dword [r15 + HDR_FLAGS], HDR_FLAG_FP16_SCALES
    setnz   cl
    cmp     eax, ASMBIN_VERSION_V3
    je      .store_scale_mode           ; v3: flag bit alone decides Q8 scale dtype
    cmp     eax, ASMBIN_VERSION_V2
    jb      .store_scale_mode
    mov     ecx, 1
.store_scale_mode:
    mov     [rbx + CTX_FP16_SCALES], ecx
    mov     edx, 3
    add     edx, ecx                    ; 3 for fp32 (K>>3), 4 for fp16 (K>>4)
    mov     [rbx + CTX_SCALE_SHIFT], edx
    mov     edi, ecx
    call    matmul_set_fp16

    mov     [rbx + CTX_MMAP_BASE], r15
    mov     [rbx + CTX_MMAP_SIZE], r14

    ; Load scalar dimensions from header
    mov     eax, [r15 + HDR_DIM]
    mov     [rbx + CTX_DIM], rax
    mov     eax, [r15 + HDR_HIDDEN_DIM]
    mov     [rbx + CTX_HIDDEN_DIM], rax
    mov     eax, [r15 + HDR_N_LAYERS]
    mov     [rbx + CTX_N_LAYERS], rax
    mov     eax, [r15 + HDR_N_HEADS]
    mov     [rbx + CTX_N_HEADS], rax
    mov     eax, [r15 + HDR_N_KV_HEADS]
    mov     [rbx + CTX_N_KV_HEADS], rax
    mov     eax, [r15 + HDR_HEAD_DIM]
    mov     [rbx + CTX_HEAD_DIM], rax

    ; q_dim = n_heads * head_dim; kv_dim = n_kv_heads * head_dim
    mov     rax, [rbx + CTX_N_HEADS]
    imul    rax, [rbx + CTX_HEAD_DIM]
    mov     [rbx + CTX_Q_DIM], rax
    mov     rax, [rbx + CTX_N_KV_HEADS]
    imul    rax, [rbx + CTX_HEAD_DIM]
    mov     [rbx + CTX_KV_DIM], rax

    mov     eax, [r15 + HDR_VOCAB_SIZE]
    mov     [rbx + CTX_VOCAB_SIZE], rax
    mov     eax, [r15 + HDR_MAX_SEQ_LEN]
    test    r12, r12
    jz      .use_hdr_seq
    cmp     r12, rax
    ja      .use_hdr_seq
    mov     rax, r12
.use_hdr_seq:
    mov     [rbx + CTX_MAX_SEQ], rax

    mov     rax, [r15 + HDR_LAYER_STRIDE]
    mov     [rbx + CTX_LAYER_STRIDE], rax
    mov     eax, [r15 + HDR_HT_MASK]
    mov     [rbx + CTX_HT_MASK], rax
    mov     eax, [r15 + HDR_EOS_1]
    mov     [rbx + CTX_EOS_1], rax
    mov     eax, [r15 + HDR_EOS_2]
    mov     [rbx + CTX_EOS_2], rax
    mov     eax, [r15 + HDR_RMS_EPS]
    mov     [rbx + CTX_RMS_EPS], eax
    mov     eax, [r15 + HDR_ROPE_THETA]
    mov     [rbx + CTX_ROPE_THETA], eax

    ; Resolve pointers into mmap'd .asmbin
    mov     rax, [r15 + HDR_OFF_TOKENIZER]
    add     rax, r15                    ; tok_base
    mov     rcx, [rax + TOKH_OFF_B2T]
    add     rcx, rax
    mov     [rbx + CTX_B2T_PTR], rcx
    mov     rcx, [rax + TOKH_OFF_OFFSETS]
    add     rcx, rax
    mov     [rbx + CTX_TOK_OFFS_PTR], rcx
    mov     rcx, [rax + TOKH_OFF_BYTES]
    add     rcx, rax
    mov     [rbx + CTX_TOK_BYTES_PTR], rcx
    mov     rcx, [rax + TOKH_OFF_HT]
    add     rcx, rax
    mov     [rbx + CTX_HT_PTR], rcx

    mov     rax, [r15 + HDR_OFF_EMBED]
    add     rax, r15
    mov     [rbx + CTX_EMB_PTR], rax
    mov     rax, [r15 + HDR_OFF_LAYERS]
    add     rax, r15
    mov     [rbx + CTX_LAYERS_PTR], rax
    mov     rax, [r15 + HDR_OFF_FINAL_NORM]
    add     rax, r15
    mov     [rbx + CTX_FINAL_NORM_PTR], rax

    ; Compute single anonymous mmap arena size for all activation buffers + KV cache
    ; First pass: compute exact aligned offsets (stored temporarily as relative offsets!)
    xor     rbp, rbp                    ; running offset = 0

    %macro ALLOC_BUF 2
        ALIGN64 rbp
        mov     [rbx + %1], rbp
        add     rbp, %2
    %endmacro

    mov     rax, [rbx + CTX_DIM]
    shl     rax, 2                      ; dim * 4
    ALLOC_BUF CTX_BUF_X, rax
    ALLOC_BUF CTX_BUF_XB, rax

    ; Place buf_q, buf_k, buf_v CONTIGUOUSLY so Q+K+V execute in ONE fused matmul!
    mov     rax, [rbx + CTX_Q_DIM]
    shl     rax, 2                      ; q_dim * 4
    ALLOC_BUF CTX_BUF_Q, rax
    mov     rax, [rbx + CTX_KV_DIM]
    shl     rax, 2                      ; kv_dim * 4
    ALLOC_BUF CTX_BUF_K, rax
    ALLOC_BUF CTX_BUF_V, rax

    mov     rax, [rbx + CTX_Q_DIM]
    shl     rax, 2                      ; q_dim * 4
    ALLOC_BUF CTX_BUF_ATT_OUT, rax

    mov     rax, [rbx + CTX_N_HEADS]
    imul    rax, [rbx + CTX_MAX_SEQ]
    shl     rax, 2                      ; n_heads * max_seq * 4 (private per-head scores)
    ALLOC_BUF CTX_BUF_ATT_SCR, rax

    ; Place buf_gate and buf_up CONTIGUOUSLY so gate+up execute in ONE fused matmul!
    mov     rax, [rbx + CTX_HIDDEN_DIM]
    shl     rax, 2                      ; hidden_dim * 4
    ALLOC_BUF CTX_BUF_GATE, rax
    ALLOC_BUF CTX_BUF_UP, rax

    mov     rax, [rbx + CTX_VOCAB_SIZE]
    shl     rax, 2                      ; vocab_size * 4
    ALLOC_BUF CTX_BUF_LOGITS, rax
    ALLOC_BUF CTX_BUF_PROBS, rax

    ; Activation Q8_0 buffers (max K = max(dim, q_dim, hidden_dim) <= hidden_dim + 4096)
    mov     rax, [rbx + CTX_HIDDEN_DIM]
    cmp     rax, [rbx + CTX_Q_DIM]
    jae     .kmax_ok
    mov     rax, [rbx + CTX_Q_DIM]
.kmax_ok:
    ALLOC_BUF CTX_BUF_XQ, rax           ; max_K int8
    mov     rcx, rax
    shr     rcx, 3                      ; (max_K / 32) * 4
    ALLOC_BUF CTX_BUF_XS, rcx

    ; RoPE buffers: inv_freq (head_dim/2 * 8), cos (head_dim/2 * 4), sin (head_dim/2 * 4)
    mov     rax, [rbx + CTX_HEAD_DIM]
    shl     rax, 2                      ; (head_dim/2) * 8 = head_dim * 4
    ALLOC_BUF CTX_BUF_INV_FREQ, rax
    shr     rax, 1                      ; (head_dim/2) * 4
    ALLOC_BUF CTX_BUF_COS, rax
    ALLOC_BUF CTX_BUF_SIN, rax

    ; Prompt & gen token buffers
    ALLOC_BUF CTX_BUF_PROMPT, MAX_PROMPT_TOKENS * 4
    ALLOC_BUF CTX_BUF_GEN,    MAX_GEN_TOKENS * 4

    ; KV-cache sizing depends on the latched precision:
    ;   FP32: each cache is n_layers * max_seq * kv_dim * 4 bytes, no scales.
    ;   INT8: each cache is n_layers * max_seq * kv_dim int8 bytes, plus a
    ;         scale array of n_layers * n_kv_heads * max_seq fp32 values.
    cmp     dword [rbx + CTX_KV8], 0
    jne     .kv8_arena
    mov     rax, [rbx + CTX_N_LAYERS]
    imul    rax, [rbx + CTX_MAX_SEQ]
    imul    rax, [rbx + CTX_KV_DIM]
    shl     rax, 2
    ALLOC_BUF CTX_BUF_K_CACHE, rax
    ALLOC_BUF CTX_BUF_V_CACHE, rax
    xor     eax, eax
    ALLOC_BUF CTX_BUF_K_SCALE, rax
    ALLOC_BUF CTX_BUF_V_SCALE, rax
    jmp     .kv_arena_done
.kv8_arena:
    mov     rax, [rbx + CTX_N_LAYERS]
    imul    rax, [rbx + CTX_MAX_SEQ]
    imul    rax, [rbx + CTX_KV_DIM]
    ALLOC_BUF CTX_BUF_K_CACHE, rax
    ALLOC_BUF CTX_BUF_V_CACHE, rax
    mov     rax, [rbx + CTX_N_LAYERS]
    imul    rax, [rbx + CTX_N_KV_HEADS]
    imul    rax, [rbx + CTX_MAX_SEQ]
    shl     rax, 2
    ALLOC_BUF CTX_BUF_K_SCALE, rax
    ALLOC_BUF CTX_BUF_V_SCALE, rax
.kv_arena_done:

    ALIGN64 rbp
    mov     [rbx + CTX_ARENA_SIZE], rbp

    ; Allocate arena via anonymous mmap
    mov     rdi, rbp
    call    sys_mmap_anon
    test    rax, rax
    js      .err_arena
    mov     [rbx + CTX_ARENA_BASE], rax

    ; Relocate all 20 CTX_BUF_* offsets -> absolute pointers
    lea     rcx, [rbx + CTX_BUF_X]
    mov     edx, 20
.reloc_lp:
    add     [rcx], rax
    add     rcx, 8
    dec     edx
    jnz     .reloc_lp
    ; Phase B2: the two INT8-KV scale buffers live past the contiguous
    ; 20-slot range (offsets 400/408); relocate them separately. In FP32
    ; mode they were allocated with size 0 and are never dereferenced.
    add     [rbx + CTX_BUF_K_SCALE], rax
    add     [rbx + CTX_BUF_V_SCALE], rax

    ; Precompute exact FP64 RoPE inverse frequencies
    mov     rdi, [rbx + CTX_BUF_INV_FREQ]
    mov     rsi, [rbx + CTX_HEAD_DIM]
    vmovss  xmm0, [rbx + CTX_ROPE_THETA]
    call    init_rope_freqs

    xor     eax, eax                    ; success!
    jmp     .ret

.err_arena:
    mov     rdi, r15
    mov     rsi, r14
    call    sys_munmap
    mov     rax, -4
    jmp     .ret
.err_bad_hdr:
    mov     rdi, r15
    mov     rsi, r14
    call    sys_munmap
    mov     rax, -3
    jmp     .ret
%ifndef BARE_METAL
.err_mmap:
    mov     rax, -2
    jmp     .ret
.err_close:
    mov     rdi, r13
    call    sys_close
.err:
    mov     rax, -1
%endif
.ret:
    add     rsp, STAT_SIZE + 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void model_free(void)
; Unmaps arena and .asmbin file cleanly.
; ----------------------------------------------------------------------------
model_free:
    push    rbx
    lea     rbx, [rel g_ctx]
    mov     rdi, [rbx + CTX_ARENA_BASE]
    test    rdi, rdi
    jz      .unmap_model
    mov     rsi, [rbx + CTX_ARENA_SIZE]
    call    sys_munmap
.unmap_model:
    mov     rdi, [rbx + CTX_MMAP_BASE]
    test    rdi, rdi
    jz      .done
    mov     rsi, [rbx + CTX_MMAP_SIZE]
    call    sys_munmap
.done:
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void transformer_forward(uint32 token_id, uint64 pos, int compute_logits)
; rdi = token_id, rsi = pos, rdx = compute_logits (0 during non-final prefill)
; ----------------------------------------------------------------------------
transformer_forward:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    ; Reserve 128 bytes of stack locals (6 pushes=48 + 128 + 8(ret)=184 -> use 136 for 16B align!)
    sub     rsp, 136
    ; Stack locals:
    ;   [rsp + 0]  = pos
    ;   [rsp + 8]  = compute_logits
    ;   [rsp + 16] = layer_idx l
    ;   [rsp + 24] = p_in_norm
    ;   [rsp + 32] = p_q_norm
    ;   [rsp + 40] = p_k_norm
    ;   [rsp + 48] = p_post_norm
    ;   [rsp + 56] = p_q_proj
    ;   [rsp + 64] = p_k_proj
    ;   [rsp + 72] = p_v_proj
    ;   [rsp + 80] = p_o_proj
    ;   [rsp + 88] = p_gate_proj
    ;   [rsp + 96] = p_up_proj
    ;   [rsp + 104]= p_down_proj
    ;   [rsp + 112]= att_scale (float32)
    ;   [rsp + 116]= gqa_ratio (uint32)
    ;   [rsp + 120]= layer_kv_base_bytes (l * max_seq * kv_dim * 4)

    mov     [rsp + 0], rsi              ; pos
    mov     [rsp + 8], rdx              ; compute_logits
    lea     rbx, [rel g_ctx]

    ; Precompute att_scale = 1.0f / sqrt(head_dim) and gqa_ratio = n_heads / n_kv_heads
    mov     rax, [rbx + CTX_HEAD_DIM]
    vcvtsi2ss xmm0, xmm0, rax
    vsqrtss xmm0, xmm0, xmm0
    vmovss  xmm1, [rel t_one]
    vdivss  xmm1, xmm1, xmm0
    vmovss  [rsp + 112], xmm1

    mov     rax, [rbx + CTX_N_HEADS]
    xor     edx, edx
    div     qword [rbx + CTX_N_KV_HEADS]
    mov     [rsp + 116], eax

    ; 1. Embedding lookup: dequantize row token_id of embed_tokens into buf_x
    mov     rax, [rbx + CTX_DIM]
    cmp     dword [rbx + CTX_QUANT], QUANT_Q4_0
    je      .emb_q4
    mov     ecx, [rbx + CTX_SCALE_SHIFT]
    mov     rdx, rax
    shr     rdx, cl
    add     rdx, rax                    ; emb_row_stride = dim + (dim >> scale_shift)
    imul    rdi, rdx
    add     rdi, [rbx + CTX_EMB_PTR]
    mov     rsi, [rbx + CTX_BUF_X]
    mov     rdx, rax                    ; dim
    call    dequant_row_q8_0
    jmp     .emb_done
.emb_q4:
    mov     rdx, rax
    shr     rdx, 5
    imul    rdx, 18                     ; emb_row_stride = (dim / 32) * 18
    imul    rdi, rdx
    add     rdi, [rbx + CTX_EMB_PTR]
    mov     rsi, [rbx + CTX_BUF_X]
    mov     rdx, rax                    ; dim
    call    dequant_row_q4_0
.emb_done:

    ; 2. Compute RoPE cos/sin tables ONCE for this position (reused by all 28 layers!)
    mov     rdi, [rbx + CTX_BUF_COS]
    mov     rsi, [rbx + CTX_BUF_SIN]
    mov     rdx, [rbx + CTX_BUF_INV_FREQ]
    mov     rcx, [rbx + CTX_HEAD_DIM]
    shr     rcx, 1                      ; half_dim
    mov     r8,  [rsp + 0]              ; pos
    call    compute_rope_cs

    ; 3. Transformer Layer Loop (l = 0 .. n_layers - 1)
    mov     qword [rsp + 16], 0

.layer_lp:
    mov     rax, [rsp + 16]
    cmp     rax, [rbx + CTX_N_LAYERS]
    jae     .layers_done

    ; Compute all 11 tensor pointers for layer l (matching export_weights.py layout)
    imul    rax, [rbx + CTX_LAYER_STRIDE]
    add     rax, [rbx + CTX_LAYERS_PTR]

    mov     [rsp + 24], rax             ; in_norm
    mov     rcx, [rbx + CTX_DIM]
    shl     rcx, 2
    add     rax, rcx
    mov     [rsp + 32], rax             ; q_norm
    mov     rcx, [rbx + CTX_HEAD_DIM]
    shl     rcx, 2
    add     rax, rcx
    mov     [rsp + 40], rax             ; k_norm
    add     rax, rcx
    mov     [rsp + 48], rax             ; post_norm
    mov     rcx, [rbx + CTX_DIM]
    shl     rcx, 2
    add     rax, rcx

    ; Helper: row_stride(K) = K + (K >> scale_shift) [3 for v1 fp32, 4 for v2 fp16]
    ;         Q4_0 (v3): row_stride(K) = (K / 32) * 18
    mov     ecx, [rbx + CTX_SCALE_SHIFT]
    mov     r12, [rbx + CTX_DIM]
    mov     r13, r12
    shr     r13, cl
    add     r12, r13                    ; r12 = dim_stride (1152 v1 / 1088 v2)
    cmp     dword [rbx + CTX_QUANT], QUANT_Q4_0
    jne     .dim_stride_ok
    mov     r12, [rbx + CTX_DIM]
    shr     r12, 5
    imul    r12, 18                     ; r12 = dim_stride Q4_0 (576 for K=1024)
.dim_stride_ok:

    ALIGN64 rax
    mov     [rsp + 56], rax             ; q_proj [q_dim, dim]
    mov     rcx, [rbx + CTX_Q_DIM]
    imul    rcx, r12
    add     rax, rcx

    ALIGN64 rax
    mov     [rsp + 64], rax             ; k_proj [kv_dim, dim]
    mov     rcx, [rbx + CTX_KV_DIM]
    imul    rcx, r12
    add     rax, rcx

    ALIGN64 rax
    mov     [rsp + 72], rax             ; v_proj [kv_dim, dim]
    add     rax, rcx

    ALIGN64 rax
    mov     [rsp + 80], rax             ; o_proj [dim, q_dim]
    mov     ecx, [rbx + CTX_SCALE_SHIFT]
    mov     r13, [rbx + CTX_Q_DIM]
    mov     rdx, r13
    shr     rdx, cl
    add     r13, rdx                    ; q_dim_stride (2304 v1 / 2176 v2)
    cmp     dword [rbx + CTX_QUANT], QUANT_Q4_0
    jne     .qdim_stride_ok
    mov     r13, [rbx + CTX_Q_DIM]
    shr     r13, 5
    imul    r13, 18                     ; q_dim_stride Q4_0
.qdim_stride_ok:
    imul    r13, [rbx + CTX_DIM]
    add     rax, r13

    ALIGN64 rax
    mov     [rsp + 88], rax             ; gate_proj [hidden_dim, dim]
    mov     rcx, [rbx + CTX_HIDDEN_DIM]
    imul    rcx, r12
    add     rax, rcx

    ALIGN64 rax
    mov     [rsp + 96], rax             ; up_proj [hidden_dim, dim]
    add     rax, rcx

    ALIGN64 rax
    mov     [rsp + 104], rax            ; down_proj [dim, hidden_dim]

    ; --- 3a. Input RMSNorm: buf_xb = rmsnorm(buf_x, in_norm) ---
    mov     rdi, [rbx + CTX_BUF_XB]
    mov     rsi, [rbx + CTX_BUF_X]
    mov     rdx, [rsp + 24]
    mov     rcx, [rbx + CTX_DIM]
    vmovss  xmm0, [rbx + CTX_RMS_EPS]
    call    rmsnorm_avx2

    ; --- 3b. Fused Q + K + V projection in ONE parallel matmul (zero padding between q/k/v!) ---
    mov     rdi, [rsp + 56]             ; q_proj (contiguous with k_proj, v_proj)
    mov     rsi, [rbx + CTX_BUF_XB]
    mov     rdx, [rbx + CTX_BUF_Q]      ; buf_q (contiguous with buf_k, buf_v)
    mov     rcx, [rbx + CTX_Q_DIM]
    add     rcx, [rbx + CTX_KV_DIM]
    add     rcx, [rbx + CTX_KV_DIM]     ; M = q_dim + 2*kv_dim (4096)
    mov     r8,  [rbx + CTX_DIM]        ; K = dim (1024)
    call    tp_matmul_q8_0

    ; --- 3c. Qwen3 QK-Norm (RMSNorm per head over head_dim, in-place) ---
    mov     r12, [rbx + CTX_BUF_Q]
    mov     r13, [rbx + CTX_N_HEADS]
    mov     r14, [rbx + CTX_HEAD_DIM]
    shl     r14, 2                      ; head_bytes
.qnorm_lp:
    mov     rdi, r12
    mov     rsi, r12
    mov     rdx, [rsp + 32]             ; q_norm
    mov     rcx, [rbx + CTX_HEAD_DIM]
    vmovss  xmm0, [rbx + CTX_RMS_EPS]
    call    rmsnorm_avx2
    add     r12, r14
    dec     r13
    jnz     .qnorm_lp

    mov     r12, [rbx + CTX_BUF_K]
    mov     r13, [rbx + CTX_N_KV_HEADS]
.knorm_lp:
    mov     rdi, r12
    mov     rsi, r12
    mov     rdx, [rsp + 40]             ; k_norm
    mov     rcx, [rbx + CTX_HEAD_DIM]
    vmovss  xmm0, [rbx + CTX_RMS_EPS]
    call    rmsnorm_avx2
    add     r12, r14
    dec     r13
    jnz     .knorm_lp

    ; --- 3d. Split-half RoPE on Q and K ---
    mov     rdi, [rbx + CTX_BUF_Q]
    mov     rsi, [rbx + CTX_BUF_COS]
    mov     rdx, [rbx + CTX_BUF_SIN]
    mov     rcx, [rbx + CTX_N_HEADS]
    mov     r8,  [rbx + CTX_HEAD_DIM]
    call    rope_apply_avx2

    mov     rdi, [rbx + CTX_BUF_K]
    mov     rsi, [rbx + CTX_BUF_COS]
    mov     rdx, [rbx + CTX_BUF_SIN]
    mov     rcx, [rbx + CTX_N_KV_HEADS]
    mov     r8,  [rbx + CTX_HEAD_DIM]
    call    rope_apply_avx2

    ; --- 3e. Store K, V at contiguous cache[l, kv_h, pos, head_dim] ---
    ; layer_kv_base_bytes = l * max_seq * kv_dim * 4
    mov     rax, [rsp + 16]             ; l
    imul    rax, [rbx + CTX_MAX_SEQ]
    imul    rax, [rbx + CTX_KV_DIM]
    shl     rax, 2
    mov     [rsp + 120], rax

%if FAST_Q8
    ; Phase B2: INT8 KV store + attention lives in .kv8_store_fast below.
    cmp     dword [rbx + CTX_KV8], 0
    jne     .kv8_store_fast
    ; Head-major contiguous KV layout: cache[l, kv_h, pos, head_dim]
    ; Eliminates 4KB L1D set aliasing & TLB thrashing across timesteps!
    mov     r14, [rbx + CTX_HEAD_DIM]
    shl     r14, 2                      ; head_bytes (512)
    mov     r15, [rbx + CTX_MAX_SEQ]
    imul    r15, r14                    ; kv_head_stride = max_seq * head_bytes
    mov     rcx, [rsp + 0]              ; pos
    imul    rcx, r14                    ; pos_off = pos * head_bytes
    add     rax, rcx                    ; layer_kv_base + pos_off

    mov     rdi, [rbx + CTX_BUF_K_CACHE]
    add     rdi, rax
    mov     rdx, [rbx + CTX_BUF_V_CACHE]
    add     rdx, rax
    mov     rsi, [rbx + CTX_BUF_K]
    mov     r8,  [rbx + CTX_BUF_V]
    mov     r12, [rbx + CTX_N_KV_HEADS]
.kv_head_lp:
    xor     r9d, r9d
.kv_copy_lp:
    cmp     r9, r14
    jae     .kv_head_next
    vmovups ymm0, [rsi + r9]
    vmovups ymm1, [r8 + r9]
    vmovups [rdi + r9], ymm0
    vmovups [rdx + r9], ymm1
    add     r9, 32
    jmp     .kv_copy_lp
.kv_head_next:
    add     rsi, r14
    add     r8,  r14
    add     rdi, r15
    add     rdx, r15
    dec     r12
    jnz     .kv_head_lp

    ; --- 3f. Parallel GQA Attention over heads h = 0 .. n_heads - 1 ---
    mov     rdi, [rsp + 120]            ; layer_kv_base
    mov     rsi, [rsp + 0]              ; pos
    mov     edx, [rsp + 116]            ; gqa_ratio (upper 32 bits)
    shl     rdx, 32
    mov     eax, [rsp + 112]            ; att_scale float32 bits (lower 32 bits)
    or      rdx, rax
    mov     rcx, [rbx + CTX_N_HEADS]
    call    tp_gqa_attn
    jmp     .att_done

.kv8_store_fast:
    ; INT8 store, same head-major layout as FP32 but 1 byte/elem:
    ;   data[l, kv_h, pos, head_dim] int8, scale[l, kv_h, pos] fp32.
    ; base8 (data byte offset of layer l) = l * max_seq * kv_dim.
    mov     rax, [rsp + 16]             ; l
    imul    rax, [rbx + CTX_MAX_SEQ]
    imul    rax, [rbx + CTX_KV_DIM]
    mov     rbp, rax                    ; rbp = base8
    ; scale_base (fp32 element offset of layer l) = l * n_kv_heads * max_seq
    mov     rax, [rsp + 16]
    imul    rax, [rbx + CTX_N_KV_HEADS]
    imul    rax, [rbx + CTX_MAX_SEQ]
    mov     r13, rax                    ; r13 = scale_base
    mov     r14, [rbx + CTX_HEAD_DIM]   ; head_dim (elements = int8 row bytes)
    mov     r15, [rbx + CTX_MAX_SEQ]
    imul    r15, r14                    ; kv_head_stride8 = max_seq * head_dim
    xor     r12d, r12d                  ; kv_h = 0
.kv8s_lp:
    cmp     r12, [rbx + CTX_N_KV_HEADS]
    jae     .kv8s_done
    ; data dst = cache + base8 + kv_h*stride8 + pos*head_dim
    mov     rax, r12
    imul    rax, r15
    add     rax, rbp
    mov     rcx, [rsp + 0]              ; pos
    imul    rcx, r14
    add     rax, rcx
    ; scale dst = scale_buf + (scale_base + kv_h*max_seq + pos) * 4
    mov     rcx, r12
    imul    rcx, [rbx + CTX_MAX_SEQ]
    add     rcx, r13
    add     rcx, [rsp + 0]
    shl     rcx, 2
    ; src = buf_k / buf_v + kv_h * head_dim * 4
    mov     rdx, r12
    imul    rdx, r14
    shl     rdx, 2
    ; K row
    mov     rdi, [rbx + CTX_BUF_K_CACHE]
    add     rdi, rax
    mov     rsi, [rbx + CTX_BUF_K]
    add     rsi, rdx
    push    rax
    push    rcx
    push    rdx
    mov     r8, [rbx + CTX_BUF_K_SCALE]
    add     r8, rcx
    mov     rdx, r14                    ; n = head_dim
    call    kv8_store_row
    pop     rdx
    pop     rcx
    pop     rax
    ; V row
    mov     rdi, [rbx + CTX_BUF_V_CACHE]
    add     rdi, rax
    mov     rsi, [rbx + CTX_BUF_V]
    add     rsi, rdx
    mov     r8, [rbx + CTX_BUF_V_SCALE]
    add     r8, rcx
    mov     rdx, r14
    call    kv8_store_row
    inc     r12
    jmp     .kv8s_lp
.kv8s_done:
    ; Parallel GQA attention; gqa_attn_range derives the INT8 addressing
    ; (data + scales) from CTX_KV8 and the layer data base in rdi.
    mov     rdi, rbp                    ; layer data base8
    mov     rsi, [rsp + 0]              ; pos
    mov     edx, [rsp + 116]            ; gqa_ratio (upper 32 bits)
    shl     rdx, 32
    mov     eax, [rsp + 112]            ; att_scale float32 bits (lower 32 bits)
    or      rdx, rax
    mov     rcx, [rbx + CTX_N_HEADS]
    call    tp_gqa_attn
    jmp     .att_done
%else
    ; Phase B2: INT8 KV store + attention lives in .kv8_legacy below.
    cmp     dword [rbx + CTX_KV8], 0
    jne     .kv8_legacy
    ; Legacy layout: cache[l, pos, kv_h, head_dim]
    mov     rcx, [rsp + 0]              ; pos
    imul    rcx, [rbx + CTX_KV_DIM]
    shl     rcx, 2
    add     rax, rcx                    ; total byte offset into k_cache / v_cache

    mov     rdi, [rbx + CTX_BUF_K_CACHE]
    add     rdi, rax
    mov     rsi, [rbx + CTX_BUF_K]
    mov     rdx, [rbx + CTX_BUF_V_CACHE]
    add     rdx, rax
    mov     r8,  [rbx + CTX_BUF_V]
    mov     rcx, [rbx + CTX_KV_DIM]
    shl     rcx, 2                      ; kv_bytes
    xor     r9d, r9d
.kv_copy_lp:
    cmp     r9, rcx
    jae     .kv_copy_done
    vmovups ymm0, [rsi + r9]
    vmovups ymm1, [r8 + r9]
    vmovups [rdi + r9], ymm0
    vmovups [rdx + r9], ymm1
    add     r9, 32
    jmp     .kv_copy_lp
.kv_copy_done:

    ; --- 3f. GQA Attention over all heads h = 0 .. n_heads - 1 ---
    xor     r12d, r12d                  ; h = 0
.head_lp:
    cmp     r12, [rbx + CTX_N_HEADS]
    jae     .att_done

    ; kv_h = h / gqa_ratio
    mov     eax, r12d
    xor     edx, edx
    div     dword [rsp + 116]           ; eax = kv_h
    imul    rax, [rbx + CTX_HEAD_DIM]
    shl     rax, 2                      ; kv_h_bytes = kv_h * head_dim * 4
    mov     r13, rax                    ; r13 = kv_h_bytes

    ; q_head = buf_q + h * head_dim * 4
    mov     rax, r12
    imul    rax, [rbx + CTX_HEAD_DIM]
    shl     rax, 2
    mov     r14, [rbx + CTX_BUF_Q]
    add     r14, rax                    ; r14 = q_head

    ; Compute attention scores[0..pos]: dot(q_head, k_cache[l, t, kv_h]) * att_scale
    mov     r15, [rbx + CTX_BUF_K_CACHE]
    add     r15, [rsp + 120]            ; layer_k_base
    add     r15, r13                    ; k_ptr for t = 0
    mov     rbp, [rbx + CTX_KV_DIM]
    shl     rbp, 2                      ; step per timestep t = kv_dim * 4

    xor     ecx, ecx                    ; t = 0
    mov     r11, [rbx + CTX_BUF_ATT_SCR]
.score_lp:
    cmp     rcx, [rsp + 0]
    ja      .scores_done
    push    rcx
    push    r11                         ; 2 pushes -> 16B aligned
    mov     rdi, r14                    ; q_head
    mov     rsi, r15                    ; k_vec
    mov     rdx, [rbx + CTX_HEAD_DIM]
    call    dot_f32_avx2                ; xmm0 = dot
    pop     r11
    pop     rcx
    vmulss  xmm0, xmm0, [rsp + 112]     ; * att_scale
    vmovss  [r11 + rcx*4], xmm0
    add     r15, rbp
    inc     rcx
    jmp     .score_lp

.scores_done:
    ; Softmax scores[0..pos] (length = pos + 1)
    mov     rdi, [rbx + CTX_BUF_ATT_SCR]
    mov     rsi, [rsp + 0]
    inc     rsi
    call    softmax_avx2

    ; Zero att_head = buf_att_out + h * head_dim * 4
    mov     rax, r12
    imul    rax, [rbx + CTX_HEAD_DIM]
    shl     rax, 2
    mov     r14, [rbx + CTX_BUF_ATT_OUT]
    add     r14, rax                    ; r14 = att_head

    mov     rcx, [rbx + CTX_HEAD_DIM]
    shl     rcx, 2
    vxorps  ymm0, ymm0, ymm0
    xor     eax, eax
.zero_att:
    cmp     rax, rcx
    jae     .val_accum
    vmovups [r14 + rax], ymm0
    add     rax, 32
    jmp     .zero_att

.val_accum:
    ; Weighted sum of V vectors: att_head += probs[t] * v_cache[l, t, kv_h]
    mov     r15, [rbx + CTX_BUF_V_CACHE]
    add     r15, [rsp + 120]
    add     r15, r13                    ; v_ptr for t = 0
    xor     ecx, ecx
    mov     r11, [rbx + CTX_BUF_ATT_SCR]
.val_lp:
    cmp     rcx, [rsp + 0]
    ja      .head_next
    vmovss  xmm0, [r11 + rcx*4]         ; prob[t]
    push    rcx
    push    r11
    mov     rdi, r14                    ; att_head
    mov     rsi, r15                    ; v_vec
    mov     rdx, [rbx + CTX_HEAD_DIM]
    call    saxpy_f32_avx2
    pop     r11
    pop     rcx
    add     r15, rbp
    inc     rcx
    jmp     .val_lp

.head_next:
    inc     r12
    jmp     .head_lp

.kv8_legacy:
    ; INT8 store, legacy layout: data[l, pos, kv_h, head_dim] int8,
    ; scale[l, pos, kv_h] fp32. base8 = l * max_seq * kv_dim (kept at
    ; [rsp + 128]); scale_base = l * max_seq * n_kv_heads.
    mov     rax, [rsp + 16]             ; l
    imul    rax, [rbx + CTX_MAX_SEQ]
    imul    rax, [rbx + CTX_KV_DIM]
    mov     [rsp + 128], rax            ; base8
    mov     r14, [rbx + CTX_HEAD_DIM]
    xor     r12d, r12d                  ; kv_h = 0
.kv8l_store_lp:
    cmp     r12, [rbx + CTX_N_KV_HEADS]
    jae     .kv8l_store_done
    ; data dst = cache + base8 + pos*kv_dim + kv_h*head_dim
    mov     rax, [rsp + 0]              ; pos
    imul    rax, [rbx + CTX_KV_DIM]
    add     rax, [rsp + 128]
    mov     rcx, r12
    imul    rcx, r14
    add     rax, rcx
    ; scale dst = scale_buf + ((l*max_seq + pos)*n_kv_heads + kv_h) * 4
    mov     rcx, [rsp + 16]
    imul    rcx, [rbx + CTX_MAX_SEQ]
    add     rcx, [rsp + 0]
    imul    rcx, [rbx + CTX_N_KV_HEADS]
    add     rcx, r12
    shl     rcx, 2
    ; src = buf_k / buf_v + kv_h * head_dim * 4
    mov     rdx, r12
    imul    rdx, r14
    shl     rdx, 2
    mov     rdi, [rbx + CTX_BUF_K_CACHE]
    add     rdi, rax
    mov     rsi, [rbx + CTX_BUF_K]
    add     rsi, rdx
    push    rax
    push    rcx
    push    rdx
    mov     r8, [rbx + CTX_BUF_K_SCALE]
    add     r8, rcx
    mov     rdx, r14
    call    kv8_store_row
    pop     rdx
    pop     rcx
    pop     rax
    mov     rdi, [rbx + CTX_BUF_V_CACHE]
    add     rdi, rax
    mov     rsi, [rbx + CTX_BUF_V]
    add     rsi, rdx
    mov     r8, [rbx + CTX_BUF_V_SCALE]
    add     r8, rcx
    mov     rdx, r14
    call    kv8_store_row
    inc     r12
    jmp     .kv8l_store_lp
.kv8l_store_done:

    ; GQA attention over INT8 cache (single-threaded legacy path)
    xor     r12d, r12d                  ; h = 0
.head_lp8:
    cmp     r12, [rbx + CTX_N_HEADS]
    jae     .att_done
    ; kv_h = h / gqa_ratio; r13 = kv_h * head_dim (byte off within a row)
    mov     eax, r12d
    xor     edx, edx
    div     dword [rsp + 116]
    mov     r13, rax
    imul    r13, [rbx + CTX_HEAD_DIM]
    ; scale element base for (t=0, kv_h): (l*max_seq)*n_kv_heads + kv_h
    mov     rcx, [rsp + 16]
    imul    rcx, [rbx + CTX_MAX_SEQ]
    imul    rcx, [rbx + CTX_N_KV_HEADS]
    add     rcx, rax                    ; rax still = kv_h
    shl     rcx, 2
    mov     [rsp + 120], rcx            ; reuse local: kv8 scale byte base
    ; q_head = buf_q + h * head_dim * 4
    mov     rax, r12
    imul    rax, [rbx + CTX_HEAD_DIM]
    shl     rax, 2
    mov     r14, [rbx + CTX_BUF_Q]
    add     r14, rax
    ; Scores[0..pos]: kv8_dot(q_head, k_row(t)) * k_scale(t) * att_scale
    mov     r15, [rbx + CTX_BUF_K_CACHE]
    add     r15, [rsp + 128]            ; base8
    add     r15, r13                    ; k_ptr for t = 0
    mov     rbp, [rbx + CTX_KV_DIM]     ; step per t = kv_dim int8 bytes
    mov     r10, [rbx + CTX_BUF_K_SCALE]
    add     r10, [rsp + 120]            ; k_scale ptr for t = 0
    xor     ecx, ecx                    ; t = 0
    mov     r11, [rbx + CTX_BUF_ATT_SCR]
.score_lp8:
    cmp     rcx, [rsp + 0]
    ja      .scores_done8
    push    rcx
    push    r11
    push    r10
    mov     rdi, r14
    mov     rsi, r15
    mov     rdx, [rbx + CTX_HEAD_DIM]
    call    kv8_dot                     ; xmm0 = sum(q[i] * k_i8[i])
    pop     r10
    pop     r11
    pop     rcx
    vmulss  xmm0, xmm0, [r10]           ; * k_scale[t]
    vmulss  xmm0, xmm0, [rsp + 112]     ; * att_scale
    vmovss  [r11 + rcx*4], xmm0
    add     r15, rbp
    mov     rax, [rbx + CTX_N_KV_HEADS]
    shl     rax, 2
    add     r10, rax                    ; scale step per t = n_kv_heads * 4
    inc     rcx
    jmp     .score_lp8
.scores_done8:
    mov     rdi, [rbx + CTX_BUF_ATT_SCR]
    mov     rsi, [rsp + 0]
    inc     rsi
    call    softmax_avx2
    ; Zero att_head = buf_att_out + h * head_dim * 4
    mov     rax, r12
    imul    rax, [rbx + CTX_HEAD_DIM]
    shl     rax, 2
    mov     r14, [rbx + CTX_BUF_ATT_OUT]
    add     r14, rax
    mov     rcx, [rbx + CTX_HEAD_DIM]
    shl     rcx, 2
    vxorps  ymm0, ymm0, ymm0
    xor     eax, eax
.zero_att8:
    cmp     rax, rcx
    jae     .val_accum8
    vmovups [r14 + rax], ymm0
    add     rax, 32
    jmp     .zero_att8
.val_accum8:
    ; att_head += prob[t] * v_scale[t] * v_row(t)
    mov     r15, [rbx + CTX_BUF_V_CACHE]
    add     r15, [rsp + 128]
    add     r15, r13
    mov     r10, [rbx + CTX_BUF_V_SCALE]
    add     r10, [rsp + 120]
    xor     ecx, ecx
    mov     r11, [rbx + CTX_BUF_ATT_SCR]
.val_lp8:
    cmp     rcx, [rsp + 0]
    ja      .head_next8
    vmovss  xmm0, [r11 + rcx*4]         ; prob[t]
    vmulss  xmm0, xmm0, [r10]           ; * v_scale[t]
    push    rcx
    push    r11
    push    r10
    mov     rdi, r14
    mov     rsi, r15
    mov     rdx, [rbx + CTX_HEAD_DIM]
    call    kv8_saxpy                   ; att_head += xmm0 * v_i8[]
    pop     r10
    pop     r11
    pop     rcx
    add     r15, rbp
    mov     rax, [rbx + CTX_N_KV_HEADS]
    shl     rax, 2
    add     r10, rax
    inc     rcx
    jmp     .val_lp8
.head_next8:
    inc     r12
    jmp     .head_lp8
%endif

.att_done:
    ; --- 3g. Output projection + residual: buf_x += o_proj @ buf_att_out ---
    mov     rdi, [rsp + 80]             ; o_proj
    mov     rsi, [rbx + CTX_BUF_ATT_OUT]
    mov     rdx, [rbx + CTX_BUF_XB]
    mov     rcx, [rbx + CTX_DIM]
    mov     r8,  [rbx + CTX_Q_DIM]
    call    tp_matmul_q8_0

    mov     rdi, [rbx + CTX_BUF_X]
    mov     rsi, [rbx + CTX_BUF_XB]
    mov     rdx, [rbx + CTX_DIM]
    call    vec_add_avx2

    ; --- 3h. Post-attention RMSNorm + SwiGLU MLP + residual ---
    mov     rdi, [rbx + CTX_BUF_XB]
    mov     rsi, [rbx + CTX_BUF_X]
    mov     rdx, [rsp + 48]             ; post_norm
    mov     rcx, [rbx + CTX_DIM]
    vmovss  xmm0, [rbx + CTX_RMS_EPS]
    call    rmsnorm_avx2

    ; Fused gate_proj + up_proj in ONE parallel matmul (contiguous in weights & arena!)
    mov     rdi, [rsp + 88]             ; gate_proj (contiguous with up_proj)
    mov     rsi, [rbx + CTX_BUF_XB]
    mov     rdx, [rbx + CTX_BUF_GATE]   ; buf_gate (contiguous with buf_up)
    mov     rcx, [rbx + CTX_HIDDEN_DIM]
    add     rcx, rcx                    ; M = 2 * hidden_dim (6144)
    mov     r8,  [rbx + CTX_DIM]        ; K = dim (1024)
    call    tp_matmul_q8_0

    ; SwiGLU: buf_gate = silu(buf_gate) * buf_up
    mov     rdi, [rbx + CTX_BUF_GATE]
    mov     rsi, [rbx + CTX_BUF_UP]
    mov     rdx, [rbx + CTX_HIDDEN_DIM]
    call    silu_mul_avx2

    ; down_proj + residual
    mov     rdi, [rsp + 104]            ; down_proj
    mov     rsi, [rbx + CTX_BUF_GATE]
    mov     rdx, [rbx + CTX_BUF_XB]
    mov     rcx, [rbx + CTX_DIM]
    mov     r8,  [rbx + CTX_HIDDEN_DIM]
    call    tp_matmul_q8_0

    mov     rdi, [rbx + CTX_BUF_X]
    mov     rsi, [rbx + CTX_BUF_XB]
    mov     rdx, [rbx + CTX_DIM]
    call    vec_add_avx2

    inc     qword [rsp + 16]
    jmp     .layer_lp

.layers_done:
    cmp     qword [rsp + 8], 0
    je      .done

    ; 4. Final RMSNorm + tied LM-head projection -> buf_logits
    mov     rdi, [rbx + CTX_BUF_X]
    mov     rsi, [rbx + CTX_BUF_X]
    mov     rdx, [rbx + CTX_FINAL_NORM_PTR]
    mov     rcx, [rbx + CTX_DIM]
    vmovss  xmm0, [rbx + CTX_RMS_EPS]
    call    rmsnorm_avx2

    mov     rdi, [rbx + CTX_LM_HEAD_PTR]
    test    rdi, rdi
    jnz     .lm_head_ok
    mov     rdi, [rbx + CTX_EMB_PTR]    ; tied embeddings!
.lm_head_ok:
    mov     rsi, [rbx + CTX_BUF_X]
    mov     rdx, [rbx + CTX_BUF_LOGITS]
    mov     rcx, [rbx + CTX_VOCAB_SIZE]
    mov     r8,  [rbx + CTX_DIM]
    call    tp_matmul_q8_0

.done:
    add     rsp, 136
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

%if FAST_Q8
; ----------------------------------------------------------------------------
; void gqa_attn_range(uint64 layer_kv_base, uint64 pos, uint64 scale_gqa_packed,
;                     uint64 h0, uint64 h1)
; rdi = layer_kv_base, rsi = pos, rdx = (gqa_ratio << 32) | att_scale_bits,
; rcx = h0, r8 = h1
; Thread-safe parallel GQA attention over contiguous cache[l, kv_h, pos, hd].
; ----------------------------------------------------------------------------
gqa_attn_range:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 56                     ; 6 pushes(48) + 56 + ret(8) = 112 (16B aligned)
    ; [rsp + 0]  = layer_kv_base (FP32: byte off; INT8: int8 data byte off)
    ; [rsp + 8]  = pos
    ; [rsp + 16] = att_scale (f32)
    ; [rsp + 20] = gqa_ratio (u32)
    ; [rsp + 24] = h1
    ; [rsp + 32] = kv_head_stride (max_seq * head_dim * 4, or * 1 for INT8)
    ; [rsp + 40] = INT8 only: K scale ptr for current kv_h (t = 0)
    ; [rsp + 48] = INT8 only: V scale ptr for current kv_h (t = 0)

    mov     [rsp + 0], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], edx             ; att_scale bits
    shr     rdx, 32
    mov     [rsp + 20], edx             ; gqa_ratio
    mov     [rsp + 24], r8              ; h1

    lea     rbx, [rel g_ctx]
    mov     rbp, [rbx + CTX_HEAD_DIM]
    shl     rbp, 2                      ; rbp = head_bytes (step per t = 512B contiguous!)
    mov     rax, [rbx + CTX_MAX_SEQ]
    imul    rax, rbp
    mov     [rsp + 32], rax             ; kv_head_stride
    cmp     dword [rbx + CTX_KV8], 0
    je      .stride_done
    mov     rax, [rbx + CTX_MAX_SEQ]
    imul    rax, [rbx + CTX_HEAD_DIM]
    mov     [rsp + 32], rax             ; INT8: stride = max_seq * head_dim bytes
.stride_done:

    mov     r12, rcx                    ; h = h0
.h_lp:
    cmp     r12, [rsp + 24]
    jae     .h_done

    ; kv_h = h / gqa_ratio; r13 = layer_kv_base + kv_h * kv_head_stride
    mov     eax, r12d
    xor     edx, edx
    div     dword [rsp + 20]
    imul    rax, [rsp + 32]
    add     rax, [rsp + 0]
    mov     r13, rax

    ; INT8: scale element offset for (kv_h, t=0) is r13 / head_dim, because
    ; r13 = (l * n_kv_heads + kv_h) * max_seq * head_dim in data bytes.
    cmp     dword [rbx + CTX_KV8], 0
    je      .scale_done
    mov     rax, r13
    xor     edx, edx
    div     qword [rbx + CTX_HEAD_DIM]
    shl     rax, 2
    mov     rcx, [rbx + CTX_BUF_K_SCALE]
    add     rcx, rax
    mov     [rsp + 40], rcx
    mov     rcx, [rbx + CTX_BUF_V_SCALE]
    add     rcx, rax
    mov     [rsp + 48], rcx
.scale_done:

    ; q_head = buf_q + h * head_bytes
    mov     rax, r12
    imul    rax, rbp
    mov     r14, [rbx + CTX_BUF_Q]
    add     r14, rax

    ; Private score buffer scr_h = buf_att_scr + h * max_seq * 4
    mov     r11, r12
    imul    r11, [rbx + CTX_MAX_SEQ]
    shl     r11, 2
    add     r11, [rbx + CTX_BUF_ATT_SCR]

    ; Scores[0..pos]: dot(q_head, k_cache[l, kv_h, t]) * att_scale
    mov     r15, [rbx + CTX_BUF_K_CACHE]
    add     r15, r13
    xor     ecx, ecx
    cmp     dword [rbx + CTX_KV8], 0
    jne     .sc_lp8
.sc_lp:
    cmp     rcx, [rsp + 8]
    ja      .sc_done
    push    rcx
    push    r11
    mov     rdi, r14
    mov     rsi, r15
    mov     rdx, [rbx + CTX_HEAD_DIM]
    call    dot_f32_avx2
    pop     r11
    pop     rcx
    vmulss  xmm0, xmm0, [rsp + 16]
    vmovss  [r11 + rcx*4], xmm0
    add     r15, rbp                    ; contiguous +512B!
    inc     rcx
    jmp     .sc_lp

.sc_done:
    push    r11
    sub     rsp, 8                      ; 16B align
    mov     rdi, r11
    mov     rsi, [rsp + 24]             ; pos (rsp+8 + 16 = rsp+24)
    inc     rsi
    call    softmax_avx2
    add     rsp, 8
    pop     r11

    ; Zero att_head = buf_att_out + h * head_bytes
    mov     rax, r12
    imul    rax, rbp
    mov     r14, [rbx + CTX_BUF_ATT_OUT]
    add     r14, rax
    vxorps  ymm0, ymm0, ymm0
    xor     eax, eax
.z_lp:
    cmp     rax, rbp
    jae     .v_acc
    vmovups [r14 + rax], ymm0
    add     rax, 32
    jmp     .z_lp

.v_acc:
    mov     r15, [rbx + CTX_BUF_V_CACHE]
    add     r15, r13
    xor     ecx, ecx
    cmp     dword [rbx + CTX_KV8], 0
    jne     .v_lp8
.v_lp:
    cmp     rcx, [rsp + 8]
    ja      .h_next
    vmovss  xmm0, [r11 + rcx*4]
    push    rcx
    push    r11
    mov     rdi, r14
    mov     rsi, r15
    mov     rdx, [rbx + CTX_HEAD_DIM]
    call    saxpy_f32_avx2
    pop     r11
    pop     rcx
    add     r15, rbp                    ; contiguous +512B!
    inc     rcx
    jmp     .v_lp

.h_next:
    inc     r12
    jmp     .h_lp

.sc_lp8:
    cmp     rcx, [rsp + 8]
    ja      .sc_done
    push    rcx
    push    r11
    mov     rdi, r14
    mov     rsi, r15
    mov     rdx, [rbx + CTX_HEAD_DIM]
    call    kv8_dot                     ; xmm0 = sum(q[i] * k_i8[i])
    pop     r11
    pop     rcx
    mov     rax, [rsp + 40]             ; K scale ptr for this kv_h
    vmulss  xmm0, xmm0, [rax + rcx*4]   ; * k_scale[t]
    vmulss  xmm0, xmm0, [rsp + 16]      ; * att_scale
    vmovss  [r11 + rcx*4], xmm0
    add     r15, [rbx + CTX_HEAD_DIM]   ; int8 row step = head_dim bytes
    inc     rcx
    jmp     .sc_lp8

.v_lp8:
    cmp     rcx, [rsp + 8]
    ja      .h_next
    vmovss  xmm0, [r11 + rcx*4]         ; prob[t]
    mov     rax, [rsp + 48]             ; V scale ptr for this kv_h
    vmulss  xmm0, xmm0, [rax + rcx*4]   ; * v_scale[t]
    push    rcx
    push    r11
    mov     rdi, r14                    ; att_head
    mov     rsi, r15
    mov     rdx, [rbx + CTX_HEAD_DIM]
    call    kv8_saxpy                   ; att_head += xmm0 * v_i8[]
    pop     r11
    pop     rcx
    add     r15, [rbx + CTX_HEAD_DIM]
    inc     rcx
    jmp     .v_lp8

.h_done:
    add     rsp, 56
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret
%endif

; ============================================================================
; Phase B2: INT8 KV-cache kernels (per-row symmetric quantization).
; A cache row is head_dim int8 values plus one fp32 scale (stored in the
; separate scale arrays). Dequantized value = int8 * scale.
; ============================================================================

; ----------------------------------------------------------------------------
; void kv8_store_row(int8 *dst /*rdi*/, const float *src /*rsi*/,
;                    uint64 n /*rdx*/, float *scale_out /*r8*/)
; scale = amax(src)/127 (0 if amax == 0); dst[i] = round(src[i]/scale),
; saturated to [-127, 127] by the saturating packs / scalar clamp.
; Clobbers: rax, rcx, ymm0, ymm1, ymm4, ymm5. Preserves rdi/rsi/rdx/r8.
; ----------------------------------------------------------------------------
kv8_store_row:
    ; Pass 1: amax |src|
    vxorps  ymm4, ymm4, ymm4
    xor     eax, eax
.amax_lp:
    mov     rcx, rdx
    sub     rcx, rax
    cmp     rcx, 8
    jb      .amax_reduce
    vmovups ymm0, [rsi + rax*4]
    vandps  ymm0, ymm0, [rel f32_abs_mask8]  ; |x| = clear the sign bit
    vmaxps  ymm4, ymm4, ymm0
    add     rax, 8
    jmp     .amax_lp
.amax_reduce:
    vextractf128 xmm1, ymm4, 1
    vmaxps  xmm4, xmm4, xmm1
    vshufps xmm1, xmm4, xmm4, 0x4E
    vmaxps  xmm4, xmm4, xmm1
    vshufps xmm1, xmm4, xmm4, 0xB1
    vmaxps  xmm4, xmm4, xmm1            ; xmm4[0] = vector amax
.at_lp:
    cmp     rax, rdx
    jae     .amax_done
    vmovss  xmm0, [rsi + rax*4]
    vandps  xmm0, xmm0, [rel f32_abs_mask]
    vmaxss  xmm4, xmm4, xmm0
    inc     rax
    jmp     .at_lp
.amax_done:
    vxorps  xmm5, xmm5, xmm5            ; inv = 0
    vxorps  xmm6, xmm6, xmm6            ; scale = 0
    vxorps  xmm0, xmm0, xmm0
    vcomiss xmm4, xmm0
    je      .store_scale                ; amax == 0: scale 0, inv 0 -> zeros
    vmovss  xmm6, [rel kv8_127f]
    vdivss  xmm5, xmm6, xmm4            ; inv = 127 / amax
    vdivss  xmm6, xmm4, xmm6            ; scale = amax / 127
.store_scale:
    vmovss  [r8], xmm6
    vbroadcastss ymm5, xmm5
    ; Pass 2: quantize (8-wide via self-packing, scalar tail)
    xor     eax, eax
.q8_lp:
    mov     rcx, rdx
    sub     rcx, rax
    cmp     rcx, 8
    jb      .q_tail
    vmovups ymm0, [rsi + rax*4]
    vmulps  ymm0, ymm0, ymm5
    vcvtps2dq ymm0, ymm0                ; 8 x int32 (round-to-nearest-even)
    vextractf128 xmm1, ymm0, 1
    vpackssdw xmm0, xmm0, xmm0          ; int16 [v0..v3, v0..v3]
    vpacksswb xmm0, xmm0, xmm0          ; int8  [v0..v3, ...]
    vmovd   [rdi + rax], xmm0           ; store v0..v3
    vpackssdw xmm1, xmm1, xmm1
    vpacksswb xmm1, xmm1, xmm1
    vmovd   [rdi + rax + 4], xmm1       ; store v4..v7
    add     rax, 8
    jmp     .q8_lp
.q_tail:
.qt_lp:
    cmp     rax, rdx
    jae     .q_done
    vmovss  xmm0, [rsi + rax*4]
    vmulss  xmm0, xmm0, xmm5
    vcvtss2si ecx, xmm0
    cmp     ecx, 127
    jle     .qc1
    mov     ecx, 127
.qc1:
    cmp     ecx, -127
    jge     .qc2
    mov     ecx, -127
.qc2:
    mov     [rdi + rax], cl
    inc     rax
    jmp     .qt_lp
.q_done:
    ret

; ----------------------------------------------------------------------------
; float kv8_dot(const float *q /*rdi*/, const int8 *k /*rsi*/, uint64 n /*rdx*/)
; Returns sum(q[i] * (float)k[i]) in xmm0 (caller multiplies by row scale).
; Clobbers: rax, rcx, ymm0-ymm2. Preserves rdi/rsi/rdx.
; ----------------------------------------------------------------------------
kv8_dot:
    vxorps  ymm2, ymm2, ymm2            ; accumulator
    xor     eax, eax
.d8_lp:
    mov     rcx, rdx
    sub     rcx, rax
    cmp     rcx, 8
    jb      .d_reduce
    vpmovsxbd ymm0, qword [rsi + rax]   ; 8 int8 -> 8 int32
    vcvtdq2ps ymm0, ymm0
    vmovups ymm1, [rdi + rax*4]
    vfmadd231ps ymm2, ymm1, ymm0        ; acc += q * k
    add     rax, 8
    jmp     .d8_lp
.d_reduce:
    vextractf128 xmm1, ymm2, 1
    vaddps  xmm2, xmm2, xmm1
    vshufps xmm1, xmm2, xmm2, 0x4E
    vaddps  xmm2, xmm2, xmm1
    vshufps xmm1, xmm2, xmm2, 0xB1
    vaddps  xmm2, xmm2, xmm1            ; xmm2[0] = vector dot
.dt_lp:
    cmp     rax, rdx
    jae     .d_done
    movsx   ecx, byte [rsi + rax]
    vcvtsi2ss xmm0, xmm0, ecx
    vmulss  xmm0, xmm0, [rdi + rax*4]
    vaddss  xmm2, xmm2, xmm0
    inc     rax
    jmp     .dt_lp
.d_done:
    vmovaps xmm0, xmm2
    ret

; ----------------------------------------------------------------------------
; void kv8_saxpy(float *out /*rdi*/, const int8 *v /*rsi*/, uint64 n /*rdx*/,
;                float coef /*xmm0*/)
; out[i] += coef * (float)v[i]  (coef already includes the row scale).
; Clobbers: rax, rcx, ymm1-ymm3. Preserves rdi/rsi/rdx.
; ----------------------------------------------------------------------------
kv8_saxpy:
    vbroadcastss ymm3, xmm0
    xor     eax, eax
.s8_lp:
    mov     rcx, rdx
    sub     rcx, rax
    cmp     rcx, 8
    jb      .s_tail
    vpmovsxbd ymm1, qword [rsi + rax]
    vcvtdq2ps ymm1, ymm1
    vmulps  ymm1, ymm1, ymm3
    vmovups ymm2, [rdi + rax*4]
    vaddps  ymm2, ymm2, ymm1
    vmovups [rdi + rax*4], ymm2
    add     rax, 8
    jmp     .s8_lp
.s_tail:
.st_lp:
    cmp     rax, rdx
    jae     .s_done
    movsx   ecx, byte [rsi + rax]
    vcvtsi2ss xmm1, xmm1, ecx
    vmulss  xmm1, xmm1, xmm0
    vmovss  xmm2, [rdi + rax*4]
    vaddss  xmm2, xmm2, xmm1
    vmovss  [rdi + rax*4], xmm2
    inc     rax
    jmp     .st_lp
.s_done:
    ret

section .rodata
align 4
t_one: dd 1.0
kv8_127f: dd 127.0
f32_abs_mask: dd 0x7FFFFFFF
align 32
f32_abs_mask8: times 8 dd 0x7FFFFFFF

section .bss
alignb 64
g_ctx: resb CTX_SIZE
; Phase B2: frontend-set KV precision selector, read once by model_init.
; 0 = FP32 KV cache (default), 1 = INT8 KV cache. NOT part of .asmbin.
g_kv8_mode: resd 1
            resd 1
