; ============================================================================
; os/helper.asm — Rust Helper Registry, Minimal ELF Loader & Helper ABI v1
; (kai/x395-net, see NET-DESIGN.md)
;
; Helpers are freestanding Rust binaries (x86_64-unknown-none, static-PIE
; ET_DYN, #![no_std]) delivered as extra GRUB Multiboot modules. The
; kernel's model selection skips them (no ASML magic); this module
; registers every module whose payload is a plausible x86-64 ELF.
;
; The loader copies PT_LOAD segments into bump-arena memory, applies
; R_X86_64_RELATIVE (and RELR) relocations, and calls e_entry as an
; ordinary SysV function:  i32 entry(const HelperAbi *abi, const char *args)
; on a dedicated 256 KiB stack. Helpers run in ring 0 with full machine
; access — they are trusted code, NOT a sandbox.
;
; REPL commands handled here: /helpers, /run <name> [args...]
; ============================================================================

bits 64
default rel

%include "os_constants.inc"

extern g_mb_info
extern console_write
extern console_write_cstr
extern vga_set_color
extern sys_mmap_anon
extern timer_ns
extern str_len
extern str_eq
extern write_cstr
extern write_u64
extern write_hex64_raw

; net.asm (Helper ABI network thunks + stack state)
extern net_get_info
extern net_dhcp_ensure
extern net_udp_sendto
extern net_udp_recvfrom
extern net_ping

section .text

global helper_init
global helper_repl_dispatch

%define ASMBIN_MAGIC_BYTES  0x4C4D5341      ; "ASML" little-endian dword
%define ELF_MAGIC           0x464C457F      ; 0x7F 'E' 'L' 'F'
%define MAX_HELPERS         8
%define HELPER_STACK_SIZE   0x40000         ; 256 KiB

; Registry entry (64 bytes): name[32] @0, mod_start @32, mod_end @40,
; load_bias @48 (0 = not loaded), entry @56 (0 = not loaded)

; ============================================================================
; void helper_init(void) — scan Multiboot modules, register ELF helpers.
; Called once from kernel_main after the boot banner. Prints one summary
; line (plus a line per helper) to the console.
; ============================================================================
helper_init:
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     dword [rel g_helper_count], 0
    mov     edi, [rel g_mb_info]        ; edi = MBI phys (zero-extended)
    test    edi, edi
    jz      .done
    mov     r12, rdi                    ; r12 = MBI ptr
    mov     eax, [r12 + MBI_FLAGS]
    test    eax, 0x08                   ; mods present?
    jz      .done
    mov     r13d, [r12 + MBI_MODS_COUNT]
    mov     r14d, [r12 + MBI_MODS_ADDR] ; r14 = &mb_module_t[0]
    xor     ebx, ebx                    ; ebx = module index
.mod_lp:
    cmp     rbx, r13
    jae     .done
    mov     rax, rbx
    shl     rax, 4
    lea     rsi, [r14 + rax]            ; rsi = &module[i]
    mov     edi, [rsi + MB_MOD_START]
    mov     edx, [rsi + MB_MOD_END]
    cmp     rdx, rdi
    jbe     .next                       ; empty module
    cmp     dword [rdi], ASMBIN_MAGIC_BYTES
    je      .next                       ; the model (or a fragment of it)
    cmp     dword [rdi], ELF_MAGIC
    jne     .next                       ; not an ELF payload
    ; Plausibility: ELF64, little-endian, x86-64, has program headers
    cmp     byte [rdi + 4], 2
    jne     .next
    cmp     byte [rdi + 5], 1
    jne     .next
    cmp     word [rdi + 18], 0x3E
    jne     .next
    cmp     word [rdi + 56], 0          ; e_phnum
    je      .next
    cmp     word [rdi + 56], 64
    ja      .next
    cmp     dword [rel g_helper_count], MAX_HELPERS
    jae     .next
    call    register_helper             ; rsi = &module, rdi = start, rdx = end
.next:
    inc     rbx
    jmp     .mod_lp
.done:
    ; Summary line: "[helpers] N Rust helper(s) registered"
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_helpers_pre]
    call    write_cstr
    mov     edi, 1
    mov     esi, [rel g_helper_count]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_helpers_post]
    call    write_cstr
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; register_helper(rsi=&mb_module, rdi=start, rdx=end) — append to registry.
; Name comes from the module string (GRUB passes the text after the file
; path on the `module` line); falls back to "helper<i>".
register_helper:
    push    rbx
    push    r12
    mov     eax, [rel g_helper_count]
    mov     rbx, rax
    shl     rax, 6                      ; entry = idx * 64
    lea     r12, [rel g_helpers]
    add     r12, rax                    ; r12 = &entry
    mov     [r12 + 32], rdi
    mov     [r12 + 40], rdx
    mov     qword [r12 + 48], 0
    mov     qword [r12 + 56], 0
    ; Clear name field
    xor     eax, eax
    mov     [r12], rax
    mov     [r12 + 8], rax
    mov     [r12 + 16], rax
    mov     [r12 + 24], rax
    ; Copy module string (up to 31 chars, stop at NUL or space)
    mov     esi, [rsi + MB_MOD_STRING]
    test    esi, esi
    jz      .synth
    cmp     byte [rsi], 0
    je      .synth
    xor     ecx, ecx
.copy_lp:
    cmp     ecx, 31
    jae     .copied
    movzx   eax, byte [rsi + rcx]
    test    al, al
    jz      .copied
    cmp     al, ' '
    je      .copied
    mov     [r12 + rcx], al
    inc     rcx
    jmp     .copy_lp
.copied:
    test    ecx, ecx
    jnz     .bump
.synth:
    ; "helper" + digit(idx)
    lea     rax, [rel str_helper_word]
    mov     rax, [rax]
    mov     [r12], rax                  ; 8 bytes: "helper\0\0" (word is 6+NULs)
    mov     eax, ebx
    add     al, '0'
    mov     [r12 + 6], al
    mov     byte [r12 + 7], 0
.bump:
    inc     dword [rel g_helper_count]
    pop     r12
    pop     rbx
    ret

; ============================================================================
; int helper_repl_dispatch(const char *line in rdi) -> eax = 1 if handled
; Handles "/helpers" and "/run <name> [args...]" (and bare "/run").
; ============================================================================
helper_repl_dispatch:
    push    rbx
    push    r12
    mov     r12, rdi                    ; r12 = line
    lea     rsi, [rel cmd_helpers]
    call    str_eq
    test    eax, eax
    jnz     .do_list
    mov     rdi, r12
    lea     rsi, [rel cmd_run]
    call    str_eq
    test    eax, eax
    jnz     .do_usage
    ; Prefix "/run " ?
    mov     rdi, r12
    lea     rsi, [rel cmd_run_sp]
    call    starts_with
    test    eax, eax
    jnz     .do_run
    xor     eax, eax
    pop     r12
    pop     rbx
    ret

.do_usage:
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_run_usage]
    call    write_cstr
    mov     eax, 1
    pop     r12
    pop     rbx
    ret

.do_list:
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    cmp     dword [rel g_helper_count], 0
    jne     .list_some
    mov     edi, 1
    lea     rsi, [rel msg_no_helpers]
    call    write_cstr
    mov     eax, 1
    pop     r12
    pop     rbx
    ret
.list_some:
    mov     edi, 1
    lea     rsi, [rel msg_helpers_hdr]
    call    write_cstr
    xor     ebx, ebx
.list_lp:
    cmp     ebx, [rel g_helper_count]
    jae     .list_done
    mov     eax, ebx
    shl     rax, 6
    lea     rsi, [rel g_helpers]
    add     rsi, rax                    ; rsi = &entry
    push    rsi
    mov     edi, 1
    lea     rsi, [rel msg_two_spaces]
    call    write_cstr
    pop     rsi
    push    rsi
    lea     rdi, [rsi]
    call    console_write_cstr          ; name (NUL-terminated field)
    mov     edi, 1
    lea     rsi, [rel msg_size_pre]
    call    write_cstr
    pop     rsi
    mov     rax, [rsi + 40]
    sub     rax, [rsi + 32]
    mov     edi, 1
    mov     rsi, rax
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_bytes_nl]
    call    write_cstr
    inc     ebx
    jmp     .list_lp
.list_done:
    mov     eax, 1
    pop     r12
    pop     rbx
    ret

.do_run:
    ; Name = line+5 .. first space or NUL; args = rest after spaces.
    lea     rbx, [r12 + 5]              ; rbx = name ptr
    xor     ecx, ecx                    ; name length
.name_lp:
    movzx   eax, byte [rbx + rcx]
    test    al, al
    jz      .name_end
    cmp     al, ' '
    je      .name_end
    inc     rcx
    jmp     .name_lp
.name_end:
    ; Find helper by name (rcx = length)
    xor     edx, edx                    ; idx
.find_lp:
    cmp     edx, [rel g_helper_count]
    jae     .not_found
    mov     eax, edx
    shl     rax, 6
    lea     rsi, [rel g_helpers]
    add     rsi, rax                    ; rsi = &entry (name at +0)
    push    rdx
    push    rcx
    mov     rdi, rsi
    mov     rsi, rbx
    mov     rdx, rcx
    call    name_eq_n                   ; (entry_name, name, len)
    pop     rcx
    pop     rdx
    test    eax, eax
    jnz     .found
    inc     edx
    jmp     .find_lp
.found:
    ; args = name + len, skip spaces (points at NUL if none)
    lea     rsi, [rbx + rcx]
.skip_sp:
    cmp     byte [rsi], ' '
    jne     .args_ok
    inc     rsi
    jmp     .skip_sp
.args_ok:
    ; edx = helper index, rsi = args
    mov     edi, edx
    call    helper_run
    mov     eax, 1
    pop     r12
    pop     rbx
    ret
.not_found:
    mov     dil, VGA_ATTR_RED
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_no_such_pre]
    call    write_cstr
    ; print the name (length rcx at rbx)
    mov     rdi, rbx
    mov     rsi, rcx
    call    console_write
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr
    mov     dil, VGA_ATTR_GREY
    call    vga_set_color
    mov     eax, 1
    pop     r12
    pop     rbx
    ret

; starts_with(rdi=str, rsi=prefix) -> eax 1/0
starts_with:
.lp:
    movzx   eax, byte [rsi]
    test    al, al
    jz      .yes
    cmp     al, [rdi]
    jne     .no
    inc     rdi
    inc     rsi
    jmp     .lp
.yes:
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; name_eq_n(rdi=entry_name NUL-term, rsi=name, rdx=len) -> eax 1/0
name_eq_n:
    xor     ecx, ecx
.lp:
    cmp     rcx, rdx
    jae     .end
    movzx   eax, byte [rdi + rcx]
    cmp     al, [rsi + rcx]
    jne     .no
    inc     rcx
    jmp     .lp
.end:
    cmp     byte [rdi + rcx], 0         ; entry name must end exactly here
    jne     .no
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; ============================================================================
; void helper_run(uint32 idx in edi, const char *args in rsi)
; Loads (first time) and executes the helper; prints the exit line.
; ============================================================================
helper_run:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     ebx, edi                    ; idx
    mov     r12, rsi                    ; args
    mov     eax, ebx
    shl     rax, 6
    lea     r13, [rel g_helpers]
    add     r13, rax                    ; r13 = &entry
    cmp     qword [r13 + 56], 0
    jne     .loaded
    mov     rdi, r13
    call    helper_load                 ; -> rax = entry or 0
    test    rax, rax
    jz      .run_ret
.loaded:
    ; Allocate the helper stack once (cached)
    cmp     qword [rel g_helper_stack_top], 0
    jne     .have_stack
    mov     edi, HELPER_STACK_SIZE
    call    sys_mmap_anon
    cmp     rax, -1
    je      .stack_fail
    add     rax, HELPER_STACK_SIZE
    and     rax, -16
    mov     [rel g_helper_stack_top], rax
.have_stack:
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_running_pre]
    call    write_cstr
    mov     rdi, r13
    call    console_write_cstr          ; name
    mov     edi, 1
    lea     rsi, [rel msg_running_post]
    call    write_cstr

    ; Call entry(abi, args) on the dedicated stack.
    mov     rax, [r13 + 56]             ; entry
    lea     rdi, [rel helper_abi_table]
    mov     rsi, r12                    ; args
    mov     rcx, rsp                    ; rcx = kernel rsp (saved on helper stack)
    mov     rsp, [rel g_helper_stack_top]
    push    rcx                         ; save old rsp
    push    rcx                         ; pad: keep rsp 16B-aligned at `call`
    call    rax
    ; eax = exit code. Restore the kernel stack:
    movsxd  rax, eax
    add     rsp, 8                      ; drop pad
    pop     rsp                         ; rsp = saved kernel rsp
    push    rax                         ; keep exit code on the kernel stack
    push    r13                         ; keep &entry across console calls

    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_exited_pre]
    call    write_cstr
    pop     rdi                         ; &entry (name at +0)
    call    console_write_cstr
    mov     edi, 1
    lea     rsi, [rel msg_exited_mid]
    call    write_cstr
    mov     edi, 1
    mov     rsi, [rsp]                  ; signed exit code
    call    write_i64
    pop     rax                         ; discard saved exit code
    mov     edi, 1
    lea     rsi, [rel msg_exited_post]
    call    write_cstr
    mov     dil, VGA_ATTR_GREY
    call    vga_set_color
.run_ret:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
.stack_fail:
    mov     dil, VGA_ATTR_RED
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_stack_fail]
    call    write_cstr
    jmp     .run_ret

; write_i64(edi=fd ignored, rsi=signed value)
write_i64:
    test    rsi, rsi
    jns     .pos
    push    rsi
    mov     edi, 1
    lea     rsi, [rel msg_minus]
    call    write_cstr
    pop     rsi
    neg     rsi
.pos:
    mov     edi, 1
    call    write_u64
    ret

; ============================================================================
; uint64 helper_load(entry* in rdi) -> entry addr or 0 (error printed)
; Parses the ELF at [entry+32], copies PT_LOADs into arena memory and
; applies R_X86_64_RELATIVE / RELR relocations (static-PIE helpers).
; ============================================================================
helper_load:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12, rdi                    ; r12 = &entry
    mov     rbx, [r12 + 32]             ; rbx = ELF file base (module memory)
    mov     r13, [r12 + 40]
    sub     r13, rbx                    ; r13 = file size
    ; Header sanity (magic/class/machine already checked at registration)
    cmp     dword [rbx], ELF_MAGIC
    jne     .err_badelf
    mov     ax, [rbx + 16]              ; e_type
    cmp     ax, 3                       ; ET_DYN
    je      .type_ok
    cmp     ax, 2                       ; ET_EXEC (bias 0, links into free RAM)
    jne     .err_badelf
.type_ok:
    mov     [rel ld_etype], ax
    mov     rax, [rbx + 32]
    mov     [rel ld_phoff], rax
    movzx   eax, word [rbx + 54]
    mov     [rel ld_phentsize], rax
    movzx   eax, word [rbx + 56]
    mov     [rel ld_phnum], rax
    mov     rax, [rbx + 24]
    mov     [rel ld_entry], rax

    ; Pass 1: PT_LOAD span [min_vaddr, max_vaddr_end)
    mov     qword [rel ld_minva], -1
    mov     qword [rel ld_maxva], 0
    xor     r14d, r14d                  ; ph index
.p1_lp:
    cmp     r14, [rel ld_phnum]
    jae     .p1_done
    call    phdr_ptr                    ; -> rax = &phdr[i]
    cmp     dword [rax], 1              ; PT_LOAD
    jne     .p1_next
    mov     rcx, [rax + 16]             ; p_vaddr
    cmp     rcx, [rel ld_minva]
    jae     .p1_hi
    mov     [rel ld_minva], rcx
.p1_hi:
    mov     rdx, [rax + 40]             ; p_memsz
    add     rdx, rcx
    cmp     rdx, [rel ld_maxva]
    jbe     .p1_next
    mov     [rel ld_maxva], rdx
.p1_next:
    inc     r14
    jmp     .p1_lp
.p1_done:
    cmp     qword [rel ld_maxva], 0
    je      .err_badelf
    test    qword [rel ld_minva], 0xFFF ; min vaddr must be page-aligned
    jnz     .err_badelf

    ; Allocate span + one page of alignment slack from the arena
    mov     rdi, [rel ld_maxva]
    sub     rdi, [rel ld_minva]
    add     rdi, 0x1000
    mov     [rel ld_span], rdi
    cmp     word [rel ld_etype], 2
    je      .exec_bias
    call    sys_mmap_anon
    cmp     rax, -1
    je      .err_oom
    add     rax, 0xFFF
    and     rax, -0x1000                ; aligned alloc base
    sub     rax, [rel ld_minva]         ; bias B: runtime(V) = B + V
    mov     [rel ld_bias], rax
    jmp     .copy
.exec_bias:
    mov     qword [rel ld_bias], 0
.copy:
    ; Pass 2: copy PT_LOAD file bytes (bss tail is pre-zeroed arena / for
    ; ET_EXEC we must zero it explicitly — our shipped helpers are DYN;
    ; ET_EXEC bss zeroing is done too, cheaply, below.)
    xor     r14d, r14d
.p2_lp:
    cmp     r14, [rel ld_phnum]
    jae     .p2_done
    call    phdr_ptr
    cmp     dword [rax], 1
    jne     .p2_next
    mov     rsi, [rax + 8]              ; p_offset
    add     rsi, rbx                    ; src = file + offset
    mov     rdi, [rax + 16]
    add     rdi, [rel ld_bias]          ; dst = B + vaddr
    mov     rcx, [rax + 32]             ; p_filesz
    push    rax
    push    rcx
    push    rdi
    rep     movsb
    pop     rdi
    pop     rcx
    pop     rax
    ; zero [dst+filesz, dst+memsz)
    mov     rdx, [rax + 40]
    sub     rdx, rcx                    ; memsz - filesz
    jz      .p2_next
    lea     rdi, [rdi + rcx]
    mov     rcx, rdx
    xor     eax, eax
    rep     stosb
.p2_next:
    inc     r14
    jmp     .p2_lp
.p2_done:
    ; Find PT_DYNAMIC
    mov     qword [rel ld_rela], 0
    mov     qword [rel ld_relasz], 0
    mov     qword [rel ld_relr], 0
    mov     qword [rel ld_relrsz], 0
    xor     r14d, r14d
.pd_lp:
    cmp     r14, [rel ld_phnum]
    jae     .pd_done
    call    phdr_ptr
    cmp     dword [rax], 2              ; PT_DYNAMIC
    jne     .pd_next
    mov     r15, [rax + 16]
    add     r15, [rel ld_bias]          ; r15 = &dynamic[0] at runtime
.dyn_lp:
    mov     rax, [r15]                  ; d_tag
    test    rax, rax
    jz      .pd_done
    cmp     rax, 1                      ; DT_NEEDED
    je      .err_needed
    cmp     rax, 7                      ; DT_RELA
    je      .set_rela
    cmp     rax, 8                      ; DT_RELASZ
    je      .set_relasz
    cmp     rax, 0x6FFFE000             ; DT_RELR
    je      .set_relr
    cmp     rax, 0x6FFFE001             ; DT_RELRSZ
    je      .set_relrsz
    jmp     .dyn_next
.set_rela:
    mov     rax, [r15 + 8]
    mov     [rel ld_rela], rax
    jmp     .dyn_next
.set_relasz:
    mov     rax, [r15 + 8]
    mov     [rel ld_relasz], rax
    jmp     .dyn_next
.set_relr:
    mov     rax, [r15 + 8]
    mov     [rel ld_relr], rax
    jmp     .dyn_next
.set_relrsz:
    mov     rax, [r15 + 8]
    mov     [rel ld_relrsz], rax
.dyn_next:
    add     r15, 16
    jmp     .dyn_lp
.pd_next:
    inc     r14
    jmp     .pd_lp
.pd_done:
    ; Apply RELA relocations (only R_X86_64_RELATIVE = 8 supported)
    cmp     qword [rel ld_rela], 0
    je      .relr
    mov     r14, [rel ld_rela]
    add     r14, [rel ld_bias]          ; cur entry (runtime addr)
    mov     r15, [rel ld_relasz]
    add     r15, r14                    ; end
.rela_lp:
    cmp     r14, r15
    jae     .relr
    mov     eax, [r14 + 8]              ; r_info low dword = type
    cmp     eax, 8
    jne     .err_reloc
    mov     rax, [r14]                  ; r_offset (linked vaddr)
    add     rax, [rel ld_bias]
    mov     rcx, [r14 + 16]             ; r_addend
    add     rcx, [rel ld_bias]
    mov     [rax], rcx
    add     r14, 24
    jmp     .rela_lp
.relr:
    ; Apply RELR relocations: *(B + addr) += B
    cmp     qword [rel ld_relr], 0
    je      .finish
    mov     r14, [rel ld_relr]
    add     r14, [rel ld_bias]
    mov     r15, [rel ld_relrsz]
    add     r15, r14
    xor     r13d, r13d                  ; r13 = current base address (linked)
.relr_lp:
    cmp     r14, r15
    jae     .finish
    mov     rax, [r14]
    add     r14, 8
    test    al, 1
    jnz     .relr_bitmap
    ; single address entry
    mov     r13, rax
    mov     rcx, rax
    add     rcx, [rel ld_bias]
    mov     rdx, [rcx]
    add     rdx, [rel ld_bias]
    mov     [rcx], rdx
    add     r13, 8
    jmp     .relr_lp
.relr_bitmap:
    ; bitmap entry: bits 1..63 map to consecutive slots from r13
    mov     rcx, rax
    shr     rcx, 1                      ; 63 bits in rcx bits 0..62
    xor     edx, edx                    ; bit index
.relr_bit_lp:
    cmp     edx, 63
    jae     .relr_bit_done
    bt      rcx, rdx
    jnc     .relr_bit_next
    mov     rax, r13
    mov     r8, rdx
    shl     r8, 3
    add     rax, r8
    add     rax, [rel ld_bias]
    mov     r9, [rax]
    add     r9, [rel ld_bias]
    mov     [rax], r9
.relr_bit_next:
    inc     edx
    jmp     .relr_bit_lp
.relr_bit_done:
    add     r13, 63 * 8
    jmp     .relr_lp
.finish:
    mov     rax, [rel ld_entry]
    add     rax, [rel ld_bias]
    mov     [r12 + 56], rax             ; entry
    mov     rcx, [rel ld_bias]
    mov     [r12 + 48], rcx
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

.err_badelf:
    lea     rdi, [rel msg_err_badelf]
    jmp     .err_print
.err_oom:
    lea     rdi, [rel msg_err_oom]
    jmp     .err_print
.err_needed:
    lea     rdi, [rel msg_err_needed]
    jmp     .err_print
.err_reloc:
    lea     rdi, [rel msg_err_reloc]
.err_print:
    push    rdi
    mov     dil, VGA_ATTR_RED
    call    vga_set_color
    pop     rdi
    call    console_write_cstr
    xor     eax, eax
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; phdr_ptr(r14 = index) -> rax = &phdr (file memory). Clobbers rax only.
phdr_ptr:
    mov     rax, r14
    imul    rax, [rel ld_phentsize]
    add     rax, [rel ld_phoff]
    add     rax, rbx
    ret

; ============================================================================
; Helper ABI v1 thunks (kernel side of the function table)
; ============================================================================
abi_puts:                               ; fn(const char *s)
    jmp     console_write_cstr

abi_write:                              ; fn(const char *buf, u64 len) -> u64
    push    rsi
    call    console_write
    pop     rax                         ; return len written (= input len)
    ret

abi_now_ns:
    jmp     timer_ns

abi_alloc:                              ; fn(u64 size) -> ptr or 0
    call    sys_mmap_anon
    cmp     rax, -1
    jne     .ok
    xor     eax, eax
.ok:
    ret

; ============================================================================
; Data
; ============================================================================
section .data
align 8
global helper_abi_table
helper_abi_table:
    dq 1                                ; abi_version
    dq abi_puts
    dq abi_write
    dq abi_now_ns
    dq abi_alloc
    dq net_get_info
    dq net_dhcp_ensure
    dq net_udp_sendto
    dq net_udp_recvfrom
    dq net_ping

section .rodata
msg_helpers_pre:  db "[helpers] ", 0
msg_helpers_post: db " Rust helper(s) registered (see /helpers)", 10, 0
msg_helpers_hdr:  db "[helpers] registered Rust helpers:", 10, 0
msg_no_helpers:   db "[helpers] none registered (no ELF modules on the ISO)", 10, 0
msg_two_spaces:   db "  ", 0
msg_size_pre:     db " (", 0
msg_bytes_nl:     db " bytes)", 10, 0
msg_run_usage:    db "[helpers] usage: /run <name> [args...]  (list: /helpers)", 10, 0
msg_no_such_pre:  db "[helpers] no such helper: ", 0
msg_running_pre:  db "[helper] running ", 0
msg_running_post: db " ...", 10, 0
msg_exited_pre:   db "[helper] ", 0
msg_exited_mid:   db " exited (", 0
msg_exited_post:  db ")", 10, 0
msg_minus:        db "-", 0
msg_nl:           db 10, 0
msg_stack_fail:   db "[helper] could not allocate helper stack", 10, 0
msg_err_badelf:   db "[helper] load failed: bad or unsupported ELF layout", 10, 0
msg_err_oom:      db "[helper] load failed: arena out of memory", 10, 0
msg_err_needed:   db "[helper] load failed: DT_NEEDED present (helpers must be fully static)", 10, 0
msg_err_reloc:    db "[helper] load failed: unsupported relocation type (only RELATIVE/RELR)", 10, 0
cmd_helpers:      db "/helpers", 0
cmd_run:          db "/run", 0
cmd_run_sp:       db "/run ", 0
str_helper_word:  db "helper", 0, 0

section .bss
alignb 8
g_helper_count:   resd 1
g_helpers:        resb MAX_HELPERS * 64
g_helper_stack_top: resq 1
ld_etype:         resw 1
ld_phoff:         resq 1
ld_phentsize:     resq 1
ld_phnum:         resq 1
ld_entry:         resq 1
ld_minva:         resq 1
ld_maxva:         resq 1
ld_span:          resq 1
ld_bias:          resq 1
ld_rela:          resq 1
ld_relasz:        resq 1
ld_relr:          resq 1
ld_relrsz:        resq 1
