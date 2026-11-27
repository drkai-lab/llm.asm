/* ============================================================================
 * main.c — CLI + generation loop for the ARM64 port.
 * Behavior port of 01-qwen3-inference/main.asm: same flags, same stdout /
 * stderr split, same stats format (including the add-0.5-truncate 2dp
 * float formatting), same exit codes, same --chat mode.
 * Difference: -kv8 is rejected (INT8 KV cache is not ported; FP32 only).
 * ==========================================================================*/
#include "engine.h"
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <fcntl.h>
#include <time.h>

/* ---------------- tiny output helpers (mirror syscalls.asm) ---------------- */
static void wstr(int fd, const char *s)
{
    size_t len = strlen(s);
    while (len) {
        ssize_t n = write(fd, s, len);
        if (n <= 0) return;
        s += n; len -= (size_t)n;
    }
}

static void wu64(int fd, uint64_t v)
{
    char buf[24];
    int i = 24;
    if (v == 0) buf[--i] = '0';
    while (v) { buf[--i] = (char)('0' + v % 10); v /= 10; }
    const char *p = buf + i;
    size_t len = (size_t)(24 - i);
    while (len) {
        ssize_t n = write(fd, p, len);
        if (n <= 0) return;
        p += n; len -= (size_t)n;
    }
}

/* write_f64_2dp: (uint64)(v*100 + 0.5) split as int.frac, negatives -> 0 */
static void wf64(int fd, double v)
{
    uint64_t s = 0;
    if (v > 0) s = (uint64_t)(v * 100.0 + 0.5);
    wu64(fd, s / 100);
    char buf[3] = { '.', (char)('0' + (s / 10) % 10), (char)('0' + s % 10) };
    const char *p = buf;
    size_t len = 3;
    while (len) {
        ssize_t n = write(fd, p, len);
        if (n <= 0) return;
        p += n; len -= (size_t)n;
    }
}

static uint64_t clock_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static uint64_t parse_u64(const char *s)
{
    uint64_t v = 0;
    while (*s >= '0' && *s <= '9') { v = v * 10 + (uint64_t)(*s - '0'); s++; }
    return v;
}

/* parse_f32: mirrors the asm parser (double accumulation, simple grammar) */
static float parse_f32(const char *s)
{
    double acc = 0.0;
    int neg = 0;
    if (*s == '-') { neg = 1; s++; }
    while (*s >= '0' && *s <= '9') { acc = acc * 10.0 + (*s - '0'); s++; }
    if (*s == '.') {
        s++;
        double w = 0.1;
        while (*s >= '0' && *s <= '9') { acc += (*s - '0') * w; w *= 0.1; s++; }
    }
    if (neg) acc = -acc;
    return (float)acc;
}

/* ---------------- options (defaults identical to main.asm) ---------------- */
static const char *opt_model = NULL;
static const char *opt_prompt = "Hello!";
static uint64_t opt_max_tok = 128;
static uint64_t opt_threads = 32;
static uint64_t opt_ctx_len = 2048;
static int opt_think = 0, opt_raw = 0, opt_chat = 0, opt_has_prompt = 0;
static int opt_print_toks = 0;
static const char *opt_tokens_csv = NULL;
static const char *opt_dump_logits = NULL;
static float opt_temp = 0.0f;
static float opt_topp = 0.95f;
static uint64_t opt_rng = 42;
static uint64_t g_chat_pos = 0;

static uint64_t pick_next_token(void)
{
    if (opt_temp > 0.0f)
        return sample_top_p(g_ctx.buf_logits, g_ctx.buf_probs,
                            g_ctx.vocab_size, opt_temp, opt_topp, &opt_rng);
    return argmax_f32(g_ctx.buf_logits, g_ctx.vocab_size);
}

static void write_tok_csv_stderr(const uint32_t *toks, uint64_t count)
{
    for (uint64_t i = 0; i < count; i++) {
        if (i) wstr(2, ",");
        wu64(2, toks[i]);
    }
    wstr(2, "\n");
}

/* ---------------- generation (mirrors run_tokens) ---------------- */
static void run_tokens(uint64_t n_prompt)
{
    uint64_t pos = g_chat_pos;

    if (opt_chat && pos != 0) {
        if (pos + n_prompt + 64 >= g_ctx.max_seq) {
            g_chat_pos = 0;
            pos = 0;
            wstr(2, "[chat] context full, resetting KV-cache\n");
        }
    }
    if (n_prompt > g_ctx.max_seq) n_prompt = g_ctx.max_seq;

    if (opt_print_toks) {
        wstr(2, "PROMPT_TOKENS:");
        write_tok_csv_stderr(g_ctx.buf_prompt, n_prompt);
    }

    uint64_t t_pf0 = clock_ns();
    for (uint64_t i = 0; i < n_prompt; i++) {
        int last = (i + 1 == n_prompt);
        transformer_forward(g_ctx.buf_prompt[i], pos, last);
        pos++;
    }
    uint64_t t_pf1 = clock_ns();

    if (opt_dump_logits) {
        int fd = open(opt_dump_logits, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) {
            const uint8_t *p = (const uint8_t *)g_ctx.buf_logits;
            uint64_t left = g_ctx.vocab_size * 4;
            while (left) {
                ssize_t n = write(fd, p, left);
                if (n <= 0) break;
                p += n; left -= (uint64_t)n;
            }
            close(fd);
        }
    }

    uint64_t next_tok = pick_next_token();

    uint64_t t_dc0 = clock_ns();
    int last_unfed = 0;
    uint64_t n_gen = 0;
    for (;;) {
        if (n_gen >= opt_max_tok) break;
        if (next_tok == g_ctx.eos_1 || next_tok == g_ctx.eos_2) break;
        g_ctx.buf_gen[n_gen++] = (uint32_t)next_tok;
        tok_write_stdout((uint32_t)next_tok);
        if (n_gen >= opt_max_tok) { last_unfed = 1; break; }
        if (pos >= g_ctx.max_seq) break;
        transformer_forward((uint32_t)next_tok, pos, 1);
        pos++;
        next_tok = pick_next_token();
    }
    uint64_t t_dc1 = clock_ns();

    wstr(1, "\n");

    if (opt_chat) {
        if (!last_unfed) goto save_pos;
        if (pos >= g_ctx.max_seq) goto save_pos;
        transformer_forward((uint32_t)next_tok, pos, 0);
        pos++;
    save_pos:
        if (!opt_raw && pos + 2 < g_ctx.max_seq) {
            transformer_forward(TOK_IM_END, pos, 0); pos++;
            transformer_forward(TOK_NL, pos, 0); pos++;
        }
        g_chat_pos = pos;
    }

    if (opt_print_toks) {
        wstr(2, "GEN_TOKENS:");
        write_tok_csv_stderr(g_ctx.buf_gen, n_gen);
    }

    /* stats */
    uint64_t dt = t_pf1 - t_pf0;
    if (dt == 0) dt = 1;
    wstr(2, "[asm-llm] prefill: ");
    wu64(2, n_prompt);
    wstr(2, " tok in ");
    wf64(2, (double)dt / 1e6);
    wstr(2, " ms (");
    wf64(2, (double)n_prompt * 1e9 / (double)dt);
    wstr(2, " tok/s)\n");

    dt = t_dc1 - t_dc0;
    if (dt == 0) dt = 1;
    wstr(2, "[asm-llm] decode : ");
    wu64(2, n_gen);
    wstr(2, " tok in ");
    wf64(2, (double)dt / 1e6);
    wstr(2, " ms (");
    uint64_t cnt = n_gen > 1 ? n_gen - 1 : n_gen;
    wf64(2, (double)cnt * 1e9 / (double)dt);
    wstr(2, " tok/s, threads=");
    wu64(2, opt_threads);
    if (opt_chat) {
        wstr(2, ") ctx=");
        wu64(2, pos);
        wstr(2, "/");
        wu64(2, g_ctx.max_seq);
        wstr(2, "\n");
    } else {
        wstr(2, ")\n");
    }
}

/* byte-wise stdin line reader (mirrors read_stdin_line): -1 on clean EOF */
static int64_t read_stdin_line(char *buf, uint64_t max_len)
{
    uint64_t n = 0;
    for (;;) {
        char ch;
        ssize_t r = read(0, &ch, 1);
        if (r < 0) {
            if (n) break;
            return -1;
        }
        if (r == 0) {                   /* EOF */
            if (n) break;
            return -1;
        }
        if (ch == '\n') break;
        if (ch == '\r') continue;
        if (n + 1 < max_len) buf[n++] = ch;
    }
    buf[n] = 0;
    return (int64_t)n;
}

static const char msg_usage[] =
    "asm-llm (pure AArch64 NEON/SDOT Qwen3 Q8_0/Q4_0, ARM64 port)\n"
    "Usage: asm-llm -m <model.asmbin> [options]\n"
    "  -m <path>            Path to .asmbin model (required)\n"
    "  -p <prompt>          Prompt text (default: Hello!)\n"
    "  -n <max_tokens>      Max generated tokens (default: 128)\n"
    "  -t <threads>         Thread count (default: 32)\n"
    "  -c <ctx_len>         Max context / KV cache length (default: 2048)\n"
    "  -kv8                 NOT SUPPORTED in the ARM64 port (FP32 KV only)\n"
    "  --chat               Interactive multi-turn chat (preserves KV-cache)\n"
    "  --think              Enable Qwen3 <think> reasoning mode\n"
    "  --raw                Do not wrap prompt in Qwen3 chat template\n"
    "  --tokens <csv>       Pass exact comma-separated token IDs\n"
    "  --temp <float>       Temperature (0.0 = greedy, default: 0.0)\n"
    "  --topp <float>       Top-p threshold when temp > 0 (default: 0.95)\n"
    "  --seed <uint>        PRNG seed for sampling (default: 42)\n"
    "  --dump-logits <path> Dump float32 prefill logits to file\n"
    "  --print-tokens       Print prompt & generated token IDs to stderr\n";

int main(int argc, char **argv)
{
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (!strcmp(a, "-m") && i + 1 < argc) opt_model = argv[++i];
        else if (!strcmp(a, "-p") && i + 1 < argc) { opt_prompt = argv[++i]; opt_has_prompt = 1; }
        else if (!strcmp(a, "-n") && i + 1 < argc) opt_max_tok = parse_u64(argv[++i]);
        else if (!strcmp(a, "-t") && i + 1 < argc) opt_threads = parse_u64(argv[++i]);
        else if (!strcmp(a, "-c") && i + 1 < argc) opt_ctx_len = parse_u64(argv[++i]);
        else if (!strcmp(a, "-kv8")) g_kv8_mode = 1;
        else if (!strcmp(a, "--think")) opt_think = 1;
        else if (!strcmp(a, "--raw")) opt_raw = 1;
        else if (!strcmp(a, "--tokens") && i + 1 < argc) opt_tokens_csv = argv[++i];
        else if (!strcmp(a, "--temp") && i + 1 < argc) opt_temp = parse_f32(argv[++i]);
        else if (!strcmp(a, "--topp") && i + 1 < argc) opt_topp = parse_f32(argv[++i]);
        else if (!strcmp(a, "--seed") && i + 1 < argc) {
            opt_rng = parse_u64(argv[++i]);
            if (opt_rng == 0) opt_rng = 1;
        }
        else if (!strcmp(a, "--dump-logits") && i + 1 < argc) opt_dump_logits = argv[++i];
        else if (!strcmp(a, "--print-tokens")) opt_print_toks = 1;
        else if (!strcmp(a, "--chat")) opt_chat = 1;
        else if (!strcmp(a, "-h") || !strcmp(a, "--help")) {
            wstr(2, msg_usage);
            return 1;
        }
    }

    if (!opt_model) {
        wstr(2, msg_usage);
        return 1;
    }

    int64_t rc = model_init(opt_model, opt_ctx_len);
    if (rc < 0) {
        wstr(2, "error: failed to load .asmbin model\n");
        if (rc == -5)
            wstr(2, "note: -kv8 (INT8 KV cache) is not supported in the "
                    "ARM64 port; it always uses the FP32 KV cache\n");
        return 2;
    }

    tp_init(opt_threads);

    if (!opt_chat) {
        uint64_t n_prompt;
        if (opt_tokens_csv) {
            const char *p = opt_tokens_csv;
            n_prompt = 0;
            while (*p && n_prompt < MAX_PROMPT_TOKENS) {
                uint32_t v = 0;
                while (*p >= '0' && *p <= '9') { v = v * 10 + (uint32_t)(*p - '0'); p++; }
                g_ctx.buf_prompt[n_prompt++] = v;
                if (*p == ',') { p++; continue; }
                if (*p == 0) break;
                p++;
            }
        } else {
            n_prompt = tok_build_chat_prompt(opt_prompt, g_ctx.buf_prompt,
                                             MAX_PROMPT_TOKENS,
                                             opt_raw, opt_think);
        }
        if (n_prompt == 0) {
            wstr(2, "error: empty prompt\n");
            return 3;
        }
        run_tokens(n_prompt);
        tp_shutdown();
        model_free();
        return 0;
    }

    /* ---------------- interactive chat mode ---------------- */
    wstr(2, "Interactive Multi-Turn Chat (/clear, /think, /nothink, /quit)\n");
    if (opt_has_prompt) {
        uint64_t n = tok_build_chat_prompt(opt_prompt, g_ctx.buf_prompt,
                                           MAX_PROMPT_TOKENS,
                                           opt_raw, opt_think);
        if (n) run_tokens(n);
    }
    static char line[4096];
    for (;;) {
        wstr(2, "\nasm-llm> ");
        if (read_stdin_line(line, sizeof(line)) < 0) break;
        char *s = line;
        while (*s == ' ' || *s == '\t') s++;
        uint64_t len = strlen(s);
        while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t'))
            s[--len] = 0;
        if (len == 0) continue;
        if (!strcmp(s, "/quit") || !strcmp(s, "/exit") || !strcmp(s, "exit"))
            break;
        if (!strcmp(s, "/clear") || !strcmp(s, "/new") || !strcmp(s, "/reset")) {
            g_chat_pos = 0;
            wstr(2, "[chat] history cleared (ctx=0/");
            wu64(2, g_ctx.max_seq);
            wstr(2, ")\n");
            continue;
        }
        if (!strcmp(s, "/think")) {
            opt_think = 1;
            wstr(2, "[mode] think=1\n");
            continue;
        }
        if (!strcmp(s, "/nothink")) {
            opt_think = 0;
            wstr(2, "[mode] think=0\n");
            continue;
        }
        uint64_t n = tok_build_chat_prompt(s, g_ctx.buf_prompt,
                                           MAX_PROMPT_TOKENS,
                                           opt_raw, opt_think);
        if (n) run_tokens(n);
    }
    tp_shutdown();
    model_free();
    return 0;
}
