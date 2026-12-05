#ifndef _SYS_MUTEX_H_
#define _SYS_MUTEX_H_
struct mutex { int locked; };
#define MUTEX_INITIALIZER(n) { 0 }
#define mtx_enter(m) do { (void)(m); } while (0)
#define mtx_leave(m) do { (void)(m); } while (0)
#define mtx_init(m, p) do { (void)(m); (void)(p); } while (0)
int splnet(void);
void splx(int);
#endif
