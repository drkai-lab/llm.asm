#ifndef _SYS_SYSTM_H_
#define _SYS_SYSTM_H_
#include <sys/types.h>
#include <sys/time.h>
#include <sys/endian.h>
#include <stdarg.h>
int printf(const char *, ...);
int snprintf(char *, size_t, const char *, ...);
int vsnprintf(char *, size_t, const char *, va_list);
void panic(const char *, ...) __attribute__((noreturn));
void bzero(void *, size_t);
void bcopy(const void *, void *, size_t);
int bcmp(const void *, const void *, size_t);
void explicit_bzero(void *, size_t);
int copyin(const void *, void *, size_t);
int copyout(const void *, void *, size_t);
void delay(unsigned);
#define DELAY(us) delay(us)
int tsleep_nsec(const void *, int, const char *, uint64_t);
void wakeup(const void *);
void getmicrouptime(struct timeval *);
uint32_t arc4random(void);
void arc4random_buf(void *, size_t);
int suser(void *);
extern void *curproc;
void splassert(int);
int splnet(void);
#define splhigh() splnet()
#define splbio() splnet()
#define SET(t, f) ((t) |= (f))
#define CLR(t, f) ((t) &= ~(f))
struct device;
extern struct device *rootdv;
extern int tick;
extern int nowake;
void splx(int);
#define KASSERT(e) do { if (!(e)) panic("assert"); } while (0)
extern const char *hw_vendor;
extern const char *hw_prod;
#endif
