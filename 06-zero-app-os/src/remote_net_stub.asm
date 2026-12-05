; Linked only when NET=0. The pure-NASM build has no TCP stack.
bits 64
default rel

section .text
global net_chat_complete
global net_ops_init
global net_ops_status
global iwm_try_attach
global re_try_attach
global wifi_command
global obsd_poll
global acpi_bringup

extern console_write_cstr

net_chat_complete:
    mov     eax, -1
    ret

net_ops_init:
    xor     eax, eax
    ret

net_ops_status:
    lea     rdi, [rel msg_no_net]
    jmp     console_write_cstr

iwm_try_attach:
re_try_attach:
obsd_poll:
acpi_bringup:
    ret

wifi_command:
    lea     rdi, [rel msg_wifi_stub]
    call    console_write_cstr
    mov     eax, 1
    ret

section .rodata
msg_no_net:
    db "[net] TCP/TLS stack is not linked. Rebuild with: make NET=1", 10, 0
msg_wifi_stub:
    db "[wifi] iwm(4) is in the NET=1 build. Rebuild with: make NET=1", 10, 0
