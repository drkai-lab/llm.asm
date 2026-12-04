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

The GOP/VBE framebuffer is used when it is 32 bpp direct color, at least 640x480, and inside the identity map. Pitch may be wider than `width*4` (the T100 panel is 1366x768). Otherwise the kernel still programs Bochs to 1024x768. `scripts/mkiso.sh` asks GRUB for `1366x768x32` then `1024x768x32`. With `grub-efi-ia32-bin` and `grub-efi-amd64-bin` installed, `grub-mkrescue` embeds **bootia32.efi** (T100TAL's 32-bit UEFI loads the 64-bit kernel through Multiboot) and **bootx64.efi** (X395). A second menu entry passes `remote_only=1 backend=remote transport=net`.

There is no hard dependency on PS/2. If port `0x64` reads as `0xFF`, the 8042 setup is skipped. `../shared/usb2ps2.asm` still polls xHCI and feeds the same keyboard path, which covers the T100 dock keyboard. A USB keyboard is the fallback if the dock hub is not in boot protocol.

### Wi-Fi: what is real, what is not

On boot the kernel scans PCI and prints `vendor:device class:subclass`. Known Intel WLAN IDs are named (9260 `8086:2526`, AX200 `8086:2723`, AX210 `8086:2725`, AX201, 8260/8265, 7265). A memory BAR in the MMIO hole is enabled for decoding and `CSR_HW_REV` is read. That read has **not** been executed on the X395. Class `08:05` and Bay Trail SDHCI IDs (`8086:0f14`, `0f16`, `0f50`) are labeled as the SD host a Broadcom SDIO function would sit behind. The SDIO function itself is not enumerated.

Linux `iwlwifi` was rejected as the port base: it is GPL and it is not a driver, it is a client of `mac80211`/`cfg80211`. The right bases are ISC and smaller: OpenBSD `iwx(4)` (AX200/AX201/AX210) and `iwm(4)` (9260 and older), with `net80211` for the WPA2 handshake, and OpenBSD `bwfm(4)` plus `sdhc(4)` for the T100's likely BCM43340/43341. Those trees are not linked. Firmware from `linux-firmware` is not vendored; a later port should take it as a Multiboot module the way the model weights already work. `wifi` does not pretend to associate.

Until that port lands, the tested way to reach an OpenAI-compatible endpoint from this kernel is virtio-net (QEMU) or the COM2 bridge. On the two real machines there is no virtio-net and no second serial unless you add one, so generation there still needs the iwx or bwfm port.

Identify the chips under Linux:

```bash
# X395 (expect Intel 9260 8086:2526, or AX200/AX210, or Realtek RTL8822BE)
lspci -nn | grep -iE 'network|ethernet|wireless'
dmesg | grep -iE 'iwlwifi|iwlmvm|rtw88|8822'

# T100TAL (expect Bay Trail SDHCI plus a Broadcom SDIO function)
lspci -nn
ls -l /sys/bus/sdio/devices/
for d in /sys/bus/sdio/devices/*; do echo "$d $(cat $d/vendor) $(cat $d/device)"; done
dmesg | grep -iE 'brcm|sdhci|mmc'
```

### Limits (tested vs not)

Tested in QEMU without KVM: pure `make` selftest 6/6; PCI ID dump; `remote_only` skips the local model; virtio-net DHCP `10.0.2.15` and an HTTP `POST /v1/chat/completions` whose `content` is assembled and run (`[STAGE3_GEN] PASS`). The COM2 bridge is the pure-NASM path and is covered by `host/zero_remote/bridge.py` (OpenAI Python client). HTTPS is linked (BearSSL + the test CA in `net/test_ca_ta.c`) but the handshake in QEMU stalls after the first server flight, so the automated NIC test uses `http://`. Real Wi-Fi hardware was not available in this environment: no association, no WPA, no Broadcom SDIO, no `CSR_HW_REV` on an X395.

---

## リモートバックエンドと NIC（日本語）

`make` は従来どおり純粋な NASM です。フラグを付けない起動では MiniCPM5-2B の経路は変わりません。`make NET=1` のときだけ lwIP（BSD-3-Clause）と BearSSL（MIT）と legacy virtio-net を `gcc` でリンクします。GPL のコードは入れていません。

生成と `#PF`/`#UD` の `PATCH` ループはどちらも `zapp_complete` を呼びます。`backend=builtin`（既定）は内蔵モデルだけです。`backend=remote` は選んだ輸送に失敗し、かつ重みがロード済みのときだけ内蔵モデルへ戻します。`remote_only=1` は内蔵モデルを呼びません。T100TAL（Bay Trail、AVX2 なし、RAM 約 1.8 GB、32-bit UEFI）向けです。

- `transport=bridge` … COM2。ホストの `bridge.py` が OpenAI 互換 HTTPS を代行します（QEMU / Proxmox）。
- `transport=net` … `NET=1` の lwIP + BearSSL。将来の Wi-Fi ドライバはここに Ethernet フレームを渡します。
- `transport=wifi` … `net` と同じです。接続できたとは表示しません。

コンソール: `backend`, `transport`, `endpoint`, `model`, `apikey`（RAM のみ。ログにもリポジトリにも残しません）, `remote`, `net`, `pci`, `wifi`。

フレームバッファは 32 bpp の GOP/VBE なら 1366x768 を含む任意サイズを受け、pitch は `width*4` より広くて構いません。`grub-efi-ia32-bin` 入りの `make iso` は **bootia32.efi** を含め、T100 の 32-bit UEFI から 64-bit カーネルを Multiboot で起動します。X395 は **bootx64.efi** です。PS/2 が無い（ステータスが `0xFF`）ときは 8042 を飛ばし、既存の xHCI HID（`usb2ps2.asm`）でドックの USB キーボードを読みます。

Wi-Fi は PCI ID の表示までです。Intel 9260 / AX200 / AX210 などは名前を付け、MMIO の `CSR_HW_REV` を読むコードはありますが、実機では未実行です。T100 で有力な Broadcom（BCM43340/43341）は SDIO なので PCI の無線クラスには出ません。SDHCI ホストとして印を付けます。Linux の `iwlwifi` は GPL で、かつ `mac80211` 依存が重いため見送り、OpenBSD の `iwx`/`iwm` + `net80211` と `bwfm` + `sdhc`（いずれも ISC）を次の移植元にします。ファームウェアは同梱していません。

QEMU で確認済み: 純粋 `make` の selftest、PCI 一覧、`remote_only`、virtio-net の DHCP と HTTP の chat completion からの uasm 実行。HTTPS ハンドシェイクは最初のサーバフライトのあと止まるため、自動テストは HTTP です。実機の関連・WPA・Broadcom SDIO は未試験です。チップ確認:

```bash
lspci -nn | grep -iE 'network|ethernet|wireless'
ls /sys/bus/sdio/devices/
dmesg | grep -iE 'iwlwifi|brcm|sdhci'
```

