#!/usr/bin/env bash
# ============================================================================
# Build BIOS-bootable GRUB2 Multiboot1 ISO for Zero-App Ephemeral OS
# Usage: scripts/mkiso.sh <zero-app-os.elf> <out.iso> [optional_model.zappm]
# ============================================================================
set -euo pipefail

ELF="${1:?usage: mkiso.sh <zero-app-os.elf> <out.iso> [model.zappm]}"
OUT_ISO="${2:?missing out.iso}"
MODEL="${3:-}"

OUT_DIR="$(dirname "$OUT_ISO")"
mkdir -p "$OUT_DIR"
WORK="$(mktemp -d "$OUT_DIR/iso-work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

ISO_ROOT="$WORK/iso"
mkdir -p "$ISO_ROOT/boot/grub"
cp "$ELF" "$ISO_ROOT/boot/zero-app-os.elf"

MOD_LINE=""
if [[ -n "$MODEL" && -f "$MODEL" ]]; then
    # GRUB has to find ONE contiguous block below 4 GiB for each Multiboot module, which a
    # 2.5 GiB model often does not get ("error: out of memory"). So a big model goes in as
    # several modules of ZAPP_CHUNK_MB (default 512) MiB; the kernel maps them back together.
    CHUNK_MB="${ZAPP_CHUNK_MB:-512}"
    SIZE=$(stat -c %s "$MODEL")
    if (( SIZE > CHUNK_MB * 1048576 )); then
        echo "[mkiso] Bundling model as ${CHUNK_MB} MiB modules: $MODEL"
        split -b "${CHUNK_MB}M" -d -a 3 "$MODEL" "$ISO_ROOT/boot/minicpm5-2b-zeroapp.zappm."
        for part in "$ISO_ROOT"/boot/minicpm5-2b-zeroapp.zappm.[0-9][0-9][0-9]; do
            MOD_LINE+="    module2 /boot/$(basename "$part")"$'\n'
        done
    else
        echo "[mkiso] Bundling model into ISO: $MODEL"
        cp "$MODEL" "$ISO_ROOT/boot/minicpm5-2b-zeroapp.zappm"
        MOD_LINE="    module2 /boot/minicpm5-2b-zeroapp.zappm"
    fi
fi

# Optional firmware and NVRAM. Not stored in git. Example:
#   FW_MODULES="iwlwifi-9260-th-b0-jf-b0-46.ucode" bash scripts/mkiso.sh ...
# The module command string is the file name; iwm loadfirmware matches "9260" or "iwm-9260-46".
if [[ -n "${FW_MODULES:-}" ]]; then
    for f in $FW_MODULES; do
        bn=$(basename "$f")
        echo "[mkiso] bundling module $bn"
        cp "$f" "$ISO_ROOT/boot/$bn"
        MOD_LINE+=$'\n'"    module2 /boot/$bn $bn"
    done
fi

cat > "$ISO_ROOT/boot/grub/grub.cfg" << GRUBEOF
serial --unit=0 --speed=115200 --word=8 --parity=no --stop=1
terminal_input console serial
terminal_output console serial
set timeout=${GRUB_TIMEOUT:-10}
set default=${GRUB_DEFAULT:-0}
# Do not save_env or write grubenv. The USB image is boot-only.

# Graphics for the kernel: on UEFI the GOP framebuffer (the Bochs VGA card does not exist
# on real hardware); on BIOS GRUB sets the VBE mode the Multiboot header asks for.
if [ "\$grub_platform" = "efi" ]; then
    insmod efi_gop
fi
# 1366x768 is the T100TAL panel. 1024x768 is the historical Bochs mode.
# The kernel accepts any 32 bpp direct-color GOP mode (pitch may exceed width*4).
set gfxmode=1440x900x32,1366x768x32,1024x768x32,auto
set gfxpayload=keep

menuentry "builtin (on-device model)" {
    multiboot2 /boot/zero-app-os.elf backend=builtin
${MOD_LINE}
    boot
}

menuentry "remote via Wi-Fi" {
    multiboot2 /boot/zero-app-os.elf backend=remote transport=wifi prefer=wifi
${MOD_LINE}
    boot
}

menuentry "remote via wired" {
    multiboot2 /boot/zero-app-os.elf backend=remote transport=net prefer=wired
${MOD_LINE}
    boot
}

menuentry "remote_only (no on-device model)" {
    multiboot2 /boot/zero-app-os.elf remote_only=1 backend=remote transport=wifi prefer=wifi
${MOD_LINE}
    boot
}
GRUBEOF

# grub-efi-ia32-bin + grub-efi-amd64-bin make grub-mkrescue embed both
# bootia32.efi (T100TAL's 32-bit UEFI) and bootx64.efi (X395).
grub-mkrescue -o "$OUT_ISO" "$ISO_ROOT" -iso-level 3 2>&1 | tail -n 15
ls -lh "$OUT_ISO"
