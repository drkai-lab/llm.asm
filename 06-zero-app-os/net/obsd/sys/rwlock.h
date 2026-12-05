#ifndef _SYS_RWLOCK_H_
#define _SYS_RWLOCK_H_
struct rwlock { int dummy; };
static inline void rw_init(struct rwlock *l, const char *n) { (void)l; (void)n; }
static inline int rw_enter(struct rwlock *l, int h) { (void)l; (void)h; return 0; }
static inline void rw_enter_write(struct rwlock *l) { (void)l; }
static inline void rw_exit(struct rwlock *l) { (void)l; }
static inline void rw_assert_wrlock(struct rwlock *l) { (void)l; }
#define RW_WRITE 1
#define RW_READ 0
#define RW_INTR 2
#endif
