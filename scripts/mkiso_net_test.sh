#!/usr/bin/env bash
# ============================================================================
# mkiso_net_test.sh — verification ISO for kai/x395-net (helpers + network)
#
# Builds the framebuffer-console kernel (own OS_BUILD dir), builds the
# Rust helpers, and packages a UEFI ISO with the 0.6B Q4 model plus the
# helper modules. Output defaults to /tmp so the real X395 ISO
# (~/workspace/llm-os/os-x395-qwen3-8b.iso) is never touched.
#
# Usage: scripts/mkiso_net_test.sh [output.iso] [model.asmbin]
# The model defaults to the main checkout's models/ directory because
# worktrees do not carry the (gitignored) model files.
# ============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

OUT_ISO="${1:-/tmp/asm-llm-net-test.iso}"
MODEL_BIN="${2:-$REPO_ROOT/../llm.asm/models/qwen3-0.6b-q4_0.asmbin}"

[[ -f "$MODEL_BIN" ]] || { echo "error: model not found: $MODEL_BIN" >&2; exit 1; }

echo "[mkiso-net-test] Building framebuffer-console kernel (FBCONSOLE=1)..."
make os FBCONSOLE=1 OS_BUILD=build/os-net >/dev/null
cp build/asm-llm-os.elf build/asm-llm-os-net.elf

echo "[mkiso-net-test] Building Rust helpers..."
bash 06-rust-helpers/build.sh

echo "[mkiso-net-test] Packaging UEFI ISO: $OUT_ISO"
FORCE_PATH_B=1 GRUB_NOSERIAL=1 GRUB_GFXMODE=auto \
HELPER_MODULES="$REPO_ROOT/06-rust-helpers/out/hello.elf $REPO_ROOT/06-rust-helpers/out/netprobe.elf" \
    bash scripts/mkiso.sh build/asm-llm-os-net.elf "$MODEL_BIN" "$OUT_ISO" "ctx=512"
