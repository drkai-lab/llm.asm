/* Kernel shim for the vendored OpenBSD iwm(4) and net80211.
 * Single-threaded: identity-mapped DMA, polled interrupts, one sleeper. */
#include <stdint.h>
#include <stddef.h>
#include <stdarg.h>
#include "sys/types.h"
#include "sys/param.h"
#include "sys/mbuf.h"
#include "sys/systm.h"
#include "sys/time.h"
#include "sys/timeout.h"
#include "sys/task.h"
#include "machine/bus.h"
#include "dev/pci/pcivar.h"
#include "dev/pci/pcireg.h"
#include "net/if.h"
#include "net/if_arp.h"
#include "net/if_media.h"
#include "dev/mii/miivar.h"

extern void console_write_cstr(const char *s);
extern uint64_t timer_ns(void);
extern void pit_delay_us(unsigned n);
extern uint32_t g_mb_magic;
extern uint32_t g_mb_info;
static char *fw_strstr(const char *h, const char *n);

int cold = 0;
int tick = 10000;
int nowake;
const char *hw_vendor;
const char *hw_prod;
void *curproc = 0;
struct taskq *systq;
const uint8_t etherbroadcastaddr[6] = { 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
const uint8_t etheranyaddr[6] = { 0, 0, 0, 0, 0, 0 };

static char fmtbuf[512];

static void putu(char *d, int *n, int cap, unsigned long v, int base, int hex)
{
    char tmp[32];
    int i = 0;
    const char *H = hex ? "0123456789abcdef" : "0123456789abcdef";
    if (v == 0)
        tmp[i++] = '0';
    while (v) {
        tmp[i++] = H[v % (unsigned)base];
        v /= (unsigned)base;
    }
    while (i && *n + 1 < cap)
        d[(*n)++] = tmp[--i];
}

int vsnprintf(char *d, size_t cap, const char *fmt, va_list ap)
{
    int n = 0;
    if (cap == 0)
        return 0;
    while (*fmt && (size_t)n + 1 < cap) {
        if (*fmt != '%') {
            d[n++] = *fmt++;
            continue;
        }
        fmt++;
        if (*fmt == 'l')
            fmt++;
        if (*fmt == 'l')
            fmt++;
        switch (*fmt) {
        case 's': {
            const char *s = va_arg(ap, const char *);
            if (!s)
                s = "(null)";
            while (*s && (size_t)n + 1 < cap)
                d[n++] = *s++;
            break;
        }
        case 'd': {
            int v = va_arg(ap, int);
            if (v < 0) {
                d[n++] = '-';
                putu(d, &n, (int)cap, (unsigned)(-v), 10, 0);
            } else
                putu(d, &n, (int)cap, (unsigned)v, 10, 0);
            break;
        }
        case 'u':
            putu(d, &n, (int)cap, va_arg(ap, unsigned), 10, 0);
            break;
        case 'x':
        case 'p':
            putu(d, &n, (int)cap, (unsigned long)va_arg(ap, unsigned long), 16, 1);
            break;
        case 'c':
            d[n++] = (char)va_arg(ap, int);
            break;
        case '%':
            d[n++] = '%';
            break;
        default:
            break;
        }
        if (*fmt)
            fmt++;
    }
    d[n] = 0;
    return n;
}

int snprintf(char *d, size_t cap, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(d, cap, fmt, ap);
    va_end(ap);
    return n;
}

int printf(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(fmtbuf, sizeof fmtbuf, fmt, ap);
    va_end(ap);
    console_write_cstr(fmtbuf);
    return 0;
}

void panic(const char *fmt, ...)
{
    console_write_cstr("panic: ");
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(fmtbuf, sizeof fmtbuf, fmt, ap);
    va_end(ap);
    console_write_cstr(fmtbuf);
    console_write_cstr("\n");
    for (;;)
        __asm__ volatile("hlt");
}

void bzero(void *p, size_t n) { memset(p, 0, n); }
void bcopy(const void *s, void *d, size_t n) { memmove(d, s, n); }
int bcmp(const void *a, const void *b, size_t n) { return memcmp(a, b, n); }
void explicit_bzero(void *p, size_t n) { memset(p, 0, n); }
int copyin(const void *u, void *k, size_t n) { memcpy(k, u, n); return 0; }
int copyout(const void *k, void *u, size_t n) { memcpy(u, k, n); return 0; }
size_t strlcpy(char *d, const char *s, size_t n)
{
    size_t i = 0;
    if (n == 0)
        return strlen(s);
    while (s[i] && i + 1 < n) {
        d[i] = s[i];
        i++;
    }
    d[i] = 0;
    return i + strlen(s + i);
}
int timingsafe_bcmp(const void *a, const void *b, size_t n) { return memcmp(a, b, n); }

void delay(unsigned us) { pit_delay_us(us); }
int suser(void *p) { (void)p; return 0; }
int abs(int x) { return x < 0 ? -x : x; }
uint16_t swap16(uint16_t x) { return __builtin_bswap16(x); }
uint32_t swap32(uint32_t x) { return __builtin_bswap32(x); }
uint64_t swap64(uint64_t x) { return __builtin_bswap64(x); }
void rtm_80211info(struct ifnet *ifp, void *data)
{
    (void)ifp;
    (void)data;
}
void splassert(int i) { (void)i; }
int splnet(void) { return 0; }
void splx(int s) { (void)s; }

static uint32_t rnd_state = 0x12345678;
uint32_t arc4random(void)
{
    uint32_t lo, hi;
    __asm__ volatile("rdtsc" : "=a"(lo), "=d"(hi));
    rnd_state = rnd_state * 1664525u + 1013904223u + lo;
    return rnd_state;
}
void arc4random_buf(void *p, size_t n)
{
    uint8_t *b = p;
    for (size_t i = 0; i < n; i++)
        b[i] = (uint8_t)(arc4random() >> 16);
}
uint32_t arc4random_uniform(uint32_t up)
{
    return up ? arc4random() % up : 0;
}

void getmicrouptime(struct timeval *tv)
{
    uint64_t ns = timer_ns();
    tv->tv_sec = (time_t)(ns / 1000000000ull);
    tv->tv_usec = (long)((ns / 1000ull) % 1000000ull);
}
void getuptime(struct timeval *tv) { getmicrouptime(tv); }
int ratecheck(struct timeval *last, const struct timeval *minp)
{
    struct timeval now, diff;
    getmicrouptime(&now);
    timersub(&now, last, &diff);
    if (!timerisset(last) || timercmp(&diff, minp, >=)) {
        *last = now;
        return 1;
    }
    return 0;
}

/* ---- malloc arena (identity-mapped BSS) ---- */
#define ARENA (6 * 1024 * 1024)
static uint8_t arena[ARENA] __attribute__((aligned(4096)));
static size_t arena_off;

static void *arena_alloc(size_t n, int zero)
{
    n = (n + 15u) & ~15u;
    if (arena_off + n > sizeof arena)
        return NULL;
    void *p = arena + arena_off;
    arena_off += n;
    if (zero)
        memset(p, 0, n);
    return p;
}

void *malloc(size_t n, int type, int flags)
{
    (void)type;
    return arena_alloc(n, flags & M_ZERO);
}
void *mallocarray(size_t n, size_t sz, int type, int flags)
{
    if (sz && n > (size_t)-1 / sz)
        return NULL;
    return malloc(n * sz, type, flags);
}
void free(void *p, int type, size_t n)
{
    (void)p;
    (void)type;
    (void)n;
}

/* ---- mbufs ---- */
static void m_init(struct mbuf *m, int type, int flags)
{
    m->m_next = m->m_nextpkt = NULL;
    m->m_type = (short)type;
    m->m_flags = (u_short)flags;
    m->m_len = 0;
    if (flags & M_PKTHDR) {
        memset(&m->m_pkthdr, 0, sizeof m->m_pkthdr);
        m->m_data = m->m_pktdat;
    } else
        m->m_data = m->m_dat;
}

struct mbuf *m_get(int how, int type)
{
    (void)how;
    struct mbuf *m = malloc(MSIZE, M_DEVBUF, M_ZERO);
    if (m)
        m_init(m, type, 0);
    return m;
}
struct mbuf *m_gethdr(int how, int type)
{
    (void)how;
    struct mbuf *m = malloc(MSIZE, M_DEVBUF, M_ZERO);
    if (m)
        m_init(m, type, M_PKTHDR);
    return m;
}
struct mbuf *m_free(struct mbuf *m)
{
    struct mbuf *n = m ? m->m_next : NULL;
    return n;
}
struct mbuf *m_freem(struct mbuf *m)
{
    while (m)
        m = m_free(m);
    return NULL;
}
struct mbuf *m_clget(struct mbuf *m, int how, u_int len)
{
    (void)how;
    if (!m)
        return NULL;
    void *b = malloc(len, M_DEVBUF, M_ZERO);
    if (!b)
        return NULL;
    m->m_flags |= M_EXT | M_EXTWR;
    m->m_ext.ext_buf = b;
    m->m_ext.ext_size = len;
    m->m_data = b;
    return m;
}
void m_adj(struct mbuf *m, int len)
{
    if (!m)
        return;
    if (len >= 0) {
        m->m_data += len;
        m->m_len -= len;
    } else {
        m->m_len += len;
    }
    if (m->m_flags & M_PKTHDR)
        m->m_pkthdr.len -= (len < 0) ? -len : len;
}
int m_trailingspace(struct mbuf *m)
{
    if (m->m_flags & M_EXT)
        return (int)((m->m_ext.ext_buf + m->m_ext.ext_size) - (m->m_data + m->m_len));
    char *end = (m->m_flags & M_PKTHDR) ? m->m_pktdat + MHLEN : m->m_dat + MLEN;
    return (int)(end - (m->m_data + m->m_len));
}
int m_leadingspace(struct mbuf *m)
{
    char *start = (m->m_flags & M_EXT) ? m->m_ext.ext_buf :
                  (m->m_flags & M_PKTHDR) ? m->m_pktdat : m->m_dat;
    return (int)(m->m_data - start);
}
void m_align(struct mbuf *m, int len)
{
    int space = m_trailingspace(m) + m->m_len;
    if (space > len)
        m->m_data += (space - len);
}
struct mbuf *m_prepend(struct mbuf *m, int len, int how)
{
    if (!m)
        return NULL;
    if (m_leadingspace(m) >= len) {
        m->m_data -= len;
        m->m_len += len;
        if (m->m_flags & M_PKTHDR)
            m->m_pkthdr.len += len;
        return m;
    }
    struct mbuf *n = (m->m_flags & M_PKTHDR) ? m_gethdr(how, m->m_type) : m_get(how, m->m_type);
    if (!n)
        return NULL;
    if (len > MLEN && !m_clget(n, how, (u_int)len))
        return NULL;
    n->m_len = len;
    n->m_next = m;
    if (m->m_flags & M_PKTHDR) {
        n->m_flags |= M_PKTHDR;
        n->m_pkthdr = m->m_pkthdr;
        n->m_pkthdr.len += len;
        m->m_flags &= ~M_PKTHDR;
    }
    return n;
}
struct mbuf *m_pullup(struct mbuf *m, int len)
{
    if (!m || m->m_len >= len)
        return m;
    if (m_trailingspace(m) + m->m_len < len)
        return NULL;
    int need = len - m->m_len;
    if (!m->m_next || m->m_next->m_len < need)
        return NULL;
    memcpy(m->m_data + m->m_len, m->m_next->m_data, (size_t)need);
    m->m_len += need;
    m->m_next->m_data += need;
    m->m_next->m_len -= need;
    return m;
}
struct mbuf *m_copym(struct mbuf *m, int off, int len, int how)
{
    (void)off;
    struct mbuf *n = m_gethdr(how, MT_DATA);
    if (!n)
        return NULL;
    if (len > MHLEN && !m_clget(n, how, (u_int)len))
        return NULL;
    int left = len;
    caddr_t d = n->m_data;
    while (m && left > 0) {
        int c = m->m_len < left ? m->m_len : left;
        memcpy(d, m->m_data, (size_t)c);
        d += c;
        left -= c;
        m = m->m_next;
    }
    n->m_len = len - left;
    n->m_pkthdr.len = n->m_len;
    return n;
}
void m_copydata(struct mbuf *m, int off, int len, void *vp)
{
    char *d = vp;
    while (m && off >= m->m_len) {
        off -= m->m_len;
        m = m->m_next;
    }
    while (m && len > 0) {
        int c = m->m_len - off;
        if (c > len)
            c = len;
        memcpy(d, m->m_data + off, (size_t)c);
        d += c;
        len -= c;
        off = 0;
        m = m->m_next;
    }
}
int m_defrag(struct mbuf *m, int how)
{
    (void)how;
    return m ? 0 : ENOMEM;
}
struct mbuf *m_split(struct mbuf *m, int len, int how)
{
    (void)m;
    (void)len;
    (void)how;
    return NULL;
}
struct mbuf *m_dup_pkt(struct mbuf *m, unsigned int align, int how)
{
    (void)align;
    if (!m)
        return NULL;
    return m_copym(m, 0, m->m_pkthdr.len ? m->m_pkthdr.len : m->m_len, how);
}
int m_dup_pkthdr(struct mbuf *to, struct mbuf *from, int how)
{
    (void)how;
    if (!to || !from)
        return ENOBUFS;
    to->m_pkthdr = from->m_pkthdr;
    to->m_flags |= M_PKTHDR;
    return 0;
}
struct m_tag *m_tag_find(struct mbuf *m, int type, struct m_tag *start)
{
    (void)m;
    (void)type;
    (void)start;
    return NULL;
}
void ml_init(struct mbuf_list *ml) { ml->ml_head = ml->ml_tail = NULL; ml->ml_len = 0; }
void ml_enqueue(struct mbuf_list *ml, struct mbuf *m)
{
    m->m_nextpkt = NULL;
    if (ml->ml_tail)
        ml->ml_tail->m_nextpkt = m;
    else
        ml->ml_head = m;
    ml->ml_tail = m;
    ml->ml_len++;
}
struct mbuf *ml_dequeue(struct mbuf_list *ml)
{
    struct mbuf *m = ml->ml_head;
    if (!m)
        return NULL;
    ml->ml_head = m->m_nextpkt;
    if (!ml->ml_head)
        ml->ml_tail = NULL;
    m->m_nextpkt = NULL;
    ml->ml_len--;
    return m;
}
unsigned int ml_purge(struct mbuf_list *ml)
{
    unsigned int n = ml->ml_len;
    struct mbuf *m;
    while ((m = ml_dequeue(ml)))
        m_freem(m);
    return n;
}
void mq_init(struct mbuf_queue *mq, u_int maxlen, int ipl)
{
    (void)ipl;
    ml_init(&mq->mq_list);
    mq->mq_maxlen = maxlen;
    mq->mq_drops = 0;
}
int mq_enqueue(struct mbuf_queue *mq, struct mbuf *m)
{
    if (mq->mq_maxlen && mq->mq_list.ml_len >= mq->mq_maxlen) {
        mq->mq_drops++;
        return ENOBUFS;
    }
    ml_enqueue(&mq->mq_list, m);
    return 0;
}
struct mbuf *mq_dequeue(struct mbuf_queue *mq) { return ml_dequeue(&mq->mq_list); }
unsigned int mq_purge(struct mbuf_queue *mq) { return ml_purge(&mq->mq_list); }

struct mbuf *ifq_dequeue(struct ifqueue *q)
{
    struct mbuf *m = q->ifq_head;
    if (!m)
        return NULL;
    q->ifq_head = m->m_nextpkt;
    if (!q->ifq_head)
        q->ifq_tail = NULL;
    m->m_nextpkt = NULL;
    q->ifq_len--;
    return m;
}
int ifq_enqueue(struct ifqueue *q, struct mbuf *m)
{
    m->m_nextpkt = NULL;
    if (q->ifq_tail)
        q->ifq_tail->m_nextpkt = m;
    else
        q->ifq_head = m;
    q->ifq_tail = m;
    q->ifq_len++;
    return 0;
}
void ifq_init_maxlen(struct ifqueue *q, int maxlen)
{
    q->ifq_maxlen = maxlen;
}
void ifq_purge(struct ifqueue *q)
{
    struct mbuf *m;
    while ((m = ifq_dequeue(q)))
        m_freem(m);
}
void ifq_barrier(struct ifqueue *q) { (void)q; }
void KERNEL_LOCK(void) {}
void KERNEL_UNLOCK(void) {}
void intr_barrier(void *ih) { (void)ih; }
void if_detach(struct ifnet *ifp) { (void)ifp; }
struct mbuf *m_getptr(struct mbuf *m, int loc, int *off)
{
    while (m && loc >= m->m_len) {
        loc -= m->m_len;
        m = m->m_next;
    }
    if (off)
        *off = m ? loc : 0;
    return m;
}
uint16_t in_cksum(struct mbuf *m, int len)
{
    /* Used only for the jumbo checksum-offload fallback. Hardware
     * offload covers the normal path. */
    (void)m;
    (void)len;
    return 0;
}
void in_delayed_cksum(struct mbuf *m) { (void)m; }

/* ---- timeouts and tasks ---- */
static struct timeout *to_head;
void timeout_set(struct timeout *to, void (*fn)(void *), void *arg)
{
    to->to_func = fn;
    to->to_arg = arg;
    to->to_onqueue = 0;
    to->to_deadline = 0;
}
static int timeout_add(struct timeout *to, uint64_t ns)
{
    to->to_deadline = timer_ns() + ns;
    if (!to->to_onqueue) {
        to->to_next = to_head;
        to_head = to;
        to->to_onqueue = 1;
    }
    return 1;
}
int timeout_add_msec(struct timeout *to, int ms) { return timeout_add(to, (uint64_t)ms * 1000000ull); }
int timeout_add_usec(struct timeout *to, int us) { return timeout_add(to, (uint64_t)us * 1000ull); }
int timeout_add_sec(struct timeout *to, int s) { return timeout_add(to, (uint64_t)s * 1000000000ull); }
int timeout_del(struct timeout *to)
{
    struct timeout **pp = &to_head;
    while (*pp) {
        if (*pp == to) {
            *pp = to->to_next;
            to->to_onqueue = 0;
            return 1;
        }
        pp = &(*pp)->to_next;
    }
    return 0;
}
int timeout_pending(struct timeout *to) { return to->to_onqueue; }
int timeout_initialized(struct timeout *to) { return to->to_func != NULL; }

static struct task *tq[64];
static int tqn;
void task_set(struct task *t, void (*fn)(void *), void *arg)
{
    t->t_func = fn;
    t->t_arg = arg;
    t->t_pending = 0;
}
int task_add(struct taskq *q, struct task *t)
{
    (void)q;
    if (t->t_pending)
        return 0;
    if (tqn >= 64)
        return ENOMEM;
    t->t_pending = 1;
    tq[tqn++] = t;
    return 1;
}
int task_del(struct taskq *q, struct task *t)
{
    (void)q;
    t->t_pending = 0;
    return 0;
}
int task_pending(struct task *t) { return t->t_pending; }
struct taskq *taskq_create(const char *n, unsigned a, int b, unsigned c)
{
    (void)n;
    (void)a;
    (void)b;
    (void)c;
    static struct taskq dummy;
    return &dummy;
}
void taskq_barrier(struct taskq *q) { (void)q; }
void taskq_destroy(struct taskq *q) { (void)q; }

static void run_timeouts(void)
{
    uint64_t now = timer_ns();
    struct timeout **pp = &to_head;
    while (*pp) {
        struct timeout *to = *pp;
        if (to->to_deadline && now >= to->to_deadline) {
            *pp = to->to_next;
            to->to_onqueue = 0;
            if (to->to_func)
                to->to_func(to->to_arg);
        } else
            pp = &(*pp)->to_next;
    }
}
static void run_tasks(void)
{
    int i = 0;
    while (i < tqn) {
        struct task *t = tq[i++];
        if (t->t_pending && t->t_func) {
            t->t_pending = 0;
            t->t_func(t->t_arg);
        }
    }
    tqn = 0;
}

/* ---- interrupt poll / sleep ---- */
#define NIRQ 8
static struct {
    int (*fn)(void *);
    void *arg;
} irqs[NIRQ];
static int nirq;
static const void *sleep_id;
static int sleep_woke;

void obsd_set_irq(int (*fn)(void *), void *arg)
{
    int i;
    if (!fn)
        return;
    for (i = 0; i < nirq; i++) {
        if (irqs[i].fn == fn && irqs[i].arg == arg)
            return;
    }
    if (nirq >= NIRQ)
        return;
    irqs[nirq].fn = fn;
    irqs[nirq].arg = arg;
    nirq++;
}
static int in_poll;
void obsd_poll(void)
{
    int i;
    if (in_poll)
        return;
    in_poll = 1;
    for (i = 0; i < nirq; i++)
        irqs[i].fn(irqs[i].arg);
    run_timeouts();
    run_tasks();
    in_poll = 0;
}
int tsleep_nsec(const void *ident, int pri, const char *wmesg, uint64_t nsec)
{
    (void)pri;
    (void)wmesg;
    uint64_t start = timer_ns();
    sleep_id = ident;
    sleep_woke = 0;
    for (;;) {
        obsd_poll();
        if (sleep_woke)
            return 0;
        if (nsec != INFSLP && timer_ns() - start > nsec)
            return EWOULDBLOCK;
    }
}
void wakeup(const void *ident)
{
    if (ident == sleep_id)
        sleep_woke = 1;
}

/* ---- DMA (virt == phys, no IOMMU) ---- */
int bus_dmamap_create(bus_dma_tag_t t, bus_size_t size, int nseg, bus_size_t maxseg,
                      bus_size_t bound, int flags, bus_dmamap_t *mapp)
{
    (void)t;
    (void)nseg;
    (void)maxseg;
    (void)bound;
    (void)flags;
    bus_dmamap_t m = malloc(sizeof *m, M_DEVBUF, M_ZERO);
    if (!m)
        return ENOMEM;
    m->dm_mapsize = size;
    *mapp = m;
    return 0;
}
void bus_dmamap_destroy(bus_dma_tag_t t, bus_dmamap_t m) { (void)t; (void)m; }
int bus_dmamap_load(bus_dma_tag_t t, bus_dmamap_t m, void *buf, bus_size_t len, void *cb, int flags)
{
    (void)t;
    (void)cb;
    (void)flags;
    m->dm_nsegs = 1;
    m->dm_virt = buf;
    m->dm_segs[0].ds_addr = (bus_addr_t)(uintptr_t)buf;
    m->dm_segs[0].ds_len = len;
    m->dm_mapsize = len;
    return 0;
}
int bus_dmamap_load_mbuf(bus_dma_tag_t t, bus_dmamap_t m, void *mb, int flags)
{
    struct mbuf *bp = mb;
    return bus_dmamap_load(t, m, bp->m_data, (bus_size_t)bp->m_len, NULL, flags);
}
void bus_dmamap_unload(bus_dma_tag_t t, bus_dmamap_t m) { (void)t; m->dm_nsegs = 0; }
void bus_dmamap_sync(bus_dma_tag_t t, bus_dmamap_t m, bus_size_t off, bus_size_t len, int ops)
{
    (void)t;
    (void)m;
    (void)off;
    (void)len;
    (void)ops;
    __asm__ volatile("mfence" ::: "memory");
}
int bus_dmamem_alloc(bus_dma_tag_t t, bus_size_t size, bus_size_t align, bus_size_t bound,
                     bus_dma_segment_t *seg, int nseg, int *rseg, int flags)
{
    (void)t;
    (void)bound;
    (void)nseg;
    (void)flags;
    if (align < 16)
        align = 16;
    /* The boot page tables identity-map 0..12 GiB (2 MiB pages). The
     * arena is BSS inside that window, so the address programmed into
     * a device is the same bits as the pointer we dereference. A buffer
     * outside that window cannot be used for DMA. */
    uintptr_t raw = (uintptr_t)arena_alloc((size_t)size + align, 1);
    if (!raw)
        return ENOMEM;
    uintptr_t aligned = (raw + align - 1) & ~(align - 1);
    /* Pointers live in the low identity map (link address 1 MiB). The
     * alias at 0x8000000000 is a different virtual address for the same
     * pages; a buffer there would not be a legal DMA address. */
    if (aligned >= (12ull << 30))
        panic("DMA buffer is outside the identity map");
    seg->ds_addr = aligned;
    seg->ds_len = size;
    *rseg = 1;
    return 0;
}
void bus_dmamem_free(bus_dma_tag_t t, bus_dma_segment_t *seg, int n) { (void)t; (void)seg; (void)n; }
int bus_dmamem_map(bus_dma_tag_t t, bus_dma_segment_t *seg, int n, size_t size, caddr_t *va, int flags)
{
    (void)t;
    (void)n;
    (void)size;
    (void)flags;
    *va = (caddr_t)(uintptr_t)seg->ds_addr;
    return 0;
}
void bus_dmamem_unmap(bus_dma_tag_t t, void *va, size_t size) { (void)t; (void)va; (void)size; }

/* ---- PCI ---- */
static uint32_t cfg_addr(pcitag_t tag, int reg)
{
    return 0x80000000u | tag | ((uint32_t)reg & 0xfcu);
}
static void outl(uint16_t p, uint32_t v) { __asm__ volatile("outl %0, %1" :: "a"(v), "Nd"(p)); }
static uint32_t inl(uint16_t p)
{
    uint32_t v;
    __asm__ volatile("inl %1, %0" : "=a"(v) : "Nd"(p));
    return v;
}
pcireg_t pci_conf_read(pci_chipset_tag_t pc, pcitag_t tag, int reg)
{
    (void)pc;
    outl(0xCF8, cfg_addr(tag, reg));
    return inl(0xCFC);
}
void pci_conf_write(pci_chipset_tag_t pc, pcitag_t tag, int reg, pcireg_t val)
{
    (void)pc;
    outl(0xCF8, cfg_addr(tag, reg));
    outl(0xCFC, val);
}
int pci_get_capability(pci_chipset_tag_t pc, pcitag_t tag, int capid, int *off, pcireg_t *val)
{
    pcireg_t st = pci_conf_read(pc, tag, 0x04);
    if ((st & 0x00100000u) == 0)
        return 0;
    int ptr = pci_conf_read(pc, tag, 0x34) & 0xff;
    for (int i = 0; i < 32 && ptr; i++) {
        pcireg_t cap = pci_conf_read(pc, tag, ptr);
        if ((int)(cap & 0xff) == capid) {
            if (off)
                *off = ptr;
            if (val)
                *val = cap;
            return 1;
        }
        ptr = (cap >> 8) & 0xff;
    }
    return 0;
}
pcireg_t pci_mapreg_type(pci_chipset_tag_t pc, pcitag_t tag, int reg)
{
    return pci_conf_read(pc, tag, reg) & 0xf;
}
void obsd_mark_uncached(uint64_t base, uint64_t len)
{
    extern uint64_t pd_tables[];
    uint64_t end = base + (len ? len : 0x1000);
    uint64_t page;
    if (base < 0xC0000000ull || base >= (12ull << 30))
        return;
    for (page = base & ~0x1fffffull; page < end && page < (12ull << 30); page += 0x200000ull)
        pd_tables[page >> 21] = (page & ~0xfffull) | 0x9Bull;
    uint64_t cr3;
    __asm__ volatile("mov %%cr3, %0" : "=r"(cr3));
    __asm__ volatile("mov %0, %%cr3" :: "r"(cr3) : "memory");
}

int pci_mapreg_map(struct pci_attach_args *pa, int reg, pcireg_t type, int flags,
                   bus_space_tag_t *tag, bus_space_handle_t *handle, bus_addr_t *addr,
                   bus_size_t *size, bus_size_t maxsz)
{
    (void)type;
    (void)flags;
    (void)maxsz;
    pcireg_t bar = pci_conf_read(pa->pa_pc, pa->pa_tag, reg);
    if (bar & 1)
        return EINVAL;
    uint64_t base = (uint64_t)(bar & ~0xfu);
    if ((bar & 0x6) == 0x4) {
        pcireg_t hi = pci_conf_read(pa->pa_pc, pa->pa_tag, reg + 4);
        base |= (uint64_t)hi << 32;
    }
    if (base >= (12ull << 30))
        panic("PCI BAR is outside the 12 GiB identity map");
    pci_conf_write(pa->pa_pc, pa->pa_tag, reg, 0xffffffffu);
    pcireg_t mask = pci_conf_read(pa->pa_pc, pa->pa_tag, reg);
    pci_conf_write(pa->pa_pc, pa->pa_tag, reg, bar);
    bus_size_t sz = (~(uint64_t)(mask & ~0xfu)) + 1;
    pcireg_t cmd = pci_conf_read(pa->pa_pc, pa->pa_tag, 0x04);
    pci_conf_write(pa->pa_pc, pa->pa_tag, 0x04, cmd | 0x6);
    if (tag)
        *tag = NULL;
    if (handle)
        *handle = (bus_space_handle_t)(uintptr_t)base;
    if (addr)
        *addr = base;
    if (size)
        *size = sz ? sz : 0x1000;
    /* Device registers must not sit in a write-back 2 MiB page. The
     * framebuffer stays write-back; only the pages this BAR covers
     * become uncacheable. pd_tables is shared by both identity maps. */
    if (base >= 0xC0000000ull) {
        extern uint64_t pd_tables[];
        uint64_t end = base + (sz ? sz : 0x1000);
        uint64_t page;
        for (page = base & ~0x1fffffull; page < end && page < (12ull << 30); page += 0x200000ull)
            pd_tables[page >> 21] = (page & ~0xfffull) | 0x9Bull;
        uint64_t cr3;
        __asm__ volatile("mov %%cr3, %0" : "=r"(cr3));
        __asm__ volatile("mov %0, %%cr3" :: "r"(cr3) : "memory");
    }
    return 0;
}
int pci_intr_map_msix(struct pci_attach_args *pa, int vec, pci_intr_handle_t *ih)
{
    (void)pa;
    (void)vec;
    (void)ih;
    return ENODEV;
}
int pci_intr_map_msi(struct pci_attach_args *pa, pci_intr_handle_t *ih)
{
    (void)pa;
    (void)ih;
    return ENODEV;
}
int pci_intr_map(struct pci_attach_args *pa, pci_intr_handle_t *ih)
{
    *ih = pa;
    return 0;
}
const char *pci_intr_string(pci_chipset_tag_t pc, pci_intr_handle_t ih)
{
    (void)pc;
    (void)ih;
    return "poll";
}
void *pci_intr_establish(pci_chipset_tag_t pc, pci_intr_handle_t ih, int ipl,
                         int (*fn)(void *), void *arg, const char *name)
{
    (void)pc;
    (void)ih;
    (void)ipl;
    (void)name;
    obsd_set_irq(fn, arg);
    return fn;
}
int pci_matchbyid(struct pci_attach_args *pa, const struct pci_matchid *ids, int n)
{
    uint16_t ven = (uint16_t)pa->pa_id;
    uint16_t dev = (uint16_t)(pa->pa_id >> 16);
    for (int i = 0; i < n; i++) {
        if (ids[i].pm_vid == ven && ids[i].pm_pid == dev)
            return 1;
    }
    return 0;
}

/* ---- firmware modules ---- */
struct mb_mod {
    uint32_t start, end, cmdline, pad;
};
int loadfirmware(const char *name, uint8_t **data, size_t *len)
{
    if (g_mb_magic != 0x2BADB002u || !g_mb_info)
        return ENOENT;
    uint8_t *info = (uint8_t *)(uintptr_t)g_mb_info;
    uint32_t flags = *(uint32_t *)info;
    if ((flags & 0x8u) == 0)
        return ENOENT;
    uint32_t count = *(uint32_t *)(info + 20);
    struct mb_mod *mods = (struct mb_mod *)(uintptr_t)(*(uint32_t *)(info + 24));
    for (uint32_t i = 0; i < count; i++) {
        const char *cmd = (const char *)(uintptr_t)mods[i].cmdline;
        int match = 0;
        if (cmd && name && fw_strstr(cmd, name))
            match = 1;
        if (!match && name && fw_strstr(name, "9260") && cmd && fw_strstr(cmd, "9260"))
            match = 1;
        if (!match && name && cmd && fw_strstr(name, "43340") && fw_strstr(cmd, "43340") &&
            ((fw_strstr(name, ".txt") && fw_strstr(cmd, ".txt")) ||
             (fw_strstr(name, ".bin") && fw_strstr(cmd, ".bin"))))
            match = 1;
        if (!match)
            continue;
        *data = (uint8_t *)(uintptr_t)mods[i].start;
        *len = (size_t)(mods[i].end - mods[i].start);
        return 0;
    }
    return ENOENT;
}

/* ---- ifnet helpers ---- */
char *ether_sprintf(const uint8_t *ap)
{
    static char buf[18];
    static const char H[] = "0123456789abcdef";
    int n = 0;
    for (int i = 0; i < 6; i++) {
        buf[n++] = H[ap[i] >> 4];
        buf[n++] = H[ap[i] & 0xf];
        if (i != 5)
            buf[n++] = ':';
    }
    buf[n] = 0;
    return buf;
}
void if_attach(struct ifnet *ifp)
{
    if (ifp->if_xname[0] == 0)
        strlcpy(ifp->if_xname, "iwm0", sizeof ifp->if_xname);
    ifp->if_rcv.ifiq_if = ifp;
    ifp->if_snd.ifq_if = ifp;
}
int if_setlladdr(struct ifnet *ifp, const uint8_t *lladdr)
{
    struct arpcom *ac = (struct arpcom *)ifp;
    memcpy(ac->ac_enaddr, lladdr, 6);
    return 0;
}
void if_deactivate(struct ifnet *ifp) { ifp->if_flags &= ~IFF_RUNNING; }
void wifi_netif_link(struct ifnet *ifp, int up);
void if_link_state_change(struct ifnet *ifp)
{
    wifi_netif_link(ifp, LINK_STATE_IS_UP(ifp->if_link_state));
}
int if_addgroup(struct ifnet *ifp, const char *g)
{
    (void)ifp;
    (void)g;
    return 0;
}
void if_start(struct ifnet *ifp)
{
    if (ifp->if_start)
        ifp->if_start(ifp);
}
int if_enqueue(struct ifnet *ifp, struct mbuf *m) { return ifq_enqueue(&ifp->if_snd, m); }

static void (*lwip_rx)(struct ifnet *, struct mbuf *);
void obsd_set_rx(void (*fn)(struct ifnet *, struct mbuf *)) { lwip_rx = fn; }
void if_input(struct ifnet *ifp, struct mbuf_list *ml)
{
    struct mbuf *m;
    while ((m = ml_dequeue(ml))) {
        if (lwip_rx)
            lwip_rx(ifp, m);
        else
            m_freem(m);
    }
}
int ifiq_input(struct ifiqueue *q, struct mbuf_list *ml)
{
    if_input(q ? q->ifiq_if : NULL, ml);
    return 0;
}
void if_rxr_init(struct if_rxring *r, unsigned lwm, unsigned hi)
{
    (void)lwm;
    r->rxr_limit = hi;
    r->rxr_inuse = 0;
}
unsigned if_rxr_get(struct if_rxring *r, unsigned max)
{
    unsigned room = r->rxr_limit - r->rxr_inuse;
    if (room > max)
        room = max;
    r->rxr_inuse += room;
    return room;
}
void if_rxr_put(struct if_rxring *r, unsigned n)
{
    if (n > r->rxr_inuse)
        r->rxr_inuse = 0;
    else
        r->rxr_inuse -= n;
}
int if_rxr_inuse(struct if_rxring *r) { return (int)r->rxr_inuse; }
void if_rxr_livelocked(struct if_rxring *r) { (void)r; }
int if_rxr_ioctl(struct if_rxrinfo *info, void *unused, unsigned maxlen, struct if_rxring *r)
{
    (void)info;
    (void)unused;
    (void)maxlen;
    (void)r;
    return ENOTTY;
}
void ifq_restart(struct ifqueue *q)
{
    struct ifnet *ifp = q ? q->ifq_if : NULL;
    if (ifp && ifp->if_qstart)
        ifp->if_qstart(ifp);
}
void ifq_serialize(struct ifqueue *q, struct task *t)
{
    (void)q;
    if (t && t->t_func)
        t->t_func(t->t_arg);
}
void mii_attach(struct device *dev, struct mii_data *mii, uint32_t cap, int phy, int off, int flags)
{
    (void)dev;
    (void)mii;
    (void)cap;
    (void)phy;
    (void)off;
    (void)flags;
}
void mii_detach(struct mii_data *mii, int phy, int off)
{
    (void)mii;
    (void)phy;
    (void)off;
}
void mii_down(struct mii_data *mii) { (void)mii; }
void mii_pollstat(struct mii_data *mii) { (void)mii; }
void mii_tick(struct mii_data *mii)
{
    int bmsr;
    if (!mii || !mii->mii_readreg || !mii->mii_ifp || !mii->mii_ifp->if_softc)
        return;
    /* BMSR link bit is latched low; read it twice. */
    bmsr = mii->mii_readreg((struct device *)mii->mii_ifp->if_softc, 0, MII_BMSR);
    bmsr = mii->mii_readreg((struct device *)mii->mii_ifp->if_softc, 0, MII_BMSR);
    if (bmsr & BMSR_LINK) {
        mii->mii_media_status = IFM_ACTIVE | IFM_AVALID;
        mii->mii_media_active = IFM_ETHER | IFM_1000_T;
    } else {
        mii->mii_media_status = IFM_AVALID;
        mii->mii_media_active = IFM_ETHER | IFM_NONE;
    }
}
int mii_mediachg(struct mii_data *mii)
{
    (void)mii;
    return 0;
}
uint32_t ether_crc32_be(const uint8_t *buf, size_t len)
{
    uint32_t crc = 0xffffffffu;
    size_t i;
    int b;
    for (i = 0; i < len; i++) {
        crc ^= (uint32_t)buf[i] << 24;
        for (b = 0; b < 8; b++)
            crc = (crc & 0x80000000u) ? (crc << 1) ^ 0x04c11db7u : crc << 1;
    }
    return crc;
}
void pci_set_powerstate(pci_chipset_tag_t pc, pcitag_t tag, int state)
{
    (void)pc;
    (void)tag;
    (void)state;
}
void pci_intr_disestablish(pci_chipset_tag_t pc, void *ih)
{
    (void)pc;
    (void)ih;
}
void bus_space_unmap(bus_space_tag_t t, bus_space_handle_t h, bus_size_t sz)
{
    (void)t;
    (void)h;
    (void)sz;
}
int ether_output(struct ifnet *ifp, struct mbuf *m, struct sockaddr *dst, struct rtentry *rt)
{
    (void)dst;
    (void)rt;
    ifq_enqueue(&ifp->if_snd, m);
    if (ifp->if_start)
        ifp->if_start(ifp);
    else if (ifp->if_qstart)
        ifp->if_qstart(ifp);
    return 0;
}
void ether_ifattach(struct ifnet *ifp) { if_attach(ifp); }
void ether_ifdetach(struct ifnet *ifp) { (void)ifp; }
int ether_ioctl(struct ifnet *ifp, struct arpcom *ac, unsigned long cmd, caddr_t data)
{
    (void)ifp;
    (void)ac;
    (void)cmd;
    (void)data;
    return 0;
}
int ether_addmulti(struct ifnet *ifp, struct sockaddr *sa)
{
    (void)ifp;
    (void)sa;
    return 0;
}
int ether_delmulti(struct ifnet *ifp, struct sockaddr *sa)
{
    (void)ifp;
    (void)sa;
    return 0;
}
uint32_t ether_crc32_le_update(uint32_t crc, const uint8_t *buf, size_t len)
{
    crc = ~crc;
    for (size_t i = 0; i < len; i++) {
        crc ^= buf[i];
        for (int b = 0; b < 8; b++)
            crc = (crc >> 1) ^ (0xedb88320u & (uint32_t)-(int)(crc & 1));
    }
    return ~crc;
}

void ifmedia_init(struct ifmedia *ifm, int mask, int (*change)(struct ifnet *), void (*status)(struct ifnet *, struct ifmediareq *))
{
    (void)change;
    (void)status;
    ifm->ifm_mask = mask;
    ifm->ifm_list = NULL;
}
void ifmedia_add(struct ifmedia *ifm, int media, int data, void *aux)
{
    (void)aux;
    struct ifmedia_entry *e = malloc(sizeof *e, M_DEVBUF, M_ZERO);
    if (!e)
        return;
    e->ifm_media = media;
    e->ifm_data = data;
    e->ifm_next = ifm->ifm_list;
    ifm->ifm_list = e;
}
void ifmedia_set(struct ifmedia *ifm, int media)
{
    for (struct ifmedia_entry *e = ifm->ifm_list; e; e = e->ifm_next) {
        if (e->ifm_media == media) {
            ifm->ifm_cur = e;
            ifm->ifm_media = media;
            return;
        }
    }
}
void ifmedia_delete_instance(struct ifmedia *ifm, int inst)
{
    (void)ifm;
    (void)inst;
}
int ifmedia_ioctl(struct ifnet *ifp, struct ifreq *ifr, struct ifmedia *ifm, unsigned long cmd)
{
    (void)ifp;
    (void)ifr;
    (void)ifm;
    (void)cmd;
    return 0;
}

/* strstr for the firmware module match. glue.c does not provide it. */
static char *fw_strstr(const char *h, const char *n)
{
    if (!n || !*n)
        return (char *)h;
    for (; *h; h++) {
        const char *a = h, *b = n;
        while (*a && *b && *a == *b) {
            a++;
            b++;
        }
        if (!*b)
            return (char *)h;
    }
    return NULL;
}
