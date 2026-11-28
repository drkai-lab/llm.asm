; ============================================================================
; os/uefi_boot.inc — asm-llm UEFI boot information block layout.
;
; Contract with the UEFI loader (07-uefi-loader/bootinfo.h defines the
; same offsets for the C side — change both together). The loader hands
; the kernel a synthetic Multiboot 1 info for everything that fits in
; 32 bits (cmdline, helper modules, memory map, framebuffer); this block
; carries the one thing that does not fit: the 64-bit model location.
; ============================================================================

%define UBI_MAGIC           0x494645554C4D5341 ; "ASMLUEFI"
%define UBI_OFF_MAGIC       0
%define UBI_OFF_VERSION     8
%define UBI_OFF_FLAGS       12
%define UBI_OFF_MBI_PHYS    16
%define UBI_OFF_MODEL_PHYS  24
%define UBI_OFF_MODEL_SIZE  32
%define UBI_OFF_TOTAL_RAM   40
%define UBI_OFF_LOADER_BASE 48
%define UBI_OFF_LOADER_SIZE 56

; g_boot_mode values (boot.asm)
%define BOOT_MODE_MULTIBOOT 0
%define BOOT_MODE_UEFI      1
