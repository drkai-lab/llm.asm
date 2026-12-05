#ifndef _OBSD_SYS_CDEFS_H_
#define _OBSD_SYS_CDEFS_H_
#include_next <sys/cdefs.h>
#ifndef __packed
#define __packed __attribute__((__packed__))
#endif
#ifndef __aligned
#define __aligned(x) __attribute__((__aligned__(x)))
#endif
#ifndef __dead
#define __dead __attribute__((noreturn))
#endif
#ifndef __unused
#define __unused __attribute__((unused))
#endif
#ifndef __predict_false
#define __predict_false(x) (x)
#define __predict_true(x) (x)
#endif
#ifndef __bounded__
#define __bounded__(a, b, c)
#endif
#endif
