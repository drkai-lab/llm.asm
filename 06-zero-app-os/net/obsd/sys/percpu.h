#ifndef _SYS_PERCPU_H_
#define _SYS_PERCPU_H_
struct cpumem { int dummy; };
#define counters_inc(p, c) do { (void)(p); (void)(c); } while (0)
#endif
