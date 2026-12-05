#ifndef _SYS_PARAM_H_
#define _SYS_PARAM_H_
#include <sys/types.h>
#include <sys/cdefs.h>
#include <sys/errno.h>
#include <sys/device.h>
#include <string.h>
#define _KERNEL 1
#define NBBY 8
#define howmany(x, y) (((x) + ((y) - 1)) / (y))
#define roundup(x, y) ((((x) + ((y) - 1)) / (y)) * (y))
#define nitems(_a) (sizeof(_a) / sizeof((_a)[0]))
#define MIN(a, b) ((a) < (b) ? (a) : (b))
#define MAX(a, b) ((a) > (b) ? (a) : (b))
#define min(a, b) MIN(a, b)
#define ISSET(t, f) (((t) & (f)) == (f))
#define IF_Mbps(x) ((uint64_t)(x) * 1000000ull)
#define CTASSERT(x) _Static_assert((x), #x)
#define setbit(a, i) ((a)[(i) / NBBY] |= 1 << ((i) % NBBY))
#define clrbit(a, i) ((a)[(i) / NBBY] &= ~(1 << ((i) % NBBY)))
#define isset(a, i) ((a)[(i) / NBBY] & (1 << ((i) % NBBY)))
#define isclr(a, i) (((a)[(i) / NBBY] & (1 << ((i) % NBBY))) == 0)
#define PAGE_SIZE 4096
#define PAGE_SHIFT 12
#define MCLSHIFT 11
#define MCLBYTES (1 << MCLSHIFT)
#define ALIGNBYTES 7
#define ALIGN(p) (((unsigned long)(p) + ALIGNBYTES) & ~ALIGNBYTES)
#define ALIGNED_POINTER(p, t) ((((unsigned long)(p)) & (sizeof(t) - 1)) == 0)
#define MSEC_TO_NSEC(x) ((uint64_t)(x) * 1000000ull)
#define USEC_TO_NSEC(x) ((uint64_t)(x) * 1000ull)
#define SEC_TO_NSEC(x) ((uint64_t)(x) * 1000000000ull)
#define INFSLP (~0ull)
#define PZERO 22
#define PCATCH 0x100
#define IPL_NET 6
#define IPL_SOFTNET IPL_NET
#define IPL_BIO 5
#define IPL_MPSAFE 0x100
#define MAXPHYS (64 * 1024)
#define QUIET 0
#define UNCONF 0
#define PWAIT 0
#define PPAUSE 0
#ifndef UINT_MAX
#define UINT_MAX 4294967295u
#endif
#ifndef NULL
#define NULL ((void *)0)
#endif
#endif
