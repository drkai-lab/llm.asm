#!/usr/bin/env python3
"""elf2efi.py — convert a freestanding ELF64 shared object (linked at base 0,
page-aligned sections) into a UEFI PE/COFF application image.

Generates a proper PE base-relocation table (.reloc, DIR64 entries) from the
ELF .rela.dyn R_X86_64_RELATIVE entries, so the firmware's PE loader performs
all fixups (the loader's crt0 also re-applies them by assignment, which is
idempotent).

Usage: elf2efi.py <input.so> <output.efi>
"""
import struct
import sys

PAGE = 0x1000


def align(v, a):
    return (v + a - 1) & ~(a - 1)


def main():
    src, out = sys.argv[1], sys.argv[2]
    data = open(src, "rb").read()

    assert data[:4] == b"\x7fELF" and data[4] == 2, "need ELF64"
    (e_entry, e_phoff, e_shoff, e_flags, e_ehsize, e_phentsize, e_phnum,
     e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from("<QQQIHHHHHH", data, 24)

    # --- section headers ---
    def shdr(i):
        off = e_shoff + i * e_shentsize
        return struct.unpack_from("<IIQQQQIIQQ", data, off)
    shstr_off = shdr(e_shstrndx)[4]

    def sec_name(name_off):
        end = data.index(b"\0", shstr_off + name_off)
        return data[shstr_off + name_off:end].decode()

    secs = []       # (name, addr, file_off or None for NOBITS, size)
    rela_dyn = None
    for i in range(e_shnum):
        name, typ, flags, addr, off, size = shdr(i)[:6]
        nm = sec_name(name)
        if nm == ".rela.dyn":
            rela_dyn = (off, size)
        if flags & 0x2 and typ != 8:  # SHF_ALLOC, not NOBITS
            secs.append((nm, addr, off, size))
        elif flags & 0x2 and typ == 8:  # .bss (NOBITS): virtual size only
            secs.append((nm, addr, None, size))
    secs.sort(key=lambda s: s[1])
    # Overlapping sections would silently corrupt the image (this once
    # put .dynstr on top of .rodata's first literals): fail loudly.
    for i in range(len(secs)):
        for j in range(i + 1, len(secs)):
            a, b = secs[i], secs[j]
            if a[1] < b[1] + b[3] and b[1] < a[1] + a[3]:
                raise SystemExit(f"error: ELF sections {a[0]} and {b[0]} overlap")

    # --- base relocations from .rela.dyn ---
    reloc_pages = {}  # page_rva -> [offsets]
    if rela_dyn:
        off, size = rela_dyn
        for i in range(size // 24):
            r_off, r_info, r_add = struct.unpack_from("<QQq", data, off + i * 24)
            if r_info & 0xFFFFFFFF == 8:  # R_X86_64_RELATIVE
                reloc_pages.setdefault(r_off & ~0xFFF, []).append(r_off & 0xFFF)
    reloc_data = bytearray()
    for page in sorted(reloc_pages):
        offs = sorted(reloc_pages[page])
        if len(offs) % 2:
            offs.append(0)  # pad entry (type 0)
        reloc_data += struct.pack("<II", page, 8 + 2 * len(offs))
        for o in offs:
            reloc_data += struct.pack("<H", (10 << 12) | o if o else 0)

    # --- layout: header page, ELF sections at their vaddrs, .reloc last ---
    last_end = 0
    for nm, addr, off, size in secs:
        last_end = max(last_end, addr + size)
    reloc_rva = align(last_end, PAGE)
    size_of_image = reloc_rva + align(len(reloc_data), PAGE)

    pe = bytearray(0x40)
    pe[0:2] = b"MZ"
    struct.pack_into("<I", pe, 0x3C, 0x40)  # e_lfanew
    pe += b"PE\0\0"
    nsec = len(secs) + 1
    pe += struct.pack("<HHIIIHH",
                      0x8664, nsec, 0, 0, 0,
                      240,  # size of optional header (PE32+)
                      0x0022)  # EXECUTABLE_IMAGE | LARGE_ADDRESS_AWARE
    opt = bytearray(240)
    struct.pack_into("<H", opt, 0, 0x20B)          # PE32+ magic
    struct.pack_into("<I", opt, 16, e_entry)       # AddressOfEntryPoint
    struct.pack_into("<Q", opt, 24, 0)             # ImageBase = 0
    struct.pack_into("<I", opt, 32, PAGE)          # SectionAlignment
    struct.pack_into("<I", opt, 36, PAGE)          # FileAlignment
    struct.pack_into("<H", opt, 40, 6)             # OS version 6.0
    struct.pack_into("<I", opt, 56, size_of_image) # SizeOfImage
    struct.pack_into("<I", opt, 60, PAGE)          # SizeOfHeaders
    struct.pack_into("<H", opt, 68, 10)            # Subsystem = EFI application
    struct.pack_into("<I", opt, 108, 16)           # NumberOfRvaAndSizes
    struct.pack_into("<II", opt, 112 + 5 * 8, reloc_rva, len(reloc_data))  # dir 5 = base reloc
    pe += opt

    def sec_header(name, vsize, vaddr, raw_size, raw_ptr, chars):
        nm = name.encode()[:8].ljust(8, b"\0")
        return struct.pack("<8sIIIIIIHHI", nm, vsize, vaddr, raw_size,
                           raw_ptr, 0, 0, 0, 0, chars)

    for nm, addr, off, size in secs:
        if off is None:
            pe += sec_header(nm, size, addr, 0, 0, 0xC0000080)
        else:
            chars = 0x60000020 if nm == ".text" else 0xC0000040
            pe += sec_header(nm, size, addr, align(size, PAGE), addr, chars)
    pe += sec_header(".reloc", len(reloc_data), reloc_rva,
                     align(len(reloc_data), PAGE), reloc_rva, 0x42000040)

    img = bytearray(size_of_image)
    img[:len(pe)] = pe
    for nm, addr, off, size in secs:
        if off is not None:
            img[addr:addr + size] = data[off:off + size]
    img[reloc_rva:reloc_rva + len(reloc_data)] = reloc_data

    open(out, "wb").write(img)
    print(f"{out}: {len(img)} bytes, {len(secs)} sections, "
          f"{sum(len(v) for v in reloc_pages.values())} relocations, "
          f"entry RVA 0x{e_entry:x}")


if __name__ == "__main__":
    main()
