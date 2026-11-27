/* ============================================================================
 * transformer.c — model loader + Qwen3 forward pass (ARM64 port).
 *
 * Logic port of shared/transformer.asm (Linux path): same .asmbin v1/v2/v3
 * header handling, same arena layout order, same layer pointer walk, same
 * forward sequence. All heavy math goes through the kernels.S NEON/SDOT
 * kernels and the thread pool in threads.c.
 *
 * Difference from the x86 build: FP32 KV cache only. The Phase-B2 INT8 KV
 * mode (-kv8) is NOT ported; model_init fails with -5 if requested.
 * ==========================================================================*/
#include "engine.h"
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/stat.h>

ctx_t g_ctx;
uint32_t g_kv8_mode = 0;

static uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint64_t rd64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }
static float rdf32(const uint8_t *p) { float v; memcpy(&v, p, 4); return v; }

#define ALIGN64(v) (((v) + 63) & ~(uintptr_t)63)

int64_t model_init(const char *path, uint64_t max_seq_override)
{
    ctx_t *c = &g_ctx;
    memset(c, 0, sizeof(*c));
    c->kv8 = g_kv8_mode ? 1 : 0;
    if (c->kv8)
        return -5;                      /* INT8 KV not ported */

    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) < 0) { close(fd); return -1; }
    uint64_t fsize = (uint64_t)st.st_size;
    const uint8_t *base = mmap(NULL, fsize, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (base == MAP_FAILED) return -2;

    if (fsize < 128 || rd32(base + HDR_MAGIC) != ASMBIN_MAGIC) goto bad_hdr;
    uint32_t version = rd32(base + HDR_VERSION);
    if (version != ASMBIN_VERSION_V1 && version != ASMBIN_VERSION_V2 &&
        version != ASMBIN_VERSION_V3) goto bad_hdr;

    /* v3 extension: quant type + optional untied lm_head */
    c->quant = QUANT_Q8_0;
    c->lm_head_ptr = NULL;
    if (version == ASMBIN_VERSION_V3) {
        c->quant = rd32(base + HDR_QUANT);
        uint64_t off = rd64(base + HDR_OFF_LM_HEAD);
        if (off) c->lm_head_ptr = base + off;
    }
    matmul_set_quant(c->quant);

    /* scale dtype: v3 -> flag bit; v2 -> fp16; v1 -> flag bit */
    uint32_t fp16 = (rd32(base + HDR_FLAGS) & HDR_FLAG_FP16_SCALES) ? 1 : 0;
    if (version == ASMBIN_VERSION_V2) fp16 = 1;
    c->fp16_scales = fp16;
    c->scale_shift = 3 + fp16;
    matmul_set_fp16(fp16);

    c->mmap_base = base;
    c->mmap_size = fsize;

    c->dim         = rd32(base + HDR_DIM);
    c->hidden_dim  = rd32(base + HDR_HIDDEN_DIM);
    c->n_layers    = rd32(base + HDR_N_LAYERS);
    c->n_heads     = rd32(base + HDR_N_HEADS);
    c->n_kv_heads  = rd32(base + HDR_N_KV_HEADS);
    c->head_dim    = rd32(base + HDR_HEAD_DIM);
    c->q_dim       = c->n_heads * c->head_dim;
    c->kv_dim      = c->n_kv_heads * c->head_dim;
    c->vocab_size  = rd32(base + HDR_VOCAB_SIZE);
    uint64_t hdr_seq = rd32(base + HDR_MAX_SEQ_LEN);
    c->max_seq     = (max_seq_override && max_seq_override <= hdr_seq)
                     ? max_seq_override : hdr_seq;
    c->layer_stride = rd64(base + HDR_LAYER_STRIDE);
    c->ht_mask     = rd32(base + HDR_HT_MASK);
    c->eos_1       = rd32(base + HDR_EOS_1);
    c->eos_2       = rd32(base + HDR_EOS_2);
    c->rms_eps     = rdf32(base + HDR_RMS_EPS);
    c->rope_theta  = rdf32(base + HDR_ROPE_THETA);

    const uint8_t *tok = base + rd64(base + HDR_OFF_TOKENIZER);
    c->b2t_ptr       = (const uint32_t *)(tok + rd64(tok + TOKH_OFF_B2T));
    c->tok_offs_ptr  = (const uint32_t *)(tok + rd64(tok + TOKH_OFF_OFFSETS));
    c->tok_bytes_ptr = tok + rd64(tok + TOKH_OFF_BYTES);
    c->ht_ptr        = tok + rd64(tok + TOKH_OFF_HT);
    c->emb_ptr       = base + rd64(base + HDR_OFF_EMBED);
    c->layers_ptr    = base + rd64(base + HDR_OFF_LAYERS);
    c->final_norm_ptr = (const float *)(base + rd64(base + HDR_OFF_FINAL_NORM));

    /* ---- arena layout (same allocation order as the x86 loader) ---- */
    uint64_t off = 0;
#define ALLOC(var, size) do { \
        off = (off + 63) & ~63ull; \
        (var) = (void *)off; \
        off += (uint64_t)(size); \
    } while (0)
    ALLOC(c->buf_x,        c->dim * 4);
    ALLOC(c->buf_xb,       c->dim * 4);
    ALLOC(c->buf_q,        c->q_dim * 4);
    ALLOC(c->buf_k,        c->kv_dim * 4);
    ALLOC(c->buf_v,        c->kv_dim * 4);
    ALLOC(c->buf_att_out,  c->q_dim * 4);
    ALLOC(c->buf_att_scr,  c->n_heads * c->max_seq * 4);
    ALLOC(c->buf_gate,     c->hidden_dim * 4);
    ALLOC(c->buf_up,       c->hidden_dim * 4);
    ALLOC(c->buf_logits,   c->vocab_size * 4);
    ALLOC(c->buf_probs,    c->vocab_size * 4);
    uint64_t kmax = c->hidden_dim > c->q_dim ? c->hidden_dim : c->q_dim;
    ALLOC(c->buf_xq,       kmax);
    ALLOC(c->buf_xs,       (kmax / 32) * 4);
    ALLOC(c->buf_inv_freq, c->head_dim * 4);
    ALLOC(c->buf_cos,      c->head_dim * 2);
    ALLOC(c->buf_sin,      c->head_dim * 2);
    ALLOC(c->buf_prompt,   MAX_PROMPT_TOKENS * 4);
    ALLOC(c->buf_gen,      MAX_GEN_TOKENS * 4);
    ALLOC(c->buf_k_cache,  c->n_layers * c->max_seq * c->kv_dim * 4);
    ALLOC(c->buf_v_cache,  c->n_layers * c->max_seq * c->kv_dim * 4);
#undef ALLOC
    off = (off + 63) & ~63ull;
    c->arena_size = off;

    uint8_t *arena = mmap(NULL, off, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (arena == MAP_FAILED) {
        munmap((void *)base, fsize);
        return -4;
    }
    c->arena_base = arena;
#define RELOC(var) (var) = (void *)((uint8_t *)(var) + (uintptr_t)arena)
    RELOC(c->buf_x);       RELOC(c->buf_xb);      RELOC(c->buf_q);
    RELOC(c->buf_k);       RELOC(c->buf_v);       RELOC(c->buf_att_out);
    RELOC(c->buf_att_scr); RELOC(c->buf_gate);    RELOC(c->buf_up);
    RELOC(c->buf_logits);  RELOC(c->buf_probs);   RELOC(c->buf_xq);
    RELOC(c->buf_xs);      RELOC(c->buf_inv_freq); RELOC(c->buf_cos);
    RELOC(c->buf_sin);     RELOC(c->buf_prompt);  RELOC(c->buf_gen);
    RELOC(c->buf_k_cache); RELOC(c->buf_v_cache);
#undef RELOC

    init_rope_freqs(c->buf_inv_freq, c->head_dim, c->rope_theta);
    return 0;

bad_hdr:
    munmap((void *)base, fsize);
    return -3;
}

void model_free(void)
{
    ctx_t *c = &g_ctx;
    if (c->arena_base) munmap(c->arena_base, c->arena_size);
    if (c->mmap_base) munmap((void *)c->mmap_base, c->mmap_size);
    c->arena_base = NULL;
    c->mmap_base = NULL;
}

/* FP32 GQA attention over heads [h0, h1). layer_kv_base is the byte offset
 * of layer l in the caches (head-major layout cache[l, kv_h, pos, hd]).
 * scale_gqa_packed = (gqa_ratio << 32) | att_scale_f32_bits. */
void gqa_attn_range(uint64_t layer_kv_base, uint64_t pos,
                    uint64_t scale_gqa_packed, uint64_t h0, uint64_t h1)
{
    ctx_t *c = &g_ctx;
    float att_scale;
    uint32_t sc_bits = (uint32_t)scale_gqa_packed;
    memcpy(&att_scale, &sc_bits, 4);
    uint64_t gqa_ratio = scale_gqa_packed >> 32;
    uint64_t head_dim = c->head_dim;
    uint64_t kv_head_floats = c->max_seq * head_dim;   /* per-kv-head stride */

    for (uint64_t h = h0; h < h1; h++) {
        uint64_t kv_h = h / gqa_ratio;
        const float *k_base = c->buf_k_cache + layer_kv_base / 4
                            + kv_h * kv_head_floats;
        const float *v_base = c->buf_v_cache + layer_kv_base / 4
                            + kv_h * kv_head_floats;
        const float *q_head = c->buf_q + h * head_dim;
        float *scr = c->buf_att_scr + h * c->max_seq;
        for (uint64_t t = 0; t <= pos; t++)
            scr[t] = dot_f32(q_head, k_base + t * head_dim, head_dim) * att_scale;
        softmax(scr, pos + 1);
        float *att = c->buf_att_out + h * head_dim;
        memset(att, 0, head_dim * 4);
        for (uint64_t t = 0; t <= pos; t++)
            saxpy_f32(att, v_base + t * head_dim, head_dim, scr[t]);
    }
}

void transformer_forward(uint32_t token_id, uint64_t pos, int compute_logits)
{
    ctx_t *c = &g_ctx;

    /* att_scale = 1/sqrt(head_dim) in fp32, as in the x86 code */
    float att_scale = 1.0f / sqrtf((float)c->head_dim);
    uint64_t gqa_ratio = c->n_heads / c->n_kv_heads;
    uint32_t sc_bits;
    memcpy(&sc_bits, &att_scale, 4);
    uint64_t packed = (gqa_ratio << 32) | sc_bits;

    /* 1. embedding lookup (dequantize one row) */
    if (c->quant == QUANT_Q4_0) {
        uint64_t stride = (c->dim / 32) * 18;
        dequant_row_q4_0(c->emb_ptr + (uint64_t)token_id * stride,
                         c->buf_x, c->dim);
    } else {
        uint64_t stride = c->dim + (c->dim >> c->scale_shift);
        dequant_row_q8_0(c->emb_ptr + (uint64_t)token_id * stride,
                         c->buf_x, c->dim);
    }

    /* 2. RoPE tables for this position (shared by all layers) */
    compute_rope_cs(c->buf_cos, c->buf_sin, c->buf_inv_freq,
                    c->head_dim / 2, pos);

    uint64_t dim_stride = (c->quant == QUANT_Q4_0)
        ? (c->dim / 32) * 18
        : c->dim + (c->dim >> c->scale_shift);
    uint64_t qdim_stride = (c->quant == QUANT_Q4_0)
        ? (c->q_dim / 32) * 18
        : c->q_dim + (c->q_dim >> c->scale_shift);

    /* 3. layer loop */
    for (uint64_t l = 0; l < c->n_layers; l++) {
        const uint8_t *lp = c->layers_ptr + l * c->layer_stride;
        const float *in_norm   = (const float *)lp;
        const float *q_norm    = (const float *)(lp + c->dim * 4);
        const float *k_norm    = (const float *)(lp + c->dim * 4 + c->head_dim * 4);
        const float *post_norm = (const float *)(lp + c->dim * 4 + 2 * c->head_dim * 4);
        uintptr_t cur = (uintptr_t)(lp + c->dim * 4 + 2 * c->head_dim * 4 + c->dim * 4);
        cur = ALIGN64(cur);
        const uint8_t *q_proj = (const uint8_t *)cur; cur += c->q_dim * dim_stride;
        cur = ALIGN64(cur);
        const uint8_t *k_proj = (const uint8_t *)cur; cur += c->kv_dim * dim_stride;
        cur = ALIGN64(cur);
        const uint8_t *v_proj = (const uint8_t *)cur; cur += c->kv_dim * dim_stride;
        cur = ALIGN64(cur);
        const uint8_t *o_proj = (const uint8_t *)cur; cur += c->dim * qdim_stride;
        cur = ALIGN64(cur);
        const uint8_t *gate_proj = (const uint8_t *)cur; cur += c->hidden_dim * dim_stride;
        cur = ALIGN64(cur);
        const uint8_t *up_proj = (const uint8_t *)cur;   cur += c->hidden_dim * dim_stride;
        cur = ALIGN64(cur);
        const uint8_t *down_proj = (const uint8_t *)cur;
        (void)k_proj; (void)v_proj;   /* contiguous after q_proj: fused below */
        (void)up_proj;                /* contiguous after gate_proj: fused */

        /* 3a. input RMSNorm */
        rmsnorm(c->buf_xb, c->buf_x, in_norm, c->dim, c->rms_eps);

        /* 3b. fused Q+K+V projection (contiguous weights and outputs) */
        tp_matmul_q8_0(q_proj, c->buf_xb, c->buf_q,
                       c->q_dim + 2 * c->kv_dim, c->dim);

        /* 3c. per-head QK-Norm (in place) */
        for (uint64_t h = 0; h < c->n_heads; h++)
            rmsnorm(c->buf_q + h * c->head_dim, c->buf_q + h * c->head_dim,
                    q_norm, c->head_dim, c->rms_eps);
        for (uint64_t h = 0; h < c->n_kv_heads; h++)
            rmsnorm(c->buf_k + h * c->head_dim, c->buf_k + h * c->head_dim,
                    k_norm, c->head_dim, c->rms_eps);

        /* 3d. RoPE */
        rope_apply(c->buf_q, c->buf_cos, c->buf_sin, c->n_heads, c->head_dim);
        rope_apply(c->buf_k, c->buf_cos, c->buf_sin, c->n_kv_heads, c->head_dim);

        /* 3e. store K/V: cache[l, kv_h, pos, head_dim] (head-major) */
        uint64_t layer_kv_base = l * c->max_seq * c->kv_dim * 4;
        for (uint64_t kv_h = 0; kv_h < c->n_kv_heads; kv_h++) {
            float *dk = c->buf_k_cache + layer_kv_base / 4
                      + kv_h * c->max_seq * c->head_dim + pos * c->head_dim;
            float *dv = c->buf_v_cache + layer_kv_base / 4
                      + kv_h * c->max_seq * c->head_dim + pos * c->head_dim;
            memcpy(dk, c->buf_k + kv_h * c->head_dim, c->head_dim * 4);
            memcpy(dv, c->buf_v + kv_h * c->head_dim, c->head_dim * 4);
        }

        /* 3f. GQA attention (thread pool over heads) */
        tp_gqa_attn(layer_kv_base, pos, packed, c->n_heads);

        /* 3g. output projection + residual */
        tp_matmul_q8_0(o_proj, c->buf_att_out, c->buf_xb, c->dim, c->q_dim);
        vec_add(c->buf_x, c->buf_xb, c->dim);

        /* 3h. post RMSNorm + SwiGLU MLP + residual */
        rmsnorm(c->buf_xb, c->buf_x, post_norm, c->dim, c->rms_eps);
        tp_matmul_q8_0(gate_proj, c->buf_xb, c->buf_gate,
                       2 * c->hidden_dim, c->dim);
        silu_mul(c->buf_gate, c->buf_up, c->hidden_dim);
        tp_matmul_q8_0(down_proj, c->buf_gate, c->buf_xb,
                       c->dim, c->hidden_dim);
        vec_add(c->buf_x, c->buf_xb, c->dim);
    }

    if (!compute_logits)
        return;

    /* 4. final RMSNorm + LM head (untied section or tied embeddings) */
    rmsnorm(c->buf_x, c->buf_x, c->final_norm_ptr, c->dim, c->rms_eps);
    const uint8_t *lm = c->lm_head_ptr ? c->lm_head_ptr : c->emb_ptr;
    tp_matmul_q8_0(lm, c->buf_x, c->buf_logits, c->vocab_size, c->dim);
}
