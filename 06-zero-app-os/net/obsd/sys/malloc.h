#ifndef _SYS_MALLOC_H_
#define _SYS_MALLOC_H_
#include <sys/types.h>
#define M_DEVBUF 2
#define M_NOWAIT 1
#define M_WAITOK 2
#define M_ZERO 0x100
#define M_CANFAIL 0x200
void *malloc(size_t, int, int);
void free(void *, int, size_t);
void *mallocarray(size_t, size_t, int, int);
#endif
