/* ============================================================================
 * engine.h — ARM64 (AArch64) port of the llm.asm Qwen3 inference engine.
 *
 * Porting split (see ../README.md):
 *   - Compute kernels (matmul/math) are hand-written AArch64 assembly in
 *     kernels.S (NEON + SDOT), mirroring the x86-64 AVX2 kernels in
 *     ../../shared/{matmul,math}.asm function-for-function, including the
 *     floating-point accumulation order, so greedy generation matches the
 *     x86 build token-for-token (Q8 integer dots are exact via SDOT).
 *   - Orchestration (model loader, transformer loop, tokenizer, thread
 *     pool, CLI) is C, calling the asm kernels through the exact same
 *     logical interfaces (same argument order/semantics as the x86 SysV
 *     functions, mapped to AAPCS64).
 *   - FP64 helpers (log/exp/sincos for RoPE) are C ports in fp64.c using
 *     the identical polynomials and operation order as shared/math.asm.
 *
 * KV cache: FP32 only in this port (the x86 Phase-B2 INT8 KV mode is not
 * ported; model_init rejects g_kv8_mode != 0).
 * ==========================================================================*/
#ifndef ENGINE_ARM64_H
#define ENGINE_ARM64_H

#include <stdint.h>
#include <stddef.h>

/* ---- .asmbin header layout (128 bytes, architecture independent) ---- */
#define ASMBIN_MAGIC        0x4C4D5341u /* "ASML" */
#define ASMBIN_VERSION_V1   1
#define ASMBIN_VERSION_V2   2
#define ASMBIN_VERSION_V3   3
#define HDR_FLAG_TIED_EMB   1u
#define HDR_FLAG_QK_NORM    2u
#define HDR_FLAG_FP16_SCALES 4u

#define QUANT_Q8_0          0
#define QUANT_Q4_0          1

/* header field offsets */
#define HDR_MAGIC           0
#define HDR_VERSION         4
#define HDR_DIM             8
#define HDR_HIDDEN_DIM      12
#define HDR_N_LAYERS        16
#define HDR_N_HEADS         20
#define HDR_N_KV_HEADS      24
#define HDR_HEAD_DIM        28
#define HDR_VOCAB_SIZE      32
#define HDR_MAX_SEQ_LEN     36
#define HDR_RMS_EPS         40   /* float32 */
#define HDR_ROPE_THETA      44   /* float32 */
#define HDR_EOS_1           48
#define HDR_EOS_2           52
#define HDR_HT_MASK         56
#define HDR_FLAGS           60
#define HDR_OFF_TOKENIZER   64
#define HDR_OFF_EMBED       72
#define HDR_OFF_LAYERS      80
#define HDR_LAYER_STRIDE    88
#define HDR_OFF_FINAL_NORM  96
#define HDR_FILE_SIZE       104
#define HDR_OFF_LM_HEAD     112  /* v3 only, uint64 */
#define HDR_QUANT           120  /* v3 only, uint32 */

/* tokenizer section header offsets (relative to tokenizer base) */
#define TOKH_OFF_B2T        0
#define TOKH_OFF_OFFSETS    8
#define TOKH_OFF_BYTES      16
#define TOKH_OFF_HT         24

/* merge hash table entry: { uint64 key, uint32 merged_id, uint32 rank } */
#define HT_KEY              0
#define HT_MERGED           8
#define HT_RANK             12
#define HT_EMPTY_RANK       0xFFFFFFFFu
#define HT_SHIFT            45
#define FIB_MULT_64         0x9E3779B97F4A7C15ull

/* Qwen3 chat template special token IDs */
#define TOK_ENDOFTEXT       151643
#define TOK_IM_START        151644
#define TOK_IM_END          151645
#define TOK_THINK_START     151667
#define TOK_THINK_END       151668
#define TOK_USER            872
#define TOK_ASSISTANT       77091
#define TOK_NL              198
#define TOK_NL2             271

#define MAX_THREADS         64
#define MAX_PROMPT_TOKENS   8192
#define MAX_GEN_TOKENS      8192
#define Q8_MAX_K            16384

/* ---- Runtime context (C-side layout; NOT shared with the x86 build) ---- */
typedef struct {
    const uint8_t *mmap_base;
    uint64_t mmap_size;
    uint8_t *arena_base;
    uint64_t arena_size;

    const uint32_t *b2t_ptr;      /* byte -> base token id [256] */
    const uint32_t *tok_offs_ptr; /* token byte offsets [vocab+1] */
    const uint8_t  *tok_bytes_ptr;
    const uint8_t  *ht_ptr;       /* merge hash table entries (16B each) */
    const uint8_t  *emb_ptr;
    const uint8_t  *layers_ptr;
    const float    *final_norm_ptr;
    const uint8_t  *lm_head_ptr;  /* NULL = tied (use emb_ptr) */

    uint64_t dim, hidden_dim, n_layers, n_heads, n_kv_heads, head_dim;
    uint64_t q_dim, kv_dim, vocab_size, max_seq, layer_stride, ht_mask;
    uint64_t eos_1, eos_2;
    float    rms_eps, rope_theta;

    float *buf_x, *buf_xb, *buf_q, *buf_k, *buf_v, *buf_att_out, *buf_att_scr;
    float *buf_gate, *buf_up, *buf_logits, *buf_probs;
    int8_t *buf_xq;
    float *buf_xs;
    double *buf_inv_freq;
    float *buf_cos, *buf_sin;
    float *buf_k_cache, *buf_v_cache;
    uint32_t *buf_prompt, *buf_gen;

    uint32_t fp16_scales;  /* 0 = v1 fp32 scales, 1 = v2 fp16 scales */
    uint32_t scale_shift;  /* 3 = fp32 (K>>3), 4 = fp16 (K>>4) */
    uint32_t quant;        /* QUANT_* */
    uint32_t kv8;          /* always 0 in this port */
} ctx_t;

extern ctx_t g_ctx;
extern uint32_t g_kv8_mode; /* frontend selector; must stay 0 in this port */

/* ---- kernels.S: compute kernels (AArch64 asm, NEON + SDOT) ---- */
void matmul_set_fp16(uint64_t is_fp16);
void matmul_set_quant(uint64_t quant);
uint64_t matmul_get_quant(void);
void quantize_x_q8_0(const float *x, uint64_t K);
void dequant_row_q8_0(const void *row_ptr, float *out, uint64_t K);
void dequant_row_q4_0(const void *row_ptr, float *out, uint64_t K);
void matmul_q8_0_range(const void *W, const float *x, float *out,
                       uint64_t K, uint64_t r0, uint64_t r1);
void matmul_q4_0_range(const void *W, const float *x, float *out,
                       uint64_t K, uint64_t r0, uint64_t r1);
float dot_f32(const float *a, const float *b, uint64_t n);
void saxpy_f32(float *dst, const float *src, uint64_t n, float alpha);
void rmsnorm(float *out, const float *x, const float *w, uint64_t n, float eps);
void softmax(float *x, uint64_t n);
void silu_mul(float *gate_inout, const float *up, uint64_t n);
void vec_add(float *dst_inout, const float *src, uint64_t n);
void rope_apply(float *vec, const float *cos_b, const float *sin_b,
                uint64_t n_heads, uint64_t head_dim);

/* ---- fp64.c: exact ports of the x86 FP64 helpers + sampling ---- */
double log_f64(double x);
double exp_f64(double x);
void fast_sincos_f64(double angle, double *sin_out, double *cos_out);
void init_rope_freqs(double *out, uint64_t head_dim, float rope_theta);
void compute_rope_cs(float *cos_out, float *sin_out, const double *inv_freq,
                     uint64_t half_dim, uint64_t pos);
uint64_t argmax_f32(const float *x, uint64_t n);
uint64_t sample_top_p(float *logits, float *probs, uint64_t vocab,
                      float temp, float topp, uint64_t *rng_state);

/* ---- transformer.c ---- */
int64_t model_init(const char *path, uint64_t max_seq_override);
void model_free(void);
void transformer_forward(uint32_t token_id, uint64_t pos, int compute_logits);
void gqa_attn_range(uint64_t layer_kv_base, uint64_t pos,
                    uint64_t scale_gqa_packed, uint64_t h0, uint64_t h1);

/* ---- threads.c: thread pool (same partitioning as x86 threads.asm) ---- */
void tp_init(uint64_t n_threads);
void tp_shutdown(void);
void tp_matmul_q8_0(const void *W, const float *x, float *out,
                    uint64_t M, uint64_t K);
void tp_gqa_attn(uint64_t layer_kv_base, uint64_t pos,
                 uint64_t scale_gqa_packed, uint64_t n_heads);

/* ---- tokenizer.c ---- */
uint64_t tok_encode_bpe(const uint8_t *text, uint64_t len,
                        uint32_t *out_toks, uint64_t max_toks);
uint64_t tok_build_chat_prompt(const char *prompt, uint32_t *out_toks,
                               uint64_t max_toks, int raw_mode, int think_mode);
void tok_write_stdout(uint32_t token_id);

/* ---- util (main.c helpers shared with nothing else; kept local) ---- */

#endif /* ENGINE_ARM64_H */
