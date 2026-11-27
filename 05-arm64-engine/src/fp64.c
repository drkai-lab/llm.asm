/* ============================================================================
 * fp64.c — FP64 helpers + argmax + top-p sampling for the ARM64 port.
 *
 * log_f64 / exp_f64 / fast_sincos_f64 are exact ports of the x86-64
 * implementations in shared/math.asm: identical polynomials, identical
 * constants, identical operation order (FMA sites use fma(), everything
 * else is separate mul/add/div). Build with -ffp-contract=off so the
 * compiler cannot fuse anything the x86 code did not fuse.
 * ==========================================================================*/
#include "engine.h"
#include <string.h>
#include <math.h>

/* ---- double constants (same values as shared/math.asm .rodata) ---- */
#define D_SQRT2     1.4142135623730951
#define D_LN2_FULL  0.69314718055994530942
#define D_LOG2E     1.44269504088896340736
#define D_INV_PIO2  0.63661977236758134308

static double bits2d(uint64_t u) { double d; memcpy(&d, &u, 8); return d; }

/* ln(x) for x > 0: range reduction x = m * 2^e, m in [sqrt(2)/2, sqrt(2)],
 * ln(m) = 2*u*(1 + u^2/3 + ... + u^12/13), u = (m-1)/(m+1). */
double log_f64(double x)
{
    uint64_t bits;
    memcpy(&bits, &x, 8);
    int64_t e = (int64_t)((bits >> 52) & 0x7FF) - 1023;
    uint64_t mbits = (bits & 0x000FFFFFFFFFFFFFull) | 0x3FF0000000000000ull;
    double m = bits2d(mbits);               /* m in [1, 2) */
    if (m >= D_SQRT2) { m *= 0.5; e += 1; }
    double u = (m - 1.0) / (m + 1.0);
    double u2 = u * u;
    double p = 0.07692307692307692308;      /* 1/13 */
    p = fma(p, u2, 0.09090909090909090909); /* 1/11 */
    p = fma(p, u2, 0.11111111111111111111); /* 1/9  */
    p = fma(p, u2, 0.14285714285714285714); /* 1/7  */
    p = fma(p, u2, 0.2);                    /* 1/5  */
    p = fma(p, u2, 0.33333333333333333333); /* 1/3  */
    p = fma(p, u2, 1.0);
    double t = p * u;
    double ln_m = t + t;                    /* 2 * u * poly */
    return fma((double)e, D_LN2_FULL, ln_m);
}

/* exp(x): k = round(x*log2e), r = x - k*ln2 (ln2_lo is 0.0 in the x86 code),
 * degree-10 Horner, scale by 2^k. */
double exp_f64(double x)
{
    double k_d = rint(x * D_LOG2E);
    int64_t k = (int64_t)k_d;
    double r = fma(-k_d, D_LN2_FULL, x);
    double p = 0.00000027557319223986;      /* 1/10! */
    p = fma(p, r, 0.00000275573192239859);  /* 1/9! */
    p = fma(p, r, 0.00002480158730158730);  /* 1/8! */
    p = fma(p, r, 0.00019841269841269841);  /* 1/7! */
    p = fma(p, r, 0.00138888888888888889);  /* 1/6! */
    p = fma(p, r, 0.00833333333333333333);  /* 1/5! */
    p = fma(p, r, 0.04166666666666666667);  /* 1/4! */
    p = fma(p, r, 0.16666666666666666667);  /* 1/3! */
    p = fma(p, r, 0.5);                     /* 1/2! */
    p = fma(p, r, 1.0);
    p = fma(p, r, 1.0);
    double pow2k = bits2d((uint64_t)(k + 1023) << 52);
    return p * pow2k;
}

/* (sin, cos) via pi/2 Cody-Waite reduction + Taylor (mirrors fast_sincos_f64). */
void fast_sincos_f64(double angle, double *sin_out, double *cos_out)
{
    const double pio2_hi = bits2d(0x3FF921FB54400000ull);
    const double pio2_lo = bits2d(0x3DD0B4611A626331ull);
    double q_d = rint(angle * D_INV_PIO2);
    int64_t q = (int64_t)q_d;
    double r = fma(-q_d, pio2_hi, angle);
    r = fma(-q_d, pio2_lo, r);
    double r2 = r * r;
    double s = -0.00000002505210838544;     /* sin s5 */
    s = fma(s, r2, 0.00000275573192239859);
    s = fma(s, r2, -0.00019841269841269841);
    s = fma(s, r2, 0.00833333333333333333);
    s = fma(s, r2, -0.16666666666666666667);
    s = fma(s, r2, 1.0);
    double sin_r = s * r;
    double c = -0.00000027557319223986;     /* cos c5 */
    c = fma(c, r2, 0.00002480158730158730);
    c = fma(c, r2, -0.00138888888888888889);
    c = fma(c, r2, 0.04166666666666666667);
    c = fma(c, r2, -0.5);
    c = fma(c, r2, 1.0);
    double cos_r = c;
    switch (q & 3) {
    case 0:  *sin_out = sin_r;  *cos_out = cos_r;  break;
    case 1:  *sin_out = cos_r;  *cos_out = -sin_r; break;
    case 2:  *sin_out = -sin_r; *cos_out = -cos_r; break;
    default: *sin_out = -cos_r; *cos_out = sin_r;  break;
    }
}

/* inv_freq[i] = exp(-ln(theta) * (2i) / head_dim) — mirrors init_rope_freqs:
 * step = -(ln(theta) / head_dim); value = exp(step * (2i)) with plain mul. */
void init_rope_freqs(double *out, uint64_t head_dim, float rope_theta)
{
    double step = -(log_f64((double)rope_theta) / (double)head_dim);
    uint64_t half = head_dim / 2;
    for (uint64_t i = 0; i < half; i++)
        out[i] = exp_f64((double)(2 * i) * step);
}

void compute_rope_cs(float *cos_out, float *sin_out, const double *inv_freq,
                     uint64_t half_dim, uint64_t pos)
{
    for (uint64_t i = 0; i < half_dim; i++) {
        double angle = (double)pos * inv_freq[i];
        double s, c;
        fast_sincos_f64(angle, &s, &c);
        sin_out[i] = (float)s;
        cos_out[i] = (float)c;
    }
}

/* First-index-on-tie argmax (comparison only, exactly like argmax_f32). */
uint64_t argmax_f32(const float *x, uint64_t n)
{
    uint64_t best = 0;
    float bv = x[0];
    for (uint64_t i = 1; i < n; i++) {
        if (x[i] > bv) { bv = x[i]; best = i; }
    }
    return best;
}

/* Temperature + top-p sampling; logic mirrors sample_top_p in math.asm,
 * including the xorshift64* PRNG and the max_p*(1-topp) threshold filter. */
uint64_t sample_top_p(float *logits, float *probs, uint64_t vocab,
                      float temp, float topp, uint64_t *rng_state)
{
    float inv_temp = 1.0f / temp;
    for (uint64_t i = 0; i < vocab; i++)
        probs[i] = logits[i] * inv_temp;
    softmax(probs, vocab);

    uint64_t s = *rng_state;
    s ^= s >> 12;
    s ^= s << 25;
    s ^= s >> 27;
    *rng_state = s;
    uint64_t r = s * 0x2545F4914F6CDD1Dull;
    float u = (float)(uint32_t)(r >> 40) * 5.960464477539063e-8f; /* [0,1) */

    float rem = 1.0f - topp;
    if (rem <= 1.0e-5f) {
        float cum = 0.0f;
        for (uint64_t i = 0; i < vocab; i++) {
            cum += probs[i];
            if (cum >= u) return i;
        }
        return vocab - 1;
    }

    float max_p = probs[0];
    for (uint64_t i = 1; i < vocab; i++)
        if (probs[i] > max_p) max_p = probs[i];
    float thresh = (max_p * 1.0f) * rem;

    float kept = 0.0f;
    for (uint64_t i = 0; i < vocab; i++)
        if (probs[i] >= thresh) kept += probs[i];

    float target = u * kept;
    float cum = 0.0f;
    uint64_t last = 0;
    for (uint64_t i = 0; i < vocab; i++) {
        if (probs[i] < thresh) continue;
        last = i;
        cum += probs[i];
        if (cum >= target) return i;
    }
    return last;
}
