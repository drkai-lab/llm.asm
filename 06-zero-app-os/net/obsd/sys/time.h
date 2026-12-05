#ifndef _SYS_TIME_H_
#define _SYS_TIME_H_
#include <sys/types.h>
struct timeval { time_t tv_sec; long tv_usec; };
struct timespec { time_t tv_sec; long tv_nsec; };
#define timerisset(tvp) ((tvp)->tv_sec || (tvp)->tv_usec)
#define timerclear(tvp) do { (tvp)->tv_sec = (tvp)->tv_usec = 0; } while (0)
#define timercmp(a, b, CMP) (((a)->tv_sec == (b)->tv_sec) ? ((a)->tv_usec CMP (b)->tv_usec) : ((a)->tv_sec CMP (b)->tv_sec))
#define timeradd(a, b, r) do { \
  (r)->tv_sec = (a)->tv_sec + (b)->tv_sec; \
  (r)->tv_usec = (a)->tv_usec + (b)->tv_usec; \
  if ((r)->tv_usec >= 1000000) { (r)->tv_sec++; (r)->tv_usec -= 1000000; } \
} while (0)
#define timersub(a, b, r) do { \
  (r)->tv_sec = (a)->tv_sec - (b)->tv_sec; \
  (r)->tv_usec = (a)->tv_usec - (b)->tv_usec; \
  if ((r)->tv_usec < 0) { (r)->tv_sec--; (r)->tv_usec += 1000000; } \
} while (0)
#define USEC_TO_TIMEVAL(us, tv) do { (tv)->tv_sec = (us) / 1000000; (tv)->tv_usec = (us) % 1000000; } while (0)
#endif
