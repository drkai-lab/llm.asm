/* ============================================================================
 * crt0.S — UEFI entry stub + kernel jump trampoline.
 *
 * _start is entered per the MS x64 ABI (rcx = ImageHandle, rdx =
 * SystemTable). The PE image carries a base-relocation table (generated
 * by elf2efi.py from the ELF .rela.dyn), so the firmware has already
 * fixed up absolute addresses; relocate() below re-applies the same
 * R_X86_64_RELATIVE fixups by assignment, which is idempotent and keeps
 * the image correct even if a firmware skipped PE relocation.
 * ==========================================================================*/
    .section .text.entry
    .globl _start
_start:
    push %r12
    push %r13
    push %rbx
    mov %rcx, %r12
    mov %rdx, %r13
    lea _image_base(%rip), %rdi
    lea _DYNAMIC(%rip), %rsi
    call relocate
    mov %r12, %rdi
    mov %r13, %rsi
    call efi_main
    pop %rbx
    pop %r13
    pop %r12
    ret

    .text
    /* void kernel_jump(rdi = entry, rsi = bootinfo)
     * Kernel entry contract: RDI = RCX = boot info physical address,
     * interrupts off. Never returns. */
    .globl kernel_jump
kernel_jump:
    cli
    mov %rdi, %rax
    mov %rsi, %rcx
    mov %rsi, %rdi
    jmp *%rax

    .section .note.GNU-stack,"",@progbits
