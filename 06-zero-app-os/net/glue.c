#include <stddef.h>
#include <stdint.h>
#include "lwip/sys.h"

int memcmp(const void *a, const void *b, size_t n)
{
    const unsigned char *x = a, *y = b;
    size_t i;
    for (i = 0; i < n; i++) {
        if (x[i] != y[i])
            return (int)x[i] - (int)y[i];
    }
    return 0;
}

size_t strlen(const char *s)
{
    size_t n = 0;
    while (s[n])
        n++;
    return n;
}

int strcmp(const char *a, const char *b)
{
    while (*a && *a == *b) {
        a++;
        b++;
    }
    return (unsigned char)*a - (unsigned char)*b;
}

int strncmp(const char *a, const char *b, size_t n)
{
    size_t i;
    for (i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)a[i];
        unsigned char cb = (unsigned char)b[i];
        if (ca != cb || ca == 0)
            return (int)ca - (int)cb;
    }
    return 0;
}

char *strcpy(char *dst, const char *src)
{
    char *d = dst;
    while ((*d++ = *src++))
        ;
    return dst;
}

long strtol(const char *nptr, char **endptr, int base)
{
    long sign = 1;
    long v = 0;
    if (base != 10 && base != 0)
        base = 10;
    while (*nptr == ' ' || *nptr == '\t')
        nptr++;
    if (*nptr == '+')
        nptr++;
    else if (*nptr == '-') {
        sign = -1;
        nptr++;
    }
    const char *start = nptr;
    while (*nptr >= '0' && *nptr <= '9') {
        v = v * 10 + (*nptr - '0');
        nptr++;
    }
    if (endptr)
        *endptr = (char *)(nptr == start ? start : nptr);
    return sign * v;
}

char *strncpy(char *dst, const char *src, size_t n)
{
    size_t i;
    for (i = 0; i < n && src[i]; i++)
        dst[i] = src[i];
    for (; i < n; i++)
        dst[i] = 0;
    return dst;
}

extern uint64_t timer_ns(void);

u32_t sys_now(void)
{
    return (u32_t)(timer_ns() / 1000000ull);
}

uint32_t sys_rand_u32(void)
{
    uint32_t lo, hi;
    __asm__ volatile("rdtsc" : "=a"(lo), "=d"(hi));
    return lo ^ (hi * 0x9E3779B9u) ^ 0xA5A5A5A5u;
}
