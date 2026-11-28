/* Linker script for the asm-llm UEFI loader: ELF64 shared object at base 0
 * with page-aligned sections, later converted to PE by elf2efi.py.
 * Section VMAs become PE RVAs; keep .text.entry first so _start is the
 * first byte of .text.
 *
 * NOTE: the ELF dynamic sections (.hash/.dynsym/.dynstr/...) must be
 * their own output sections. Nesting them inside .rodata once made ld
 * ALSO emit .dynstr at the .rodata start, silently overwriting the
 * first string literals (fatal() printed fragments of symbol names). */
ENTRY(_start)
SECTIONS
{
    . = 0;
    _image_base = .;
    . = 0x1000;
    .hash : { *(.hash) }
    .gnu.hash : { *(.gnu.hash) }
    .dynsym : { *(.dynsym) }
    .dynstr : { *(.dynstr) }
    . = ALIGN(0x1000);
    .text : {
        *(.text.entry)
        *(.text*)
    }
    . = ALIGN(0x1000);
    .rodata : {
        *(.rodata*)
    }
    . = ALIGN(0x1000);
    .data : {
        *(.data*)
        *(.data.rel.ro*)
        *(.got*)
    }
    . = ALIGN(0x1000);
    .dynamic : {
        *(.dynamic)
    }
    . = ALIGN(0x1000);
    .rela.dyn : {
        *(.rela*)
    }
    . = ALIGN(0x1000);
    .bss : {
        *(.bss*)
        *(COMMON)
    }
    /DISCARD/ : {
        *(.comment)
        *(.note*)
        *(.eh_frame*)
    }
}
