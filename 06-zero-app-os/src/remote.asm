; Remote OpenAI-compatible backend.
;   transport=bridge  COM2 (0x2F8) framed protocol to host/zero_remote. Pure NASM.
;   transport=net     lwIP + BearSSL when built with `make NET=1` (virtio-net in QEMU).
; backend=builtin (default) jumps straight at zapp_llm_generate_raw.
; remote_only=1 never calls the on-device model.
bits 64
default rel

%define COM2 0x2F8

section .data
align 4
global g_backend
global g_transport
global g_remote_only
g_backend:      db 0
g_transport:    db 0
g_remote_only:  db 0
g_uart_ok:      db 0
; 0 = Wi-Fi wins the default route when it links. 1 = wired (re) wins.
global g_prefer_if
g_prefer_if:    db 0
global g_sdhci_base
g_sdhci_base:   dq 0

section .bss
alignb 8
global g_endpoint
global g_model
global g_apikey
g_endpoint:     resb 192
g_model:        resb 64
g_apikey:       resb 192
g_hdr:          resb 512
g_line:         resb 180

section .text
global zapp_complete
global remote_parse_cmdline
global remote_boot_init
global remote_handle_line
global cpu_has_llm_isa

extern zapp_llm_generate_raw
extern g_ai_ready
extern g_patch_mode
extern console_write_cstr
extern serial_write_hex64
extern acpi_bringup
extern console_putc
extern timer_ns
extern g_mb_magic
extern g_mb_info
extern pci_scan_report
extern net_chat_complete
extern net_ops_init
extern net_ops_status
extern wifi_command
extern iwm_try_attach

; int cpu_has_llm_isa(void) -> eax = 1 if AVX2+FMA+F16C and OSXSAVE
cpu_has_llm_isa:
    push    rbx
    mov     eax, 1
    xor     ecx, ecx
    cpuid
    test    ecx, (1 << 12)
    jz      .no
    test    ecx, (1 << 27)
    jz      .no
    test    ecx, (1 << 28)
    jz      .no
    test    ecx, (1 << 29)
    jz      .no
    mov     eax, 7
    xor     ecx, ecx
    cpuid
    test    ebx, (1 << 5)
    jz      .no
    mov     eax, 1
    jmp     .out
.no:
    xor     eax, eax
.out:
    pop     rbx
    ret

; Same signature as zapp_llm_generate_raw.
zapp_complete:
    cmp     byte [rel g_backend], 0
    jne     .remote
    jmp     zapp_llm_generate_raw
.remote:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 40
    mov     [rsp + 0], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     [rsp + 24], rcx
    mov     [rsp + 32], r8d
    mov     [rsp + 36], r9d

    mov     rdi, rsi
    mov     rsi, rdx
    mov     edx, ecx
    mov     ecx, r8d
    ; BearSSL and lwIP are SysV C. The caller must present RSP == 0 (mod 16).
    mov     rbx, rsp
    and     rsp, -16
    cmp     byte [rel g_transport], 1
    jne     .do_bridge
    call    net_chat_complete
    jmp     .after_call
.do_bridge:
    call    bridge_complete
.after_call:
    mov     rsp, rbx
    mov     r12d, eax
    test    r12d, r12d
    jg      .stream

    cmp     byte [rel g_remote_only], 0
    jne     .hard_fail
    cmp     byte [rel g_ai_ready], 0
    je      .hard_fail
    lea     rdi, [rel msg_fallback]
    call    console_write_cstr
    mov     rdi, [rsp + 0]
    mov     rsi, [rsp + 8]
    mov     rdx, [rsp + 16]
    mov     rcx, [rsp + 24]
    mov     r8d, [rsp + 32]
    mov     r9d, [rsp + 36]
    add     rsp, 40
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    jmp     zapp_llm_generate_raw

.hard_fail:
    lea     rdi, [rel msg_fail]
    call    console_write_cstr
    mov     eax, -1
    jmp     .ep

.stream:
    mov     eax, [rsp + 24]
    dec     eax
    js      .hard_fail
    cmp     r12d, eax
    jbe     .len_ok
    mov     r12d, eax
.len_ok:
    mov     rbx, [rsp + 16]
    mov     byte [rbx + r12], 0
    mov     rax, [rbp + 16]
    test    rax, rax
    jz      .no_pt
    mov     dword [rax], 1
.no_pt:
    xor     r13d, r13d
    xor     r14d, r14d
.chunk:
    cmp     r13d, r12d
    jae     .chunk_done
    mov     eax, r12d
    sub     eax, r13d
    cmp     eax, 32
    jbe     .ns
    mov     eax, 32
.ns:
    mov     r15d, eax
    mov     rax, [rbp + 32]
    test    rax, rax
    jz      .nocb
    lea     rdi, [rbx + r13]
    mov     esi, r15d
    mov     edx, r14d
    mov     rcx, [rbp + 48]
    call    rax
    test    eax, eax
    jnz     .abort
.nocb:
    add     r13d, r15d
    inc     r14d
    jmp     .chunk
.abort:
    mov     eax, -2
    jmp     .ep
.chunk_done:
    mov     rax, [rbp + 24]
    test    rax, rax
    jz      .nogt
    mov     dword [rax], r14d
.nogt:
    mov     eax, r12d
.ep:
    add     rsp, 40
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; ---- COM2 UART -----------------------------------------------------------
uart_init:
    mov     dx, COM2 + 1
    xor     al, al
    out     dx, al
    mov     dx, COM2 + 3
    mov     al, 0x80
    out     dx, al
    mov     dx, COM2
    mov     al, 1
    out     dx, al
    mov     dx, COM2 + 1
    xor     al, al
    out     dx, al
    mov     dx, COM2 + 3
    mov     al, 0x03
    out     dx, al
    mov     dx, COM2 + 2
    mov     al, 0xC7
    out     dx, al
    mov     dx, COM2 + 4
    mov     al, 0x0B
    out     dx, al
    mov     dx, COM2 + 5
    in      al, dx
    cmp     al, 0xFF
    je      .absent
    mov     byte [rel g_uart_ok], 1
    mov     eax, 1
    ret
.absent:
    mov     byte [rel g_uart_ok], 0
    xor     eax, eax
    ret

; rsi = timeout ms -> eax byte or -1. Preserves rbx, r12.
uart_getc:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     r12, rsi
    call    timer_ns
    mov     rbx, rax
    mov     rax, r12
    imul    rax, rax, 1000000
    add     rbx, rax
.lp:
    mov     dx, COM2 + 5
    in      al, dx
    cmp     al, 0xFF
    je      .no
    test    al, 1
    jz      .time
    mov     dx, COM2
    xor     eax, eax
    in      al, dx
    jmp     .out
.time:
    call    timer_ns
    cmp     rax, rbx
    jb      .lp
.no:
    mov     eax, -1
.out:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

uart_putc:
    ; dil = byte
    push    rbx
    mov     bl, dil
.wait:
    mov     dx, COM2 + 5
    in      al, dx
    test    al, 0x20
    jz      .wait
    mov     dx, COM2
    mov     al, bl
    out     dx, al
    pop     rbx
    ret

; rdi=ptr rdx=len
uart_write:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rdx
.lp:
    test    r12, r12
    jz      .done
    movzx   edi, byte [rbx]
    call    uart_putc
    inc     rbx
    dec     r12
    jmp     .lp
.done:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

; rsi=dst rdx=cap rcx=timeout ms -> eax length or -1. Strips CR.
read_line:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     r12, rsi
    mov     r13, rdx
    mov     r14, rcx
    xor     ebx, ebx
.lp:
    mov     rsi, r14
    call    uart_getc
    cmp     eax, -1
    je      .fail
    cmp     al, 10
    je      .done
    cmp     al, 13
    je      .lp
    cmp     rbx, r13
    jae     .lp
    mov     [r12 + rbx], al
    inc     rbx
    jmp     .lp
.done:
    mov     byte [r12 + rbx], 0
    mov     eax, ebx
    jmp     .out
.fail:
    mov     byte [r12], 0
    mov     eax, -1
.out:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; rdi=dst rdx=len rcx=timeout -> eax 0 ok, -1 fail
read_exact:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     r12, rdi
    mov     r13, rdx
    mov     r14, rcx
    xor     ebx, ebx
.lp:
    cmp     rbx, r13
    jae     .ok
    mov     rsi, r14
    call    uart_getc
    cmp     eax, -1
    je      .bad
    mov     [r12 + rbx], al
    inc     rbx
    jmp     .lp
.ok:
    xor     eax, eax
    jmp     .out
.bad:
    mov     eax, -1
.out:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; append cstr rsi onto g_hdr, rbx = length. returns via rbx.
hdr_add:
    push    r12
    push    r13
    lea     r13, [rel g_hdr]
    mov     r12, rsi
.lp:
    movzx   eax, byte [r12]
    test    al, al
    jz      .done
    cmp     rbx, 500
    jae     .done
    mov     [r13 + rbx], al
    inc     rbx
    inc     r12
    jmp     .lp
.done:
    pop     r13
    pop     r12
    ret

hdr_add_u32:
    ; edi = value, rbx = length
    push    r12
    push    r13
    sub     rsp, 24
    mov     eax, edi
    lea     r12, [rsp + 23]
    mov     byte [r12], 0
    test    eax, eax
    jnz     .div
    dec     r12
    mov     byte [r12], '0'
    jmp     .emit
.div:
    test    eax, eax
    jz      .emit
    xor     edx, edx
    mov     ecx, 10
    div     ecx
    add     dl, '0'
    dec     r12
    mov     [r12], dl
    jmp     .div
.emit:
    mov     rsi, r12
    call    hdr_add
    add     rsp, 24
    pop     r13
    pop     r12
    ret

; rdi=prompt rsi=out edx=max ecx=max_tokens -> eax length or -1
bridge_complete:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 32
    mov     r12, rdi                    ; prompt
    mov     r13, rsi                    ; out
    mov     r14d, edx                   ; max
    mov     r15d, ecx                   ; tokens
    cmp     byte [rel g_uart_ok], 0
    jne     .uart_ready
    call    uart_init
    test    eax, eax
    jnz     .uart_ready
    lea     rdi, [rel msg_no_uart]
    call    console_write_cstr
    mov     eax, -1
    jmp     .out
.uart_ready:
    mov     rdi, r12
    call    cstr_len
    mov     [rsp], eax                  ; prompt len
    xor     ebx, ebx
    lea     rsi, [rel s_zreq]
    call    hdr_add
    lea     rsi, [rel s_m]
    call    hdr_add
    lea     rsi, [rel g_model]
    cmp     byte [rsi], 0
    jne     .m_ok
    lea     rsi, [rel s_dash]
.m_ok:
    call    hdr_add
    lea     rsi, [rel s_nl]
    call    hdr_add
    lea     rsi, [rel s_b]
    call    hdr_add
    lea     rsi, [rel g_endpoint]
    cmp     byte [rsi], 0
    jne     .b_ok
    lea     rsi, [rel s_dash]
.b_ok:
    call    hdr_add
    lea     rsi, [rel s_nl]
    call    hdr_add
    lea     rsi, [rel s_k]
    call    hdr_add
    lea     rsi, [rel g_apikey]
    cmp     byte [rsi], 0
    jne     .k_ok
    lea     rsi, [rel s_dash]
.k_ok:
    call    hdr_add
    lea     rsi, [rel s_nl]
    call    hdr_add
    lea     rsi, [rel s_t]
    call    hdr_add
    mov     edi, r15d
    call    hdr_add_u32
    lea     rsi, [rel s_nl]
    call    hdr_add
    lea     rsi, [rel s_n]
    call    hdr_add
    mov     edi, [rsp]
    call    hdr_add_u32
    lea     rsi, [rel s_nl]
    call    hdr_add

    lea     rdi, [rel msg_bridge_send]
    call    console_write_cstr
    lea     rdi, [rel g_hdr]
    mov     rdx, rbx
    call    uart_write
    mov     rdi, r12
    mov     edx, [rsp]
    call    uart_write

    lea     rsi, [rel g_line]
    mov     rdx, 160
    mov     rcx, 30000
    call    read_line
    cmp     eax, -1
    je      .io
    lea     rdi, [rel g_line]
    lea     rsi, [rel s_zerr]
    call    cstr_eq
    test    eax, eax
    jz      .not_err
    lea     rsi, [rel g_line]
    mov     rdx, 160
    mov     rcx, 2000
    call    read_line
    lea     rdi, [rel msg_zerr]
    call    console_write_cstr
    lea     rdi, [rel g_line]
    call    console_write_cstr
    mov     edi, 10
    call    console_putc
    mov     eax, -1
    jmp     .out
.not_err:
    lea     rdi, [rel g_line]
    lea     rsi, [rel s_zok]
    call    cstr_eq
    test    eax, eax
    jz      .io
    lea     rsi, [rel g_line]
    mov     rdx, 160
    mov     rcx, 5000
    call    read_line
    cmp     eax, 2
    jl      .io
    lea     rdi, [rel g_line]
    lea     rsi, [rel s_n]
    mov     edx, 2
    call    cstr_prefix
    test    eax, eax
    jz      .io
    lea     rdi, [rel g_line + 2]
    call    parse_u32
    mov     ebx, eax                    ; body length
    test    ebx, ebx
    jle     .io
    mov     eax, r14d
    dec     eax
    cmp     ebx, eax
    jbe     .take
    mov     ebx, eax
.take:
    mov     rdi, r13
    mov     edx, ebx
    mov     rcx, 10000
    call    read_exact
    test    eax, eax
    jnz     .io
    mov     byte [r13 + rbx], 0
    lea     rdi, [rel msg_bridge_got]
    call    console_write_cstr
    mov     eax, ebx
    jmp     .out
.io:
    lea     rdi, [rel msg_bridge_io]
    call    console_write_cstr
    mov     eax, -1
.out:
    add     rsp, 32
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

cstr_len:
    xor     eax, eax
.lp:
    cmp     byte [rdi + rax], 0
    je      .done
    inc     eax
    cmp     eax, 48000
    jb      .lp
.done:
    ret

cstr_eq:
    ; rdi, rsi -> eax 1 if equal
.lp:
    movzx   eax, byte [rdi]
    movzx   ecx, byte [rsi]
    cmp     al, cl
    jne     .no
    test    al, al
    jz      .yes
    inc     rdi
    inc     rsi
    jmp     .lp
.yes:
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

cstr_prefix:
    ; rdi, rsi, edx=n -> eax 1 if prefix
    test    edx, edx
    jz      .yes
.lp:
    movzx   eax, byte [rdi]
    movzx   ecx, byte [rsi]
    cmp     al, cl
    jne     .no
    inc     rdi
    inc     rsi
    dec     edx
    jnz     .lp
.yes:
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

parse_u32:
    xor     eax, eax
.lp:
    movzx   ecx, byte [rdi]
    cmp     cl, '0'
    jb      .done
    cmp     cl, '9'
    ja      .done
    imul    eax, eax, 10
    sub     cl, '0'
    movzx   ecx, cl
    add     eax, ecx
    inc     rdi
    jmp     .lp
.done:
    ret

; copy rsi to rdi, cap in edx including NUL
copy_cap:
    xor     ecx, ecx
    dec     edx
    js      .z
.lp:
    cmp     ecx, edx
    jae     .z
    movzx   eax, byte [rsi + rcx]
    mov     [rdi + rcx], al
    test    al, al
    jz      .out
    inc     ecx
    jmp     .lp
.z:
    mov     byte [rdi + rcx], 0
.out:
    ret

; ---------------------------------------------------------------------------
; Command line (Multiboot) and the shell.
; ---------------------------------------------------------------------------
remote_parse_cmdline:
    push    rbx
    push    r12
    cmp     dword [rel g_mb_magic], 0x2BADB002
    jne     .done
    mov     eax, [rel g_mb_info]
    test    eax, eax
    jz      .done
    test    dword [rax], 4
    jz      .done
    mov     r12d, [rax + 16]
    test    r12d, r12d
    jz      .done
.scan:
    movzx   eax, byte [r12]
    test    al, al
    jz      .finish
    cmp     al, ' '
    je      .sp
    mov     rdi, r12
    lea     rsi, [rel k_backend_remote]
    call    cstr_prefix_tok
    test    eax, eax
    jz      .c1
    mov     byte [rel g_backend], 1
    jmp     .skip
.c1:
    mov     rdi, r12
    lea     rsi, [rel k_backend_builtin]
    call    cstr_prefix_tok
    test    eax, eax
    jz      .c2
    mov     byte [rel g_backend], 0
    mov     byte [rel g_remote_only], 0
    jmp     .skip
.c2:
    mov     rdi, r12
    lea     rsi, [rel k_remote_only]
    call    cstr_prefix_tok
    test    eax, eax
    jz      .c3
    mov     byte [rel g_remote_only], 1
    mov     byte [rel g_backend], 1
    jmp     .skip
.c3:
    mov     rdi, r12
    lea     rsi, [rel k_tr_bridge]
    call    cstr_prefix_tok
    test    eax, eax
    jz      .c4
    mov     byte [rel g_transport], 0
    jmp     .skip
.c4:
    mov     rdi, r12
    lea     rsi, [rel k_tr_net]
    call    cstr_prefix_tok
    test    eax, eax
    jz      .c5
    mov     byte [rel g_transport], 1
    jmp     .skip
.c5:
    mov     rdi, r12
    lea     rsi, [rel k_tr_wifi]
    call    cstr_prefix_tok
    test    eax, eax
    jz      .c5b
    mov     byte [rel g_transport], 1
    jmp     .skip
.c5b:
    mov     rdi, r12
    lea     rsi, [rel k_prefer_wired]
    call    cstr_prefix_tok
    test    eax, eax
    jz      .c5c
    mov     byte [rel g_prefer_if], 1
    jmp     .skip
.c5c:
    mov     rdi, r12
    lea     rsi, [rel k_prefer_wifi]
    call    cstr_prefix_tok
    test    eax, eax
    jz      .c5d
    mov     byte [rel g_prefer_if], 0
    jmp     .skip
.c5d:
    mov     rdi, r12
    lea     rsi, [rel k_sdhci]
    mov     edx, 6
    call    cstr_prefix
    test    eax, eax
    jz      .c6
    lea     rsi, [r12 + 6]
    call    parse_hex64
    mov     [rel g_sdhci_base], rax
    jmp     .skip
.c6:
    mov     rdi, r12
    lea     rsi, [rel k_endpoint]
    mov     edx, 9
    call    cstr_prefix
    test    eax, eax
    jz      .c7
    lea     rsi, [r12 + 9]
    lea     rdi, [rel g_endpoint]
    mov     edx, 192
    call    copy_tok
    jmp     .skip
.c7:
    mov     rdi, r12
    lea     rsi, [rel k_model]
    mov     edx, 6
    call    cstr_prefix
    test    eax, eax
    jz      .c8
    lea     rsi, [r12 + 6]
    lea     rdi, [rel g_model]
    mov     edx, 64
    call    copy_tok
    jmp     .skip
.c8:
    mov     rdi, r12
    lea     rsi, [rel k_apikey]
    mov     edx, 7
    call    cstr_prefix
    test    eax, eax
    jz      .c9
    lea     rsi, [r12 + 7]
    lea     rdi, [rel g_apikey]
    mov     edx, 192
    call    copy_tok
    jmp     .skip
.c9:
    mov     rdi, r12
    lea     rsi, [rel k_patch_on]
    call    cstr_prefix_tok
    test    eax, eax
    jz      .skip
    mov     byte [rel g_patch_mode], 1
.skip:
    movzx   eax, byte [r12]
    test    al, al
    jz      .finish
    cmp     al, ' '
    je      .sp
    inc     r12
    jmp     .skip
.sp:
    inc     r12
    jmp     .scan
.finish:
    cmp     byte [rel g_model], 0
    jne     .done
    lea     rdi, [rel g_model]
    lea     rsi, [rel s_default_model]
    mov     edx, 64
    call    copy_cap
.done:
    pop     r12
    pop     rbx
    ret

; rsi -> hex (optional 0x). Returns rax.
parse_hex64:
    xor     rax, rax
    cmp     byte [rsi], '0'
    jne     .dig
    cmp     byte [rsi + 1], 'x'
    je      .px
    cmp     byte [rsi + 1], 'X'
    jne     .dig
.px:
    add     rsi, 2
.dig:
    movzx   ecx, byte [rsi]
    cmp     cl, '0'
    jb      .done
    cmp     cl, '9'
    jbe     .dec
    cmp     cl, 'a'
    jb      .up
    cmp     cl, 'f'
    ja      .done
    sub     cl, 'a' - 10
    jmp     .acc
.up:
    cmp     cl, 'A'
    jb      .done
    cmp     cl, 'F'
    ja      .done
    sub     cl, 'A' - 10
    jmp     .acc
.dec:
    sub     cl, '0'
.acc:
    shl     rax, 4
    or      rax, rcx
    inc     rsi
    jmp     .dig
.done:
    ret

; copy until space or NUL
copy_tok:
    xor     ecx, ecx
    dec     edx
.lp:
    cmp     ecx, edx
    jae     .z
    movzx   eax, byte [rsi + rcx]
    test    al, al
    jz      .z
    cmp     al, ' '
    je      .z
    mov     [rdi + rcx], al
    inc     ecx
    jmp     .lp
.z:
    mov     byte [rdi + rcx], 0
    ret

; prefix match of the whole token (next char is end or space)
cstr_prefix_tok:
    push    r12
    mov     r12, rdi
.lp:
    movzx   eax, byte [rsi]
    test    al, al
    jz      .end
    movzx   ecx, byte [r12]
    cmp     al, cl
    jne     .no
    inc     rsi
    inc     r12
    jmp     .lp
.end:
    movzx   eax, byte [r12]
    test    al, al
    jz      .yes
    cmp     al, ' '
    je      .yes
.no:
    xor     eax, eax
    pop     r12
    ret
.yes:
    mov     eax, 1
    pop     r12
    ret

remote_boot_init:
    push    rbx
    lea     rdi, [rel msg_safety]
    call    console_write_cstr
    lea     rdi, [rel msg_status]
    call    console_write_cstr
    cmp     byte [rel g_backend], 0
    jne     .rb
    lea     rdi, [rel s_builtin]
    jmp     .rb_p
.rb:
    lea     rdi, [rel s_remote]
.rb_p:
    call    console_write_cstr
    lea     rdi, [rel msg_tr]
    call    console_write_cstr
    cmp     byte [rel g_transport], 0
    jne     .tn
    lea     rdi, [rel s_bridge]
    jmp     .tn_p
.tn:
    lea     rdi, [rel s_net]
.tn_p:
    call    console_write_cstr
    mov     edi, 10
    call    console_putc
    cmp     byte [rel g_remote_only], 0
    je      .pci
    lea     rdi, [rel msg_ronly]
    call    console_write_cstr
.pci:
    call    pci_scan_report
    cmp     byte [rel g_prefer_if], 0
    je      .sdhci
    lea     rdi, [rel msg_prefer_wired]
    call    console_write_cstr
.sdhci:
    cmp     qword [rel g_sdhci_base], 0
    je      .after_sdhci
    lea     rdi, [rel msg_sdhci]
    call    console_write_cstr
    mov     rdi, [rel g_sdhci_base]
    call    serial_write_hex64
    mov     edi, 10
    call    console_putc
.after_sdhci:
    mov     rbx, rsp
    and     rsp, -16
    call    acpi_bringup
    mov     rsp, rbx
    cmp     byte [rel g_transport], 1
    jne     .out
    call    net_ops_init
.out:
    pop     rbx
    ret

; rdi = line -> eax 1 if this shell command was ours
remote_handle_line:
    push    rbx
    mov     rbx, rdi
.skip:
    movzx   eax, byte [rbx]
    cmp     al, ' '
    je      .sk1
    cmp     al, '/'
    jne     .body
.sk1:
    inc     rbx
    jmp     .skip
.body:
    mov     rdi, rbx
    lea     rsi, [rel c_backend_b]
    call    cstr_eq
    test    eax, eax
    jz      .h1
    mov     byte [rel g_backend], 0
    mov     byte [rel g_remote_only], 0
    lea     rdi, [rel msg_set_b]
    call    console_write_cstr
    jmp     .yes
.h1:
    mov     rdi, rbx
    lea     rsi, [rel c_backend_r]
    call    cstr_eq
    test    eax, eax
    jz      .h2
    mov     byte [rel g_backend], 1
    lea     rdi, [rel msg_set_r]
    call    console_write_cstr
    jmp     .yes
.h2:
    mov     rdi, rbx
    lea     rsi, [rel c_backend]
    call    cstr_eq
    test    eax, eax
    jz      .h3
    call    remote_print_status_short
    jmp     .yes
.h3:
    mov     rdi, rbx
    lea     rsi, [rel c_tr_b]
    call    cstr_eq
    test    eax, eax
    jz      .h4
    mov     byte [rel g_transport], 0
    lea     rdi, [rel msg_set_bridge]
    call    console_write_cstr
    jmp     .yes
.h4:
    mov     rdi, rbx
    lea     rsi, [rel c_tr_n]
    call    cstr_eq
    test    eax, eax
    jz      .h5
    mov     byte [rel g_transport], 1
    lea     rdi, [rel msg_set_net]
    call    console_write_cstr
    jmp     .yes
.h5:
    mov     rdi, rbx
    lea     rsi, [rel c_tr_w]
    call    cstr_eq
    test    eax, eax
    jz      .h6
    mov     byte [rel g_transport], 1
    lea     rdi, [rel msg_set_wifi]
    call    console_write_cstr
    jmp     .yes
.h6:
    mov     rdi, rbx
    lea     rsi, [rel c_endpoint]
    mov     edx, 9
    call    cstr_prefix
    test    eax, eax
    jz      .h7
    lea     rsi, [rbx + 9]
    lea     rdi, [rel g_endpoint]
    mov     edx, 192
    call    copy_cap
    lea     rdi, [rel msg_set_ep]
    call    console_write_cstr
    lea     rdi, [rel g_endpoint]
    call    console_write_cstr
    mov     edi, 10
    call    console_putc
    jmp     .yes
.h7:
    mov     rdi, rbx
    lea     rsi, [rel c_model]
    mov     edx, 6
    call    cstr_prefix
    test    eax, eax
    jz      .h8
    lea     rsi, [rbx + 6]
    lea     rdi, [rel g_model]
    mov     edx, 64
    call    copy_cap
    lea     rdi, [rel msg_set_model]
    call    console_write_cstr
    jmp     .yes
.h8:
    mov     rdi, rbx
    lea     rsi, [rel c_apikey]
    mov     edx, 7
    call    cstr_prefix
    test    eax, eax
    jz      .h9
    lea     rsi, [rbx + 7]
    lea     rdi, [rel g_apikey]
    mov     edx, 192
    call    copy_cap
    lea     rdi, [rel msg_set_key]
    call    console_write_cstr
    jmp     .yes
.h9:
    mov     rdi, rbx
    lea     rsi, [rel c_pci]
    call    cstr_eq
    test    eax, eax
    jz      .h10
    call    pci_scan_report
    jmp     .yes
.h10:
    mov     rdi, rbx
    lea     rsi, [rel c_wifi]
    mov     edx, 4
    call    cstr_prefix
    test    eax, eax
    jz      .h11
    mov     rdi, rbx
    push    r12
    mov     r12, rsp
    and     rsp, -16
    call    wifi_command
    mov     rsp, r12
    pop     r12
    jmp     .yes
.h11:
    mov     rdi, rbx
    lea     rsi, [rel c_net]
    call    cstr_eq
    test    eax, eax
    jz      .h12
    call    net_ops_status
    jmp     .yes
.h12:
    mov     rdi, rbx
    lea     rsi, [rel c_remote]
    call    cstr_eq
    test    eax, eax
    jz      .no
    call    remote_print_status_short
    jmp     .yes
.no:
    xor     eax, eax
    jmp     .leave
.yes:
    mov     eax, 1
.leave:
    pop     rbx
    ret

remote_print_status_short:
    lea     rdi, [rel msg_status]
    call    console_write_cstr
    cmp     byte [rel g_backend], 0
    jne     .r
    lea     rdi, [rel s_builtin]
    jmp     .p
.r:
    lea     rdi, [rel s_remote]
.p:
    call    console_write_cstr
    lea     rdi, [rel msg_model]
    call    console_write_cstr
    lea     rdi, [rel g_model]
    call    console_write_cstr
    mov     edi, 10
    call    console_putc
    ret

section .rodata
s_zreq:     db "ZREQ1", 10, 0
s_zok:      db "ZOK1", 0
s_zerr:     db "ZERR1", 0
s_m:        db "M:", 0
s_b:        db "B:", 0
s_k:        db "K:", 0
s_t:        db "T:", 0
s_n:        db "N:", 0
s_nl:       db 10, 0
s_dash:     db "-", 0
s_default_model: db "gpt-4o-mini", 0
s_builtin:  db "builtin", 0
s_remote:   db "remote", 0
s_bridge:   db "bridge", 0
s_net:      db "net", 0

k_backend_remote:  db "backend=remote", 0
k_backend_builtin: db "backend=builtin", 0
k_remote_only:     db "remote_only=1", 0
k_tr_bridge:       db "transport=bridge", 0
k_tr_net:          db "transport=net", 0
k_tr_wifi:         db "transport=wifi", 0
k_prefer_wired:    db "prefer=wired", 0
k_prefer_wifi:     db "prefer=wifi", 0
k_sdhci:           db "sdhci=", 0
k_endpoint:        db "endpoint=", 0
k_model:           db "model=", 0
k_apikey:          db "apikey=", 0
k_patch_on:        db "patchmode=on", 0

c_backend:   db "backend", 0
c_backend_b: db "backend builtin", 0
c_backend_r: db "backend remote", 0
c_tr_b:      db "transport bridge", 0
c_tr_n:      db "transport net", 0
c_tr_w:      db "transport wifi", 0
c_endpoint:  db "endpoint ", 0
c_model:     db "model ", 0
c_apikey:    db "apikey ", 0
c_pci:       db "pci", 0
c_wifi:      db "wifi", 0
c_net:       db "net", 0
c_remote:    db "remote", 0

msg_fallback: db "[remote] unavailable, falling back to built-in MiniCPM5-2B", 10, 0
msg_fail:     db "[remote] unavailable and the built-in model will not be used", 10, 0
msg_no_uart:  db "[remote] COM2 has no UART (bridge needs a second serial port)", 10, 0
msg_bridge_send: db "[remote] bridge request", 10, 0
msg_bridge_got:  db "[remote] bridge response ok", 10, 0
msg_bridge_io:   db "[remote] bridge I/O failed", 10, 0
msg_zerr:        db "[remote] bridge error: ", 0
msg_safety:      db "[safety] read-only boot: no storage drivers, no EFI var writes", 10, 0
msg_status:      db "[remote] backend=", 0
msg_tr:          db " transport=", 0
msg_model:       db " model=", 0
msg_ronly:       db "[remote] remote-only: on-device MiniCPM5-2B will not run", 10, 0
msg_set_b:       db "[remote] backend=builtin", 10, 0
msg_set_r:       db "[remote] backend=remote", 10, 0
msg_set_bridge:  db "[remote] transport=bridge (COM2 host helper)", 10, 0
msg_set_net:     db "[remote] transport=net (lwIP/TLS, make NET=1)", 10, 0
msg_set_wifi:    db "[remote] transport=wifi (iwm netif when associated, else virtio)", 10, 0
msg_prefer_wired: db "[net] prefer=wired (re0 keeps the default route)", 10, 0
msg_sdhci:   db "[sdhci] MMIO override ", 0
msg_set_ep:      db "[remote] endpoint=", 0
msg_set_model:   db "[remote] model set", 10, 0
msg_set_key:     db "[remote] apikey stored in RAM (not logged)", 10, 0
msg_wifi_cmd:    db "[wifi] no association. X395 is iwm(4) 8086:2526 (not iwx). T100TAL is SDIO BCM43340 02d0:a94d. See the boot [hw] lines.", 10, 0
