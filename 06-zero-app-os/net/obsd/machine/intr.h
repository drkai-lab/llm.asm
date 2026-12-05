#ifndef _MACHINE_INTR_H_
#define _MACHINE_INTR_H_
#define IPL_NET 6
#define IPL_NONE 0
int splnet(void);
#define splbio() splnet()
void splx(int);
#endif
