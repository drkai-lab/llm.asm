/* Host-side lai run of the T100TAL DSDT.
 * The SDIO host is \_SB.SDHB (HID INT33BB, DDN 80860F15). Its MMIO base
 * is GNVS.SI0A, not a constant in the table. WLAN power is GPO2.WFD3
 * (SUS GPIO pin 0x14), driven by SDHB._PS0 and BRCM._PS0. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <acpispec/tables.h>
#include <lai/core.h>
#include <lai/internal-exec.h>
#include <lai/internal-ns.h>

static uint8_t *dsdt;
static size_t dsdt_len;
static acpi_fadt_t fadt;
static uint8_t mem[16 * 1024 * 1024];
static uint8_t gnvs[0x340];
struct page {
    uint64_t base;
    uint8_t data[4096];
    int used;
};
static struct page pages[128];
static int gpio_log_n;
static struct {
    uint64_t off;
    int bits;
    uint64_t val;
} gpio_log[16];

enum { GNVS_BASE = 0x78E00A90u, SI0A_OFF = 0x260, PFDR = 0xFED03034u };

static void *ref(uint64_t addr, size_t n)
{
    uint64_t page;
    int i;
    if (addr >= GNVS_BASE && addr + n <= GNVS_BASE + sizeof gnvs)
        return gnvs + (addr - GNVS_BASE);
    if (addr >= 0xD0000000ull && addr + n <= 0xD0000000ull + sizeof mem)
        return mem + (addr - 0xD0000000ull);
    page = addr & ~0xfffull;
    for (i = 0; i < 128; i++) {
        if (pages[i].used && pages[i].base == page)
            return pages[i].data + (addr - page);
    }
    for (i = 0; i < 128; i++) {
        if (!pages[i].used) {
            pages[i].used = 1;
            pages[i].base = page;
            return pages[i].data + (addr - page);
        }
    }
    return pages[0].data;
}

void *laihost_malloc(size_t n)
{
    return calloc(1, n ? n : 1);
}
void *laihost_realloc(void *p, size_t n, size_t o)
{
    (void)o;
    return realloc(p, n ? n : 1);
}
void laihost_free(void *p, size_t n)
{
    (void)n;
    free(p);
}
void laihost_log(int lvl, const char *m) { fprintf(stderr, "[lai] %d %s\n", lvl, m ? m : ""); }
void laihost_panic(const char *m)
{
    fprintf(stderr, "PANIC %s\n", m ? m : "");
    exit(1);
}
void *laihost_scan(const char *sig, size_t index)
{
    (void)index;
    if (!memcmp(sig, "FACP", 4))
        return &fadt;
    if (!memcmp(sig, "DSDT", 4))
        return dsdt;
    return NULL;
}
void *laihost_map(size_t addr, size_t n) { return ref(addr, n); }
void laihost_unmap(void *p, size_t n) { (void)p; (void)n; }
void laihost_outb(uint16_t p, uint8_t v) { (void)p; (void)v; }
void laihost_outw(uint16_t p, uint16_t v) { (void)p; (void)v; }
void laihost_outd(uint16_t p, uint32_t v) { (void)p; (void)v; }
uint8_t laihost_inb(uint16_t p) { (void)p; return 0; }
uint16_t laihost_inw(uint16_t p) { (void)p; return 0; }
uint32_t laihost_ind(uint16_t p) { (void)p; return 0; }
uint8_t laihost_pci_readb(uint16_t s, uint8_t b, uint8_t d, uint8_t f, uint16_t o)
{ (void)s; (void)b; (void)d; (void)f; (void)o; return 0; }
uint16_t laihost_pci_readw(uint16_t s, uint8_t b, uint8_t d, uint8_t f, uint16_t o)
{ (void)s; (void)b; (void)d; (void)f; (void)o; return 0; }
uint32_t laihost_pci_readd(uint16_t s, uint8_t b, uint8_t d, uint8_t f, uint16_t o)
{ (void)s; (void)b; (void)d; (void)f; (void)o; return 0; }
void laihost_pci_writeb(uint16_t s, uint8_t b, uint8_t d, uint8_t f, uint16_t o, uint8_t v)
{ (void)s; (void)b; (void)d; (void)f; (void)o; (void)v; }
void laihost_pci_writew(uint16_t s, uint8_t b, uint8_t d, uint8_t f, uint16_t o, uint16_t v)
{ (void)s; (void)b; (void)d; (void)f; (void)o; (void)v; }
void laihost_pci_writed(uint16_t s, uint8_t b, uint8_t d, uint8_t f, uint16_t o, uint32_t v)
{ (void)s; (void)b; (void)d; (void)f; (void)o; (void)v; }
void laihost_sleep(uint64_t ms) { (void)ms; }
uint64_t laihost_timer(void) { return 0; }
int laihost_sync_wait(struct lai_sync_state *s, unsigned val, int64_t dl)
{ (void)dl; return s && s->val == val ? 0 : 1; }
void laihost_sync_wake(struct lai_sync_state *s) { (void)s; }

static void gpio_write(uint64_t off, int bits, uint64_t val)
{
    if (gpio_log_n < 16) {
        gpio_log[gpio_log_n].off = off;
        gpio_log[gpio_log_n].bits = bits;
        gpio_log[gpio_log_n].val = val;
        gpio_log_n++;
    }
    printf("[gpio] write off %u bits %d val %u\n", (unsigned)off, bits, (unsigned)val);
}
static uint8_t grb(uint64_t o, void *u) { (void)u; return 0; }
static uint16_t grw(uint64_t o, void *u) { (void)u; return 0; }
static uint32_t grd(uint64_t o, void *u) { (void)u; return 0; }
static uint64_t grq(uint64_t o, void *u) { (void)u; return 0; }
static void gwb(uint64_t o, uint8_t v, void *u) { (void)u; gpio_write(o, 8, v); }
static void gww(uint64_t o, uint16_t v, void *u) { (void)u; gpio_write(o, 16, v); }
static void gwd(uint64_t o, uint32_t v, void *u) { (void)u; gpio_write(o, 32, v); }
static void gwq(uint64_t o, uint64_t v, void *u) { (void)u; gpio_write(o, 64, v); }

static const struct lai_opregion_override gpio_ov = {
    grb, grw, grd, grq, gwb, gww, gwd, gwq
};

static int load_file(const char *path)
{
    FILE *f = fopen(path, "rb");
    if (!f)
        return -1;
    fseek(f, 0, SEEK_END);
    dsdt_len = (size_t)ftell(f);
    rewind(f);
    dsdt = malloc(dsdt_len);
    if (!dsdt || fread(dsdt, 1, dsdt_len, f) != dsdt_len) {
        fclose(f);
        return -1;
    }
    fclose(f);
    return memcmp(dsdt, "DSDT", 4) == 0 ? 0 : -1;
}

static void put32(uint32_t off, uint32_t v)
{
    memcpy(gnvs + off, &v, 4);
}

static void walk_crs(const char *who, lai_nsnode_t *crs, uint32_t *base, uint32_t *len, uint32_t *irq)
{
    lai_state_t st;
    lai_variable_t var = LAI_VAR_INITIALIZER;
    uint8_t *p;
    size_t left;
    *base = *len = *irq = 0;
    lai_init_state(&st);
    if (!crs || lai_eval(&var, crs, &st) != LAI_ERROR_NONE || var.type != LAI_BUFFER ||
        !var.buffer_ptr) {
        printf("FAIL %s _CRS\n", who);
        return;
    }
    p = var.buffer_ptr->content;
    left = var.buffer_ptr->size;
    while (left >= 2 && p[0] != 0x79) {
        size_t step;
        if (p[0] & 0x80) {
            if (left < 3)
                break;
            step = 3u + p[1] + ((size_t)p[2] << 8);
            if (step < 3 || step > left)
                break;
            if (p[0] == 0x86 && step >= 12) {
                memcpy(base, p + 4, 4);
                memcpy(len, p + 8, 4);
                printf("[acpi] %s mem %08x len %u\n", who, *base, *len);
            } else if (p[0] == 0x89 && step >= 9) {
                memcpy(irq, p + 5, 4);
                printf("[acpi] %s irq %u\n", who, *irq);
            }
        } else {
            step = 1u + (p[0] & 7);
            if (step > left)
                break;
        }
        p += step;
        left -= step;
    }
    lai_finalize_state(&st);
}

static lai_nsnode_t *find_path(const char *a, const char *b)
{
    lai_nsnode_t *n = lai_resolve_path(NULL, a);
    if (!n && b)
        n = lai_resolve_path(NULL, b);
    return n;
}

static int call2(const char *path, uint64_t a, uint64_t b)
{
    lai_nsnode_t *n = lai_resolve_path(NULL, path);
    lai_state_t st;
    lai_variable_t args[2] = {0};
    if (!n)
        return -1;
    args[0].type = LAI_INTEGER;
    args[0].integer = a;
    args[1].type = LAI_INTEGER;
    args[1].integer = b;
    lai_init_state(&st);
    if (lai_eval_args(NULL, n, &st, 2, args) != LAI_ERROR_NONE) {
        printf("FAIL eval %s\n", path);
        lai_finalize_state(&st);
        return -1;
    }
    lai_finalize_state(&st);
    return 0;
}

static int call0(const char *path)
{
    lai_nsnode_t *n = lai_resolve_path(NULL, path);
    lai_state_t st;
    if (!n)
        return -1;
    lai_init_state(&st);
    if (lai_eval(NULL, n, &st) != LAI_ERROR_NONE) {
        lai_finalize_state(&st);
        printf("FAIL eval %s\n", path);
        return -1;
    }
    printf("[acpi] %s ok\n", path);
    lai_finalize_state(&st);
    return 0;
}

int main(int argc, char **argv)
{
    uint32_t base = 0, len = 0, irq = 0, brcm_irq = 0, dummy = 0;
    const char *path = argc > 1 ? argv[1] : "T100TAL-DSDT.dat";
    lai_nsnode_t *gpop;
    if (load_file(path) != 0) {
        fprintf(stderr, "cannot read DSDT %s\n", path);
        return 2;
    }
    memset(&fadt, 0, sizeof fadt);
    memcpy(fadt.header.signature, "FACP", 4);
    fadt.header.length = sizeof fadt;
    fadt.dsdt = (uint32_t)(uintptr_t)dsdt;
    /* BIOS NVS is not in the DSDT file. Seed the fields _CRS actually reads. */
    put32(SI0A_OFF, 0xD0629000u);
    put32(SI0A_OFF + 4, 0x1000u);
    put32(SI0A_OFF + 8, 0xD0000000u); /* SI1A, PUNIT window for PSAT */
    lai_set_acpi_revision(1);
    lai_create_namespace();
    gpop = find_path("\\_SB.GPO2.GPOP", "\\_SB_.GPO2.GPOP");
    if (gpop)
        lai_ns_override_opregion(gpop, &gpio_ov, NULL);
    else
        printf("FAIL no GPO2.GPOP\n");
    walk_crs("SDHB", find_path("\\_SB.SDHB._CRS", "\\_SB_.SDHB._CRS"), &base, &len, &irq);
    walk_crs("BRCM", find_path("\\_SB.SDHB.BRCM._CRS", "\\_SB_.SDHB.BRCM._CRS"), &dummy, &dummy,
             &brcm_irq);
    if (call2("\\_SB.GPO2._REG", 8, 1) != 0 && call2("\\_SB_.GPO2._REG", 8, 1) != 0)
        return 1;
    if (call0("\\_SB.SDHB._PS0") != 0 && call0("\\_SB_.SDHB._PS0") != 0)
        return 1;
    if (call0("\\_SB.SDHB.BRCM._PS0") != 0 && call0("\\_SB_.SDHB.BRCM._PS0") != 0)
        return 1;
    if (base != 0xD0629000u || len != 0x1000u || irq != 0x2E || brcm_irq != 0x49) {
        printf("FAIL crs base %08x len %u irq %u brcm %u\n", base, len, irq, brcm_irq);
        return 1;
    }
    if (gpio_log_n < 1) {
        printf("FAIL _PS0 did not touch the GPIO opregion\n");
        return 1;
    }
    printf("PASS t100tal SDHB mem D0629000 irq 46 BRCM oob irq 73 gpio writes %d\n", gpio_log_n);
    return 0;
}
