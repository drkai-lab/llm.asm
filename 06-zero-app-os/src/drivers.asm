; ============================================================================
; src/drivers.asm — Bare-Metal Hardware Drivers for Zero-App Ephemeral OS
;
;   1. COM1 Serial UART (0x3F8, 115200 8N1)
;   2. PCI Scan + Bochs VBE Dispi (BGA) 1024x768x32bpp Linear Framebuffer
;   3. Crisp 8x16 Bitmap Font Renderer (HUD Bar + FB Console)
;   4. 8259 PIC Remap & Mask + PIT Ch2 / RDTSC + 1 kHz Local APIC Timer
;   5. PS/2 8042 Keyboard & Auxiliary Mouse Driver (1 kHz polled into ABI)
;   6. Clean ACPI / QEMU Poweroff
; ============================================================================

bits 64
default rel

%include "constants.inc"

extern g_boot_tsc
extern g_mb_magic
extern g_mb_info
extern g_abi_page
extern obsd_poll

section .text

global serial_init
global serial_putc
global serial_try_getc
global serial_write_cstr
global serial_write_hex64
global serial_write_dec
global fb_init
global fb_clear_app
global fb_blit_160x120_6x
global fb_blit_160x120_4x
global fb_draw_char_8x16
global fb_fill_rect
global g_split_mode
global ps2_sample_input5
global fb_draw_hud_bar
global fb_console_clear
global fb_console_putc
global fb_console_write_cstr
global fb_console_set_fg
global console_putc
global console_write_cstr
global console_write_hex64
global console_write_dec
global console_readline
global pic_remap_and_mask
global pit_delay_us
global timer_init
global timer_ns
global apic_timer_init
global ps2_init
extern usb2ps2_init
extern usb2ps2_poll
extern usb2ps2_kbd_byte
extern usb2ps2_mouse_byte
extern ehci_hid_init
extern ehci_kbd_byte
global ps2_poll_all
global ps2_pop_key
global ps2_flush_keys
global qemu_shutdown
global g_lfb_phys
global g_fb_width
global g_fb_height
global g_fb_pitch
global g_fbc_cols
global g_fbc_rows
global g_apic_base
global g_tsc_hz
global g_tsc_mhz
global g_esc_pressed

; ============================================================================
; 1. COM1 Serial UART (0x3F8, 115200 8N1)
; ============================================================================
serial_init:
    mov     dx, COM1_IER
    xor     al, al
    out     dx, al
    mov     dx, COM1_LCR
    mov     al, 0x80
    out     dx, al
    mov     dx, COM1_PORT
    mov     al, 0x01
    out     dx, al
    mov     dx, COM1_IER
    xor     al, al
    out     dx, al
    mov     dx, COM1_LCR
    mov     al, 0x03
    out     dx, al
    mov     dx, COM1_FCR
    mov     al, 0xC7
    out     dx, al
    mov     dx, COM1_MCR
    mov     al, 0x03
    out     dx, al
    ret

; void serial_putc(uint8 al) — preserves rdi, rsi, rcx, rbx
serial_putc:
    mov     r8b, al
    mov     dx, COM1_LSR
.wait:
    in      al, dx
    test    al, 0x20
    jz      .wait
    mov     dx, COM1_PORT
    mov     al, r8b
    out     dx, al
    ret

; int32 serial_try_getc(void) -> eax = byte or -1
serial_try_getc:
    mov     dx, COM1_LSR
    in      al, dx
    cmp     al, 0xFF                    ; floating bus: no UART (would look like data ready forever)
    je      .none
    test    al, 0x01
    jz      .none
    mov     dx, COM1_PORT
    xor     eax, eax
    in      al, dx
    ret
.none:
    mov     eax, -1
    ret

serial_write_cstr:
    push    rbx
    mov     rbx, rdi
.lp:
    movzx   eax, byte [rbx]
    test    al, al
    jz      .done
    call    serial_putc
    inc     rbx
    jmp     .lp
.done:
    pop     rbx
    ret

serial_write_hex64:
    push    rbx
    push    r12
    mov     r12, rdi
    mov     ebx, 60
.lp:
    mov     rax, r12
    mov     ecx, ebx
    shr     rax, cl
    and     eax, 0x0F
    lea     rdx, [rel hex_digits]
    mov     al, [rdx + rax]
    call    serial_putc
    sub     ebx, 4
    jns     .lp
    pop     r12
    pop     rbx
    ret

serial_write_dec:
    push    rbx
    sub     rsp, 32
    mov     rax, rdi
    lea     rbx, [rsp + 31]
    mov     byte [rbx], 0
    test    rax, rax
    jnz     .div_lp
    dec     rbx
    mov     byte [rbx], '0'
    jmp     .emit
.div_lp:
    test    rax, rax
    jz      .emit
    xor     edx, edx
    mov     rcx, 10
    div     rcx
    add     dl, '0'
    dec     rbx
    mov     [rbx], dl
    jmp     .div_lp
.emit:
    mov     rdi, rbx
    call    serial_write_cstr
    add     rsp, 32
    pop     rbx
    ret

; ============================================================================
; 2. PCI Scan + Bochs VBE Dispi (BGA) 1024x768x32bpp Linear Framebuffer
; ============================================================================

; uint32 pci_read32(uint8 bus in edi, uint8 dev in esi, uint8 func in edx, uint8 off in ecx)
pci_read32:
    mov     eax, edi
    shl     eax, 16
    shl     esi, 11
    or      eax, esi
    shl     edx, 8
    or      eax, edx
    and     ecx, 0xFC
    or      eax, ecx
    or      eax, 0x80000000
    mov     dx, PCI_CONFIG_ADDR
    out     dx, eax
    mov     dx, PCI_CONFIG_DATA
    in      eax, dx
    ret

; void bga_write(uint16 reg in di, uint16 val in si)
bga_write:
    mov     dx, VBE_DISPI_IOPORT_INDEX
    mov     ax, di
    out     dx, ax
    mov     dx, VBE_DISPI_IOPORT_DATA
    mov     ax, si
    out     dx, ax
    ret

; uint64 fb_init(void) -> rax = physical LFB base address (sets 1024x768x32bpp)
fb_init:
    push    rbx
    push    r12

    ; GOP/VBE framebuffer from the loader (UEFI GOP via GRUB, or a VBE mode). Any
    ; 32 bpp direct-RGB mode at least 640x480 is accepted, including the T100's
    ; 1366x768 panel. Pitch may be wider than width*4. Otherwise program Bochs.
    mov     dword [rel g_fb_width], FB_WIDTH
    mov     dword [rel g_fb_height], FB_HEIGHT
    mov     dword [rel g_fb_pitch], FB_STRIDE
    mov     byte [rel g_fb_src_gop], 0
    cmp     dword [rel g_mb_magic], MB_BOOTLOADER_MAGIC
    jne     .pci_scan
    mov     eax, [rel g_mb_info]
    test    eax, eax
    jz      .pci_scan
    test    dword [rax + MBI_FLAGS], (1 << 12)
    jz      .pci_scan
    cmp     byte [rax + MBI_FB_TYPE], 1
    jne     .pci_scan
    cmp     byte [rax + MBI_FB_BPP], 32
    jne     .pci_scan
    mov     ecx, [rax + MBI_FB_WIDTH]
    cmp     ecx, 640
    jb      .pci_scan
    cmp     ecx, 4096
    ja      .pci_scan
    mov     edx, [rax + MBI_FB_HEIGHT]
    cmp     edx, 480
    jb      .pci_scan
    cmp     edx, 2160
    ja      .pci_scan
    mov     r8d, [rax + MBI_FB_PITCH]
    mov     r9d, ecx
    shl     r9d, 2
    cmp     r8d, r9d
    jb      .pci_scan
    mov     r12, [rax + MBI_FB_ADDR]
    test    r12, r12
    jz      .pci_scan
    mov     r10, 0x2FFD00000
    cmp     r12, r10
    ja      .pci_scan
    mov     [rel g_fb_width], ecx
    mov     [rel g_fb_height], edx
    mov     [rel g_fb_pitch], r8d
    mov     byte [rel g_fb_src_gop], 1
    mov     [rel g_lfb_phys], r12
    jmp     .geom

.pci_scan:
    ; Scan PCI bus 0, dev 0..31 for Bochs VGA (vendor 0x1234, device 0x1111)
    mov     r12, 0xFD000000             ; safe fallback for QEMU i440fx
    xor     ebx, ebx
.pci_lp:
    cmp     ebx, 32
    jae     .program_bga
    xor     edi, edi                    ; bus 0
    mov     esi, ebx                    ; dev
    xor     edx, edx                    ; func 0
    xor     ecx, ecx                    ; reg 0x00 (vendor/device)
    call    pci_read32
    cmp     eax, 0x11111234
    je      .found_bga
    inc     ebx
    jmp     .pci_lp

.found_bga:
    xor     edi, edi
    mov     esi, ebx
    xor     edx, edx
    mov     ecx, 0x10                   ; BAR0
    call    pci_read32
    and     eax, 0xFFFFFFF0             ; clear BAR type bits
    mov     r12d, eax                   ; zero-extend to 64-bit

.program_bga:
    mov     [rel g_lfb_phys], r12

    ; Program Bochs VBE Dispi -> 1024 x 768 x 32bpp LFB
    mov     di, VBE_DISPI_INDEX_ENABLE
    mov     si, VBE_DISPI_DISABLED
    call    bga_write

    mov     di, VBE_DISPI_INDEX_XRES
    mov     si, FB_WIDTH
    call    bga_write

    mov     di, VBE_DISPI_INDEX_YRES
    mov     si, FB_HEIGHT
    call    bga_write

    mov     di, VBE_DISPI_INDEX_BPP
    mov     si, FB_BPP
    call    bga_write

    mov     di, VBE_DISPI_INDEX_VIRT_WIDTH
    mov     si, FB_WIDTH
    call    bga_write

    mov     di, VBE_DISPI_INDEX_VIRT_HEIGHT
    mov     si, FB_HEIGHT
    call    bga_write

    mov     di, VBE_DISPI_INDEX_X_OFFSET
    xor     si, si
    call    bga_write

    mov     di, VBE_DISPI_INDEX_Y_OFFSET
    xor     si, si
    call    bga_write

    mov     di, VBE_DISPI_INDEX_ENABLE
    mov     si, VBE_DISPI_ENABLED | VBE_DISPI_LFB_ENABLED
    call    bga_write
    mov     dword [rel g_fb_width], FB_WIDTH
    mov     dword [rel g_fb_height], FB_HEIGHT
    mov     dword [rel g_fb_pitch], FB_STRIDE
    mov     byte [rel g_fb_src_gop], 0

.geom:
    ; Text grid: 8x16 glyphs, leave a small margin, cap so the HUD layout stays familiar.
    mov     eax, [rel g_fb_width]
    sub     eax, 24
    shr     eax, 3
    cmp     eax, 40
    jae     .cols_lo
    mov     eax, 40
.cols_lo:
    cmp     eax, 160
    jbe     .cols_hi
    mov     eax, 160
.cols_hi:
    mov     [rel g_fbc_cols], eax
    mov     eax, [rel g_fb_height]
    sub     eax, 56
    shr     eax, 4
    cmp     eax, 16
    jae     .rows_lo
    mov     eax, 16
.rows_lo:
    cmp     eax, 48
    jbe     .rows_hi
    mov     eax, 48
.rows_hi:
    mov     [rel g_fbc_rows], eax

.console_init:
    ; Initialize FB console state
    mov     dword [rel fbc_col], 0
    mov     dword [rel fbc_row], 0
    mov     dword [rel fbc_fg], 0x00E0E8F0
    mov     dword [rel fbc_bg], 0x0010141C

    ; Clear app canvas to dark slate
    mov     edi, 0x0010141C
    call    fb_clear_app

    lea     rdi, [rel msg_fb]
    call    console_write_cstr
    mov     edi, [rel g_fb_width]
    call    console_write_dec
    lea     rdi, [rel msg_fb_x]
    call    console_write_cstr
    mov     edi, [rel g_fb_height]
    call    console_write_dec
    lea     rdi, [rel msg_fb_p]
    call    console_write_cstr
    mov     edi, [rel g_fb_pitch]
    call    console_write_dec
    lea     rdi, [rel msg_fb_bga]
    cmp     byte [rel g_fb_src_gop], 0
    je      .fb_src
    lea     rdi, [rel msg_fb_gop]
.fb_src:
    call    console_write_cstr

    mov     rax, r12
    pop     r12
    pop     rbx
    ret

; void fb_clear_app(uint32 color in edi)
; Clears rows 32..767 (app canvas area) using physical LFB address

; ----------------------------------------------------------------------------
; void fb_blit_160x120_6x(const uint32 *src_160x120 in rdi)
; Integer 6x nearest-neighbor upscaler: 160x120 -> 960x720 centered at (32, 40)
; ----------------------------------------------------------------------------
fb_blit_160x120_6x:
    cmp     dword [rel g_split_mode], 0
    je      .full_6x
    mov     esi, 374
    mov     edx, 72
    jmp     fb_blit_160x120_4x
.full_6x:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15

    mov     r12, rdi
    mov     ebp, [rel g_fb_pitch]
    mov     r13, [rel g_lfb_phys]
    mov     eax, ebp
    imul    eax, eax, FB160_OFF_Y
    add     r13, rax
    add     r13, FB160_OFF_X * 4

    mov     r14d, FB160_HEIGHT
.row_lp:
    mov     rdi, r13
    mov     rsi, r12
    mov     ecx, FB160_WIDTH
.px_lp:
    mov     eax, [rsi]
    mov     [rdi +  0], eax
    mov     [rdi +  4], eax
    mov     [rdi +  8], eax
    mov     [rdi + 12], eax
    mov     [rdi + 16], eax
    mov     [rdi + 20], eax
    add     rsi, 4
    add     rdi, 24
    dec     ecx
    jnz     .px_lp

    mov     r15d, 5
    mov     rbx, r13
.dup_lp:
    add     rbx, rbp
    mov     rsi, r13
    mov     rdi, rbx
    mov     ecx, 480
    rep     movsq
    dec     r15d
    jnz     .dup_lp

    add     r12, FB160_STRIDE
    mov     eax, ebp
    imul    eax, eax, 6
    add     r13, rax
    dec     r14d
    jnz     .row_lp

    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret


; ----------------------------------------------------------------------------
; void fb_blit_160x120_4x(const uint32 *src in rdi, uint32 off_x in esi, uint32 off_y in edx)
; Integer 4x nearest-neighbor upscaler: 160x120 -> 640x480 at (off_x, off_y)
; Never touches anything outside [off_x..off_x+639, off_y..off_y+479]!
; ----------------------------------------------------------------------------
fb_blit_160x120_4x:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15

    mov     r12, rdi                    ; src 160x120
    mov     ebp, [rel g_fb_pitch]
    mov     r13, [rel g_lfb_phys]
    mov     eax, edx                    ; off_y
    imul    eax, ebp
    add     r13, rax
    mov     eax, esi                    ; off_x
    shl     rax, 2                      ; * 4
    add     r13, rax                    ; dst top-left

    mov     r14d, FB160_HEIGHT
.row4_lp:
    mov     rdi, r13
    mov     rsi, r12
    mov     ecx, FB160_WIDTH
.px4_lp:
    mov     eax, [rsi]
    mov     [rdi +  0], eax
    mov     [rdi +  4], eax
    mov     [rdi +  8], eax
    mov     [rdi + 12], eax
    add     rsi, 4
    add     rdi, 16
    dec     ecx
    jnz     .px4_lp

    mov     r15d, 3
    mov     rbx, r13
.dup4_lp:
    add     rbx, rbp
    mov     rsi, r13
    mov     rdi, rbx
    mov     ecx, 320                    ; 640 dwords = 320 qwords
    rep     movsq
    dec     r15d
    jnz     .dup4_lp

    add     r12, FB160_STRIDE
    mov     eax, ebp
    imul    eax, eax, 4
    add     r13, rax
    dec     r14d
    jnz     .row4_lp

    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void fb_fill_rect(uint32 x in edi, uint32 y in esi, uint32 w in edx,
;                   uint32 h in ecx, uint32 color in r8d)
; ----------------------------------------------------------------------------
fb_fill_rect:
    push    rbx
    test    edx, edx
    jz      .fr_done
    test    ecx, ecx
    jz      .fr_done
    mov     rbx, [rel g_lfb_phys]
    mov     eax, [rel g_fb_pitch]
    imul    rax, rsi
    add     rbx, rax
    mov     eax, edi
    shl     rax, 2
    add     rbx, rax
    mov     eax, r8d
.fr_row:
    mov     rdi, rbx
    push    rcx
    mov     ecx, edx
    rep     stosd
    pop     rcx
    mov     eax, [rel g_fb_pitch]
    add     rbx, rax
    mov     eax, r8d
    dec     ecx
    jnz     .fr_row
.fr_done:
    pop     rbx
    ret

; uint32 ps2_sample_input5(void) -> eax = 5-bit mask (L=1, R=2, U=4, D=8, Action=16)
ps2_sample_input5:
    call    ps2_poll_all
    lea     rdx, [rel g_abi_page + 0x40]
    xor     eax, eax
    movzx   ecx, byte [rdx + INP_KEYS + 0x1E]
    or      cl,  byte [rdx + INP_KEYS + 0x4B]
    jz      .c1
    or      eax, 1
.c1:
    movzx   ecx, byte [rdx + INP_KEYS + 0x20]
    or      cl,  byte [rdx + INP_KEYS + 0x4D]
    jz      .c2
    or      eax, 2
.c2:
    movzx   ecx, byte [rdx + INP_KEYS + 0x11]
    or      cl,  byte [rdx + INP_KEYS + 0x48]
    jz      .c3
    or      eax, 4
.c3:
    movzx   ecx, byte [rdx + INP_KEYS + 0x1F]
    or      cl,  byte [rdx + INP_KEYS + 0x50]
    jz      .c4
    or      eax, 8
.c4:
    movzx   ecx, byte [rdx + INP_KEYS + 0x39]
    test    ecx, ecx
    jnz     .set_act
    test    dword [rdx + INP_MOUSE_BUTTONS], 1
    jz      .done
.set_act:
    or      eax, 16
.done:
    ret

fb_clear_app:
    push    rbx
    push    r12
    mov     r12d, edi                   ; color
    mov     rdi, [rel g_lfb_phys]
    mov     eax, [rel g_fb_pitch]
    imul    eax, eax, HUD_ROWS
    add     rdi, rax
    mov     ebx, [rel g_fb_height]
    sub     ebx, HUD_ROWS
    jbe     .done
    mov     r11d, [rel g_fb_width]
    mov     r10d, [rel g_fb_pitch]
.row:
    mov     eax, r12d
    mov     ecx, r11d
    push    rdi
    rep     stosd
    pop     rdi
    add     rdi, r10
    dec     ebx
    jnz     .row
.done:
    pop     r12
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void fb_draw_char_8x16(uint32 x in edi, uint32 y in esi, uint8 ch in edx,
;                        uint32 fg in ecx, uint32 bg in r8d)
; Renders crisp 8x16 glyph (each 8x8 font row doubled vertically) directly to LFB.
; ----------------------------------------------------------------------------
fb_draw_char_8x16:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15

    ; Clamp ch to 0x20..0x7E
    movzx   eax, dl
    cmp     eax, 0x20
    jb      .space
    cmp     eax, 0x7E
    ja      .space
    sub     eax, 0x20
    jmp     .got_idx
.space:
    xor     eax, eax
.got_idx:
    shl     eax, 3
    lea     r9, [rel font8x8_table]
    add     r9, rax                     ; r9 = ptr to 8 glyph bytes

    ; Compute base pixel pointer: g_lfb_phys + y*pitch + x*4
    mov     r10, [rel g_lfb_phys]
    mov     eax, [rel g_fb_pitch]
    imul    rax, rsi
    add     r10, rax
    mov     eax, edi
    shl     rax, 2                      ; * 4
    add     r10, rax                    ; r10 = dst row 0

    mov     r14d, ecx                   ; fg
    mov     r15d, r8d                   ; bg
    mov     r8d, [rel g_fb_pitch]
    xor     ebx, ebx                    ; glyph row 0..7
.row_lp:
    cmp     ebx, 8
    jae     .done
    movzx   r11d, byte [r9 + rbx]       ; bitmask (bit 7 = leftmost)
    xor     r12d, r12d                  ; col 0..7
.col_lp:
    cmp     r12d, 8
    jae     .next_row
    mov     ecx, 7
    sub     ecx, r12d
    bt      r11d, ecx
    jc      .is_fg
    mov     eax, r15d
    jmp     .put_px
.is_fg:
    mov     eax, r14d
.put_px:
    mov     [r10 + r12*4], eax
    lea     rcx, [r10 + r8]
    mov     [rcx + r12*4], eax
    inc     r12d
    jmp     .col_lp
.next_row:
    add     r10, r8
    add     r10, r8                     ; advance 2 scanlines
    inc     ebx
    jmp     .row_lp
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; void fb_draw_hud_bar(uint32 bg in edi, uint32 fg in esi, const char *s in rdx)
; Draws the Supervisor-only top 32px HUD banner (rows 0..31) with 2px border.
; ----------------------------------------------------------------------------
fb_draw_hud_bar:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15

    mov     r12d, edi                   ; bg
    mov     r13d, esi                   ; fg
    mov     r14, rdx                    ; string ptr

    ; Fill rows 0..29 with bg, then a 2px separator. Pitch may exceed width*4.
    mov     rbx, [rel g_lfb_phys]
    mov     r15d, [rel g_fb_pitch]
    mov     r8d, [rel g_fb_width]
    mov     r9d, 30
.hud_bg:
    mov     eax, r12d
    mov     rdi, rbx
    mov     ecx, r8d
    rep     stosd
    add     rbx, r15
    dec     r9d
    jnz     .hud_bg
    mov     r9d, 2
.hud_fg:
    mov     eax, r13d
    mov     rdi, rbx
    mov     ecx, r8d
    rep     stosd
    add     rbx, r15
    dec     r9d
    jnz     .hud_fg

    ; Draw text at x=12, y=7 (8x16 chars, max 124 chars)
    mov     r15d, 12                    ; x
.char_lp:
    movzx   edx, byte [r14]
    test    dl, dl
    jz      .done
    mov     eax, [rel g_fb_width]
    sub     eax, 12
    cmp     r15d, eax
    jae     .done
    mov     edi, r15d
    mov     esi, 7
    mov     ecx, r13d
    mov     r8d, r12d
    call    fb_draw_char_8x16
    add     r15d, 8
    inc     r14
    jmp     .char_lp
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ============================================================================
; 3. Framebuffer Console (renders inside app canvas rows 36..760 during shell)
;    124 cols x 44 rows of 8x16 text
; ============================================================================
%define FBC_COLS        124
%define FBC_ROWS        44
%define FBC_ORIGIN_X    12
%define FBC_ORIGIN_Y    40

%define SPLIT_COLS      43
%define SPLIT_ROWS      43
%define SPLIT_ORIGIN_X  8
%define SPLIT_ORIGIN_Y  60
%define SPLIT_CLEAR_X   6
%define SPLIT_CLEAR_W   352

fb_console_clear:
    mov     dword [rel fbc_col], 0
    mov     dword [rel fbc_row], 0
    cmp     dword [rel g_split_mode], 0
    jne     .clear_split
    mov     edi, [rel fbc_bg]
    call    fb_clear_app
    ret
.clear_split:
    mov     edi, SPLIT_CLEAR_X
    mov     esi, 58
    mov     edx, SPLIT_CLEAR_W
    mov     ecx, 696
    mov     r8d, [rel fbc_bg]
    call    fb_fill_rect
    ret

fb_console_set_fg:
    mov     [rel fbc_fg], edi
    ret

fb_console_scroll:
    push    rbx
    push    rdi
    push    rsi
    push    rcx
    cmp     dword [rel g_split_mode], 0
    jne     .scroll_split
    ; Full-screen scroll (Stage 1 mode), one scanline at a time so pitch is honored.
    mov     eax, [rel g_fb_pitch]
    mov     r8d, eax
    imul    eax, eax, FBC_ORIGIN_Y
    mov     rdi, [rel g_lfb_phys]
    add     rdi, rax
    mov     rsi, rdi
    mov     eax, r8d
    shl     eax, 4                      ; 16 * pitch
    add     rsi, rax
    mov     eax, [rel g_fbc_rows]
    dec     eax
    imul    eax, eax, 16
    mov     r9d, eax                    ; lines to copy
    mov     r10d, [rel g_fb_width]
.sc_copy:
    test    r9d, r9d
    jz      .sc_clear
    push    rdi
    push    rsi
    mov     ecx, r10d
    rep     movsd
    pop     rsi
    pop     rdi
    add     rdi, r8
    add     rsi, r8
    dec     r9d
    jmp     .sc_copy
.sc_clear:
    mov     r9d, 16
    mov     eax, [rel fbc_bg]
.sc_clr:
    push    rdi
    mov     ecx, r10d
    rep     stosd
    pop     rdi
    add     rdi, r8
    dec     r9d
    jnz     .sc_clr
    mov     eax, [rel g_fbc_rows]
    dec     eax
    mov     [rel fbc_row], eax
    pop     rcx
    pop     rsi
    pop     rdi
    pop     rbx
    ret

.scroll_split:
    ; Scroll ONLY left panel [x=6..357, y=60..747] up by 16 scanlines — NEVER touches right game pane!
    mov     r8d, [rel g_fb_pitch]
    mov     rbx, [rel g_lfb_phys]
    mov     eax, r8d
    imul    eax, eax, SPLIT_ORIGIN_Y
    add     rbx, rax
    add     rbx, SPLIT_CLEAR_X * 4
    mov     edx, (SPLIT_ROWS - 1) * 16
.sp_row:
    mov     rdi, rbx
    mov     rsi, rbx
    mov     eax, r8d
    shl     eax, 4
    add     rsi, rax
    mov     ecx, SPLIT_CLEAR_W / 2
    rep     movsq
    add     rbx, r8
    dec     edx
    jnz     .sp_row

    ; Clear bottom text row (16 scanlines, width 352px)
    mov     eax, [rel fbc_bg]
    mov     rcx, rax
    shl     rcx, 32
    or      rax, rcx
    mov     edx, 16
.sp_clr:
    mov     rdi, rbx
    mov     ecx, SPLIT_CLEAR_W / 2
    rep     stosq
    add     rbx, r8
    dec     edx
    jnz     .sp_clr

    mov     dword [rel fbc_row], SPLIT_ROWS - 1
    pop     rcx
    pop     rsi
    pop     rdi
    pop     rbx
    ret

; void fb_console_putc(uint8 dil)
fb_console_putc:
    push    rbx
    movzx   eax, dil
    cmp     al, 10                      ; '\n'
    je      .newline
    cmp     al, 13                      ; '\r'
    je      .cr
    cmp     al, 8                       ; '\b'
    je      .bs
    cmp     al, 0x20
    jb      .ret
    cmp     al, 0x7E
    ja      .ret

    mov     edx, eax                    ; ch
    mov     edi, [rel fbc_col]
    shl     edi, 3
    mov     esi, [rel fbc_row]
    shl     esi, 4
    cmp     dword [rel g_split_mode], 0
    jne     .pos_split
    add     edi, FBC_ORIGIN_X
    add     esi, FBC_ORIGIN_Y
    jmp     .do_draw
.pos_split:
    add     edi, SPLIT_ORIGIN_X
    add     esi, SPLIT_ORIGIN_Y
.do_draw:
    mov     ecx, [rel fbc_fg]
    mov     r8d, [rel fbc_bg]
    call    fb_draw_char_8x16

    mov     eax, [rel fbc_col]
    inc     eax
    mov     ecx, [rel g_fbc_cols]
    cmp     dword [rel g_split_mode], 0
    je      .chk_col
    mov     ecx, SPLIT_COLS
.chk_col:
    cmp     eax, ecx
    jb      .store_col
    mov     dword [rel fbc_col], 0
    jmp     .advance_row
.store_col:
    mov     [rel fbc_col], eax
    jmp     .ret

.cr:
    mov     dword [rel fbc_col], 0
    jmp     .ret

.bs:
    mov     eax, [rel fbc_col]
    test    eax, eax
    jz      .ret
    dec     eax
    mov     [rel fbc_col], eax
    mov     edi, eax
    shl     edi, 3
    mov     esi, [rel fbc_row]
    shl     esi, 4
    cmp     dword [rel g_split_mode], 0
    jne     .bs_split
    add     edi, FBC_ORIGIN_X
    add     esi, FBC_ORIGIN_Y
    jmp     .bs_draw
.bs_split:
    add     edi, SPLIT_ORIGIN_X
    add     esi, SPLIT_ORIGIN_Y
.bs_draw:
    mov     edx, ' '
    mov     ecx, [rel fbc_fg]
    mov     r8d, [rel fbc_bg]
    call    fb_draw_char_8x16
    jmp     .ret

.newline:
    mov     dword [rel fbc_col], 0
.advance_row:
    mov     eax, [rel fbc_row]
    inc     eax
    mov     ecx, [rel g_fbc_rows]
    cmp     dword [rel g_split_mode], 0
    je      .chk_row
    mov     ecx, SPLIT_ROWS
.chk_row:
    cmp     eax, ecx
    jb      .store_row
    call    fb_console_scroll
    jmp     .ret
.store_row:
    mov     [rel fbc_row], eax
.ret:
    pop     rbx
    ret

fb_console_write_cstr:
    push    rbx
    mov     rbx, rdi
.lp:
    movzx   edi, byte [rbx]
    test    dil, dil
    jz      .done
    call    fb_console_putc
    inc     rbx
    jmp     .lp
.done:
    pop     rbx
    ret

; --- Unified Console Output (COM1 + Framebuffer Console) ---
console_putc:
    push    rbx
    mov     bl, dil
    mov     al, bl
    call    serial_putc
    movzx   edi, bl
    call    fb_console_putc
    pop     rbx
    ret

console_write_cstr:
    push    rbx
    mov     rbx, rdi
.lp:
    movzx   eax, byte [rbx]
    test    al, al
    jz      .done
    call    serial_putc
    movzx   edi, byte [rbx]
    call    fb_console_putc
    inc     rbx
    jmp     .lp
.done:
    pop     rbx
    ret

console_write_hex64:
    push    rbx
    push    r12
    mov     r12, rdi
    mov     ebx, 60
.lp:
    mov     rax, r12
    mov     ecx, ebx
    shr     rax, cl
    and     eax, 0x0F
    lea     rdx, [rel hex_digits]
    movzx   edi, byte [rdx + rax]
    call    console_putc
    sub     ebx, 4
    jns     .lp
    pop     r12
    pop     rbx
    ret

console_write_dec:
    push    rbx
    sub     rsp, 32
    mov     rax, rdi
    lea     rbx, [rsp + 31]
    mov     byte [rbx], 0
    test    rax, rax
    jnz     .div_lp
    dec     rbx
    mov     byte [rbx], '0'
    jmp     .emit
.div_lp:
    test    rax, rax
    jz      .emit
    xor     edx, edx
    mov     rcx, 10
    div     rcx
    add     dl, '0'
    dec     rbx
    mov     [rbx], dl
    jmp     .div_lp
.emit:
    mov     rdi, rbx
    call    console_write_cstr
    add     rsp, 32
    pop     rbx
    ret

; int64 console_readline(char *buf in rdi, uint64 max_len in rsi)
console_readline:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    lea     r13, [rsi - 1]
    xor     ebx, ebx

.poll:
    call    obsd_poll
    call    serial_try_getc
    cmp     eax, -1
    jne     .got_char
    call    ps2_poll_all
    call    ps2_pop_key
    cmp     eax, -1
    jne     .got_char
    pause
    jmp     .poll

.got_char:
    cmp     eax, 10
    jne     .not_lf_after_cr
    cmp     byte [rel last_was_cr], 0
    je      .enter
    mov     byte [rel last_was_cr], 0
    jmp     .poll

.not_lf_after_cr:
    mov     byte [rel last_was_cr], 0
    cmp     eax, 13
    je      .got_cr
    cmp     eax, 4                      ; Ctrl-D
    je      .got_eof
    cmp     eax, 8
    je      .got_bs
    cmp     eax, 127
    je      .got_bs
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
    mov     al, 8
    call    serial_putc
    mov     al, ' '
    call    serial_putc
    mov     al, 8
    call    serial_putc
    mov     dil, 8
    call    fb_console_putc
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
; 4. 8259 PIC Remap & Mask + PIT Ch2 / RDTSC + 1 kHz Local APIC Timer
; ============================================================================
pic_remap_and_mask:
    ; ICW1: start init sequence
    mov     al, 0x11
    out     PIC1_CMD, al
    out     0x80, al
    out     PIC2_CMD, al
    out     0x80, al
    ; ICW2: remap vectors to 0x28..0x37 (away from CPU exceptions 0..31!)
    mov     al, VEC_PIC_BASE
    out     PIC1_DATA, al
    out     0x80, al
    mov     al, VEC_PIC_BASE + 8
    out     PIC2_DATA, al
    out     0x80, al
    ; ICW3: cascade wiring
    mov     al, 0x04
    out     PIC1_DATA, al
    out     0x80, al
    mov     al, 0x02
    out     PIC2_DATA, al
    out     0x80, al
    ; ICW4: 8086 mode
    mov     al, 0x01
    out     PIC1_DATA, al
    out     0x80, al
    out     PIC2_DATA, al
    out     0x80, al
    ; Mask ALL 8259 PIC IRQs (Local APIC Timer drives preemption + 1 kHz PS/2 poll)
    mov     al, 0xFF
    out     PIC1_DATA, al
    out     PIC2_DATA, al
    ret

; PIT Channel 2 wait for edi ticks (1..65535)
pit_wait_ticks:
    mov     ecx, edi
    in      al, PIT_PORT_B
    and     al, 0xFC
    out     PIT_PORT_B, al
    or      al, 0x01
    out     PIT_PORT_B, al
    mov     al, 0xB0
    out     PIT_CMD, al
    mov     al, cl
    out     PIT_CH2_DATA, al
    mov     al, ch
    out     PIT_CH2_DATA, al
.wait:
    in      al, PIT_PORT_B
    test    al, 0x20
    jz      .wait
    ret

pit_delay_us:
    push    rbx
    mov     rax, rdi
    mov     rcx, PIT_FREQ_HZ
    mul     rcx
    mov     rcx, 1000000
    div     rcx
    test    rax, rax
    jnz     .have
    mov     rax, 1
.have:
    mov     rbx, rax
.lp:
    test    rbx, rbx
    jz      .done
    mov     rdi, rbx
    cmp     rdi, 50000
    jbe     .chunk
    mov     rdi, 50000
.chunk:
    sub     rbx, rdi
    call    pit_wait_ticks
    jmp     .lp
.done:
    pop     rbx
    ret

timer_init:
    push    rbx
    push    r12
    mov     edi, 1193
    call    pit_wait_ticks

    lfence
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    mov     r12, rax

    mov     edi, 23864                  ; 20.000 ms
    call    pit_wait_ticks

    lfence
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    sub     rax, r12

    mov     rcx, PIT_FREQ_HZ
    mul     rcx
    mov     rcx, 23864
    div     rcx
    cmp     rax, 100000000
    jae     .ok
    mov     rax, 2000000000
.ok:
    mov     [rel g_tsc_hz], rax
    add     rax, 500000
    xor     edx, edx
    mov     rcx, 1000000
    div     rcx
    mov     [rel g_tsc_mhz], rax
    pop     r12
    pop     rbx
    ret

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
    mul     rcx
    div     qword [rel g_tsc_hz]
    ret

; ----------------------------------------------------------------------------
; void apic_timer_init(void)
; Enables Local APIC, calibrates APIC timer against 20 ms PIT Ch2, and arms
; 1000 Hz (1 ms) periodic timer firing IDT vector 0x20.
; ----------------------------------------------------------------------------
apic_timer_init:
    push    rbx

    ; Read IA32_APIC_BASE MSR (0x1B) and ensure global enable (bit 11)
    mov     ecx, 0x1B
    rdmsr
    or      eax, (1 << 11)
    wrmsr
    shl     rdx, 32
    or      rax, rdx
    and     rax, ~0xFFF
    test    rax, rax
    jnz     .have_base
    mov     rax, APIC_DEFAULT_BASE
.have_base:
    mov     [rel g_apic_base], rax
    mov     rbx, rax

    ; Enable Local APIC via SVR (bit 8 = SW enable, spurious vec = 0xFF)
    mov     eax, [rbx + APIC_REG_SVR]
    or      eax, 0x1FF
    mov     [rbx + APIC_REG_SVR], eax

    ; Calibrate APIC Timer with Divide-by-16 (0x03) over 20 ms PIT window
    mov     dword [rbx + APIC_REG_DIV_CFG], 0x03
    mov     dword [rbx + APIC_REG_LVT_TIMER], 0x00010020 ; Masked, one-shot, vec 0x20
    mov     dword [rbx + APIC_REG_INIT_CNT], 0xFFFFFFFF

    mov     edi, 23864                  ; 20 ms
    call    pit_wait_ticks

    mov     eax, [rbx + APIC_REG_CURR_CNT]
    mov     dword [rbx + APIC_REG_LVT_TIMER], 0x00010020 ; Stop timer
    mov     ecx, 0xFFFFFFFF
    sub     ecx, eax                    ; elapsed ticks in 20 ms

    ; ticks_per_ms = elapsed / 20
    mov     eax, ecx
    xor     edx, edx
    mov     ecx, 20
    div     ecx
    cmp     eax, 1000
    jae     .ticks_ok
    mov     eax, 62500                  ; fallback ~1 GHz / 16 / 1000
.ticks_ok:
    mov     [rel g_apic_ticks_per_ms], eax

    ; Arm 1000 Hz Periodic APIC Timer (bit 17 = periodic, unmasked, vector 0x20)
    mov     dword [rbx + APIC_REG_DIV_CFG], 0x03
    mov     dword [rbx + APIC_REG_LVT_TIMER], 0x00020000 | VEC_APIC_TIMER
    mov     [rbx + APIC_REG_INIT_CNT], eax

    pop     rbx
    ret

; ============================================================================
; 5. PS/2 8042 Keyboard & Auxiliary Mouse Driver
; ============================================================================
ps2_wait_write:
    mov     ecx, 100000
.lp:
    in      al, PS2_STATUS
    test    al, 0x02
    jz      .ok
    pause
    dec     ecx
    jnz     .lp
.ok:
    ret

ps2_wait_read:
    mov     ecx, 100000
.lp:
    in      al, PS2_STATUS
    test    al, 0x01
    jnz     .ok
    pause
    dec     ecx
    jnz     .lp
    mov     eax, -1
    ret
.ok:
    xor     eax, eax
    in      al, PS2_DATA
    ret

ps2_mouse_write:
    ; byte to send in dil
    push    rdi
    call    ps2_wait_write
    mov     al, 0xD4                    ; Next byte goes to aux (mouse)
    out     PS2_CMD, al
    call    ps2_wait_write
    pop     rdi
    mov     al, dil
    out     PS2_DATA, al
    call    ps2_wait_read               ; read ACK (0xFA)
    ret

ps2_init:
    ; No i8042 (T100 dock keyboard is USB; many boards have no PS/2 at all).
    in      al, PS2_STATUS
    cmp     al, 0xFF
    je      .ps2_common
    ; Flush any stale bytes
    mov     ecx, 32
.flush:
    in      al, PS2_STATUS
    test    al, 0x01
    jz      .flushed
    in      al, PS2_DATA
    dec     ecx
    jnz     .flush
.flushed:
    ; Enable auxiliary (PS/2 mouse) device
    call    ps2_wait_write
    mov     al, 0xA8
    out     PS2_CMD, al

    ; Read controller command byte (0x20)
    call    ps2_wait_write
    mov     al, 0x20
    out     PS2_CMD, al
    call    ps2_wait_read
    cmp     eax, -1
    je      .skip_cfg
    ; Enable both kbd+mouse clocks (clear bits 4,5), disable 8042 IRQ1/12 (clear bits 0,1)
    and     al, ~0x33
    push    rax
    call    ps2_wait_write
    mov     al, 0x60
    out     PS2_CMD, al
    call    ps2_wait_write
    pop     rax
    out     PS2_DATA, al
.skip_cfg:
    ; Mouse: Set Defaults (0xF6)
    mov     dil, 0xF6
    call    ps2_mouse_write

    ; Mouse: Enable Data Reporting (0xF4)
    mov     dil, 0xF4
    call    ps2_mouse_write

.ps2_common:
    ; Initialize mouse position to center of app canvas (512, 368)
    lea     rax, [rel g_abi_page + 0x40]
    mov     dword [rax + INP_MOUSE_X], APP_FB_WIDTH / 2
    mov     dword [rax + INP_MOUSE_Y], APP_FB_HEIGHT / 2
    mov     dword [rax + INP_MOUSE_DX], 0
    mov     dword [rax + INP_MOUSE_DY], 0
    mov     dword [rax + INP_MOUSE_BUTTONS], 0
    mov     byte [rel mouse_cycle], 0
    mov     dword [rel key_ring_head], 0
    mov     dword [rel key_ring_tail], 0
    mov     byte [rel g_esc_pressed], 0
.usb_only:
    ; USB keyboard/mouse (xHCI) presented through the same byte path.
    ; The dock keyboard on the T100 is USB; PS/2 is optional.
    mov     edi, [rel g_tsc_mhz]        ; calibrated by timer_init
    call    usb2ps2_init
    push    rbx
    mov     rbx, rsp
    and     rsp, -16
    call    ehci_hid_init
    mov     rsp, rbx
    pop     rbx
    ret

; void ps2_poll_all(void)
; Drains all pending PS/2 keyboard and mouse bytes, updating g_abi_page InputState.
; Safe to call from both 1 kHz APIC timer ISR and Ring 0 shell.
ps2_poll_all:
    push    rbx
    push    r12
    lea     r12, [rel g_abi_page + 0x40] ; InputState *
    mov     ebx, 32                      ; bound work per poll to max 32 bytes
    call    usb2ps2_poll
.drain_lp:
    in      al, PS2_STATUS
    cmp     al, 0xFF                     ; floating bus: no i8042 present
    je      .try_usb
    test    al, 0x01                     ; Output buffer full?
    jz      .try_usb
    mov     cl, al                       ; save status
    xor     eax, eax
    in      al, PS2_DATA
    test    cl, 0x20                     ; Bit 5 = Aux (Mouse) data?
    jnz     .handle_mouse

    ; --- PS/2 Keyboard Byte (al = scancode set 1) ---
.kbd_byte:
    cmp     al, 0xE0
    je      .next_byte
    cmp     al, 0xE1
    je      .next_byte

    ; Update keys[scancode & 0x7F] live bitmap
    movzx   edx, al
    and     edx, 0x7F
    test    al, 0x80
    jnz     .kbd_release

    ; Key press (make)
    mov     byte [r12 + INP_KEYS + rdx], 1
    mov     [r12 + INP_LAST_SCANCODE], edx
    inc     dword [r12 + INP_KEY_SEQ]

    ; Track Shift
    cmp     al, 0x2A
    je      .shift_on
    cmp     al, 0x36
    je      .shift_on

    ; Track ESC for sandbox abort
    cmp     al, 0x01
    jne     .kbd_ascii
    mov     byte [rel g_esc_pressed], 1

.kbd_ascii:
    cmp     byte [rel ps2_shift], 0
    jne     .kbd_shifted
    lea     r8, [rel ps2_tbl_norm]
    jmp     .kbd_lookup
.kbd_shifted:
    lea     r8, [rel ps2_tbl_shift]
.kbd_lookup:
    movzx   eax, byte [r8 + rdx]
    test    eax, eax
    jz      .next_byte
    mov     [r12 + INP_LAST_KEY], eax
    ; Push into shell key ring buffer (64 bytes)
    mov     ecx, [rel key_ring_head]
    mov     edx, ecx
    inc     edx
    and     edx, 63
    cmp     edx, [rel key_ring_tail]
    je      .next_byte                  ; full
    lea     r8, [rel key_ring_buf]
    mov     [r8 + rcx], al
    mov     [rel key_ring_head], edx
    jmp     .next_byte

.shift_on:
    mov     byte [rel ps2_shift], 1
    jmp     .next_byte

.kbd_release:
    mov     byte [r12 + INP_KEYS + rdx], 0
    cmp     al, 0xAA
    je      .shift_off
    cmp     al, 0xB6
    je      .shift_off
    jmp     .next_byte
.shift_off:
    mov     byte [rel ps2_shift], 0
    jmp     .next_byte

    ; --- PS/2 Mouse Byte (standard 3-byte packet) ---
.handle_mouse:
    movzx   ecx, byte [rel mouse_cycle]
    test    ecx, ecx
    jz      .m_byte0
    cmp     ecx, 1
    je      .m_byte1

    ; Byte 2 (dY) -> complete 3-byte packet!
    mov     [rel mouse_pkt + 2], al
    mov     byte [rel mouse_cycle], 0

    movzx   edx, byte [rel mouse_pkt + 0] ; flags
    ; Store button bits (0=L, 1=R, 2=M)
    mov     eax, edx
    and     eax, 0x07
    mov     [r12 + INP_MOUSE_BUTTONS], eax

    ; Ignore packet deltas if X/Y overflow bits (6 or 7) are set
    test    edx, 0xC0
    jnz     .next_byte

    ; Sign-extend dX using bit 4 of flags
    movzx   eax, byte [rel mouse_pkt + 1]
    test    edx, 0x10
    jz      .dx_pos
    or      eax, 0xFFFFFF00
.dx_pos:
    mov     [r12 + INP_MOUSE_DX], eax
    add     eax, [r12 + INP_MOUSE_X]
    cmp     eax, 0
    jge     .mx_lo_ok
    xor     eax, eax
.mx_lo_ok:
    mov     ecx, [rel g_fb_width]
    dec     ecx
    cmp     eax, ecx
    jle     .mx_hi_ok
    mov     eax, ecx
.mx_hi_ok:
    mov     [r12 + INP_MOUSE_X], eax

    ; Sign-extend dY using bit 5 of flags (PS/2 Y is up-positive -> subtract for screen Y)
    movzx   eax, byte [rel mouse_pkt + 2]
    test    edx, 0x20
    jz      .dy_pos
    or      eax, 0xFFFFFF00
.dy_pos:
    mov     [r12 + INP_MOUSE_DY], eax
    mov     ecx, [r12 + INP_MOUSE_Y]
    sub     ecx, eax
    cmp     ecx, 0
    jge     .my_lo_ok
    xor     ecx, ecx
.my_lo_ok:
    cmp     ecx, APP_FB_HEIGHT - 1
    jle     .my_hi_ok
    mov     ecx, APP_FB_HEIGHT - 1
.my_hi_ok:
    mov     [r12 + INP_MOUSE_Y], ecx
    jmp     .next_byte

.m_byte0:
    ; Bit 3 must be 1 for valid packet byte 0 (resync protection!)
    test    al, 0x08
    jz      .next_byte
    mov     [rel mouse_pkt + 0], al
    mov     byte [rel mouse_cycle], 1
    jmp     .next_byte

.m_byte1:
    mov     [rel mouse_pkt + 1], al
    mov     byte [rel mouse_cycle], 2

.next_byte:
    dec     ebx
    jnz     .drain_lp
.done:
    pop     r12
    pop     rbx
    ret

.try_usb:
    call    usb2ps2_kbd_byte
    test    eax, eax
    jns     .kbd_byte
    push    rbx
    mov     rbx, rsp
    and     rsp, -16
    call    ehci_kbd_byte
    mov     rsp, rbx
    pop     rbx
    test    eax, eax
    jns     .kbd_byte
    call    usb2ps2_mouse_byte
    test    eax, eax
    jns     .handle_mouse
    jmp     .done

; int32 ps2_pop_key(void) -> eax = ASCII or -1
ps2_flush_keys:
    call    ps2_poll_all
    mov     dword [rel key_ring_head], 0
    mov     dword [rel key_ring_tail], 0
    mov     byte [rel g_esc_pressed], 0
    ret

ps2_pop_key:
    mov     ecx, [rel key_ring_tail]
    cmp     ecx, [rel key_ring_head]
    je      .empty
    lea     rdx, [rel key_ring_buf]
    movzx   eax, byte [rdx + rcx]
    inc     ecx
    and     ecx, 63
    mov     [rel key_ring_tail], ecx
    ret
.empty:
    mov     eax, -1
    ret

; ============================================================================
; 6. Clean QEMU / Bochs / ACPI Poweroff
; ============================================================================
qemu_shutdown:
    mov     dx, 0x604
    mov     ax, 0x2000
    out     dx, ax
    mov     dx, 0xB004
    mov     ax, 0x2000
    out     dx, ax
    mov     dx, 0x4004
    mov     ax, 0x3400
    out     dx, ax
    mov     dx, 0x501
    xor     al, al
    out     dx, al
.halt:
    cli
    hlt
    jmp     .halt

; ============================================================================
; Read-only Tables & Embedded 8x8 Font
; ============================================================================
section .rodata
hex_digits:     db "0123456789ABCDEF"
msg_fb:         db "[fb] ", 0
msg_fb_x:       db "x", 0
msg_fb_p:       db " pitch ", 0
msg_fb_bga:     db " (bochs)", 10, 0
msg_fb_gop:     db " (gop)", 10, 0

ps2_tbl_norm:
    db 0,   27,  '1', '2', '3', '4', '5', '6', '7', '8', '9', '0', '-', '=', 8,   9
    db 'q', 'w', 'e', 'r', 't', 'y', 'u', 'i', 'o', 'p', '[', ']', 10,  0,   'a', 's'
    db 'd', 'f', 'g', 'h', 'j', 'k', 'l', ';', "'", '`', 0,   '\', 'z', 'x', 'c', 'v'
    db 'b', 'n', 'm', ',', '.', '/', 0,   '*', 0,   ' ', 0,   0,   0,   0,   0,   0
    times 64 db 0

ps2_tbl_shift:
    db 0,   27,  '!', '@', '#', '$', '%', '^', '&', '*', '(', ')', '_', '+', 8,   9
    db 'Q', 'W', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P', '{', '}', 10,  0,   'A', 'S'
    db 'D', 'F', 'G', 'H', 'J', 'K', 'L', ':', '"', '~', 0,   '|', 'Z', 'X', 'C', 'V'
    db 'B', 'N', 'M', '<', '>', '?', 0,   '*', 0,   ' ', 0,   0,   0,   0,   0,   0
    times 64 db 0

%include "font8x8.inc"

; ============================================================================
; Driver State (.bss)
; ============================================================================
section .bss
alignb 8
g_lfb_phys:             resq 1
g_fb_width:             resd 1
g_fb_height:            resd 1
g_fb_pitch:             resd 1
g_fbc_cols:             resd 1
g_fbc_rows:             resd 1
g_fb_src_gop:           resb 1
g_apic_base:            resq 1
g_tsc_hz:               resq 1
g_tsc_mhz:              resq 1
g_apic_ticks_per_ms:    resd 1
fbc_col:                resd 1
fbc_row:                resd 1
fbc_fg:                 resd 1
fbc_bg:                 resd 1
key_ring_head:          resd 1
key_ring_tail:          resd 1
key_ring_buf:           resb 64
mouse_pkt:              resb 4
mouse_cycle:            resb 1
ps2_shift:              resb 1
last_was_cr:            resb 1
g_split_mode:       resd 1
g_esc_pressed:          resb 1
