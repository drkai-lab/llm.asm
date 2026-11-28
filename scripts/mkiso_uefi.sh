#!/usr/bin/env bash
# mkiso_uefi.sh — build the X395 ISO that boots through the asm-llm
# UEFI loader (07-uefi-loader) instead of GRUB Multiboot modules.
#
# The ESP is a real FAT32 volume (scripts/mkfat32.py) holding the
# loader, the unstripped kernel ELF, the model split into <4 GiB
# parts, the kernel cmdline, the Rust helpers and (when present) the
# iwm firmware. The loader reads the model parts into one contiguous
# allocation that may sit above 4 GiB — the thing GRUB's Multiboot 1
# module table cannot express. See ~/workspace/llm-os/UEFI-LOADER-DESIGN.md.
#
# Usage:
#   scripts/mkiso_uefi.sh [model.asmbin] [out.iso] [cmdline] [splits]
# Defaults:
#   model   models/qwen3-8b-q4_0.asmbin (this tree, else ../llm.asm)
#   out     ~/workspace/llm-os/os-x395-qwen3-8b-uefi.iso
#   cmdline "ctx=1024 kv=int8"
#   splits  2 (enough for the 4.4 GiB 8B model under the FAT32 limit)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD

MODEL=${1:-}
if [ -z "$MODEL" ]; then
    for cand in models/qwen3-8b-q4_0.asmbin ../llm.asm/models/qwen3-8b-q4_0.asmbin; do
        if [ -f "$cand" ]; then MODEL=$cand; break; fi
    done
fi
[ -n "$MODEL" ] && [ -f "$MODEL" ] || { echo "model .asmbin not found" >&2; exit 1; }
OUT=${2:-$HOME/workspace/llm-os/os-x395-qwen3-8b-uefi.iso}
CMDLINE=${3:-ctx=1024 kv=int8}
SPLITS=${4:-2}

TMP=$ROOT/build/uefi-iso
rm -rf "$TMP"
mkdir -p "$TMP/iso"

echo "== UEFI loader =="
make -C 07-uefi-loader >/dev/null
cp 07-uefi-loader/BOOTX64.EFI "$TMP/BOOTX64.EFI"

echo "== kernel ELF64 (symbols kept: the loader finds uefi_entry) =="
make build/os-uefi/asm-llm-os.elf64 FBCONSOLE=1 OS_BUILD=build/os-uefi \
    OS_LDFLAGS="-m elf_x86_64 -T 02-baremetal-os/linker.ld --gc-sections -z max-page-size=0x1000 -z noexecstack" \
    2>&1 | tail -1
cp build/os-uefi/asm-llm-os.elf64 "$TMP/KERNEL.ELF"

echo "== rust helpers =="
if [ ! -f 06-rust-helpers/out/hello.elf ]; then
    (cd 06-rust-helpers && ./build.sh)
fi

printf '%s' "$CMDLINE" > "$TMP/CMDLINE.TXT"

echo "== split model =="
SIZE=$(stat -c %s "$MODEL")
CHUNK=$(( (SIZE + SPLITS - 1) / SPLITS ))
split -b "$CHUNK" -d -a 1 "$MODEL" "$TMP/model"
PARTS=()
i=0
for f in "$TMP"/model?; do
    mv "$f" "$TMP/MODEL$i.BIN"
    PARTS+=("$TMP/MODEL$i.BIN=MODEL$i.BIN")
    i=$((i + 1))
done
echo "model: $SIZE bytes in $i part(s) of <= $CHUNK"

echo "== FAT32 ESP =="
SPECS=(
    "$TMP/BOOTX64.EFI=EFI/BOOT/BOOTX64.EFI"
    "$TMP/KERNEL.ELF=KERNEL.ELF"
    "$TMP/CMDLINE.TXT=CMDLINE.TXT"
    "${PARTS[@]}"
)
[ -f 06-rust-helpers/out/hello.elf ] && SPECS+=( "06-rust-helpers/out/hello.elf=HELPERS/HELLO.ELF" )
[ -f 06-rust-helpers/out/netprobe.elf ] && SPECS+=( "06-rust-helpers/out/netprobe.elf=HELPERS/NETPROBE.ELF" )
UCODE=${IWM_UCODE:-$HOME/workspace/llm-os/refs/iwm/firmware/iwlwifi-9260-th-b0-jf-b0-46.ucode}
if [ -f "$UCODE" ]; then
    SPECS+=( "$UCODE=IWM9260.FW" )
    echo "iwm firmware: $UCODE"
else
    echo "iwm firmware not found (skipping; /wifi init will have no FW)"
fi
python3 scripts/mkfat32.py "$TMP/iso/efiboot.img" "${SPECS[@]}"

echo "== ISO =="
mkdir -p "$(dirname "$OUT")"
xorriso -as mkisofs \
    -iso-level 3 \
    -V ASMLLM_OS \
    -J -R \
    -o "$OUT" \
    -eltorito-alt-boot \
    -e efiboot.img \
    -no-emul-boot \
    -isohybrid-gpt-basdat \
    "$TMP/iso" 2>&1 | tail -2

ls -la "$OUT"
sha256sum "$OUT"
