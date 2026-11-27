; ============================================================================
; test_q4.asm — Zero-libc standalone unit test for the Q4_0 kernels
; (matmul_q4_0_range via the matmul_q8_0_range quant dispatch, and
; dequant_row_q4_0) against a NumPy reference (scripts/test_q4.py).
;
; Protocol: reads raw inputs from stdin, writes raw float32 outputs to stdout:
;   stdin : [64 float32 x] [8 rows x 36B Q4_0 (K=64)] [36B Q4_0 row]
;   stdout: [8 float32 matmul full range r0=0,r1=8]
;           [4 float32 matmul subrange r0=2,r1=6 (written into out+2)]
;           [64 float32 dequant_row_q4_0 output]
; ============================================================================

bits 64
default rel

%include "constants.inc"

%define IN_TOTAL_BYTES (256 + 288 + 36)
%define OUT_TOTAL_BYTES (8 * 4 + 64 * 4)

extern sys_write_all
extern sys_exit_group
extern matmul_set_quant
extern matmul_q8_0_range
extern dequant_row_q4_0

section .text
global _start

; read_all(buf=rdi, len=rsi) from stdin
read_all:
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
.lp:
    test    r12, r12
    jz      .done
    xor     edi, edi            ; stdin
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
    mov     rsi, IN_TOTAL_BYTES
    call    read_all

    ; Select Q4_0 so matmul_q8_0_range dispatches to matmul_q4_0_range
    mov     rdi, QUANT_Q4_0
    call    matmul_set_quant

    ; Full range: out[0..8) = W @ x
    lea     rdi, [rel in_w]
    lea     rsi, [rel in_x]
    lea     rdx, [rel out_mm]
    mov     rcx, 64             ; K
    xor     r8d, r8d            ; r0 = 0
    mov     r9, 8               ; r1 = 8
    call    matmul_q8_0_range

    ; Subrange: rows 2..6 into out_sub[2..6) (buffer pre-zeroed)
    lea     rdi, [rel in_w]
    lea     rsi, [rel in_x]
    lea     rdx, [rel out_sub]
    mov     rcx, 64
    mov     r8, 2
    mov     r9, 6
    call    matmul_q8_0_range

    ; Dequantize the standalone row
    lea     rdi, [rel in_row]
    lea     rsi, [rel out_dq]
    mov     rdx, 64
    call    dequant_row_q4_0

    ; Write outputs: [8 matmul][64 dequant] then subrange rows are checked
    ; by the driver from a second run layout: emit out_mm, out_dq, out_sub.
    mov     edi, 1
    lea     rsi, [rel out_mm]
    mov     rdx, OUT_TOTAL_BYTES + 8 * 4
    call    sys_write_all

    xor     edi, edi
    call    sys_exit_group

section .bss
alignb 32
in_x:       resb 256
in_w:       resb 288
in_row:     resb 36
out_mm:     resb 8 * 4
out_dq:     resb 64 * 4
out_sub:    resb 8 * 4
