#!/usr/bin/env bash
# Fail the build if the linked kernel still contains a storage write path,
# an EFI SetVariable string, or a GRUB environment save.
set -euo pipefail
BUILD="${1:-build}"
shift || true
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if grep -n -E '^[[:space:]]*save_env([[:space:]]|$)' scripts/mkiso.sh; then
    echo "[safety] mkiso.sh must not save a GRUB environment" >&2
    exit 1
fi

if (($# == 0)); then
    echo "[safety] no linked objects given" >&2
    exit 1
fi

bad=$(nm -g --defined-only "$@" | awk '
    $3 ~ /^(sdmmc_mem_write_block|sdmmc_mem_write_block_subr|sdmmc_mem_single_write_block|sdmmc_mem_hibernate_write|sdmmc_mem_read_block|sdmmc_mem_enable|SetVariable|nvme_attach|ahci_attach)$/ { print }
' || true)
# sdmmc_mem_enable is the refuse stub in bwfm_glue.c. The write and read
# block functions must not be defined anywhere.
bad=$(printf '%s\n' "$bad" | grep -v 'sdmmc_mem_enable$' || true)
if [[ -n "$bad" ]]; then
    echo "[safety] forbidden symbol in a linked object:" >&2
    printf '%s\n' "$bad" >&2
    exit 1
fi

elf="$BUILD/zero-app-os.elf64"
if [[ ! -f "$elf" ]]; then
    echo "[safety] missing $elf" >&2
    exit 1
fi
if ! strings "$elf" | grep -F '[safety] read-only boot: no storage drivers, no EFI var writes' >/dev/null; then
    echo "[safety] boot banner missing from $elf" >&2
    exit 1
fi
if strings "$elf" | grep -E 'SetVariable|grubenv|sdmmc_mem_write_block' >/dev/null; then
    echo "[safety] forbidden string in $elf" >&2
    strings "$elf" | grep -E 'SetVariable|grubenv|sdmmc_mem_write_block' >&2 || true
    exit 1
fi
echo "[safety] kernel has no storage-write symbols and no EFI SetVariable string"
