#!/usr/bin/env bash
# Build the Rust helpers (x86_64-unknown-none, static-PIE ELF) into
# 06-rust-helpers/out/. The kernel loads these as GRUB modules; see
# scripts/mkiso_net_test.sh and NET-DESIGN.md (Helper ABI v1).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
export PATH="$HOME/.cargo/bin:$PATH"

if ! rustup target list --installed | grep -qx x86_64-unknown-none; then
    rustup target add x86_64-unknown-none
fi

mkdir -p out
for h in hello netprobe; do
    (cd "$h" && cargo build --release --target x86_64-unknown-none)
    cp "$h/target/x86_64-unknown-none/release/$h" "out/$h.elf"
    echo "[helpers] built out/$h.elf"
done
