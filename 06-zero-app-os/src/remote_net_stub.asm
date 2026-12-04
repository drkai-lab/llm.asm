; Linked only when NET=0. The pure-NASM build has no TCP stack.
bits 64
default rel

section .text
global net_chat_complete
global net_ops_init
global net_ops_status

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

section .rodata
msg_no_net:
    db "[net] TCP/TLS stack is not linked. Rebuild with: make NET=1", 10, 0
