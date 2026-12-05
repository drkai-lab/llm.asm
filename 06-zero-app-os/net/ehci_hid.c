/* Minimal EHCI HID boot keyboard. The Mid 2012 MacBook Air has no xHCI;
 * the internal keyboard is USB on the Panther Point EHCI controller.
 * Root-port high-speed boot keyboards are polled here. A full-speed device
 * behind the internal high-speed hub needs split transactions, which this
 * file does not issue. */
#include <stdint.h>
#include <stddef.h>

extern int printf(const char *, ...);
extern void delay(unsigned us);
extern uint32_t pci_cfg_read(uint32_t, uint32_t, uint32_t, uint32_t);
extern void obsd_mark_uncached(uint64_t base, uint64_t len);

struct qtd {
    uint32_t next, alt, token, buf[5];
} __attribute__((aligned(32)));
struct qh {
    uint32_t link, ep, cap, cur;
    uint32_t next, alt, token, buf[5];
} __attribute__((aligned(64)));

static struct qh qh __attribute__((aligned(64)));
static struct qtd td[3] __attribute__((aligned(32)));
static uint8_t setup[8] __attribute__((aligned(16)));
static uint8_t data[64] __attribute__((aligned(16)));
static uint8_t report[8] __attribute__((aligned(16)));
static uint8_t prev[8];
static volatile uint32_t *op;
static int kbd_addr, kbd_ep, kbd_mps;
static uint8_t keys[64];
static int khead, ktail;
static const uint8_t set1[128] = {
    0,0,0,0,0x1E,0x30,0x2E,0x20,0x12,0x21,0x22,0x23,0x17,0x24,0x25,0x26,
    0x32,0x31,0x18,0x19,0x10,0x13,0x1F,0x14,0x16,0x2F,0x11,0x2D,0x15,0x2C,0x02,0x03,
    0x04,0x05,0x06,0x07,0x08,0x09,0x0A,0x0B,0x1C,0x01,0x0E,0x0F,0x39,0x0C,0x0D,0x1A,
    0x1B,0x2B,0x2B,0x27,0x28,0x29,0x33,0x34,0x35,0x3A,0x3B,0x3C,0x3D,0x3E,0x3F,0x40,
    0x41,0x42,0x43,0x44,0x57,0x58,0,0x46,0,0xD2,0xC7,0xC9,0xD3,0xCF,0xD1,0xCD,
    0xCB,0xD0,0xC8,0x45,0xB5,0x37,0x4A,0x4E,0x9C,0x4F,0x50,0x51,0x4B,0x4C,0x4D,0x47,
    0x48,0x49,0x52,0x53,0x56,0xDD
};

static uint32_t phys(void *p) { return (uint32_t)(uintptr_t)p; }

static void cfg_write(uint32_t bus, uint32_t dev, uint32_t fn, uint32_t off, uint32_t v)
{
    uint32_t a = 0x80000000u | (bus << 16) | (dev << 11) | (fn << 8) | (off & 0xfc);
    __asm__ volatile("outl %0, %1" :: "a"(a), "Nd"((uint16_t)0xCF8));
    __asm__ volatile("outl %0, %1" :: "a"(v), "Nd"((uint16_t)0xCFC));
}

static uint32_t rd(uint32_t o) { return *(volatile uint32_t *)((uint8_t *)op + o); }
static void wr(uint32_t o, uint32_t v) { *(volatile uint32_t *)((uint8_t *)op + o) = v; }

static int wait_td(struct qtd *t)
{
    for (int i = 0; i < 2000; i++) {
        uint32_t tok = t->token;
        if ((tok & (1u << 7)) == 0)
            return (tok & (1u << 6)) ? -1 : 0;
        delay(50);
    }
    return -1;
}

static void async_off(void)
{
    wr(0x00, rd(0x00) & ~(1u << 5));
    for (int i = 0; i < 1000 && (rd(0x04) & (1u << 15)); i++)
        delay(10);
}

static int control(int addr, int mps, uint8_t *req, void *payload, int len, int din)
{
    uint32_t link = phys(&qh) | 2u;
    async_off();
    qh.link = link;
    qh.ep = (uint32_t)addr | (2u << 12) | (1u << 15) | ((uint32_t)mps << 16);
    qh.cap = 0x40000000u;
    qh.cur = 0;
    qh.next = phys(&td[0]);
    qh.alt = 1;
    qh.token = 0;
    for (int i = 0; i < 5; i++)
        qh.buf[i] = 0;
    for (int i = 0; i < 8; i++)
        setup[i] = req[i];
    td[0].next = phys(&td[1]);
    td[0].alt = 1;
    td[0].token = (8u << 16) | (3u << 10) | (2u << 8) | (1u << 7);
    td[0].buf[0] = phys(setup);
    if (len > 0) {
        td[1].next = phys(&td[2]);
        td[1].alt = 1;
        td[1].token = ((uint32_t)len << 16) | (3u << 10) | ((din ? 1u : 0u) << 8) | (1u << 7);
        td[1].buf[0] = phys(payload);
        td[2].next = 1;
        td[2].alt = 1;
        td[2].token = (3u << 10) | ((din ? 0u : 1u) << 8) | (1u << 7);
        td[2].buf[0] = 0;
    } else {
        td[0].next = phys(&td[2]);
        td[2].next = 1;
        td[2].alt = 1;
        td[2].token = (3u << 10) | (1u << 8) | (1u << 7);
        td[2].buf[0] = 0;
    }
    wr(0x18, phys(&qh));
    wr(0x00, rd(0x00) | 1u | (1u << 5));
    return wait_td(&td[2]);
}

static int set_addr(int addr)
{
    uint8_t req[8] = {0x00, 0x05, (uint8_t)addr, 0, 0, 0, 0, 0};
    return control(0, 8, req, NULL, 0, 0);
}

static int get_dev(int addr, int mps, uint8_t *buf)
{
    uint8_t req[8] = {0x80, 0x06, 0x00, 0x01, 0, 0, 18, 0};
    return control(addr, mps, req, buf, 18, 1);
}

static int set_cfg(int addr, int mps, int cfg)
{
    uint8_t req[8] = {0x00, 0x09, (uint8_t)cfg, 0, 0, 0, 0, 0};
    return control(addr, mps, req, NULL, 0, 0);
}

static int get_cfg(int addr, int mps, uint8_t *buf, int len)
{
    uint8_t req[8] = {0x80, 0x06, 0x00, 0x02, 0, 0, (uint8_t)len, (uint8_t)(len >> 8)};
    return control(addr, mps, req, buf, len, 1);
}

static int set_protocol(int addr, int mps)
{
    uint8_t req[8] = {0x21, 0x0b, 0, 0, 0, 0, 0, 0};
    return control(addr, mps, req, NULL, 0, 0);
}

static void push_code(uint8_t c)
{
    int n = (khead + 1) & 63;
    if (n == ktail)
        return;
    keys[khead] = c;
    khead = n;
}

static void push_usage(int usage, int make)
{
    if (usage <= 0 || usage >= 128)
        return;
    uint8_t c = set1[usage];
    if (!c)
        return;
    if (c & 0x80) {
        push_code(0xE0);
        c &= 0x7f;
    }
    if (!make)
        c |= 0x80;
    push_code(c);
}

static void note_report(const uint8_t *r)
{
    static const uint8_t mods[8] = {0x1D, 0x2A, 0x38, 0, 0x1D, 0x36, 0x38, 0};
    static const uint8_t mode0[8] = {0, 0, 0, 1, 1, 0, 1, 1};
    for (int b = 0; b < 8; b++) {
        int was = prev[0] & (1 << b);
        int now = r[0] & (1 << b);
        if (was == now || !mods[b])
            continue;
        if (mode0[b])
            push_code(0xE0);
        push_code(now ? mods[b] : (uint8_t)(mods[b] | 0x80));
    }
    for (int i = 2; i < 8; i++) {
        int u = prev[i];
        int still = 0;
        if (!u)
            continue;
        for (int j = 2; j < 8; j++)
            if (r[j] == u)
                still = 1;
        if (!still)
            push_usage(u, 0);
    }
    for (int i = 2; i < 8; i++) {
        int u = r[i];
        int was = 0;
        if (!u)
            continue;
        for (int j = 2; j < 8; j++)
            if (prev[j] == u)
                was = 1;
        if (!was)
            push_usage(u, 1);
    }
    for (int i = 0; i < 8; i++)
        prev[i] = r[i];
}

static int interrupt_once(void)
{
    async_off();
    qh.link = phys(&qh) | 2u;
    qh.ep = (uint32_t)kbd_addr | ((uint32_t)kbd_ep << 8) | (2u << 12) |
            (1u << 15) | ((uint32_t)kbd_mps << 16);
    qh.cap = 0x40000000u;
    qh.cur = 0;
    qh.next = phys(&td[0]);
    qh.alt = 1;
    qh.token = 0;
    td[0].next = 1;
    td[0].alt = 1;
    td[0].token = (8u << 16) | (3u << 10) | (1u << 8) | (1u << 7);
    td[0].buf[0] = phys(report);
    wr(0x18, phys(&qh));
    wr(0x00, rd(0x00) | 1u | (1u << 5));
    if (wait_td(&td[0]) != 0)
        return -1;
    note_report(report);
    return 0;
}

static int claim_keyboard(int addr, int mps)
{
    if (get_dev(addr, mps, data) != 0)
        return -1;
    int dmp = data[7] ? data[7] : 8;
    if (get_cfg(addr, dmp, data, 64) != 0)
        return -1;
    int off = 0;
    int boot = 0, ep = 0, eps = 8;
    while (off + 2 < 64 && off + data[off] <= 64 && data[off]) {
        if (data[off + 1] == 4 && data[off] >= 9 &&
            data[off + 5] == 3 && data[off + 6] == 1 && data[off + 7] == 1)
            boot = 1;
        if (boot && data[off + 1] == 5 && data[off] >= 7 && (data[off + 2] & 0x80) &&
            (data[off + 3] & 3) == 3) {
            ep = data[off + 2] & 0x0f;
            eps = data[off + 4] ? data[off + 4] : 8;
            break;
        }
        off += data[off];
    }
    if (!ep)
        return -1;
    if (set_cfg(addr, dmp, 1) != 0)
        return -1;
    set_protocol(addr, dmp);
    kbd_addr = addr;
    kbd_ep = ep;
    kbd_mps = eps > 8 ? 8 : eps;
    printf("[ehci] boot keyboard addr %d ep %d\n", addr, ep);
    return 0;
}

static int port_reset(int port)
{
    uint32_t sc = rd(0x44 + (uint32_t)port * 4);
    if ((sc & 1) == 0)
        return -1;
    wr(0x44 + (uint32_t)port * 4, (sc & ~0x4u) | (1u << 8) | (1u << 12));
    delay(50000);
    sc = rd(0x44 + (uint32_t)port * 4);
    wr(0x44 + (uint32_t)port * 4, sc & ~(1u << 8));
    delay(20000);
    sc = rd(0x44 + (uint32_t)port * 4);
    if ((sc & 4) == 0)
        return -1;
    return 0;
}

void ehci_hid_init(void)
{
    for (uint32_t bus = 0; bus < 8 && !op; bus++) {
        for (uint32_t dev = 0; dev < 32 && !op; dev++) {
            uint32_t id0 = pci_cfg_read(bus, dev, 0, 0);
            if ((id0 & 0xffff) == 0xffff)
                continue;
            uint8_t ht = (uint8_t)(pci_cfg_read(bus, dev, 0, 0x0c) >> 16);
            int nf = (ht & 0x80) ? 8 : 1;
            for (uint32_t fn = 0; fn < (uint32_t)nf && !op; fn++) {
                uint32_t cls = pci_cfg_read(bus, dev, fn, 8);
                uint32_t bar, cmd;
                uint64_t base;
                uint8_t *regs;
                int nports;
                if (((cls >> 8) & 0xffffff) != 0x0C0320)
                    continue;
                bar = pci_cfg_read(bus, dev, fn, 0x10);
                if (bar & 1)
                    continue;
                base = bar & ~0xfu;
                if ((bar & 6) == 4)
                    base |= (uint64_t)pci_cfg_read(bus, dev, fn, 0x14) << 32;
                if (base == 0 || base >= (12ull << 30))
                    continue;
                cmd = pci_cfg_read(bus, dev, fn, 4);
                cfg_write(bus, dev, fn, 4, cmd | 0x06);
                obsd_mark_uncached(base, 0x1000);
                regs = (uint8_t *)(uintptr_t)base;
                op = (volatile uint32_t *)(regs + regs[0]);
                wr(0x00, 2);
                for (int i = 0; i < 100 && (rd(0x00) & 2); i++)
                    delay(1000);
                wr(0x40, 1);
                wr(0x00, 1);
                nports = (int)(*(volatile uint32_t *)(regs + 4) & 0xf);
                if (nports > 8)
                    nports = 8;
                printf("[ehci] %x:%x at %u:%u.%u ports %d\n",
                       (unsigned long)(id0 & 0xffff), (unsigned long)(id0 >> 16),
                       bus, dev, fn, nports);
                for (int p = 0; p < nports && !kbd_addr; p++) {
                    if (port_reset(p) != 0)
                        continue;
                    if (set_addr(1) != 0)
                        continue;
                    delay(20000);
                    if (claim_keyboard(1, 8) == 0)
                        break;
                    kbd_addr = 0;
                }
            }
        }
    }
    if (!kbd_addr)
        printf("[ehci] no high-speed boot keyboard on a root port\n");
}

int ehci_kbd_byte(void)
{
    if (kbd_addr && khead == ktail)
        interrupt_once();
    if (khead == ktail)
        return -1;
    uint8_t c = keys[ktail];
    ktail = (ktail + 1) & 63;
    return c;
}
