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
    ; Japanese / JIS X 0208 wide glyphs: framebuffer console only.
    ; The VGA text path keeps the historical '?' fallback untouched.
    cmp     dword [rel g_fb_active], 0
    je      .emit_q
    cmp     edx, 0xFF01                 ; fullwidth ASCII U+FF01..U+FF5E
    jb      .jp_lookup
    cmp     edx, 0xFF5E
    ja      .jp_lookup
    lea     eax, [rdx - 0xFEE0]         ; -> plain ASCII 0x21..0x7E
    jmp     vga_emit_ascii
.jp_lookup:
    call    jp_lookup_glyph             ; edx = cp -> rax = glyph or 0
    test    rax, rax
    jz      .emit_q
    mov     rsi, rax
    jmp     fb_emit_wide
.emit_q:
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

; ============================================================================
; 2c. Japanese (JIS X 0208) wide-glyph support for the framebuffer console
;
; Font data: jpfont.bin (Shinonome Gothic 16, public domain; generated by
; scripts/gen_jp_assets.py). Layout: "JPF1", u32 n_map, u32 n_glyphs,
; map[n_map] = {u16 codepoint, u16 glyph_index} sorted by codepoint,
; glyphs = 16 rows x u16 big-endian (bit15 = leftmost pixel), 32 B each.
; ============================================================================

; uint8* jp_lookup_glyph(uint32 cp in edx) -> rax = glyph ptr or 0
jp_lookup_glyph:
    lea     r8, [rel jpfont_bin]
    mov     r9d, [r8 + 4]               ; n_map
    lea     r10, [r8 + 12]              ; map base
    xor     ecx, ecx                    ; lo
.bs:
    cmp     ecx, r9d
    jae     .nf
    mov     eax, ecx
    add     eax, r9d
    shr     eax, 1                      ; mid
    movzx   esi, word [r10 + rax*4]
    cmp     esi, edx
    je      .found
    ja      .hi
    lea     ecx, [rax + 1]
    jmp     .bs
.hi:
    mov     r9d, eax
    jmp     .bs
.found:
    movzx   ecx, word [r10 + rax*4 + 2] ; glyph index -> ecx
    mov     eax, [r8 + 4]
    lea     rax, [r8 + 12 + rax*4]      ; glyph array base
    lea     rax, [rax + rcx*8]
    lea     rax, [rax + rcx*8]
    lea     rax, [rax + rcx*8]
    lea     rax, [rax + rcx*8]          ; base + idx*32
    ret
.nf:
    xor     eax, eax
    ret

; Internal: draw one 16x16 glyph (rsi = 32-byte glyph) at (fb_row, fb_col)
fb_draw_glyph16_core:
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
    movzx   edx, word [r12 + rbx*2]     ; stored big-endian: swap bytes
    rol     dx, 8                       ; now bit (15-x) = pixel x
    mov     rax, rbx
    imul    rax, [rel fb_pitch]
    add     rax, r15                    ; pixel row ptr
    xor     ecx, ecx                    ; gx = 0..15
.gx:
    cmp     ecx, 16
    jae     .nextgy
    mov     r8d, r14d                   ; bg
    mov     r9d, 15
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

; Internal: emit a wide (2-cell) glyph (rsi = glyph ptr) with wrapping
fb_emit_wide:
    mov     eax, [rel fb_cols]
    sub     eax, 2
    cmp     [rel fb_col], eax
    jbe     .draw
    ; Fewer than 2 cells left on this row: move to the next row first
    mov     dword [rel fb_col], 0
    mov     eax, [rel fb_row]
    inc     eax
    cmp     eax, [rel fb_rows]
    jb      .set_row
    push    rsi
    call    fb_scroll                   ; sets fb_row = rows-1
    pop     rsi
    jmp     .draw
.set_row:
    mov     [rel fb_row], eax
.draw:
    call    fb_draw_glyph16_core
    mov     eax, [rel fb_col]
    add     eax, 2
    cmp     eax, [rel fb_cols]
    jb      .store_col
    mov     dword [rel fb_col], 0
    mov     eax, [rel fb_row]
    inc     eax
    cmp     eax, [rel fb_rows]
    jb      .store_row
    call    fb_scroll
    ret
.store_col:
    mov     [rel fb_col], eax
    ret
.store_row:
    mov     [rel fb_row], eax
    ret

; uint32 utf8_decode(const uint8 *s in rsi) -> edx = codepoint, eax = len
; (Input is assumed to be a well-formed UTF-8 sequence.)
utf8_decode:
    movzx   eax, byte [rsi]
    cmp     eax, 0x80
    jb      .one
    cmp     eax, 0xE0
    jb      .two
    cmp     eax, 0xF0
    jb      .three
    mov     edx, eax
    and     edx, 0x07
    movzx   eax, byte [rsi + 1]
    and     eax, 0x3F
    shl     edx, 6
    or      edx, eax
    movzx   eax, byte [rsi + 2]
    and     eax, 0x3F
    shl     edx, 6
    or      edx, eax
    movzx   eax, byte [rsi + 3]
    and     eax, 0x3F
    shl     edx, 6
    or      edx, eax
    mov     eax, 4
    ret
.three:
    mov     edx, eax
    and     edx, 0x0F
    movzx   eax, byte [rsi + 1]
    and     eax, 0x3F
    shl     edx, 6
    or      edx, eax
    movzx   eax, byte [rsi + 2]
    and     eax, 0x3F
    shl     edx, 6
    or      edx, eax
    mov     eax, 3
    ret
.two:
    mov     edx, eax
    and     edx, 0x1F
    movzx   eax, byte [rsi + 1]
    and     eax, 0x3F
    shl     edx, 6
    or      edx, eax
    mov     eax, 2
    ret
.one:
    mov     edx, eax
    mov     eax, 1
    ret

; uint32 cp_disp_cells(uint32 cp in edx) -> eax = display cells (1 or 2)
; Must mirror the display path exactly: the codepoints the UTF-8 decoder
; special-cases (Cyrillic transliteration, punctuation, Saturn markers)
; occupy 1 cell; on the framebuffer console a codepoint with a JIS glyph
; occupies 2 cells; everything else 1 cell (the '?' fallback).
cp_disp_cells:
    cmp     edx, 0x0401
    je      .one
    cmp     edx, 0x0451
    je      .one
    cmp     edx, 0x0410
    jb      .not_cyr
    cmp     edx, 0x044F
    jbe     .one
.not_cyr:
    cmp     edx, 0x2013
    je      .one
    cmp     edx, 0x2014
    je      .one
    cmp     edx, 0x2018
    je      .one
    cmp     edx, 0x2019
    je      .one
    cmp     edx, 0x201C
    je      .one
    cmp     edx, 0x201D
    je      .one
    cmp     edx, 0x2022
    je      .one
    cmp     edx, 0x203A
    je      .one
    cmp     edx, 0x2713
    je      .one
    cmp     edx, 0x2500
    je      .one
    cmp     edx, 0x00B7
    je      .one
    cmp     dword [rel g_fb_active], 0
    je      .one
    cmp     edx, 0xFF01                 ; fullwidth ASCII maps narrow
    jb      .lookup
    cmp     edx, 0xFF5E
    jbe     .one
.lookup:
    call    jp_lookup_glyph
    test    rax, rax
    jz      .one
    mov     eax, 2
    ret
.one:
    mov     eax, 1
    ret

; void console_erase_cells(uint32 n in edi)
; Erase n text cells backwards from the cursor (serial "\b \b" + console
; backspace per cell). Used by line editing and the IME redraw.
console_erase_cells:
    push    rbx
    mov     ebx, edi
.lp:
    test    ebx, ebx
    jz      .done
    mov     al, 8
    call    serial_putc
    mov     al, ' '
    call    serial_putc
    mov     al, 8
    call    serial_putc
    mov     dil, 8
    call    vga_putc_utf8
    dec     ebx
    jmp     .lp
.done:
    call    vga_update_cursor
    pop     rbx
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

    ; Track Ctrl make & break (for the Ctrl+Space IME toggle)
    cmp     al, 0x1D                    ; Ctrl make
    je      .ctrl_on
    cmp     al, 0x9D                    ; Ctrl break
    je      .ctrl_off

    ; F9 make -> IME toggle key code (0x100, outside the byte range)
    cmp     al, 0x43
    je      .ime_key

    ; Ignore other key releases (bit 7 set)
    test    al, 0x80
    jnz     .none

    ; Ctrl+Space -> IME toggle key code
    cmp     al, 0x39
    jne     .translate
    cmp     byte [rel ps2_ctrl], 0
    jne     .ime_key

.translate:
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
.ctrl_on:
    mov     byte [rel ps2_ctrl], 1
    jmp     .none
.ctrl_off:
    mov     byte [rel ps2_ctrl], 0
    jmp     .none
.ime_key:
    mov     eax, 0x100
    ret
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
    ; IME edit state is per-line; the on/off mode itself persists.
    mov     [rel rl_state_buf], r12
    mov     [rel rl_state_max], r13
    mov     dword [rel ime_pre_len], 0
    mov     dword [rel ime_rbuf_len], 0
    mov     dword [rel ime_disp_cells], 0
    mov     dword [rel ime_conv], 0
    mov     dword [rel ime_seg_len], 0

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
    ; IME toggle key: 0x100 (PS/2 F9 / Ctrl+Space) or a serial NUL byte
    ; (what most terminals send for Ctrl+Space)
    cmp     eax, 0x100
    je      .ime_toggle
    test    eax, eax
    jz      .ime_toggle

    ; Ignore trailing '\n' right after '\r'
    cmp     eax, 10
    jne     .not_lf_after_cr
    cmp     byte [rel last_was_cr], 0
    je      .ime_enter
    mov     byte [rel last_was_cr], 0
    jmp     .poll

.not_lf_after_cr:
    mov     byte [rel last_was_cr], 0

    cmp     eax, 13                     ; '\r'
    je      .got_cr
    cmp     eax, 4                      ; Ctrl-D (EOF)
    je      .ime_ctrld
    cmp     eax, 8                      ; Backspace
    je      .ime_bs
    cmp     eax, 127                    ; DEL (Backspace over serial)
    je      .ime_bs
    cmp     eax, 27                     ; Esc
    je      .ime_esc

    ; --- IME dispatch (romaji -> kana -> kanji) ---
    cmp     byte [rel ime_on], 0
    je      .plain
    cmp     dword [rel ime_conv], 0
    jne     .conv_keys
    cmp     eax, ' '
    je      .ime_space
    cmp     eax, 'a'
    jb      .ime_other
    cmp     eax, 'z'
    ja      .ime_other
    ; Lowercase letter: feed the romaji converter
    call    romaji_feed                 ; al = letter
    call    ime_redraw
    jmp     .poll

.ime_other:
    cmp     eax, ','
    je      .ime_kutouten
    cmp     eax, '.'
    je      .ime_kutouten
    cmp     eax, '-'
    je      .ime_kutouten
    ; Digits, uppercase, symbols, UTF-8 bytes: commit any pending
    ; preedit first, then treat as a plain character.
    cmp     dword [rel ime_pre_len], 0
    jne     .ime_commit_then_plain
    cmp     dword [rel ime_rbuf_len], 0
    jne     .ime_commit_then_plain
    jmp     .plain

.ime_commit_then_plain:
    push    rax
    mov     [rel rl_len], rbx
    call    ime_commit_preedit
    mov     rbx, [rel rl_len]
    pop     rax
    jmp     .plain

.ime_kutouten:
    ; With the IME on, ',' '.' '-' produce 、 。 ー (after flushing any
    ; pending romaji, so "n," -> ん、 etc.)
    push    rax
    call    romaji_flush
    pop     rax
    lea     rsi, [rel str_kuten]
    cmp     eax, ','
    je      .kut_append
    lea     rsi, [rel str_maru]
    cmp     eax, '.'
    je      .kut_append
    lea     rsi, [rel str_chouon]
.kut_append:
    mov     edx, 3
    call    pre_append_bytes
    call    ime_redraw
    jmp     .poll

.ime_space:
    cmp     dword [rel ime_pre_len], 0
    jne     .sp_convert
    cmp     dword [rel ime_rbuf_len], 0
    je      .plain                      ; nothing pending: literal space
.sp_convert:
    call    romaji_flush
    call    ime_convert_start           ; eax = 1 started / 0 no match
    test    eax, eax
    jz      .sp_nomatch
    call    ime_redraw
    jmp     .poll
.sp_nomatch:
    ; No dictionary prefix at all: commit the kana as-is, then space.
    mov     [rel rl_len], rbx
    call    ime_commit_preedit
    mov     rbx, [rel rl_len]
    mov     eax, ' '
    jmp     .plain

.conv_keys:
    ; During candidate selection: Space cycles, digits 1-9 pick.
    cmp     eax, ' '
    je      .conv_next
    cmp     eax, '1'
    jb      .poll
    cmp     eax, '9'
    ja      .poll
    sub     eax, '1'
    cmp     eax, [rel ime_cand_cnt]
    jae     .poll
    mov     [rel ime_cand_idx], eax
    jmp     .ime_confirm_seg

.conv_next:
    mov     eax, [rel ime_cand_idx]
    inc     eax
    cmp     eax, [rel ime_cand_cnt]
    jb      .cn_store
    xor     eax, eax
.cn_store:
    mov     [rel ime_cand_idx], eax
    call    ime_redraw
    jmp     .poll

.plain:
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

; --- IME-aware Backspace ---
.ime_bs:
    cmp     dword [rel ime_conv], 0
    jne     .ime_cancel_conv            ; BS during conversion cancels it
    cmp     dword [rel ime_rbuf_len], 0
    je      .bs_pre
    dec     dword [rel ime_rbuf_len]    ; drop one pending romaji letter
    call    ime_redraw
    jmp     .poll
.bs_pre:
    cmp     dword [rel ime_pre_len], 0
    je      .got_bs
    call    pre_drop_last_char          ; delete one whole kana character
    call    ime_redraw
    jmp     .poll

; Backspace over committed text: character-based (one UTF-8 character,
; erasing as many display cells as the character occupies).
.got_bs:
    test    rbx, rbx
    jz      .poll
    lea     rcx, [r12 + rbx]
.bs_scan:
    dec     rcx
    movzx   eax, byte [rcx]
    and     eax, 0xC0
    cmp     eax, 0x80                   ; continuation byte: keep scanning
    je      .bs_scan
    push    rcx
    mov     rsi, rcx
    call    utf8_decode                 ; edx = codepoint
    call    cp_disp_cells               ; eax = cells occupied
    mov     edi, eax
    call    console_erase_cells
    pop     rcx
    mov     rbx, rcx
    sub     rbx, r12
    jmp     .poll

; --- Esc: cancel conversion / clear preedit ---
.ime_esc:
    cmp     dword [rel ime_conv], 0
    jne     .ime_cancel_conv
    cmp     dword [rel ime_pre_len], 0
    jne     .esc_clear
    cmp     dword [rel ime_rbuf_len], 0
    jne     .esc_clear
    jmp     .poll
.esc_clear:
    mov     edi, [rel ime_disp_cells]
    call    console_erase_cells
    mov     dword [rel ime_pre_len], 0
    mov     dword [rel ime_rbuf_len], 0
    mov     dword [rel ime_disp_cells], 0
    jmp     .poll

.ime_cancel_conv:
    mov     dword [rel ime_conv], 0
    mov     dword [rel ime_seg_len], 0
    call    ime_redraw                  ; segment shows as kana again
    jmp     .poll

; --- IME mode toggle (F9 / Ctrl+Space) ---
.ime_toggle:
    cmp     byte [rel ime_on], 0
    jne     .toggle_off
    mov     byte [rel ime_on], 1
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    lea     rdi, [rel str_ime_jp]
    call    console_write_cstr
    mov     dil, VGA_ATTR_WHITE
    call    vga_set_color
    jmp     .poll
.toggle_off:
    mov     byte [rel ime_on], 0
    cmp     dword [rel ime_conv], 0
    je      .off_commit
    mov     dword [rel ime_conv], 0
    mov     dword [rel ime_seg_len], 0
    call    ime_redraw
.off_commit:
    cmp     dword [rel ime_pre_len], 0
    jne     .off_do_commit
    cmp     dword [rel ime_rbuf_len], 0
    je      .off_marker
.off_do_commit:
    mov     [rel rl_len], rbx
    call    ime_commit_preedit
    mov     rbx, [rel rl_len]
.off_marker:
    mov     dil, VGA_ATTR_GREY
    call    vga_set_color
    lea     rdi, [rel str_ime_en]
    call    console_write_cstr
    mov     dil, VGA_ATTR_WHITE
    call    vga_set_color
    jmp     .poll

; --- Ctrl-D: EOF only when no IME edit is pending ---
.ime_ctrld:
    cmp     dword [rel ime_pre_len], 0
    jne     .poll
    cmp     dword [rel ime_rbuf_len], 0
    jne     .poll
    cmp     dword [rel ime_conv], 0
    jne     .poll
    jmp     .got_eof

; --- Enter: confirm segment / flush preedit / submit line ---
.ime_enter:
    cmp     dword [rel ime_conv], 0
    jne     .ime_confirm_seg
    cmp     dword [rel ime_pre_len], 0
    jne     .enter_flush
    cmp     dword [rel ime_rbuf_len], 0
    jne     .enter_flush
    jmp     .enter
.enter_flush:
    mov     [rel rl_len], rbx
    call    ime_commit_preedit
    mov     rbx, [rel rl_len]
    jmp     .enter

; Confirm the conversion segment: the chosen surface becomes committed
; text; the rest of the preedit (suffix) stays editable.
.ime_confirm_seg:
    mov     edi, [rel ime_disp_cells]
    call    console_erase_cells
    mov     dword [rel ime_disp_cells], 0
    mov     eax, [rel ime_cand_idx]
    call    cand_surface                ; -> rsi = surface, edx = len
    mov     rcx, r13
    sub     rcx, rbx                    ; room left in the line buffer
    cmp     rdx, rcx
    cmova   rdx, rcx
    mov     rdi, r12
    add     rdi, rbx
    push    rsi
    push    rdx
    mov     rcx, rdx
    rep     movsb                       ; append surface to the line
    pop     rsi                         ; len copied
    pop     rdi                         ; start of copied text
    add     rbx, rsi
    call    console_write               ; echo it as normal text
    ; Drop the segment bytes from the front of the preedit
    mov     ecx, [rel ime_pre_len]
    sub     ecx, [rel ime_seg_len]      ; suffix length
    lea     rsi, [rel ime_pre]
    add     rsi, [rel ime_seg_len]
    lea     rdi, [rel ime_pre]
    mov     [rel ime_pre_len], ecx
    rep     movsb
    mov     dword [rel ime_conv], 0
    mov     dword [rel ime_seg_len], 0
    call    ime_redraw                  ; draw the remaining suffix
    jmp     .poll

.got_cr:
    mov     byte [rel last_was_cr], 1
    jmp     .ime_enter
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
; 3b. Japanese IME (romaji -> hiragana -> kanji), used by console_readline
;
; Mode: OFF at boot. F9 or Ctrl+Space toggles (a [JP] / [EN] marker is
; printed on the line). While ON:
;   - lowercase letters feed the romaji converter; the un-converted
;     preedit (kana + pending romaji tail) is shown in cyan.
;   - ',' '.' '-' produce 、 。 ー.
;   - Space starts conversion of the longest dictionary-matched prefix
;     of the preedit; the active candidate is shown in green, Space
;     cycles candidates, digits 1-9 pick one, Enter confirms the
;     segment, Esc (or Backspace) cancels back to kana.
;   - Enter with a pending preedit commits it as kana, then submits.
;   - Backspace deletes by character (romaji letter, kana, or one
;     committed UTF-8 character) and erases exactly its display cells.
; Dictionary: jpdict.bin (IPADIC-derived, generated by
; scripts/gen_jp_assets.py): "JPD1", u32 n, u32 pool_off, u32 cand_off,
; index[n] = {u32 reading_off, u32 cand_off}, pool = NUL-terminated
; hiragana readings sorted by UTF-8 bytes, cand blob per reading:
; u8 count, count x {u8 len, surface bytes}.
; ============================================================================

; void pre_append_bytes(const uint8 *s in rsi, uint32 len in edx)
pre_append_bytes:
    mov     ecx, [rel ime_pre_len]
    mov     eax, ecx
    add     eax, edx
    cmp     eax, IME_PRE_MAX
    jbe     .room
    mov     edx, IME_PRE_MAX
    sub     edx, ecx                    ; truncate to fit (may become 0)
    mov     eax, IME_PRE_MAX
.room:
    test    edx, edx
    jz      .done
    lea     rdi, [rel ime_pre]
    add     rdi, rcx
    mov     ecx, edx
    rep     movsb
    mov     [rel ime_pre_len], eax
.done:
    ret

; void pre_append_cstr(const char *s in rsi)  (NUL-terminated)
pre_append_cstr:
    xor     edx, edx
.len:
    cmp     byte [rsi + rdx], 0
    je      pre_append_bytes
    inc     rdx
    jmp     .len

; void pre_drop_last_char(void) — remove the last UTF-8 char of the preedit
pre_drop_last_char:
    mov     ecx, [rel ime_pre_len]
    test    ecx, ecx
    jz      .done
    dec     ecx
.scan:
    test    ecx, ecx
    jz      .store
    lea     rax, [rel ime_pre]
    movzx   eax, byte [rax + rcx]
    and     eax, 0xC0
    cmp     eax, 0x80
    jne     .store
    dec     ecx
    jmp     .scan
.store:
    mov     [rel ime_pre_len], ecx
.done:
    ret

; Internal: drop the first romaji buffer character
rbuf_drop1:
    mov     ecx, [rel ime_rbuf_len]
    test    ecx, ecx
    jz      .done
    dec     ecx
    mov     [rel ime_rbuf_len], ecx
    lea     rsi, [rel ime_rbuf + 1]
    lea     rdi, [rel ime_rbuf]
    rep     movsb
.done:
    ret

; romaji_find(const uint8 *s in rsi, uint32 len in edx)
;   -> rax = kana cstr or 0, ecx = class (bit0: exact match, bit1: the
;      buffer is a proper prefix of some entry)
romaji_find:
    push    rbx
    push    r12
    push    r13
    mov     r12, rsi                    ; buffer
    mov     r13d, edx                   ; buffer length
    xor     ebx, ebx                    ; flags
    xor     r10, r10                    ; saved kana ptr
    lea     r8, [rel romaji_tbl]
.walk:
    cmp     byte [r8], 0
    je      .done
    ; Entry romaji length -> r9
    xor     r9, r9
.elen:
    cmp     byte [r8 + r9], 0
    je      .have_elen
    inc     r9
    jmp     .elen
.have_elen:
    ; Compare min(len, elen) bytes
    mov     rcx, r13
    cmp     rcx, r9
    cmova   rcx, r9
    xor     rdx, rdx
.cmp:
    cmp     rdx, rcx
    jae     .prefix_of_each_other
    movzx   eax, byte [r12 + rdx]
    cmp     al, byte [r8 + rdx]
    jne     .next
    inc     rdx
    jmp     .cmp
.prefix_of_each_other:
    cmp     r13, r9
    je      .exact
    ja      .next                       ; buffer longer: no relation
    or      ebx, 2                      ; buffer is a proper prefix
    jmp     .next
.exact:
    or      ebx, 1
    lea     r10, [r8 + r9 + 1]          ; kana string follows the romaji
.next:
    lea     r8, [r8 + r9 + 1]           ; skip romaji + NUL
.kskip:
    cmp     byte [r8], 0
    je      .kdone
    inc     r8
    jmp     .kskip
.kdone:
    inc     r8                          ; skip kana NUL
    jmp     .walk
.done:
    mov     rax, r10
    mov     ecx, ebx
    pop     r13
    pop     r12
    pop     rbx
    ret

; void romaji_feed(uint8 c in al) — one lowercase letter into the converter
romaji_feed:
    push    rbx
    push    r12
    movzx   eax, al
    mov     ecx, [rel ime_rbuf_len]
    cmp     ecx, 7
    jae     .done
    lea     rdx, [rel ime_rbuf]
    mov     [rdx + rcx], al
    inc     ecx
    mov     [rel ime_rbuf_len], ecx
.loop:
    mov     ecx, [rel ime_rbuf_len]
    test    ecx, ecx
    jz      .done
    lea     r12, [rel ime_rbuf]
    ; --- 'n' rules (checked before the table) ---
    cmp     byte [r12], 'n'
    jne     .table
    cmp     ecx, 2
    jb      .table                      ; lone 'n': table says "prefix"
    movzx   eax, byte [r12 + 1]
    cmp     eax, 'n'
    je      .emit_n2
    cmp     eax, 0x27                   ; apostrophe: "n'" -> ん
    je      .emit_n2
    cmp     eax, 'a'
    je      .table
    cmp     eax, 'i'
    je      .table
    cmp     eax, 'u'
    je      .table
    cmp     eax, 'e'
    je      .table
    cmp     eax, 'o'
    je      .table
    cmp     eax, 'y'
    je      .table
    ; 'n' before any other letter -> ん, then reprocess the rest
    lea     rsi, [rel kana_n]
    call    pre_append_cstr
    call    rbuf_drop1
    jmp     .loop
.emit_n2:
    lea     rsi, [rel kana_n]
    call    pre_append_cstr
    call    rbuf_drop1
    call    rbuf_drop1
    jmp     .loop
.table:
    lea     rsi, [rel ime_rbuf]
    mov     edx, [rel ime_rbuf_len]
    call    romaji_find                 ; rax = kana, ecx = class
    cmp     ecx, 1
    je      .emit_exact
    test    ecx, ecx
    jnz     .done                       ; prefix (or exact+prefix): wait
    ; No relation to any entry: sokuon rules, else literal passthrough
    mov     ecx, [rel ime_rbuf_len]
    cmp     ecx, 2
    jb      .literal
    movzx   eax, byte [rel ime_rbuf]
    cmp     al, byte [rel ime_rbuf + 1]
    je      .maybe_sokuon
    cmp     al, 't'
    jne     .literal
    cmp     byte [rel ime_rbuf + 1], 'c'
    jne     .literal
    cmp     ecx, 3
    jae     .chk_tch
    jmp     .emit_sokuon                ; "tc" -> っ + pending "c"
.chk_tch:
    cmp     byte [rel ime_rbuf + 2], 'h'
    je      .emit_sokuon                ; "tch" -> っ + pending "ch"
    jmp     .literal
.maybe_sokuon:
    cmp     al, 'a'
    je      .literal
    cmp     al, 'i'
    je      .literal
    cmp     al, 'u'
    je      .literal
    cmp     al, 'e'
    je      .literal
    cmp     al, 'o'
    je      .literal
.emit_sokuon:
    lea     rsi, [rel kana_xtu]
    call    pre_append_cstr
    call    rbuf_drop1
    jmp     .loop
.emit_exact:
    mov     rsi, rax
    call    pre_append_cstr
    mov     dword [rel ime_rbuf_len], 0
    jmp     .loop
.literal:
    lea     rsi, [rel ime_rbuf]
    mov     edx, 1
    call    pre_append_bytes            ; keep the letter as-is
    call    rbuf_drop1
    jmp     .loop
.done:
    pop     r12
    pop     rbx
    ret

; void romaji_flush(void) — resolve pending romaji into the preedit
romaji_flush:
    push    rbx
    mov     ebx, [rel ime_rbuf_len]
    test    ebx, ebx
    jz      .done
    cmp     ebx, 1
    jne     .not_single_n
    cmp     byte [rel ime_rbuf], 'n'
    jne     .not_single_n
    lea     rsi, [rel kana_n]
    call    pre_append_cstr
    jmp     .clear
.not_single_n:
    lea     rsi, [rel ime_rbuf]
    mov     edx, ebx
    call    romaji_find
    cmp     ecx, 1
    jne     .literal
    mov     rsi, rax
    call    pre_append_cstr
    jmp     .clear
.literal:
    lea     rsi, [rel ime_rbuf]
    mov     edx, ebx
    call    pre_append_bytes
.clear:
    mov     dword [rel ime_rbuf_len], 0
.done:
    pop     rbx
    ret

; dict_lookup(const uint8 *key in rsi, uint32 klen in edx)
;   -> rax = candidate block ptr (u8 count, then {u8 len, bytes}...) or 0,
;      ecx = candidate count
dict_lookup:
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     ebx, edx                    ; klen
    lea     r8, [rel jpdict_bin]
    mov     r10d, [r8 + 8]              ; pool_off
    mov     r11d, [r8 + 12]             ; cand_off
    xor     r12d, r12d                  ; lo
    mov     r13d, [r8 + 4]              ; hi = n_readings
.lp:
    cmp     r12d, r13d
    jae     .nf
    mov     eax, r12d
    add     eax, r13d
    shr     eax, 1
    mov     r14d, eax                   ; mid
    mov     eax, r14d
    shl     rax, 3
    lea     rax, [r8 + rax + 16]        ; index entry for mid
    mov     edx, [rax]                  ; reading_off
    mov     r9d, [rax + 4]              ; cand_off (entry)
    lea     rdi, [r8 + r10]
    add     rdi, rdx                    ; pool string
    xor     ecx, ecx                    ; i
.cmp:
    cmp     ecx, ebx
    jae     .a_end
    movzx   eax, byte [rsi + rcx]
    jmp     .have_a
.a_end:
    xor     eax, eax
.have_a:
    movzx   edx, byte [rdi + rcx]
    cmp     eax, edx
    jb      .less
    ja      .greater
    test    eax, eax
    jz      .equal
    inc     ecx
    jmp     .cmp
.less:
    mov     r13d, r14d
    jmp     .lp
.greater:
    lea     r12d, [r14 + 1]
    jmp     .lp
.equal:
    lea     rax, [r8 + r11]
    add     rax, r9                     ; candidate block
    movzx   ecx, byte [rax]
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
.nf:
    xor     eax, eax
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; cand_surface(uint32 idx in eax) -> rsi = surface ptr, edx = length
cand_surface:
    mov     rcx, [rel ime_cand_blk]
    inc     rcx                         ; skip count byte
.skip:
    test    eax, eax
    jz      .here
    movzx   edx, byte [rcx]
    lea     rcx, [rcx + rdx + 1]
    dec     eax
    jmp     .skip
.here:
    movzx   edx, byte [rcx]
    lea     rsi, [rcx + 1]
    ret

; int ime_convert_start(void) -> eax = 1 if conversion started, else 0
; Finds the longest preedit prefix present in the dictionary and makes
; it the active conversion segment.
ime_convert_start:
    mov     edx, [rel ime_pre_len]
.try:
    test    edx, edx
    jz      .none
    lea     rsi, [rel ime_pre]
    push    rdx
    call    dict_lookup                 ; rax = block, ecx = count
    pop     rdx
    test    rax, rax
    jnz     .found
    ; Step back one character (to the previous UTF-8 boundary)
    mov     ecx, edx
    dec     ecx
.step:
    test    ecx, ecx
    jz      .none
    lea     rax, [rel ime_pre]
    movzx   eax, byte [rax + rcx]
    and     eax, 0xC0
    cmp     eax, 0x80
    jne     .stepped
    dec     ecx
    jmp     .step
.stepped:
    mov     edx, ecx
    jmp     .try
.found:
    mov     [rel ime_seg_len], edx
    mov     [rel ime_cand_blk], rax
    mov     [rel ime_cand_cnt], ecx
    mov     dword [rel ime_cand_idx], 0
    mov     dword [rel ime_conv], 1
    mov     eax, 1
    ret
.none:
    xor     eax, eax
    ret

; uint32 str_cells(const uint8 *s in rsi, uint32 len in edx) -> eax
str_cells:
    push    rbx
    push    r12
    push    r13
    mov     r12, rsi
    lea     rbx, [rsi + rdx]            ; end
    xor     r13d, r13d                  ; cell total
.lp:
    cmp     r12, rbx
    jae     .done
    mov     rsi, r12
    call    utf8_decode                 ; edx = cp, eax = byte len
    add     r12, rax
    call    cp_disp_cells               ; eax = 1 or 2
    add     r13d, eax
    jmp     .lp
.done:
    mov     eax, r13d
    pop     r13
    pop     r12
    pop     rbx
    ret

; void ime_redraw(void) — erase the old preedit display and draw the
; current one (kana/romaji in cyan, the active candidate in green).
ime_redraw:
    push    rbx
    push    r12
    push    r13
    mov     edi, [rel ime_disp_cells]
    call    console_erase_cells
    cmp     dword [rel ime_conv], 0
    jne     .conv
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    lea     rdi, [rel ime_pre]
    mov     esi, [rel ime_pre_len]
    call    console_write
    lea     rdi, [rel ime_rbuf]
    mov     esi, [rel ime_rbuf_len]
    call    console_write
    lea     rsi, [rel ime_pre]
    mov     edx, [rel ime_pre_len]
    call    str_cells
    add     eax, [rel ime_rbuf_len]
    mov     [rel ime_disp_cells], eax
    jmp     .fin
.conv:
    mov     eax, [rel ime_cand_idx]
    call    cand_surface                ; rsi = surface, edx = len
    mov     r12, rsi
    mov     r13d, edx
    mov     dil, VGA_ATTR_GREEN
    call    vga_set_color
    mov     rdi, r12
    mov     esi, r13d
    call    console_write
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     eax, [rel ime_seg_len]
    lea     rdi, [rel ime_pre]
    add     rdi, rax
    mov     esi, [rel ime_pre_len]
    sub     esi, eax
    call    console_write
    mov     rsi, r12
    mov     edx, r13d
    call    str_cells
    mov     r12d, eax                   ; candidate cells
    mov     eax, [rel ime_seg_len]
    lea     rsi, [rel ime_pre]
    add     rsi, rax
    mov     edx, [rel ime_pre_len]
    sub     edx, eax
    call    str_cells
    add     eax, r12d
    mov     [rel ime_disp_cells], eax
.fin:
    mov     dil, VGA_ATTR_WHITE
    call    vga_set_color
    pop     r13
    pop     r12
    pop     rbx
    ret

; void ime_commit_preedit(void)
; Commits the whole preedit (romaji tail flushed first) into the line
; buffer as ordinary text. The line state travels through rl_state_buf /
; rl_state_max / rl_len because this is called from several places in
; console_readline: set rl_len = current length before the call and
; read it back afterwards. Preserves rbx, r12, r13.
ime_commit_preedit:
    push    rbx
    push    r12
    push    r13
    push    r14
    call    romaji_flush
    mov     edi, [rel ime_disp_cells]
    call    console_erase_cells
    mov     dword [rel ime_disp_cells], 0
    mov     r12, [rel rl_state_buf]
    mov     rbx, [rel rl_len]
    mov     r13, [rel rl_state_max]
    mov     ecx, [rel ime_pre_len]
    mov     rax, r13
    sub     rax, rbx                    ; room
    cmp     rcx, rax
    cmova   rcx, rax
    mov     r14, rcx                    ; bytes to copy
    lea     rsi, [rel ime_pre]
    lea     rdi, [r12 + rbx]
    rep     movsb
    lea     rdi, [r12 + rbx]
    mov     rsi, r14
    call    console_write               ; echo as normal text
    add     rbx, r14
    mov     [rel rl_len], rbx
    mov     dword [rel ime_pre_len], 0
    mov     dword [rel ime_conv], 0
    mov     dword [rel ime_seg_len], 0
    pop     r14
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
    db 'B', 'N', 'M', '<', '>', '?', 0,   '*', 0,   ' ', 0,   0,   0,   0,   0,   0,   0
    times 64 db 0

; --- Japanese IME data ---
; Romaji -> hiragana table: pairs of NUL-terminated strings
; (romaji, kana), terminated by a single 0 byte. The 'n' rules
; (nn / n' / n+consonant -> ん) and sokuon (doubled consonants,
; "tch") are handled in code, not in this table.
romaji_tbl:
    db "a", 0, "あ", 0, "i", 0, "い", 0, "u", 0, "う", 0, "e", 0, "え", 0, "o", 0, "お", 0
    db "xa", 0, "ぁ", 0, "xi", 0, "ぃ", 0, "xu", 0, "ぅ", 0, "xe", 0, "ぇ", 0, "xo", 0, "ぉ", 0
    db "la", 0, "ぁ", 0, "li", 0, "ぃ", 0, "lu", 0, "ぅ", 0, "le", 0, "ぇ", 0, "lo", 0, "ぉ", 0
    db "ka", 0, "か", 0, "ki", 0, "き", 0, "ku", 0, "く", 0, "ke", 0, "け", 0, "ko", 0, "こ", 0
    db "kya", 0, "きゃ", 0, "kyu", 0, "きゅ", 0, "kyo", 0, "きょ", 0
    db "sa", 0, "さ", 0, "si", 0, "し", 0, "su", 0, "す", 0, "se", 0, "せ", 0, "so", 0, "そ", 0
    db "shi", 0, "し", 0, "sha", 0, "しゃ", 0, "shu", 0, "しゅ", 0, "sho", 0, "しょ", 0
    db "sya", 0, "しゃ", 0, "syu", 0, "しゅ", 0, "syo", 0, "しょ", 0
    db "ta", 0, "た", 0, "ti", 0, "ち", 0, "tu", 0, "つ", 0, "te", 0, "て", 0, "to", 0, "と", 0
    db "chi", 0, "ち", 0, "tsu", 0, "つ", 0, "cha", 0, "ちゃ", 0, "chu", 0, "ちゅ", 0, "cho", 0, "ちょ", 0
    db "tya", 0, "ちゃ", 0, "tyu", 0, "ちゅ", 0, "tyo", 0, "ちょ", 0
    db "cya", 0, "ちゃ", 0, "cyu", 0, "ちゅ", 0, "cyo", 0, "ちょ", 0
    db "tha", 0, "てゃ", 0, "thi", 0, "てぃ", 0, "thu", 0, "てゅ", 0, "the", 0, "てぇ", 0, "tho", 0, "てょ", 0
    db "na", 0, "な", 0, "ni", 0, "に", 0, "nu", 0, "ぬ", 0, "ne", 0, "ね", 0, "no", 0, "の", 0
    db "nya", 0, "にゃ", 0, "nyu", 0, "にゅ", 0, "nyo", 0, "にょ", 0
    db "ha", 0, "は", 0, "hi", 0, "ひ", 0, "hu", 0, "ふ", 0, "he", 0, "へ", 0, "ho", 0, "ほ", 0
    db "fu", 0, "ふ", 0, "fa", 0, "ふぁ", 0, "fi", 0, "ふぃ", 0, "fe", 0, "ふぇ", 0, "fo", 0, "ふぉ", 0
    db "hya", 0, "ひゃ", 0, "hyu", 0, "ひゅ", 0, "hyo", 0, "ひょ", 0
    db "ma", 0, "ま", 0, "mi", 0, "み", 0, "mu", 0, "む", 0, "me", 0, "め", 0, "mo", 0, "も", 0
    db "mya", 0, "みゃ", 0, "myu", 0, "みゅ", 0, "myo", 0, "みょ", 0
    db "ya", 0, "や", 0, "yu", 0, "ゆ", 0, "yo", 0, "よ", 0
    db "xya", 0, "ゃ", 0, "xyu", 0, "ゅ", 0, "xyo", 0, "ょ", 0
    db "lya", 0, "ゃ", 0, "lyu", 0, "ゅ", 0, "lyo", 0, "ょ", 0
    db "ra", 0, "ら", 0, "ri", 0, "り", 0, "ru", 0, "る", 0, "re", 0, "れ", 0, "ro", 0, "ろ", 0
    db "rya", 0, "りゃ", 0, "ryu", 0, "りゅ", 0, "ryo", 0, "りょ", 0
    db "wa", 0, "わ", 0, "wi", 0, "ゐ", 0, "we", 0, "ゑ", 0, "wo", 0, "を", 0
    db "xwa", 0, "ゎ", 0, "lwa", 0, "ゎ", 0
    db "ga", 0, "が", 0, "gi", 0, "ぎ", 0, "gu", 0, "ぐ", 0, "ge", 0, "げ", 0, "go", 0, "ご", 0
    db "gya", 0, "ぎゃ", 0, "gyu", 0, "ぎゅ", 0, "gyo", 0, "ぎょ", 0
    db "za", 0, "ざ", 0, "zi", 0, "じ", 0, "zu", 0, "ず", 0, "ze", 0, "ぜ", 0, "zo", 0, "ぞ", 0
    db "ji", 0, "じ", 0, "ja", 0, "じゃ", 0, "ju", 0, "じゅ", 0, "jo", 0, "じょ", 0
    db "jya", 0, "じゃ", 0, "jyu", 0, "じゅ", 0, "jyo", 0, "じょ", 0
    db "zya", 0, "じゃ", 0, "zyu", 0, "じゅ", 0, "zyo", 0, "じょ", 0
    db "da", 0, "だ", 0, "di", 0, "ぢ", 0, "du", 0, "づ", 0, "de", 0, "で", 0, "do", 0, "ど", 0
    db "dya", 0, "ぢゃ", 0, "dyu", 0, "ぢゅ", 0, "dyo", 0, "ぢょ", 0
    db "ba", 0, "ば", 0, "bi", 0, "び", 0, "bu", 0, "ぶ", 0, "be", 0, "べ", 0, "bo", 0, "ぼ", 0
    db "bya", 0, "びゃ", 0, "byu", 0, "びゅ", 0, "byo", 0, "びょ", 0
    db "pa", 0, "ぱ", 0, "pi", 0, "ぴ", 0, "pu", 0, "ぷ", 0, "pe", 0, "ぺ", 0, "po", 0, "ぽ", 0
    db "pya", 0, "ぴゃ", 0, "pyu", 0, "ぴゅ", 0, "pyo", 0, "ぴょ", 0
    db "va", 0, "ゔぁ", 0, "vi", 0, "ゔぃ", 0, "vu", 0, "ゔ", 0, "ve", 0, "ゔぇ", 0, "vo", 0, "ゔぉ", 0
    db "xtu", 0, "っ", 0, "ltu", 0, "っ", 0, "xtsu", 0, "っ", 0, "ltsu", 0, "っ", 0
    db "xka", 0, "ヵ", 0, "xke", 0, "ヶ", 0
    db 0

kana_n:         db "ん", 0
kana_xtu:       db "っ", 0
str_kuten:      db "、", 0
str_maru:       db "。", 0
str_chouon:     db "ー", 0
str_ime_jp:     db " [JP]", 0
str_ime_en:     db " [EN]", 0

; Japanese font (JIS X 0208, Shinonome Gothic 16) and the IME conversion
; dictionary (IPADIC-derived). Generated by scripts/gen_jp_assets.py;
; see X395-DESIGN.md for sources and licenses.
align 16
jpfont_bin:
    incbin "jpfont.bin"
align 16
jpdict_bin:
    incbin "jpdict.bin"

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
ps2_ctrl:       resb 1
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

; --- Japanese IME state ---
ime_on:         resb 1                  ; mode: persists across lines
                resb 3
ime_rbuf:       resb 8                  ; pending romaji letters
ime_rbuf_len:   resd 1
ime_pre:        resb IME_PRE_MAX        ; preedit (UTF-8 kana)
ime_pre_len:    resd 1
ime_disp_cells: resd 1                  ; cells the preedit display occupies
ime_conv:       resd 1                  ; 1 while a candidate is shown
ime_seg_len:    resd 1                  ; bytes of the converting segment
ime_cand_cnt:   resd 1
ime_cand_idx:   resd 1
ime_cand_blk:   resq 1                  ; candidate block ptr (in jpdict)
rl_state_buf:   resq 1                  ; console_readline line state,
rl_state_max:   resq 1                  ; shared with the IME helpers
rl_len:         resq 1
