#!/usr/bin/env bash
# Build a bootable ISO for one of the two machines.
#
#   TARGET=x395   FW_9260=/path/iwlwifi-9260-th-b0-jf-b0-46.ucode \
#     bash scripts/mkimage.sh
#   TARGET=mba2012 FW_BRCMSMAC=/path/bcm43xx-0.fw \
#     FW_BRCMSMAC_HDR=/path/bcm43xx_hdr-0.fw bash scripts/mkimage.sh
#   TARGET=t100tal FW_BCM=/path/brcmfmac43340-sdio.bin \
#     NVRAM=/path/brcmfmac43340-sdio.ASUSTeK-T100TAL.txt \
#     bash scripts/mkimage.sh
#
# Firmware and NVRAM are copied into the ISO. They are not committed.
# OUT overrides the ISO path. The image is the NET=1 kernel (lwIP, iwm, re).
set -euo pipefail
cd "$(dirname "$0")/.."
TARGET="${TARGET:?set TARGET=x395, t100tal, or mba2012}"
make NET=1 -j"$(nproc)"
mods=()
case "$TARGET" in
x395)
    out="${OUT:-build/x395.iso}"
    export GRUB_DEFAULT="${GRUB_DEFAULT:-1}"
    export GRUB_TIMEOUT="${GRUB_TIMEOUT:-15}"
    if [[ -n "${FW_9260:-}" ]]; then
        mods+=("$FW_9260")
    else
        echo "[mkimage] FW_9260 is unset. The ISO will boot, but iwm cannot load iwm-9260-46."
    fi
    ;;
t100tal)
    out="${OUT:-build/t100tal.iso}"
    export GRUB_DEFAULT="${GRUB_DEFAULT:-3}"
    export GRUB_TIMEOUT="${GRUB_TIMEOUT:-15}"
    if [[ -n "${FW_BCM:-}" ]]; then
        mods+=("$FW_BCM")
    else
        echo "[mkimage] FW_BCM is unset. Bundle brcmfmac43340-sdio.bin when the SDIO driver is linked."
    fi
    if [[ -n "${NVRAM:-}" ]]; then
        mods+=("$NVRAM")
    else
        echo "[mkimage] NVRAM is unset. Bundle the EFI nvram text (attributes stripped)."
    fi
    ;;
mba2012)
    out="${OUT:-build/mba2012.iso}"
    export GRUB_DEFAULT="${GRUB_DEFAULT:-3}"
    export GRUB_TIMEOUT="${GRUB_TIMEOUT:-15}"
    if [[ -n "${FW_BRCMSMAC:-}" ]]; then
        mods+=("$FW_BRCMSMAC")
    else
        echo "[mkimage] FW_BRCMSMAC is unset. Bundle brcm/bcm43xx-0.fw."
    fi
    if [[ -n "${FW_BRCMSMAC_HDR:-}" ]]; then
        mods+=("$FW_BRCMSMAC_HDR")
    else
        echo "[mkimage] FW_BRCMSMAC_HDR is unset. Bundle brcm/bcm43xx_hdr-0.fw."
    fi
    ;;
*)
    echo "TARGET must be x395, t100tal, or mba2012" >&2
    exit 1
    ;;
esac
export FW_MODULES="${mods[*]:-}"
bash scripts/mkiso.sh build/zero-app-os.elf "$out"
echo "[mkimage] $TARGET -> $out"
