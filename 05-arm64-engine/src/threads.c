/* ============================================================================
 * threads.c — thread pool for the ARM64 port (pthread-based).
 *
 * Mirrors the dispatch semantics of shared/threads.asm:
 *   - tp_matmul_q8_0 quantizes the activation vector ONCE (Q8 mode only)
 *     before dispatch, exactly like the x86 pool.
 *   - Deterministic ceiling-balanced partitioning:
 *       r0 = (tid*M + N - 1) / N,  r1 = ((tid+1)*M + N - 1) / N (last: M)
 *     Each output row / attention head is computed by exactly one thread
 *     with the same kernel, so results are identical for any thread count.
 *   - tp_gqa_attn dispatches gqa_attn_range over head slices (K==0 job).
 * ==========================================================================*/
#include "engine.h"
#include <pthread.h>
#include <string.h>

static int      tp_n = 1;
static pthread_t tp_workers[MAX_THREADS - 1];
static pthread_mutex_t tp_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  tp_work_cv = PTHREAD_COND_INITIALIZER;
static pthread_cond_t  tp_done_cv = PTHREAD_COND_INITIALIZER;
static uint64_t tp_gen = 0;
static int      tp_stop = 0;
static int      tp_done_count = 0;

/* job slots (same roles as tp_W/tp_x/tp_out/tp_M/tp_K in threads.asm) */
static const void *job_W;
static const float *job_x;
static float *job_out;
static uint64_t job_M, job_K;
static uint64_t job_a, job_b, job_c;   /* attention job: base, pos, packed */

static void slice_range(uint64_t M, uint64_t N, uint64_t tid,
                        uint64_t *r0, uint64_t *r1)
{
    *r0 = (tid * M + (N - 1)) / N;
    if (tid + 1 == N) *r1 = M;
    else *r1 = ((tid + 1) * M + (N - 1)) / N;
}

static void run_slice(uint64_t tid)
{
    uint64_t r0, r1;
    slice_range(job_M, (uint64_t)tp_n, tid, &r0, &r1);
    if (r1 <= r0) return;
    if (job_K != 0)
        matmul_q8_0_range(job_W, job_x, job_out, job_K, r0, r1);
    else
        gqa_attn_range(job_a, job_b, job_c, r0, r1);
}

static void *worker_main(void *arg)
{
    uint64_t tid = (uint64_t)arg;
    uint64_t my_gen = 0;
    pthread_mutex_lock(&tp_mu);
    for (;;) {
        while (!tp_stop && tp_gen == my_gen)
            pthread_cond_wait(&tp_work_cv, &tp_mu);
        if (tp_stop) break;
        my_gen = tp_gen;
        pthread_mutex_unlock(&tp_mu);
        run_slice(tid);
        pthread_mutex_lock(&tp_mu);
        tp_done_count++;
        if (tp_done_count == tp_n - 1)
            pthread_cond_signal(&tp_done_cv);
    }
    pthread_mutex_unlock(&tp_mu);
    return NULL;
}

void tp_init(uint64_t n_threads)
{
    if (n_threads < 1) n_threads = 1;
    if (n_threads > MAX_THREADS) n_threads = MAX_THREADS;
    tp_n = (int)n_threads;
    tp_gen = 0;
    tp_stop = 0;
    for (int i = 1; i < tp_n; i++) {
        if (pthread_create(&tp_workers[i - 1], NULL, worker_main,
                           (void *)(uint64_t)i) != 0) {
            tp_n = i;                   /* spawn failure: run with fewer */
            break;
        }
    }
}

void tp_shutdown(void)
{
    if (tp_n <= 1) return;
    pthread_mutex_lock(&tp_mu);
    tp_stop = 1;
    pthread_cond_broadcast(&tp_work_cv);
    pthread_mutex_unlock(&tp_mu);
    for (int i = 1; i < tp_n; i++)
        pthread_join(tp_workers[i - 1], NULL);
    tp_n = 1;
}

static void dispatch(void)
{
    if (tp_n <= 1) {
        run_slice(0);
        return;
    }
    pthread_mutex_lock(&tp_mu);
    tp_done_count = 0;
    tp_gen++;
    pthread_cond_broadcast(&tp_work_cv);
    pthread_mutex_unlock(&tp_mu);

    run_slice(0);

    pthread_mutex_lock(&tp_mu);
    while (tp_done_count != tp_n - 1)
        pthread_cond_wait(&tp_done_cv, &tp_mu);
    pthread_mutex_unlock(&tp_mu);
}

void tp_matmul_q8_0(const void *W, const float *x, float *out,
                    uint64_t M, uint64_t K)
{
    /* Q4_0 consumes raw FP32 activations; Q8_0 quantizes x once (as x86). */
    if (matmul_get_quant() == QUANT_Q8_0)
        quantize_x_q8_0(x, K);
    job_W = W; job_x = x; job_out = out; job_M = M; job_K = K;
    dispatch();
}

void tp_gqa_attn(uint64_t layer_kv_base, uint64_t pos,
                 uint64_t scale_gqa_packed, uint64_t n_heads)
{
    job_a = layer_kv_base; job_b = pos; job_c = scale_gqa_packed;
    job_M = n_heads; job_K = 0;
    dispatch();
}
