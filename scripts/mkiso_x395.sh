#!/usr/bin/env bash
# ============================================================================
# mkiso_x395.sh — ThinkPad X395 dedicated bare-metal ISO (kai/x395)
#
# The X395 is UEFI-only for our purposes and has no serial port, so this
# wrapper:
#   1. builds the framebuffer-console kernel (make os FBCONSOLE=1 into
#      its own OS_BUILD dir, so the generic build is never polluted),
#   2. packages a pure-UEFI (Path B) ISO via mkiso.sh with a grub.cfg
#      that carries no serial console lines and asks GRUB for a linear
#      graphics mode (gfxmode=auto, gfxpayload=keep), matching the
#      kernel's Multiboot video-mode request (no size preference: the
#      firmware's GOP mode is inherited as-is).
#
# Usage:
#   scripts/mkiso_x395.sh [model.asmbin] [output.iso] [fragments] [extra cmdline]
#
# Defaults target the confirmed user unit (Ryzen 5 PRO 3500U, 16 GiB):
#   model     models/qwen3-8b-q4_0.asmbin  (4,618,322,112 B)
#   output    <repo>/../../llm-os/os-x395-qwen3-8b.iso
#   fragments 3   (8B needs 3: 2 fragments would be ~2.31 GB each and
#                  exceed GRUB's ~2 GiB single-module limit)
#   cmdline   ctx=1024 kv=int8 (frags=N appended by mkiso.sh)
#
# For an 8 GiB unit use the 4B model with 2 fragments:
#   scripts/mkiso_x395.sh models/qwen3-4b-q4_0.asmbin <out> 2
# ============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

MODEL_BIN="${1:-models/qwen3-8b-q4_0.asmbin}"
OUT_ISO="${2:-$REPO_ROOT/../../llm-os/os-x395-qwen3-8b.iso}"
FRAGMENTS="${3:-3}"
EXTRA_CMDLINE="${4:-}"

[[ -f "$MODEL_BIN" ]] || { echo "error: model not found: $MODEL_BIN" >&2; exit 1; }

echo "[mkiso-x395] Building framebuffer-console kernel (FBCONSOLE=1)..."
make os FBCONSOLE=1 OS_BUILD=build/os-x395 >/dev/null
cp build/asm-llm-os.elf build/asm-llm-os-x395.elf
echo "[mkiso-x395] Kernel: build/asm-llm-os-x395.elf"

CMDLINE="ctx=1024 kv=int8"
[[ -n "$EXTRA_CMDLINE" ]] && CMDLINE="$CMDLINE $EXTRA_CMDLINE"

echo "[mkiso-x395] Packaging UEFI ISO: $OUT_ISO (model=$MODEL_BIN frags=$FRAGMENTS)"
FORCE_PATH_B=1 GRUB_NOSERIAL=1 GRUB_GFXMODE=auto \
FRAGMENTS="$FRAGMENTS" \
    bash scripts/mkiso.sh build/asm-llm-os-x395.elf "$MODEL_BIN" "$OUT_ISO" "$CMDLINE"
