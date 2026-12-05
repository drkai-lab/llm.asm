#ifndef _SYS_MALLOC_H_
#define _SYS_MALLOC_H_
#include <sys/types.h>
#define M_DEVBUF 2
#define M_TEMP 3
#define M_NOWAIT 1
#define M_WAITOK 2
#define M_ZERO 0x100
#define PR_WAITOK 0
#define M_CANFAIL 0x200
void *malloc(size_t, int, int);
static inline void *dma_alloc(size_t n, int flags)
{
    return malloc(n, 0, flags | M_ZERO);
}
void free(void *, int, size_t);
static inline void dma_free(void *p, size_t n) { free(p, 0, n); }
void *mallocarray(size_t, size_t, int, int);
#endif
