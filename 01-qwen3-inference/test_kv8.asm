; ============================================================================
; test_kv8.asm — Zero-libc standalone unit test for the Phase B2 INT8 KV
; kernels (kv8_store_row / kv8_dot / kv8_saxpy in shared/transformer.asm),
; driven by scripts/test_kv8.py against a NumPy reference.
;
; BUT: the kernels are local (non-global) labels inside transformer.asm,
; ============================================================================

bits 64
default rel

%include "constants.inc"

%define N 128
%define IN_BYTES (N * 4 + N * 4 + N * 4 + N)   ; x, q, out0, kraw
%define OUT_BYTES (N + 4 + 4 + N * 4)          ; kq, scale, dot, out

extern sys_write_all
extern sys_exit_group
extern kv8_store_row
extern kv8_dot
extern kv8_saxpy

section .text
global _start

read_all:
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
.lp:
    test    r12, r12
    jz      .done
    xor     edi, edi
    mov     rsi, rbx
    mov     rdx, r12
    mov     eax, SYS_read
    syscall
    cmp     rax, -4
    je      .lp
    test    rax, rax
    jle     .done
    add     rbx, rax
    sub     r12, rax
    jmp     .lp
.done:
    pop     r12
    pop     rbx
    ret

_start:
    and     rsp, -16

    lea     rdi, [rel in_x]
    mov     rsi, IN_BYTES
    call    read_all

    ; kv8_store_row(kq, x, N, &scale)
    lea     rdi, [rel out_kq]
    lea     rsi, [rel in_x]
    mov     rdx, N
    lea     r8, [rel out_scale]
    call    kv8_store_row

    ; kv8_dot(q, kraw, N) -> out_dot
    lea     rdi, [rel in_q]
    lea     rsi, [rel in_kraw]
    mov     rdx, N
    call    kv8_dot
    vmovss  [rel out_dot], xmm0

    ; kv8_saxpy(out, kraw, N, 0.375f) with out preloaded from in_out0
    lea     rsi, [rel in_out0]
    lea     rdi, [rel out_sax]
    mov     ecx, N
.cp:
    vmovss  xmm0, [rsi]
    vmovss  [rdi], xmm0
    add     rsi, 4
    add     rdi, 4
    dec     ecx
    jnz     .cp
    lea     rdi, [rel out_sax]
    lea     rsi, [rel in_kraw]
    mov     rdx, N
    mov     eax, 0x3EC00000             ; 0.375f
    vmovd   xmm0, eax
    call    kv8_saxpy

    mov     edi, 1
    lea     rsi, [rel out_kq]
    mov     rdx, OUT_BYTES
    call    sys_write_all

    xor     edi, edi
    call    sys_exit_group

section .bss
alignb 32
in_x:       resb N * 4
in_q:       resb N * 4
in_out0:    resb N * 4
in_kraw:    resb N
out_kq:     resb N
out_scale:  resd 1
out_dot:    resd 1
out_sax:    resb N * 4
