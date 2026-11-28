; ============================================================================
; os/wifi.asm — Wi-Fi device identification (Stage 3, kai/x395-net)
;
; Scans the PCI device table (built by net.asm) for wireless controllers,
; identifies known Intel WLAN parts by PCI ID, and — on real hardware —
; takes the first register-level step toward iwlwifi bring-up: enable
; MMIO decoding and read CSR_HW_REV from BAR0.
;
; HONEST STATUS (see NET-DESIGN.md, Stage 0/3):
;   * QEMU has NO Wi-Fi device emulation. Under QEMU this code can only
;     ever report "no Wi-Fi device found" — that is the expected result.
;   * The ThinkPad X395 carries an Intel Wireless-AC 9260 (8086:2526).
;     Firmware load (iwlwifi-9000 ucode), the HCMD transport, scanning,
;     association and the WPA2 supplicant are NOT implemented; they are
;     a multi-session roadmap, not a stub pretending to be a driver.
;   * Everything past PCI identification is REAL-HARDWARE-ONLY and has
;     never been executed anywhere. It is written to be safe (read-only
;     CSR access after enabling the BAR) but is unverified by design.
;
; REPL command: /wifi (dispatched from net.asm)
; ============================================================================

bits 64
default rel

%include "os_constants.inc"

extern console_write_cstr
extern vga_set_color
extern write_cstr
extern write_u64
extern pci_dev_count
extern pci_dev_table
extern pci_read32
extern pci_write32
extern print_hex

section .text

global wifi_cmd_status

; Intel iwlwifi CSR offsets (from the published iwl-csr.h layout)
%define CSR_HW_REV          0x028
%define CSR_GP_CNTRL        0x024

; ============================================================================
; void wifi_cmd_status(void) — implements the /wifi REPL command.
; ============================================================================
wifi_cmd_status:
    push    rbx
    push    r12
    push    r13
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_wifi_hdr]
    call    write_cstr
    xor     ebx, ebx                    ; device index
    xor     r13d, r13d                  ; found count
.lp:
    cmp     ebx, [rel pci_dev_count]
    jae     .done
    mov     eax, ebx
    shl     rax, 5
    lea     r12, [rel pci_dev_table]
    add     r12, rax                    ; r12 = &entry
    ; Wireless class? (base 0x02, subclass 0x80)
    cmp     byte [r12 + 3], 0x02
    jne     .next
    cmp     byte [r12 + 4], 0x80
    jne     .next
    inc     r13d
    call    wifi_report_device          ; r12 = &entry
.next:
    inc     ebx
    jmp     .lp
.done:
    test    r13d, r13d
    jnz     .out
    mov     edi, 1
    lea     rsi, [rel msg_wifi_none]
    call    write_cstr
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; wifi_report_device(r12 = &pci entry) — print identity; if the device is
; a known Intel WLAN part, attempt the (real-hardware-only) CSR read.
wifi_report_device:
    push    rbx
    push    r12
    mov     rbx, r12
    mov     edi, 1
    lea     rsi, [rel msg_wifi_found]
    call    write_cstr
    movzx   edi, byte [rbx]
    mov     esi, 2
    call    print_hex                   ; bus
    mov     edi, 1
    lea     rsi, [rel msg_colon]
    call    write_cstr
    movzx   edi, byte [rbx + 1]
    mov     esi, 2
    call    print_hex                   ; dev
    mov     edi, 1
    lea     rsi, [rel msg_dot]
    call    write_cstr
    movzx   edi, byte [rbx + 2]
    mov     esi, 1
    call    print_hex                   ; fn
    mov     edi, 1
    lea     rsi, [rel msg_two_spaces]
    call    write_cstr
    movzx   edi, word [rbx + 6]
    mov     esi, 4
    call    print_hex                   ; vendor
    mov     edi, 1
    lea     rsi, [rel msg_colon]
    call    write_cstr
    movzx   edi, word [rbx + 8]
    mov     esi, 4
    call    print_hex                   ; device
    mov     edi, 1
    lea     rsi, [rel msg_two_spaces]
    call    write_cstr
    ; Name lookup: known Intel WLAN ids
    mov     edi, 1
    cmp     word [rbx + 6], 0x8086
    jne     .generic_name
    movzx   eax, word [rbx + 8]
    lea     rsi, [rel intel_wlan_ids]
.name_lp:
    movzx   ecx, word [rsi]
    test    ecx, ecx
    jz      .generic_name
    cmp     eax, ecx
    je      .named
    add     rsi, 10                     ; entry: id u16, name ptr (8B)
    jmp     .name_lp
.named:
    mov     rsi, [rsi + 2]
    call    write_cstr
    jmp     .csr
.generic_name:
    lea     rsi, [rel msg_wifi_generic]
    call    write_cstr
.csr:
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr
    ; CSR read is only meaningful for Intel parts; others stop here.
    cmp     word [rbx + 6], 0x8086
    jne     .out
    call    wifi_intel_csr_probe        ; rbx = &entry
.out:
    pop     r12
    pop     rbx
    ret

; wifi_intel_csr_probe(rbx = &pci entry)
; REAL HARDWARE ONLY — never executed under QEMU (no such device there).
; Enables MMIO + bus mastering, maps BAR0, reads CSR_HW_REV / CSR_GP_CNTRL
; and prints them. This is the first register contact of the iwlwifi
; bring-up roadmap; no device state is modified beyond the standard PCI
; command bits every OS driver sets.
wifi_intel_csr_probe:
    push    rbx
    push    r12
    mov     r12, rbx
    movzx   edi, byte [r12]
    movzx   esi, byte [r12 + 1]
    movzx   edx, byte [r12 + 2]
    mov     ecx, 0x04
    call    pci_read32
    or      eax, 0x06                   ; MEM + BUSMASTER
    mov     r8d, eax
    movzx   edi, byte [r12]
    movzx   esi, byte [r12 + 1]
    movzx   edx, byte [r12 + 2]
    mov     ecx, 0x04
    call    pci_write32
    mov     eax, [r12 + 12]             ; BAR0 raw
    test    eax, 1                      ; I/O BAR? (WLAN BARs are MMIO)
    jnz     .bad_bar
    and     eax, 0xFFFFFFF0
    test    eax, eax
    jz      .bad_bar
    mov     [rel wifi_bar0], rax
    mov     edi, 1
    lea     rsi, [rel msg_wifi_csr]
    call    write_cstr
    mov     rax, [rel wifi_bar0]
    mov     edi, [rax + CSR_HW_REV]
    mov     esi, 8
    call    print_hex
    mov     edi, 1
    lea     rsi, [rel msg_wifi_gp]
    call    write_cstr
    mov     rax, [rel wifi_bar0]
    mov     edi, [rax + CSR_GP_CNTRL]
    mov     esi, 8
    call    print_hex
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr
    mov     edi, 1
    lea     rsi, [rel msg_wifi_todo]
    call    write_cstr
    jmp     .out
.bad_bar:
    mov     edi, 1
    lea     rsi, [rel msg_wifi_badbar]
    call    write_cstr
.out:
    pop     r12
    pop     rbx
    ret

section .rodata
msg_wifi_hdr:     db "[wifi] PCI wireless scan:", 10, 0
msg_wifi_found:   db "  ", 0
msg_wifi_none:    db "[wifi] no Wi-Fi device in the PCI table.", 10
                  db "[wifi] (expected under QEMU — it has no Wi-Fi emulation;", 10
                  db "[wifi]  the X395's Intel Wireless-AC 9260 is 8086:2526)", 10, 0
msg_wifi_generic: db "wireless network controller (unknown)", 0
msg_wifi_csr:     db "[wifi] Intel CSR_HW_REV = 0x", 0
msg_wifi_gp:      db "  CSR_GP_CNTRL = 0x", 0
msg_wifi_todo:    db "[wifi] firmware load / scan / assoc: NOT implemented (see NET-DESIGN.md roadmap)", 10, 0
msg_wifi_badbar:  db "[wifi] BAR0 is not a usable MMIO BAR; CSR probe skipped", 10, 0
msg_colon:        db ":", 0
msg_dot:          db ".", 0
msg_two_spaces:   db "  ", 0
msg_nl:           db 10, 0

name_ac9260:      db "Intel Wireless-AC 9260 (X395 built-in)", 0
name_ax200:       db "Intel Wi-Fi 6 AX200", 0
name_ax210:       db "Intel Wi-Fi 6E AX210", 0
name_ac9560:      db "Intel Wireless-AC 9560 (CNVi)", 0
name_ac8260:      db "Intel Dual Band Wireless-AC 8260", 0
name_ac8265:      db "Intel Dual Band Wireless-AC 8265", 0
name_ac7260:      db "Intel Dual Band Wireless-AC 7260", 0

align 8
; {device_id u16, name* } packed as 10-byte records (id + ptr, unaligned
; on purpose — read with movzx/mov, never as a struct overlay)
intel_wlan_ids:
    dw 0x2526
    dq name_ac9260
    dw 0x2723
    dq name_ax200
    dw 0x2725
    dq name_ax210
    dw 0x9DF0
    dq name_ac9560
    dw 0xA370
    dq name_ac9560
    dw 0x24F3
    dq name_ac8260
    dw 0x24FD
    dq name_ac8265
    dw 0x08B1
    dq name_ac7260
    dw 0

section .bss
alignb 8
wifi_bar0:        resq 1
