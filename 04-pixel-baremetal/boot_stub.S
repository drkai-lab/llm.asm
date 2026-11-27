// Minimal AArch64 bare-metal boot stub for QEMU 'virt' machine.
// Loaded by QEMU at 0x40080000 (default kernel load address for -kernel
// with a raw binary / ELF). Prints a banner to the PL011 UART at
// 0x09000000, then parks in a WFE loop.
//
// This proves only that a generic AArch64 image can boot and do MMIO
// UART output on QEMU virt. It says nothing about Tensor hardware.

    .section .text.boot, "ax"
    .global _start
_start:
    // Set up a small stack (QEMU virt DRAM starts at 0x40000000).
    ldr     x0, =0x40090000
    mov     sp, x0

    // Print banner string.
    ldr     x1, =msg
1:  ldrb    w2, [x1], #1
    cbz     w2, 2f
    bl      uart_putc
    b       1b
2:
    // Park forever.
3:  wfe
    b       3b

// uart_putc: write byte in w2 to PL011, waiting for TX FIFO space.
// PL011: DR at +0x00, FR at +0x18, TXFF = bit 5 of FR.
uart_putc:
    ldr     x3, =0x09000000
4:  ldr     w4, [x3, #0x18]
    tbnz    w4, #5, 4b
    strb    w2, [x3]
    ret

    .section .rodata
msg:
    .asciz "llm-os pixel-baremetal stub: hello from AArch64 on QEMU virt\r\n"
