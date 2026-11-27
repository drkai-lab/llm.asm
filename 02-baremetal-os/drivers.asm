; ============================================================================
; os/drivers.asm — Pure x86-64 Bare-Metal Hardware Drivers
;
;   1. COM1 Serial UART (0x3F8, 115200 8N1) — raw UTF-8 TX & RX
;   2. VGA Text Mode (0xB8000, 80x25, color attributes, HW cursor, scrolling,
;      clean UTF-8 decoder with Cyrillic transliteration on VGA)
;   3. PS/2 Keyboard Controller (0x60/0x64 polling, scancode set 1 -> ASCII)
;   4. PIT Channel 2 + RDTSC calibrated nanosecond timer & microsecond delay
;   5. QEMU / Bochs / ACPI clean poweroff
; ============================================================================

bits 64
default rel

%include "os_constants.inc"

section .text

global serial_init
global serial_putc
global serial_try_getc
global fbcon_init
global g_fb_active
global fb_draw_saturn
global fb_hline
global fb_set_cursor
global fb_write_right
global fb_get_cols
global vga_clear
global vga_set_color
global vga_putc_utf8
global console_write
global console_write_cstr
global console_putc
global console_readline
global ps2_try_getc
global pit_delay_us
global timer_init
global timer_ns
global qemu_shutdown
global g_tsc_hz
global g_tsc_mhz

extern g_boot_tsc
extern g_mb_magic

; ============================================================================
; 1. COM1 Serial Driver (0x3F8, 115200 8N1)
; ============================================================================
serial_init:
    mov     dx, COM1_IER
    xor     al, al
    out     dx, al                      ; Disable interrupts

    mov     dx, COM1_LCR
    mov     al, 0x80                    ; Enable DLAB
    out     dx, al

    mov     dx, COM1_PORT
    mov     al, 0x01                    ; Divisor low = 1 (115200 baud)
    out     dx, al
    mov     dx, COM1_IER
    xor     al, al                      ; Divisor high = 0
    out     dx, al

    mov     dx, COM1_LCR
    mov     al, 0x03                    ; 8 bits, no parity, 1 stop bit, DLAB=0
    out     dx, al

    mov     dx, COM1_FCR
    mov     al, 0xC7                    ; Enable FIFO, clear TX/RX, 14-byte thresh
    out     dx, al

    mov     dx, COM1_MCR
    mov     al, 0x03                    ; DTR + RTS
    out     dx, al
    ret

; void serial_putc(uint8 al) — preserves rdi, rsi, rdx? No, clobbers dx, r8b, al.
; Actually let's follow clean reg discipline: input in dil OR al; provide serial_putc(al)
; Wait: boot.asm calls `mov al, 10; call serial_putc`, so take byte in AL and preserve rdi/rsi/rcx!
serial_putc:
    mov     r8b, al
    mov     dx, COM1_LSR
.wait:
    in      al, dx
    test    al, 0x20                    ; THRE (Transmit Holding Register Empty)
    jz      .wait
    mov     dx, COM1_PORT
    mov     al, r8b
    out     dx, al
    ret

; int32 serial_try_getc(void) -> eax = byte (0..255) or -1 if empty
serial_try_getc:
    mov     dx, COM1_LSR
    in      al, dx
    test    al, 0x01                    ; DR (Data Ready)
    jz      .none
    mov     dx, COM1_PORT
    xor     eax, eax
    in      al, dx
    ret
.none:
    mov     eax, -1
    ret

; ============================================================================
; 2. VGA Text Mode Driver (0xB8000, 80x25)
; ============================================================================

; void vga_clear(uint8 attr in dil)
vga_clear:
    cmp     dword [rel g_fb_active], 0
    jne     fb_clear                    ; UEFI/GOP framebuffer console path
    mov     [rel vga_attr], dil
    mov     dword [rel vga_row], 0
    mov     dword [rel vga_col], 0
    mov     dword [rel utf8_rem], 0
    mov     dword [rel utf8_cp], 0

    movzx   eax, dil
    shl     eax, 8
    or      eax, 0x20                   ; space + attr
    mov     edx, eax
    shl     eax, 16
    or      eax, edx                    ; 2 cells in eax
    mov     rdi, VGA_MEM
    mov     ecx, (VGA_COLS * VGA_ROWS) / 2
    rep     stosd
    call    vga_update_cursor
    ret

; void vga_set_color(uint8 attr in dil)
vga_set_color:
    mov     [rel vga_attr], dil
    ret

; Internal: update hardware VGA cursor via CRTC 0x3D4/0x3D5
vga_update_cursor:
    cmp     dword [rel g_fb_active], 0
    jne     .fb_ret                     ; no HW cursor in framebuffer mode
    mov     eax, [rel vga_row]
    imul    eax, eax, VGA_COLS
    add     eax, [rel vga_col]
    mov     ecx, eax

    mov     dx, VGA_CRTC_IDX
    mov     al, 0x0F                    ; Cursor Location Low
    out     dx, al
    mov     dx, VGA_CRTC_DATA
    mov     al, cl
    out     dx, al

    mov     dx, VGA_CRTC_IDX
    mov     al, 0x0E                    ; Cursor Location High
    out     dx, al
    mov     dx, VGA_CRTC_DATA
    mov     al, ch
    out     dx, al
.fb_ret:
    ret

; Internal: scroll VGA screen up by 1 line
vga_scroll:
    push    rdi
    push    rsi
    push    rcx
    mov     rdi, VGA_MEM
    mov     rsi, VGA_MEM + (VGA_COLS * 2)
    mov     ecx, ((VGA_ROWS - 1) * VGA_COLS) / 2
    rep     movsd

    ; Clear bottom row with current attribute
    movzx   eax, byte [rel vga_attr]
    shl     eax, 8
    or      eax, 0x20
    mov     edx, eax
    shl     eax, 16
    or      eax, edx
    mov     ecx, VGA_COLS / 2
    rep     stosd
    mov     dword [rel vga_row], VGA_ROWS - 1
    pop     rcx
    pop     rsi
    pop     rdi
    ret

; Internal: emit a single ASCII byte (al) to VGA text buffer
; (dispatched to the framebuffer console when fbcon is active)
vga_emit_ascii:
    cmp     dword [rel g_fb_active], 0
    jne     fb_emit_ascii
    cmp     al, 10                      ; '\n'
    je      .newline
    cmp     al, 13                      ; '\r'
    je      .cr
    cmp     al, 8                       ; '\b'
    je      .bs
    cmp     al, 9                       ; '\t'
    je      .tab

    ; Printable ASCII 0x20..0x7E
    cmp     al, 0x20
    jb      .ret
    cmp     al, 0x7E
    ja      .ret

    mov     ecx, [rel vga_row]
    imul    ecx, ecx, VGA_COLS
    add     ecx, [rel vga_col]
    mov     ah, [rel vga_attr]
    mov     rdx, VGA_MEM
    mov     [rdx + rcx*2], ax

    mov     eax, [rel vga_col]
    inc     eax
    cmp     eax, VGA_COLS
    jb      .store_col
    xor     eax, eax
    mov     [rel vga_col], eax
    jmp     .advance_row
.store_col:
    mov     [rel vga_col], eax
    ret

.cr:
    mov     dword [rel vga_col], 0
    ret

.bs:
    mov     eax, [rel vga_col]
    test    eax, eax
    jz      .ret
    dec     eax
    mov     [rel vga_col], eax
    mov     ecx, [rel vga_row]
    imul    ecx, ecx, VGA_COLS
    add     ecx, eax
    mov     ah, [rel vga_attr]
    mov     al, ' '
    mov     rdx, VGA_MEM
    mov     [rdx + rcx*2], ax
    ret

.tab:
    mov     al, ' '
    call    vga_emit_ascii
    mov     eax, [rel vga_col]
    test    eax, 3
    jnz     .tab
    ret

.newline:
    mov     dword [rel vga_col], 0
.advance_row:
    mov     eax, [rel vga_row]
    inc     eax
    cmp     eax, VGA_ROWS
    jb      .store_row
    call    vga_scroll
    ret
.store_row:
    mov     [rel vga_row], eax
.ret:
    ret

; void vga_putc_utf8(uint8 byte in dil)
; Streams UTF-8 bytes cleanly onto VGA text mode:
;   - ASCII passes straight through
;   - Cyrillic (U+0410..U+044F, U+0401, U+0451) transliterates cleanly to ASCII
;   - Common Unicode dashes/quotes map to '-', '\'', '"'
;   - Other non-ASCII renders as '?' (COM1 serial ALWAYS gets raw UTF-8!)
vga_putc_utf8:
    movzx   eax, dil
    cmp     eax, 0x80
    jb      .ascii_fast

    ; Continuation byte 10xxxxxx?
    mov     ecx, eax
    and     ecx, 0xC0
    cmp     ecx, 0x80
    je      .cont

    ; Leading byte of multi-byte UTF-8 sequence
    cmp     eax, 0xE0
    jb      .lead2
    cmp     eax, 0xF0
    jb      .lead3
    ; 4-byte sequence
    and     eax, 0x07
    mov     [rel utf8_cp], eax
    mov     dword [rel utf8_rem], 3
    ret
.lead3:
    and     eax, 0x0F
    mov     [rel utf8_cp], eax
    mov     dword [rel utf8_rem], 2
    ret
.lead2:
    and     eax, 0x1F
    mov     [rel utf8_cp], eax
    mov     dword [rel utf8_rem], 1
    ret

.cont:
    mov     ecx, [rel utf8_rem]
    test    ecx, ecx
    jz      .ret
    mov     edx, [rel utf8_cp]
    shl     edx, 6
    and     eax, 0x3F
    or      edx, eax
    mov     [rel utf8_cp], edx
    dec     ecx
    mov     [rel utf8_rem], ecx
    jnz     .ret

    ; Complete Unicode codepoint in edx!
    ; Map Cyrillic U+0410..U+044F -> single ASCII translit char
    cmp     edx, 0x0401                 ; 'Ё'
    je      .emit_E
    cmp     edx, 0x0451                 ; 'ё'
    je      .emit_e
    cmp     edx, 0x0410
    jb      .chk_punct
    cmp     edx, 0x044F
    ja      .chk_punct
    sub     edx, 0x0410
    lea     rax, [rel cyr_ascii_tbl]
    movzx   eax, byte [rax + rdx]
    jmp     vga_emit_ascii

.chk_punct:
    cmp     edx, 0x2013                 ; en-dash
    je      .emit_dash
    cmp     edx, 0x2014                 ; em-dash
    je      .emit_dash
    cmp     edx, 0x2018                 ; left single quote
    je      .emit_sq
    cmp     edx, 0x2019                 ; right single quote
    je      .emit_sq
    cmp     edx, 0x201C                 ; left double quote
    je      .emit_dq
    cmp     edx, 0x201D                 ; right double quote
    je      .emit_dq
    cmp     edx, 0x2022                 ; bullet
    je      .emit_star
    ; Saturn UI glyphs -> special glyph table / CP437 approximation
    cmp     edx, 0x203A                 ; single right angle quote
    je      .emit_sp0
    cmp     edx, 0x2713                 ; check mark
    je      .emit_sp1
    cmp     edx, 0x2500                 ; box-drawing horizontal
    je      .emit_sp2
    cmp     edx, 0x00B7                 ; middle dot
    je      .emit_sp3
    mov     al, '?'
    jmp     vga_emit_ascii

.emit_sp0:  mov al, 0
            jmp console_emit_special
.emit_sp1:  mov al, 1
            jmp console_emit_special
.emit_sp2:  mov al, 2
            jmp console_emit_special
.emit_sp3:  mov al, 3
            jmp console_emit_special

.emit_E:    mov al, 'E'
            jmp vga_emit_ascii
.emit_e:    mov al, 'e'
            jmp vga_emit_ascii
.emit_dash: mov al, '-'
            jmp vga_emit_ascii
.emit_sq:   mov al, "'"
            jmp vga_emit_ascii
.emit_dq:   mov al, '"'
            jmp vga_emit_ascii
.emit_star: mov al, '*'
            jmp vga_emit_ascii

.ascii_fast:
    mov     dword [rel utf8_rem], 0
    jmp     vga_emit_ascii
.ret:
    ret

; ============================================================================
; 2b. Linear Framebuffer Console (UEFI GOP / VBE) — X395 (kai/x395)
;
; fbcon_init activates this console when the Multiboot Info carries a
; usable linear RGB framebuffer (flags bit 12, type 1, 24/32 bpp) — the
; normal case for GRUB on UEFI, where VGA text mode does not exist.
; It renders the exact same text stream as the VGA console (vga_putc_utf8
; feeds it already-transliterated ASCII) using an 8x16 bitmap font.
; When inactive, all console entry points behave as the plain VGA
; console, so BIOS / QEMU -kernel boots are unchanged.
; ============================================================================

; void fbcon_init(const void *mbi in rdi)
fbcon_init:
    cmp     dword [rel g_mb_magic], MB_BOOTLOADER_MAGIC
    jne     .no
    mov     eax, [rdi + MBI_FLAGS]
    test    eax, 0x1000                 ; framebuffer info present?
    jz      .no
    cmp     byte [rdi + MBI_FRAMEBUFFER_TYPE], 1   ; RGB direct color only
    jne     .no
    mov     rax, [rdi + MBI_FRAMEBUFFER_ADDR]
    test    rax, rax
    jz      .no
    mov     [rel fb_addr], rax
    mov     eax, [rdi + MBI_FRAMEBUFFER_PITCH]
    test    eax, eax
    jz      .no
    mov     [rel fb_pitch], rax
    mov     eax, [rdi + MBI_FRAMEBUFFER_WIDTH]
    cmp     eax, 8
    jb      .no
    mov     [rel fb_width], eax
    mov     eax, [rdi + MBI_FRAMEBUFFER_HEIGHT]
    cmp     eax, 16
    jb      .no
    mov     [rel fb_height], eax
    movzx   eax, byte [rdi + MBI_FRAMEBUFFER_BPP]
    cmp     eax, 32
    je      .bpp4
    cmp     eax, 24
    je      .bpp3
    jmp     .no
.bpp3:
    mov     eax, 3
    mov     [rel fb_bpp_bytes], rax
    jmp     .mask
.bpp4:
    mov     eax, 4
    mov     [rel fb_bpp_bytes], rax
.mask:
    ; Color info base: the Multiboot spec puts it at offset 110, but
    ; GRUB aligns the color-info union to 4 bytes and writes it at 112
    ; (measured on GRUB 2.12/UEFI: bytes 110-111 are zero padding and
    ; red_size reads as 0 at the spec offset). Pick the base whose
    ; red mask size is nonzero.
    lea     rsi, [rdi + 110]
    cmp     byte [rdi + 111], 0         ; red mask size (spec offset)
    jne     .have_ci
    lea     rsi, [rdi + 112]            ; GRUB-aligned color info
.have_ci:
    movzx   eax, byte [rsi + 0]         ; red position
    mov     [rel fb_r_pos], eax
    movzx   eax, byte [rsi + 1]         ; red mask size
    mov     [rel fb_r_size], eax
    movzx   eax, byte [rsi + 2]         ; green position
    mov     [rel fb_g_pos], eax
    movzx   eax, byte [rsi + 3]         ; green mask size
    mov     [rel fb_g_size], eax
    movzx   eax, byte [rsi + 4]         ; blue position
    mov     [rel fb_b_pos], eax
    movzx   eax, byte [rsi + 5]         ; blue mask size
    mov     [rel fb_b_size], eax
    ; Normalize the mask positions: GRUB's UEFI GOP report can carry
    ; every position shifted up by one byte (24/16/8 where the actual
    ; scanout format is 16/8/0), which rotates all color channels.
    ; Shifting down by the minimum position fixes that report and is
    ; a no-op for well-formed ones (minimum already 0).
    mov     eax, [rel fb_r_pos]
    mov     ecx, [rel fb_g_pos]
    cmp     eax, ecx
    cmova   eax, ecx
    mov     ecx, [rel fb_b_pos]
    cmp     eax, ecx
    cmova   eax, ecx                    ; eax = minimum position
    sub     [rel fb_r_pos], eax
    sub     [rel fb_g_pos], eax
    sub     [rel fb_b_pos], eax
    mov     eax, [rel fb_width]
    shr     eax, 3
    mov     [rel fb_cols], eax
    mov     eax, [rel fb_height]
    shr     eax, 4
    mov     [rel fb_rows], eax
    mov     dword [rel g_fb_active], 1
.no:
    ret

; uint32 fb_compose_rgb(uint32 rgb in edi, 0xRRGGBB)
; Compose a framebuffer pixel from a 24-bit RGB color, honoring the
; framebuffer's RGB mask positions/sizes (works for RGB and BGR).
fb_compose_rgb:
    xor     edx, edx                    ; accumulated pixel
    mov     eax, edi
    shr     eax, 16                     ; R
    mov     r8d, [rel fb_r_size]
    mov     r9d, [rel fb_r_pos]
    call    .comp
    mov     eax, edi
    shr     eax, 8
    and     eax, 0xFF                   ; G
    mov     r8d, [rel fb_g_size]
    mov     r9d, [rel fb_g_pos]
    call    .comp
    mov     eax, edi
    and     eax, 0xFF                   ; B
    mov     r8d, [rel fb_b_size]
    mov     r9d, [rel fb_b_pos]
    call    .comp
    mov     eax, edx
    ret
.comp:                                  ; eax=comp, r8d=size, r9d=pos, edx=acc
    test    r8d, r8d
    jz      .comp_ret
    cmp     r8d, 8
    jae     .comp_or
    mov     ecx, 8
    sub     ecx, r8d
    shr     eax, cl
.comp_or:
    mov     ecx, r9d
    shl     eax, cl
    or      edx, eax
.comp_ret:
    ret

; uint32 fb_color(uint8 palette_idx in dil)
; Compose a framebuffer pixel for a VGA palette index (Saturn-mapped).
fb_color:
    lea     r11, [rel vga_palette_rgb]
    movzx   eax, dil
    lea     r11, [r11 + rax*2]
    add     r11, rax                    ; r11 = palette + idx*3
    movzx   edi, byte [r11 + 0]
    shl     edi, 8
    movzx   eax, byte [r11 + 1]
    or      edi, eax
    shl     edi, 8
    movzx   eax, byte [r11 + 2]
    or      edi, eax                    ; edi = 0xRRGGBB
    jmp     fb_compose_rgb

; void fb_plot(uint32 x in edi, uint32 y in esi, uint32 pixel in edx)
fb_plot:
    cmp     edi, [rel fb_width]
    jae     .no
    cmp     esi, [rel fb_height]
    jae     .no
    mov     rax, rsi
    imul    rax, [rel fb_pitch]
    add     rax, [rel fb_addr]
    mov     rcx, rdi
    imul    rcx, [rel fb_bpp_bytes]
    add     rax, rcx
    cmp     qword [rel fb_bpp_bytes], 4
    je      .s4
    mov     [rax], dx
    shr     edx, 16
    mov     [rax + 2], dl
    ret
.s4:
    mov     [rax], edx
.no:
    ret

; void fb_hline(uint32 y in edi)
; Thin horizontal rule in Saturn Line color (#22262E), inset 12 px.
fb_hline:
    push    rbx
    push    r12
    mov     ebx, edi                    ; y
    mov     edi, 0x22262E
    call    fb_compose_rgb
    mov     r12d, eax                   ; line pixel
    mov     ecx, 12
.x:
    mov     eax, [rel fb_width]
    sub     eax, 12
    cmp     ecx, eax
    jae     .done
    mov     edi, ecx
    mov     esi, ebx
    mov     edx, r12d
    call    fb_plot
    inc     ecx
    jmp     .x
.done:
    pop     r12
    pop     rbx
    ret

; void fb_draw_saturn(uint32 cx in edi, uint32 cy in esi)
; Saturn logo glyph in brand Amber (#F2B35B): a filled planet disc with a
; tilted ring (back half drawn first, front half over the disc).
; Fixed-point (x256) integer math; ring ellipse a=20, b=6, tilt -18 deg.
fb_draw_saturn:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12d, edi                   ; cx
    mov     r13d, esi                   ; cy
    mov     edi, 0xF2B35B
    call    fb_compose_rgb
    mov     r14d, eax                   ; amber pixel
    xor     r15d, r15d                  ; pass 0 = back ring, 1 = front ring
.pass:
    xor     ebx, ebx                    ; i = 0..63 around the ring
.ring:
    cmp     ebx, 64
    jae     .ring_done
    lea     r8, [rel saturn_sin_tbl]
    movsx   r9d, word [r8 + rbx*2]      ; s = sin(t)
    mov     eax, ebx
    add     eax, 16
    and     eax, 63
    movsx   r10d, word [r8 + rax*2]     ; c = cos(t)
    test    r15d, r15d
    jnz     .front
    test    r9d, r9d
    jns     .next                       ; back pass: only sin(t) < 0
    jmp     .draw
.front:
    test    r9d, r9d
    js      .next                       ; front pass: only sin(t) >= 0
.draw:
    ; ex = (20 * cos(t)) >> 8, ey = (6 * sin(t)) >> 8
    mov     eax, r10d
    imul    eax, 20
    sar     eax, 8
    mov     r11d, eax                   ; ex
    mov     eax, r9d
    imul    eax, 6
    sar     eax, 8
    mov     r10d, eax                   ; ey (cos no longer needed)
    ; rotate by -18 deg (cos=243/256, sin=-79/256):
    ;   x = (ex*243 + ey*79) >> 8
    ;   y = (ey*243 - ex*79) >> 8
    mov     ecx, r11d
    imul    ecx, 243
    mov     edx, r10d
    imul    edx, 79
    add     ecx, edx
    sar     ecx, 8                      ; x offset
    mov     edx, r10d
    imul    edx, 243
    mov     eax, r11d
    imul    eax, 79
    sub     edx, eax
    sar     edx, 8                      ; y offset
    mov     r11d, ecx                   ; keep x offset in r11d
    ; plot two vertically adjacent pixels (ring thickness 2)
    mov     edi, r12d
    add     edi, r11d
    mov     esi, r13d
    add     esi, edx
    push    rdx
    mov     edx, r14d
    call    fb_plot
    pop     rdx
    mov     edi, r12d
    add     edi, r11d
    mov     esi, r13d
    add     esi, edx
    inc     esi
    mov     edx, r14d
    call    fb_plot
.next:
    inc     ebx
    jmp     .ring
.ring_done:
    test    r15d, r15d
    jnz     .done_all
    ; --- planet disc (radius 9) between the two ring passes ---
    mov     ebx, -9                     ; dy
.pl_dy:
    cmp     ebx, 9
    jg      .pl_done
    mov     eax, ebx
    imul    eax, eax
    mov     ecx, 81
    sub     ecx, eax                    ; n = 81 - dy*dy
    xor     edx, edx                    ; half = isqrt(n)
.isqrt:
    mov     eax, edx
    inc     eax
    imul    eax, eax
    cmp     eax, ecx
    ja      .isq_done
    inc     edx
    jmp     .isqrt
.isq_done:
    mov     eax, edx
    neg     eax                         ; dx = -half
.pl_dx:
    cmp     eax, edx
    jg      .pl_next
    mov     edi, r12d
    add     edi, eax
    mov     esi, r13d
    add     esi, ebx
    push    rax
    push    rdx
    mov     edx, r14d
    call    fb_plot
    pop     rdx
    pop     rax
    inc     eax
    jmp     .pl_dx
.pl_next:
    inc     ebx
    jmp     .pl_dy
.pl_done:
    mov     r15d, 1
    jmp     .pass
.done_all:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; void fb_set_cursor(uint32 row in edi, uint32 col in esi)
fb_set_cursor:
    mov     [rel fb_row], edi
    mov     [rel fb_col], esi
    ret

; uint32 fb_get_cols(void) -> eax = text columns
fb_get_cols:
    mov     eax, [rel fb_cols]
    ret

; void fb_write_right(uint32 row in edi, const char *s in rsi)
; Print a string right-aligned on the given text row (fb console).
fb_write_right:
    push    rbx
    mov     rbx, rsi
    xor     ecx, ecx
.len:
    cmp     byte [rbx + rcx], 0
    je      .have_len
    inc     rcx
    jmp     .len
.have_len:
    mov     eax, [rel fb_cols]
    sub     eax, ecx
    jns     .col_ok
    xor     eax, eax
.col_ok:
    mov     [rel fb_col], eax
    mov     [rel fb_row], edi
    mov     rdi, rbx
    call    console_write_cstr
    pop     rbx
    ret

; void fb_fill_rows(uint32 y0 in edi, uint32 y_count in esi, uint32 pixel in edx)
fb_fill_rows:
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     r12d, edx                   ; pixel
    mov     r13d, edi                   ; y
    mov     ebx, esi                    ; rows remaining
    test    ebx, ebx
    jz      .done
.row:
    mov     rax, r13
    imul    rax, [rel fb_pitch]
    add     rax, [rel fb_addr]
    mov     r14, rax                    ; row ptr
    xor     ecx, ecx                    ; x
.col:
    cmp     ecx, [rel fb_width]
    jae     .next
    cmp     qword [rel fb_bpp_bytes], 4
    je      .s4
    mov     [r14], r12w
    mov     eax, r12d
    shr     eax, 16
    mov     [r14 + 2], al
    jmp     .adv
.s4:
    mov     [r14], r12d
.adv:
    add     r14, [rel fb_bpp_bytes]
    inc     ecx
    jmp     .col
.next:
    inc     r13d
    dec     ebx
    jnz     .row
.done:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; void fb_clear(uint8 attr in dil) — entered via vga_clear dispatch
fb_clear:
    mov     [rel vga_attr], dil
    mov     dword [rel fb_row], 0
    mov     dword [rel fb_col], 0
    mov     dword [rel utf8_rem], 0
    mov     dword [rel utf8_cp], 0
    mov     eax, edi
    shr     eax, 4                      ; bg palette index
    mov     edi, eax
    call    fb_color
    mov     edx, eax
    xor     edi, edi
    mov     esi, [rel fb_height]
    call    fb_fill_rows
    ret

; Internal: scroll framebuffer up by one text row (16 pixel rows)
fb_scroll:
    push    rbx
    mov     eax, [rel fb_rows]
    dec     eax
    imul    rax, rax, 16
    imul    rax, [rel fb_pitch]         ; bytes to move
    mov     rsi, [rel fb_addr]
    mov     rdi, rsi
    mov     rdx, 16
    imul    rdx, [rel fb_pitch]
    add     rsi, rdx                    ; src = addr + one text row
    mov     rbx, rax
    mov     rcx, rax
    shr     rcx, 3
    rep     movsq
    mov     rcx, rbx
    and     rcx, 7
    rep     movsb
    ; Clear the bottom text row with the current background color
    movzx   edi, byte [rel vga_attr]
    shr     edi, 4
    call    fb_color
    mov     edx, eax
    mov     eax, [rel fb_rows]
    dec     eax
    shl     eax, 4
    mov     edi, eax
    mov     esi, 16
    call    fb_fill_rows
    mov     eax, [rel fb_rows]
    dec     eax
    mov     [rel fb_row], eax
    pop     rbx
    ret

; Internal: draw one ASCII glyph (al = 0x20..0x7E) at (fb_row, fb_col)
fb_draw_glyph:
    movzx   eax, al
    sub     eax, 0x20
    lea     rcx, [rel font8x16]
    lea     rsi, [rcx + rax*8]
    lea     rsi, [rsi + rax*8]          ; glyph = font + idx*16
    jmp     fb_draw_glyph_core

; Internal: draw the 8x16 glyph at rsi at (fb_row, fb_col)
fb_draw_glyph_core:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12, rsi                    ; glyph ptr
    movzx   edi, byte [rel vga_attr]
    and     edi, 0x0F
    call    fb_color
    mov     r13d, eax                   ; fg pixel
    movzx   edi, byte [rel vga_attr]
    shr     edi, 4
    call    fb_color
    mov     r14d, eax                   ; bg pixel
    mov     eax, [rel fb_row]
    shl     eax, 4
    imul    rax, [rel fb_pitch]
    add     rax, [rel fb_addr]
    mov     ecx, [rel fb_col]
    shl     ecx, 3
    imul    rcx, [rel fb_bpp_bytes]
    add     rax, rcx
    mov     r15, rax                    ; cell base ptr
    xor     ebx, ebx                    ; gy = 0..15
.gy:
    cmp     ebx, 16
    jae     .done
    movzx   edx, byte [r12 + rbx]       ; glyph row bits (bit7 = leftmost)
    mov     rax, rbx
    imul    rax, [rel fb_pitch]
    add     rax, r15                    ; pixel row ptr
    xor     ecx, ecx                    ; gx = 0..7
.gx:
    cmp     ecx, 8
    jae     .nextgy
    mov     r8d, r14d                   ; bg
    mov     r9d, 7
    sub     r9d, ecx
    bt      edx, r9d
    jnc     .px
    mov     r8d, r13d                   ; fg
.px:
    cmp     qword [rel fb_bpp_bytes], 4
    je      .s4
    mov     [rax], r8w
    mov     r10d, r8d
    shr     r10d, 16
    mov     [rax + 2], r10b
    jmp     .advx
.s4:
    mov     [rax], r8d
.advx:
    add     rax, [rel fb_bpp_bytes]
    inc     ecx
    jmp     .gx
.nextgy:
    inc     ebx
    jmp     .gy
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; Internal: emit a single ASCII byte (al) to the framebuffer console
; (entered via vga_emit_ascii dispatch; mirrors the VGA emit logic)
fb_emit_ascii:
    cmp     al, 10                      ; '\n'
    je      .newline
    cmp     al, 13                      ; '\r'
    je      .cr
    cmp     al, 8                       ; '\b'
    je      .bs
    cmp     al, 9                       ; '\t'
    je      .tab
    cmp     al, 0x20
    jb      .ret
    cmp     al, 0x7E
    ja      .ret
    call    fb_draw_glyph
    jmp     fb_advance_cell
.cr:
    mov     dword [rel fb_col], 0
    ret
.bs:
    mov     eax, [rel fb_col]
    test    eax, eax
    jz      .ret
    dec     eax
    mov     [rel fb_col], eax
    mov     al, ' '
    call    fb_draw_glyph
    ret
.tab:
    mov     al, ' '
    call    fb_emit_ascii
    mov     eax, [rel fb_col]
    test    eax, 3
    jnz     .tab
    ret
.newline:
    mov     dword [rel fb_col], 0
.advance_row:
    mov     eax, [rel fb_row]
    inc     eax
    cmp     eax, [rel fb_rows]
    jb      .store_row
    call    fb_scroll                   ; sets fb_row = rows-1
    ret
.store_row:
    mov     [rel fb_row], eax
.ret:
    ret

; Internal: advance the fb cursor by one cell (wrap + scroll)
fb_advance_cell:
    mov     eax, [rel fb_col]
    inc     eax
    cmp     eax, [rel fb_cols]
    jb      .store_col
    mov     dword [rel fb_col], 0
    mov     eax, [rel fb_row]
    inc     eax
    cmp     eax, [rel fb_rows]
    jb      .store_row
    call    fb_scroll                   ; sets fb_row = rows-1
    ret
.store_col:
    mov     [rel fb_col], eax
    ret
.store_row:
    mov     [rel fb_row], eax
    ret

; Internal: write one raw VGA text cell (al = CP437 code) + advance.
; Used for glyphs the VGA font cannot express as ASCII (Saturn markers).
vga_put_cell_raw:
    mov     ecx, [rel vga_row]
    imul    ecx, ecx, VGA_COLS
    add     ecx, [rel vga_col]
    mov     ah, [rel vga_attr]
    mov     rdx, VGA_MEM
    mov     [rdx + rcx*2], ax
    mov     eax, [rel vga_col]
    inc     eax
    cmp     eax, VGA_COLS
    jb      .store_col
    xor     eax, eax
    mov     [rel vga_col], eax
    mov     eax, [rel vga_row]
    inc     eax
    cmp     eax, VGA_ROWS
    jb      .store_row
    call    vga_scroll
    ret
.store_col:
    mov     [rel vga_col], eax
    ret
.store_row:
    mov     [rel vga_row], eax
    ret

; void console_emit_special(uint8 idx in al)
; Emit a Saturn UI glyph by index (0=angle quote, 1=check, 2=line,
; 3=middle dot): drawn from special_glyphs on the fb console, written
; as the nearest CP437 code on the VGA text console.
console_emit_special:
    cmp     dword [rel g_fb_active], 0
    jne     .fb
    lea     rcx, [rel special_cp437]
    movzx   eax, al
    movzx   eax, byte [rcx + rax]
    jmp     vga_put_cell_raw
.fb:
    lea     rcx, [rel special_glyphs]
    movzx   eax, al
    lea     rsi, [rcx + rax*8]
    lea     rsi, [rsi + rax*8]          ; glyph = table + idx*16
    call    fb_draw_glyph_core
    jmp     fb_advance_cell

; ============================================================================
; Unified Console Output (COM1 Raw UTF-8 + VGA Text Mode)
; ============================================================================

; void console_putc(uint8 ch in dil)
console_putc:
    push    rbx
    mov     bl, dil
    mov     al, bl
    call    serial_putc
    movzx   edi, bl
    call    vga_putc_utf8
    call    vga_update_cursor
    pop     rbx
    ret

; void console_write(const void *buf in rdi, uint64 len in rsi)
; Batches VGA CRTC hardware cursor update to once per write (4x fewer KVM exits).
console_write:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    mov     r13, rsi
    xor     ebx, ebx
.lp:
    cmp     rbx, r13
    jae     .done
    movzx   eax, byte [r12 + rbx]
    push    rax
    call    serial_putc
    pop     rdi
    call    vga_putc_utf8
    inc     rbx
    jmp     .lp
.done:
    call    vga_update_cursor
    pop     r13
    pop     r12
    pop     rbx
    ret

; void console_write_cstr(const char *s in rdi)
console_write_cstr:
    push    rbx
    mov     rbx, rdi
.lp:
    movzx   eax, byte [rbx]
    test    al, al
    jz      .done
    push    rax
    call    serial_putc
    pop     rdi
    call    vga_putc_utf8
    inc     rbx
    jmp     .lp
.done:
    call    vga_update_cursor
    pop     rbx
    ret

; ============================================================================
; 3. PS/2 Keyboard Driver (0x60 / 0x64 polling, Scancode Set 1 -> ASCII)
; ============================================================================

; int32 ps2_try_getc(void) -> eax = ASCII (0..127) or -1 if no key
ps2_try_getc:
    in      al, PS2_STATUS
    test    al, 0x01                    ; Output buffer full?
    jz      .none
    test    al, 0x20                    ; Mouse data? Skip
    jnz     .drain_none

    xor     eax, eax
    in      al, PS2_DATA

    ; Ignore 0xE0 / 0xE1 extended prefix
    cmp     al, 0xE0
    je      .none
    cmp     al, 0xE1
    je      .none

    ; Track Left/Right Shift make & break
    cmp     al, 0x2A                    ; LShift make
    je      .shift_on
    cmp     al, 0x36                    ; RShift make
    je      .shift_on
    cmp     al, 0xAA                    ; LShift break
    je      .shift_off
    cmp     al, 0xB6                    ; RShift break
    je      .shift_off

    ; Ignore other key releases (bit 7 set)
    test    al, 0x80
    jnz     .none

    ; Translate scancode -> ASCII
    cmp     byte [rel ps2_shift], 0
    jne     .use_shift
    lea     rdx, [rel ps2_tbl_norm]
    jmp     .lookup
.use_shift:
    lea     rdx, [rel ps2_tbl_shift]
.lookup:
    movzx   eax, byte [rdx + rax]
    test    eax, eax
    jz      .none
    ret

.shift_on:
    mov     byte [rel ps2_shift], 1
    jmp     .none
.shift_off:
    mov     byte [rel ps2_shift], 0
    jmp     .none
.drain_none:
    in      al, PS2_DATA
.none:
    mov     eax, -1
    ret

; ============================================================================
; Interactive Line Reader (polls COM1 Serial AND PS/2 Keyboard simultaneously)
; int64 console_readline(char *buf in rdi, uint64 max_len in rsi)
; Returns length >= 0 (NUL-terminated), or -1 on Ctrl-D (EOF).
; ============================================================================
console_readline:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi                    ; buf
    lea     r13, [rsi - 1]              ; max chars (leave room for NUL)
    xor     ebx, ebx                    ; len = 0

.poll:
    call    serial_try_getc
    cmp     eax, -1
    jne     .got_char
    call    ps2_try_getc
    cmp     eax, -1
    jne     .got_char
    pause
    jmp     .poll

.got_char:
    ; Ignore trailing '\n' right after '\r'
    cmp     eax, 10
    jne     .not_lf_after_cr
    cmp     byte [rel last_was_cr], 0
    je      .enter
    mov     byte [rel last_was_cr], 0
    jmp     .poll

.not_lf_after_cr:
    mov     byte [rel last_was_cr], 0

    cmp     eax, 13                     ; '\r'
    je      .got_cr
    cmp     eax, 4                      ; Ctrl-D (EOF)
    je      .got_eof
    cmp     eax, 8                      ; Backspace
    je      .got_bs
    cmp     eax, 127                    ; DEL (Backspace over serial)
    je      .got_bs

    ; Accept printable ASCII & UTF-8 bytes >= 0x20
    cmp     eax, 0x20
    jb      .poll
    cmp     rbx, r13
    jae     .poll

    mov     [r12 + rbx], al
    inc     rbx
    mov     edi, eax
    call    console_putc
    jmp     .poll

.got_bs:
    test    rbx, rbx
    jz      .poll
    dec     rbx
    ; Echo "\b \b" to COM1 and '\b' to VGA
    mov     al, 8
    call    serial_putc
    mov     al, ' '
    call    serial_putc
    mov     al, 8
    call    serial_putc
    mov     dil, 8
    call    vga_putc_utf8
    call    vga_update_cursor
    jmp     .poll

.got_cr:
    mov     byte [rel last_was_cr], 1
.enter:
    mov     byte [r12 + rbx], 0
    mov     edi, 10
    call    console_putc
    mov     rax, rbx
    pop     r13
    pop     r12
    pop     rbx
    ret

.got_eof:
    mov     byte [r12 + rbx], 0
    mov     rax, -1
    pop     r13
    pop     r12
    pop     rbx
    ret

; ============================================================================
; 4. PIT Channel 2 Delay & RDTSC Calibrated Nanosecond Timer
; ============================================================================

; Internal: wait for exact N PIT ticks (1..65535 in edi) using PIT Channel 2
pit_wait_ticks:
    mov     ecx, edi
    ; Gate CH2 ON (bit 0 = 1), Speaker OFF (bit 1 = 0)
    in      al, PIT_PORT_B
    and     al, 0xFC                    ; clear bits 0,1
    out     PIT_PORT_B, al
    or      al, 0x01                    ; enable CH2 gate
    out     PIT_PORT_B, al

    ; Program CH2: mode 0 (interrupt on terminal count), lobyte/hibyte
    mov     al, 0xB0
    out     PIT_CMD, al
    mov     al, cl
    out     PIT_CH2_DATA, al
    mov     al, ch
    out     PIT_CH2_DATA, al

    ; Poll OUT2 (bit 5 of port 0x61) until high
.wait:
    in      al, PIT_PORT_B
    test    al, 0x20
    jz      .wait
    ret

; void pit_delay_us(uint64 us in rdi)
; Accurate microsecond delay using PIT Channel 2 (supports arbitrary durations).
pit_delay_us:
    push    rbx
    ; Total PIT ticks = us * 1193182 / 1000000
    mov     rax, rdi
    mov     rcx, PIT_FREQ_HZ
    mul     rcx
    mov     rcx, 1000000
    div     rcx
    test    rax, rax
    jnz     .have_ticks
    mov     rax, 1
.have_ticks:
    mov     rbx, rax
.chunk_lp:
    test    rbx, rbx
    jz      .done
    mov     rdi, rbx
    cmp     rdi, 50000
    jbe     .run_chunk
    mov     rdi, 50000
.run_chunk:
    sub     rbx, rdi
    call    pit_wait_ticks
    jmp     .chunk_lp
.done:
    pop     rbx
    ret

; void timer_init(void)
; Calibrates RDTSC frequency against PIT Channel 2 using a 20 ms window
; (23,864 PIT ticks = 20.0003 ms) for accurate bare-metal tok/s timing.
timer_init:
    push    rbx
    push    r12

    ; Warm up PIT channel 2 briefly (1 ms)
    mov     edi, 1193
    call    pit_wait_ticks

    ; Measure RDTSC across 23,864 PIT ticks (~20.000 ms)
    lfence
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    mov     r12, rax                    ; t0

    mov     edi, 23864
    call    pit_wait_ticks

    lfence
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    sub     rax, r12                    ; delta_tsc

    ; tsc_hz = (delta_tsc * 1,193,182) / 23864
    mov     rcx, PIT_FREQ_HZ
    mul     rcx                         ; rdx:rax = delta_tsc * PIT_FREQ_HZ
    mov     rcx, 23864
    div     rcx                         ; rax = tsc_hz

    ; Sanity floor (>= 100 MHz) to prevent division by zero in weird emulators
    cmp     rax, 100000000
    jae     .hz_ok
    mov     rax, 2000000000             ; fallback 2.0 GHz
.hz_ok:
    mov     [rel g_tsc_hz], rax

    ; tsc_mhz = (tsc_hz + 500000) / 1000000
    add     rax, 500000
    xor     edx, edx
    mov     rcx, 1000000
    div     rcx
    mov     [rel g_tsc_mhz], rax

    pop     r12
    pop     rbx
    ret

; uint64 timer_ns(void) -> rax = nanoseconds since boot (_start)
timer_ns:
    lfence
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    sub     rax, [rel g_boot_tsc]
    jnc     .pos
    xor     eax, eax
.pos:
    mov     rcx, 1000000000
    mul     rcx                         ; rdx:rax = delta_tsc * 1e9
    div     qword [rel g_tsc_hz]        ; rax = ns
    ret

; ============================================================================
; 5. Clean QEMU / Bochs / VirtualBox Poweroff
; ============================================================================
qemu_shutdown:
    ; QEMU PIIX4 / i440fx / q35 ACPI S5 shutdown
    mov     dx, 0x604
    mov     ax, 0x2000
    out     dx, ax

    ; Older QEMU / Bochs ACPI shutdown
    mov     dx, 0xB004
    mov     ax, 0x2000
    out     dx, ax

    ; VirtualBox ACPI shutdown
    mov     dx, 0x4004
    mov     ax, 0x3400
    out     dx, ax

    ; QEMU isa-debug-exit device (if enabled)
    mov     dx, 0x501
    xor     al, al
    out     dx, al

.halt:
    cli
    hlt
    jmp     .halt

; ============================================================================
; Read-only Lookup Tables
; ============================================================================
section .rodata

; Cyrillic U+0410..U+044F (А..Я, а..я) -> single-char ASCII translit for VGA
cyr_ascii_tbl:
    ; А Б В Г Д Е Ж З И Й К Л М Н О П Р С Т У Ф Х Ц Ч Ш Щ Ъ Ы Ь Э Ю Я
    db 'A','B','V','G','D','E','Z','Z','I','Y','K','L','M','N','O','P'
    db 'R','S','T','U','F','H','C','C','S','S',"'",'Y',"'",'E','U','A'
    ; а б в г д е ж з и й к л м н о п р с т у ф х ц ч ш щ ъ ы ь э ю я
    db 'a','b','v','g','d','e','z','z','i','y','k','l','m','n','o','p'
    db 'r','s','t','u','f','h','c','c','s','s',"'",'y',"'",'e','u','a'

; VGA palette indices mapped to the Saturn design palette (framebuffer
; console only; the VGA text path keeps the hardware palette, where the
; same indices approximate Saturn: yellow=amber, dark grey=muted, ...).
; Saturn (github.com/gouravraghuwanshi/saturn-agent): Ground #0B0C0F,
; Text #E9E6DF, TextBody #A9AEB7, Muted #8E949E, Amber #F2B35B,
; Green #7CC79A, Cyan #6FB7CC, Red #F0857A.
vga_palette_rgb:
    db 0x0B,0x0C,0x0F                   ; 0 -> Saturn Ground #0B0C0F
    db 0x2A,0x4A,0x8E                   ; 1 blue (unused by the UI)
    db 0x5D,0xAE,0x7F                   ; 2 green (soft)
    db 0x3E,0x8E,0x9E                   ; 3 cyan (soft)
    db 0xC0,0x5A,0x50                   ; 4 red (soft)
    db 0x9E,0x6B,0xB5                   ; 5 magenta (soft, unused)
    db 0xB5,0x81,0x4A                   ; 6 brown (soft amber)
    db 0xA9,0xAE,0xB7                   ; 7 -> Saturn TextBody #A9AEB7
    db 0x8E,0x94,0x9E                   ; 8 -> Saturn Muted #8E949E
    db 0x6F,0xB7,0xCC                   ; 9 -> Saturn Cyan #6FB7CC
    db 0x7C,0xC7,0x9A                   ; A -> Saturn Green #7CC79A
    db 0x6F,0xB7,0xCC                   ; B -> Saturn Cyan #6FB7CC
    db 0xF0,0x85,0x7A                   ; C -> Saturn Red #F0857A
    db 0xC9,0x8F,0xD9                   ; D bright magenta (unused)
    db 0xF2,0xB3,0x5B                   ; E -> Saturn Amber #F2B35B
    db 0xE9,0xE6,0xDF                   ; F -> Saturn Text #E9E6DF

; Special glyphs (8x16) drawn by console_emit_special on the fb console:
; index 0 = U+203A (single right-pointing angle quote), 1 = U+2713
; (check mark), 2 = U+2500 (box-drawing horizontal), 3 = U+00B7 (middle
; dot). Hand-drawn minimal bitmaps.
special_glyphs:
    ; 0: angle quote
    db 0x00,0x00,0x60,0x30,0x18,0x0C,0x06,0x03,0x03,0x06,0x0C,0x18,0x30,0x60,0x00,0x00
    ; 1: check mark
    db 0x00,0x00,0x00,0x01,0x02,0x04,0x08,0x88,0x50,0x50,0x20,0x00,0x00,0x00,0x00,0x00
    ; 2: horizontal line
    db 0x00,0x00,0x00,0x00,0x00,0x00,0x00,0xFF,0xFF,0x00,0x00,0x00,0x00,0x00,0x00,0x00
    ; 3: middle dot
    db 0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x18,0x18,0x00,0x00,0x00,0x00,0x00,0x00,0x00

; CP437 codes approximating the special glyphs on the VGA text console
special_cp437:
    db 0xAF, 0xFB, 0xC4, 0xFA           ; angle=0xAF, check=0xFB, line=0xC4, dot=0xFA

; sin(t) * 256 for t = 2*pi*i/64, i = 0..63 (Saturn ring drawing)
saturn_sin_tbl:
    dw 0, 25, 50, 74, 98, 121, 142, 162
    dw 181, 198, 213, 226, 237, 245, 251, 255
    dw 256, 255, 251, 245, 237, 226, 213, 198
    dw 181, 162, 142, 121, 98, 74, 50, 25
    dw 0, -25, -50, -74, -98, -121, -142, -162
    dw -181, -198, -213, -226, -237, -245, -251, -255
    dw -256, -255, -251, -245, -237, -226, -213, -198
    dw -181, -162, -142, -121, -98, -74, -50, -25

; 8x16 bitmap font (ASCII 0x20..0x7E) for the framebuffer console
%include "font8x16.inc"

; PS/2 Scancode Set 1 -> ASCII (unshifted, 128 bytes)
ps2_tbl_norm:
    db 0,   27,  '1', '2', '3', '4', '5', '6', '7', '8', '9', '0', '-', '=', 8,   9
    db 'q', 'w', 'e', 'r', 't', 'y', 'u', 'i', 'o', 'p', '[', ']', 10,  0,   'a', 's'
    db 'd', 'f', 'g', 'h', 'j', 'k', 'l', ';', "'", '`', 0,   '\', 'z', 'x', 'c', 'v'
    db 'b', 'n', 'm', ',', '.', '/', 0,   '*', 0,   ' ', 0,   0,   0,   0,   0,   0
    times 64 db 0

; PS/2 Scancode Set 1 -> ASCII (shifted, 128 bytes)
ps2_tbl_shift:
    db 0,   27,  '!', '@', '#', '$', '%', '^', '&', '*', '(', ')', '_', '+', 8,   9
    db 'Q', 'W', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P', '{', '}', 10,  0,   'A', 'S'
    db 'D', 'F', 'G', 'H', 'J', 'K', 'L', ':', '"', '~', 0,   '|', 'Z', 'X', 'C', 'V'
    db 'B', 'N', 'M', '<', '>', '?', 0,   '*', 0,   ' ', 0,   0,   0,   0,   0,   0
    times 64 db 0

; ============================================================================
; Driver State (.bss)
; ============================================================================
section .bss
alignb 8
g_tsc_hz:       resq 1
g_tsc_mhz:      resq 1
vga_row:        resd 1
vga_col:        resd 1
utf8_cp:        resd 1
utf8_rem:       resd 1
vga_attr:       resb 1
ps2_shift:      resb 1
last_was_cr:    resb 1
g_fb_active:    resd 1
fb_width:       resd 1
fb_height:      resd 1
fb_cols:        resd 1
fb_rows:        resd 1
fb_row:         resd 1
fb_col:         resd 1
fb_r_pos:       resd 1
fb_r_size:      resd 1
fb_g_pos:       resd 1
fb_g_size:      resd 1
fb_b_pos:       resd 1
fb_b_size:      resd 1
fb_addr:        resq 1
fb_pitch:       resq 1
fb_bpp_bytes:   resq 1
