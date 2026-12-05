#ifndef _SYS_CDEFS_H_
#define _SYS_CDEFS_H_
#define __dead __attribute__((noreturn))
#define __unused __attribute__((unused))
#define __packed __attribute__((__packed__))
#define __aligned(x) __attribute__((__aligned__(x)))
#define __BEGIN_DECLS
#define __END_DECLS
#define __bounded__(a, b, c)
#ifndef __predict_false
#define __predict_false(x) (x)
#define __predict_true(x) (x)
#endif
#define __BEGIN_DECLS
#define __END_DECLS
#define __BSD_VISIBLE 1
#define __POSIX_VISIBLE 200809
#endif
