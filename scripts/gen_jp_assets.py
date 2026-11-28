#!/usr/bin/env python3
# ============================================================================
# gen_jp_assets.py — Generate Japanese assets for the bare-metal OS console
# (kai/x395 framebuffer console): a 16x16 JIS X 0208 bitmap font and an
# IPADIC-derived kana->kanji conversion dictionary for the built-in IME.
#
# Outputs (written into 02-baremetal-os/, committed, incbin'd by
# drivers.asm so `make os` stays a pure-NASM build):
#   jpfont.bin  "JPF1": u32 n_map, u32 n_glyphs,
#               map[n_map]  = {u16 codepoint, u16 glyph_index} sorted by cp,
#               glyphs[n_glyphs] = 16 rows x u16 (big-endian, bit15 = left)
#   jpdict.bin  "JPD1": u32 n_readings, u32 pool_off, u32 cand_off,
#               index[n]    = {u32 reading_off, u32 cand_off} (blob-relative),
#               pool        = NUL-terminated hiragana readings, sorted by
#                             UTF-8 bytes (binary-searchable),
#               cand blob   = per reading: u8 count, count x {u8 len, bytes}
#
# Sources (see X395-DESIGN.md for the license notes):
#   Font:  Shinonome Gothic 16 (東雲ゴシック 16px), (c) /efont/ Project,
#          PUBLIC DOMAIN. Debian package `xfonts-shinonome`
#          (shnmk16.pcf.gz, JIS X 0208). http://openlab.ring.gr.jp/efont/
#   Map:   Unicode Consortium JIS0208.TXT (Unicode -> JIS X 0208).
#   Dict:  mecab-ipadic 2.7.0-20070801 (NAIST, BSD-3-Clause + ICOT terms;
#          redistribution permitted with notice). Debian package
#          `mecab-ipadic`, CSVs in /usr/share/mecab/dic/ipadic/.
#
# Usage:
#   gen_jp_assets.py <shnmk16.pcf.gz> <JIS0208.TXT> <ipadic_csv_dir> [outdir]
# ============================================================================
import csv
import gzip
import io
import struct
import sys
from collections import defaultdict

MAX_READINGS = 80000          # cap on distinct readings kept (by best cost)
MAX_CANDIDATES = 9            # candidates kept per reading (digit keys 1-9)
MAX_READING_KANA = 14
MAX_SURFACE_CHARS = 12

DICT_FILES = [
    "Adj.csv", "Adnominal.csv", "Adverb.csv", "Conjunction.csv",
    "Interjection.csv", "Noun.csv", "Noun.adjv.csv", "Noun.adverbal.csv",
    "Noun.demonst.csv",
    "Noun.name.csv", "Noun.number.csv", "Noun.org.csv", "Noun.others.csv",
    "Noun.place.csv", "Noun.proper.csv", "Noun.verbal.csv", "Others.csv",
    "Verb.csv",
]


# --------------------------------------------------------------------------
# PCF parsing (Shinonome shnmk16: MSB byte/bit order, compressed metrics)
# --------------------------------------------------------------------------
def parse_pcf(path):
    data = gzip.open(path, "rb").read()
    assert data[:4] == b"\x01fcp", "not a PCF file"
    ntab, = struct.unpack("<I", data[4:8])
    tables = {}
    for i in range(ntab):
        t, fmt, size, off = struct.unpack("<IIII", data[8 + i * 16:24 + i * 16])
        tables[t] = (fmt, size, off)

    def bo(fmt):  # byte order of a table's integers
        return ">" if (fmt & 0x04) else "<"

    # BDF encodings (type 32): two-byte JIS codes -> glyph index
    fmt, _, off = tables[32]
    e = bo(fmt)
    min2, max2, min1, max1, _d = struct.unpack(e + "HHHHH", data[off + 4:off + 14])
    ncol, nrow = max2 - min2 + 1, max1 - min1 + 1
    enc = struct.unpack(e + "H" * (ncol * nrow),
                        data[off + 14: off + 14 + 2 * ncol * nrow])

    def glyph_index(jis):
        b1, b2 = jis >> 8, jis & 0xFF
        if not (min1 <= b1 <= max1 and min2 <= b2 <= max2):
            return None
        gi = enc[(b1 - min1) * ncol + (b2 - min2)]
        return None if gi == 0xFFFF else gi

    # Bitmaps (type 8)
    fmt, _, off = tables[8]
    e = bo(fmt)
    pad = 1 << (fmt & 0x03)
    bit_msb = bool(fmt & 0x08)
    gcnt, = struct.unpack(e + "I", data[off + 4:off + 8])
    offsets = struct.unpack(e + "I" * gcnt, data[off + 8:off + 8 + 4 * gcnt])
    bmp_base = off + 8 + 4 * gcnt + 16

    # Metrics (type 4), compressed: u16 count, then 5 biased bytes per glyph
    fmt, _, off = tables[4]
    e = bo(fmt)
    assert fmt & 0x100, "expected compressed metrics"
    mcnt, = struct.unpack(e + "H", data[off + 4:off + 6])
    metrics = []
    p = off + 6
    for i in range(mcnt):
        l, r, w, a, d = (b - 0x80 for b in data[p:p + 5])
        metrics.append((l, r, w, a, d))
        p += 5

    def glyph_rows(gi):
        """Return 16 rows of 16 bits (bit15 = leftmost pixel)."""
        l, r, w, a, d = metrics[gi]
        width, height = r - l, a + d
        rowbytes = ((width + 7) // 8 + pad - 1) // pad * pad
        start = bmp_base + offsets[gi]
        out = []
        for y in range(16):
            v = 0
            if 0 <= y - (16 - height) - 0 and y < height + (16 - height):
                pass
            # place glyph rows so the baseline sits at row 14 (ascent)
            src_y = y - (14 - a)
            if 0 <= src_y < height:
                row = data[start + src_y * rowbytes:
                           start + (src_y + 1) * rowbytes]
                for x in range(16):
                    sx = x - l
                    if 0 <= sx < width:
                        byte = row[sx >> 3]
                        bit = (byte >> (7 - (sx & 7))) if bit_msb \
                            else (byte >> (sx & 7)) & 1
                        if bit & 1:
                            v |= 0x8000 >> x
            out.append(v)
        return out

    return glyph_index, glyph_rows


# --------------------------------------------------------------------------
# Font asset
# --------------------------------------------------------------------------
def build_font(pcf_path, jis_map_path):
    glyph_index, glyph_rows = parse_pcf(pcf_path)

    cp_to_jis = {}
    with open(jis_map_path, encoding="ascii", errors="replace") as f:
        for line in f:
            if not line.startswith("0x"):
                continue
            parts = line.split()
            # JIS0208.TXT columns: Shift-JIS code, JIS X 0208 code, Unicode.
            jis, cp = int(parts[1], 16), int(parts[2], 16)
            cp_to_jis[cp] = jis

    glyph_ids = {}   # jis -> glyph slot
    glyphs = []      # list of 16 u16 rows
    cmap = []        # (codepoint, glyph slot)
    for cp in sorted(cp_to_jis):
        jis = cp_to_jis[cp]
        gi = glyph_index(jis)
        if gi is None:
            continue
        if jis not in glyph_ids:
            glyph_ids[jis] = len(glyphs)
            glyphs.append(glyph_rows(gi))
        cmap.append((cp, glyph_ids[jis]))

    out = io.BytesIO()
    out.write(b"JPF1")
    out.write(struct.pack("<II", len(cmap), len(glyphs)))
    for cp, slot in cmap:
        out.write(struct.pack("<HH", cp, slot))
    for rows in glyphs:
        for v in rows:
            out.write(struct.pack(">H", v))
    return out.getvalue(), {cp for cp, _ in cmap}, len(cmap), len(glyphs)


# --------------------------------------------------------------------------
# Dictionary asset (IPADIC)
# --------------------------------------------------------------------------
def kata_to_hira(s):
    return "".join(chr(ord(c) - 0x60) if 0x30A1 <= ord(c) <= 0x30F6 else c
                   for c in s)


def valid_reading(r):
    return 1 <= len(r) <= MAX_READING_KANA and all(
        0x30A1 <= ord(c) <= 0x30F6 or ord(c) == 0x30FC for c in r)


def build_dict(csv_dir, font_cps):
    best = {}  # (reading_hira, surface) -> min cost
    import os
    for name in DICT_FILES:
        path = os.path.join(csv_dir, name)
        if not os.path.exists(path):
            print(f"  warn: {name} not found, skipped")
            continue
        with open(path, encoding="euc-jp", errors="ignore", newline="") as f:
            for row in csv.reader(f):
                if len(row) < 12:
                    continue
                surface, reading = row[0], row[11]
                try:
                    cost = int(row[3])
                except ValueError:
                    continue
                if not valid_reading(reading):
                    continue
                if not (1 <= len(surface) <= MAX_SURFACE_CHARS):
                    continue
                if any(ord(c) not in font_cps for c in surface):
                    continue  # not displayable on the console font
                hira = kata_to_hira(reading)
                # A pure-hiragana surface identical to the reading is the
                # input itself, not a conversion candidate.
                if surface == hira and all(0x3040 <= ord(c) <= 0x30FF
                                           for c in surface):
                    continue
                key = (hira, surface)
                if key not in best or cost < best[key]:
                    best[key] = cost

    by_reading = defaultdict(list)
    for (hira, surface), cost in best.items():
        by_reading[hira].append((cost, surface))
    for hira in by_reading:
        by_reading[hira].sort()
        by_reading[hira] = [s for _, s in by_reading[hira][:MAX_CANDIDATES]]

    # Keep the most common readings (lowest best-candidate cost) up to cap.
    mincost = {}
    for (hira, _s), cost in best.items():
        if hira not in mincost or cost < mincost[hira]:
            mincost[hira] = cost
    ranked = sorted(by_reading.keys(), key=lambda h: mincost[h])
    kept = sorted(ranked[:MAX_READINGS],
                  key=lambda h: h.encode("utf-8"))

    pool = io.BytesIO()
    cand = io.BytesIO()
    index = []
    for hira in kept:
        roff = pool.tell()
        pool.write(hira.encode("utf-8") + b"\0")
        coff = cand.tell()
        cands = by_reading[hira]
        cand.write(bytes([len(cands)]))
        for s in cands:
            b = s.encode("utf-8")
            cand.write(bytes([len(b)]) + b)
        index.append((roff, coff))

    pool_b, cand_b = pool.getvalue(), cand.getvalue()
    out = io.BytesIO()
    out.write(b"JPD1")
    pool_off = 16 + 8 * len(index)
    cand_off = pool_off + len(pool_b)
    out.write(struct.pack("<III", len(index), pool_off, cand_off))
    for roff, coff in index:
        out.write(struct.pack("<II", roff, coff))
    out.write(pool_b)
    out.write(cand_b)
    return out.getvalue(), dict(by_reading), len(index)


def main():
    pcf, jismap, csv_dir = sys.argv[1], sys.argv[2], sys.argv[3]
    outdir = sys.argv[4] if len(sys.argv) > 4 else "02-baremetal-os"

    font_bin, font_cps, n_map, n_glyphs = build_font(pcf, jismap)
    print(f"font: {n_map} codepoints, {n_glyphs} glyphs, "
          f"{len(font_bin)} bytes")

    dict_bin, by_reading, n_readings = build_dict(csv_dir, font_cps)
    print(f"dict: {n_readings} readings, {len(dict_bin)} bytes")

    import os
    with open(os.path.join(outdir, "jpfont.bin"), "wb") as f:
        f.write(font_bin)
    with open(os.path.join(outdir, "jpdict.bin"), "wb") as f:
        f.write(dict_bin)

    # Sanity: words the IME verification will rely on.
    for w in ["にほんご", "とうきょう", "かんじ", "がっこう", "せんせい",
              "でんしゃ", "あした", "きょう", "わたし", "たべる",
              "おおきい", "さくら", "ふじさん", "でんわ", "にほん"]:
        print(f"  {w}: {by_reading.get(w, ['<MISSING>'])[:4]}")


if __name__ == "__main__":
    main()
