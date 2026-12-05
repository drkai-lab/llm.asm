/* Copy a single Ethernet frame between an mbuf chain and a flat buffer. */
#include <stdint.h>
#include <string.h>
#include <sys/types.h>
#include <sys/mbuf.h>
#include <sys/malloc.h>

int eth_mbuf_store(struct mbuf *m, const uint8_t *src, int len)
{
    if (!m || !src || len < 14)
        return -1;
    if (len > MHLEN) {
        if (!m_clget(m, M_DONTWAIT, (u_int)len))
            return -1;
    }
    memcpy(m->m_data, src, (size_t)len);
    m->m_len = len;
    if (m->m_flags & M_PKTHDR)
        m->m_pkthdr.len = len;
    return len;
}

int eth_mbuf_load(struct mbuf *m, uint8_t *dst, int cap)
{
    int n = 0;
    if (!m || !dst || cap < 1)
        return -1;
    for (; m && n < cap; m = m->m_next) {
        int c = m->m_len;
        if (c < 0)
            return -1;
        if (n + c > cap)
            c = cap - n;
        memcpy(dst + n, m->m_data, (size_t)c);
        n += c;
    }
    return n;
}
