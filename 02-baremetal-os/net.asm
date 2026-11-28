; ============================================================================
; os/net.asm — PCI enumeration, Intel e1000 driver, and a polling
; Ethernet / ARP / IPv4 / ICMP / UDP / DHCP / TCP-client stack
; (kai/x395-net, see NET-DESIGN.md)
;
; The stack is NIC-agnostic above the driver hooks (drv_send / drv_poll_rx
; are e1000 today; a future Wi-Fi driver only has to present Ethernet
; frames). Everything is polled — the kernel takes no NIC interrupts.
; All waits are deadline loops on net_timer_ns() (PIT ch2, see below)
; that keep pumping net_poll(). Deadlines live in memory, never in rcx.
;
; REPL commands handled here: /net, /dhcp, /ping <ip>, /tcp <ip> <port>,
; /pci, /wifi (the last one lives in wifi.asm, dispatched from here).
; Helper ABI v1 network thunks (net_get_info, net_dhcp_ensure,
; net_udp_sendto, net_udp_recvfrom, net_ping) are also here.
; ============================================================================

bits 64
default rel

%include "os_constants.inc"

extern console_write
extern console_write_cstr
extern vga_set_color
extern sys_mmap_anon
extern timer_ns
extern pit_delay_us
extern str_len
extern str_eq
extern write_cstr
extern write_u64
extern write_hex64_raw
extern wifi_cmd_status

section .text

global net_init
global net_repl_dispatch
global net_get_info
global net_dhcp_ensure
global net_udp_sendto
global net_udp_recvfrom
global net_ping
global pci_dev_count
global pci_dev_table
global pci_read32
global pci_write32
global print_hex

; ---------------------------------------------------------------------------
; Constants
; ---------------------------------------------------------------------------
%define PCI_CONFIG_ADDR     0xCF8
%define PCI_CONFIG_DATA     0xCFC
%define MAX_PCI_DEVS        48
; PCI device table entry (32 bytes):
;   +0  bus u8, dev u8, fn u8, class u8 (base class)
;   +4  subclass u8, progif u8, vendor u16
;   +8  device u16, _pad u16, bar0 u32
;   +16 header_type u8, ... (rest zero)

%define E1000_CTRL          0x0000
%define E1000_STATUS        0x0008
%define E1000_EERD          0x0014
%define E1000_IMC           0x00D8
%define E1000_ICR           0x00C0
%define E1000_RCTL          0x0100
%define E1000_TCTL          0x0400
%define E1000_TIPG          0x0410
%define E1000_RDBAL         0x2800
%define E1000_RDBAH         0x2804
%define E1000_RDLEN         0x2808
%define E1000_RDH           0x2810
%define E1000_RDT           0x2818
%define E1000_TDBAL         0x3800
%define E1000_TDBAH         0x3804
%define E1000_TDLEN         0x3808
%define E1000_TDH           0x3810
%define E1000_TDT           0x3818
%define E1000_MTA           0x5200
%define E1000_RAL0          0x5400
%define E1000_RAH0          0x5404

%define NRX                 128
%define NTX                 128
%define RX_BUF_SIZE         2048
%define ETH_HDR             14
%define PKT_BUF_SIZE        1600

; ============================================================================
; PCI config space access
; pci_read32(edi=bus, esi=dev, edx=fn, ecx=offset) -> eax
; ============================================================================
pci_read32:
    mov     eax, 0x80000000
    shl     edi, 16
    or      eax, edi
    shl     esi, 11
    or      eax, esi
    shl     edx, 8
    or      eax, edx
    and     ecx, 0xFC
    or      eax, ecx
    mov     dx, PCI_CONFIG_ADDR
    out     dx, eax
    mov     dx, PCI_CONFIG_DATA
    in      eax, dx
    ret

; pci_write32(edi=bus, esi=dev, edx=fn, ecx=offset, r8d=value)
pci_write32:
    mov     eax, 0x80000000
    shl     edi, 16
    or      eax, edi
    shl     esi, 11
    or      eax, esi
    shl     edx, 8
    or      eax, edx
    and     ecx, 0xFC
    or      eax, ecx
    mov     dx, PCI_CONFIG_ADDR
    out     dx, eax
    mov     eax, r8d
    mov     dx, PCI_CONFIG_DATA
    out     dx, eax
    ret

; ============================================================================
; void pci_scan(void) — enumerate buses (bus 0 + PCI-PCI bridge secondaries)
; into pci_dev_table. Fills [pci_dev_count].
; ============================================================================
pci_scan:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     dword [rel pci_dev_count], 0
    ; bus worklist: bss array scan_buses[64], count scan_nbuses
    mov     byte [rel scan_buses], 0
    mov     dword [rel scan_nbuses], 1
    mov     dword [rel scan_bidx], 0
.bus_lp:
    mov     eax, [rel scan_bidx]
    cmp     eax, [rel scan_nbuses]
    jae     .done
    lea     rcx, [rel scan_buses]
    movzx   r12d, byte [rcx + rax]      ; r12d = bus
    inc     dword [rel scan_bidx]
    xor     r13d, r13d                  ; dev 0..31
.dev_lp:
    cmp     r13d, 32
    jae     .bus_lp
    xor     r14d, r14d                  ; fn (extended below if multifunction)
.fn_lp:
    cmp     r14d, 8
    jae     .dev_next
    mov     edi, r12d
    mov     esi, r13d
    mov     edx, r14d
    xor     ecx, ecx
    call    pci_read32                  ; vendor|device
    mov     r15d, eax
    cmp     ax, 0xFFFF
    je      .fn_next                    ; absent
    ; Record device
    cmp     dword [rel pci_dev_count], MAX_PCI_DEVS
    jae     .fn_next
    mov     edi, r12d
    mov     esi, r13d
    mov     edx, r14d
    mov     ecx, 8
    call    pci_read32                  ; class code + revision
    mov     ebx, eax                    ; ebx = class dword (class at bits 24+)
    mov     edi, r12d
    mov     esi, r13d
    mov     edx, r14d
    mov     ecx, 0x0C
    call    pci_read32                  ; header type at bits 16..23
    shr     eax, 16
    mov     [rel pci_tmp_hdr], al
    mov     edi, r12d
    mov     esi, r13d
    mov     edx, r14d
    mov     ecx, 0x10
    call    pci_read32                  ; BAR0
    mov     ecx, eax                    ; ecx = BAR0
    ; entry = table + count*32
    mov     edx, [rel pci_dev_count]
    shl     rdx, 5
    lea     rdi, [rel pci_dev_table]
    add     rdi, rdx
    mov     [rdi + 0], r12b             ; bus
    mov     [rdi + 1], r13b             ; dev
    mov     [rdi + 2], r14b             ; fn
    mov     eax, ebx
    shr     eax, 24
    mov     [rdi + 3], al               ; base class
    mov     eax, ebx
    shr     eax, 16
    mov     [rdi + 4], al               ; subclass
    mov     eax, ebx
    shr     eax, 8
    mov     [rdi + 5], al               ; prog-if
    mov     [rdi + 6], r15w             ; vendor
    mov     eax, r15d
    shr     eax, 16
    mov     [rdi + 8], ax               ; device
    mov     [rdi + 12], ecx             ; BAR0 raw
    mov     al, [rel pci_tmp_hdr]
    mov     [rdi + 16], al              ; header type
    inc     dword [rel pci_dev_count]
    ; PCI-PCI bridge? class 06 / subclass 04 -> enqueue secondary bus
    cmp     byte [rdi + 3], 0x06
    jne     .not_bridge
    cmp     byte [rdi + 4], 0x04
    jne     .not_bridge
    mov     edi, r12d
    mov     esi, r13d
    mov     edx, r14d
    mov     ecx, 0x18
    call    pci_read32                  ; bus numbers: secondary at bits 8..15
    shr     eax, 8
    and     eax, 0xFF
    test    eax, eax
    jz      .not_bridge
    cmp     dword [rel scan_nbuses], 64
    jae     .not_bridge
    lea     rcx, [rel scan_buses]
    mov     edx, [rel scan_nbuses]
    mov     [rcx + rdx], al
    inc     dword [rel scan_nbuses]
.not_bridge:
.fn_next:
    ; If fn == 0, decide whether to scan functions 1..7 (multifunction
    ; bit 7 of header type at config 0x0C bits 16..23).
    test    r14d, r14d
    jnz     .fn_inc
    mov     edi, r12d
    mov     esi, r13d
    xor     edx, edx
    mov     ecx, 0x0C
    call    pci_read32
    test    eax, 0x00800000             ; multifunction bit
    jz      .dev_next
.fn_inc:
    inc     r14d
    jmp     .fn_lp
.dev_next:
    inc     r13d
    jmp     .dev_lp
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ============================================================================
; e1000 register helpers: mmio base in [e1000_base]
; e1000_rd(edi=offset) -> eax ; e1000_wr(edi=offset, esi=value)
; ============================================================================
e1000_rd:
    mov     rax, [rel e1000_base]
    mov     eax, [rax + rdi]
    ret

e1000_wr:
    mov     rax, [rel e1000_base]
    mov     [rax + rdi], esi
    ret

; ============================================================================
; int e1000_init(entry* in rdi) -> eax 0 ok / -1 fail
; entry = pci_dev_table record for the NIC.
; ============================================================================
e1000_init:
    push    rbx
    push    r12
    mov     rbx, rdi
    ; Enable MMIO + bus mastering (PCI command reg, offset 0x04)
    movzx   edi, byte [rbx + 0]
    movzx   esi, byte [rbx + 1]
    movzx   edx, byte [rbx + 2]
    mov     ecx, 0x04
    call    pci_read32
    or      eax, 0x06                   ; MEM + BUSMASTER
    mov     r8d, eax
    movzx   edi, byte [rbx + 0]
    movzx   esi, byte [rbx + 1]
    movzx   edx, byte [rbx + 2]
    mov     ecx, 0x04
    call    pci_write32
    ; BAR0 (MMIO, 32-bit on QEMU 82540EM)
    mov     eax, [rbx + 12]
    and     eax, 0xFFFFFFF0
    mov     [rel e1000_base], rax
    test    rax, rax
    jz      .fail
    ; Mask all interrupts (we poll)
    mov     edi, E1000_IMC
    mov     esi, 0xFFFFFFFF
    call    e1000_wr
    ; Software reset
    mov     edi, E1000_CTRL
    call    e1000_rd
    or      eax, 0x04000000             ; RST
    mov     edi, E1000_CTRL
    mov     esi, eax
    call    e1000_wr
    mov     edi, 1000                   ; ~1 ms settle
    call    pit_delay_us
    mov     ecx, 1000                   ; wait for RST to self-clear
.rst_lp:
    mov     edi, E1000_CTRL
    call    e1000_rd
    test    eax, 0x04000000
    jz      .rst_done
    mov     edi, 10
    call    pit_delay_us
    dec     ecx
    jnz     .rst_lp
.rst_done:
    mov     edi, E1000_IMC
    mov     esi, 0xFFFFFFFF
    call    e1000_wr
    mov     edi, E1000_ICR
    call    e1000_rd                    ; clear pending
    ; Link up, full duplex
    mov     edi, E1000_CTRL
    call    e1000_rd
    or      eax, 0x00000041             ; SLU | FD
    and     eax, 0xFFFFFFEF             ; clear LRST? (bit 4 not used on 82540)
    mov     edi, E1000_CTRL
    mov     esi, eax
    call    e1000_wr
    ; Zero the multicast table array (128 dwords)
    xor     ebx, ebx
.mta_lp:
    cmp     ebx, 128
    jae     .mta_done
    mov     edi, ebx
    shl     edi, 2
    add     edi, E1000_MTA
    xor     esi, esi
    call    e1000_wr
    inc     ebx
    jmp     .mta_lp
.mta_done:
    ; MAC from RAL0/RAH0 (QEMU programs it); EEPROM fallback if invalid
    mov     edi, E1000_RAL0
    call    e1000_rd
    mov     [rel our_mac + 0], eax
    mov     edi, E1000_RAH0
    call    e1000_rd
    mov     [rel our_mac + 4], ax
    test    eax, 0x80000000             ; AV bit
    jnz     .mac_ok
    call    e1000_eeprom_mac
.mac_ok:
    ; --- Allocate rings + buffers ---
    mov     edi, NRX * 16
    call    sys_mmap_anon
    cmp     rax, -1
    je      .fail
    mov     [rel rx_ring], rax
    mov     edi, NTX * 16
    call    sys_mmap_anon
    cmp     rax, -1
    je      .fail
    mov     [rel tx_ring], rax
    mov     edi, NRX * RX_BUF_SIZE
    call    sys_mmap_anon
    cmp     rax, -1
    je      .fail
    mov     [rel rx_bufs], rax
    mov     edi, RX_BUF_SIZE
    call    sys_mmap_anon
    cmp     rax, -1
    je      .fail
    mov     [rel tx_buf], rax
    ; Fill RX descriptors (16-byte stride): addr = rx_bufs + i*2048
    xor     ecx, ecx
.rx_fill:
    cmp     ecx, NRX
    jae     .rx_done
    mov     rax, rcx
    shl     rax, 4                      ; desc offset = i*16
    add     rax, [rel rx_ring]
    mov     rdx, [rel rx_bufs]
    mov     r8, rcx
    imul    r8, r8, RX_BUF_SIZE
    add     rdx, r8
    mov     [rax], rdx                  ; buffer phys addr
    mov     qword [rax + 8], 0          ; length/status cleared
    inc     ecx
    jmp     .rx_fill
.rx_done:
    mov     dword [rel rx_next], 0
    ; Program RX ring registers
    mov     edi, E1000_RDBAL
    mov     rsi, [rel rx_ring]
    call    e1000_wr
    mov     edi, E1000_RDBAH
    mov     rsi, [rel rx_ring]
    shr     rsi, 32
    call    e1000_wr
    mov     edi, E1000_RDLEN
    mov     esi, NRX * 16
    call    e1000_wr
    mov     edi, E1000_RDH
    xor     esi, esi
    call    e1000_wr
    mov     edi, E1000_RDT
    mov     esi, NRX - 1
    call    e1000_wr
    ; TX ring registers
    mov     edi, E1000_TDBAL
    mov     rsi, [rel tx_ring]
    call    e1000_wr
    mov     edi, E1000_TDBAH
    mov     rsi, [rel tx_ring]
    shr     rsi, 32
    call    e1000_wr
    mov     edi, E1000_TDLEN
    mov     esi, NTX * 16
    call    e1000_wr
    mov     edi, E1000_TDH
    xor     esi, esi
    call    e1000_wr
    mov     edi, E1000_TDT
    xor     esi, esi
    call    e1000_wr
    mov     dword [rel tx_next], 0
    ; TIPG (10/10/10) and TCTL (EN | PSP | CT=15 | COLD=0x40)
    mov     edi, E1000_TIPG
    mov     esi, 0x00A0280A
    call    e1000_wr
    mov     edi, E1000_TCTL
    mov     esi, 0x000400FA
    call    e1000_wr
    ; RCTL last: EN | UPE | MPE | BAM (promiscuous; we filter in software)
    mov     edi, E1000_RCTL
    mov     esi, 0x0000801A
    call    e1000_wr
    mov     dword [rel nic_present], 1
    xor     eax, eax
    pop     r12
    pop     rbx
    ret
.fail:
    mov     eax, -1
    pop     r12
    pop     rbx
    ret

; e1000_eeprom_mac — read MAC from EEPROM words 0..2 via EERD into our_mac.
e1000_eeprom_mac:
    push    rbx
    push    r12
    xor     ebx, ebx                    ; word index 0..2
.ee_lp:
    cmp     ebx, 3
    jae     .ee_done
    mov     eax, ebx
    shl     eax, 8
    or      eax, 1                      ; START
    mov     edi, E1000_EERD
    mov     esi, eax
    call    e1000_wr
    mov     ecx, 10000
.ee_poll:
    mov     edi, E1000_EERD
    call    e1000_rd
    test    eax, 0x10                   ; DONE
    jnz     .ee_got
    dec     ecx
    jnz     .ee_poll
    jmp     .ee_done                    ; give up; leave whatever RAL had
.ee_got:
    shr     eax, 16                     ; data in bits 16..31
    lea     rcx, [rel our_mac]
    mov     [rcx + rbx*2], ax
    inc     ebx
    jmp     .ee_lp
.ee_done:
    pop     r12
    pop     rbx
    ret

; ============================================================================
; int e1000_send(const void *frame in rdi, uint64 len in rsi) -> eax 0 / -1
; Copies the frame into the single TX buffer and rings the doorbell.
; ============================================================================
e1000_send:
    push    rbx
    push    r12
    mov     rbx, rsi                    ; len
    cmp     rsi, RX_BUF_SIZE
    ja      .fail
    mov     rsi, rdi
    mov     rdi, [rel tx_buf]
    mov     rcx, rbx
    rep     movsb
    ; descriptor at tx_next
    mov     eax, [rel tx_next]
    shl     rax, 4
    add     rax, [rel tx_ring]          ; rax = &desc
    mov     rcx, [rel tx_buf]
    mov     [rax], rcx                  ; addr
    mov     [rax + 8], bx               ; length (u16)
    mov     byte [rax + 11], 0x0B       ; cmd: EOP|IFCS|RS
    mov     byte [rax + 12], 0          ; status = 0 (not done)
    mov     r12, rax                    ; desc ptr
    mov     eax, [rel tx_next]
    inc     eax
    and     eax, NTX - 1
    mov     [rel tx_next], eax
    mov     edi, E1000_TDT
    mov     esi, eax
    call    e1000_wr
    ; Wait for DD on our descriptor (timeout ~50 ms)
    call    net_timer_ns
    mov     rcx, rax
    add     rcx, 50000000               ; deadline
    mov     [rel tx_deadline], rcx      ; own var: e1000_send runs inside
                                        ; other waits (via net_poll replies)
.wait:
    test    byte [r12 + 12], 1          ; DD
    jnz     .ok
    call    net_timer_ns
    cmp     rax, [rel tx_deadline]
    jb      .wait
    mov     eax, -1
    jmp     .out
.ok:
    xor     eax, eax
.out:
    pop     r12
    pop     rbx
    ret
.fail:
    mov     eax, -1
    pop     r12
    pop     rbx
    ret

; ============================================================================
; void net_poll(void) — drain all pending RX descriptors through the stack.
; Called from every wait loop in this file (and net_dhcp_ensure etc.).
; ============================================================================
net_poll:
    cmp     dword [rel nic_present], 0
    je      .ret
    push    rbx
    push    r12
.lp:
    mov     eax, [rel rx_next]
    shl     rax, 4
    add     rax, [rel rx_ring]          ; rax = &desc[rx_next]
    test    byte [rax + 12], 1          ; DD?
    jz      .drained
    movzx   r12d, word [rax + 8]        ; length
    mov     rbx, [rax]                  ; buffer ptr
    ; Process frame [rbx, r12)
    push    rax
    mov     rdi, rbx
    mov     rsi, r12
    call    eth_input
    pop     rax
    ; Hand the descriptor back to hardware (index kept in ebx:
    ; e1000_wr clobbers rax)
    mov     byte [rax + 12], 0
    mov     ebx, [rel rx_next]
    mov     edi, E1000_RDT
    mov     esi, ebx
    call    e1000_wr                    ; RDT = index just consumed
    inc     ebx
    and     ebx, NRX - 1
    mov     [rel rx_next], ebx
    jmp     .lp
.drained:
    pop     r12
    pop     rbx
.ret:
    ret

; ============================================================================
; net_timer_ns() -> rax = nanoseconds (monotonic, CPU-independent)
;
; Why not timer_ns(): net waits were first written on the TSC-based
; timer_ns, and two hazards apply. (1) TSC is per-vCPU state; on an SMP
; kernel a thread that migrates can see the TSC jump, which makes a
; shared device clock the safer reference for waits that must race a
; network peer. (2) Independently of the clock source, all deadlines in
; this file live in MEMORY (wait_deadline / tx_deadline / ur_deadline),
; never in a caller-saved register: an early version kept them in rcx
; across net_poll() calls, which clobbered them and made every wait
; "time out" on the very iteration that delivered the awaited packet
; (DHCP failed deterministically despite valid OFFERs on the wire).
; The PIT is a single device clock shared by all CPUs, so net waits use
; PIT channel 2 programmed once as a free-running rate generator
; (1.193182 MHz, 16-bit wrap ~54.9 ms). Callers must sample at least
; once per wrap; every wait loop in this file polls continuously, so
; that holds. Elapsed totals accumulate in pit2_accum; a >55 ms sampling
; gap between waits only shifts the epoch, never a single wait's delta.
; Clobbers rax/rcx/rdx like timer_ns. NOT safe for concurrent callers;
; net waits run in a single thread context (REPL / helper) at a time.
; ============================================================================
pit2_read:                              ; -> eax = current 16-bit count
    mov     al, 0x80                    ; latch channel 2
    out     0x43, al
    in      al, 0x42
    mov     cl, al
    in      al, 0x42
    mov     ch, al
    movzx   eax, cx
    ret

net_timer_ns:
    cmp     dword [rel pit2_init], 0
    jne     .go
    mov     al, 0x74                    ; ch2, lobyte/hibyte, mode 2, binary
    out     0x43, al
    xor     al, al                      ; reload 0 = 65536
    out     0x42, al
    out     0x42, al
    in      al, 0x61                    ; gate ch2 ON (bit0), speaker OFF (bit1)
    and     al, 0xFC
    or      al, 0x01
    out     0x61, al
    mov     dword [rel pit2_init], 1
    call    pit2_read
    mov     [rel pit2_last], eax
    xor     eax, eax
    ret
.go:
    call    pit2_read                   ; eax = count now
    mov     edx, [rel pit2_last]
    mov     [rel pit2_last], eax
    sub     edx, eax                    ; elapsed ticks (down counter)
    movzx   edx, dx                     ; 16-bit wrap
    add     [rel pit2_accum], rdx
    mov     rax, [rel pit2_accum]
    mov     rcx, 1000000000
    mul     rcx                         ; rdx:rax = ticks * 1e9
    mov     rcx, 1193182
    div     rcx                         ; rax = ns
    ret

; ============================================================================
; Checksum: cksum(rdi=ptr, rsi=len, rdx=seed u32) -> eax folded 16-bit sum
; (NOT inverted). Canonical big-endian semantics: each word is
; (byte[0] << 8) | byte[1], an odd trailing byte is the high half of the
; last word. The seed is a partial sum in the same BE domain (for
; pseudo-headers: (ip>>16) + (ip & 0xFFFF) per address, + proto + len).
; Producers store the checksum as: not eax; xchg al, ah; store ax (LE).
; ============================================================================
cksum:
    mov     esi, esi                    ; length is a 32-bit quantity;
                                        ; ignore caller garbage above it
    mov     rax, rdx                    ; running sum (seed)
    mov     rcx, rsi
    shr     rcx, 1                      ; word count
.wlp:
    test    rcx, rcx
    jz      .tail
    movzx   edx, byte [rdi]
    shl     edx, 8
    movzx   r10d, byte [rdi + 1]
    or      edx, r10d
    add     rax, rdx
    add     rdi, 2
    dec     rcx
    jmp     .wlp
.tail:
    test    esi, 1
    jz      .fold
    movzx   edx, byte [rdi]
    shl     edx, 8
    add     rax, rdx
.fold:
    mov     rdx, rax
    shr     rdx, 16
    and     eax, 0xFFFF
    add     eax, edx                    ; low + high (one carry possible)
    mov     edx, eax
    shr     edx, 16
    and     eax, 0xFFFF
    add     eax, edx
    and     eax, 0xFFFF
    ret

; ============================================================================
; eth_input(rdi=frame, rsi=len)
; ============================================================================
eth_input:
    cmp     rsi, ETH_HDR
    jb      .ret
    movzx   eax, word [rdi + 12]        ; ethertype (BE)
    xchg    al, ah
    cmp     ax, 0x0806
    je      arp_input                   ; tail-call style (rdi/rsi set)
    cmp     ax, 0x0800
    je      ipv4_input
.ret:
    ret

; ============================================================================
; ARP
; arp_cache: 4 entries x 16 bytes: ip u32 @0, mac[6] @4, valid u8 @10
; ============================================================================
arp_input:
    ; rdi=frame, rsi=len; ARP body at frame+14 (28 bytes for Eth/IPv4)
    cmp     rsi, ETH_HDR + 28
    jb      .ret
    lea     r8, [rdi + ETH_HDR]
    cmp     word [r8], 0x0100           ; htype = 1 (BE on wire: 00 01)
    jne     .ret                        ; stored LE word of bytes 00,01 = 0x0100
    cmp     word [r8 + 2], 0x0008       ; ptype = 0x0800 (bytes 08 00)
    jne     .ret
    cmp     byte [r8 + 4], 6
    jne     .ret
    cmp     byte [r8 + 5], 4
    jne     .ret
    movzx   eax, word [r8 + 6]          ; oper
    xchg    al, ah
    cmp     eax, 2                      ; reply
    je      .learn
    cmp     eax, 1                      ; request
    jne     .ret
    ; Request: learn sender, reply if target == our IP
    call    arp_learn                   ; r8 = arp body
    mov     eax, [r8 + 24]              ; target IP (BE dword)
    bswap   eax
    cmp     eax, [rel our_ip]
    jne     .ret
    cmp     dword [rel our_ip], 0
    je      .ret
    ; Build reply in pkt_buf: sender = us, target = requester
    push    r8
    lea     rdi, [rel pkt_buf]
    ; eth dst = requester mac (frame src = arp sha)
    mov     rax, [r8]
    mov     [rel arp_tmp_sha], rax      ; stash sha(6)+spa bytes region
    mov     eax, [r8 + 14]
    mov     [rel arp_tmp_spa], eax
    pop     r8
    lea     rdi, [rel pkt_buf]
    mov     rax, [rel arp_tmp_sha]
    mov     [rdi], rax                  ; dst mac (6B) + 2B of next field...
    ; Careful: write exactly 6 bytes of dst mac:
    mov     rax, [rel arp_tmp_sha]
    mov     [rdi], eax
    mov     ax, [rel arp_tmp_sha + 4]
    mov     [rdi + 4], ax
    lea     rax, [rel our_mac]
    mov     eax, [rax]
    mov     [rdi + 6], eax
    lea     rax, [rel our_mac]
    mov     ax, [rax + 4]
    mov     [rdi + 10], ax
    mov     word [rdi + 12], 0x0608     ; ethertype ARP (wire bytes 08 06)
    lea     rdx, [rdi + ETH_HDR]
    mov     word [rdx], 0x0100          ; htype
    mov     word [rdx + 2], 0x0008      ; ptype
    mov     byte [rdx + 4], 6
    mov     byte [rdx + 5], 4
    mov     word [rdx + 6], 0x0200      ; oper = reply (wire 00 02)
    lea     rax, [rel our_mac]
    mov     eax, [rax]
    mov     [rdx + 8], eax
    lea     rax, [rel our_mac]
    mov     ax, [rax + 4]
    mov     [rdx + 12], ax
    mov     eax, [rel our_ip]
    bswap   eax
    mov     [rdx + 14], eax             ; sender IP = us
    mov     rax, [rel arp_tmp_sha]
    mov     [rdx + 18], eax
    mov     ax, [rel arp_tmp_sha + 4]
    mov     [rdx + 22], ax
    mov     eax, [rel arp_tmp_spa]
    mov     [rdx + 24], eax             ; target IP (already BE on wire)
    lea     rdi, [rel pkt_buf]
    mov     esi, ETH_HDR + 28
    call    e1000_send
.ret:
    ret
.learn:
    ; Reply: learn sender mapping
    call    arp_learn
    ret

; arp_learn(r8 = arp body): cache sender ip->mac
arp_learn:
    mov     eax, [r8 + 14]              ; sender IP (BE)
    bswap   eax
    test    eax, eax
    jz      .ret
    jmp     arp_cache_put               ; eax = ip, r8 = arp body
.ret:
    ret

; arp_cache_put(eax=ip host-order, r8=arp body)
arp_cache_put:
    lea     rdx, [rel arp_cache]
    xor     ecx, ecx
.scan:
    cmp     ecx, 4
    jae     .rr
    mov     r9, rcx
    shl     r9, 4                       ; entries are 16 bytes
    add     r9, rdx                     ; r9 = &entry
    cmp     byte [r9 + 10], 0
    je      .fill
    cmp     [r9], eax
    je      .fill
    inc     ecx
    jmp     .scan
.rr:
    mov     ecx, [rel arp_rr]
    inc     dword [rel arp_rr]
    and     ecx, 3
    mov     r9, rcx
    shl     r9, 4
    add     r9, rdx
.fill:
    mov     [r9], eax                   ; ip
    mov     rax, [r8 + 8]               ; sender mac (6 bytes at arp+8)
    mov     [r9 + 4], eax
    mov     ax, [r8 + 12]
    mov     [r9 + 8], ax
    mov     byte [r9 + 10], 1           ; valid
    ret

; arp_lookup(eax=ip) -> rax = ptr to 6-byte mac or 0. Preserves rax-in.
arp_lookup:
    lea     rdx, [rel arp_cache]
    xor     ecx, ecx
.lp:
    cmp     ecx, 4
    jae     .miss
    mov     r9, rcx
    shl     r9, 4
    add     r9, rdx
    cmp     byte [r9 + 10], 0
    je      .next
    cmp     [r9], eax
    je      .hit
.next:
    inc     ecx
    jmp     .lp
.hit:
    lea     rax, [r9 + 4]
    ret
.miss:
    xor     eax, eax
    ret

; arp_resolve(edi=ip host-order, rsi=timeout_ms) -> rax = mac ptr or 0
; Sends a request if needed and pumps net_poll until the deadline.
arp_resolve:
    push    rbx
    push    r12
    mov     ebx, edi                    ; target ip
    mov     r12, rsi                    ; timeout ms (save before sends)
    mov     eax, edi
    call    arp_lookup
    test    rax, rax
    jnz     .done
    ; Build ARP request in pkt_buf
    lea     rdi, [rel pkt_buf]
    mov     dword [rdi], 0xFFFFFFFF
    mov     word [rdi + 4], 0xFFFF      ; dst = broadcast
    lea     rax, [rel our_mac]
    mov     eax, [rax]
    mov     [rdi + 6], eax
    lea     rax, [rel our_mac]
    mov     ax, [rax + 4]
    mov     [rdi + 10], ax
    mov     word [rdi + 12], 0x0608
    lea     rdx, [rdi + ETH_HDR]
    mov     word [rdx], 0x0100
    mov     word [rdx + 2], 0x0008
    mov     byte [rdx + 4], 6
    mov     byte [rdx + 5], 4
    mov     word [rdx + 6], 0x0100      ; oper = request (wire 00 01)
    lea     rax, [rel our_mac]
    mov     eax, [rax]
    mov     [rdx + 8], eax
    lea     rax, [rel our_mac]
    mov     ax, [rax + 4]
    mov     [rdx + 12], ax
    mov     eax, [rel our_ip]
    bswap   eax
    mov     [rdx + 14], eax
    mov     qword [rdx + 18], 0         ; target mac = 0
    mov     word [rdx + 24], 0
    mov     eax, ebx
    bswap   eax
    mov     [rdx + 24], eax             ; target ip (BE) — overlaps above zeroing fine (4B at +24)
    lea     rdi, [rel pkt_buf]
    mov     esi, ETH_HDR + 28
    call    e1000_send
    ; Wait loop
    call    net_timer_ns
    mov     rcx, rax
    mov     rax, r12
    imul    rax, rax, 1000000
    add     rcx, rax                    ; deadline ns
    mov     [rel wait_deadline], rcx
.wait:
    mov     eax, ebx
    call    arp_lookup
    test    rax, rax
    jnz     .done
    call    net_poll
    call    net_timer_ns
    cmp     rax, [rel wait_deadline]
    jb      .wait
    xor     eax, eax
.done:
    pop     r12
    pop     rbx
    ret

; ============================================================================
; IPv4
; ip_next_hop(edi=dst ip) -> eax = next-hop ip (dst or gateway)
; ============================================================================
ip_next_hop:
    mov     eax, [rel our_ip]
    and     eax, [rel our_mask]
    mov     ecx, edi
    and     ecx, [rel our_mask]
    cmp     eax, ecx
    je      .direct
    mov     eax, [rel our_gw]
    test    eax, eax
    jnz     .have
    mov     eax, edi                    ; no gateway known: try direct
    ret
.direct:
    mov     eax, edi
.have:
    ret

; ip_send(edi=dst ip, esi=proto, rdx=payload ptr, rcx=payload len) -> eax 0/-1
; Builds the IP header in pkt_buf (payload is copied after it).
ip_send:
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     ebx, edi                    ; dst
    mov     r12d, esi                   ; proto
    mov     r13, rdx                    ; payload
    mov     r14, rcx                    ; len
    cmp     dword [rel nic_present], 0
    je      .fail
    ; next hop + ARP (skip ARP for broadcast)
    cmp     ebx, 0xFFFFFFFF
    je      .bcast
    mov     edi, ebx
    call    ip_next_hop
    mov     edi, eax
    mov     esi, 1000                   ; 1 s ARP timeout
    call    arp_resolve
    test    rax, rax
    jz      .fail
    mov     [rel tmp_nh_mac], rax       ; pointer to mac bytes (in cache)
    jmp     .build
.bcast:
    mov     qword [rel tmp_nh_mac], 0
.build:
    lea     rdi, [rel pkt_buf]
    ; Ethernet header
    cmp     qword [rel tmp_nh_mac], 0
    je      .bcast_mac
    mov     rax, [rel tmp_nh_mac]
    mov     eax, [rax]
    mov     [rdi], eax
    mov     rax, [rel tmp_nh_mac]
    mov     ax, [rax + 4]
    mov     [rdi + 4], ax
    jmp     .src_mac
.bcast_mac:
    mov     dword [rdi], 0xFFFFFFFF
    mov     word [rdi + 4], 0xFFFF
.src_mac:
    lea     rax, [rel our_mac]
    mov     eax, [rax]
    mov     [rdi + 6], eax
    lea     rax, [rel our_mac]
    mov     ax, [rax + 4]
    mov     [rdi + 10], ax
    mov     word [rdi + 12], 0x0008     ; ethertype IPv4 (wire 08 00)
    ; IP header at pkt_buf+14
    lea     rdi, [rel pkt_buf + ETH_HDR]
    mov     byte [rdi], 0x45            ; version 4, IHL 5
    mov     byte [rdi + 1], 0
    mov     eax, r14d
    add     eax, 20
    xchg    al, ah
    mov     [rdi + 2], ax               ; total length (BE)
    mov     ax, [rel ip_id]
    inc     word [rel ip_id]
    xchg    al, ah
    mov     [rdi + 4], ax               ; identification
    mov     word [rdi + 6], 0           ; flags/fragment
    mov     byte [rdi + 8], 64          ; TTL
    mov     [rdi + 9], r12b             ; protocol
    mov     word [rdi + 10], 0          ; checksum placeholder
    mov     eax, [rel our_ip]
    bswap   eax
    mov     [rdi + 12], eax             ; src
    mov     eax, ebx
    bswap   eax
    mov     [rdi + 16], eax             ; dst
    ; Copy payload
    lea     rdi, [rel pkt_buf + ETH_HDR + 20]
    mov     rsi, r13
    mov     rcx, r14
    rep     movsb
    ; IP header checksum
    lea     rdi, [rel pkt_buf + ETH_HDR]
    mov     esi, 20
    xor     edx, edx
    call    cksum
    not     eax
    xchg    al, ah
    lea     rdi, [rel pkt_buf + ETH_HDR]
    mov     [rdi + 10], ax
    ; Send
    lea     rdi, [rel pkt_buf]
    mov     rsi, r14
    add     rsi, ETH_HDR + 20
    call    e1000_send
    jmp     .out
.fail:
    mov     eax, -1
.out:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ipv4_input(rdi=frame, rsi=len)
ipv4_input:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi                    ; frame
    mov     r12, rsi                    ; len
    cmp     rsi, ETH_HDR + 20
    jb      .done
    lea     r13, [rbx + ETH_HDR]        ; IP header
    mov     al, [r13]
    cmp     al, 0x45                    ; only plain IPv4/20B headers
    jne     .done
    movzx   eax, word [r13 + 2]
    xchg    al, ah                      ; total length
    movzx   ecx, ax
    cmp     rcx, r12
    ja      .done                       ; truncated (frame len < ip len + eth)
    ; (frame may be padded longer; trust IP total length)
    mov     [rel ip_total], eax         ; dword store: a qword store
                                        ; would zero tmp_nh_mac's low half
    ; Header checksum must fold to 0xFFFF (verify: cksum == 0xFFFF)
    mov     rdi, r13
    mov     esi, 20
    xor     edx, edx
    call    cksum
    cmp     eax, 0xFFFF
    jne     .done
    ; Destination filter: us, broadcast, or "no IP yet" (DHCP discovery)
    mov     eax, [r13 + 16]
    bswap   eax                         ; dst ip host-order
    cmp     eax, [rel our_ip]
    je      .dispatch
    cmp     eax, 0xFFFFFFFF
    je      .dispatch
    cmp     dword [rel our_ip], 0
    je      .dispatch                   ; accept while unconfigured (DHCP)
    ; subnet broadcast = ip | ~mask
    mov     ecx, [rel our_mask]
    not     ecx
    or      ecx, [rel our_ip]
    cmp     eax, ecx
    jne     .done
.dispatch:
    movzx   eax, byte [r13 + 9]         ; protocol
    cmp     eax, 1
    je      .icmp
    cmp     eax, 17
    je      .udp
    cmp     eax, 6
    je      .tcp
    jmp     .done
.icmp:
    mov     rdi, rbx
    mov     rsi, r12
    call    icmp_input
    jmp     .done
.udp:
    mov     rdi, rbx
    mov     rsi, r12
    call    udp_input
    jmp     .done
.tcp:
    mov     rdi, rbx
    mov     rsi, r12
    call    tcp_input
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; icmp_input(rdi=frame, rsi=len)
icmp_input:
    push    rbx
    push    r12
    mov     rbx, rdi
    lea     rcx, [rbx + ETH_HDR]        ; IP hdr
    movzx   eax, word [rcx + 2]
    xchg    al, ah
    sub     eax, 20                     ; ICMP length
    cmp     eax, 8
    jb      .done
    lea     r12, [rcx + 20]             ; ICMP message
    mov     [rel icmp_len], rax
    mov     al, [r12]                   ; type
    cmp     al, 0                       ; echo reply
    je      .reply
    cmp     al, 8                       ; echo request
    je      .request
    jmp     .done
.reply:
    cmp     dword [rel ping_waiting], 0
    je      .done
    movzx   eax, word [r12 + 4]         ; id (BE)
    xchg    al, ah
    cmp     ax, [rel ping_id]
    jne     .done
    movzx   eax, word [r12 + 6]         ; seq
    xchg    al, ah
    cmp     ax, [rel ping_seq]
    jne     .done
    ; src must be the ping target
    mov     eax, [rcx + 12]
    bswap   eax
    cmp     eax, [rel ping_target]
    jne     .done
    call    net_timer_ns
    sub     rax, [rel ping_t0]
    mov     [rel ping_rtt], rax
    mov     dword [rel ping_waiting], 0
    mov     dword [rel ping_done], 1
    jmp     .done
.request:
    ; Reply: copy ICMP message into pkt_buf payload area, flip type,
    ; recompute ICMP checksum, send back to sender.
    mov     eax, [rcx + 12]             ; src ip (BE)
    bswap   eax
    mov     [rel icmp_peer], eax
    lea     rdi, [rel icmp_reply_buf]
    mov     rsi, r12
    mov     rcx, [rel icmp_len]
    push    rcx
    rep     movsb
    pop     rcx
    lea     rdi, [rel icmp_reply_buf]
    mov     byte [rdi], 0               ; type = reply
    mov     word [rdi + 2], 0           ; checksum placeholder
    mov     rsi, rcx
    xor     edx, edx
    push    rcx
    call    cksum
    pop     rcx
    not     eax
    xchg    al, ah
    lea     rdi, [rel icmp_reply_buf]
    mov     [rdi + 2], ax
    mov     edi, [rel icmp_peer]
    mov     esi, 1                      ; proto ICMP
    lea     rdx, [rel icmp_reply_buf]
    call    ip_send
.done:
    pop     r12
    pop     rbx
    ret

; ============================================================================
; (Part 2 — UDP/DHCP/TCP, REPL dispatch, ABI thunks — appended below)
; ============================================================================

; ============================================================================
; UDP
; udp queue slot (stride 1504): valid u8 @0, dst_port u16 @2, src_port u16 @4,
; len u16 @6, src_ip u32 @8, data @16 (up to 1472 bytes)
; ============================================================================
udp_input:
    ; rdi=frame; IP header at +14 (rcx), UDP header at +34 (rdx)
    lea     rcx, [rdi + ETH_HDR]
    lea     rdx, [rcx + 20]             ; rdx = UDP header
    movzx   eax, word [rdx]
    xchg    al, ah
    mov     [rel udp_src_port], eax
    movzx   eax, word [rdx + 2]
    xchg    al, ah
    mov     [rel udp_dst_port], eax
    movzx   eax, word [rdx + 4]
    xchg    al, ah                      ; UDP length (header+data)
    sub     eax, 8
    jns     .len_ok
    xor     eax, eax
.len_ok:
    mov     [rel udp_len], eax
    mov     eax, [rcx + 12]             ; src IP (BE)
    bswap   eax
    mov     [rel udp_src_ip], eax
    ; DHCP responses go straight to the DHCP parser
    cmp     dword [rel udp_dst_port], 68
    jne     .queue
    cmp     dword [rel udp_src_port], 67
    je      dhcp_input                  ; rdi = frame (tail call)
    jmp     .queue
.queue:
    ; Find a free slot
    lea     rsi, [rel udpq]
    xor     ecx, ecx
.find:
    cmp     ecx, 4
    jae     .drop
    mov     rax, rcx
    imul    rax, rax, 1504
    cmp     byte [rsi + rax], 0
    je      .fill
    inc     ecx
    jmp     .find
.fill:
    lea     rdi, [rsi + rax]            ; slot
    mov     byte [rdi], 1
    mov     ax, [rel udp_dst_port]
    mov     [rdi + 2], ax
    mov     ax, [rel udp_src_port]
    mov     [rdi + 4], ax
    mov     eax, [rel udp_len]
    cmp     eax, 1472
    jbe     .cap_ok
    mov     eax, 1472
.cap_ok:
    mov     [rdi + 6], ax
    mov     ecx, eax                    ; copy length
    mov     eax, [rel udp_src_ip]
    mov     [rdi + 8], eax
    lea     rdi, [rdi + 16]
    lea     rsi, [rdx + 8]              ; payload (rdx = UDP hdr, still valid)
    rep     movsb
.drop:
    ret

; net_udp_sendto(edi=src_port, esi=dst_ip, edx=dst_port, rcx=buf, r8=len)
;   -> rax = len sent or negative
net_udp_sendto:
    push    rbx
    push    r12
    push    r13
    mov     ebx, edi                    ; src port
    mov     r12d, esi                   ; dst ip
    mov     r13d, edx                   ; dst port
    cmp     dword [rel nic_present], 0
    je      .e_nodev
    cmp     r8, 1472
    ja      .e_big
    ; Build UDP header + payload in udp_tx_buf
    lea     rdi, [rel udp_tx_buf]
    mov     eax, ebx
    xchg    al, ah
    mov     [rdi], ax                   ; src port (BE)
    mov     eax, r13d
    xchg    al, ah
    mov     [rdi + 2], ax               ; dst port (BE)
    mov     eax, r8d
    add     eax, 8
    xchg    al, ah
    mov     [rdi + 4], ax               ; length (BE)
    mov     word [rdi + 6], 0           ; checksum placeholder
    lea     rdi, [rel udp_tx_buf + 8]
    mov     rsi, rcx
    mov     rcx, r8
    rep     movsb
    ; Checksum with pseudo-header (BE-domain seed, see cksum)
    mov     eax, [rel our_ip]
    mov     edx, eax
    shr     edx, 16
    and     eax, 0xFFFF
    add     edx, eax                    ; seed = hi+lo words of src ip
    mov     eax, r12d
    mov     ecx, eax
    shr     ecx, 16
    and     eax, 0xFFFF
    add     edx, ecx
    add     edx, eax                    ; += hi+lo words of dst ip
    add     edx, 17                     ; protocol
    mov     eax, r8d
    add     eax, 8
    add     edx, eax                    ; += UDP length
    lea     rdi, [rel udp_tx_buf]
    mov     rsi, r8
    add     rsi, 8
    call    cksum                       ; seed in rdx
    not     eax
    test    ax, ax
    jnz     .ck_ok
    mov     ax, 0xFFFF                  ; 0 checksum is sent as all-ones
.ck_ok:
    xchg    al, ah
    lea     rdi, [rel udp_tx_buf]
    mov     [rdi + 6], ax
    mov     edi, r12d
    mov     esi, 17
    lea     rdx, [rel udp_tx_buf]
    mov     rcx, r8
    add     rcx, 8
    call    ip_send
    test    eax, eax
    jnz     .e_send
    mov     rax, r8
    jmp     .out
.e_nodev:
    mov     rax, -1
    jmp     .out
.e_big:
    mov     rax, -2
    jmp     .out
.e_send:
    mov     rax, -3
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; net_udp_recvfrom(edi=port, rsi=buf, rdx=cap, ecx=timeout_ms,
;                  r8=src_ip out*, r9=src_port out*) -> rax len or -1
net_udp_recvfrom:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     ebx, edi                    ; port
    mov     r12, rsi                    ; buf
    mov     r13, rdx                    ; cap
    mov     r14, r8                     ; src_ip out*
    mov     r15, r9                     ; src_port out*
    mov     [rel ur_timeout], ecx       ; save timeout before any call
    cmp     dword [rel nic_present], 0
    je      .fail
    call    net_timer_ns
    mov     rcx, rax
    mov     eax, [rel ur_timeout]
    imul    rax, rax, 1000000
    add     rcx, rax
    mov     [rel ur_deadline], rcx
.wait:
    lea     rsi, [rel udpq]
    xor     ecx, ecx                    ; slot index
.scan:
    cmp     ecx, 4
    jae     .pump
    mov     rax, rcx
    imul    rax, rax, 1504
    cmp     byte [rsi + rax], 0
    je      .scan_next
    movzx   edx, word [rsi + rax + 2]   ; slot dst_port
    cmp     dx, bx
    jne     .scan_next
    ; Hit: copy payload out of slot rcx
    lea     rdi, [rsi + rax]            ; slot ptr
    movzx   ecx, word [rdi + 6]         ; packet len
    cmp     rcx, r13
    jbe     .len_ok
    mov     rcx, r13                    ; cap
.len_ok:
    push    rcx                         ; return length
    push    rdi                         ; slot ptr
    lea     rsi, [rdi + 16]
    mov     rdi, r12                    ; user buf
    rep     movsb
    pop     rdi                         ; slot ptr
    test    r14, r14
    jz      .no_ip
    mov     ecx, [rdi + 8]
    mov     [r14], ecx
.no_ip:
    test    r15, r15
    jz      .no_port
    mov     cx, [rdi + 4]
    mov     [r15], cx
.no_port:
    mov     byte [rdi], 0               ; free the slot
    pop     rax                         ; return length
    jmp     .out
.scan_next:
    inc     ecx
    jmp     .scan
.pump:
    call    net_poll
    call    net_timer_ns
    cmp     rax, [rel ur_deadline]
    jb      .wait
.fail:
    mov     rax, -1
.out:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ============================================================================
; DHCP client
; dhcp_input(rdi=frame) — BOOTP payload at frame+42
; ============================================================================
dhcp_input:
    cmp     dword [rel dhcp_waiting], 0
    je      .ret
    lea     rcx, [rdi + ETH_HDR + 20 + 8]   ; BOOTP start
    cmp     byte [rcx], 2               ; op = BOOTREPLY
    jne     .ret
    mov     eax, [rcx + 4]              ; xid (BE, as stored)
    cmp     eax, [rel dhcp_xid_wire]
    jne     .ret
    ; chaddr must start with our MAC
    lea     rdx, [rel our_mac]
    mov     eax, [rdx]
    cmp     [rcx + 28], eax
    jne     .ret
    mov     ax, [rdx + 4]
    cmp     [rcx + 32], ax
    jne     .ret
    mov     eax, [rcx + 16]             ; yiaddr (BE)
    bswap   eax
    mov     [rel dhcp_yiaddr], eax
    ; Walk options from +240
    lea     rsi, [rcx + 240]
    mov     ecx, 312 - 240              ; bounded scan of the options area
.opt_lp:
    cmp     ecx, 2
    jl      .ret
    movzx   eax, byte [rsi]
    cmp     al, 255                     ; end
    je      .ret
    cmp     al, 0                       ; pad
    je      .opt_pad
    movzx   edx, byte [rsi + 1]         ; option length
    cmp     al, 53
    je      .opt_type
    cmp     al, 54
    je      .opt_server
    cmp     al, 1
    je      .opt_mask
    cmp     al, 3
    je      .opt_gw
    ; skip unknown option
    lea     rsi, [rsi + rdx + 2]
    sub     ecx, 2
    sub     ecx, edx
    jmp     .opt_lp
.opt_pad:
    inc     rsi
    dec     ecx
    jmp     .opt_lp
.opt_type:
    movzx   eax, byte [rsi + 2]
    mov     [rel dhcp_resp_type], eax
    jmp     .opt_adv
.opt_server:
    mov     eax, [rsi + 2]
    bswap   eax
    mov     [rel dhcp_server], eax
    jmp     .opt_adv
.opt_mask:
    mov     eax, [rsi + 2]
    bswap   eax
    mov     [rel dhcp_mask], eax
    jmp     .opt_adv
.opt_gw:
    mov     eax, [rsi + 2]
    bswap   eax
    mov     [rel dhcp_gw], eax
.opt_adv:
    movzx   edx, byte [rsi + 1]
    lea     rsi, [rsi + rdx + 2]
    sub     ecx, 2
    sub     ecx, edx
    jmp     .opt_lp
.ret:
    ret

; dhcp_send(edi=msg_type) — build & broadcast a DHCP message.
; Uses [dhcp_xid_wire], and for REQUEST also [dhcp_yiaddr]/[dhcp_server].
dhcp_send:
    push    rbx
    push    r12
    mov     r12d, edi                   ; msg type (1=DISCOVER, 3=REQUEST)
    ; Zero the whole frame area first (BOOTP has large zero fields)
    lea     rdi, [rel pkt_buf]
    xor     eax, eax
    mov     ecx, 400 / 8
    rep     stosq
    lea     rdi, [rel pkt_buf]
    ; Ethernet: broadcast
    mov     dword [rdi], 0xFFFFFFFF
    mov     word [rdi + 4], 0xFFFF
    lea     rax, [rel our_mac]
    mov     eax, [rax]
    mov     [rdi + 6], eax
    lea     rax, [rel our_mac]
    mov     ax, [rax + 4]
    mov     [rdi + 10], ax
    mov     word [rdi + 12], 0x0008     ; IPv4
    ; Options length depends on type
    mov     ebx, 240 + 12               ; BOOTP w/ minimal options (DISCOVER)
    cmp     r12d, 3
    jne     .len_ok
    mov     ebx, 240 + 24               ; REQUEST adds 50 + 54 options
.len_ok:
    ; IP header
    lea     rdx, [rdi + ETH_HDR]
    mov     byte [rdx], 0x45
    mov     eax, ebx
    add     eax, 20 + 8
    xchg    al, ah
    mov     [rdx + 2], ax               ; total length
    mov     word [rdx + 6], 0
    mov     byte [rdx + 8], 64
    mov     byte [rdx + 9], 17
    mov     dword [rdx + 12], 0         ; src 0.0.0.0
    mov     dword [rdx + 16], 0xFFFFFFFF ; dst broadcast
    mov     rdi, rdx
    mov     esi, 20
    xor     edx, edx
    push    rbx
    call    cksum
    pop     rbx
    not     eax
    xchg    al, ah
    lea     rdx, [rel pkt_buf + ETH_HDR]
    mov     [rdx + 10], ax
    ; UDP header
    lea     rdx, [rel pkt_buf + ETH_HDR + 20]
    mov     word [rdx], 0x4400          ; src port 68 (wire 00 44)
    mov     word [rdx + 2], 0x4300      ; dst port 67 (wire 00 43)
    mov     eax, ebx
    add     eax, 8
    xchg    al, ah
    mov     [rdx + 4], ax
    mov     word [rdx + 6], 0           ; no checksum (legal for IPv4)
    ; BOOTP body
    lea     rdx, [rel pkt_buf + ETH_HDR + 20 + 8]
    mov     byte [rdx], 1               ; op = request
    mov     byte [rdx + 1], 1           ; htype = ethernet
    mov     byte [rdx + 2], 6           ; hlen
    mov     byte [rdx + 3], 0           ; hops
    mov     eax, [rel dhcp_xid_wire]
    mov     [rdx + 4], eax              ; xid
    mov     word [rdx + 10], 0x0080     ; flags: broadcast (wire 80 00)
    lea     rax, [rel our_mac]
    mov     eax, [rax]
    mov     [rdx + 28], eax             ; chaddr
    lea     rax, [rel our_mac]
    mov     ax, [rax + 4]
    mov     [rdx + 32], ax
    mov     dword [rdx + 236], 0x63538263 ; magic cookie (wire 63 82 53 63)
    ; Options at +240
    lea     rsi, [rdx + 240]
    mov     byte [rsi], 53
    mov     byte [rsi + 1], 1
    mov     [rsi + 2], r12b             ; message type
    cmp     r12d, 3
    jne     .disc_opts
    mov     byte [rsi + 3], 50          ; requested IP
    mov     byte [rsi + 4], 4
    mov     eax, [rel dhcp_yiaddr]
    bswap   eax
    mov     [rsi + 5], eax
    mov     byte [rsi + 9], 54          ; server identifier
    mov     byte [rsi + 10], 4
    mov     eax, [rel dhcp_server]
    bswap   eax
    mov     [rsi + 11], eax
    mov     byte [rsi + 15], 55         ; parameter request list
    mov     byte [rsi + 16], 3
    mov     byte [rsi + 17], 1
    mov     byte [rsi + 18], 3
    mov     byte [rsi + 19], 6
    mov     byte [rsi + 20], 255        ; end
    jmp     .send
.disc_opts:
    mov     byte [rsi + 3], 55
    mov     byte [rsi + 4], 3
    mov     byte [rsi + 5], 1
    mov     byte [rsi + 6], 3
    mov     byte [rsi + 7], 6
    mov     byte [rsi + 8], 255
.send:
    lea     rdi, [rel pkt_buf]
    mov     esi, ebx
    add     esi, ETH_HDR + 20 + 8
    call    e1000_send
    pop     r12
    pop     rbx
    ret

; dhcp_wait_for(edi=wanted msg type, esi=timeout_ms) -> eax 0 ok / -1
dhcp_wait_for:
    push    rbx
    mov     ebx, edi
    mov     dword [rel dhcp_resp_type], 0
    mov     dword [rel dhcp_waiting], 1
    call    net_timer_ns
    mov     rcx, rax
    mov     eax, esi                    ; timeout ms (zero-extended)
    imul    rax, rax, 1000000
    add     rcx, rax
    mov     [rel wait_deadline], rcx    ; deadline in memory: net_poll
                                        ; clobbers rcx (caller-saved)
.lp:
    cmp     [rel dhcp_resp_type], ebx
    je      .ok
    call    net_poll
    call    net_timer_ns
    cmp     rax, [rel wait_deadline]
    jb      .lp
    mov     dword [rel dhcp_waiting], 0
    mov     eax, -1
    pop     rbx
    ret
.ok:
    mov     dword [rel dhcp_waiting], 0
    xor     eax, eax
    pop     rbx
    ret

; net_dhcp_ensure(void) -> eax 0 ok / -1 fail (also the /dhcp backend)
net_dhcp_ensure:
    push    rbx
    cmp     dword [rel nic_present], 0
    je      .fail
    cmp     dword [rel dhcp_done], 0
    jne     .ok_ret
    mov     ebx, 3                      ; attempts
.attempt:
    ; fresh xid from the timer
    call    net_timer_ns
    or      eax, 1
    bswap   eax
    mov     [rel dhcp_xid_wire], eax    ; stored in wire order
    mov     dword [rel dhcp_resp_type], 0
    mov     dword [rel dhcp_yiaddr], 0
    mov     dword [rel dhcp_server], 0
    mov     dword [rel dhcp_mask], 0
    mov     dword [rel dhcp_gw], 0
    mov     edi, 1                      ; DISCOVER
    call    dhcp_send
    mov     edi, 2                      ; wait OFFER
    mov     esi, 3000
    call    dhcp_wait_for
    test    eax, eax
    jnz     .retry
    mov     edi, 3                      ; REQUEST
    call    dhcp_send
    mov     edi, 5                      ; wait ACK
    mov     esi, 3000
    call    dhcp_wait_for
    test    eax, eax
    jnz     .retry
    ; Commit the lease
    mov     eax, [rel dhcp_yiaddr]
    mov     [rel our_ip], eax
    mov     eax, [rel dhcp_mask]
    test    eax, eax
    jnz     .mask_ok
    mov     eax, 0xFFFFFF00             ; default /24
.mask_ok:
    mov     [rel our_mask], eax
    mov     eax, [rel dhcp_gw]
    mov     [rel our_gw], eax
    mov     dword [rel dhcp_done], 1
.ok_ret:
    xor     eax, eax
    pop     rbx
    ret
.retry:
    dec     ebx
    jnz     .attempt
.fail:
    mov     eax, -1
    pop     rbx
    ret

; ============================================================================
; ICMP ping (Helper ABI + /ping backend)
; net_ping(edi=ip, esi=timeout_ms) -> rax = RTT ns or -1
; ============================================================================
net_ping:
    push    rbx
    push    r12
    push    r13
    mov     ebx, edi                    ; target
    mov     r12d, esi                   ; timeout
    cmp     dword [rel nic_present], 0
    je      .fail
    cmp     dword [rel our_ip], 0
    je      .fail
    mov     word [rel ping_id], 0x51A7
    mov     ax, [rel ping_seq]
    inc     ax
    mov     [rel ping_seq], ax
    ; Build echo request in icmp_tx_buf (8 header + 32 payload)
    lea     rdi, [rel icmp_tx_buf]
    mov     byte [rdi], 8               ; type = echo request
    mov     byte [rdi + 1], 0
    mov     word [rdi + 2], 0
    mov     ax, [rel ping_id]
    xchg    al, ah
    mov     [rdi + 4], ax
    mov     ax, [rel ping_seq]
    xchg    al, ah
    mov     [rdi + 6], ax
    xor     ecx, ecx
.pay:
    cmp     ecx, 32
    jae     .pay_done
    mov     eax, ecx
    add     eax, 'a'
    mov     [rdi + 8 + rcx], al
    inc     ecx
    jmp     .pay
.pay_done:
    mov     rsi, 40
    xor     edx, edx
    call    cksum
    not     eax
    xchg    al, ah
    lea     rdi, [rel icmp_tx_buf]
    mov     [rdi + 2], ax
    mov     [rel ping_target], ebx
    mov     dword [rel ping_done], 0
    mov     dword [rel ping_waiting], 1
    call    net_timer_ns
    mov     [rel ping_t0], rax
    mov     r13, rax                    ; t0 for deadline
    mov     edi, ebx
    mov     esi, 1                      ; proto ICMP
    lea     rdx, [rel icmp_tx_buf]
    mov     ecx, 40
    call    ip_send
    test    eax, eax
    jnz     .fail_clear
    ; Wait for the reply (icmp_input clears ping_waiting, sets ping_done)
    mov     rax, r12
    imul    rax, rax, 1000000
    add     r13, rax                    ; deadline
.wait:
    cmp     dword [rel ping_done], 0
    jne     .got
    call    net_poll
    call    net_timer_ns
    cmp     rax, r13
    jb      .wait
    mov     dword [rel ping_waiting], 0
    jmp     .fail
.got:
    mov     rax, [rel ping_rtt]
    jmp     .out
.fail_clear:
    mov     dword [rel ping_waiting], 0
.fail:
    mov     rax, -1
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; ============================================================================
; Minimal TCP client (single connection)
; ============================================================================
tcp_input:
    ; rdi=frame. Only packets while a connection is active are handled.
    cmp     dword [rel tcp_state], 0
    je      .ret
    lea     rcx, [rdi + ETH_HDR]        ; IP hdr
    mov     eax, [rcx + 12]             ; src ip (BE)
    bswap   eax
    cmp     eax, [rel tcp_peer_ip]
    jne     .ret
    lea     rdx, [rcx + 20]             ; TCP hdr
    movzx   eax, word [rdx]
    xchg    al, ah
    cmp     ax, [rel tcp_peer_port]
    jne     .ret
    movzx   eax, word [rdx + 2]
    xchg    al, ah
    cmp     ax, [rel tcp_local_port]
    jne     .ret
    mov     eax, [rdx + 4]
    bswap   eax
    mov     [rel tcp_in_seq], eax
    mov     eax, [rdx + 8]
    bswap   eax
    mov     [rel tcp_in_ack], eax
    movzx   eax, byte [rdx + 12]
    shr     eax, 4
    shl     eax, 2                      ; header length in bytes
    mov     [rel tcp_in_hdrlen], eax
    lea     rax, [rdx + rax]            ; payload ptr (rdx gets clobbered later)
    mov     [rel tcp_in_pptr], rax
    movzx   eax, byte [rdx + 13]
    mov     [rel tcp_in_flags], eax
    ; payload length = ip_total - 20 - hdrlen
    mov     eax, [rel ip_total]
    sub     eax, 20
    sub     eax, [rel tcp_in_hdrlen]
    jns     .plen_ok
    xor     eax, eax
.plen_ok:
    mov     [rel tcp_in_plen], eax
    ; RST?
    test    dword [rel tcp_in_flags], 0x04
    jnz     .rst
    ; Advance snd_una on any acceptable ACK
    mov     eax, [rel tcp_in_ack]
    mov     ecx, [rel tcp_snd_una]
    ; signed-free "after" check via subtraction (windows are tiny)
    mov     edx, eax
    sub     edx, ecx
    js      .no_adv                     ; ack went backwards: ignore
    cmp     edx, 0x1000000
    ja      .no_adv
    mov     [rel tcp_snd_una], eax
.no_adv:
    cmp     dword [rel tcp_state], 1    ; SYN-SENT
    je      .syn_sent
    cmp     dword [rel tcp_state], 2    ; ESTABLISHED
    je      .estab
    jmp     .ret
.rst:
    mov     dword [rel tcp_rst], 1
    mov     dword [rel tcp_state], 0
    jmp     .ret
.syn_sent:
    mov     eax, [rel tcp_in_flags]
    and     eax, 0x12                   ; SYN|ACK
    cmp     eax, 0x12
    jne     .ret
    mov     eax, [rel tcp_in_ack]
    cmp     eax, [rel tcp_snd_nxt]
    jne     .ret
    mov     eax, [rel tcp_in_seq]
    inc     eax
    mov     [rel tcp_rcv_nxt], eax
    mov     dword [rel tcp_state], 2
    call    tcp_send_ack
    jmp     .ret
.estab:
    mov     eax, [rel tcp_in_plen]
    test    eax, eax
    jz      .fin_chk
    mov     eax, [rel tcp_in_seq]
    cmp     eax, [rel tcp_rcv_nxt]
    jne     .dup_ack                    ; out of order: re-ACK and drop
    ; Copy payload (cap at rx buffer size)
    mov     ecx, [rel tcp_in_plen]
    cmp     ecx, 1460
    jbe     .copy_len
    mov     ecx, 1460
.copy_len:
    push    rcx
    mov     rsi, [rel tcp_in_pptr]
    lea     rdi, [rel tcp_rxbuf]
    rep     movsb
    pop     rcx
    mov     [rel tcp_rx_len], ecx
    mov     dword [rel tcp_rx_flag], 1
    mov     eax, [rel tcp_in_plen]
    add     [rel tcp_rcv_nxt], eax
    call    tcp_send_ack
    jmp     .ret
.dup_ack:
    call    tcp_send_ack
    jmp     .ret
.fin_chk:
    test    dword [rel tcp_in_flags], 0x01   ; FIN
    jz      .ret
    mov     eax, [rel tcp_in_seq]
    cmp     eax, [rel tcp_rcv_nxt]
    jne     .ret
    inc     dword [rel tcp_rcv_nxt]
    mov     dword [rel tcp_fin], 1
    call    tcp_send_ack
.ret:
    ret

; tcp_send_ack — send a bare ACK for the current state.
tcp_send_ack:
    mov     edi, [rel tcp_snd_nxt]
    mov     esi, 0x10                   ; ACK
    xor     edx, edx                    ; no payload
    xor     ecx, ecx
    jmp     tcp_send_segment

; tcp_send_segment(edi=seq, esi=flags, rdx=payload, rcx=len)
; Builds the segment in tcp_tx_buf and sends via ip_send.
tcp_send_segment:
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     ebx, edi                    ; seq
    mov     r12d, esi                   ; flags
    mov     r13, rdx                    ; payload
    mov     r14, rcx                    ; len
    ; Header length: 20 bytes, or 24 with the MSS option on SYN
    mov     ecx, 20
    test    r12d, 0x02                  ; SYN?
    jz      .hdr_ok
    mov     ecx, 24
.hdr_ok:
    mov     [rel tcp_seg_hdrlen], ecx
    lea     rdi, [rel tcp_tx_buf]
    mov     ax, [rel tcp_local_port]
    xchg    al, ah
    mov     [rdi], ax                   ; src port (BE)
    mov     ax, [rel tcp_peer_port]
    xchg    al, ah
    mov     [rdi + 2], ax               ; dst port (BE)
    mov     eax, ebx
    bswap   eax
    mov     [rdi + 4], eax              ; seq (BE)
    mov     eax, [rel tcp_rcv_nxt]
    bswap   eax
    mov     [rdi + 8], eax              ; ack (BE)
    mov     eax, [rel tcp_seg_hdrlen]
    shr     eax, 2
    shl     eax, 4
    mov     [rdi + 12], al              ; data offset byte
    mov     [rdi + 13], r12b            ; flags
    mov     word [rdi + 14], 0x0020     ; window 8192 (wire bytes 20 00)
    mov     word [rdi + 16], 0          ; checksum placeholder
    mov     word [rdi + 18], 0          ; urgent pointer
    cmp     dword [rel tcp_seg_hdrlen], 24
    jne     .no_opt
    mov     dword [rdi + 20], 0xB4050402 ; MSS option (wire: 02 04 05 B4)
.no_opt:
    ; Copy payload after the header
    mov     eax, [rel tcp_seg_hdrlen]
    lea     rdi, [rel tcp_tx_buf]
    add     rdi, rax
    mov     rsi, r13
    mov     rcx, r14
    rep     movsb
    ; Checksum: pseudo-header seed + segment sum (BE domain, see cksum)
    mov     eax, [rel our_ip]
    mov     edx, eax
    shr     edx, 16
    and     eax, 0xFFFF
    add     edx, eax                    ; src ip words
    mov     eax, [rel tcp_peer_ip]
    mov     ecx, eax
    shr     ecx, 16
    and     eax, 0xFFFF
    add     edx, ecx
    add     edx, eax                    ; dst ip words
    add     edx, 6                      ; protocol = TCP
    mov     eax, [rel tcp_seg_hdrlen]
    add     eax, r14d
    add     edx, eax                    ; segment length
    lea     rdi, [rel tcp_tx_buf]
    mov     esi, [rel tcp_seg_hdrlen]   ; 32-bit load: the var is a dword;
                                        ; a qword load poisons the length
    mov     rsi, rsi
    add     rsi, r14
    call    cksum                       ; seed in rdx (consumed at entry)
    not     eax
    xchg    al, ah
    lea     rdi, [rel tcp_tx_buf]
    mov     [rdi + 16], ax
    mov     edi, [rel tcp_peer_ip]
    mov     esi, 6
    lea     rdx, [rel tcp_tx_buf]
    mov     ecx, [rel tcp_seg_hdrlen]
    mov     rcx, rcx
    add     rcx, r14
    call    ip_send
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; tcp_wait_flag(edi=flag addr selector...) — small deadline pump used by
; the TCP client ops: waits until [tcp_rst] != 0 or a caller condition.
; Implemented per-op below instead (clearer than a generic helper).

; tcp_connect(edi=ip, esi=port, edx=timeout_ms) -> eax 0 / -1
tcp_connect:
    push    rbx
    push    r12
    push    r13
    mov     ebx, edi
    mov     r12d, esi
    mov     r13d, edx
    cmp     dword [rel nic_present], 0
    je      .fail
    call    net_timer_ns
    mov     ecx, eax
    shr     ecx, 4
    and     ecx, 0x1FFF
    add     ecx, 49152
    mov     [rel tcp_local_port], cx
    mov     [rel tcp_peer_ip], ebx
    mov     [rel tcp_peer_port], r12w
    call    net_timer_ns                    ; ISS from the timer
    mov     [rel tcp_snd_una], eax
    mov     [rel tcp_snd_nxt], eax      ; ISS
    mov     dword [rel tcp_rcv_nxt], 0
    mov     dword [rel tcp_rst], 0
    mov     dword [rel tcp_fin], 0
    mov     dword [rel tcp_rx_flag], 0
    mov     dword [rel tcp_state], 1    ; SYN-SENT
    mov     edi, eax                    ; seq = ISS
    mov     esi, 0x02                   ; SYN
    xor     edx, edx
    xor     ecx, ecx
    call    tcp_send_segment
    mov     eax, [rel tcp_snd_nxt]
    inc     eax
    mov     [rel tcp_snd_nxt], eax      ; SYN consumes one sequence number
    ; Wait for ESTABLISHED (tcp_input flips state on the SYN-ACK)
    call    net_timer_ns
    mov     rcx, rax
    mov     rax, r13
    imul    rax, rax, 1000000
    add     rcx, rax                    ; deadline
    mov     [rel wait_deadline], rcx
.wait:
    cmp     dword [rel tcp_state], 2
    je      .ok
    cmp     dword [rel tcp_rst], 0
    jne     .fail
    call    net_poll
    call    net_timer_ns
    cmp     rax, [rel wait_deadline]
    jb      .wait
    jmp     .fail
.ok:
    xor     eax, eax
    jmp     .out
.fail:
    mov     dword [rel tcp_state], 0
    mov     eax, -1
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; tcp_send_data(rdi=buf, rsi=len) -> rax len / -1
tcp_send_data:
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    cmp     dword [rel tcp_state], 2
    jne     .fail
    cmp     rsi, 1460
    ja      .fail
    mov     edi, [rel tcp_snd_nxt]
    mov     esi, 0x18                   ; PSH|ACK
    mov     rdx, rbx
    mov     rcx, r12
    call    tcp_send_segment
    ; Wait for ACK covering our data (snd_una == snd_nxt + len)
    mov     ebx, [rel tcp_snd_nxt]      ; dword var: 32-bit load (a qword
                                        ; load poisons the expected ack)
    add     rbx, r12                    ; expected ack
    call    net_timer_ns
    mov     rcx, rax
    add     rcx, 2000000000             ; 2 s
    mov     [rel wait_deadline], rcx
.wait:
    cmp     [rel tcp_snd_una], ebx
    je      .acked
    cmp     dword [rel tcp_rst], 0
    jne     .fail
    call    net_poll
    call    net_timer_ns
    cmp     rax, [rel wait_deadline]
    jb      .wait
    jmp     .fail
.acked:
    mov     [rel tcp_snd_nxt], ebx
    mov     rax, r12
    jmp     .out
.fail:
    mov     rax, -1
.out:
    pop     r12
    pop     rbx
    ret

; tcp_recv_data(rdi=buf, rsi=cap, rdx=timeout_ms) -> rax len / 0 FIN / -1
tcp_recv_data:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12, rsi
    call    net_timer_ns
    mov     rcx, rax
    mov     rax, rdx
    imul    rax, rax, 1000000
    add     rcx, rax
    mov     r13, rcx
.wait:
    cmp     dword [rel tcp_rx_flag], 0
    jne     .data
    cmp     dword [rel tcp_fin], 0
    jne     .fin
    cmp     dword [rel tcp_rst], 0
    jne     .fail
    call    net_poll
    call    net_timer_ns
    cmp     rax, r13
    jb      .wait
    jmp     .fail
.data:
    mov     ecx, [rel tcp_rx_len]
    cmp     rcx, r12
    jbe     .n_ok
    mov     rcx, r12
.n_ok:
    push    rcx
    lea     rsi, [rel tcp_rxbuf]
    mov     rdi, rbx
    rep     movsb
    pop     rax
    mov     dword [rel tcp_rx_flag], 0
    jmp     .out
.fin:
    xor     eax, eax
    jmp     .out
.fail:
    mov     rax, -1
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; tcp_close(void)
tcp_close:
    cmp     dword [rel tcp_state], 2
    jne     .done
    mov     edi, [rel tcp_snd_nxt]
    mov     esi, 0x11                   ; FIN|ACK
    xor     edx, edx
    xor     ecx, ecx
    call    tcp_send_segment
    mov     eax, [rel tcp_snd_nxt]
    inc     eax
    mov     [rel tcp_snd_nxt], eax
    ; Brief pump so the peer's ACK/FIN can land (best effort)
    call    net_timer_ns
    mov     rcx, rax
    add     rcx, 200000000              ; 200 ms
.lp:
    call    net_poll
    call    net_timer_ns
    cmp     rax, rcx
    jb      .lp
.done:
    mov     dword [rel tcp_state], 0
    ret

; ============================================================================
; net_init — PCI scan + e1000 bring-up (called once from kernel_main)
; ============================================================================
net_init:
    push    rbx
    push    r12
    call    pci_scan
    ; Find a supported e1000-family NIC in the device table
    xor     ebx, ebx
.find:
    cmp     ebx, [rel pci_dev_count]
    jae     .none
    mov     eax, ebx
    shl     rax, 5
    lea     r12, [rel pci_dev_table]
    add     r12, rax                    ; r12 = &entry
    cmp     word [r12 + 6], 0x8086      ; Intel
    jne     .next
    cmp     byte [r12 + 3], 0x02        ; network class
    jne     .next
    cmp     byte [r12 + 4], 0x00        ; ethernet subclass
    jne     .next
    movzx   eax, word [r12 + 8]         ; device id
    lea     rdi, [rel e1000_ids]
.id_lp:
    movzx   ecx, word [rdi]
    test    ecx, ecx
    jz      .next                       ; end of list, not supported
    cmp     eax, ecx
    je      .found
    add     rdi, 2
    jmp     .id_lp
.next:
    inc     ebx
    jmp     .find
.found:
    mov     rdi, r12
    call    e1000_init
    test    eax, eax
    jnz     .init_fail
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_net_found]
    call    write_cstr
    call    print_mac
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr
    jmp     .done
.init_fail:
    mov     dil, VGA_ATTR_RED
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_net_initfail]
    call    write_cstr
    jmp     .done
.none:
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_net_none]
    call    write_cstr
    mov     edi, 1
    mov     esi, [rel pci_dev_count]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_net_none2]
    call    write_cstr
.done:
    pop     r12
    pop     rbx
    ret

; ============================================================================
; Helper ABI: net_get_info(rdi = NetInfo*) -> eax 0 / -1
; NetInfo layout (see 06-rust-helpers/abi.rs):
;   mac[6] @0, pad @6, ip @8, mask @12, gw @16, dhcp_done @20, link_up @24
; ============================================================================
net_get_info:
    push    rbx
    mov     rbx, rdi                    ; out ptr (survives calls)
    test    rdi, rdi
    jz      .bad
    lea     rax, [rel our_mac]
    mov     eax, [rax]
    mov     [rbx], eax
    lea     rax, [rel our_mac]
    mov     ax, [rax + 4]
    mov     [rbx + 4], ax
    mov     word [rbx + 6], 0
    mov     eax, [rel our_ip]
    mov     [rbx + 8], eax
    mov     eax, [rel our_mask]
    mov     [rbx + 12], eax
    mov     eax, [rel our_gw]
    mov     [rbx + 16], eax
    mov     eax, [rel dhcp_done]
    mov     [rbx + 20], eax
    mov     dword [rbx + 24], 0         ; link_up (set below if NIC)
    cmp     dword [rel nic_present], 0
    je      .ok
    mov     edi, E1000_STATUS
    call    e1000_rd                    ; clobbers rax only (rdi consumed)
    and     eax, 2                      ; LU bit
    shr     eax, 1
    mov     [rbx + 24], eax
.ok:
    xor     eax, eax
    pop     rbx
    ret
.bad:
    mov     eax, -1
    pop     rbx
    ret

; ============================================================================
; Print helpers (local): print_hex(edi=value, esi=digits), print_ip(edi=ip),
; print_mac(void), print_ip_str variants used by the REPL commands.
; ============================================================================
print_hex:
    ; Build digits into a stack buffer, most significant first.
    push    rbx
    sub     rsp, 24
    mov     ebx, esi                    ; digits
    lea     rcx, [rel hex_digits]
    xor     edx, edx                    ; pos
.lp:
    cmp     edx, ebx
    jae     .emit
    mov     eax, edi
    mov     r8d, ebx
    sub     r8d, edx
    dec     r8d                         ; shift count index
    shl     r8d, 2                      ; *4 bits
    mov     ecx, r8d
    shr     eax, cl
    and     eax, 0xF
    lea     rcx, [rel hex_digits]
    movzx   eax, byte [rcx + rax]
    mov     [rsp + rdx], al
    inc     edx
    jmp     .lp
.emit:
    lea     rdi, [rsp]
    mov     esi, ebx
    call    console_write
    add     rsp, 24
    pop     rbx
    ret

print_ip:
    push    rbx
    push    r12
    mov     ebx, edi
    mov     eax, ebx
    shr     eax, 24
    mov     edi, 1
    mov     esi, eax
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_dot]
    call    write_cstr
    mov     eax, ebx
    shr     eax, 16
    and     eax, 0xFF
    mov     edi, 1
    mov     esi, eax
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_dot]
    call    write_cstr
    mov     eax, ebx
    shr     eax, 8
    and     eax, 0xFF
    mov     edi, 1
    mov     esi, eax
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_dot]
    call    write_cstr
    mov     eax, ebx
    and     eax, 0xFF
    mov     edi, 1
    mov     esi, eax
    call    write_u64
    pop     r12
    pop     rbx
    ret

print_mac:
    push    rbx
    xor     ebx, ebx
.lp:
    cmp     ebx, 6
    jae     .done
    test    ebx, ebx
    jz      .no_sep
    mov     edi, 1
    lea     rsi, [rel msg_colon]
    call    write_cstr
.no_sep:
    lea     rax, [rel our_mac]
    movzx   edi, byte [rax + rbx]
    mov     esi, 2
    call    print_hex
    inc     ebx
    jmp     .lp
.done:
    pop     rbx
    ret

; ============================================================================
; parse_ipv4(rdi=str) -> eax = ip host-order, or -1 on error.
; parse_u64_ptr(rdi=str) -> rax = value, rdx = end ptr.
; ============================================================================
parse_ipv4:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    xor     r12d, r12d                  ; accumulated ip
    xor     r13d, r13d                  ; octet index (callee-saved:
                                        ; parse_u64_ptr clobbers rcx)
.oct:
    cmp     r13d, 4
    jae     .done_ok
    mov     rdi, rbx
    call    parse_u64_ptr
    cmp     rax, 255
    ja      .err
    cmp     rdx, rbx                    ; no digits consumed?
    je      .err
    shl     r12d, 8
    or      r12d, eax
    mov     rbx, rdx
    inc     r13d
    cmp     r13d, 4
    jae     .done_ok
    cmp     byte [rbx], '.'
    jne     .err
    inc     rbx
    jmp     .oct
.done_ok:
    mov     eax, r12d
    pop     r13
    pop     r12
    pop     rbx
    ret
.err:
    mov     eax, -1
    pop     r13
    pop     r12
    pop     rbx
    ret

parse_u64_ptr:
    xor     eax, eax
    mov     rdx, rdi
.lp:
    movzx   ecx, byte [rdx]
    sub     ecx, '0'
    cmp     ecx, 9
    ja      .done
    imul    rax, rax, 10
    add     rax, rcx
    inc     rdx
    jmp     .lp
.done:
    ret

; ============================================================================
; REPL dispatch: int net_repl_dispatch(const char *line) -> eax 1 handled
; ============================================================================
net_repl_dispatch:
    push    rbx
    push    r12
    mov     r12, rdi
    lea     rsi, [rel cmd_net]
    call    str_eq
    test    eax, eax
    jnz     .do_net
    mov     rdi, r12
    lea     rsi, [rel cmd_dhcp]
    call    str_eq
    test    eax, eax
    jnz     .do_dhcp
    mov     rdi, r12
    lea     rsi, [rel cmd_pci]
    call    str_eq
    test    eax, eax
    jnz     .do_pci
    mov     rdi, r12
    lea     rsi, [rel cmd_wifi]
    call    str_eq
    test    eax, eax
    jnz     .do_wifi
    mov     rdi, r12
    lea     rsi, [rel cmd_ping_sp]
    call    starts_with_net
    test    eax, eax
    jnz     .do_ping
    mov     rdi, r12
    lea     rsi, [rel cmd_tcp_sp]
    call    starts_with_net
    test    eax, eax
    jnz     .do_tcp
    xor     eax, eax
    pop     r12
    pop     rbx
    ret

.handled:
    mov     eax, 1
    pop     r12
    pop     rbx
    ret

.do_wifi:
    call    wifi_cmd_status
    jmp     .handled

.do_net:
    call    cmd_net_impl
    jmp     .handled

.do_dhcp:
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    cmp     dword [rel nic_present], 0
    je      .dhcp_nonic
    mov     edi, 1
    lea     rsi, [rel msg_dhcp_run]
    call    write_cstr
    call    net_dhcp_ensure
    test    eax, eax
    jnz     .dhcp_fail
    call    cmd_net_impl
    jmp     .handled
.dhcp_fail:
    mov     dil, VGA_ATTR_RED
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_dhcp_fail]
    call    write_cstr
    jmp     .handled
.dhcp_nonic:
    mov     edi, 1
    lea     rsi, [rel msg_no_nic]
    call    write_cstr
    jmp     .handled

.do_pci:
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    mov     edi, 1
    lea     rsi, [rel msg_pci_hdr]
    call    write_cstr
    xor     ebx, ebx
.pci_lp:
    cmp     ebx, [rel pci_dev_count]
    jae     .handled
    mov     eax, ebx
    shl     rax, 5
    lea     r12, [rel pci_dev_table]
    add     r12, rax                    ; entry (r12 reused; line no longer needed)
    mov     edi, 1
    lea     rsi, [rel msg_two_spaces]
    call    write_cstr
    movzx   edi, byte [r12]
    mov     esi, 2
    call    print_hex                   ; bus
    mov     edi, 1
    lea     rsi, [rel msg_colon]
    call    write_cstr
    movzx   edi, byte [r12 + 1]
    mov     esi, 2
    call    print_hex                   ; dev
    mov     edi, 1
    lea     rsi, [rel msg_dot]
    call    write_cstr
    movzx   edi, byte [r12 + 2]
    mov     esi, 1
    call    print_hex                   ; fn
    mov     edi, 1
    lea     rsi, [rel msg_two_spaces]
    call    write_cstr
    movzx   edi, word [r12 + 6]
    mov     esi, 4
    call    print_hex                   ; vendor
    mov     edi, 1
    lea     rsi, [rel msg_colon]
    call    write_cstr
    movzx   edi, word [r12 + 8]
    mov     esi, 4
    call    print_hex                   ; device
    mov     edi, 1
    lea     rsi, [rel msg_class_pre]
    call    write_cstr
    movzx   edi, byte [r12 + 3]
    mov     esi, 2
    call    print_hex                   ; base class
    movzx   edi, byte [r12 + 4]
    mov     esi, 2
    call    print_hex                   ; subclass
    movzx   edi, byte [r12 + 5]
    mov     esi, 2
    call    print_hex                   ; prog-if
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr
    inc     ebx
    jmp     .pci_lp

.do_ping:
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    lea     rdi, [r12 + 6]              ; after "/ping "
    call    parse_ipv4
    cmp     eax, -1
    je      .ping_bad
    mov     ebx, eax                    ; target
    cmp     dword [rel nic_present], 0
    je      .ping_nic
    cmp     dword [rel dhcp_done], 0
    jne     .ping_go
    call    net_dhcp_ensure
    test    eax, eax
    jnz     .ping_dhcp_fail
.ping_go:
    mov     edi, 1
    lea     rsi, [rel msg_ping_pre]
    call    write_cstr
    mov     edi, ebx
    call    print_ip
    mov     edi, 1
    lea     rsi, [rel msg_ping_mid]
    call    write_cstr
    mov     edi, ebx
    mov     esi, 3000
    call    net_ping
    test    rax, rax
    js      .ping_timeout
    ; rax = RTT ns -> print as ms with 2 decimals (ns / 10000 = 0.01 ms)
    mov     rcx, 10000
    xor     edx, edx
    div     rcx                         ; rax = RTT in 0.01 ms units
    mov     rcx, 100
    xor     edx, edx
    div     rcx                         ; rax = ms, rdx = 0.01ms fraction
    mov     edi, 1
    mov     rsi, rax
    push    rdx
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_dot]
    call    write_cstr
    pop     rsi
    cmp     rsi, 10
    jae     .ping_frac2
    push    rsi
    mov     edi, 1
    lea     rsi, [rel msg_zero]
    call    write_cstr
    pop     rsi
.ping_frac2:
    mov     edi, 1
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_ms_nl]
    call    write_cstr
    jmp     .handled
.ping_timeout:
    mov     edi, 1
    lea     rsi, [rel msg_ping_timeout]
    call    write_cstr
    jmp     .handled
.ping_bad:
    mov     edi, 1
    lea     rsi, [rel msg_ping_usage]
    call    write_cstr
    jmp     .handled
.ping_nic:
    mov     edi, 1
    lea     rsi, [rel msg_no_nic]
    call    write_cstr
    jmp     .handled
.ping_dhcp_fail:
    mov     edi, 1
    lea     rsi, [rel msg_dhcp_fail]
    call    write_cstr
    jmp     .handled

.do_tcp:
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    lea     rdi, [r12 + 5]              ; after "/tcp "
    call    parse_ipv4
    cmp     eax, -1
    je      .tcp_bad
    mov     ebx, eax                    ; ip
    ; find the space + port: re-scan the string for the separator
    lea     rdi, [r12 + 5]
.tcp_scan:
    cmp     byte [rdi], 0
    je      .tcp_bad
    cmp     byte [rdi], ' '
    je      .tcp_port
    inc     rdi
    jmp     .tcp_scan
.tcp_port:
    inc     rdi
    call    parse_u64_ptr
    test    rax, rax
    jz      .tcp_bad
    cmp     rax, 65535
    ja      .tcp_bad
    mov     [rel tcp_cmd_port], rax
    cmp     dword [rel nic_present], 0
    je      .tcp_nic
    cmp     dword [rel dhcp_done], 0
    jne     .tcp_go
    call    net_dhcp_ensure
    test    eax, eax
    jnz     .tcp_dhcp_fail
.tcp_go:
    mov     edi, 1
    lea     rsi, [rel msg_tcp_conn]
    call    write_cstr
    mov     edi, ebx
    call    print_ip
    mov     edi, 1
    lea     rsi, [rel msg_colon]
    call    write_cstr
    mov     edi, 1
    mov     rsi, [rel tcp_cmd_port]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr
    mov     edi, ebx
    mov     esi, [rel tcp_cmd_port]
    mov     edx, 5000
    call    tcp_connect
    test    eax, eax
    jnz     .tcp_conn_fail
    mov     edi, 1
    lea     rsi, [rel msg_tcp_ok]
    call    write_cstr
    lea     rdi, [rel tcp_hello]
    call    str_len
    mov     rsi, rax
    lea     rdi, [rel tcp_hello]
    call    tcp_send_data
    test    rax, rax
    js      .tcp_send_fail
    lea     rdi, [rel tcp_cmd_buf]
    mov     esi, 512
    mov     edx, 5000
    call    tcp_recv_data
    test    rax, rax
    js      .tcp_recv_fail
    mov     [rel tcp_cmd_len], rax
    mov     edi, 1
    lea     rsi, [rel msg_tcp_got]
    call    write_cstr
    mov     edi, 1
    mov     rsi, [rel tcp_cmd_len]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_tcp_got2]
    call    write_cstr
    lea     rdi, [rel tcp_cmd_buf]
    mov     rsi, [rel tcp_cmd_len]
    call    console_write
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr
    call    tcp_close
    jmp     .handled
.tcp_bad:
    mov     edi, 1
    lea     rsi, [rel msg_tcp_usage]
    call    write_cstr
    jmp     .handled
.tcp_nic:
    mov     edi, 1
    lea     rsi, [rel msg_no_nic]
    call    write_cstr
    jmp     .handled
.tcp_dhcp_fail:
    mov     edi, 1
    lea     rsi, [rel msg_dhcp_fail]
    call    write_cstr
    jmp     .handled
.tcp_conn_fail:
    mov     edi, 1
    lea     rsi, [rel msg_tcp_connfail]
    call    write_cstr
    jmp     .handled
.tcp_send_fail:
    mov     edi, 1
    lea     rsi, [rel msg_tcp_sendfail]
    call    write_cstr
    call    tcp_close
    jmp     .handled
.tcp_recv_fail:
    mov     edi, 1
    lea     rsi, [rel msg_tcp_recvfail]
    call    write_cstr
    call    tcp_close
    jmp     .handled

; cmd_net_impl — shared /net printer
cmd_net_impl:
    mov     dil, VGA_ATTR_CYAN
    call    vga_set_color
    cmp     dword [rel nic_present], 0
    je      .nonic
    mov     edi, 1
    lea     rsi, [rel msg_net_mac]
    call    write_cstr
    call    print_mac
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr
    mov     edi, 1
    lea     rsi, [rel msg_net_ip]
    call    write_cstr
    mov     edi, [rel our_ip]
    call    print_ip
    mov     edi, 1
    lea     rsi, [rel msg_net_mask]
    call    write_cstr
    mov     edi, [rel our_mask]
    call    print_ip
    mov     edi, 1
    lea     rsi, [rel msg_net_gw]
    call    write_cstr
    mov     edi, [rel our_gw]
    call    print_ip
    mov     edi, 1
    lea     rsi, [rel msg_net_dhcp]
    call    write_cstr
    mov     edi, 1
    mov     esi, [rel dhcp_done]
    call    write_u64
    mov     edi, 1
    lea     rsi, [rel msg_nl]
    call    write_cstr
    ret
.nonic:
    mov     edi, 1
    lea     rsi, [rel msg_no_nic]
    call    write_cstr
    ret

; starts_with_net(rdi=str, rsi=prefix) -> eax 1/0 (local copy; helper.asm
; has its own — duplicated to keep the modules independent)
starts_with_net:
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

; ============================================================================
; Data
; ============================================================================
section .rodata
hex_digits:     db "0123456789abcdef"
e1000_ids:      dw 0x100E, 0x100F, 0x1010, 0x105E, 0x1075, 0x1076, 0x1077, 0x1078, 0x10D3, 0
msg_net_found:  db "[net] e1000 NIC up, MAC ", 0
msg_net_initfail: db "[net] e1000 init failed", 10, 0
msg_net_none:   db "[net] no e1000 NIC found (", 0
msg_net_none2:  db " PCI devices scanned); stack idle", 10, 0
msg_no_nic:     db "[net] no NIC available", 10, 0
msg_net_mac:    db "[net] MAC ", 0
msg_net_ip:     db "[net] IP ", 0
msg_net_mask:   db " mask ", 0
msg_net_gw:     db " gw ", 0
msg_net_dhcp:   db " dhcp ", 0
msg_dhcp_run:   db "[net] DHCP discover...", 10, 0
msg_dhcp_fail:  db "[net] DHCP failed (no lease)", 10, 0
msg_pci_hdr:    db "[pci] bus:dev.fn vendor:device class", 10, 0
msg_class_pre:  db " class ", 0
msg_two_spaces: db "  ", 0
msg_colon:      db ":", 0
msg_dot:        db ".", 0
msg_zero:       db "0", 0
msg_nl:         db 10, 0
msg_ping_pre:   db "[ping] ", 0
msg_ping_mid:   db " ... ", 0
msg_ping_timeout: db "timeout", 10, 0
msg_ping_usage: db "[ping] usage: /ping <a.b.c.d>", 10, 0
msg_ms_nl:      db " ms", 10, 0
msg_tcp_conn:   db "[tcp] connecting to ", 0
msg_tcp_ok:     db "[tcp] connected; sent hello, waiting for echo...", 10, 0
msg_tcp_got:    db "[tcp] received ", 0
msg_tcp_got2:   db " bytes: ", 0
msg_tcp_usage:  db "[tcp] usage: /tcp <a.b.c.d> <port>", 10, 0
msg_tcp_connfail: db "[tcp] connect failed", 10, 0
msg_tcp_sendfail: db "[tcp] send failed", 10, 0
msg_tcp_recvfail: db "[tcp] recv failed (timeout)", 10, 0
tcp_hello:      db "asm-llm tcp hello", 10, 0
cmd_net:        db "/net", 0
cmd_dhcp:       db "/dhcp", 0
cmd_pci:        db "/pci", 0
cmd_wifi:       db "/wifi", 0
cmd_ping_sp:    db "/ping ", 0
cmd_tcp_sp:     db "/tcp ", 0

section .bss
alignb 8
pit2_init:      resd 1
pit2_last:      resd 1
pit2_accum:     resq 1
global pci_dev_count
global pci_dev_table
pci_dev_count:  resd 1
pci_dev_table:  resb MAX_PCI_DEVS * 32
pci_tmp_hdr:    resb 1
scan_buses:     resb 64
scan_nbuses:    resd 1
scan_bidx:      resd 1

nic_present:    resd 1
e1000_base:     resq 1
rx_ring:        resq 1
tx_ring:        resq 1
rx_bufs:        resq 1
tx_buf:         resq 1
rx_next:        resd 1
tx_next:        resd 1

our_mac:        resb 6
our_ip:         resd 1
our_mask:       resd 1
our_gw:         resd 1

pkt_buf:        resb PKT_BUF_SIZE
icmp_reply_buf: resb 1600
icmp_tx_buf:    resb 64
udp_tx_buf:     resb 1500
udpq:           resb 4 * 1504
arp_cache:      resb 4 * 16
arp_rr:         resd 1
arp_tmp_sha:    resq 1
arp_tmp_spa:    resd 1
ip_id:          resw 1
ip_total:       resd 1
tmp_nh_mac:     resq 1

icmp_len:       resq 1
icmp_peer:      resd 1

udp_src_port:   resd 1
udp_dst_port:   resd 1
udp_len:        resd 1
udp_src_ip:     resd 1
ur_timeout:     resd 1
ur_deadline:    resq 1
wait_deadline:  resq 1
tx_deadline:    resq 1

ping_id:        resw 1
ping_seq:       resw 1
ping_target:    resd 1
ping_waiting:   resd 1
ping_done:      resd 1
ping_t0:        resq 1
ping_rtt:       resq 1

dhcp_done:      resd 1
dhcp_waiting:   resd 1
dhcp_resp_type: resd 1
dhcp_xid_wire:  resd 1
dhcp_yiaddr:    resd 1
dhcp_server:    resd 1
dhcp_mask:      resd 1
dhcp_gw:        resd 1

tcp_state:      resd 1
tcp_peer_ip:    resd 1
tcp_peer_port:  resw 1
tcp_local_port: resw 1
tcp_snd_una:    resd 1
tcp_snd_nxt:    resd 1
tcp_rcv_nxt:    resd 1
tcp_rst:        resd 1
tcp_fin:        resd 1
tcp_rx_flag:    resd 1
tcp_rx_len:     resd 1
tcp_rxbuf:      resb 1460
tcp_tx_buf:     resb 1600
tcp_in_seq:     resd 1
tcp_in_ack:     resd 1
tcp_in_hdrlen:  resd 1
tcp_in_flags:   resd 1
tcp_in_plen:    resd 1
tcp_in_pptr:    resq 1
tcp_seg_hdrlen: resd 1
tcp_cmd_port:   resq 1
tcp_cmd_len:    resq 1
tcp_cmd_buf:    resb 512
