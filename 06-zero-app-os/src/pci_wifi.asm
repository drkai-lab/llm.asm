; PCI enumeration and Wi-Fi identification.
; Boot log lines are the IDs to confirm a T100 (Bay Trail SDHCI; Broadcom Wi-Fi
; is SDIO behind it) or an X395 (Intel 9260 / AX200 / AX210).
; No firmware load, scan, WPA, or association. CSR_HW_REV is a real MMIO read
; on a known Intel WLAN BAR and has not been run on those machines.
bits 64
default rel

section .text
global pci_scan_report

extern console_write_cstr
extern console_putc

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
    jmp     .nl
.wired:
    lea     rdi, [rel msg_wired]
    call    console_write_cstr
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

pci_scan_report:
    push    rbx
    push    rbp
    push    r12
    push    r13
    mov     dword [rel g_pci_count], 0
    mov     dword [rel g_wifi_count], 0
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
    jmp     .ret
.have:
    lea     rdi, [rel msg_honest]
    call    console_write_cstr
.ret:
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

section .data
g_pci_count:    dd 0
g_wifi_count:   dd 0

section .rodata
hexdig:     db "0123456789abcdef"
msg_hdr:    db "[pci] vendor:device class:subclass", 10, 0
msg_pci:    db "[pci] ", 0
msg_class:  db " class ", 0
msg_wlan:   db " wireless", 0
msg_wired:  db " ethernet", 0
msg_sdhci:  db " SDHCI (T100 Broadcom Wi-Fi, if fitted, is SDIO behind this host)", 0
msg_bay:    db " Bay Trail SDHCI", 0
msg_hwrev:  db " HW_REV=", 0
msg_sum1:   db "[pci] count=0x", 0
msg_sum2:   db 10, "[wifi] ", 0
msg_none:   db "no PCI class 02:80 function. SDIO devices are not PCI functions.", 10, 0
msg_honest: db "wireless PCI function listed above. Firmware, scan, WPA and association are not implemented.", 10, 0
id_9260:    db " Intel-AC-9260 iwm (X395 candidate)", 0
id_ax200:   db " Intel-AX200 iwx", 0
id_ax210:   db " Intel-AX210 iwx", 0
id_ax201:   db " Intel-AX201 iwx", 0
id_ax211:   db " Intel-AX211 iwx", 0
id_8265:    db " Intel-AC-8265 iwm", 0
id_8260:    db " Intel-AC-8260 iwm", 0
id_7265:    db " Intel-AC-7265 iwm", 0
id_intel:   db " Intel-WLAN", 0
id_other:   db " other-WLAN", 0
