#ifndef _SYS_KTHREAD_H_
#define _SYS_KTHREAD_H_
struct proc;
int kthread_create(void (*)(void *), void *, struct proc **, const char *);
void kthread_create_deferred(void (*)(void *), void *);
void kthread_exit(int);
#endif
