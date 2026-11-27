/* ============================================================================
 * tokenizer.c — BPE encoder + Qwen3 chat template (ARM64 port).
 * Direct logic port of shared/tokenizer.asm: same Fibonacci-hash merge
 * table probing, same lowest-rank-first merge loop, same template tokens.
 * ==========================================================================*/
#include "engine.h"
#include <string.h>
#include <unistd.h>

static int write_all(int fd, const void *buf, uint64_t len)
{
    const uint8_t *p = buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0) return -1;
        p += n;
        len -= (uint64_t)n;
    }
    return 0;
}

uint64_t tok_encode_bpe(const uint8_t *text, uint64_t len,
                        uint32_t *out_toks, uint64_t max_toks)
{
    if (len > max_toks) len = max_toks;
    if (len == 0) return 0;

    const uint32_t *b2t = g_ctx.b2t_ptr;
    const uint8_t *ht = g_ctx.ht_ptr;
    uint64_t ht_mask = g_ctx.ht_mask;

    for (uint64_t i = 0; i < len; i++)
        out_toks[i] = b2t[text[i]];

    uint64_t n = len;
    while (n >= 2) {
        uint32_t best_rank = HT_EMPTY_RANK;
        int64_t best_idx = -1;
        uint32_t best_merged = 0;
        for (uint64_t i = 0; i + 1 < n; i++) {
            uint64_t key = ((uint64_t)out_toks[i] << 32) | out_toks[i + 1];
            uint64_t slot = (key * FIB_MULT_64) >> HT_SHIFT;
            for (;;) {
                const uint8_t *e = ht + slot * 16;
                uint32_t rank;
                memcpy(&rank, e + HT_RANK, 4);
                if (rank == HT_EMPTY_RANK) break;   /* pair not in table */
                uint64_t ekey;
                memcpy(&ekey, e + HT_KEY, 8);
                if (ekey == key) {
                    if (rank < best_rank) {
                        uint32_t merged;
                        memcpy(&merged, e + HT_MERGED, 4);
                        best_rank = rank;
                        best_idx = (int64_t)i;
                        best_merged = merged;
                    }
                    break;
                }
                slot = (slot + 1) & ht_mask;
            }
        }
        if (best_idx < 0) break;
        out_toks[best_idx] = best_merged;
        for (uint64_t i = (uint64_t)best_idx + 1; i + 1 < n; i++)
            out_toks[i] = out_toks[i + 1];
        n--;
    }
    return n;
}

uint64_t tok_build_chat_prompt(const char *prompt, uint32_t *out_toks,
                               uint64_t max_toks, int raw_mode, int think_mode)
{
    uint64_t len = strlen(prompt);
    if (raw_mode)
        return tok_encode_bpe((const uint8_t *)prompt, len, out_toks, max_toks);

    out_toks[0] = TOK_IM_START;
    out_toks[1] = TOK_USER;
    out_toks[2] = TOK_NL;
    uint64_t cnt = 3 + tok_encode_bpe((const uint8_t *)prompt, len,
                                      out_toks + 3, max_toks - 16);
    out_toks[cnt++] = TOK_IM_END;
    out_toks[cnt++] = TOK_NL;
    out_toks[cnt++] = TOK_IM_START;
    out_toks[cnt++] = TOK_ASSISTANT;
    out_toks[cnt++] = TOK_NL;
    if (!think_mode) {
        out_toks[cnt++] = TOK_THINK_START;
        out_toks[cnt++] = TOK_NL2;
        out_toks[cnt++] = TOK_THINK_END;
        out_toks[cnt++] = TOK_NL2;
    }
    return cnt;
}

void tok_write_stdout(uint32_t token_id)
{
    if (token_id >= g_ctx.vocab_size) return;
    uint32_t start = g_ctx.tok_offs_ptr[token_id];
    uint32_t end = g_ctx.tok_offs_ptr[token_id + 1];
    if (end == start) return;
    write_all(1, g_ctx.tok_bytes_ptr + start, end - start);
}
