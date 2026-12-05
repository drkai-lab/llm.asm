/* Host side of managarm lai. Identity-mapped tables, polled I/O, one thread. */
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <acpispec/tables.h>
#include <lai/host.h>

extern uint64_t g_acpi_rsdp;
extern int printf(const char *, ...);
extern void pit_delay_us(unsigned n);
extern uint64_t timer_ns(void);

static uint8_t heap[2 * 1024 * 1024];
static size_t heap_used;

void *laihost_malloc(size_t n)
{
    n = (n + 15u) & ~15u;
    if (heap_used + n > sizeof heap)
        return NULL;
    void *p = heap + heap_used;
    heap_used += n;
    return p;
}

void *laihost_realloc(void *p, size_t newsize, size_t oldsize)
{
    void *n = laihost_malloc(newsize);
    if (!n)
        return NULL;
    if (p && oldsize)
        memcpy(n, p, oldsize < newsize ? oldsize : newsize);
    return n;
}

void laihost_free(void *p, size_t n)
{
    (void)p;
    (void)n;
}

void laihost_log(int level, const char *msg)
{
    printf("[lai] %d %s\n", level, msg ? msg : "");
}

void laihost_panic(const char *msg)
{
    printf("[lai] panic: %s\n", msg ? msg : "");
    for (;;)
        __asm__ volatile("hlt");
}

static int sig4(const void *p, const char *sig)
{
    return p && memcmp(p, sig, 4) == 0;
}

static void *phys(uint64_t a)
{
    if (!a || a >= (12ull << 30))
        return NULL;
    return (void *)(uintptr_t)a;
}

void *laihost_scan(const char *sig, size_t index)
{
    acpi_xsdp_t *rsdp = phys(g_acpi_rsdp);
    if (!rsdp || !sig || memcmp(rsdp->signature, "RSD PTR ", 8) != 0)
        return NULL;
    if (memcmp(sig, "DSDT", 4) == 0) {
        acpi_fadt_t *fadt = laihost_scan("FACP", 0);
        void *dsdt;
        if (!fadt)
            return NULL;
        /* x_dsdt exists only on a long enough FADT. A short table's
         * tail is not a pointer. */
        if (fadt->header.length >= 148 && fadt->x_dsdt) {
            dsdt = phys(fadt->x_dsdt);
            if (sig4(dsdt, "DSDT"))
                return dsdt;
        }
        dsdt = phys(fadt->dsdt);
        return sig4(dsdt, "DSDT") ? dsdt : NULL;
    }
    uint64_t ents[48];
    int nent = 0;
    if (rsdp->revision && rsdp->xsdt) {
        acpi_xsdt_t *xs = phys(rsdp->xsdt);
        if (!xs)
            return NULL;
        nent = (int)((xs->header.length - sizeof xs->header) / 8);
        if (nent > 48)
            nent = 48;
        for (int i = 0; i < nent; i++)
            ents[i] = xs->tables[i];
    } else if (rsdp->rsdt) {
        acpi_rsdt_t *rs = phys(rsdp->rsdt);
        if (!rs)
            return NULL;
        nent = (int)((rs->header.length - sizeof rs->header) / 4);
        if (nent > 48)
            nent = 48;
        for (int i = 0; i < nent; i++)
            ents[i] = rs->tables[i];
    }
    size_t seen = 0;
    for (int i = 0; i < nent; i++) {
        acpi_header_t *h = phys(ents[i]);
        if (!sig4(h, sig))
            continue;
        if (seen == index)
            return h;
        seen++;
    }
    return NULL;
}

void *laihost_map(size_t phys_addr, size_t count)
{
    (void)count;
    return phys(phys_addr);
}

void laihost_unmap(void *p, size_t count)
{
    (void)p;
    (void)count;
}

static inline void outb(uint16_t p, uint8_t v) { __asm__ volatile("outb %0, %1" :: "a"(v), "Nd"(p)); }
static inline void outw(uint16_t p, uint16_t v) { __asm__ volatile("outw %0, %1" :: "a"(v), "Nd"(p)); }
static inline void outl(uint16_t p, uint32_t v) { __asm__ volatile("outl %0, %1" :: "a"(v), "Nd"(p)); }
static inline uint8_t inb(uint16_t p) { uint8_t v; __asm__ volatile("inb %1, %0" : "=a"(v) : "Nd"(p)); return v; }
static inline uint16_t inw(uint16_t p) { uint16_t v; __asm__ volatile("inw %1, %0" : "=a"(v) : "Nd"(p)); return v; }
static inline uint32_t inl(uint16_t p) { uint32_t v; __asm__ volatile("inl %1, %0" : "=a"(v) : "Nd"(p)); return v; }

void laihost_outb(uint16_t p, uint8_t v) { outb(p, v); }
void laihost_outw(uint16_t p, uint16_t v) { outw(p, v); }
void laihost_outd(uint16_t p, uint32_t v) { outl(p, v); }
uint8_t laihost_inb(uint16_t p) { return inb(p); }
uint16_t laihost_inw(uint16_t p) { return inw(p); }
uint32_t laihost_ind(uint16_t p) { return inl(p); }

static uint32_t pci_addr(uint8_t bus, uint8_t slot, uint8_t fun, uint16_t off)
{
    return 0x80000000u | ((uint32_t)bus << 16) | ((uint32_t)slot << 11) |
           ((uint32_t)fun << 8) | (off & 0xfcu);
}

static uint32_t pci_read(uint16_t seg, uint8_t bus, uint8_t slot, uint8_t fun, uint16_t off)
{
    (void)seg;
    outl(0xCF8, pci_addr(bus, slot, fun, off));
    return inl(0xCFC);
}

static void pci_write(uint16_t seg, uint8_t bus, uint8_t slot, uint8_t fun, uint16_t off, uint32_t val)
{
    (void)seg;
    outl(0xCF8, pci_addr(bus, slot, fun, off));
    outl(0xCFC, val);
}

uint8_t laihost_pci_readb(uint16_t seg, uint8_t bus, uint8_t slot, uint8_t fun, uint16_t off)
{
    return (uint8_t)(pci_read(seg, bus, slot, fun, off) >> ((off & 3) * 8));
}
uint16_t laihost_pci_readw(uint16_t seg, uint8_t bus, uint8_t slot, uint8_t fun, uint16_t off)
{
    return (uint16_t)(pci_read(seg, bus, slot, fun, off) >> ((off & 2) * 8));
}
uint32_t laihost_pci_readd(uint16_t seg, uint8_t bus, uint8_t slot, uint8_t fun, uint16_t off)
{
    return pci_read(seg, bus, slot, fun, off);
}
void laihost_pci_writeb(uint16_t seg, uint8_t bus, uint8_t slot, uint8_t fun, uint16_t off, uint8_t v)
{
    uint32_t old = pci_read(seg, bus, slot, fun, off);
    unsigned shift = (off & 3) * 8;
    old &= ~(0xffu << shift);
    pci_write(seg, bus, slot, fun, off, old | ((uint32_t)v << shift));
}
void laihost_pci_writew(uint16_t seg, uint8_t bus, uint8_t slot, uint8_t fun, uint16_t off, uint16_t v)
{
    uint32_t old = pci_read(seg, bus, slot, fun, off);
    unsigned shift = (off & 2) * 8;
    old &= ~(0xffffu << shift);
    pci_write(seg, bus, slot, fun, off, old | ((uint32_t)v << shift));
}
void laihost_pci_writed(uint16_t seg, uint8_t bus, uint8_t slot, uint8_t fun, uint16_t off, uint32_t v)
{
    pci_write(seg, bus, slot, fun, off, v);
}

void laihost_sleep(uint64_t ms)
{
    if (ms > 1000)
        ms = 1000;
    pit_delay_us((unsigned)(ms * 1000));
}

uint64_t laihost_timer(void) { return timer_ns() / 100; }

int laihost_sync_wait(struct lai_sync_state *s, unsigned int val, int64_t deadline)
{
    (void)deadline;
    return (s && s->val == val) ? 0 : 1;
}

void laihost_sync_wake(struct lai_sync_state *s) { (void)s; }
