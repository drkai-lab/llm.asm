#ifndef _SYS_REFCNT_H_
#define _SYS_REFCNT_H_
struct refcnt { unsigned int r_refs; };
#define refcnt_init(r) do { (r)->r_refs = 1; } while (0)
#define refcnt_take(r) do { (r)->r_refs++; } while (0)
#define refcnt_rele(r) do { (r)->r_refs--; } while (0)
#define refcnt_rele_wake(r) do { (r)->r_refs--; } while (0)
#define refcnt_finalize(r, w) do { (void)(r); (void)(w); } while (0)
#endif
