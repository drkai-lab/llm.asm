#ifndef _SYS_TASK_H_
#define _SYS_TASK_H_
#include <sys/queue.h>
struct taskq { int tq_id; };
struct task {
    TAILQ_ENTRY(task) t_entry;
    void (*t_func)(void *);
    void *t_arg;
    int t_pending;
    struct taskq *t_tq;
};
void task_set(struct task *, void (*)(void *), void *);
int task_add(struct taskq *, struct task *);
int task_del(struct taskq *, struct task *);
int task_pending(struct task *);
struct taskq *taskq_create(const char *, unsigned int, int, unsigned int);
void taskq_barrier(struct taskq *);
void taskq_destroy(struct taskq *);
#define TASKQ_MPSAFE 0
extern struct taskq *systq;
#endif
