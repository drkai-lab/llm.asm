#ifndef _SYS_IOCCOM_H_
#define _SYS_IOCCOM_H_
#include <sys/types.h>
#define _IO(g, n) ((unsigned long)(n))
#define _IOR(g, n, t) ((unsigned long)(n))
#define _IOW(g, n, t) ((unsigned long)(n))
#define _IOWR(g, n, t) ((unsigned long)(n))
#endif
