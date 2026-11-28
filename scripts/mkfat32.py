#!/usr/bin/env python3
"""mkfat32.py — minimal pure-Python FAT32 image writer.

Builds a bootable ESP image (MBR partition type 0xEF is added by the
caller / xorriso; this writes the bare FAT32 filesystem image) from a
list of host files. Only short (8.3, uppercase) names are supported —
enough for the asm-llm UEFI layout:

    EFI/BOOT/BOOTX64.EFI, KERNEL.ELF, MODEL0.BIN..., CMDLINE.TXT,
    HELPERS/*.ELF, IWM9260.UCODE

The previous FAT16 writer in mkiso.sh could not express multi-GB
volumes; FAT32 is required because the 8B model's ESP is ~4.8 GB.

Usage:
    mkfat32.py <out.img> <src>=<ESP/PATH> [<src>=<ESP/PATH> ...]

The image is sized to fit the payload (with the FAT32 minimum cluster
count honored), so small test images stay small.
"""

import os
import struct
import sys

SECTOR = 512
RESERVED = 32
NFATS = 2
ROOT_CLUSTER = 2
# Fixed DOS timestamp: 2026-01-01 00:00:00 (valid, deterministic builds)
DOS_TIME = 0
DOS_DATE = ((2026 - 1980) << 9) | (1 << 5) | 1


class Node:
    def __init__(self, name):
        self.name = name          # 8.3 display name, e.g. "MODEL0.BIN"
        self.children = {}        # dirs: name -> Node
        self.src = None           # files: host path
        self.size = 0
        self.cluster = 0

    @property
    def is_dir(self):
        return self.src is None


def parse_name(comp):
    """Validate and return an 8.3 component (already uppercase)."""
    if comp in (".", ".."):
        raise ValueError("dot components not allowed")
    if "." in comp:
        base, ext = comp.split(".", 1)
    else:
        base, ext = comp, ""
    if not (1 <= len(base) <= 8) or len(ext) > 3:
        raise ValueError(f"not an 8.3 name: {comp!r}")
    for ch in base + ext:
        if not (ch.isalnum() or ch in "_-$~!#%&'()@^_`{}"):
            raise ValueError(f"bad char {ch!r} in name {comp!r}")
    return base, ext


def dir_entry(name, cluster, size, is_dir):
    e = bytearray(32)
    if name in (".", ".."):
        e[0:8] = name.ljust(8).encode()
        e[8:11] = b"   "
    else:
        base, ext = parse_name(name)
        e[0:8] = base.ljust(8).encode()
        e[8:11] = ext.ljust(3).encode()
    e[11] = 0x10 if is_dir else 0x20
    struct.pack_into("<H", e, 14, DOS_TIME)   # create time
    struct.pack_into("<H", e, 16, DOS_DATE)   # create date
    struct.pack_into("<H", e, 18, DOS_DATE)   # access date
    struct.pack_into("<H", e, 20, (cluster >> 16) & 0xFFFF)
    struct.pack_into("<H", e, 22, DOS_TIME)   # write time
    struct.pack_into("<H", e, 24, DOS_DATE)   # write date
    struct.pack_into("<H", e, 26, cluster & 0xFFFF)
    struct.pack_into("<I", e, 28, 0 if is_dir else size)
    return bytes(e)


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    out_path = sys.argv[1]
    root = Node("")
    total_payload = 0
    for spec in sys.argv[2:]:
        src, esp = spec.split("=", 1)
        parts = [p.upper() for p in esp.strip("/").split("/")]
        node = root
        for comp in parts[:-1]:
            parse_name(comp)
            node = node.children.setdefault(comp, Node(comp))
        leaf = Node(parts[-1])
        parse_name(parts[-1])
        leaf.src = src
        leaf.size = os.path.getsize(src)
        node.children[parts[-1]] = leaf
        total_payload += leaf.size

    # Geometry: 4 KiB clusters up to 8 GiB images, 32 KiB above. The
    # image must hold payload + dirs + 2 FATs + reserved area, and
    # FAT32 requires >= 65525 clusters.
    spc = 8 if total_payload <= 8 * 1024**3 else 64
    cluster_bytes = spc * SECTOR

    def layout(n_clusters):
        fat_secs = (n_clusters * 4 + SECTOR - 1) // SECTOR
        total_secs = RESERVED + NFATS * fat_secs + n_clusters * spc
        return fat_secs, total_secs

    # Iterate: clusters needed for payload+dirs, then FAT size follows.
    n_clusters = 65525
    for _ in range(8):
        fat_secs, total_secs = layout(n_clusters)
        # payload clusters (dirs counted generously: 1 per dir + slack)
        need = (total_payload + cluster_bytes - 1) // cluster_bytes + 64
        if need <= n_clusters:
            break
        n_clusters = need
    fat_secs, total_secs = layout(n_clusters)

    # Assign clusters: root dir first, then a deterministic walk.
    next_cluster = [ROOT_CLUSTER]

    def alloc(n):
        c = next_cluster[0]
        next_cluster[0] += n
        return c

    def assign(node):
        if node.is_dir:
            node.cluster = alloc(1)
            for child in node.children.values():
                assign(child)
        else:
            n = (node.size + cluster_bytes - 1) // cluster_bytes
            node.cluster = alloc(n) if n else 0

    assign(root)
    used_clusters = next_cluster[0] - ROOT_CLUSTER
    if next_cluster[0] - 2 > n_clusters:
        raise SystemExit("internal: cluster overflow")

    fat = [0] * (n_clusters + 2)
    fat[0] = 0x0FFFFF00 | 0xF8
    fat[1] = 0xFFFFFFFF

    def chain(first, n):
        for i in range(n):
            fat[first + i] = (first + i + 1) if i < n - 1 else 0x0FFFFFFF

    def assign_chains(node):
        if node.is_dir:
            chain(node.cluster, 1)
            for child in node.children.values():
                assign_chains(child)
        elif node.cluster:
            chain(node.cluster, (node.size + cluster_bytes - 1) // cluster_bytes)

    assign_chains(root)

    with open(out_path, "wb") as img:
        img.truncate(total_secs * SECTOR)

        def write_at(byte_off, data):
            img.seek(byte_off)
            img.write(data)

        def cluster_off(c):
            return (RESERVED + NFATS * fat_secs + (c - 2) * spc) * SECTOR

        # --- boot sector (sector 0; backup at 6) ---
        bs = bytearray(SECTOR)
        bs[0:3] = b"\xEB\x58\x90"
        bs[3:11] = b"MSWIN4.1"
        struct.pack_into("<H", bs, 11, SECTOR)       # bytes/sector
        bs[13] = spc                                  # sectors/cluster
        struct.pack_into("<H", bs, 14, RESERVED)      # reserved sectors
        bs[16] = NFATS
        bs[21] = 0xF8                                 # media descriptor
        struct.pack_into("<H", bs, 24, 63)            # sectors/track
        struct.pack_into("<H", bs, 26, 255)           # heads
        struct.pack_into("<I", bs, 32, total_secs)    # total sectors 32
        struct.pack_into("<I", bs, 36, fat_secs)      # FAT size 32
        struct.pack_into("<I", bs, 44, ROOT_CLUSTER)  # root cluster
        struct.pack_into("<H", bs, 48, 1)             # FSInfo sector
        struct.pack_into("<H", bs, 50, 6)             # backup boot sector
        bs[64] = 0x80                                 # drive number
        bs[66] = 0x29                                 # extended boot sig
        struct.pack_into("<I", bs, 67, 0x41534D4C)    # volume id
        bs[71:82] = b"ASMLLM     "                    # volume label
        bs[82:90] = b"FAT32   "                       # fs type
        struct.pack_into("<H", bs, 510, 0xAA55)
        write_at(0, bytes(bs))
        write_at(6 * SECTOR, bytes(bs))

        # --- FSInfo (sector 1; backup at 7) ---
        free_clusters = n_clusters - used_clusters
        fsinfo = bytearray(SECTOR)
        struct.pack_into("<I", fsinfo, 0, 0x41615252)
        struct.pack_into("<I", fsinfo, 484, 0x61417272)
        struct.pack_into("<I", fsinfo, 488, free_clusters)
        struct.pack_into("<I", fsinfo, 492, next_cluster[0])
        struct.pack_into("<I", fsinfo, 508, 0xAA550000)
        write_at(SECTOR, bytes(fsinfo))
        write_at(7 * SECTOR, bytes(fsinfo))

        # --- FATs ---
        fat_bytes = struct.pack(f"<{len(fat)}I", *fat)
        fat_bytes = fat_bytes[: fat_secs * SECTOR].ljust(fat_secs * SECTOR, b"\x00")
        write_at(RESERVED * SECTOR, fat_bytes)
        write_at((RESERVED + fat_secs) * SECTOR, fat_bytes)

        # --- directories and file data ---
        def write_dir(node, parent_cluster):
            entries = bytearray()
            if node is not root:
                entries += dir_entry(".", node.cluster, 0, True)
                entries += dir_entry("..", parent_cluster, 0, True)
            for child in node.children.values():
                entries += dir_entry(child.name, child.cluster,
                                     child.size, child.is_dir)
            write_at(cluster_off(node.cluster), bytes(entries))
            for child in node.children.values():
                if child.is_dir:
                    write_dir(child, node.cluster)
                elif child.cluster:
                    off = cluster_off(child.cluster)
                    img.seek(off)
                    with open(child.src, "rb") as f:
                        while True:
                            chunk = f.read(8 * 1024 * 1024)
                            if not chunk:
                                break
                            img.write(chunk)

        write_dir(root, 0)

    size = total_secs * SECTOR
    print(f"{out_path}: {size} bytes, {n_clusters} clusters "
          f"({used_clusters} used), FAT {fat_secs} sectors x{NFATS}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
