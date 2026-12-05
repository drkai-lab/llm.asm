#ifndef _DEV_OFW_OPENFIRM_H_
#define _DEV_OFW_OPENFIRM_H_
static inline int OF_getprop(int n, const char *p, void *b, int len)
{
    (void)n; (void)p; (void)b; (void)len;
    return -1;
}
static inline int OF_peer(int n) { (void)n; return 0; }
#endif
