/* ============================================================================
 * bootinfo.h — asm-llm UEFI boot information block (loader -> kernel).
 *
 * This layout is a contract with the kernel: 02-baremetal-os/uefi_boot.inc
 * defines the same offsets for the NASM side. Change both together.
 *
 * The block lives in low memory (< 4 GiB) inside the loader's boot-data
 * allocation, together with the synthetic Multiboot 1 info it points to.
 * ==========================================================================*/
#ifndef ASMLLM_BOOTINFO_H
#define ASMLLM_BOOTINFO_H

#include <stdint.h>

#define ASMLLM_UEFI_MAGIC 0x494645554C4D5341ULL /* "ASMLUEFI" */
#define ASMLLM_UEFI_VERSION 1

struct asmllm_boot_info {
    uint64_t magic;           /* +0  ASMLLM_UEFI_MAGIC */
    uint32_t version;         /* +8  ASMLLM_UEFI_VERSION */
    uint32_t flags;           /* +12 bit0: framebuffer info present in MBI */
    uint64_t mbi_phys;        /* +16 synthetic Multiboot 1 info (< 4 GiB) */
    uint64_t model_phys;      /* +24 model base (may be >= 4 GiB) */
    uint64_t model_size;      /* +32 model size in bytes */
    uint64_t total_ram_bytes; /* +40 conventional memory total (diagnostic) */
    uint64_t loader_base;     /* +48 loader image base (diagnostic) */
    uint64_t loader_size;     /* +56 loader image size (diagnostic) */
};

#define ASMLLM_UEFI_FLAG_FB 0x1u

#endif /* ASMLLM_BOOTINFO_H */
