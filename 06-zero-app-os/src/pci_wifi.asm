; PCI enumeration. Confirmed machines:
;   X395 20NLS0CM00: Intel AC 9260 iwm(4) 8086:2526 subsys 8086:0014 rev 29,
;                    RTL8168 re(4) 10ec:8168 subsys 17aa:5126 rev 0e.
;   T100TAL: BCM43340/2 is SDIO 02d0:a94d behind ACPI sdhci_acpi, not PCI.
; No firmware load, scan, WPA, or association. CSR_HW_REV is a real MMIO read
; on a known Intel WLAN BAR and has not been run on the X395.
bits 64
default rel

section .text
global pci_scan_report
global pci_cfg_read

extern console_write_cstr
extern console_putc
extern iwm_try_attach
extern re_try_attach
extern brcms_try_attach

; edi=bus esi=dev edx=fn ecx=off -> eax. Clobbers rdi,rsi,rdx,rcx,rax.
pci_cfg_read:
    mov     eax, 0x80000000
    shl     edi, 16
    or      eax, edi
    shl     esi, 11
    or      eax, esi
    shl     edx, 8
    or      eax, edx
    and     ecx, 0xFC
    or      eax, ecx
    mov     dx, 0xCF8
    out     dx, eax
    mov     dx, 0xCFC
    in      eax, dx
    ret

; Enable PCI memory space so CSR_HW_REV is readable. edi/esi/edx = bus/dev/fn.
pci_enable_mem:
    push    rbx
    push    r12
    push    r13
    mov     r12d, edi
    mov     r13d, esi
    mov     ebx, edx
    mov     ecx, 0x04
    call    pci_cfg_read
    or      eax, 2
    mov     r11d, eax
    mov     eax, 0x80000000
    mov     edi, r12d
    shl     edi, 16
    or      eax, edi
    mov     esi, r13d
    shl     esi, 11
    or      eax, esi
    mov     edx, ebx
    shl     edx, 8
    or      eax, edx
    or      eax, 4
    mov     dx, 0xCF8
    out     dx, eax
    mov     eax, r11d
    mov     dx, 0xCFC
    out     dx, eax
    pop     r13
    pop     r12
    pop     rbx
    ret

put_nib:
    and     eax, 0x0F
    lea     rdx, [rel hexdig]
    movzx   edi, byte [rdx + rax]
    jmp     console_putc

put_hex8:
    push    rbx
    mov     bl, al
    shr     al, 4
    call    put_nib
    mov     al, bl
    and     al, 0x0F
    call    put_nib
    pop     rbx
    ret

put_hex16:
    push    rbx
    mov     ebx, edi
    mov     eax, ebx
    shr     eax, 8
    call    put_hex8
    mov     eax, ebx
    call    put_hex8
    pop     rbx
    ret

; rbx=bus r12=dev r13=fn  (all callee-saved)
report_fn:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     edi, ebx
    mov     esi, r12d
    mov     edx, r13d
    xor     ecx, ecx
    call    pci_cfg_read
    cmp     ax, 0xFFFF
    je      .ret
    mov     r14d, eax                   ; id
    mov     edi, ebx
    mov     esi, r12d
    mov     edx, r13d
    mov     ecx, 8
    call    pci_cfg_read
    mov     r15d, eax                   ; class/rev

    lea     rdi, [rel msg_pci]
    call    console_write_cstr
    mov     eax, ebx
    call    put_hex8
    mov     edi, ':'
    call    console_putc
    mov     eax, r12d
    call    put_hex8
    mov     edi, '.'
    call    console_putc
    mov     eax, r13d
    call    put_hex8
    mov     edi, ' '
    call    console_putc
    mov     edi, r14d
    call    put_hex16
    mov     edi, ':'
    call    console_putc
    mov     edi, r14d
    shr     edi, 16
    call    put_hex16
    lea     rdi, [rel msg_class]
    call    console_write_cstr
    mov     eax, r15d
    shr     eax, 24
    call    put_hex8
    mov     edi, ':'
    call    console_putc
    mov     eax, r15d
    shr     eax, 16
    call    put_hex8

    mov     eax, r15d
    shr     eax, 24
    cmp     al, 2
    jne     .chk_sd
    mov     eax, r15d
    shr     eax, 16
    cmp     al, 0x80
    jne     .wired
    lea     rdi, [rel msg_wlan]
    call    console_write_cstr
    call    name_intel
    inc     dword [rel g_wifi_count]
    call    print_rev_subsys
    jmp     .nl
.wired:
    lea     rdi, [rel msg_wired]
    call    console_write_cstr
    call    print_rev_subsys
    jmp     .nl
.chk_sd:
    mov     eax, r15d
    shr     eax, 24
    cmp     al, 8
    jne     .chk_bay
    mov     eax, r15d
    shr     eax, 16
    cmp     al, 5
    jne     .nl
    lea     rdi, [rel msg_sdhci]
    call    console_write_cstr
    call    print_rev_subsys
    jmp     .nl
.chk_bay:
    mov     eax, r14d
    cmp     ax, 0x8086
    jne     .nl
    shr     eax, 16
    cmp     ax, 0x0F16
    je      .bay
    cmp     ax, 0x0F50
    je      .bay
    cmp     ax, 0x0F14
    jne     .nl
.bay:
    lea     rdi, [rel msg_bay]
    call    console_write_cstr
.nl:
    mov     edi, 10
    call    console_putc
    inc     dword [rel g_pci_count]
.ret:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; rbx/r12/r13 = b/d/f, r14 = id. Append a name and maybe HW_REV.
name_intel:
    push    rbx
    push    r12
    push    r13
    cmp     r14w, 0x8086
    jne     .other
    mov     eax, r14d
    shr     eax, 16
    lea     rdi, [rel id_9260]
    cmp     ax, 0x2526
    je      .say
    lea     rdi, [rel id_ax200]
    cmp     ax, 0x2723
    je      .say
    lea     rdi, [rel id_ax210]
    cmp     ax, 0x2725
    je      .say
    lea     rdi, [rel id_ax201]
    cmp     ax, 0x43F0
    je      .say
    cmp     ax, 0xA0F0
    je      .say
    lea     rdi, [rel id_ax211]
    cmp     ax, 0x51F0
    je      .say
    lea     rdi, [rel id_8265]
    cmp     ax, 0x24FD
    je      .say
    lea     rdi, [rel id_8260]
    cmp     ax, 0x24F3
    je      .say
    lea     rdi, [rel id_7265]
    cmp     ax, 0x095A
    je      .say
    cmp     ax, 0x095B
    je      .say
    lea     rdi, [rel id_intel]
    jmp     .say
.other:
    lea     rdi, [rel id_other]
.say:
    call    console_write_cstr
    cmp     r14w, 0x8086
    jne     .out
    mov     edi, ebx
    mov     esi, r12d
    mov     edx, r13d
    mov     ecx, 0x10
    call    pci_cfg_read
    test    eax, 1
    jnz     .out
    and     eax, 0xFFFFFFF0
    cmp     eax, 0xC0000000
    jb      .out
    mov     r15d, eax
    mov     edi, ebx
    mov     esi, r12d
    mov     edx, r13d
    call    pci_enable_mem
    lea     rdi, [rel msg_hwrev]
    call    console_write_cstr
    mov     eax, [r15 + 0x028]
    mov     edi, eax
    shr     edi, 16
    call    put_hex16
    mov     edi, eax
    call    put_hex16
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; rbx/r12/r13 = bus/dev/fn, r14 = vendor:device, r15 = class/rev (rev in the low byte).
; Prints " rev XX subsys VVVV:DDDD" and records an exact X395 match.
print_rev_subsys:
    push    rbx
    push    r12
    push    r13
    mov     dword [rel g_tmp_id], r14d
    mov     al, r15b
    mov     byte [rel g_tmp_rev], al
    lea     rdi, [rel msg_rev]
    call    console_write_cstr
    movzx   eax, byte [rel g_tmp_rev]
    call    put_hex8
    mov     edi, ebx
    mov     esi, r12d
    mov     edx, r13d
    mov     ecx, 0x2C
    call    pci_cfg_read
    mov     dword [rel g_tmp_sub], eax
    lea     rdi, [rel msg_sub]
    call    console_write_cstr
    mov     edi, dword [rel g_tmp_sub]
    call    put_hex16
    mov     edi, ':'
    call    console_putc
    mov     edi, dword [rel g_tmp_sub]
    shr     edi, 16
    call    put_hex16

    mov     eax, dword [rel g_tmp_id]
    cmp     ax, 0x8086
    jne     .rtl
    shr     eax, 16
    cmp     ax, 0x2526
    jne     .out
    mov     byte [rel g_saw_9260], 1
    mov     eax, dword [rel g_tmp_sub]
    cmp     ax, 0x8086
    jne     .out
    shr     eax, 16
    cmp     ax, 0x0014
    jne     .out
    cmp     byte [rel g_tmp_rev], 0x29
    jne     .out
    mov     byte [rel g_saw_9260_x395], 1
    lea     rdi, [rel msg_tag_x395]
    call    console_write_cstr
    jmp     .out
.rtl:
    mov     eax, dword [rel g_tmp_id]
    cmp     ax, 0x10EC
    jne     .out
    shr     eax, 16
    cmp     ax, 0x8168
    jne     .out
    mov     byte [rel g_saw_rtl], 1
    lea     rdi, [rel msg_rtl]
    call    console_write_cstr
    mov     eax, dword [rel g_tmp_sub]
    cmp     ax, 0x17AA
    jne     .out
    shr     eax, 16
    cmp     ax, 0x5126
    jne     .out
    cmp     byte [rel g_tmp_rev], 0x0E
    jne     .out
    mov     byte [rel g_saw_rtl_x395], 1
    lea     rdi, [rel msg_tag_x395]
    call    console_write_cstr
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

pci_scan_report:
    push    rbx
    push    rbp
    push    r12
    push    r13
    mov     dword [rel g_pci_count], 0
    mov     dword [rel g_wifi_count], 0
    mov     byte [rel g_saw_9260], 0
    mov     byte [rel g_saw_9260_x395], 0
    mov     byte [rel g_saw_rtl], 0
    mov     byte [rel g_saw_rtl_x395], 0
    lea     rdi, [rel msg_hdr]
    call    console_write_cstr
    xor     ebx, ebx
.bus:
    cmp     ebx, 8
    jae     .sum
    xor     r12d, r12d
.dev:
    cmp     r12d, 32
    jae     .nb
    mov     edi, ebx
    mov     esi, r12d
    xor     edx, edx
    xor     ecx, ecx
    call    pci_cfg_read
    cmp     ax, 0xFFFF
    je      .nd
    mov     edi, ebx
    mov     esi, r12d
    xor     edx, edx
    mov     ecx, 0x0C
    call    pci_cfg_read
    shr     eax, 16
    mov     r13d, 1
    test    al, 0x80
    jz      .fns
    mov     r13d, 8
.fns:
    xor     r13d, r13d
    ; r13 was max, reload: use r14 as limit but r14 is used inside report.
    ; Re-read header. Keep limit in a stack slot.
    jmp     .fnloop_setup
.fnloop_setup:
    mov     edi, ebx
    mov     esi, r12d
    xor     edx, edx
    mov     ecx, 0x0C
    call    pci_cfg_read
    shr     eax, 16
    mov     ebp, 1
    test    al, 0x80
    jz      .fn0
    mov     ebp, 8
.fn0:
    xor     r13d, r13d
.fn:
    cmp     r13d, ebp
    jae     .nd
    call    report_fn
    inc     r13d
    jmp     .fn
.nd:
    inc     r12d
    jmp     .dev
.nb:
    inc     ebx
    jmp     .bus
.sum:
    lea     rdi, [rel msg_sum1]
    call    console_write_cstr
    mov     eax, [rel g_pci_count]
    call    put_hex8
    lea     rdi, [rel msg_sum2]
    call    console_write_cstr
    cmp     dword [rel g_wifi_count], 0
    jne     .have
    lea     rdi, [rel msg_none]
    call    console_write_cstr
    jmp     .expect
.have:
    lea     rdi, [rel msg_honest]
    call    console_write_cstr
.expect:
    cmp     byte [rel g_saw_9260_x395], 0
    jne     .wseen
    cmp     byte [rel g_saw_9260], 0
    jne     .wother
    lea     rdi, [rel msg_x395_wifi_miss]
    jmp     .wprint
.wseen:
    lea     rdi, [rel msg_x395_wifi_seen]
    jmp     .wprint
.wother:
    lea     rdi, [rel msg_x395_wifi_other]
.wprint:
    call    console_write_cstr
    cmp     byte [rel g_saw_rtl_x395], 0
    jne     .rseen
    cmp     byte [rel g_saw_rtl], 0
    jne     .rother
    lea     rdi, [rel msg_x395_rtl_miss]
    jmp     .rprint
.rseen:
    lea     rdi, [rel msg_x395_rtl_seen]
    jmp     .rprint
.rother:
    lea     rdi, [rel msg_x395_rtl_other]
.rprint:
    call    console_write_cstr
    lea     rdi, [rel msg_t100]
    call    console_write_cstr
    lea     rdi, [rel msg_t100b]
    call    console_write_cstr
    ; rax is caller-saved, so a C callee would destroy a copy kept there.
    mov     r12, rsp
    and     rsp, -16
    call    iwm_try_attach
    call    re_try_attach
    call    brcms_try_attach
    mov     rsp, r12
.ret:
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

section .data
g_pci_count:    dd 0
g_wifi_count:   dd 0
g_saw_9260:     db 0
g_saw_9260_x395: db 0
g_saw_rtl:      db 0
g_saw_rtl_x395: db 0
g_tmp_id:       dd 0
g_tmp_sub:      dd 0
g_tmp_rev:      db 0

section .rodata
hexdig:     db "0123456789abcdef"
msg_hdr:    db "[pci] vendor:device class:subclass", 10, 0
msg_pci:    db "[pci] ", 0
msg_class:  db " class ", 0
msg_wlan:   db " wireless", 0
msg_wired:  db " ethernet", 0
msg_sdhci:  db " SDHCI", 0
msg_bay:    db " Bay Trail SDHCI PCI (T100TAL BCM43340 is ACPI SDIO, not this function)", 0
msg_rev:    db " rev ", 0
msg_sub:    db " subsys ", 0
msg_tag_x395: db " X395", 0
msg_rtl:    db " RTL8168 re(4)", 0
msg_hwrev:  db " HW_REV=", 0
msg_sum1:   db "[pci] count=0x", 0
msg_sum2:   db 10, "[wifi] ", 0
msg_none:   db "no PCI class 02:80 function.", 10, 0
msg_honest: db "wireless PCI function listed above. Firmware, scan, WPA and association are not implemented.", 10, 0
msg_x395_wifi_seen: db "[hw] X395 Wi-Fi Intel-AC-9260 iwm(4) 8086:2526 subsys 8086:0014 rev 29: seen", 10, 0
msg_x395_wifi_other: db "[hw] X395 Wi-Fi Intel-AC-9260 iwm(4) 8086:2526 subsys 8086:0014 rev 29: 9260 present, subsys/rev differ", 10, 0
msg_x395_wifi_miss: db "[hw] X395 Wi-Fi Intel-AC-9260 iwm(4) 8086:2526 subsys 8086:0014 rev 29 fw iwlwifi-9260-th-b0-jf-b0 (OpenBSD iwm-9260, not iwx): not in this PCI scan", 10, 0
msg_x395_rtl_seen: db "[hw] X395 wired RTL8168 re(4) 10ec:8168 subsys 17aa:5126 rev 0e: seen", 10, 0
msg_x395_rtl_other: db "[hw] X395 wired RTL8168 re(4) 10ec:8168 subsys 17aa:5126 rev 0e: 8168 present, subsys/rev differ", 10, 0
msg_x395_rtl_miss: db "[hw] X395 wired RTL8168 re(4) 10ec:8168 subsys 17aa:5126 rev 0e: not in this PCI scan", 10, 0
msg_t100:   db "[hw] T100TAL Wi-Fi BCM43340/2 SDIO 02d0:a94d F1@0x18000000=0x1602a94c chip 0xa94c rev 2 fw brcmfmac43340-sdio.bin", 10, 0
msg_t100b:  db "[hw] T100TAL SD host ACPI sdhci_acpi (not PCI). SDIO fn 1+2 WLAN, fn 3 BT class 02. NVRAM: EFI var nvram GUID 74b00bd9-805a-4d61-b51f-43268123d113", 10, 0
id_9260:    db " Intel-AC-9260 iwm(4)", 0
id_ax200:   db " Intel-AX200 iwx", 0
id_ax210:   db " Intel-AX210 iwx", 0
id_ax201:   db " Intel-AX201 iwx", 0
id_ax211:   db " Intel-AX211 iwx", 0
id_8265:    db " Intel-AC-8265 iwm", 0
id_8260:    db " Intel-AC-8260 iwm", 0
id_7265:    db " Intel-AC-7265 iwm", 0
id_intel:   db " Intel-WLAN", 0
id_other:   db " other-WLAN", 0
