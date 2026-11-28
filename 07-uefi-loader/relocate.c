/* Self-relocation pass for the loader image (see crt0.S). Applies
 * R_X86_64_RELATIVE entries from the ELF dynamic table by assignment
 * (stored = image_base + addend), which is idempotent with respect to
 * the firmware's own PE base relocations. */
#include <stdint.h>
#include <stddef.h>

typedef struct { uint64_t tag; uint64_t val; } Elf64_Dyn;
typedef struct { uint64_t off; uint64_t info; int64_t add; } Elf64_Rela;

#define DT_RELA 7
#define DT_RELASZ 8
#define R_X86_64_RELATIVE 8

void relocate(uint64_t base, Elf64_Dyn *dyn)
{
    Elf64_Rela *rela = NULL;
    uint64_t relasz = 0;
    for (Elf64_Dyn *d = dyn; d->tag != 0; d++) {
        if (d->tag == DT_RELA) rela = (Elf64_Rela *)(base + d->val);
        if (d->tag == DT_RELASZ) relasz = d->val;
    }
    if (!rela) return;
    for (uint64_t i = 0; i < relasz / sizeof(Elf64_Rela); i++) {
        if ((rela[i].info & 0xffffffff) == R_X86_64_RELATIVE)
            *(uint64_t *)(base + rela[i].off) = base + (uint64_t)rela[i].add;
    }
}
