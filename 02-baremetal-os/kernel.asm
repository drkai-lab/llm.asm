; ============================================================================
; os/kernel.asm — asm-llm OS v2.0 Bare-Metal Kernel, Boot Banner & REPL
;
; Boots directly on x86-64 hardware / QEMU KVM via Multiboot 1 (no OS, no libc):
;   - Initializes COM1 Serial + 80x25 Color VGA + PIT/RDTSC Timer + SMP APIC
;   - Parses Multiboot 1 cmdline & binds .asmbin Q8_0 model zero-copy from RAM
;   - Displays color system & model boot banner
;   - Runs batch cmdline prompt (with optional clean QEMU ACPI shutdown) or
;     interactive bare-metal REPL console accepting both Serial and PS/2 input
; ============================================================================

bits 64
default rel

%include "constants.inc"
%include "os_constants.inc"
%include "uefi_boot.inc"

extern g_ctx
extern g_kv8_mode
extern g_mb_magic
extern g_mb_info
extern g_boot_mode
extern g_boot_info
extern g_has_avx2_fma
extern g_tsc_mhz
extern g_total_ram_mb
extern g_heap_base
extern g_heap_end
extern g_arena_used_mb
extern g_smp_total_cpus
extern g_smp_online_cpus

extern serial_init
extern serial_putc
extern helper_init
extern helper_repl_dispatch
extern net_init
extern net_repl_dispatch
extern fbcon_init
extern g_fb_active
extern fb_draw_saturn
extern fb_hline
extern fb_set_cursor
extern fb_write_right
extern fb_get_cols
extern vga_clear
extern vga_set_color
extern console_write
extern console_write_cstr
extern console_readline
extern timer_init
extern timer_ns
extern qemu_shutdown

extern mem_init
extern sys_mmap_anon
extern smp_init
extern tp_shutdown
extern model_init
extern transformer_forward
extern tok_build_chat_prompt
extern tok_write_stdout
extern argmax_f32
extern sample_top_p

extern str_len
extern str_eq
extern parse_u64
extern parse_f32
extern sys_write_all
extern write_cstr
extern write_u64
extern write_f64_2dp
extern write_hex64_raw

section .text

global kernel_main

; ============================================================================
; void kernel_main(void)
; ============================================================================
kernel_main:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15

    ; 1. Early hardware init: COM1 Serial + Color VGA + PIT/RDTSC Timer
    call    serial_init
    ; X395 (kai/x395): if the bootloader set a linear graphics mode
    ; (UEFI GOP / VBE) and reported it in the Multiboot Info, route the
    ; console to the framebuffer. No-op when no framebuffer info is
    ; present, so BIOS / VGA-text boots are unchanged.
    mov     edi, [rel g_mb_info]
    call    fbcon_init
    mov     dil, VGA_ATTR_GREY
    call    vga_clear

    ; Check AVX2 + FMA before executing any AVX instructions
    cmp     dword [rel g_has_avx2_fma], 0
    je      .err_no_avx2

    call    timer_init
    call    read_cpu_brand

    ; 2. Validate Multiboot 1 magic & extract module + cmdline
    cmp     dword [rel g_mb_magic], MB_BOOTLOADER_MAGIC
    jne     .err_multiboot

    mov     r12d, [rel g_mb_info]       ; r12 = Multiboot Info struct (phys addr)

    ; Initialize default kernel options
    mov     byte [rel opt_prompt_buf], 0
    mov     dword [rel opt_has_prompt], 0
    mov     qword [rel opt_max_tok], 128
    mov     qword [rel opt_ctx_len], 2048
    mov     qword [rel opt_req_threads], 0 ; 0 = all online SMP cores
    mov     dword [rel opt_think], 0
    mov     dword [rel opt_raw], 0
    mov     dword [rel opt_single_turn], 0
    mov     dword [rel opt_shutdown], 0
    mov     dword [rel opt_print_toks], 0
    mov     qword [rel opt_model], 0    ; Phase A: cmdline model=N (0-based module index)
    mov     qword [rel opt_frags], 1    ; Fragmented model: cmdline frags=N (default 1)
    mov     dword [rel opt_kv8], 0      ; Phase B2: cmdline kv=int8 (default FP32 KV)
    mov     qword [rel g_chat_pos], 0
    mov     dword [rel opt_temp], 0     ; 0.0f = greedy argmax
    mov     eax, 0x3F733333             ; 0.95f
    mov     [rel opt_topp], eax
    mov     qword [rel opt_rng], 42

    ; Copy & parse Multiboot cmdline if present (flags bit 2 = 0x04)
    mov     eax, [r12 + MBI_FLAGS]
    test    eax, 0x04
    jz      .no_cmdline
    mov     esi, [r12 + MBI_CMDLINE]
    test    esi, esi
    jz      .no_cmdline
    lea     rdi, [rel g_cmdline_buf]
    mov     ecx, CMDLINE_BUF_SIZE - 1
.copy_cmd:
    mov     al, [rsi]
    mov     [rdi], al
    test    al, al
    jz      .cmd_copied
    inc     rsi
    inc     rdi
    dec     ecx
    jnz     .copy_cmd
    mov     byte [rdi], 0
.cmd_copied:
    call    parse_cmdline
.no_cmdline:

    ; UEFI loader path (kai/x395-uefi): the model did not arrive as a
    ; Multiboot module — the loader placed it anywhere in RAM (possibly
    ; above 4 GiB) and passed its 64-bit location in the boot info
    ; block. Take it from there, skip module/fragment handling, and
    ; join the shared flow at mem_init. The helper modules still come
    ; from the (synthetic) Multiboot table, but their protection is
    ; already carved out of the memory map by the loader, so
    ; widen_span_all_modules is skipped: its convex hull would span
    ; from the low helpers all the way up to the high model.
    cmp     dword [rel g_boot_mode], BOOT_MODE_UEFI
    jne     .mb_model

    mov     rax, [rel g_boot_info]
    mov     rcx, UBI_MAGIC              ; movabs: full 64-bit compare
    cmp     [rax + UBI_OFF_MAGIC], rcx
    jne     .err_multiboot
    mov     r13, [rax + UBI_OFF_MODEL_PHYS] ; r13 = model base (64-bit)
    mov     r15, [rax + UBI_OFF_MODEL_SIZE] ; r15 = model size
    lea     r14, [r13 + r15]                ; r14 = model end
    mov     [rel g_mod_start], r13
    mov     [rel g_mod_end], r14
    mov     [rel g_mod_size], r15
    cmp     dword [r13 + HDR_MAGIC], ASMBIN_MAGIC
    jne     .err_bad_magic
    mov     qword [rel g_frag_count], 1
    mov     qword [rel g_frag_ascending], 1
    mov     [rel g_frag_span_start], r13
    mov     [rel g_frag_span_end], r14

    ; Diagnostic: where the model landed (evidence for >4 GiB placement)
    lea     rdi, [rel msg_uefi_model]
    call    console_write_cstr
    mov     rdi, r13
    call    write_hex64_raw
    lea     rdi, [rel msg_uefi_size]
    call    console_write_cstr
    mov     rdi, r15
    call    write_hex64_raw
    lea     rdi, [rel msg_uefi_nl]
    call    console_write_cstr
    jmp     .do_mem_init
.mb_model:

    ; Locate .asmbin Multiboot module (flags bit 3 = 0x08, mods_count >= 1)
    mov     eax, [r12 + MBI_FLAGS]
    test    eax, 0x08
    jz      .err_no_module
    mov     eax, [r12 + MBI_MODS_COUNT]
    test    eax, eax
    jz      .err_no_module

    ; Phase A: pick one model out of possibly several Multiboot modules.
    ; cmdline model=N (0-based) chooses the starting candidate; without it
    ; we start at module 0 exactly like upstream. select_model_module
    ; validates the ASML magic of each candidate and scans (wrapping once)
    ; for the first module that is a real .asmbin, so a stray extra module
    ; (e.g. a config blob) cannot brick the boot.
    call    select_model_module
    test    rax, rax
    jz      .model_selected
    cmp     rax, 1
    je      .err_bad_model_idx
    jmp     .err_bad_magic
.model_selected:
    mov     [rel g_mod_start], r13
    mov     [rel g_mod_end], r14
    mov     r15, r14
    sub     r15, r13                    ; r15 = mod_size
    mov     [rel g_mod_size], r15

    ; Verify ASML magic in physical RAM before anything else
    ; (redundant with select_model_module, kept as a cheap sanity gate)
    cmp     dword [r13 + HDR_MAGIC], ASMBIN_MAGIC
    jne     .err_bad_magic

    ; Fragmented model support: a .asmbin past ~2 GiB cannot be loaded by
    ; GRUB as one Multiboot module, so mkiso.sh may split it into frags=N
    ; consecutive modules (the selected model module is fragment 0).
    ; resolve_fragments validates the set, computes the total model size
    ; (r15) and the reserved span [g_frag_span_start, g_frag_span_end)
    ; covering every fragment, so mem_init keeps the heap clear of all
    ; of them (not just fragment 0).
    call    resolve_fragments
    test    rax, rax
    jnz     .err_frag_layout
    mov     [rel g_mod_size], r15       ; total across all fragments

    ; kai/x395-net: widen the mem_init reserved span to cover ALL
    ; Multiboot modules (not just the model fragments), so extra
    ; modules such as Rust helpers are never handed to the arena.
    call    widen_span_all_modules

    ; 3. Initialize bare-metal physical memory bump allocator
.do_mem_init:
    mov     rdi, r12
    mov     rsi, [rel g_frag_span_start]
    mov     rdx, [rel g_frag_span_end]
    call    mem_init
    test    rax, rax
    js      .err_oom

    ; Phase A fit check: refuse to boot a model that cannot possibly fit
    ; (model bytes + estimated arena > installed RAM, or the arena alone
    ; exceeds the largest free RAM region mem_init just found). Failing
    ; here with a clear message beats an arena OOM or a wild write later.
    call    check_model_fits
    cmp     rax, 2
    je      .err_frag_layout            ; fragments cannot be assembled at all
    test    rax, rax
    jnz     .err_too_large

    ; Fragmented model: make the model one contiguous image. The
    ; strategy was chosen by check_model_fits ([g_frag_mode]): copy the
    ; fragments in module-list order into one fresh bump-arena
    ; allocation (address order of the loaded fragments is irrelevant),
    ; or — only when that copy cannot fit and the fragments happen to
    ; lie in ascending address order — compact them in place inside
    ; their reserved span. See assemble_fragments.
    cmp     qword [rel g_frag_count], 1
    je      .model_contiguous
    call    assemble_fragments
    test    rax, rax
    jnz     .err_frag_layout            ; defensive: the fit check vouched for it
    mov     [rel g_mod_start], r13      ; copy mode relocates the base
    lea     r14, [r13 + r15]            ; assembled end = base + total size
    mov     [rel g_mod_end], r14
.model_contiguous:

    ; 4. Boot all SMP AP cores via Local APIC INIT-SIPI-SIPI + 16-bit trampoline
    mov     rdi, [rel opt_req_threads]
    call    smp_init
    mov     [rel g_active_cores], rax

    ; 5. Bind Qwen3-0.6B model zero-copy & allocate KV-cache / scratch arena
    ; Phase B2: latch the cmdline KV precision into the engine selector
    mov     eax, [rel opt_kv8]
    mov     [rel g_kv8_mode], eax
    mov     rdi, r13                    ; mod_start
    mov     rsi, r15                    ; mod_size
    mov     rdx, [rel opt_ctx_len]      ; max_seq_override
    call    model_init
    test    rax, rax
    js      .err_model

    ; Capture boot-ready timestamp (from _start to model+SMP ready)
    call    timer_ns
    mov     [rel tm_boot_ready], rax

    ; 6. Print colored Bare-Metal OS Boot Banner (80-column clean)
    call    print_boot_banner

    ; kai/x395-net: register Rust helper modules + probe the network
    ; stack (PCI scan; e1000 init only when such a NIC is present).
    call    helper_init
    call    net_init

    ; 7. Batch mode (if prompt= was supplied via kernel cmdline)
    cmp     dword [rel opt_has_prompt], 0
    je      .enter_repl

    mov     dil, VGA_ATTR_YELLOW
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_marker]
    call    write_cstr
    mov     edi, 1
    lea     rsi, [rel msg_prompt_lbl]
    call    write_cstr
    mov     dil, VGA_ATTR_WHITE
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel opt_prompt_buf]
    call    write_cstr
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr

    lea     rdi, [rel opt_prompt_buf]
    mov     esi, 1                      ; show boot-to-1st-token timing
    call    run_inference

    cmp     dword [rel opt_shutdown], 0
    je      .enter_repl

    call    tp_shutdown
    call    qemu_shutdown

    ; 8. Interactive Bare-Metal REPL Console (COM1 Serial + PS/2 Keyboard)
.enter_repl:
    mov     dil, VGA_ATTR_GREY
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_repl_help]
    call    write_cstr

.repl_loop:
    mov     dil, VGA_ATTR_YELLOW        ; Saturn amber user-turn marker
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_repl_prompt]
    call    write_cstr
    mov     dil, VGA_ATTR_WHITE
    call    vga_set_color

    lea     rdi, [rel g_line_buf]
    mov     rsi, LINE_BUF_SIZE
    call    console_readline
    test    rax, rax
    js      .do_halt                    ; Ctrl-D EOF

    ; Trim leading spaces
    lea     r12, [rel g_line_buf]
.trim_lead:
    mov     al, [r12]
    cmp     al, ' '
    je      .adv_lead
    cmp     al, 9
    je      .adv_lead
    jmp     .trim_tail
.adv_lead:
    inc     r12
    jmp     .trim_lead

.trim_tail:
    mov     rdi, r12
    call    str_len
    test    rax, rax
    jz      .repl_loop                  ; empty line
    lea     rcx, [r12 + rax - 1]
.tt_lp:
    cmp     rcx, r12
    jb      .chk_cmd
    mov     al, [rcx]
    cmp     al, ' '
    je      .tt_chop
    cmp     al, 9
    je      .tt_chop
    jmp     .chk_cmd
.tt_chop:
    mov     byte [rcx], 0
    dec     rcx
    jmp     .tt_lp

.chk_cmd:
    ; /halt, /quit, exit
    mov     rdi, r12
    lea     rsi, [rel cmd_halt]
    call    str_eq
    test    eax, eax
    jnz     .do_halt

    mov     rdi, r12
    lea     rsi, [rel cmd_quit]
    call    str_eq
    test    eax, eax
    jnz     .do_halt

    mov     rdi, r12
    lea     rsi, [rel cmd_exit]
    call    str_eq
    test    eax, eax
    jnz     .do_halt

    ; /clear, /new, /reset — reset multi-turn KV-cache history
    mov     rdi, r12
    lea     rsi, [rel cmd_clear]
    call    str_eq
    test    eax, eax
    jnz     .do_clear

    mov     rdi, r12
    lea     rsi, [rel cmd_new]
    call    str_eq
    test    eax, eax
    jnz     .do_clear

    mov     rdi, r12
    lea     rsi, [rel cmd_reset]
    call    str_eq
    test    eax, eax
    jnz     .do_clear

    ; /think
    mov     rdi, r12
    lea     rsi, [rel cmd_think]
    call    str_eq
    test    eax, eax
    jz      .chk_nothink
    mov     dword [rel opt_think], 1
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_think_on]
    call    write_cstr
    jmp     .repl_loop

.do_clear:
    mov     qword [rel g_chat_pos], 0
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_chat_cleared]
    call    write_cstr
    lea     rax, [rel g_ctx]
    mov     edi, 1
    mov     rsi, [rax + CTX_MAX_SEQ]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_close_nl]
    call    write_cstr
    jmp     .repl_loop

.chk_nothink:
    mov     rdi, r12
    lea     rsi, [rel cmd_nothink]
    call    str_eq
    test    eax, eax
    jz      .chk_bench
    mov     dword [rel opt_think], 0
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_think_off]
    call    write_cstr
    jmp     .repl_loop

.chk_bench:
    mov     rdi, r12
    lea     rsi, [rel cmd_bench]
    call    str_eq
    test    eax, eax
    jz      .chk_nethelper
    mov     r13, [rel opt_max_tok]
    mov     r14d, [rel opt_single_turn]
    mov     qword [rel opt_max_tok], 64
    mov     dword [rel opt_single_turn], 1
    mov     qword [rel g_chat_pos], 0
    lea     rdi, [rel bench_prompt]
    xor     esi, esi
    call    run_inference
    mov     [rel opt_max_tok], r13
    mov     [rel opt_single_turn], r14d
    mov     qword [rel g_chat_pos], 0
    jmp     .repl_loop

.chk_nethelper:
    ; kai/x395-net: /helpers, /run (helper.asm) and /net, /dhcp, /ping,
    ; /pci, /wifi (net.asm / wifi.asm) get first refusal before /help.
    mov     rdi, r12
    call    helper_repl_dispatch
    test    eax, eax
    jnz     .repl_loop
    mov     rdi, r12
    call    net_repl_dispatch
    test    eax, eax
    jnz     .repl_loop

.chk_help:
    mov     rdi, r12
    lea     rsi, [rel cmd_help]
    call    str_eq
    test    eax, eax
    jz      .run_user_prompt
    mov     dil, VGA_ATTR_GREY
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_repl_help]
    call    write_cstr
    jmp     .repl_loop

.run_user_prompt:
    mov     rdi, r12
    xor     esi, esi
    call    run_inference
    jmp     .repl_loop

.do_halt:
    mov     dil, VGA_ATTR_YELLOW
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_poweroff]
    call    write_cstr
    call    tp_shutdown
    call    qemu_shutdown

; Error handlers
.err_no_avx2:
    lea     rdi, [rel msg_err_avx2]
    jmp     .fatal
.err_multiboot:
    lea     rdi, [rel msg_err_mb]
    jmp     .fatal
.err_no_module:
    lea     rdi, [rel msg_err_mod]
    jmp     .fatal
.err_bad_model_idx:
    lea     rdi, [rel msg_err_model_idx]
    jmp     .fatal
.err_frag_layout:
    call    dump_module_table           ; hex dump of every module first
    jmp     .err_frag_count
.err_frag_count:
    lea     rdi, [rel msg_err_frags]
    jmp     .fatal
.err_bad_magic:
    lea     rdi, [rel msg_err_magic]
    jmp     .fatal
.err_oom:
    lea     rdi, [rel msg_err_oom]
    jmp     .fatal
.err_model:
    lea     rdi, [rel msg_err_model]
.fatal:
    push    rdi
    mov     dil, VGA_ATTR_RED
    call    vga_set_color
    pop     rdi
    call    console_write_cstr
    call    tp_shutdown
    call    qemu_shutdown
.fatal_hang:                            ; never fall through after a fatal error
    cli
    hlt
    jmp     .fatal_hang

; Phase A: model-too-large fatal, with the actual numbers (need vs have, MiB)
; so the user can tell whether to pick a smaller model or add RAM.
.err_too_large:
    mov     dil, VGA_ATTR_RED
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_err_large1]
    call    write_cstr
    mov     edi, 1
    mov     rsi, [rel g_fit_need_mb]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_err_large2]
    call    write_cstr
    mov     edi, 1
    mov     rsi, [rel g_fit_have_mb]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_err_large3]
    call    write_cstr
    call    tp_shutdown
    call    qemu_shutdown
.too_large_hang:                        ; qemu_shutdown may return on real HW
    cli
    hlt
    jmp     .too_large_hang

; ============================================================================
; Phase A: Multiboot module (model) selection
;
; uint64 select_model_module(void)
;   In : r12 = Multiboot info ptr, [opt_model] = preferred 0-based index
;   Out: rax = 0 -> r13 = mod_start, r14 = mod_end, [g_mod_index] = chosen
;        rax = 1 -> opt_model out of range (>= mods_count)
;        rax = 2 -> no module carries a valid .asmbin (ASML) header
;   Scans candidates starting at opt_model, wrapping once, and takes the
;   first module with end > start and the ASML magic at its base. Without
;   a model= cmdline opt_model is 0, i.e. exactly the upstream behaviour
;   (first module), except that a non-.asmbin first module is skipped
;   instead of aborting the boot.
; ============================================================================
select_model_module:
    mov     ecx, [r12 + MBI_MODS_COUNT] ; rcx = mods_count (zero-extended)
    mov     esi, [r12 + MBI_MODS_ADDR]  ; rsi = &mb_module_t[0] (phys, < 4 GiB)
    mov     rdx, [rel opt_model]        ; rdx = start index
    cmp     rdx, rcx
    jae     .bad_index
    mov     r8, rdx                     ; r8 = current index i
    xor     r9d, r9d                    ; r9 = candidates tried
.scan:
    cmp     r9, rcx
    jae     .none
    mov     rax, r8
    shl     rax, 4                      ; mb_module_t is 16 bytes
    add     rax, rsi
    mov     r13d, [rax + MB_MOD_START]  ; r13 = candidate start (zero-extended)
    mov     r14d, [rax + MB_MOD_END]    ; r14 = candidate end
    cmp     r14, r13
    jbe     .next                       ; empty module: not a model
    cmp     dword [r13 + HDR_MAGIC], ASMBIN_MAGIC
    je      .found
.next:
    inc     r8
    cmp     r8, rcx
    jb      .no_wrap
    xor     r8d, r8d                    ; wrap to module 0 (once: r9 bounds us)
.no_wrap:
    inc     r9
    jmp     .scan
.found:
    mov     [rel g_mod_index], r8
    xor     eax, eax
    ret
.bad_index:
    mov     rax, 1
    ret
.none:
    mov     rax, 2
    ret

; ============================================================================
; Fragmented model support (cmdline frags=N, default 1)
;
; GRUB cannot load a single Multiboot module much past 2 GiB ("premature
; end of file" on a 2.4 GiB Qwen3-4B module), so mkiso.sh can split one
; .asmbin into N consecutive modules. The module chosen by
; select_model_module is fragment 0; fragments 1..N-1 are the modules
; immediately after it in the Multiboot module list.
;
; uint64 resolve_fragments(void)
;   In : r12 = Multiboot info ptr, r13/r14 = fragment 0 [start, end),
;        [g_mod_index] = fragment 0 index, [opt_frags] = requested count
;   Out: rax = 0 -> r15 = total model size (sum of fragment sizes),
;             [g_frag_count] = effective count,
;             [g_frag_span_start]/[g_frag_span_end] = reserved span =
;             convex hull of all fragments (== fragment 0's range when
;             N == 1), [g_frag_ascending] = 1 iff the fragments also lie
;             in strictly ascending, non-overlapping address order
;        rax = 1 -> frags=N asks for modules that do not exist, or a
;             fragment is empty
;   Preserves r12, r13, r14.
;
; Only the module LIST order is trusted here: fragment i of the model
; is the i-th module after the model module, which is how mkiso.sh
; writes grub.cfg. The ADDRESS order is NOT trusted. The original code
; required ascending addresses because assemble_fragments compacted
; the fragments in place, assuming "GRUB loads modules in list order
; at increasing addresses". That assumption broke on the real ThinkPad
; X395 (UEFI GRUB): the boot stopped at this check even though the ISO
; was byte-identical to the QEMU-verified one. Address order is now
; only recorded ([g_frag_ascending]) so check_model_fits can fall back
; to in-place compaction when a fresh contiguous copy does not fit;
; the preferred strategy copies the fragments, in list order, into one
; fresh arena allocation, which works at any placement (see
; assemble_fragments). What still cannot be salvaged here is a
; fragment GRUB failed to load at all (missing from the table or
; zero-length): those cases keep failing, now with a module dump.
; ============================================================================
resolve_fragments:
    mov     rax, [rel opt_frags]
    test    rax, rax
    jnz     .cnt_ok
    mov     rax, 1                      ; frags=0 is meaningless: treat as 1
.cnt_ok:
    mov     [rel g_frag_count], rax
    mov     [rel g_frag_span_start], r13
    mov     [rel g_frag_span_end], r14
    mov     qword [rel g_frag_ascending], 1
    mov     r15, r14
    sub     r15, r13                    ; total = fragment 0 size
    cmp     rax, 1
    je      .ok

    mov     ecx, [r12 + MBI_MODS_COUNT] ; rcx = mods_count
    mov     rsi, [rel g_mod_index]      ; rsi = current index (starts at base)
    mov     rdx, rsi
    add     rdx, rax                    ; rdx = end index (exclusive)
    cmp     rdx, rcx
    ja      .bad                        ; not enough modules after the model
    mov     edi, [r12 + MBI_MODS_ADDR]  ; rdi = &mb_module_t[0] (zero-extended)
    mov     r10, r14                    ; r10 = previous fragment end
    inc     rsi                         ; i = base + 1
.frag_lp:
    cmp     rsi, rdx
    jae     .ok
    mov     rax, rsi
    shl     rax, 4                      ; mb_module_t is 16 bytes
    add     rax, rdi
    mov     r8d, [rax + MB_MOD_START]   ; r8 = fragment start (zero-extended)
    mov     r9d, [rax + MB_MOD_END]     ; r9 = fragment end
    cmp     r9, r8
    jbe     .bad                        ; empty fragment
    cmp     r8, r10
    jae     .asc_ok
    mov     qword [rel g_frag_ascending], 0  ; overlaps / not ascending
.asc_ok:
    mov     rax, r9
    sub     rax, r8
    add     r15, rax                    ; total += fragment size
    mov     r10, r9
    ; widen the reserved span to the hull of all fragments so far
    cmp     r8, [rel g_frag_span_start]
    jae     .span_hi
    mov     [rel g_frag_span_start], r8
.span_hi:
    cmp     r9, [rel g_frag_span_end]
    jbe     .span_ok
    mov     [rel g_frag_span_end], r9
.span_ok:
    inc     rsi
    jmp     .frag_lp
.ok:
    xor     eax, eax
    ret
.bad:
    mov     rax, 1
    ret

; ============================================================================
; void dump_module_table(void)
;   In : r12 = Multiboot info ptr
;   Diagnostic dump printed before the frags FATAL: mods_count, the
;   model module index and the requested fragment count, then one line
;   per module (index, start, end, size — all hex). Goes to the console
;   (framebuffer or VGA) AND the serial port, because
;   console_write_cstr / write_hex64_raw drive both. A photo of the
;   screen (or a serial log) then distinguishes the failure shapes:
;   a module missing from the list or with size 0 (GRUB did not load
;   that fragment), a truncated size (media / write problem), or sane
;   sizes at unexpected addresses (firmware allocator placement).
;   Preserves r12-r15.
; ============================================================================
dump_module_table:
    push    rbx
    push    r13
    push    r14
    push    r15
    mov     dil, VGA_ATTR_RED
    call    vga_set_color
    lea     rdi, [rel msg_diag_mods]
    call    console_write_cstr
    mov     edi, [r12 + MBI_MODS_COUNT]
    call    write_hex64_raw
    lea     rdi, [rel msg_diag_model]
    call    console_write_cstr
    mov     rdi, [rel g_mod_index]
    call    write_hex64_raw
    lea     rdi, [rel msg_diag_frags]
    call    console_write_cstr
    mov     rdi, [rel opt_frags]
    call    write_hex64_raw
    lea     rdi, [rel msg_diag_nl]
    call    console_write_cstr
    xor     ebx, ebx                    ; rbx = module index
    mov     r13d, [r12 + MBI_MODS_ADDR] ; r13 = &mb_module_t[0]
    mov     r14d, [r12 + MBI_MODS_COUNT] ; r14 = mods_count
.mod_lp:
    cmp     rbx, r14
    jae     .done
    lea     rdi, [rel msg_diag_mod]
    call    console_write_cstr
    mov     rdi, rbx
    call    write_hex64_raw
    lea     rdi, [rel msg_diag_start]
    call    console_write_cstr
    mov     edi, [r13 + MB_MOD_START]
    call    write_hex64_raw
    lea     rdi, [rel msg_diag_end]
    call    console_write_cstr
    mov     edi, [r13 + MB_MOD_END]
    call    write_hex64_raw
    lea     rdi, [rel msg_diag_size]
    call    console_write_cstr
    mov     edi, [r13 + MB_MOD_END]
    sub     edi, [r13 + MB_MOD_START]
    call    write_hex64_raw
    lea     rdi, [rel msg_diag_nl]
    call    console_write_cstr
    add     r13, 16
    inc     rbx
    jmp     .mod_lp
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     rbx
    ret

; ============================================================================
; void widen_span_all_modules(void)
;   In : r12 = Multiboot info ptr
;   Widens [g_frag_span_start, g_frag_span_end) to the convex hull of
;   every Multiboot module, so mem_init never hands ANY module's memory
;   (model fragments, Rust helpers, future payloads) to the bump arena.
;   GRUB loads all modules into one neighborhood, so the hull adds at
;   most the small inter-module gaps to the reservation. Preserves
;   r12-r15 (only rax/rcx/rsi/rdi/r8/r9 are clobbered).
; ============================================================================
widen_span_all_modules:
    mov     eax, [r12 + MBI_FLAGS]
    test    eax, 0x08
    jz      .ret
    mov     ecx, [r12 + MBI_MODS_COUNT]
    test    ecx, ecx
    jz      .ret
    mov     esi, [r12 + MBI_MODS_ADDR]  ; rsi = &mb_module_t[0]
    mov     r8, [rel g_frag_span_start]
    mov     r9, [rel g_frag_span_end]
.lp:
    mov     edi, [rsi + MB_MOD_START]
    mov     eax, [rsi + MB_MOD_END]
    cmp     rax, rdi
    jbe     .next                       ; empty module
    cmp     rdi, r8
    jae     .chk_end
    mov     r8, rdi
.chk_end:
    cmp     rax, r9
    jbe     .next
    mov     r9, rax
.next:
    add     rsi, 16
    dec     ecx
    jnz     .lp
    mov     [rel g_frag_span_start], r8
    mov     [rel g_frag_span_end], r9
.ret:
    ret

; ============================================================================
; uint64 assemble_fragments(void)
;   In : r12 = Multiboot info ptr, r13 = fragment 0 base, r15 = total
;        model size, [g_mod_index], [g_frag_count] (validated by
;        resolve_fragments: all fragments exist and are non-empty),
;        [g_frag_mode] = strategy chosen by check_model_fits
;   Out: rax = 0 -> the model is one contiguous image at r13 with total
;             size r15 (r13 is RELOCATED in copy mode; the caller
;             re-derives the end from r13 + r15)
;        rax = 1 -> assembly failed (only reachable defensively: the
;             fit check already vouched for the chosen strategy)
;   Preserves r12, r15.
;
; Strategy 1 (copy, [g_frag_mode] = 1, preferred): allocate the total
; size from the bump arena and copy the fragments into it strictly in
; module-list order. The source fragments may sit anywhere in RAM, in
; any address order — only the list order carries meaning. The arena
; allocation is disjoint from the module span, so every copy is
; between non-overlapping regions. The original fragments stay
; reserved (their span is never handed to the arena), which wastes
; their bytes but keeps every other module (helpers) untouched.
;
; Strategy 2 (in-place, [g_frag_mode] = 2, fallback): the historic
; compaction. Fragment i is moved down to span_base + (sum of sizes
; of fragments 0..i-1). Safe only because resolve_fragments verified
; ascending, non-overlapping addresses ([g_frag_ascending] = 1): the
; destination cursor never passes the source of the fragment being
; moved and never reaches a fragment that has not been moved yet, so
; a plain forward copy is safe. The tail of the span (the former
; inter-fragment gaps) is simply unused.
; ============================================================================
assemble_fragments:
    cmp     qword [rel g_frag_mode], 1
    je      .copy_mode
    ; ---- in-place compaction (mode 2) ----
    push    rbx
    push    r14
    mov     rbx, r13                    ; rbx = destination cursor
    mov     r11d, [r12 + MBI_MODS_ADDR] ; r11 = &mb_module_t[0]
    mov     r14, [rel g_mod_index]      ; r14 = current module index
    mov     r10, r14
    add     r10, [rel g_frag_count]     ; r10 = end index (exclusive)
.frag_lp:
    cmp     r14, r10
    jae     .done
    mov     rax, r14
    shl     rax, 4
    add     rax, r11
    mov     esi, [rax + MB_MOD_START]   ; rsi = fragment start (zero-extended)
    mov     r8d, [rax + MB_MOD_END]
    sub     r8, rsi                     ; r8 = fragment length
    cmp     rsi, rbx
    je      .in_place                   ; already at its final position
    mov     rdi, rbx                    ; rdi = destination
    mov     rax, r8
    shr     rax, 6                      ; rax = 64-byte block count
    jz      .tail
.blk:                                   ; dst < src here, forward AVX copy
    vmovdqu ymm0, [rsi]
    vmovdqu ymm1, [rsi + 32]
    vmovdqu [rdi], ymm0
    vmovdqu [rdi + 32], ymm1
    add     rsi, 64
    add     rdi, 64
    dec     rax
    jnz     .blk
.tail:
    mov     rcx, r8
    and     rcx, 63
    rep     movsb                       ; leaves rdi = dst + length
    mov     rbx, rdi
    jmp     .next
.in_place:
    add     rbx, r8
.next:
    inc     r14
    jmp     .frag_lp
.done:
    vzeroupper
    pop     r14
    pop     rbx
    xor     eax, eax
    ret
    ; ---- copy to a fresh contiguous arena allocation (mode 1) ----
.copy_mode:
    push    rbx
    push    r13
    push    r14
    mov     rdi, r15                    ; total model size
    call    sys_mmap_anon               ; rax = dst (64B-aligned) or -1
    cmp     rax, -1
    je      .copy_fail
    mov     rbx, rax                    ; rbx = destination cursor
    mov     r13, rax                    ; new model base (returned in r13)
    mov     r11d, [r12 + MBI_MODS_ADDR] ; r11 = &mb_module_t[0]
    mov     r14, [rel g_mod_index]      ; r14 = current module index
    mov     r10, r14
    add     r10, [rel g_frag_count]     ; r10 = end index (exclusive)
.copy_lp:
    cmp     r14, r10
    jae     .copy_done
    mov     rax, r14
    shl     rax, 4
    add     rax, r11
    mov     esi, [rax + MB_MOD_START]   ; rsi = fragment start (zero-extended)
    mov     r8d, [rax + MB_MOD_END]
    sub     r8, rsi                     ; r8 = fragment length
    mov     rdi, rbx                    ; rdi = destination cursor
    mov     rax, r8
    shr     rax, 6                      ; rax = 64-byte block count
    jz      .copy_tail
.copy_blk:                              ; disjoint regions: direction-free
    vmovdqu ymm0, [rsi]
    vmovdqu ymm1, [rsi + 32]
    vmovdqu [rdi], ymm0
    vmovdqu [rdi + 32], ymm1
    add     rsi, 64
    add     rdi, 64
    dec     rax
    jnz     .copy_blk
.copy_tail:
    mov     rcx, r8
    and     rcx, 63
    rep     movsb                       ; leaves rdi = dst + length
    mov     rbx, rdi
    inc     r14
    jmp     .copy_lp
.copy_done:
    vzeroupper
    pop     r14
    pop     rax                         ; discard saved frag-0 base
    pop     rbx
    xor     eax, eax
    ret
.copy_fail:
    pop     r14
    pop     r13                         ; restore original fragment 0 base
    pop     rbx
    mov     eax, 1
    ret

; ============================================================================
; Phase A: model / RAM fit check
;
; uint64 check_model_fits(void)
;   In : r13 = selected model base (valid ASML header), r15 = model size,
;        mem_init has run (g_heap_base/g_heap_end/g_total_ram_mb are set)
;   Out: rax = 0 -> fits ([g_frag_mode] = fragment strategy, frags > 1);
;        rax = 1 -> too large ([g_fit_need_mb] and [g_fit_have_mb]
;        describe the failing comparison, in MiB);
;        rax = 2 -> the fragments can neither be copied nor compacted
;        in place (caller dumps the module table + frags FATAL)
;
; Arena estimate — mirrors the ALLOC_BUF accounting in model_init
; (shared/transformer.asm), with the same max_seq rule (cmdline ctx=
; override wins iff 0 < ctx <= header max_seq_len):
;   scratch = 2*dim*4 (x, xb)
;           + (q_dim + kv_dim)*8 (q, k, v projections + attention out)
;           + n_heads*max_seq*4 (per-head attention scores)
;           + hidden*8 (gate, up) + vocab*8 (logits, probs)
;           + maxK + maxK/8 (quantized activation + scales,
;             maxK = max(hidden_dim, q_dim))
;           + head_dim*8 (RoPE inv_freq/cos/sin)
;           + (MAX_PROMPT_TOKENS + MAX_GEN_TOKENS)*4 (token buffers)
;           + 4 KiB alignment slop (each buffer is 64B-aligned there)
;   KV cache = 2 * n_layers * max_seq * kv_dim * 4 (FP32 K and V), or with
;   cmdline kv=int8: 2 * n_layers * max_seq * kv_dim bytes of INT8 data
;   plus 2 * n_layers * max_seq * n_kv_heads * 4 bytes of fp32 scales
;   plus a flat 64 MiB safety margin for the other arena consumers
;   (thread-pool stacks in threads.asm) and rounding. It is an estimate,
;   deliberately on the high side: the real arena is computed exactly by
;   model_init, and this check only has to keep hopeless boots out.
;
; Two comparisons, either one vetoes the boot:
;   1. arena_est <= largest free RAM region (the mem_init heap): the
;      bump allocator serves the whole arena from that single region.
;   2. model_span + arena_est <= total usable RAM (sum of Multiboot mmap
;      type-1 lengths, via g_total_ram_mb): the model sits zero-copy in
;      RAM next to the arena, so both must coexist in installed memory.
;      model_span is the fragment span (== model size for frags=1).
;      (Kernel image, page tables and stacks also live in RAM; the
;      64 MiB margin above is what covers them in this approximation.)
; For frags > 1 this function first picks the assembly strategy (see
; the strategy-selection block below): the copy strategy charges the
; heap total+arena instead of running comparisons 1-2 as-is, and the
; in-place strategy runs them exactly as written above.
; ============================================================================
check_model_fits:
    ; Load header dimensions into scratch slots
    mov     eax, [r13 + HDR_DIM]
    mov     [rel fit_dim], rax
    mov     eax, [r13 + HDR_HIDDEN_DIM]
    mov     [rel fit_hidden], rax
    mov     eax, [r13 + HDR_N_LAYERS]
    mov     [rel fit_layers], rax
    mov     eax, [r13 + HDR_N_HEADS]
    mov     [rel fit_heads], rax
    mov     eax, [r13 + HDR_N_KV_HEADS]
    mov     [rel fit_kv_heads], rax
    mov     eax, [r13 + HDR_HEAD_DIM]
    mov     [rel fit_head_dim], rax
    mov     eax, [r13 + HDR_VOCAB_SIZE]
    mov     [rel fit_vocab], rax
    mov     eax, [r13 + HDR_MAX_SEQ_LEN]
    mov     [rel fit_seq], rax

    ; max_seq: apply the ctx= override with model_init's rule
    mov     rax, [rel opt_ctx_len]
    test    rax, rax
    jz      .seq_ok
    cmp     rax, [rel fit_seq]
    ja      .seq_ok
    mov     [rel fit_seq], rax
.seq_ok:

    ; q_dim = n_heads * head_dim; kv_dim = n_kv_heads * head_dim
    mov     rax, [rel fit_heads]
    imul    rax, [rel fit_head_dim]
    mov     [rel fit_q_dim], rax
    mov     rax, [rel fit_kv_heads]
    imul    rax, [rel fit_head_dim]
    mov     [rel fit_kv_dim], rax

    ; Accumulate the scratch estimate in rcx
    xor     ecx, ecx
    mov     rax, [rel fit_dim]
    shl     rax, 3                      ; 2 * dim * 4
    add     rcx, rax
    mov     rax, [rel fit_q_dim]
    add     rax, [rel fit_kv_dim]
    shl     rax, 3                      ; (q_dim + kv_dim) * 8
    add     rcx, rax
    mov     rax, [rel fit_heads]
    imul    rax, [rel fit_seq]
    shl     rax, 2                      ; n_heads * max_seq * 4
    add     rcx, rax
    mov     rax, [rel fit_hidden]
    shl     rax, 3                      ; hidden * 8 (gate + up)
    add     rcx, rax
    mov     rax, [rel fit_vocab]
    shl     rax, 3                      ; vocab * 8 (logits + probs)
    add     rcx, rax
    mov     rax, [rel fit_hidden]       ; maxK = max(hidden, q_dim)
    cmp     rax, [rel fit_q_dim]
    jae     .maxk_ok
    mov     rax, [rel fit_q_dim]
.maxk_ok:
    mov     rdx, rax
    shr     rdx, 3                      ; maxK / 8 (per-block scales)
    add     rax, rdx
    add     rcx, rax                    ; xq + xs
    mov     rax, [rel fit_head_dim]
    shl     rax, 3                      ; RoPE buffers
    add     rcx, rax
    add     rcx, (MAX_PROMPT_TOKENS + MAX_GEN_TOKENS) * 4
    add     rcx, 4096                   ; 64B-alignment slop for ~20 buffers

    ; KV cache (dominant term for large models)
    cmp     dword [rel opt_kv8], 0
    jne     .kv8_kv
    mov     rax, [rel fit_layers]
    imul    rax, [rel fit_seq]
    imul    rax, [rel fit_kv_dim]
    shl     rax, 3                      ; 2 * layers * seq * kv_dim * 4 (FP32)
    add     rcx, rax
    jmp     .kv_done
.kv8_kv:
    mov     rax, [rel fit_layers]
    imul    rax, [rel fit_seq]
    imul    rax, [rel fit_kv_dim]
    shl     rax, 1                      ; 2 caches * 1 byte/elem (INT8 data)
    add     rcx, rax
    mov     rax, [rel fit_layers]
    imul    rax, [rel fit_seq]
    imul    rax, [rel fit_kv_heads]
    shl     rax, 3                      ; 2 * layers * seq * kv_heads * 4 (fp32 scales)
    add     rcx, rax
.kv_done:

    add     rcx, 64 * 1024 * 1024       ; safety margin (see header comment)
    mov     [rel fit_arena], rcx

    ; Fragment strategy selection (frags > 1 only; frags=1 keeps the
    ; historic checks below with [g_frag_mode] = 0). Copy mode (1) is
    ; preferred: the heap must hold the assembled model PLUS the arena
    ; (heap >= total + arena) and total RAM must hold the fragment
    ; span + the copy + the arena; both together imply the two checks
    ; below, so copy mode returns success immediately. When the copy
    ; cannot fit, in-place compaction (2) remains possible iff the
    ; fragments lie in ascending address order ([g_frag_ascending]);
    ; the checks below are then the historic ones. When neither works
    ; the model size is not the problem, so return 2 and let the
    ; caller dump the module table and raise the frags FATAL.
    mov     qword [rel g_frag_mode], 0
    cmp     qword [rel g_frag_count], 1
    je      .checks
    mov     rax, [rel g_heap_end]
    sub     rax, [rel g_heap_base]      ; rax = heap size
    mov     rdx, r15
    add     rdx, rcx                    ; rdx = total + arena
    cmp     rax, rdx
    jb      .no_copy                    ; heap too small for copy + arena
    mov     rax, [rel g_total_ram_mb]
    shl     rax, 20
    mov     rdx, [rel g_frag_span_end]
    sub     rdx, [rel g_frag_span_start]
    add     rdx, r15
    add     rdx, rcx                    ; rdx = span + total + arena
    cmp     rdx, rax
    ja      .no_copy                    ; total RAM too small for both copies
    mov     qword [rel g_frag_mode], 1
    xor     eax, eax
    ret
.no_copy:
    cmp     qword [rel g_frag_ascending], 0
    je      .cannot_assemble
    mov     qword [rel g_frag_mode], 2
.checks:
    ; Check 1: arena vs largest free region (mem_init heap)
    mov     rax, [rel g_heap_end]
    sub     rax, [rel g_heap_base]
    cmp     rcx, rax
    ja      .too_large_arena

    ; Check 2: reserved model span + arena vs total usable RAM.
    ; The span is the whole fragment range [g_frag_span_start,
    ; g_frag_span_end) — for frags=1 it is exactly the module, i.e. the
    ; model size r15, so this is the historic check. For frags>1 in
    ; in-place mode the model is compacted inside the span
    ; (assemble_fragments), so no second copy is charged here; the
    ; span (model bytes plus the small inter-fragment gaps) is the
    ; model's true RAM footprint.
    mov     rax, [rel g_total_ram_mb]
    shl     rax, 20
    mov     rdx, [rel g_frag_span_end]
    sub     rdx, [rel g_frag_span_start]
    add     rdx, rcx
    cmp     rdx, rax
    ja      .too_large_total

    xor     eax, eax
    ret

.cannot_assemble:
    mov     eax, 2
    ret

.too_large_arena:
    mov     rax, rcx
    add     rax, 0xFFFFF
    shr     rax, 20
    mov     [rel g_fit_need_mb], rax    ; need = arena estimate
    mov     rax, [rel g_heap_end]
    sub     rax, [rel g_heap_base]
    shr     rax, 20
    mov     [rel g_fit_have_mb], rax    ; have = largest free region
    mov     eax, 1
    ret

.too_large_total:
    mov     rax, rdx
    add     rax, 0xFFFFF
    shr     rax, 20
    mov     [rel g_fit_need_mb], rax    ; need = model + arena estimate
    mov     rax, [rel g_total_ram_mb]
    mov     [rel g_fit_have_mb], rax    ; have = total usable RAM
    mov     eax, 1
    ret

; ============================================================================
; void run_inference(const char *prompt in rdi, int show_boot_ttft in esi)
; Exact same Qwen3-0.6B BPE + prefill + streaming decode loop as Phase 1!
; ============================================================================
run_inference:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8                      ; 6 pushes + 8 + ret(8) = 64 -> 16B aligned

    mov     [rel cur_show_ttft], esi
    lea     rbp, [rel g_ctx]

    ; Build prompt tokens via pure-asm BPE + Qwen3 chat template
    mov     rsi, [rbp + CTX_BUF_PROMPT]
    mov     rdx, MAX_PROMPT_TOKENS
    mov     ecx, [rel opt_raw]
    mov     r8d, [rel opt_think]
    call    tok_build_chat_prompt
    mov     r12, rax                    ; r12 = n_prompt
    test    r12, r12
    jz      .done

    ; Multi-turn KV-cache management
    cmp     dword [rel opt_single_turn], 0
    je      .chk_ctx_room
    mov     qword [rel g_chat_pos], 0
    jmp     .ctx_room_ok
.chk_ctx_room:
    mov     rax, [rel g_chat_pos]
    test    rax, rax
    jz      .ctx_room_ok
    lea     rcx, [rax + r12 + 64]
    cmp     rcx, [rbp + CTX_MAX_SEQ]
    jb      .ctx_room_ok
    mov     qword [rel g_chat_pos], 0
    mov     dil, VGA_ATTR_YELLOW
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_ctx_full]
    call    write_cstr
.ctx_room_ok:
    mov     rax, [rbp + CTX_MAX_SEQ]
    cmp     r12, rax
    jbe     .prompt_len_ok
    mov     r12, rax
.prompt_len_ok:

    ; Optional PROMPT_TOKENS output for automated exact verification
    cmp     dword [rel opt_print_toks], 0
    je      .do_prefill
    mov     edi, 1
    lea     rsi, [rel msg_ptoks]
    call    write_cstr
    mov     rdi, [rbp + CTX_BUF_PROMPT]
    mov     rsi, r12
    call    write_tok_csv

    ; --- PREFILL (incremental from pos = g_chat_pos, preserving KV-cache!) ---
.do_prefill:
    call    timer_ns
    mov     [rel tm_prefill_start], rax

    mov     r13, [rel g_chat_pos]       ; pos = g_chat_pos
    xor     ebx, ebx                    ; i = 0
    mov     r14, [rbp + CTX_BUF_PROMPT]
.prefill_lp:
    cmp     rbx, r12
    jae     .prefill_done
    mov     edi, [r14 + rbx*4]
    mov     rsi, r13
    lea     rax, [rbx + 1]
    xor     edx, edx
    cmp     rax, r12
    sete    dl                          ; compute_logits = (i == n_prompt - 1)
    call    transformer_forward
    inc     rbx
    inc     r13
    jmp     .prefill_lp

.prefill_done:
    call    timer_ns
    mov     [rel tm_prefill_end], rax

    ; Sample first generated token
    call    pick_next_token
    mov     r14, rax                    ; r14 = next_tok

    ; Capture exact boot-to-first-token timestamp
    call    timer_ns
    mov     [rel tm_first_tok], rax

    ; --- DECODE (streaming directly to COM1 UTF-8 + VGA bright white!) ---
    mov     dil, VGA_ATTR_WHITE
    call    vga_set_color

    call    timer_ns
    mov     [rel tm_decode_start], rax

    mov     dword [rsp], 0              ; last_tok_unfed = 0
    xor     r15d, r15d                  ; n_gen = 0
    mov     rbx, [rel opt_max_tok]
.decode_lp:
    cmp     r15, rbx
    jae     .decode_done
    cmp     r14, [rbp + CTX_EOS_1]
    je      .decode_done
    cmp     r14, [rbp + CTX_EOS_2]
    je      .decode_done

    mov     rax, [rbp + CTX_BUF_GEN]
    mov     [rax + r15*4], r14d
    inc     r15

    mov     rdi, r14
    call    tok_write_stdout

    cmp     r15, rbx
    jae     .decode_done_unfed
    cmp     r13, [rbp + CTX_MAX_SEQ]
    jae     .decode_done

    mov     rdi, r14
    mov     rsi, r13
    mov     edx, 1
    call    transformer_forward
    inc     r13

    call    pick_next_token
    mov     r14, rax
    jmp     .decode_lp

.decode_done_unfed:
    mov     dword [rsp], 1              ; r14 was emitted on max_tok hit, not yet forwarded
.decode_done:
    call    timer_ns
    mov     [rel tm_decode_end], rax

    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr

    ; Close assistant turn in KV-cache for seamless Qwen3 multi-turn continuity
    cmp     dword [rel opt_single_turn], 0
    jne     .reset_chat_after

    ; If decode stopped at max_tokens, feed the last emitted token into KV-cache
    cmp     dword [rsp], 0
    je      .close_eot
    cmp     r13, [rbp + CTX_MAX_SEQ]
    jae     .save_chat_pos
    mov     rdi, r14
    mov     rsi, r13
    xor     edx, edx                    ; compute_logits = 0
    call    transformer_forward
    inc     r13

.close_eot:
    ; Feed <|im_end|> (151645) and \n (198) so next turn's <|im_start|>user\n aligns exact
    cmp     dword [rel opt_raw], 0
    jne     .save_chat_pos
    lea     rax, [r13 + 2]
    cmp     rax, [rbp + CTX_MAX_SEQ]
    jae     .save_chat_pos
    mov     edi, TOK_IM_END
    mov     rsi, r13
    xor     edx, edx
    call    transformer_forward
    inc     r13
    mov     edi, TOK_NL
    mov     rsi, r13
    xor     edx, edx
    call    transformer_forward
    inc     r13
.save_chat_pos:
    mov     [rel g_chat_pos], r13
    jmp     .after_kv_close

.reset_chat_after:
    mov     qword [rel g_chat_pos], 0
.after_kv_close:

    ; Optional GEN_TOKENS output for automated exact verification
    cmp     dword [rel opt_print_toks], 0
    je      .print_stats
    mov     edi, 1
    lea     rsi, [rel msg_gtoks]
    call    write_cstr
    mov     rdi, [rbp + CTX_BUF_GEN]
    mov     rsi, r15
    call    write_tok_csv

    ; --- PERFORMANCE SUMMARY (green on VGA) ---
.print_stats:
    mov     dil, VGA_ATTR_GREEN
    call    vga_set_color

    ; Prefill line
    mov     edi, 1
    lea     rsi, [rel msg_prefill]
    call    write_cstr
    mov     edi, 1
    mov     rsi, r12
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_in]
    call    write_cstr

    mov     rax, [rel tm_prefill_end]
    sub     rax, [rel tm_prefill_start]
    test    rax, rax
    jnz     .pf_nz
    mov     rax, 1
.pf_nz:
    vcvtsi2sd xmm0, xmm0, rax
    vmovsd  [rel tm_tmp], xmm0
    vdivsd  xmm0, xmm0, [rel d_1e6]
    mov     edi, 1
    call    write_f64_2dp
    mov     edi, 1
    lea     rsi, [rel msg_ms_open]
    call    write_cstr
    vcvtsi2sd xmm0, xmm0, r12
    vmulsd  xmm0, xmm0, [rel d_1e9]
    vdivsd  xmm0, xmm0, [rel tm_tmp]
    mov     edi, 1
    call    write_f64_2dp
    mov     edi, 1
    lea     rsi, [rel msg_tps_end]
    call    write_cstr

    ; Decode line
    mov     edi, 1
    lea     rsi, [rel msg_decode]
    call    write_cstr
    mov     edi, 1
    mov     rsi, r15
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_in]
    call    write_cstr

    mov     rax, [rel tm_decode_end]
    sub     rax, [rel tm_decode_start]
    test    rax, rax
    jnz     .dec_nz
    mov     rax, 1
.dec_nz:
    vcvtsi2sd xmm0, xmm0, rax
    vmovsd  [rel tm_tmp], xmm0
    vdivsd  xmm0, xmm0, [rel d_1e6]
    mov     edi, 1
    call    write_f64_2dp
    mov     edi, 1
    lea     rsi, [rel msg_ms_open]
    call    write_cstr

    mov     rax, r15
    cmp     rax, 1
    jbe     .dec_cnt_ok
    dec     rax                         ; exact number of decode forward passes
.dec_cnt_ok:
    vcvtsi2sd xmm0, xmm0, rax
    vmulsd  xmm0, xmm0, [rel d_1e9]
    vdivsd  xmm0, xmm0, [rel tm_tmp]
    mov     edi, 1
    call    write_f64_2dp
    mov     edi, 1
    lea     rsi, [rel msg_tps_cores]
    call    write_cstr
    mov     edi, 1
    mov     rsi, [rel g_active_cores]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_ctx_lbl]
    call    write_cstr
    mov     edi, 1
    mov     rsi, r13
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_slash]
    call    write_cstr
    mov     edi, 1
    mov     rsi, [rbp + CTX_MAX_SEQ]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr

    ; Optional boot-to-first-token line (batch mode)
    cmp     dword [rel cur_show_ttft], 0
    je      .receipt
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_boot_ttft]
    call    write_cstr
    mov     rax, [rel tm_boot_ready]
    vcvtsi2sd xmm0, xmm0, rax
    vdivsd  xmm0, xmm0, [rel d_1e6]
    mov     edi, 1
    call    write_f64_2dp
    mov     edi, 1
    lea     rsi, [rel msg_ttft_mid]
    call    write_cstr
    mov     rax, [rel tm_first_tok]
    vcvtsi2sd xmm0, xmm0, rax
    vdivsd  xmm0, xmm0, [rel d_1e6]
    mov     edi, 1
    call    write_f64_2dp
    mov     edi, 1
    lea     rsi, [rel msg_ms_nl]
    call    write_cstr

    ; Saturn-style completion receipt: green check + one muted line
    ; "N tokens · X tok/s · T s" (the [asm-llm-os] stat lines above stay
    ; byte-identical for automated verification).
.receipt:
    mov     dil, VGA_ATTR_GREEN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_done]
    call    write_cstr
    mov     dil, VGA_ATTR_DARK
    call    vga_set_color
    mov     edi, 1
    mov     rsi, r15
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_rcpt_tokens]
    call    write_cstr
    mov     rax, r15
    cmp     rax, 1
    jbe     .rcpt_cnt_ok
    dec     rax                         ; decode forward passes (as stats)
.rcpt_cnt_ok:
    vcvtsi2sd xmm0, xmm0, rax
    vmulsd  xmm0, xmm0, [rel d_1e9]
    vdivsd  xmm0, xmm0, [rel tm_tmp]    ; tm_tmp = decode ns (from stats)
    mov     edi, 1
    call    write_f64_2dp
    mov     edi, 1
    lea     rsi, [rel msg_rcpt_tps]
    call    write_cstr
    mov     rax, [rel tm_decode_end]
    sub     rax, [rel tm_prefill_start] ; total prefill+decode ns
    vcvtsi2sd xmm0, xmm0, rax
    vdivsd  xmm0, xmm0, [rel d_1e9]
    mov     edi, 1
    call    write_f64_2dp
    mov     edi, 1
    lea     rsi, [rel msg_rcpt_end]
    call    write_cstr
    mov     dil, VGA_ATTR_GREY
    call    vga_set_color

.done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; uint64 pick_next_token(void) -> rax
; ----------------------------------------------------------------------------
pick_next_token:
    lea     rax, [rel g_ctx]
    vmovss  xmm0, [rel opt_temp]
    vxorps  xmm1, xmm1, xmm1
    vucomiss xmm0, xmm1
    ja      .sample
    mov     rdi, [rax + CTX_BUF_LOGITS]
    mov     rsi, [rax + CTX_VOCAB_SIZE]
    jmp     argmax_f32
.sample:
    mov     rdi, [rax + CTX_BUF_LOGITS]
    mov     rsi, [rax + CTX_BUF_PROBS]
    mov     rdx, [rax + CTX_VOCAB_SIZE]
    vmovss  xmm1, [rel opt_topp]
    lea     rcx, [rel opt_rng]
    jmp     sample_top_p

; ----------------------------------------------------------------------------
; void write_tok_csv(const uint32 *toks in rdi, uint64 count in rsi)
; ----------------------------------------------------------------------------
write_tok_csv:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    mov     r13, rsi
    xor     ebx, ebx
.lp:
    cmp     rbx, r13
    jae     .done
    test    rbx, rbx
    jz      .num
    mov     edi, 1
    lea     rsi, [rel msg_comma]
    mov     edx, 1
    call    sys_write_all
.num:
    mov     edi, 1
    mov     esi, [r12 + rbx*4]
    call    write_u64
    inc     rbx
    jmp     .lp
.done:
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr
    pop     r13
    pop     r12
    pop     rbx
    ret

; ============================================================================
; Boot Banner Printer (80-column clean, colored on VGA + crisp text on COM1)
; ============================================================================
print_boot_banner:
    push    rbx

    ; Start banner on a clean line on COM1 serial (keep VGA at row 0!)
    mov     al, 10
    call    serial_putc

    ; Saturn-style header (kai/x395): on the framebuffer console, an
    ; amber Saturn glyph + title + muted model line + right-side state
    ; over a thin Line rule. On VGA text, the classic ruled banner with
    ; Saturn-approximated colors (dim rule, muted labels).
    cmp     dword [rel g_fb_active], 0
    jne     .fb_header

    mov     dil, VGA_ATTR_DARK
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_line]
    call    write_cstr

    mov     dil, VGA_ATTR_WHITE
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_title]
    call    write_cstr

    mov     dil, VGA_ATTR_DARK
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_line]
    call    write_cstr
    jmp     .lines

.fb_header:
    mov     edi, 30                     ; Saturn glyph center (px)
    mov     esi, 26
    call    fb_draw_saturn
    mov     edi, 0                      ; title at row 0, col 8
    mov     esi, 8
    call    fb_set_cursor
    mov     dil, VGA_ATTR_WHITE
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_title_fb]
    call    write_cstr
    ; Right-side state, row 0: "ctx=<opt_ctx_len>" (muted)
    call    fb_get_cols
    sub     eax, 12
    mov     esi, eax
    xor     edi, edi
    call    fb_set_cursor
    mov     dil, VGA_ATTR_DARK
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel hdr_ctx_lbl]
    call    write_cstr
    mov     edi, 1
    mov     rsi, [rel opt_ctx_len]
    call    write_u64
    ; Model sub-line, row 1 col 8 (muted): "Qwen3 Q4_0 · <size> MiB"
    mov     edi, 1
    mov     esi, 8
    call    fb_set_cursor
    mov     dil, VGA_ATTR_DARK
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_qwen]
    call    write_cstr
    lea     rax, [rel g_ctx]
    cmp     dword [rax + CTX_QUANT], QUANT_Q4_0
    lea     rsi, [rel hdr_q8_str]
    lea     rcx, [rel hdr_q4_str]
    cmove   rsi, rcx
    mov     edi, 1
    call    write_cstr
    mov     edi, 1
    lea     rsi, [rel hdr_dot]
    call    write_cstr
    mov     rax, [rel g_mod_size]
    add     rax, 524288
    shr     rax, 20
    mov     edi, 1
    mov     rsi, rax
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel hdr_mib]
    call    write_cstr
    ; Right-side state, row 1: KV mode (muted, exact right alignment)
    mov     edi, 1
    lea     rsi, [rel hdr_kv_fp32]
    cmp     dword [rel opt_kv8], 0
    je      .kv_ok
    lea     rsi, [rel hdr_kv_int8]
.kv_ok:
    call    fb_write_right
    ; Thin Line rule; main banner text starts at row 4
    mov     edi, 54
    call    fb_hline
    mov     edi, 4
    xor     esi, esi
    call    fb_set_cursor

.lines:
    ; CPU line (labels muted per Saturn; values in Text white)
    mov     dil, VGA_ATTR_DARK
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_cpu]
    call    write_cstr
    mov     dil, VGA_ATTR_WHITE
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel g_cpu_brand]
    call    write_cstr
    mov     dil, VGA_ATTR_GREY
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_avx_tsc]
    call    write_cstr
    mov     edi, 1
    mov     rsi, [rel g_tsc_mhz]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel ban_mhz_nl]
    call    write_cstr

    ; SMP line
    mov     dil, VGA_ATTR_DARK
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_smp]
    call    write_cstr
    mov     dil, VGA_ATTR_GREEN
    call    vga_set_color
    mov     edi, 1
    mov     rsi, [rel g_active_cores]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_slash]
    call    write_cstr
    mov     edi, 1
    mov     esi, [rel g_smp_total_cpus]
    call    write_u64
    mov     dil, VGA_ATTR_GREY
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_smp_tail]
    call    write_cstr

    ; RAM + Boot line (RAM figure highlighted Cyan per Saturn)
    mov     dil, VGA_ATTR_DARK
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_ram]
    call    write_cstr
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    mov     rsi, [rel g_total_ram_mb]
    call    write_u64
    mov     dil, VGA_ATTR_GREY
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_ram_mid]
    call    write_cstr
    mov     edi, 1
    mov     rsi, [rel g_arena_used_mb]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel ban_boot_lbl]
    call    write_cstr
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     rax, [rel tm_boot_ready]
    vcvtsi2sd xmm0, xmm0, rax
    vdivsd  xmm0, xmm0, [rel d_1e6]
    mov     edi, 1
    call    write_f64_2dp
    mov     edi, 1
    lea     rsi, [rel msg_ms_nl]
    call    write_cstr

    ; Model line
    mov     dil, VGA_ATTR_DARK
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_model]
    call    write_cstr
    mov     dil, VGA_ATTR_WHITE
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_qwen]
    call    write_cstr
    ; Quant label follows the loaded model's header (v3 HDR_QUANT via
    ; CTX_QUANT): Q4_0 for QUANT_Q4_0, Q8_0 otherwise (incl. v1/v2 files).
    lea     rax, [rel g_ctx]
    cmp     dword [rax + CTX_QUANT], QUANT_Q4_0
    lea     rsi, [rel ban_q8_str]
    lea     rcx, [rel ban_q4_str]
    cmove   rsi, rcx
    mov     edi, 1
    call    write_cstr
    mov     rax, [rel g_mod_size]
    add     rax, 524288
    shr     rax, 20                     ; MiB
    mov     edi, 1
    mov     rsi, rax
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel ban_mod_at]
    call    write_cstr
    mov     rdi, [rel g_mod_start]
    call    write_hex64_raw
    mov     dil, VGA_ATTR_GREY
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_mod_ctx]
    call    write_cstr
    lea     rax, [rel g_ctx]
    mov     edi, 1
    mov     rsi, [rax + CTX_N_LAYERS]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel ban_mod_ctx2]
    call    write_cstr
    lea     rax, [rel g_ctx]
    mov     edi, 1
    mov     rsi, [rax + CTX_MAX_SEQ]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_close_nl]
    call    write_cstr

    mov     dil, VGA_ATTR_DARK
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel ban_line]
    call    write_cstr

    mov     dil, VGA_ATTR_GREY
    call    vga_set_color
    pop     rbx
    ret

; ============================================================================
; CPUID Brand String Reader (leaves 0x80000002..0x80000004 -> g_cpu_brand)
; ============================================================================
read_cpu_brand:
    push    rbx
    push    r12
    mov     eax, 0x80000000
    cpuid
    cmp     eax, 0x80000004
    jb      .fallback

    lea     r12, [rel cpu_brand_raw]
    mov     eax, 0x80000002
    cpuid
    mov     [r12 + 0],  eax
    mov     [r12 + 4],  ebx
    mov     [r12 + 8],  ecx
    mov     [r12 + 12], edx
    mov     eax, 0x80000003
    cpuid
    mov     [r12 + 16], eax
    mov     [r12 + 20], ebx
    mov     [r12 + 24], ecx
    mov     [r12 + 28], edx
    mov     eax, 0x80000004
    cpuid
    mov     [r12 + 32], eax
    mov     [r12 + 36], ebx
    mov     [r12 + 40], ecx
    mov     [r12 + 44], edx
    mov     byte [r12 + 48], 0

    ; Trim leading & trailing spaces into g_cpu_brand (max 38 chars for 80-col VGA)
    mov     rsi, r12
.skip_sp:
    cmp     byte [rsi], ' '
    jne     .copy
    inc     rsi
    jmp     .skip_sp
.copy:
    lea     rdi, [rel g_cpu_brand]
    xor     ecx, ecx
.cpy_lp:
    mov     al, [rsi + rcx]
    test    al, al
    jz      .trim_end
    cmp     ecx, 38
    jae     .trim_end
    mov     [rdi + rcx], al
    inc     ecx
    jmp     .cpy_lp
.trim_end:
    mov     byte [rdi + rcx], 0
.te_lp:
    test    ecx, ecx
    jz      .done
    dec     ecx
    cmp     byte [rdi + rcx], ' '
    jne     .done
    mov     byte [rdi + rcx], 0
    jmp     .te_lp

.fallback:
    lea     rdi, [rel g_cpu_brand]
    lea     rsi, [rel def_cpu_brand]
.fb_lp:
    mov     al, [rsi]
    mov     [rdi], al
    inc     rsi
    inc     rdi
    test    al, al
    jnz     .fb_lp
.done:
    pop     r12
    pop     rbx
    ret

; ============================================================================
; Multiboot Kernel Cmdline Parser
; Supports:
;   prompt="text with spaces" (or prompt='...' or prompt=singleword);
;   a whole key=value token wrapped in one pair of quotes is also
;   accepted, because GRUB's Multiboot loader re-quotes arguments
;   containing spaces that way ("prompt=text with spaces")
;   max_tokens=N, ctx=N, threads=N, think=0|1, raw=0|1, shutdown=0|1,
;   print_tokens=0|1, temp=F, topp=F, seed=N
;   model=N (Phase A: 0-based Multiboot module index of the .asmbin model)
;   kv=int8|fp32 (Phase B2: KV cache precision, default fp32)
;   frags=N (fragmented model: .asmbin split over N consecutive modules)
; ============================================================================
parse_cmdline:
    push    rbx
    push    r12
    push    r13
    lea     rbx, [rel g_cmdline_buf]

.tok_lp:
    ; Skip whitespace
    mov     al, [rbx]
    test    al, al
    jz      .done
    cmp     al, ' '
    je      .skip_ws
    cmp     al, 9
    je      .skip_ws
    jmp     .parse_key
.skip_ws:
    inc     rbx
    jmp     .tok_lp

.parse_key:
    ; GRUB's Multiboot loader re-quotes any argument containing spaces,
    ; so a cfg token prompt="two words" is delivered as the whole-token
    ; quoted "prompt=two words". Accept one optional quote char around
    ; the entire key=value token: remember it, skip it, and let the
    ; value parser use it as the value terminator.
    mov     byte [rel cmd_tok_quote], 0
    mov     al, [rbx]
    cmp     al, '"'
    je      .tok_quote
    cmp     al, "'"
    jne     .key_begin
.tok_quote:
    mov     [rel cmd_tok_quote], al
    inc     rbx
.key_begin:
    ; Extract key up to '=' or whitespace or NUL
    lea     rdi, [rel cmd_key_buf]
    xor     ecx, ecx
.key_lp:
    mov     al, [rbx]
    test    al, al
    jz      .done
    cmp     al, ' '
    je      .tok_lp                     ; bare word without '=', ignore
    cmp     al, 9
    je      .tok_lp
    cmp     al, '='
    je      .key_eq
    cmp     ecx, 30
    jae     .key_skip
    mov     [rdi + rcx], al
    inc     ecx
.key_skip:
    inc     rbx
    jmp     .key_lp

.key_eq:
    mov     byte [rdi + rcx], 0
    inc     rbx                         ; skip '='

    ; Extract value (supports "..." or '...' quoting, or unquoted word;
    ; a whole-token quote from .parse_key acts as the value terminator)
    lea     r12, [rel cmd_val_buf]
    xor     ecx, ecx
    mov     dl, [rel cmd_tok_quote]     ; quote char (0 = none)
    test    dl, dl
    jnz     .val_lp                     ; value runs to the token quote
    mov     al, [rbx]
    cmp     al, '"'
    je      .start_quote
    cmp     al, "'"
    je      .start_quote
    jmp     .val_lp
.start_quote:
    mov     dl, al
    inc     rbx

.val_lp:
    mov     al, [rbx]
    test    al, al
    jz      .val_done
    test    dl, dl
    jz      .val_unquoted
    cmp     al, dl
    je      .end_quote
    ; Handle \" inside double quotes
    cmp     al, '\'
    jne     .val_store
    cmp     byte [rbx + 1], 0
    je      .val_store
    inc     rbx
    mov     al, [rbx]
    jmp     .val_store
.val_unquoted:
    cmp     al, ' '
    je      .val_done
    cmp     al, 9
    je      .val_done
.val_store:
    cmp     ecx, CMDLINE_BUF_SIZE - 1
    jae     .val_adv
    mov     [r12 + rcx], al
    inc     ecx
.val_adv:
    inc     rbx
    jmp     .val_lp

.end_quote:
    inc     rbx
.val_done:
    mov     byte [r12 + rcx], 0

    ; Match key against supported options
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_prompt]
    call    str_eq
    test    eax, eax
    jz      .chk_max_tok
    ; Copy cmd_val_buf -> opt_prompt_buf
    lea     rsi, [rel cmd_val_buf]
    lea     rdi, [rel opt_prompt_buf]
.cp_p:
    mov     al, [rsi]
    mov     [rdi], al
    inc     rsi
    inc     rdi
    test    al, al
    jnz     .cp_p
    mov     dword [rel opt_has_prompt], 1
    jmp     .tok_lp

.chk_max_tok:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_max_tokens]
    call    str_eq
    test    eax, eax
    jz      .chk_ctx
    lea     rdi, [rel cmd_val_buf]
    call    parse_u64
    mov     [rel opt_max_tok], rax
    jmp     .tok_lp

.chk_ctx:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_ctx]
    call    str_eq
    test    eax, eax
    jz      .chk_threads
    lea     rdi, [rel cmd_val_buf]
    call    parse_u64
    mov     [rel opt_ctx_len], rax
    jmp     .tok_lp

.chk_threads:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_threads]
    call    str_eq
    test    eax, eax
    jz      .chk_think
    lea     rdi, [rel cmd_val_buf]
    call    parse_u64
    mov     [rel opt_req_threads], rax
    jmp     .tok_lp

.chk_think:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_think]
    call    str_eq
    test    eax, eax
    jz      .chk_raw
    lea     rdi, [rel cmd_val_buf]
    call    parse_u64
    mov     [rel opt_think], eax
    jmp     .tok_lp

.chk_raw:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_raw]
    call    str_eq
    test    eax, eax
    jz      .chk_shutdown
    lea     rdi, [rel cmd_val_buf]
    call    parse_u64
    mov     [rel opt_raw], eax
    jmp     .tok_lp

.chk_shutdown:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_shutdown]
    call    str_eq
    test    eax, eax
    jz      .chk_ptoks
    lea     rdi, [rel cmd_val_buf]
    call    parse_u64
    mov     [rel opt_shutdown], eax
    jmp     .tok_lp

.chk_ptoks:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_print_tokens]
    call    str_eq
    test    eax, eax
    jz      .chk_temp
    lea     rdi, [rel cmd_val_buf]
    call    parse_u64
    mov     [rel opt_print_toks], eax
    jmp     .tok_lp

.chk_temp:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_temp]
    call    str_eq
    test    eax, eax
    jz      .chk_topp
    lea     rdi, [rel cmd_val_buf]
    call    parse_f32
    vmovss  [rel opt_temp], xmm0
    jmp     .tok_lp

.chk_topp:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_topp]
    call    str_eq
    test    eax, eax
    jz      .chk_seed
    lea     rdi, [rel cmd_val_buf]
    call    parse_f32
    vmovss  [rel opt_topp], xmm0
    jmp     .tok_lp

.chk_seed:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_seed]
    call    str_eq
    test    eax, eax
    jz      .chk_single_turn
    lea     rdi, [rel cmd_val_buf]
    call    parse_u64
    test    rax, rax
    jnz     .st_seed
    mov     rax, 1
.st_seed:
    mov     [rel opt_rng], rax
    jmp     .tok_lp

.chk_single_turn:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_single_turn]
    call    str_eq
    test    eax, eax
    jz      .chk_model
    lea     rdi, [rel cmd_val_buf]
    call    parse_u64
    mov     [rel opt_single_turn], eax
    jmp     .tok_lp

.chk_model:
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_model]
    call    str_eq
    test    eax, eax
    jz      .chk_kv
    lea     rdi, [rel cmd_val_buf]
    call    parse_u64
    mov     [rel opt_model], rax
    jmp     .tok_lp

.chk_kv:
    ; Phase B2: kv=int8 selects the INT8 KV cache; kv=fp32 (or anything
    ; else) keeps the default FP32 KV cache.
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_kv]
    call    str_eq
    test    eax, eax
    jz      .chk_frags
    lea     rdi, [rel cmd_val_buf]
    lea     rsi, [rel val_int8]
    call    str_eq
    mov     [rel opt_kv8], eax          ; str_eq returns 1 iff value=="int8"
    jmp     .tok_lp

.chk_frags:
    ; frags=N: the model .asmbin is split across N consecutive Multiboot
    ; modules (the selected model module is fragment 0). Default 1.
    lea     rdi, [rel cmd_key_buf]
    lea     rsi, [rel key_frags]
    call    str_eq
    test    eax, eax
    jz      .tok_lp
    lea     rdi, [rel cmd_val_buf]
    call    parse_u64
    mov     [rel opt_frags], rax
    jmp     .tok_lp

.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; ============================================================================
; Read-Only Strings & Constants
; ============================================================================
section .rodata
align 8
d_1e6:          dq 1000000.0
d_1e9:          dq 1000000000.0

ban_line:       db "==============================================================================", 10, 0
ban_title:      db "  asm-llm OS v2.0 | Bare-Metal Qwen3 in 100% Pure x86-64 Assembly", 10, 0
ban_title_fb:   db "asm-llm OS", 0
hdr_ctx_lbl:    db "ctx=", 0
hdr_q8_str:     db "Q8_0", 0
hdr_q4_str:     db "Q4_0", 0
hdr_dot:        db " ", 0xC2, 0xB7, " ", 0
hdr_mib:        db " MiB", 0
hdr_kv_int8:    db "KV ", 0xC2, 0xB7, " INT8", 0
hdr_kv_fp32:    db "KV ", 0xC2, 0xB7, " FP32", 0
ban_cpu:        db "  CPU   : ", 0
ban_avx_tsc:    db " (AVX2+FMA, ", 0
ban_mhz_nl:     db " MHz)", 10, 0
ban_smp:        db "  SMP   : ", 0
ban_smp_tail:   db " x86-64 cores online (APIC INIT-SIPI-SIPI, lock-free)", 10, 0
ban_ram:        db "  RAM   : ", 0
ban_ram_mid:    db " MiB | Arena: ", 0
ban_boot_lbl:   db " MiB | Boot: ", 0
ban_model:      db "  Model : ", 0
ban_qwen:       db "Qwen3 ", 0
ban_q8_str:     db "Q8_0 (", 0
ban_q4_str:     db "Q4_0 (", 0
ban_mod_at:     db " MiB @ 0x", 0
ban_mod_ctx:    db ", ", 0
ban_mod_ctx2:   db "L, ctx=", 0

msg_marker:     db 0xE2, 0x80, 0xBA, " ", 0   ; Saturn amber turn marker (U+203A)
msg_done:       db 0xE2, 0x9C, 0x93, " done", 10, 0  ; U+2713 check + " done"
msg_rcpt_tokens: db " tokens ", 0xC2, 0xB7, " ", 0   ; " tokens · "
msg_rcpt_tps:   db " tok/s ", 0xC2, 0xB7, " ", 0     ; " tok/s · "
msg_rcpt_end:   db " s", 10, 0
msg_prompt_lbl: db "Prompt: ", 0
msg_repl_help:  db "Interactive Bare-Metal Chat (/clear, /think, /nothink, /bench, /helpers, /run, /net, /dhcp, /ping, /pci, /wifi, /halt, /help)", 10
                db "Japanese IME: F9 / Ctrl+Space toggles [JP]/[EN]; romaji->kana, Space converts, 1-9/Enter confirm, Esc cancels", 10, 0
msg_repl_prompt: db 10, "› ", 0
msg_chat_cleared: db "[chat] history cleared (ctx=0/", 0
msg_ctx_full:   db "[chat] context full, resetting KV-cache", 10, 0
msg_think_on:   db "[mode] think=1 (Qwen3 reasoning enabled)", 10, 0
msg_think_off:  db "[mode] think=0 (direct answer mode)", 10, 0
msg_poweroff:   db "Powering off bare-metal VM...", 10, 0

msg_nl:         db 10, 0
msg_comma:      db ","
msg_slash:      db "/", 0
msg_ptoks:      db "PROMPT_TOKENS:", 0
msg_gtoks:      db "GEN_TOKENS:", 0
msg_prefill:    db "[asm-llm-os] prefill: ", 0
msg_decode:     db "[asm-llm-os] decode : ", 0
msg_in:         db " tok in ", 0
msg_ms_open:    db " ms (", 0
msg_tps_end:    db " tok/s)", 10, 0
msg_tps_cores:  db " tok/s, cores=", 0
msg_ctx_lbl:    db ") ctx=", 0
msg_close_nl:   db ")", 10, 0
msg_boot_ttft:  db "[asm-llm-os] boot   : ready ", 0
msg_ttft_mid:   db " ms | boot->1st-tok ", 0
msg_ms_nl:      db " ms", 10, 0

def_cpu_brand:  db "x86-64 Processor", 0
bench_prompt:   db "Explain how a CPU cache works in 3 concise sentences.", 0

cmd_halt:       db "/halt", 0
cmd_quit:       db "/quit", 0
cmd_exit:       db "exit", 0
cmd_clear:      db "/clear", 0
cmd_new:        db "/new", 0
cmd_reset:      db "/reset", 0
cmd_think:      db "/think", 0
cmd_nothink:    db "/nothink", 0
cmd_bench:      db "/bench", 0
cmd_help:       db "/help", 0

key_prompt:       db "prompt", 0
key_max_tokens:   db "max_tokens", 0
key_ctx:          db "ctx", 0
key_threads:      db "threads", 0
key_think:        db "think", 0
key_raw:          db "raw", 0
key_shutdown:     db "shutdown", 0
key_print_tokens: db "print_tokens", 0
key_temp:         db "temp", 0
key_topp:         db "topp", 0
key_seed:         db "seed", 0
key_single_turn:  db "single_turn", 0
key_model:        db "model", 0
key_kv:           db "kv", 0
key_frags:        db "frags", 0
val_int8:         db "int8", 0

msg_err_avx2:   db "[FATAL] CPU lacks AVX2+FMA+XSAVE (use QEMU -cpu host)", 10, 0
msg_err_mb:     db "[FATAL] Invalid Multiboot 1 magic", 10, 0
msg_err_mod:    db "[FATAL] Missing .asmbin Multiboot module (pass -initrd model.asmbin)", 10, 0
msg_err_magic:  db "[FATAL] Invalid .asmbin magic (expected ASML)", 10, 0
msg_err_oom:    db "[FATAL] Not enough free physical RAM (use -m 2G)", 10, 0
msg_err_model:  db "[FATAL] model_init failed (arena OOM or bad header)", 10, 0
msg_err_model_idx: db "[FATAL] model=N module index out of range (check mods count)", 10, 0
msg_err_frags:  db "[FATAL] frags=N: fragment modules missing/empty, or model cannot be assembled in RAM (see [DIAG] dump above)", 10, 0
msg_uefi_model: db "[uefi] model at 0x", 0
msg_uefi_size:  db " size 0x", 0
msg_uefi_nl:    db 10, 0
msg_diag_mods:  db "[DIAG] module table: mods_count=0x", 0
msg_diag_model: db " model_index=0x", 0
msg_diag_frags: db " frags=0x", 0
msg_diag_mod:   db "[DIAG] mod 0x", 0
msg_diag_start: db " start=0x", 0
msg_diag_end:   db " end=0x", 0
msg_diag_size:  db " size=0x", 0
msg_diag_nl:    db 10, 0
msg_err_large1: db "[FATAL] Model too large for installed RAM (need ~", 0
msg_err_large2: db " MiB, have ", 0
msg_err_large3: db " MiB) - pick a smaller model or add RAM", 10, 0

; ============================================================================
; Kernel State (.bss)
; ============================================================================
section .bss
alignb 8
g_mod_start:      resq 1
g_mod_end:        resq 1
g_mod_size:       resq 1
g_mod_index:      resq 1                ; Phase A: chosen module index
opt_model:        resq 1                ; Phase A: cmdline model=N
opt_frags:        resq 1                ; cmdline frags=N (default 1)
g_frag_count:     resq 1                ; effective fragment count
g_frag_span_start: resq 1               ; reserved span covering all fragments
g_frag_span_end:  resq 1
g_frag_ascending: resq 1                ; 1 iff fragments ascend in RAM (list order)
g_frag_mode:      resq 1                ; assembly strategy: 0 contiguous, 1 copy, 2 in-place

; Phase A fit-check scratch + results
fit_dim:          resq 1
fit_hidden:       resq 1
fit_layers:       resq 1
fit_heads:         resq 1
fit_kv_heads:     resq 1
fit_head_dim:     resq 1
fit_vocab:        resq 1
fit_seq:          resq 1
fit_q_dim:        resq 1
fit_kv_dim:       resq 1
fit_arena:        resq 1
g_fit_need_mb:    resq 1
g_fit_have_mb:    resq 1
g_active_cores:   resq 1
g_chat_pos:       resq 1

opt_max_tok:      resq 1
opt_ctx_len:      resq 1
opt_req_threads:  resq 1
opt_rng:          resq 1
opt_temp:         resd 1
opt_topp:         resd 1
opt_think:        resd 1
opt_raw:          resd 1
opt_single_turn:  resd 1
opt_kv8:          resd 1                ; Phase B2: cmdline kv=int8
opt_shutdown:     resd 1
opt_print_toks:   resd 1
opt_has_prompt:   resd 1
cur_show_ttft:    resd 1

tm_boot_ready:    resq 1
tm_prefill_start: resq 1
tm_prefill_end:   resq 1
tm_first_tok:     resq 1
tm_decode_start:  resq 1
tm_decode_end:    resq 1
tm_tmp:           resq 1

cpu_brand_raw:    resb 64
g_cpu_brand:      resb 64
g_cmdline_buf:    resb CMDLINE_BUF_SIZE
opt_prompt_buf:   resb CMDLINE_BUF_SIZE
cmd_key_buf:      resb 32
cmd_tok_quote:    resb 1                ; whole-token quote char from GRUB (0 = none)
cmd_val_buf:      resb CMDLINE_BUF_SIZE
g_line_buf:       resb LINE_BUF_SIZE
