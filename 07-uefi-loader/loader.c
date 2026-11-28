/* ============================================================================
 * loader.c — asm-llm UEFI loader (BOOTX64.EFI)
 *
 * Replaces the GRUB Multiboot model transport, whose module table is
 * 32-bit and whose UEFI allocator gives up around ~2.5 GiB total, making
 * a >4 GiB model (Qwen3-8B Q4) impossible to boot on the X395.
 *
 * What it does:
 *   1. Opens its own boot volume (SimpleFileSystem) and reads:
 *        KERNEL.ELF, MODEL0.BIN..MODELn.BIN (split .asmbin),
 *        HELPERS\*.ELF, optional IWM9260.FW, CMDLINE.TXT.
 *   2. Places the model in the largest free conventional-memory region,
 *      preferring one above 4 GiB, and loads the split files back to back.
 *   3. Loads the kernel ELF's PT_LOAD segments at their linked physical
 *      addresses and finds the "uefi_entry" symbol.
 *   4. Builds a synthetic Multiboot 1 info (cmdline, helper modules,
 *      converted memory map, GOP framebuffer) plus an asm-llm boot info
 *      block carrying the 64-bit model location — the one thing that
 *      does not fit in a Multiboot structure.
 *   5. ExitBootServices and jumps to the kernel's uefi_entry.
 *
 * All progress goes to ConOut and to COM1 (serial), so a QEMU serial log
 * shows exactly how far the loader got; on the X395 the screen shows it.
 * ==========================================================================*/
#include <stdint.h>
#include <stddef.h>
#include "efi.h"
#include "bootinfo.h"

void kernel_jump(uint64_t entry, uint64_t bootinfo); /* crt0.S */

/* ------------------------------------------------------------------ util */
static EFI_SYSTEM_TABLE *g_st;
static EFI_BOOT_SERVICES *g_bs;
static EFI_HANDLE g_img;

static void *mem_set(void *dst, int v, size_t n)
{
    uint8_t *d = dst;
    while (n--) *d++ = (uint8_t)v;
    return dst;
}
static void *mem_copy(void *dst, const void *src, size_t n)
{
    uint8_t *d = dst;
    const uint8_t *s = src;
    while (n--) *d++ = *s++;
    return dst;
}
static size_t str_len(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
static int str_eq(const char *a, const char *b)
{
    while (*a && *a == *b) { a++; b++; }
    return *a == *b;
}
/* A data pointer to a string constant: guarantees at least one
 * R_X86_64_RELATIVE entry, so the generated PE always carries a valid
 * base-relocation table (some firmware rejects images without one). */
static const char loader_tag[] = "asm-llm uefi loader";
const char *loader_tag_ptr = loader_tag; /* non-const: cannot be folded away */

/* ---------------------------------------------------------------- serial */
#define COM1 0x3F8
static void ser_init(void)
{
    __asm__ volatile("outb %0, %1" :: "a"((uint8_t)0x00), "Nd"((uint16_t)(COM1 + 1)));
    __asm__ volatile("outb %0, %1" :: "a"((uint8_t)0x80), "Nd"((uint16_t)(COM1 + 3)));
    __asm__ volatile("outb %0, %1" :: "a"((uint8_t)0x01), "Nd"((uint16_t)(COM1 + 0)));
    __asm__ volatile("outb %0, %1" :: "a"((uint8_t)0x00), "Nd"((uint16_t)(COM1 + 1)));
    __asm__ volatile("outb %0, %1" :: "a"((uint8_t)0x03), "Nd"((uint16_t)(COM1 + 3)));
    __asm__ volatile("outb %0, %1" :: "a"((uint8_t)0xC7), "Nd"((uint16_t)(COM1 + 2)));
    __asm__ volatile("outb %0, %1" :: "a"((uint8_t)0x03), "Nd"((uint16_t)(COM1 + 4)));
}
static void ser_putc(char c)
{
    uint8_t lsr;
    do {
        __asm__ volatile("inb %1, %0" : "=a"(lsr) : "Nd"((uint16_t)(COM1 + 5)));
    } while (!(lsr & 0x20));
    __asm__ volatile("outb %0, %1" :: "a"((uint8_t)c), "Nd"((uint16_t)COM1));
}
static void ser_str(const char *s) { while (*s) ser_putc(*s++); }

/* ---------------------------------------------------------------- output */
static void print(const char *s)
{
    CHAR16 buf[512];
    size_t n = str_len(s);
    if (n > 500) n = 500;
    for (size_t i = 0; i < n; i++) buf[i] = (CHAR16)(uint8_t)s[i];
    buf[n] = 0;
    if (g_st && g_st->ConOut)
        g_st->ConOut->OutputString(g_st->ConOut, buf);
    ser_str(s);
}
static void print_hex(uint64_t v)
{
    char buf[19];
    buf[0] = '0'; buf[1] = 'x';
    for (int i = 0; i < 16; i++) {
        int d = (int)(v >> 60) & 0xF;
        buf[2 + i] = d < 10 ? '0' + d : 'a' + d - 10;
        v <<= 4;
    }
    buf[18] = 0;
    print(buf);
}
static void fatal(const char *what, EFI_STATUS st)
{
    print("\r\n[uefi-loader] FATAL: ");
    print(what);
    print(" (status ");
    print_hex(st);
    print(")\r\n");
    for (;;)
        __asm__ volatile("hlt");
}

/* ------------------------------------------------------------ EFI helpers */
static void *pool_alloc(uint64_t size)
{
    void *p = NULL;
    EFI_STATUS st = g_bs->AllocatePool(EfiLoaderData, size, &p);
    if (st != EFI_SUCCESS || !p) fatal("AllocatePool", st);
    return p;
}
static EFI_STATUS pages_alloc(EFI_ALLOCATE_TYPE type, uint64_t pages,
                              EFI_PHYSICAL_ADDRESS *addr)
{
    return g_bs->AllocatePages(type, EfiLoaderData, pages, addr);
}

static const EFI_GUID guid_loaded_image = EFI_LOADED_IMAGE_PROTOCOL_GUID;
static const EFI_GUID guid_sfs = EFI_SIMPLE_FILE_SYSTEM_PROTOCOL_GUID;
static const EFI_GUID guid_file_info = EFI_FILE_INFO_GUID;
static const EFI_GUID guid_gop = EFI_GRAPHICS_OUTPUT_PROTOCOL_GUID;

/* Build a CHAR16 string from ASCII (buf must hold len+1). */
static void to_u16(CHAR16 *dst, const char *src)
{
    while (*src) *dst++ = (CHAR16)(uint8_t)*src++;
    *dst = 0;
}

static EFI_FILE_PROTOCOL *g_root;

static EFI_STATUS open_file(const char *path, EFI_FILE_PROTOCOL **out)
{
    CHAR16 buf[128];
    to_u16(buf, path);
    return g_root->Open(g_root, out, buf, EFI_FILE_MODE_READ, 0);
}
static uint64_t file_size(EFI_FILE_PROTOCOL *f)
{
    uint8_t buf[512];
    uint64_t sz = sizeof(buf);
    EFI_STATUS st = f->GetInfo(f, &guid_file_info, &sz, buf);
    if (st != EFI_SUCCESS) fatal("GetInfo", st);
    return ((EFI_FILE_INFO *)buf)->FileSize;
}
/* Read exactly size bytes into an arbitrary (identity-mapped) address. */
static void read_into(EFI_FILE_PROTOCOL *f, uint64_t addr, uint64_t size)
{
    uint64_t done = 0;
    while (done < size) {
        uint64_t want = size - done;
        if (want > (64ULL << 20)) want = 64ULL << 20;
        uint64_t got = want;
        EFI_STATUS st = f->Read(f, &got, (void *)(uintptr_t)(addr + done));
        if (st != EFI_SUCCESS) fatal("file Read", st);
        if (got == 0) fatal("file Read (short)", st);
        done += got;
    }
}
static void *read_whole(const char *path, uint64_t *size_out)
{
    EFI_FILE_PROTOCOL *f;
    EFI_STATUS st = open_file(path, &f);
    if (st != EFI_SUCCESS) fatal("open file", st);
    uint64_t sz = file_size(f);
    void *buf = pool_alloc(sz ? sz : 1);
    read_into(f, (uint64_t)(uintptr_t)buf, sz);
    f->Close(f);
    *size_out = sz;
    return buf;
}

/* ------------------------------------------------------------- ELF loader */
struct elf64_ehdr {
    uint8_t ident[16];
    uint16_t type, machine;
    uint32_t version;
    uint64_t entry, phoff, shoff;
    uint32_t flags;
    uint16_t ehsize, phentsize, phnum, shentsize, shnum, shstrndx;
};
struct elf64_phdr {
    uint32_t type, flags;
    uint64_t offset, vaddr, paddr, filesz, memsz, align;
};
struct elf64_shdr {
    uint32_t name, type;
    uint64_t flags, addr, offset, size;
    uint32_t link, info;
    uint64_t addralign, entsize;
};
struct elf64_sym {
    uint32_t name;
    uint8_t info, other;
    uint16_t shndx;
    uint64_t value, size;
};

static uint64_t g_kernel_lo, g_kernel_hi; /* loaded kernel image hull */

static uint64_t load_kernel(const void *image, uint64_t image_size)
{
    const struct elf64_ehdr *eh = image;
    if (!(eh->ident[0] == 0x7F && eh->ident[1] == 'E' && eh->ident[2] == 'L' &&
          eh->ident[3] == 'F' && eh->ident[4] == 2 && eh->machine == 0x3E))
        fatal("KERNEL.ELF is not an ELF64 x86-64 image", 0);

    g_kernel_lo = UINT64_MAX;
    g_kernel_hi = 0;
    const struct elf64_phdr *ph =
        (const void *)((const uint8_t *)image + eh->phoff);
    for (int i = 0; i < eh->phnum; i++) {
        if (ph[i].type != 1) continue; /* PT_LOAD */
        uint64_t pages = (ph[i].memsz + 0xFFF) >> 12;
        EFI_PHYSICAL_ADDRESS at = ph[i].paddr;
        EFI_STATUS st = pages_alloc(AllocateAddress, pages, &at);
        if (st != EFI_SUCCESS)
            fatal("AllocateAddress for kernel segment (linked address busy)",
                  st);
        mem_copy((void *)(uintptr_t)ph[i].paddr,
                 (const uint8_t *)image + ph[i].offset, ph[i].filesz);
        if (ph[i].memsz > ph[i].filesz)
            mem_set((void *)(uintptr_t)(ph[i].paddr + ph[i].filesz), 0,
                    ph[i].memsz - ph[i].filesz);
        if (ph[i].paddr < g_kernel_lo) g_kernel_lo = ph[i].paddr;
        if (ph[i].paddr + ph[i].memsz > g_kernel_hi)
            g_kernel_hi = ph[i].paddr + ph[i].memsz;
    }
    (void)image_size;

    /* Find "uefi_entry" in the symbol table. */
    const struct elf64_shdr *sh =
        (const void *)((const uint8_t *)image + eh->shoff);
    for (int i = 0; i < eh->shnum; i++) {
        if (sh[i].type != 2) continue; /* SHT_SYMTAB */
        const struct elf64_shdr *strsh = &sh[sh[i].link];
        const char *strs = (const char *)image + strsh->offset;
        const struct elf64_sym *syms =
            (const void *)((const uint8_t *)image + sh[i].offset);
        uint64_t count = sh[i].size / sizeof(struct elf64_sym);
        for (uint64_t j = 0; j < count; j++) {
            if (str_eq(strs + syms[j].name, "uefi_entry"))
                return syms[j].value;
        }
    }
    fatal("uefi_entry symbol not found in KERNEL.ELF "
          "(kernel must be linked unstripped)", 0);
    return 0;
}

/* ------------------------------------------------------------ memory map */
static uint8_t *g_map_buf;      /* pre-allocated GetMemoryMap buffer */
static uint64_t g_map_buf_sz;

static EFI_STATUS get_map(uint64_t *map_size, uint64_t *key,
                          uint64_t *desc_size)
{
    *map_size = g_map_buf_sz;
    uint32_t ver;
    return g_bs->GetMemoryMap(map_size, (EFI_MEMORY_DESCRIPTOR *)g_map_buf,
                              key, desc_size, &ver);
}

/* Ranges the kernel must never hand to its bump allocator. */
struct range { uint64_t start, end; };
static struct range g_carves[64];
static int g_ncarves;

static void add_carve(uint64_t start, uint64_t size)
{
    if (!size || g_ncarves >= 64) return;
    uint64_t end = start + size;
    int i = g_ncarves++;
    g_carves[i].start = start;
    g_carves[i].end = end;
    while (i > 0 && g_carves[i - 1].start > g_carves[i].start) {
        struct range t = g_carves[i - 1];
        g_carves[i - 1] = g_carves[i];
        g_carves[i] = t;
        i--;
    }
}

/* ------------------------------------------------------------ MBI output */
/* Synthetic Multiboot 1 info layout (offsets per the Multiboot spec). */
#define MBI_FLAGS 0
#define MBI_MEM_LOWER 4
#define MBI_MEM_UPPER 8
#define MBI_CMDLINE 16
#define MBI_MODS_COUNT 20
#define MBI_MODS_ADDR 24
#define MBI_MMAP_LENGTH 44
#define MBI_MMAP_ADDR 48
#define MBI_FB_ADDR 88
#define MBI_FB_PITCH 96
#define MBI_FB_WIDTH 100
#define MBI_FB_HEIGHT 104
#define MBI_FB_BPP 108
#define MBI_FB_TYPE 109
#define MBI_FB_COLORS 110 /* red pos/size, green pos/size, blue pos/size */

static void put32(uint8_t *base, uint64_t off, uint32_t v)
{
    *(uint32_t *)(base + off) = v;
}
static void put64(uint8_t *base, uint64_t off, uint64_t v)
{
    *(uint64_t *)(base + off) = v;
}

/* Boot-data block layout (single low allocation). */
#define BD_SIZE (256 * 1024)
#define BD_BOOTINFO 0x0000
#define BD_MBI 0x1000
#define BD_MODS 0x2000
#define BD_STRINGS 0x3000
#define BD_MMAP 0x8000
#define BD_MMAP_MAX ((BD_SIZE - BD_MMAP) / 24)

static uint8_t *g_bd;           /* boot-data block (virtual == physical) */
static uint64_t g_bd_phys;

struct module_rec { uint64_t start, size; char name[40]; };
static struct module_rec g_mods[32];
static int g_nmods;

static void add_module(uint64_t start, uint64_t size, const char *name)
{
    if (g_nmods >= 32) return;
    g_mods[g_nmods].start = start;
    g_mods[g_nmods].size = size;
    size_t n = str_len(name);
    if (n > 39) n = 39;
    mem_copy(g_mods[g_nmods].name, name, n);
    g_mods[g_nmods].name[n] = 0;
    g_nmods++;
}

/* Convert the final UEFI memory map into MBI mmap entries in the boot
 * data block, cutting the loader's own allocations out of usable type-1
 * regions so the kernel's mem_init never recycles them. */
static uint32_t convert_map(uint64_t map_size, uint64_t desc_size,
                            uint64_t *total_ram_out)
{
    uint8_t *out = g_bd + BD_MMAP;
    uint32_t count = 0;
    uint64_t total = 0;
    uint64_t upper_kb = 0;

    for (uint64_t off = 0; off + desc_size <= map_size; off += desc_size) {
        EFI_MEMORY_DESCRIPTOR *d =
            (EFI_MEMORY_DESCRIPTOR *)(g_map_buf + off);
        uint64_t s = d->PhysicalStart;
        uint64_t e = s + d->NumberOfPages * 4096ULL;
        if (e <= s) continue;
        if (d->Type != EfiConventionalMemory) {
            if (count < BD_MMAP_MAX) {
                put32(out, 0, 20); put64(out, 4, s);
                put64(out, 12, e - s); put32(out, 20, 2);
                out += 24; count++;
            }
            continue;
        }
        total += e - s;
        if (e > 0x100000)
            upper_kb += (e - (s > 0x100000 ? s : 0x100000)) >> 10;
        /* Emit [s,e) as type 1 with carve overlaps flipped to type 2. */
        uint64_t cur = s;
        for (int i = 0; i < g_ncarves && cur < e; i++) {
            uint64_t cs = g_carves[i].start, ce = g_carves[i].end;
            if (ce <= cur) continue;
            if (cs >= e) break;
            if (cs > cur && count < BD_MMAP_MAX) {
                uint64_t ge = cs < e ? cs : e;
                put32(out, 0, 20); put64(out, 4, cur);
                put64(out, 12, ge - cur); put32(out, 20, 1);
                out += 24; count++;
                cur = ge;
            }
            if (ce > cur && count < BD_MMAP_MAX) {
                uint64_t ge = ce < e ? ce : e;
                put32(out, 0, 20); put64(out, 4, cur);
                put64(out, 12, ge - cur); put32(out, 20, 2);
                out += 24; count++;
                cur = ge;
            }
        }
        if (cur < e && count < BD_MMAP_MAX) {
            put32(out, 0, 20); put64(out, 4, cur);
            put64(out, 12, e - cur); put32(out, 20, 1);
            out += 24; count++;
        }
    }
    *total_ram_out = total;
    (void)upper_kb;
    return count * 24;
}

/* ------------------------------------------------------------- GOP query */
static int g_fb_ok;
static uint64_t g_fb_addr;
static uint32_t g_fb_pitch, g_fb_w, g_fb_h;
static uint8_t g_fb_rp, g_fb_rs, g_fb_gp, g_fb_gs, g_fb_bp, g_fb_bs2;

static int mask_pos(uint32_t m) { int p = 0; while (m && !(m & 1)) { m >>= 1; p++; } return p; }
static int mask_size(uint32_t m) { int s = 0; while (m) { s += m & 1; m >>= 1; } return s; }

static void query_gop(void)
{
    EFI_GRAPHICS_OUTPUT_PROTOCOL *gop = NULL;
    EFI_STATUS st = g_bs->LocateProtocol(&guid_gop, NULL, (void **)&gop);
    if (st != EFI_SUCCESS || !gop || !gop->Mode || !gop->Mode->Info) return;
    EFI_GRAPHICS_OUTPUT_MODE_INFORMATION *info = gop->Mode->Info;
    if (info->PixelFormat == PixelBltOnly) return;
    if (info->PixelFormat == PixelRedGreenBlueReserved8BitPerColor) {
        g_fb_rp = 0; g_fb_rs = 8; g_fb_gp = 8; g_fb_gs = 8;
        g_fb_bp = 16; g_fb_bs2 = 8;
    } else if (info->PixelFormat == PixelBlueGreenRedReserved8BitPerColor) {
        g_fb_bp = 0; g_fb_bs2 = 8; g_fb_gp = 8; g_fb_gs = 8;
        g_fb_rp = 16; g_fb_rs = 8;
    } else if (info->PixelFormat == PixelBitMask) {
        g_fb_rp = mask_pos(info->PixelInformation.RedMask);
        g_fb_rs = mask_size(info->PixelInformation.RedMask);
        g_fb_gp = mask_pos(info->PixelInformation.GreenMask);
        g_fb_gs = mask_size(info->PixelInformation.GreenMask);
        g_fb_bp = mask_pos(info->PixelInformation.BlueMask);
        g_fb_bs2 = mask_size(info->PixelInformation.BlueMask);
    } else {
        return;
    }
    g_fb_addr = gop->Mode->FrameBufferBase;
    g_fb_w = info->HorizontalResolution;
    g_fb_h = info->VerticalResolution;
    g_fb_pitch = info->PixelsPerScanLine * 4;
    g_fb_ok = 1;
}

/* ------------------------------------------------------------ model place */
static uint64_t choose_model_addr(uint64_t model_size, int *above4g)
{
    uint64_t map_size, key, desc_size;
    EFI_STATUS st = get_map(&map_size, &key, &desc_size);
    if (st != EFI_SUCCESS) fatal("GetMemoryMap (preliminary)", st);

    uint64_t hi_s = 0, hi_e = 0, hi_sz = 0;   /* best window above 4 GiB */
    uint64_t any_s = 0, any_e = 0, any_sz = 0;
    const uint64_t GIB4 = 0x100000000ULL;
    for (uint64_t off = 0; off + desc_size <= map_size; off += desc_size) {
        EFI_MEMORY_DESCRIPTOR *d =
            (EFI_MEMORY_DESCRIPTOR *)(g_map_buf + off);
        if (d->Type != EfiConventionalMemory) continue;
        uint64_t s = d->PhysicalStart;
        uint64_t e = s + d->NumberOfPages * 4096ULL;
        if (e - s > any_sz) { any_sz = e - s; any_s = s; any_e = e; }
        if (e > GIB4) {
            uint64_t ws = s > GIB4 ? s : GIB4;
            if (e - ws > hi_sz) { hi_sz = e - ws; hi_s = ws; hi_e = e; }
        }
    }
    uint64_t rs, re;
    if (hi_sz >= model_size) {
        rs = hi_s; re = hi_e; *above4g = 1;
    } else if (any_sz >= model_size) {
        rs = any_s; re = any_e; *above4g = 0;
    } else {
        return 0; /* no single region fits; caller falls back */
    }
    uint64_t addr = (re - model_size) & ~0xFFFULL;
    if (addr < rs) return 0;
    /* AllocateAddress, stepping down if the top is nibbled. */
    uint64_t pages = (model_size + 0xFFF) >> 12;
    for (int tries = 0; tries < 64; tries++) {
        EFI_PHYSICAL_ADDRESS at = addr;
        st = pages_alloc(AllocateAddress, pages, &at);
        if (st == EFI_SUCCESS) return at;
        if (addr < rs + (1ULL << 20)) break;
        addr -= 1ULL << 20;
    }
    return 0;
}

/* ------------------------------------------------------- low file loads */
/* Load a whole file into freshly allocated pages below 4 GiB and register
 * it as a Multiboot module (the way GRUB modules used to arrive). */
static void load_one_low(const char *path, const char *modname, int required)
{
    EFI_FILE_PROTOCOL *f;
    EFI_STATUS st = open_file(path, &f);
    if (st != EFI_SUCCESS) {
        if (required) fatal("open payload file", st);
        return;
    }
    uint64_t size = file_size(f);
    void *tmp = pool_alloc(size ? size : 1);
    read_into(f, (uint64_t)(uintptr_t)tmp, size);
    f->Close(f);

    uint64_t pages = (size + 0xFFF) >> 12;
    EFI_PHYSICAL_ADDRESS at = 0xFFFFF000ULL; /* AllocateMaxAddress limit */
    st = pages_alloc(AllocateMaxAddress, pages, &at);
    if (st != EFI_SUCCESS) fatal("AllocatePages for payload", st);
    mem_copy((void *)(uintptr_t)at, tmp, size);
    g_bs->FreePool(tmp);
    add_module(at, size, modname);
    add_carve(at, pages * 4096);
    print("[uefi-loader] module ");
    print(modname);
    print(" at ");
    print_hex(at);
    print(" size ");
    print_hex(size);
    print("\r\n");
}

static int ends_with_elf(const char *name)
{
    size_t n = str_len(name);
    if (n < 5) return 0;
    const char *s = name + n - 4;
    return s[0] == '.' &&
           (s[1] == 'E' || s[1] == 'e') &&
           (s[2] == 'L' || s[2] == 'l') &&
           (s[3] == 'F' || s[3] == 'f');
}

static void load_helpers(void)
{
    EFI_FILE_PROTOCOL *dir;
    if (open_file("HELPERS", &dir) != EFI_SUCCESS) return;
    for (;;) {
        uint8_t buf[512];
        uint64_t sz = sizeof(buf);
        EFI_STATUS st = dir->Read(dir, &sz, buf);
        if (st != EFI_SUCCESS || sz == 0) break;
        EFI_FILE_INFO *fi = (EFI_FILE_INFO *)buf;
        if (fi->Attribute & EFI_FILE_DIRECTORY) continue;
        char name[64];
        int n = 0;
        while (fi->FileName[n] && n < 60) {
            name[n] = (char)fi->FileName[n];
            n++;
        }
        name[n] = 0;
        if (!ends_with_elf(name)) continue;
        /* Module name: basename without extension, lowercased (matches
         * the GRUB module strings the kernel's helper registry knows). */
        char modname[40];
        int m = 0;
        while (name[m] && name[m] != '.' && m < 39) {
            char c = name[m];
            if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
            modname[m] = c;
            m++;
        }
        modname[m] = 0;
        char path[96];
        mem_copy(path, "HELPERS\\", 8);
        size_t pn = str_len(name);
        mem_copy(path + 8, name, pn + 1);
        load_one_low(path, modname, 1);
    }
    dir->Close(dir);
}

/* -------------------------------------------------------------- build MBI */
static void build_mbi(const char *cmdline, uint32_t mmap_len,
                      uint64_t total_ram)
{
    uint8_t *mbi = g_bd + BD_MBI;
    mem_set(mbi, 0, 256);
    uint32_t flags = 0x04 | 0x40; /* cmdline | mmap */
    if (g_nmods) flags |= 0x08;
    if (g_fb_ok) flags |= 0x1000;
    put32(mbi, MBI_FLAGS, flags);
    put32(mbi, MBI_MEM_LOWER, 640);
    put32(mbi, MBI_MEM_UPPER, (uint32_t)(total_ram >> 10));

    uint8_t *str = g_bd + BD_STRINGS;
    uint64_t str_phys = g_bd_phys + BD_STRINGS;
    size_t cl = str_len(cmdline);
    mem_copy(str, cmdline, cl + 1);
    put32(mbi, MBI_CMDLINE, (uint32_t)str_phys);
    str += cl + 1;
    str_phys += cl + 1;

    uint8_t *mods = g_bd + BD_MODS;
    mem_set(mods, 0, 16 * 32);
    for (int i = 0; i < g_nmods; i++) {
        size_t nl = str_len(g_mods[i].name);
        mem_copy(str, g_mods[i].name, nl + 1);
        put32(mods, 0, (uint32_t)g_mods[i].start);
        put32(mods, 4, (uint32_t)(g_mods[i].start + g_mods[i].size));
        put32(mods, 8, (uint32_t)str_phys);
        mods += 16;
        str += nl + 1;
        str_phys += nl + 1;
    }
    put32(mbi, MBI_MODS_COUNT, (uint32_t)g_nmods);
    put32(mbi, MBI_MODS_ADDR, (uint32_t)(g_bd_phys + BD_MODS));
    put32(mbi, MBI_MMAP_LENGTH, mmap_len);
    put32(mbi, MBI_MMAP_ADDR, (uint32_t)(g_bd_phys + BD_MMAP));

    if (g_fb_ok) {
        put64(mbi, MBI_FB_ADDR, g_fb_addr);
        put32(mbi, MBI_FB_PITCH, g_fb_pitch);
        put32(mbi, MBI_FB_WIDTH, g_fb_w);
        put32(mbi, MBI_FB_HEIGHT, g_fb_h);
        mbi[MBI_FB_BPP] = 32;
        mbi[MBI_FB_TYPE] = 1;
        mbi[MBI_FB_COLORS + 0] = g_fb_rp;
        mbi[MBI_FB_COLORS + 1] = g_fb_rs;
        mbi[MBI_FB_COLORS + 2] = g_fb_gp;
        mbi[MBI_FB_COLORS + 3] = g_fb_gs;
        mbi[MBI_FB_COLORS + 4] = g_fb_bp;
        mbi[MBI_FB_COLORS + 5] = g_fb_bs2;
    }
}

/* ------------------------------------------------------------------ main */
uint64_t efi_main(EFI_HANDLE img, EFI_SYSTEM_TABLE *st)
{
    g_img = img;
    g_st = st;
    g_bs = st->BootServices;
    ser_init();
    print("\r\n[uefi-loader] ");
    print(loader_tag_ptr);
    print("\r\n");
    g_bs->SetWatchdogTimer(0, 0, 0, NULL); /* model reads can take minutes */

    g_map_buf_sz = 128 * 1024;
    g_map_buf = pool_alloc(g_map_buf_sz);

    EFI_LOADED_IMAGE_PROTOCOL *li = NULL;
    EFI_STATUS fst = g_bs->HandleProtocol(img, &guid_loaded_image,
                                          (void **)&li);
    if (fst != EFI_SUCCESS || !li) fatal("LoadedImage protocol", fst);
    print("[uefi-loader] image base ");
    print_hex((uint64_t)(uintptr_t)li->ImageBase);
    print(" size ");
    print_hex(li->ImageSize);
    print("\r\n");

    EFI_SIMPLE_FILE_SYSTEM_PROTOCOL *fs = NULL;
    fst = g_bs->HandleProtocol(li->DeviceHandle, &guid_sfs, (void **)&fs);
    if (fst != EFI_SUCCESS || !fs) fatal("SimpleFileSystem protocol", fst);
    fst = fs->OpenVolume(fs, &g_root);
    if (fst != EFI_SUCCESS) fatal("OpenVolume", fst);

    /* Kernel command line (CMDLINE.TXT, or the X395 default). */
    static char cmdline[256];
    mem_copy(cmdline, "ctx=1024 kv=int8", 17);
    {
        EFI_FILE_PROTOCOL *cf;
        if (open_file("CMDLINE.TXT", &cf) == EFI_SUCCESS) {
            uint64_t sz = file_size(cf);
            if (sz > 255) sz = 255;
            mem_set(cmdline, 0, sizeof(cmdline));
            read_into(cf, (uint64_t)(uintptr_t)cmdline, sz);
            cf->Close(cf);
            while (sz && (cmdline[sz - 1] == '\r' || cmdline[sz - 1] == '\n' ||
                          cmdline[sz - 1] == ' ' || cmdline[sz - 1] == 0))
                cmdline[--sz] = 0;
        }
    }
    print("[uefi-loader] cmdline: ");
    print(cmdline);
    print("\r\n");

    /* Discover the split model files and their total size. */
    uint64_t part_sizes[32];
    int nparts = 0;
    uint64_t model_size = 0;
    for (int i = 0; i < 32; i++) {
        char path[24];
        mem_copy(path, "MODEL", 5);
        int n = 5;
        if (i >= 10) path[n++] = '0' + i / 10;
        path[n++] = '0' + i % 10;
        mem_copy(path + n, ".BIN", 5);
        EFI_FILE_PROTOCOL *mf;
        if (open_file(path, &mf) != EFI_SUCCESS) break;
        part_sizes[nparts] = file_size(mf);
        model_size += part_sizes[nparts];
        nparts++;
        mf->Close(mf);
    }
    if (!nparts) fatal("no MODEL0.BIN on the boot volume", 0);
    print("[uefi-loader] model parts: ");
    print_hex(nparts);
    print(" total size ");
    print_hex(model_size);
    print("\r\n");

    /* Place and load the model. */
    int above4g = 0;
    uint64_t maddr = choose_model_addr(model_size, &above4g);
    if (!maddr) {
        uint64_t pages = (model_size + 0xFFF) >> 12;
        maddr = 0;
        fst = pages_alloc(AllocateAnyPages, pages, &maddr);
        if (fst != EFI_SUCCESS) fatal("cannot allocate model memory", fst);
    }
    print("[uefi-loader] model at ");
    print_hex(maddr);
    print(above4g ? " (above 4 GiB)\r\n" : " (below 4 GiB)\r\n");
    {
        uint64_t off = 0;
        for (int i = 0; i < nparts; i++) {
            char path[24];
            mem_copy(path, "MODEL", 5);
            int n = 5;
            if (i >= 10) path[n++] = '0' + i / 10;
            path[n++] = '0' + i % 10;
            mem_copy(path + n, ".BIN", 5);
            EFI_FILE_PROTOCOL *mf;
            fst = open_file(path, &mf);
            if (fst != EFI_SUCCESS) fatal("reopen model part", fst);
            read_into(mf, maddr + off, part_sizes[i]);
            mf->Close(mf);
            off += part_sizes[i];
            print("[uefi-loader] loaded part ");
            print_hex(i);
            print("\r\n");
        }
    }
    add_carve(maddr, ((model_size + 0xFFF) & ~0xFFFULL));

    /* Kernel ELF. */
    uint64_t ksize;
    void *kimg = read_whole("KERNEL.ELF", &ksize);
    uint64_t entry = load_kernel(kimg, ksize);
    g_bs->FreePool(kimg);
    add_carve(g_kernel_lo, g_kernel_hi - g_kernel_lo);
    print("[uefi-loader] kernel entry ");
    print_hex(entry);
    print("\r\n");

    /* Helper ELFs and the optional iwm firmware blob. */
    load_helpers();
    load_one_low("IWM9260.FW", "iwm-9260-46", 0);

    query_gop();
    if (g_fb_ok) {
        print("[uefi-loader] GOP framebuffer ");
        print_hex(g_fb_addr);
        print("\r\n");
    }

    /* Boot-data block (synthetic MBI + boot info), below 4 GiB. */
    g_bd_phys = 0xFFFFF000ULL;
    fst = pages_alloc(AllocateMaxAddress, BD_SIZE >> 12, &g_bd_phys);
    if (fst != EFI_SUCCESS) fatal("AllocatePages for boot data", fst);
    g_bd = (uint8_t *)(uintptr_t)g_bd_phys;
    mem_set(g_bd, 0, BD_SIZE);
    add_carve(g_bd_phys, BD_SIZE);
    add_carve((uint64_t)(uintptr_t)li->ImageBase, li->ImageSize);

    struct asmllm_boot_info *bi =
        (struct asmllm_boot_info *)(g_bd + BD_BOOTINFO);
    bi->magic = ASMLLM_UEFI_MAGIC;
    bi->version = ASMLLM_UEFI_VERSION;
    bi->flags = g_fb_ok ? ASMLLM_UEFI_FLAG_FB : 0;
    bi->mbi_phys = g_bd_phys + BD_MBI;
    bi->model_phys = maddr;
    bi->model_size = model_size;
    bi->loader_base = (uint64_t)(uintptr_t)li->ImageBase;
    bi->loader_size = li->ImageSize;

    print("[uefi-loader] exiting boot services, jumping to kernel\r\n");

    /* Final map -> convert -> ExitBootServices (retry on stale key). */
    int exited = 0;
    EFI_STATUS xst = 0;
    for (int tries = 0; tries < 4 && !exited; tries++) {
        uint64_t map_size, key, desc_size, total_ram = 0;
        xst = get_map(&map_size, &key, &desc_size);
        if (xst != EFI_SUCCESS) continue;
        uint32_t mmap_len = convert_map(map_size, desc_size, &total_ram);
        bi->total_ram_bytes = total_ram;
        build_mbi(cmdline, mmap_len, total_ram);
        xst = g_bs->ExitBootServices(img, key);
        if (xst == EFI_SUCCESS) exited = 1;
    }
    if (!exited) fatal("ExitBootServices", xst);

    kernel_jump(entry, g_bd_phys + BD_BOOTINFO);
    return 0; /* unreachable */
}
