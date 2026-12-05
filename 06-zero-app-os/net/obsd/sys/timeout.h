#ifndef _SYS_TIMEOUT_H_
#define _SYS_TIMEOUT_H_
#include <sys/types.h>
#include <sys/task.h>
struct timeout {
    void (*to_func)(void *);
    void *to_arg;
    uint64_t to_deadline;
    int to_onqueue;
    struct timeout *to_next;
};
void timeout_set(struct timeout *, void (*)(void *), void *);
int timeout_add_msec(struct timeout *, int);
int timeout_add_usec(struct timeout *, int);
int timeout_add_sec(struct timeout *, int);
int timeout_del(struct timeout *);
int timeout_pending(struct timeout *);
#endif
