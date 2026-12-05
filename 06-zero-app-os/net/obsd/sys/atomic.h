#ifndef _SYS_ATOMIC_H_
#define _SYS_ATOMIC_H_
#include <sys/types.h>
#define atomic_add_int(p, v) (*(p) += (v))
#define atomic_sub_int(p, v) (*(p) -= (v))
#define atomic_inc_int(p) (++*(p))
#define atomic_dec_int(p) (--*(p))
#define atomic_cas_uint(p, o, n) ((*(p) == (o)) ? (*(p) = (n), 1) : 0)
#define READ_ONCE(x) (x)
#endif
