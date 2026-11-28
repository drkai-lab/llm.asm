# Networking + Rust Helpers (kai/x395-net)

Adds three things to the bare-metal OS, staged so each layer is testable
without the next:

1. **Rust helper execution** (`helper.asm`) — freestanding Rust binaries
   (`x86_64-unknown-none`, static-PIE ELF) are carried as GRUB modules,
   registered by name at boot, loaded by a minimal ELF loader
   (PT_LOAD copy + `R_X86_64_RELATIVE`/RELR relocation, `DT_NEEDED`
   rejected), and run on a dedicated 256 KiB stack in ring 0. Helpers
   are trusted code — this is an extension mechanism, not a sandbox.
2. **A small network stack** (`net.asm`) — PCI enumeration, an e1000
   driver (legacy descriptor rings, polled), Ethernet / ARP / IPv4 /
   ICMP (echo reply + ping) / UDP (4-slot receive queue) / DHCP client /
   minimal TCP client. The stack is NIC-agnostic above the driver hooks;
   a future Wi-Fi driver only has to present Ethernet frames.
3. **Wi-Fi identification** (`wifi.asm`) — finds a wireless device
   (PCI class 0x0280 or a known Intel WLAN ID, incl. the X395's Intel
   Wireless-AC 9260, 8086:2526) in the PCI table; on Intel parts it
   enables MMIO and reads `CSR_HW_REV`/`CSR_GP_CNTRL`. Firmware load
   and everything past it is **not implemented** — see the design memo
   (`~/workspace/llm-os/NET-DESIGN.md`, in the project workspace) for
   the feasibility analysis and roadmap. QEMU has no Wi-Fi device
   model, so this stage is real-hardware-only and unverified.

## REPL commands

```
/helpers            list registered Rust helpers
/run <name> [args]  run a helper (other input is treated as a prompt)
/net                NIC / IP / DHCP state
/dhcp               run the DHCP client
/ping <ip>          ICMP echo with RTT
/tcp <ip> <port>    connect, send a hello line, print the echo
/pci                PCI device table
/wifi               Wi-Fi device identification + Intel CSR read
```

## Helper ABI v1

The kernel passes a pointer to a function table (offset = byte offset):

| off | field | signature |
|----:|-------|-----------|
| 0 | version | `u64` = 1 |
| 8 | puts | `fn(*const u8)` — NUL-terminated UTF-8 to console |
| 16 | write | `fn(*const u8, u64)` |
| 24 | now_ns | `fn() -> u64` |
| 32 | alloc | `fn(u64) -> *mut u8` — kernel arena bump allocator |
| 40 | net_info | `fn(*mut NetInfo)` |
| 48 | dhcp_ensure | `fn() -> i64` |
| 56 | udp_sendto | `fn(u16 src_port, u32 ip, u16 port, *const u8, u64 len) -> i64` |
| 64 | udp_recvfrom | `fn(u16 port, *mut u8, u64 cap, u64 timeout_ms, *mut u32 ip, *mut u16 port) -> i64` |
| 72 | ping | `fn(u32 ip, u64 timeout_ms) -> i64` (RTT ns, <0 on failure) |

Entry point: `_start(abi: *const HelperAbi, args: *const u8) -> i32`
called as an ordinary function; the return value is the exit code the
REPL reports. IPs are host-order `u32` (`a<<24|b<<16|c<<8|d`).

Sample helpers live in `06-rust-helpers/` (`hello`, `netprobe`) with a
shared `abi.rs`; build with `06-rust-helpers/build.sh`. To bundle
helpers into an ISO, pass `HELPER_MODULES="name=path/to.elf ..."` to
`scripts/mkiso.sh` — each module's GRUB module string (the file name
without extension) becomes the helper name. `scripts/mkiso_net_test.sh`
builds the standard verification ISO (0.6B Q4 + both helpers) to /tmp.

## Implementation notes (hard-won)

- **Deadlines live in memory, never in `rcx`.** Every wait loop pumps
  `net_poll()`; `rcx` is caller-saved and *will* be clobbered. An early
  version kept deadlines in `rcx` and every wait "timed out" on the
  very iteration that delivered the awaited packet.
- **Waits use a PIT channel-2 free-running clock** (`net_timer_ns`),
  not the TSC: per-vCPU TSC offsets make TSC deadlines unreliable on
  an SMP kernel.
- **Load/store widths must match variable declarations.** A qword load
  of a `resd` variable (e.g. `tcp_seg_hdrlen`) pulls the neighbouring
  dword into the high half and once turned a checksum loop into an
  effective hang. `cksum` additionally masks its length to 32 bits.
- The Internet checksum (`cksum`) uses canonical big-endian word
  semantics; pseudo-header seeds are `(ip>>16) + (ip & 0xFFFF)` per
  address + protocol + length, and producers store `not` + byte-swap.

## Verification (2026-11-28, QEMU + OVMF + TCG, e1000)

- `/run hello` prints its lines and exits with code 7; the registry
  lists both bundled helpers.
- DHCP against QEMU user-net (slirp): lease 10.0.2.15/24, gw 10.0.2.2.
  `/ping` reports RTT; `/tcp` to a host echo server completes
  connect → send → ACK → echo receive.
- UDP echo through slirp could not be exercised in the development
  sandbox (slirp answers ICMP net-unreachable; host UDP sockets are
  restricted there). The UDP send/receive path — including the
  receive queue — was instead verified end-to-end against an
  independent Python peer speaking raw Ethernet (ARP/DHCP/ICMP/UDP)
  over QEMU's socket netdev: `netprobe` reports **ALL OK**.
- Inference still generates coherently with the stack linked in.
