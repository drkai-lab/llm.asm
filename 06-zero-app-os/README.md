# 06 · Zero-App Ephemeral OS (116 KB Pure x86-64 NASM)

> **0 preinstalled apps. 0 GB disk. 0 lines of C. 0 `gcc` calls. 119,256 bytes of handwritten x86-64 NASM that boots a 2.5B LLM on bare-metal CPU, writes playable x86-64 assembly apps at runtime, and self-heals Ring-0 `#PF`/`#UD` faults in ~0.3s.**

- **Pre-trained weights (`BF16`, `Q8_0` GGUF, bare-metal NVDIMM `.zappm`) + ready-to-boot 12 MB ISO:** [`huggingface.co/alesha-pro/I-Deleted-Linux-ZeroApp-2B`](https://huggingface.co/alesha-pro/I-Deleted-Linux-ZeroApp-2B)
- **Kernel ELF:** `119,256` bytes (`116 KB`) across `19,363` lines of handwritten x86-64 NASM (`src/*.asm`, `src/*.inc`), plus the shared xHCI driver `../shared/usb2ps2.asm` (1,784 lines)
- **Base model:** `openbmb/MiniCPM5-2B` fine-tuned with SFT + 120-step live QEMU KVM GRPO + `v2.1` arcade pass

---

## Live Screenshots (0 GB Disk, 0% GPU)

| `flappy bird` (0-shot, 1,595 tok, 230 instr, 1,074 B) | `arkanoid` (0-shot, 1,243 tok, 177 instr, 755 B) |
| :---: | :---: |
| ![Flappy Bird generated on bare-metal CPU](assets/flappy_bird.png) | ![Arkanoid generated on bare-metal CPU](assets/arkanoid.png) |
| **Ring-0 `#PF` Hardware Trap HUD** | **27-Color Emerald Mandelbrot after 10-tok `PATCH` (~0.3s)** |
| ![Ring-0 Page Fault diagnostic HUD](assets/ring0_pf_hud.png) | ![Emerald Mandelbrot recovered at 60 Hz](assets/emerald_mandelbrot_patched.png) |

---

## Build From Source (Pure NASM, Zero `gcc`)

Requires `nasm` and GNU `binutils` (`ld`, `objcopy`). Optional for ISO: `grub-mkrescue`, `xorriso`, `mtools`.

```bash
cd 06-zero-app-os
make          # builds build/zero-app-os.elf (119,256 bytes)
make iso      # builds build/zero-app-os.iso (11.6 MB bootable GRUB2 ISO)
```

---

## Boot in QEMU KVM (10 Seconds)

### 1. Download bare-metal `Q8_0` weights (~2.50 GiB)

```bash
hf download alesha-pro/I-Deleted-Linux-ZeroApp-2B \
  zappm/minicpm5-2b-zeroapp-v21-q8_0.zappm \
  --local-dir .
```

### 2. Boot with NVDIMM weight mapping (0 GB disk, 0% GPU)

Requires an x86-64 CPU with **AVX2 + FMA + F16C**:

```bash
qemu-system-x86_64 -enable-kvm -cpu host \
  -machine pc,nvdimm=on \
  -smp 16 \
  -m 3G,slots=2,maxmem=8G \
  -vga std \
  -object memory-backend-file,id=zmodel,mem-path=zappm/minicpm5-2b-zeroapp-v21-q8_0.zappm,size=2684620800,readonly=on \
  -device nvdimm,id=nv1,memdev=zmodel,unarmed=on \
  -kernel build/zero-app-os.elf
```

To boot through GRUB2 instead of `-kernel`, replace `-kernel build/zero-app-os.elf` with `-cdrom build/zero-app-os.iso`.

**Real hardware / UEFI:** write the ISO to a USB stick (`dd if=build/zero-app-os.iso of=/dev/sdX bs=4M conv=fsync`) and boot it in UEFI or BIOS mode. GRUB hands the kernel a linear framebuffer through the Multiboot header (the firmware's GOP on UEFI, a VBE mode on BIOS), and `fb_init` uses it when it is exactly 1024x768, 32 bpp, pitch 4096. Otherwise, and with `-kernel` under QEMU, it programs the Bochs VGA card as before. On UEFI machines the firmware's USB-to-PS/2 emulation is usually off, so `../shared/usb2ps2.asm` drives a USB keyboard and mouse directly (xHCI, boot protocol, no hubs) and feeds the same PS/2 byte path. Model weights are found as a Multiboot module or an NVDIMM. GRUB often cannot find one contiguous 2.5 GiB block below 4 GiB (`error: out of memory`), so `scripts/mkiso.sh` bundles a model larger than `ZAPP_CHUNK_MB` (default 512) MiB as several modules, and the kernel maps them back into one contiguous range (up to 3 GiB).

### 3. Boot on Proxmox VE (Diskless VM, 0 GB Storage)

Copy `minicpm5-2b-zeroapp-v21-q8_0.zappm` and `zero-app-os.elf` to `/var/lib/vz/zero-app-os/` on the Proxmox host, create a VM with **0 GB disk**, `cpu: host`, `cores: 16`, `memory: 3072`, `vga: std`, `bios: seabios`, and add:

```ini
args: -machine type=pc+pve0,nvdimm=on -m 3G,slots=2,maxmem=8G -object memory-backend-file,id=zmodel,mem-path=/var/lib/vz/zero-app-os/minicpm5-2b-zeroapp-v21-q8_0.zappm,size=2684620800,readonly=on -device nvdimm,id=nv1,memdev=zmodel,unarmed=on -kernel /var/lib/vz/zero-app-os/zero-app-os.elf
```

### 4. Interactive Console (`zero-app>`)

- **Zero-shot generated games:** type `flappy bird`, `tetris`, `arkanoid`, `pong`, `dino`, or `falling sand` and press Enter. The model streams raw x86-64 assembly into the Ring-0 micro-assembler (`src/uasm.asm`) and executes it inside a hardware-isolated Ring-3 `W^X/NX` sandbox (`src/sandbox.asm`).
- **Instant Ring-0 `#PF`/`#UD`/`#DE` self-healing demos:** press `1` through `5` + Enter (Ocean Waves, 27-color Emerald Mandelbrot, Cyan Matrix Rain, 28-color Blue Mandelbrot, Canary Crossing).
- Press **`ESC`** at any time to kill the sandbox and return to `zero-app>`.

---

## Pure NASM vs GCC `-O3` & Prefix KV-Cache

Porting the final 3 C modules (`zapp_smp`, `zapp_llm`, `zapp_ai`) to handwritten NASM shrank the kernel by **37.6%** (`181 KB` -> `115,160 B`), matched C greedy output **byte-for-byte**, beat `GCC -O3` on both prefill and decode, and added a bare-metal Longest-Common-Prefix (LCP) KV-Cache.

![Pure NASM vs GCC -O3 and Prefix KV-Cache speedup](assets/02_pure_asm_vs_gcc_kvcache.png)

| Benchmark (20T AMD EPYC 7642, `Q8_0`, 0% GPU) | C+ASM (`GCC -O3`) | 100% Pure NASM | Delta |
| :--- | :---: | :---: | :---: |
| Kernel ELF size | `181 KB` | **`115,160 B` (`113 KB`)** | **`-37.6%`** |
| Prefill throughput | `248.7 tok/s` | **`277.6 tok/s`** | **`+11.6%`** |
| Decode throughput | `34.3 tok/s` | **`37.6 tok/s`** | **`+9.6%`** |
| 2,354-token Prefix KV-Cache (cold -> warm) | `13,277 ms` | **`93 ms`** | **`142.8x faster`** |

---

## RL Training (4x RTX 3090 + 16 Live QEMU KVM Oracles)

Pure SFT collapsed on held-out prompts (`0/32` compiled) due to unrolled memory-loop repetition. Running 120 steps of GRPO against 16 live QEMU KVM oracles (verifying assembly, 60-frame Ring-3 survival, multicolor animation, and input response) plus a `v2.1` QEMU-verified arcade pass fixed both zero-shot generation and surgical Ring-0 `PATCH` repair.

![Zero-App OS RL and GRPO training metrics](assets/01_rl_grpo_metrics.png)

- Held-out 0-shot `compile_ok`: `0.0%` (SFT) -> **`56.2%`** (GRPO step 90)
- Validation closed-loop `pass@6`: `0.0%` -> **`24.7%`** across 73 prompts
- Ring-0 surgical `PATCH@1`: **`100%`** on `#DE` divide-by-zero and `#PF` null deref, **`87.5%`** on `#UD` and `#PF` framebuffer guard (avg `11.8` tokens, ~0.3s)
- `v2.1` arcade pass: validation `PATCH@1 = 90.0%` (`18/20`), token accuracy **`93.04%`** (`eval_loss = 0.2427`)

---

## Source Layout

- `src/boot.asm`, `src/ap_trampoline.asm`, `src/zapp_smp.asm` - Multiboot entry, 64-bit Long Mode, APIC SMP wake-up, 64B cache-line barrier, idle `HLT`
- `src/zapp_llm.asm`, `src/avx_asm.asm` - 5,647-line pure NASM `MiniCPM5-2B` `Q8_0` AVX2+FMA+F16C inference engine with LCP Prefix KV-Cache
- `src/zapp_ai.asm`, `src/zapp_demos_broken.inc` - NVDIMM loader, split-screen HUD, 6-step Ring-0 `PATCH` loop, presets `1..7`
- `src/uasm.asm`, `src/sandbox.asm` - In-kernel x86-64 micro-assembler + Ring-3 `W^X/NX` hardware sandbox and `#PF`/`#UD`/`#DE` trap handler
- `src/kernel.asm`, `src/drivers.asm`, `src/frame160.asm`, `src/demos.asm` - Shell, PS/2 keyboard/mouse, VGA/framebuffer, 160x120 4x scaler
- `scripts/` - GRUB2 ISO builder (`mkiso.sh`), NVDIMM weight packer (`pack_zapp_model.py`), QEMU verification suite (`verify_qemu.py`, `verify_stage3.py`, `qemu_validator.py`)
- `train/` - SFT & QEMU-oracle GRPO training scripts and YAML configs

---

## Remote backend (OpenAI-compatible) and NICs

`make` is still pure NASM. With no remote flags the on-device MiniCPM5-2B path is unchanged. `make NET=1` also links [lwIP](https://savannah.nongnu.org/projects/lwip/) (BSD-3-Clause) and [BearSSL](https://bearssl.org/) (MIT) and a legacy virtio-net driver. That is the only build that calls `gcc`. No GPL code is imported. The kernel license stays MIT; the lwIP and BearSSL notices are in `third_party/`.

Generation and the fault `PATCH` loop both go through `zapp_complete` (`src/remote.asm`). `backend=builtin` (the default) jumps straight to `zapp_llm_generate_raw`. `backend=remote` tries the selected transport and, if that fails and a model is actually loaded, falls back to MiniCPM. `remote_only=1` never calls the on-device model. That is the T100TAL mode: Bay Trail has no AVX2/FMA/F16C and not enough RAM for the 2.5 GiB weights.

| Transport | What it uses | When |
|---|---|---|
| `bridge` (default) | COM2 `0x2F8` framed protocol, host runs `host/zero_remote/bridge.py` | QEMU / Proxmox. TLS stays in the host OpenAI client. |
| `net` | lwIP + BearSSL over virtio-net (`NET=1`) | Same TCP path a future Wi-Fi driver would feed. |
| `wifi` | Alias of `net`, plus an honest "association is not implemented" line | Real radios are identified, not joined. |

Shell (also accepted with a leading `/`):

```text
backend builtin|remote
transport bridge|net|wifi
endpoint https://host:port/v1
model <name>
apikey <key>          # RAM only, never printed, never committed
remote                # status
net                   # DHCP address, or "stack not linked"
pci                   # vendor:device class:subclass
wifi                  # wireless / SDHCI notes
```

Cmdline examples: `backend=remote`, `remote_only=1`, `transport=net`, `endpoint=http://10.0.2.2:8080/v1`, `model=mock-asm`, `apikey=...`, `patchmode=on`. The host bridge reads `ZERO_API_BASE`, `ZERO_API_KEY` (or `OPENAI_API_KEY`), and `ZERO_MODEL` when the kernel sends `-`.

```bash
cd 06-zero-app-os
make                              # pure NASM, built-in model + serial bridge
make NET=1                        # + lwIP, BearSSL, virtio-net
cd host && uv sync
# QEMU user-net. Plain HTTP is what the automated test drives; see limitations.
uv run --project host python host/zero_remote/mock_openai.py --host 0.0.0.0 --port 8080
qemu-system-x86_64 -cpu max -m 512M -nic none \
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0,disable-modern=on \
  -kernel build/zero-app-os.elf \
  -append "remote_only=1 backend=remote transport=net endpoint=http://10.0.2.2:8080/v1 model=mock-asm apikey=sk-test"
```

Serial bridge (works with the pure `make` kernel; COM1 is the console, COM2 is the bridge):

```bash
export ZERO_API_BASE=http://127.0.0.1:8080/v1 ZERO_API_KEY=sk-test ZERO_MODEL=mock-asm
uv run --project host python host/zero_remote/bridge.py --port 4546
qemu-system-x86_64 -cpu max -m 512M -display none \
  -serial stdio \
  -serial tcp:127.0.0.1:4546,server=off,nodelay=on \
  -kernel build/zero-app-os.elf \
  -append "backend=remote transport=bridge"
```

Proxmox can pass the same second serial as a `socket` or a pty and run the bridge on the host. The API key stays in the host environment.

### Framebuffer, 32-bit UEFI, keyboard

The GOP/VBE framebuffer is used when it is 32 bpp direct color, at least 640x480, and inside the identity map. Pitch may be wider than `width*4` (the T100 panel is 1366x768). Otherwise the kernel still programs Bochs to 1024x768. `scripts/mkiso.sh` asks GRUB for `1440x900x32`, then `1366x768x32`, then `1024x768x32`. With `grub-efi-ia32-bin` and `grub-efi-amd64-bin` installed, `grub-mkrescue` embeds **bootia32.efi** (T100TAL's 32-bit UEFI loads the 64-bit kernel through Multiboot) and **bootx64.efi** (X395). A second menu entry passes `remote_only=1 backend=remote transport=net`.

There is no hard dependency on PS/2. If port `0x64` reads as `0xFF`, the 8042 setup is skipped. `../shared/usb2ps2.asm` still polls xHCI and feeds the same keyboard path, which covers the T100 dock keyboard. A USB keyboard is the fallback if the dock hub is not in boot protocol.

### Wi-Fi: what is real, what is not

On boot the kernel scans PCI and prints `vendor:device class:subclass`, plus `rev` and `subsys` on network and SDHCI functions. It then prints one line per confirmed target and says whether that exact ID was in the scan.

Confirmed on the machines:

| Machine | Device | ID the boot log matches |
| --- | --- | --- |
| X395 `20NLS0CM00`, Ryzen 5 PRO 3500U, 13.9 GB (AVX2/FMA/F16C, the built-in model can run) | Intel Wireless-AC 9260 160 MHz | `8086:2526` subsys `8086:0014` rev `29`. OpenBSD driver is **iwm(4)** with firmware `iwm-9260`, not iwx(4). Linux firmware is `iwlwifi-9260-th-b0-jf-b0-*.ucode`. |
| X395 | Realtek RTL8168 GbE | `10ec:8168` subsys `17aa:5126` rev `0e`. OpenBSD driver is re(4). |
| T100TAL, Atom Z3735D, 32-bit UEFI | Broadcom BCM43340/2 on SDIO (module AP6234) | SDIO vendor `02d0` device `a94d`. F1 signature at `0x18000000` is `0x1602a94c` (chip `0xa94c`, rev 2). Functions `:1` and `:2` are WLAN, `:3` is Bluetooth (class `02`). Firmware `brcmfmac43340-sdio.bin` (no clm_blob). |

The T100TAL SDIO host is ACPI `sdhci_acpi` (Bay Trail). It is not a PCI network function, and on that board it is not the PCI SDHCI IDs `8086:0f14` / `0f16` / `0f50`. Those PCI IDs are still labeled if some other machine has them. The only wired NIC Linux saw on the T100TAL was a USB ethernet (`enp0s20u1c2`).

### MacBook Air Mid 2012 13-inch (A1466, MacBookAir5,2)

The wireless card is a Broadcom BCM43224, PCI `14e4:4353` (Apple AirPort Extreme). Linux `brcmsmac` lists that ID, along with `14e4:0576` for the same chip, BCM4313 `14e4:4727`, and BCM43225 `14e4:4357`. It is not a BCM4331 or a BCM4360. An Arch thread on a MacBook Air 5,2 shows `lspci` as `BCM43224 [14e4:4353]`, and a Trisquel thread on the 2012 13-inch names the same chip.

`brcmsmac` loads `brcm/bcm43xx-0.fw` and `brcm/bcm43xx_hdr-0.fw` from linux-firmware (version 610.812). The licence file is `LICENCE.broadcom_bcm43xx`: redistributable, unmodified, for use with the Broadcom chip it was built for. There is no separate N-PHY blob. The N-PHY microcode is section index 10 inside `bcm43xx-0.fw`. Pass both files as Multiboot modules. Do not commit them.

`net/brcms_fw.c` walks that header the same way `brcms_ucode_init_buf` does, and the PCI probe prints `[brcmsmac] BCM43224 14e4:4353`. The rest of `brcmsmac` (`main.c`, `phy/phy_n.c`) binds through Linux `bcma`, and `bcma` is GPL-2.0-only, so it is not linked. `wifi scan` cannot start the radio until that bus path exists. `b43` is the OSS driver for BCM4331, and `brcmfmac` for BCM4360. Neither is this card.

Ivy Bridge has AVX and does not have AVX2, FMA, or F16C. The GRUB default for this image is `remote_only`. The builtin entry still exists. `zapp_ai_init` prints `[ai] CPU has no AVX2+FMA+F16C; on-device MiniCPM5-2B is disabled.` and does not enter the AVX2 engine. There is no built-in Ethernet port. GRUB asks for `1440x900x32` first. Apple EFI is 64-bit, so the boot file is `bootx64.efi`. Hold Option at power-on and choose the USB disk.

The internal keyboard is USB on the Panther Point EHCI controller, not xHCI and not PS/2. `net/ehci_hid.c` polls a high-speed HID boot keyboard on an EHCI root port. A full-speed keyboard behind the internal high-speed hub needs split transactions, which are not implemented, so the built-in keyboard may not type after GRUB exits. GRUB's own USB drivers still run the menu.

```bash
TARGET=mba2012 FW_BRCMSMAC=/path/bcm43xx-0.fw \
  FW_BRCMSMAC_HDR=/path/bcm43xx_hdr-0.fw \
  OUT=/opt/cursor/artifacts/mba2012.iso bash scripts/mkimage.sh
```

Write the stick with `dd`, Rufus in DD mode, or balenaEtcher. Rufus ISO mode breaks the UEFI boot.

The board NVRAM is not a file in `/lib/firmware`. Linux read EFI variable `nvram`, GUID `74b00bd9-805a-4d61-b51f-43268123d113` (`brcmf_fw_nvram_from_efi`). Strip the 4-byte efivarfs attribute header:

```bash
EFI=/sys/firmware/efi/efivars/nvram-74b00bd9-805a-4d61-b51f-43268123d113
dd if="$EFI" bs=1 skip=4 of=brcmfmac43340-sdio.ASUSTeK-T100TAL.txt
grep -E '^(manfid|prodid|vendid|devid|boardtype|boardrev)=' brcmfmac43340-sdio.ASUSTeK-T100TAL.txt
```

The extracted text starts with `manfid=0x2d0`, `prodid=0x0653`, `vendid=0x14e4`, `devid=0x4386`, `boardtype=0x0653`, `boardrev=0x1203`, and the header names AP6234. Pass that file and `brcmfmac43340-sdio.bin` as Multiboot modules when the bwfm port loads firmware. The NVRAM is board calibration, not an API key. It is not committed here.

`make NET=1` links OpenBSD `iwm(4)` (`third_party/openbsd/dev/pci/if_iwm.c`), OpenBSD `re(4)` (`third_party/openbsd/dev/ic/re.c`, `if_re_pci.c`), and the OpenBSD `net80211` sources that implement scan, association, the WPA2 4-way handshake (`ieee80211_pae_input.c`, PBKDF2 in `net/wpa_kdf.c`, CCMP in `ieee80211_crypto_ccmp.c`). The iwm headers are dual BSD/GPLv2; this tree uses the BSD grant. `re.c` keeps the Bill Paul BSD header from upstream. `net/obsd` is the shim (mbuf, bus_dma, PCI config, polled IRQ, one sleeper).

The boot page tables identity-map `0..12 GiB`. DMA addresses are those pointers. `bus_dmamem_alloc` panics if a buffer would sit outside that window. A memory BAR at or above `0xC0000000` is switched to uncacheable 2 MiB pages so device registers are not write-back; the framebuffer's other pages stay write-back. There is no IOMMU.

When the PCI scan sees `8086:2526`, it calls `iwm_attach` and binds the interface to an lwIP netif. After net80211 decapsulates a data frame to Ethernet, `if_input` copies it into lwIP. lwIP transmit builds an Ethernet mbuf and calls `if_output` (`ieee80211_output` → `iwm_start` → `ieee80211_encap`). Link-up starts DHCP. The next TCP connect waits up to 15 seconds for an address. The local APIC timer (1 kHz) calls `obsd_poll` every 16 ms, and the HTTPS receive loop calls it too, so the radio is serviced during a long generation and not only while the keyboard loop spins. Up to four interrupt handlers are polled (iwm and re together). MSI mapping returns "not supported"; the driver falls back to this poll.

Console: `wifi scan`, `wifi connect <ssid> <pass>`, `wifi status`. The passphrase is turned into a PSK with PBKDF2-HMAC-SHA1 (4096 rounds) and stored in `ic_psk`. Firmware is loaded by `loadfirmware("iwm-9260-46")` from a Multiboot module whose command string contains `9260` or `iwm-9260-46`. Pass `iwlwifi-9260-th-b0-jf-b0-46.ucode` (do not commit it).

`re(4)` attaches on `10ec:8168`, `10ec:8169`, or `10ec:8139` and uses a second lwIP netif. Wi-Fi becomes the default when its link comes up. The PHY path is a BMSR link poll inside `mii_tick`, not OpenBSD's full MII state machine. QEMU has no 8168, so this driver is compile-and-link only.

Every boot prints `[safety] read-only boot: no storage drivers, no EFI var writes`. There is no NVMe, AHCI, USB mass-storage, or EFI `SetVariable` path. `sdmmc_mem.c` is not linked, so the SD memory-card read and write functions are absent. `sdhc` attaches only when `\_SB.SDHB` has `_HID` `INT33BB`. HID `80860F14` (eMMC `SDHA` and the SD slot `SDHC`) is printed and its `_PS0` is not run. GRUB's config does not call `save_env`.

`bwfm(4)` SDIO, `sdhc`, and the `sdmmc` core are linked in the `NET=1` kernel. SCSI and FDT are not. The task thread and `kthread` calls are cooperative: discovery runs inline, and the APIC poll drives `sdhc_intr`. When `lai` finds `\_SB.SDHB` (`INT33BB`), the kernel runs `GPO2._REG`, `SDHB._PS0`, and `BRCM._PS0`, then `sdhc_host_found` on the `_CRS` window. On the T100TAL that window is `0x90905000` length `0x1000`, IRQ 46 (Linux `mmc0`, Broadcom functions `mmc0:0001:1` and `:2`). The OOB IRQ 73 is optional; command completion is polled. `sdhci=0x90905000` is the override when `_CRS` returns a zero base. QEMU's DSDT has no `INT33BB`, so this path does not run there. Firmware `brcmfmac43340-sdio.bin` and an NVRAM text whose module name contains `43340` and `.txt` are read from Multiboot modules. `wifi scan`, `wifi connect`, and `wifi status` use that interface once it attaches, through the same lwIP netif as iwm.

GRUB uses Multiboot2 so the kernel receives the ACPI RSDP (tags 14 and 15) and the EFI system table. `qemu -kernel` still uses the Multiboot1 header. managarm `lai` (MIT) builds the namespace from that RSDP. On QEMU it prints `_HID` values such as `PNP0A03` and a `_CRS` I/O range.

Ready-to-flash images (firmware paths are environment variables, never committed):

```bash
TARGET=x395 FW_9260=/path/iwlwifi-9260-th-b0-jf-b0-46.ucode bash scripts/mkimage.sh
TARGET=t100tal FW_BCM=/path/brcmfmac43340-sdio.bin \
  NVRAM=/path/brcmfmac43340-sdio.ASUSTeK-T100TAL.txt bash scripts/mkimage.sh
```

`iwx(4)` for AX200/AX210 is not linked.

### Real-hardware checklist

Write the ISO to a USB stick. Serial console is COM1 at 115200. Boot the `NET=1` image. On the T100TAL pick the GRUB entry `remote_only=1`.

X395:

1. Confirm `8086:2526` and `[iwm] 8086:2526 ... attaching OpenBSD iwm(4)`. If the firmware module is missing, the log says it could not read `iwm-9260-46`.
2. `wifi status`, then `wifi scan`, then `wifi connect <ssid> <pass>` (no spaces in the SSID or the passphrase).
3. Wait for `[net] iwm0 link up, dhcp`. Then a remote prompt should resolve DNS and open HTTPS. Public HTTPS still needs that server's root in the BearSSL trust anchors; the image only has the QEMU test CA.
4. Optional wired check: `10ec:8168` and `[re] ... attaching OpenBSD re(4)`, then `[net] re0 link up, dhcp`. Wi-Fi takes the default route when it links.

T100TAL:

1. The log names `INT33BB`, `[bwfm] INT33BB SDIO MMIO 90905000`, and then the card. `wifi connect` is wired to that interface. Association on the air is still untested.
2. The internal keyboard is USB HID. PS/2 is skipped when port `0x64` reads `0xFF`.
3. Extract NVRAM with the `dd` command above and pass it as `NVRAM=` so the module name contains `43340` and `.txt`.

### Limits (tested vs not)

Tested in QEMU without KVM: pure `make` boots and prints the `[hw]` lines (this machine has neither the 9260, the RTL8168, nor the SDIO function); `remote_only` skips the local model; virtio-net DHCP `10.0.2.15`. HTTPS `POST /v1/chat/completions` against the TLS 1.2 mock (`https://10.0.2.2:8443/v1`, test CA) reports `[STAGE3_GEN] PASS` and, after a Ring-0 `#PF`, `[STAGE3_REPAIR] PASS`. BearSSL is built with `-DBR_AES_X86NI=0 -DBR_SSE2=0` because the AES-NI/SSE2 code takes `#GP` on this kernel. lwIP DNS uses the QEMU resolver `10.0.2.3`. No public root is bundled. Host checks: PBKDF2 RFC 6070 and the IEEE passphrase `password`/`IEEE`, AES-CMAC RFC 4493, a 64-byte Ethernet mbuf loopback, SDIO CMD52/CMD53 argument bits against the SD spec, the NVRAM newline conversion, and the T100TAL NVRAM text (`manfid=0x2d0`, `boardtype=0x0653`, AP6234) when that file is passed to `build/nvram_check`. The host DSDT test seeds GNVS `SI0A` with `0x90905000` and expects SDHB memory `0x90905000`, length `0x1000`, IRQ 46, and BRCM OOB IRQ 73. Not run on the X395 or the T100TAL: iwm firmware load, scan, the 4-way handshake on the air, DHCP or HTTPS over the radio, RTL8168 packets, and BCM43340 SDIO command completion. `bwfm(4)` is in the `NET=1` binary and is called only when `INT33BB` is in the namespace. The COM2 bridge remains the pure-NASM path (`host/zero_remote/bridge.py`).

---

## リモートバックエンドと NIC（日本語）

`make` は従来どおり純粋な NASM です。フラグを付けない起動では MiniCPM5-2B の経路は変わりません。`make NET=1` のときだけ lwIP（BSD-3-Clause）と BearSSL（MIT）と legacy virtio-net を `gcc` でリンクします。GPL のコードは入れていません。

生成と `#PF`/`#UD` の `PATCH` ループはどちらも `zapp_complete` を呼びます。`backend=builtin`（既定）は内蔵モデルだけです。`backend=remote` は選んだ輸送に失敗し、かつ重みがロード済みのときだけ内蔵モデルへ戻します。`remote_only=1` は内蔵モデルを呼びません。T100TAL（Bay Trail、AVX2 なし、RAM 約 1.8 GB、32-bit UEFI）向けです。

- `transport=bridge` … COM2。ホストの `bridge.py` が OpenAI 互換 HTTPS を代行します（QEMU / Proxmox）。
- `transport=net` … `NET=1` の lwIP + BearSSL。iwm と re は復号後の Ethernet フレームをここに渡します。
- `transport=wifi` … `net` と同じです。接続できたとは表示しません。

コンソール: `backend`, `transport`, `endpoint`, `model`, `apikey`（RAM のみ。ログにもリポジトリにも残しません）, `remote`, `net`, `pci`, `wifi`。

フレームバッファは 32 bpp の GOP/VBE なら 1366x768 を含む任意サイズを受け、pitch は `width*4` より広くて構いません。`grub-efi-ia32-bin` 入りの `make iso` は **bootia32.efi** を含め、T100 の 32-bit UEFI から 64-bit カーネルを Multiboot で起動します。X395 は **bootx64.efi** です。PS/2 が無い（ステータスが `0xFF`）ときは 8042 を飛ばし、既存の xHCI HID（`usb2ps2.asm`）でドックの USB キーボードを読みます。

起動時の PCI 走査は `vendor:device`、ネットワークと SDHCI については `rev` と `subsys` を出し、確定した ID がその走査に在ったかを `[hw]` 行で示します。

- X395（`20NLS0CM00`、Ryzen 5 PRO 3500U、13.9 GB、AVX2/FMA/F16C あり。内蔵モデルは載せられる）: Intel Wireless-AC 9260 は `8086:2526` subsys `8086:0014` rev `29`。OpenBSD では **iwm(4)**（ファームウェア `iwm-9260`）で、iwx(4) ではない。Linux ファームウェアは `iwlwifi-9260-th-b0-jf-b0-*.ucode`。有線は RTL8168 `10ec:8168` subsys `17aa:5126` rev `0e`（OpenBSD re(4)）。
- T100TAL（Atom Z3735D、32-bit UEFI）: Broadcom BCM43340/2、SDIO `02d0:a94d`。F1 シグネチャ `0x18000000` = `0x1602a94c`（chip `0xa94c` rev 2）。関数 `:1` `:2` が WLAN、`:3` が Bluetooth。ファームウェア `brcmfmac43340-sdio.bin`（clm_blob は不要）。SD ホストは ACPI の `sdhci_acpi` で、PCI のネットワークではない。NVRAM はファイルではなく EFI 変数 `nvram`（GUID `74b00bd9-805a-4d61-b51f-43268123d113`）。属性 4 バイトを除いて取り出す:

```bash
EFI=/sys/firmware/efi/efivars/nvram-74b00bd9-805a-4d61-b51f-43268123d113
dd if="$EFI" bs=1 skip=4 of=brcmfmac43340-sdio.ASUSTeK-T100TAL.txt
```

`make NET=1` は OpenBSD の `iwm(4)` と `re(4)` と `net80211`（スキャン、アソシエーション、WPA2 4-way、CCMP）をリンクする。`8086:2526` で `iwm_attach`、`10ec:8168` で `re_attach`。net80211 が Ethernet に戻したフレームは lwIP へ、送信は `if_output` から iwm へ戻る。リンクが上がると DHCP を始める。APIC タイマが 16 ms ごとに `obsd_poll` するので、長い生成の間も無線を回す。DMA は 0..12 GiB の恒等マップで、範囲外は panic。0xC0000000 以上のメモリ BAR はキャッシュ不可にする。コンソールは `wifi scan`、`wifi connect <ssid> <pass>`、`wifi status`。パスフレーズは PBKDF2-HMAC-SHA1（4096 回）。ファームウェアは Multiboot モジュール（`iwlwifi-9260-th-b0-jf-b0-46.ucode`。git には入れない）。

```bash
TARGET=x395 FW_9260=/path/iwlwifi-9260-th-b0-jf-b0-46.ucode bash scripts/mkimage.sh
TARGET=t100tal FW_BCM=/path/brcmfmac43340-sdio.bin NVRAM=/path/nvram.txt bash scripts/mkimage.sh
```

### MacBook Air Mid 2012 13インチ（A1466、MacBookAir5,2）

無線は Broadcom BCM43224、PCI `14e4:4353` です。Linux の `brcmsmac`（ISC）がこの ID を扱います。BCM4331 でも BCM4360 でもありません。ファームウェアは linux-firmware の `brcm/bcm43xx-0.fw` と `brcm/bcm43xx_hdr-0.fw`（ライセンス `LICENCE.broadcom_bcm43xx`）で、Multiboot モジュールとして渡します。N-PHY のマイクロコードはその中の索引 10 です。`bcma` バスは GPL-2.0 なのでリンクしていません。そのため `[brcmsmac]` はカードとファームウェアを表示しますが、電波のスキャンはまだ始まりません。

CPU は Ivy Bridge で AVX はあり、AVX2/FMA/F16C はありません。GRUB の既定は `remote_only` です。builtin を選ぶと `[ai] CPU has no AVX2+FMA+F16C` と出て内蔵モデルには入りません。有線 LAN はありません。画面は `1440x900x32` を先に要求します。起動は 64-bit の `bootx64.efi` です。電源投入時に Option キーを押して USB を選びます。

内蔵キーボードは EHCI 上の USB HID です。xHCI の `usb2ps2` では届きません。`ehci_hid.c` はルートポートの高速ブートキーボードを読みます。内蔵キーボードが高速ハブの先のフルスピードだとスプリット転送が要り、それは未実装です。GRUB のメニューは GRUB 自身の USB で操作できます。

```bash
TARGET=mba2012 FW_BRCMSMAC=/path/bcm43xx-0.fw \
  FW_BRCMSMAC_HDR=/path/bcm43xx_hdr-0.fw bash scripts/mkimage.sh
```

起動のたびに `[safety] read-only boot: no storage drivers, no EFI var writes` を出します。NVMe、AHCI、USB マスストレージ、EFI の SetVariable はありません。`sdmmc_mem.c` はリンクせず、SDHCI は `_HID` が `INT33BB` の `\_SB.SDHB` にだけ接続します。`80860F14`（eMMC と SD カード）の `_PS0` は実行しません。GRUB は `save_env` を呼びません。

GRUB は Multiboot2 です。`qemu -kernel` は Multiboot1 のままです。`lai`（MIT）が RSDP から名前空間を作り、QEMU では `_HID`（例 `PNP0A03`）と `_CRS` を出します。T100TAL の WLAN SDIO ホストは `\_SB.SDHB`（`INT33BB`）で、実機の MMIO は `0x90905000` 長さ `0x1000`、IRQ 46 です。`NET=1` は `bwfm(4)` と `sdhc`/`sdmmc` をリンクし、`INT33BB` が見つかったときだけ接続します。`sdhci=0x90905000` は `_CRS` のベースが 0 のときの上書きです。OOB IRQ 73 は使わず、SDHCI の完了はポーリングです。ファームウェア `brcmfmac43340-sdio.bin` と `43340` を含む NVRAM テキストは Multiboot モジュールから読みます。QEMU の DSDT に `INT33BB` は無いので、この経路はそこでは動きません。電波上の接続は未試験です。iwx も未リンク。RTL8168 の PHY は BMSR のリンクビットを見るだけで、QEMU に 8168 は無いのでパケットは未試験。

実機（X395）: USB の ISO を COM1 115200 で見る。`8086:2526` と `[iwm] ... attaching`、`wifi status`、`wifi scan`、`wifi connect SSID パス`（空白なし）。`[net] iwm0 link up, dhcp` のあとリモートプロンプト。公開 HTTPS はテスト CA しか入っていないので、そのサーバのルートを追加するまで失敗する。有線は `[re] ... attaching` と `[net] re0 link up, dhcp`。Wi-Fi がリンクすると既定経路になる。

実機（T100TAL）: ログに SDIO `02d0:a94d` と NVRAM の GUID は出る。無線ドライバは入っていないので `wifi connect` では繋がらない。キーボードは USB HID。上の `dd` で NVRAM を抜き、ドライバを載せたときに `NVRAM=` で渡す。

QEMU で確認したのは virtio-net の DHCP `10.0.2.15` と、TLS 1.2 モックへの HTTPS（`[STAGE3_GEN] PASS` と `#PF` 後の `[STAGE3_REPAIR] PASS`）。ホストでは PBKDF2、AES-CMAC、Ethernet mbuf の 64 バイト往復、NVRAM の `manfid=0x2d0` / `boardtype=0x0653` / AP6234。電波での関連、WPA、RTL8168 のパケット、BCM43340 は未試験。

