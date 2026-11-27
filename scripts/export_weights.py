#!/usr/bin/env python3
"""
Export Qwen3 (BF16 safetensors + tokenizer.json) into a compact,
64-byte aligned, directly mmap-able .asmbin file for pure x86-64 asm-llm.

Weight formats:
  Q8_0 (v1/v2, default): Per-row split Q8_0 (block size = 32, symmetric
    int8 in [-127, 127]). Each row of K elements (K multiple of 32):
    - v2 (--scale-dtype fp16, default): [K int8 weights][K/32 * 2B fp16 scales]
      For Qwen3-0.6B (K in {1024, 2048, 3072}), row strides are {1088, 2176, 3264} B.
    - v1 (--scale-dtype fp32):          [K int8 weights][K/32 * 4B fp32 scales]
      For Qwen3-0.6B (K in {1024, 2048, 3072}), row strides are {1152, 2304, 3456} B.
  Q4_0 (v3 only, --quant q4_0): GGUF-style interleaved blocks. Each block of
    32 values = [fp16 scale (2B)][16 bytes of 4-bit values]; byte j holds
    value j in its LOW nibble and value j+16 in its HIGH nibble, and the
    dequantized value is (nibble - 8) * scale. Row stride = (K/32) * 18 B.
  Every row stride is an exact multiple of 64 bytes, ensuring 32-byte aligned AVX2 loads.

.asmbin v3 header: identical 128-byte layout to v1/v2, but the 16 reserved
tail bytes are used: off_lm_head (u64, offset 112; 0 = tied, use embed
section), quant (u32, offset 120; 0 = Q8_0, 1 = Q4_0), reserved (u32, 124).
v3 is emitted when --quant q4_0 is selected, when the model is untied
(tie_word_embeddings=False, lm_head written as its own section), or when
--force-untied is given. Q8_0 tied exports stay byte-identical v1/v2.
"""

import argparse
import json
import os
import struct
import time
import numpy as np

MAGIC = b"ASML"
VERSION_V1 = 1
VERSION_V2 = 2
VERSION_V3 = 3
FLAG_TIED_EMB = 1
FLAG_QK_NORM = 2
FLAG_FP16_SCALES = 4
QUANT_Q8_0 = 0
QUANT_Q4_0 = 1
HEADER_SIZE = 128
TOK_HEADER_SIZE = 64
HT_BITS = 19
HT_SIZE = 1 << HT_BITS  # 524,288 slots for 151,387 merges (load factor ~0.289)
HT_MASK = HT_SIZE - 1
FIB_MULT = 0x9E3779B97F4A7C15


def align64(n: int) -> int:
    return (n + 63) & ~63


def pad64(f) -> int:
    pos = f.tell()
    aligned = align64(pos)
    if aligned > pos:
        f.write(b"\x00" * (aligned - pos))
    return aligned


def bytes_to_unicode():
    bs = (
        list(range(ord("!"), ord("~") + 1))
        + list(range(ord("¡"), ord("¬") + 1))
        + list(range(ord("®"), ord("ÿ") + 1))
    )
    cs = bs[:]
    n = 0
    for b in range(256):
        if b not in bs:
            bs.append(b)
            cs.append(256 + n)
            n += 1
    return dict(zip(bs, [chr(c) for c in cs]))


def load_safetensors_header(path: str):
    with open(path, "rb") as f:
        hdr_len = struct.unpack("<Q", f.read(8))[0]
        hdr = json.loads(f.read(hdr_len))
    data_offset = 8 + hdr_len
    return hdr, data_offset


def read_tensor_f32(f, hdr, data_offset: int, name: str) -> np.ndarray:
    meta = hdr[name]
    dtype = meta["dtype"]
    shape = tuple(meta["shape"])
    start, end = meta["data_offsets"]
    f.seek(data_offset + start)
    raw = f.read(end - start)
    if dtype == "BF16":
        u16 = np.frombuffer(raw, dtype=np.uint16)
        f32 = (u16.astype(np.uint32) << 16).view(np.float32)
        return f32.reshape(shape)
    elif dtype == "F32":
        return np.frombuffer(raw, dtype=np.float32).reshape(shape).copy()
    elif dtype == "F16":
        return np.frombuffer(raw, dtype=np.float16).astype(np.float32).reshape(shape)
    else:
        raise ValueError(f"Unsupported dtype {dtype} for tensor {name}")


class TensorStore:
    """Tensor reader for a HuggingFace checkpoint directory.

    Supports both layouts:
      - single file: model.safetensors
      - sharded: model-XXXXX-of-XXXXX.safetensors files mapped by
        model.safetensors.index.json ("weight_map": tensor -> shard file)

    Shard files are opened lazily and cached (header parsed once per
    shard), so peak memory stays at one tensor plus the shard headers.
    """

    def __init__(self, model_dir: str):
        self.model_dir = model_dir
        index_path = os.path.join(model_dir, "model.safetensors.index.json")
        if os.path.exists(index_path):
            with open(index_path, "r") as f:
                index = json.load(f)
            self.weight_map = dict(index["weight_map"])
            print(f"Sharded checkpoint: {len(self.weight_map)} tensors in "
                  f"{len(set(self.weight_map.values()))} shard(s) (index.json)")
        else:
            single = os.path.join(model_dir, "model.safetensors")
            hdr, _ = load_safetensors_header(single)
            self.weight_map = {name: "model.safetensors"
                               for name in hdr if name != "__metadata__"}
        self._shards = {}  # filename -> (fileobj, hdr, data_offset)

    def __contains__(self, name: str) -> bool:
        return name in self.weight_map

    def _shard(self, filename: str):
        if filename not in self._shards:
            path = os.path.join(self.model_dir, filename)
            hdr, data_offset = load_safetensors_header(path)
            self._shards[filename] = (open(path, "rb"), hdr, data_offset)
        return self._shards[filename]

    def read_f32(self, name: str) -> np.ndarray:
        f, hdr, data_offset = self._shard(self.weight_map[name])
        return read_tensor_f32(f, hdr, data_offset, name)

    def close(self):
        for f, _, _ in self._shards.values():
            f.close()
        self._shards.clear()


def quantize_matrix_q8_0_row_split(w: np.ndarray, scale_dtype: str = "fp16") -> bytes:
    """Quantize [M, K] float32 matrix into per-row split Q8_0 bytes."""
    assert w.ndim == 2
    M, K = w.shape
    assert K % 32 == 0, f"K={K} must be a multiple of 32"
    nb = K // 32
    blocks = w.reshape(M, nb, 32).astype(np.float32, copy=False)
    amax = np.max(np.abs(blocks), axis=2)  # [M, nb]
    scale_f32 = np.where(amax > 0.0, amax / np.float32(127.0), np.float32(0.0)).astype(np.float32)
    if scale_dtype == "fp16":
        scale_f16 = scale_f32.astype(np.float16)
        scale_eff = scale_f16.astype(np.float32)
        inv_scale = np.where(scale_eff > 0.0, np.float32(1.0) / scale_eff, np.float32(0.0)).astype(np.float32)
        q = np.clip(np.rint(blocks * inv_scale[:, :, None]), -127, 127).astype(np.int8)
        s_bytes = scale_f16.astype("<f2").view(np.uint8).reshape(M, nb * 2)
        scale_bytes_per_block = 2
    elif scale_dtype == "fp32":
        inv_scale = np.where(scale_f32 > 0.0, np.float32(1.0) / scale_f32, np.float32(0.0)).astype(np.float32)
        q = np.clip(np.rint(blocks * inv_scale[:, :, None]), -127, 127).astype(np.int8)
        s_bytes = scale_f32.astype("<f4").view(np.uint8).reshape(M, nb * 4)
        scale_bytes_per_block = 4
    else:
        raise ValueError(f"Unsupported scale_dtype: {scale_dtype}")
    q_flat = q.reshape(M, K)  # [M, K] int8
    # Pack each row contiguously: [K int8][nb*scale_bytes_per_block scale bytes]
    row_packed = np.concatenate([q_flat.view(np.uint8), s_bytes], axis=1)
    assert row_packed.shape == (M, K + nb * scale_bytes_per_block)
    return row_packed.tobytes()


def quantize_matrix_q4_0(w: np.ndarray) -> bytes:
    """Quantize [M, K] float32 matrix into GGUF-style Q4_0 bytes.

    Per block of 32 values: scale = max(|w|) / 7 in fp16, nibbles are
    round(w / scale) + 8 clamped to [0, 15]. Byte j packs value j in its
    low nibble and value j+16 in its high nibble (GGUF Q4_0 order).
    Row stride = (K / 32) * 18 bytes (a multiple of 64 for all Qwen3 dims,
    which are multiples of 1024).
    """
    assert w.ndim == 2
    M, K = w.shape
    assert K % 32 == 0, f"K={K} must be a multiple of 32"
    nb = K // 32
    row_stride = nb * 18
    # Note: row_stride is a multiple of 64 for all Qwen3 K (multiples of
    # 1024). For other K the matrix-boundary pad64 here and the ALIGN64 in
    # transformer.asm still keep exporter and runtime layouts identical.
    blocks = w.reshape(M, nb, 32).astype(np.float32, copy=False)
    amax = np.max(np.abs(blocks), axis=2)  # [M, nb]
    scale_f16 = (amax / np.float32(7.0)).astype(np.float16)
    scale_eff = scale_f16.astype(np.float32)
    inv_scale = np.where(scale_eff > 0.0, np.float32(1.0) / scale_eff, np.float32(0.0)).astype(np.float32)
    q = np.clip(np.rint(blocks * inv_scale[:, :, None]) + 8, 0, 15).astype(np.uint8)  # [M, nb, 32]
    packed = q[:, :, :16] | (q[:, :, 16:] << 4)  # [M, nb, 16]
    out = np.empty((M, nb, 18), dtype=np.uint8)
    out[:, :, 0:2] = scale_f16.astype("<f2").view(np.uint8).reshape(M, nb, 2)
    out[:, :, 2:18] = packed
    return out.tobytes()


def dequantize_matrix_q4_0(buf: bytes, M: int, K: int) -> np.ndarray:
    """Reference dequantizer for quantize_matrix_q4_0 output (tests/tools)."""
    nb = K // 32
    raw = np.frombuffer(buf, dtype=np.uint8).reshape(M, nb, 18)
    scales = raw[:, :, 0:2].copy().view(np.float16).reshape(M, nb).astype(np.float32)
    packed = raw[:, :, 2:18]
    q = np.empty((M, nb, 32), dtype=np.uint8)
    q[:, :, :16] = packed & 0x0F
    q[:, :, 16:] = packed >> 4
    return ((q.astype(np.float32) - 8.0) * scales[:, :, None]).reshape(M, K)


def build_tokenizer_blob(tok_json_path: str, vocab_size: int) -> bytes:
    with open(tok_json_path, "r", encoding="utf-8") as f:
        tj = json.load(f)

    vocab = tj["model"]["vocab"]
    merges = tj["model"]["merges"]
    added_tokens = tj.get("added_tokens", [])

    b2u = bytes_to_unicode()
    u2b = {v: k for k, v in b2u.items()}

    # 1. byte_to_tok[256]
    byte_to_tok = np.array([vocab[b2u[b]] for b in range(256)], dtype=np.uint32)

    # 2. Raw decoded UTF-8 byte string for every token ID 0..vocab_size-1
    tok_raw = [b""] * vocab_size
    for piece, tid in vocab.items():
        if tid < vocab_size:
            tok_raw[tid] = bytes(u2b[ch] for ch in piece)
    for at in added_tokens:
        tid = at["id"]
        if tid < vocab_size:
            tok_raw[tid] = at["content"].encode("utf-8")

    tok_offsets = np.zeros(vocab_size + 1, dtype=np.uint32)
    chunks = []
    cur = 0
    for tid in range(vocab_size):
        b = tok_raw[tid]
        tok_offsets[tid] = cur
        chunks.append(b)
        cur += len(b)
    tok_offsets[vocab_size] = cur
    tok_bytes = b"".join(chunks)

    # 3. Pre-built Fibonacci-hashed open-addressing merge table
    # Entry layout (16 bytes): <Q key, <I merged_id, <I rank (0xFFFFFFFF = empty)
    ht_keys = np.zeros(HT_SIZE, dtype=np.uint64)
    ht_merged = np.zeros(HT_SIZE, dtype=np.uint32)
    ht_rank = np.full(HT_SIZE, 0xFFFFFFFF, dtype=np.uint32)

    max_probe = 0
    total_probes = 0
    for rank, m in enumerate(merges):
        if isinstance(m, list):
            a, b = m[0], m[1]
        else:
            a, b = m.split(" ")
        ia = vocab[a]
        ib = vocab[b]
        ic = vocab[a + b]
        key = (ia << 32) | ib
        slot = ((key * FIB_MULT) & 0xFFFFFFFFFFFFFFFF) >> (64 - HT_BITS)
        probes = 1
        while ht_rank[slot] != 0xFFFFFFFF:
            slot = (slot + 1) & HT_MASK
            probes += 1
        ht_keys[slot] = key
        ht_merged[slot] = ic
        ht_rank[slot] = rank
        total_probes += probes
        if probes > max_probe:
            max_probe = probes

    print(
        f"Tokenizer: {len(merges)} merges in {HT_SIZE} slots "
        f"(load={len(merges)/HT_SIZE:.3f}, avg_probe={total_probes/len(merges):.2f}, max_probe={max_probe}), "
        f"tok_bytes={len(tok_bytes):,} B"
    )

    # Pack structured array for merge table
    ht_dtype = np.dtype([("key", "<u8"), ("merged_id", "<u4"), ("rank", "<u4")])
    ht_arr = np.empty(HT_SIZE, dtype=ht_dtype)
    ht_arr["key"] = ht_keys
    ht_arr["merged_id"] = ht_merged
    ht_arr["rank"] = ht_rank
    ht_bytes = ht_arr.tobytes()

    # Lay out sub-sections inside tokenizer blob (all 64-byte aligned relative to blob start)
    off_byte_to_tok = TOK_HEADER_SIZE
    off_tok_offsets = align64(off_byte_to_tok + byte_to_tok.nbytes)
    off_tok_bytes = align64(off_tok_offsets + tok_offsets.nbytes)
    off_merge_ht = align64(off_tok_bytes + len(tok_bytes))
    total_tok_size = align64(off_merge_ht + len(ht_bytes))

    buf = bytearray(total_tok_size)
    struct.pack_into(
        "<QQQQ",
        buf,
        0,
        off_byte_to_tok,
        off_tok_offsets,
        off_tok_bytes,
        off_merge_ht,
    )
    buf[off_byte_to_tok : off_byte_to_tok + byte_to_tok.nbytes] = byte_to_tok.tobytes()
    buf[off_tok_offsets : off_tok_offsets + tok_offsets.nbytes] = tok_offsets.tobytes()
    buf[off_tok_bytes : off_tok_bytes + len(tok_bytes)] = tok_bytes
    buf[off_merge_ht : off_merge_ht + len(ht_bytes)] = ht_bytes
    return bytes(buf)


def export_model(model_dir: str, out_path: str, max_seq_len: int = 4096, scale_dtype: str = "fp16",
                 quant: str = "q8_0", force_untied: bool = False):
    t0 = time.time()
    use_fp16 = scale_dtype == "fp16"
    quant_id = QUANT_Q4_0 if quant == "q4_0" else QUANT_Q8_0

    def quantize(mat: np.ndarray) -> bytes:
        if quant_id == QUANT_Q4_0:
            return quantize_matrix_q4_0(mat)
        return quantize_matrix_q8_0_row_split(mat, scale_dtype=scale_dtype)

    def write_quantized(out_f, mat: np.ndarray) -> None:
        # Q4_0 blocks are independent per 32 values, so quantizing row
        # chunks and concatenating is byte-identical to quantizing the
        # whole matrix at once -- but avoids several full-size float32
        # temporaries. Whole-matrix Q4_0 quantization of an 8B embed /
        # lm_head (151936x4096 f32 = 2.5 GiB) peaks above 7 GiB and gets
        # OOM-killed on small machines; chunked peaks at the input plus
        # one chunk of workspace. Q8_0 keeps the legacy single-shot path.
        if quant_id == QUANT_Q4_0:
            rows_per_chunk = 2048
            for s in range(0, mat.shape[0], rows_per_chunk):
                out_f.write(quantize_matrix_q4_0(mat[s:s + rows_per_chunk]))
        else:
            out_f.write(quantize(mat))
    with open(os.path.join(model_dir, "config.json"), "r") as f:
        cfg = json.load(f)

    dim = int(cfg["hidden_size"])
    hidden_dim = int(cfg["intermediate_size"])
    n_layers = int(cfg["num_hidden_layers"])
    n_heads = int(cfg["num_attention_heads"])
    n_kv_heads = int(cfg["num_key_value_heads"])
    head_dim = int(cfg["head_dim"])
    vocab_size = int(cfg["vocab_size"])
    rms_norm_eps = float(cfg["rms_norm_eps"])
    rope_theta = float(cfg["rope_theta"])
    tie_emb = bool(cfg.get("tie_word_embeddings", True))

    # v3 is required for Q4_0 and for any untied export (separate lm_head
    # section); tied Q8_0 keeps the legacy v1/v2 format byte-for-byte.
    untied = force_untied or not tie_emb
    version = VERSION_V3 if (quant_id == QUANT_Q4_0 or untied) else (VERSION_V2 if use_fp16 else VERSION_V1)

    tok_path = os.path.join(model_dir, "tokenizer.json")
    store = TensorStore(model_dir)

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    tok_blob = build_tokenizer_blob(tok_path, vocab_size)

    with open(out_path, "wb") as out:
        # Reserve header
        out.write(b"\x00" * HEADER_SIZE)

        # 1. Tokenizer section
        off_tokenizer = pad64(out)
        out.write(tok_blob)

        # 2. Embeddings (lm_head lives here too when tied; see section 5)
        off_embed = pad64(out)
        emb = store.read_f32("model.embed_tokens.weight")
        assert emb.shape == (vocab_size, dim), f"Unexpected embed shape {emb.shape}"
        if "lm_head.weight" in store and tie_emb and not force_untied:
            lmh = store.read_f32("lm_head.weight")
            max_diff = float(np.max(np.abs(emb - lmh)))
            assert max_diff == 0.0, f"tie_word_embeddings=True but diff={max_diff}"
            print("Verified embed_tokens == lm_head exact (max_diff=0.0)")
            del lmh
        print(f"Quantizing embed_tokens {emb.shape} -> {quant} (scale_dtype={scale_dtype}, v{version})...")
        write_quantized(out, emb)
        del emb

        # 3. Transformer layers (fixed 64-byte aligned stride)
        off_layers = pad64(out)
        layer_stride = 0
        for l in range(n_layers):
            layer_start = pad64(out)
            prefix = f"model.layers.{l}"

            # 4 FP32 norm vectors
            in_norm = store.read_f32(f"{prefix}.input_layernorm.weight")
            q_norm = store.read_f32(f"{prefix}.self_attn.q_norm.weight")
            k_norm = store.read_f32(f"{prefix}.self_attn.k_norm.weight")
            post_norm = store.read_f32(f"{prefix}.post_attention_layernorm.weight")

            assert in_norm.shape == (dim,)
            assert q_norm.shape == (head_dim,)
            assert k_norm.shape == (head_dim,)
            assert post_norm.shape == (dim,)

            out.write(in_norm.astype("<f4").tobytes())
            out.write(q_norm.astype("<f4").tobytes())
            out.write(k_norm.astype("<f4").tobytes())
            out.write(post_norm.astype("<f4").tobytes())

            # 7 projection matrices in fixed order
            proj_specs = [
                (f"{prefix}.self_attn.q_proj.weight", (n_heads * head_dim, dim)),
                (f"{prefix}.self_attn.k_proj.weight", (n_kv_heads * head_dim, dim)),
                (f"{prefix}.self_attn.v_proj.weight", (n_kv_heads * head_dim, dim)),
                (f"{prefix}.self_attn.o_proj.weight", (dim, n_heads * head_dim)),
                (f"{prefix}.mlp.gate_proj.weight", (hidden_dim, dim)),
                (f"{prefix}.mlp.up_proj.weight", (hidden_dim, dim)),
                (f"{prefix}.mlp.down_proj.weight", (dim, hidden_dim)),
            ]
            for name, expected_shape in proj_specs:
                pad64(out)
                mat = store.read_f32(name)
                assert mat.shape == expected_shape, f"{name}: got {mat.shape}, expected {expected_shape}"
                write_quantized(out, mat)

            layer_end = pad64(out)
            this_stride = layer_end - layer_start
            if l == 0:
                layer_stride = this_stride
            else:
                assert this_stride == layer_stride, f"Layer {l} stride {this_stride} != {layer_stride}"

            if (l + 1) % 7 == 0 or l == n_layers - 1:
                print(f"  Exported layer {l + 1}/{n_layers} (stride={layer_stride:,} B)")

        # 4. Final RMSNorm
        off_final_norm = pad64(out)
        final_norm = store.read_f32("model.norm.weight")
        assert final_norm.shape == (dim,)
        out.write(final_norm.astype("<f4").tobytes())

        # 5. Untied lm_head (v3 only): its own section, same quantization as
        # every other matrix. Source is lm_head.weight when the checkpoint
        # has one; --force-untied on a tied checkpoint duplicates embed.
        off_lm_head = 0
        if untied:
            off_lm_head = pad64(out)
            if "lm_head.weight" in store:
                lmh = store.read_f32("lm_head.weight")
                src = "lm_head.weight"
            else:
                lmh = store.read_f32("model.embed_tokens.weight")
                src = "model.embed_tokens.weight (tied copy)"
            assert lmh.shape == (vocab_size, dim), f"Unexpected lm_head shape {lmh.shape}"
            print(f"Quantizing lm_head {lmh.shape} -> {quant} (untied, from {src})...")
            write_quantized(out, lmh)
            del lmh

        file_size = pad64(out)

        # Write 128-byte header
        flags = (FLAG_TIED_EMB if tie_emb and not force_untied else 0) | FLAG_QK_NORM | (FLAG_FP16_SCALES if use_fp16 else 0)
        eos_1 = 151645  # <|im_end|>
        eos_2 = 151643  # <|endoftext|>
        hdr_args = [
            MAGIC,
            version,
            dim,
            hidden_dim,
            n_layers,
            n_heads,
            n_kv_heads,
            head_dim,
            vocab_size,
            max_seq_len,
            rms_norm_eps,
            rope_theta,
            eos_1,
            eos_2,
            HT_MASK,
            flags,
            off_tokenizer,
            off_embed,
            off_layers,
            layer_stride,
            off_final_norm,
            file_size,
        ]
        if version >= VERSION_V3:
            # Reserved tail: off_lm_head (u64), quant (u32), reserved (u32)
            header = struct.pack("<4sIIIIIIIIIffIIIIQQQQQQQII", *hdr_args, off_lm_head, quant_id, 0)
        else:
            header = struct.pack("<4sIIIIIIIIIffIIIIQQQQQQ16s", *hdr_args, b"\x00" * 16)
        assert len(header) == HEADER_SIZE
        out.seek(0)
        out.write(header)

    store.close()

    dt = time.time() - t0
    print(f"\nExport complete: {out_path}")
    print(f"  Format       : .asmbin v{version} (quant={quant}, scale_dtype={scale_dtype}, flags=0x{flags:x})")
    print(f"  Total size   : {file_size:,} bytes ({file_size / (1024**2):.2f} MiB)")
    print(f"  off_tokenizer: {off_tokenizer:,}")
    print(f"  off_embed    : {off_embed:,}")
    print(f"  off_layers   : {off_layers:,} (stride={layer_stride:,} x {n_layers})")
    print(f"  off_final_nrm: {off_final_norm:,}")
    print(f"  off_lm_head  : {off_lm_head:,}")
    print(f"  Elapsed      : {dt:.2f} s")


def main():
    ap = argparse.ArgumentParser(description="Export Qwen3 safetensors to .asmbin (Q8_0 v1/v2, Q4_0 / untied v3)")
    ap.add_argument("--model-dir", default="models/qwen3-0.6b-bf16", help="Directory containing config.json, model.safetensors, tokenizer.json")
    ap.add_argument("--out", default="models/qwen3-0.6b-q8_0.asmbin", help="Output .asmbin path")
    ap.add_argument("--max-seq-len", type=int, default=4096)
    ap.add_argument("--scale-dtype", choices=["fp16", "fp32"], default="fp16", help="Per-block Q8_0 scale dtype (fp16 -> v2 compact, fp32 -> v1 legacy)")
    ap.add_argument("--quant", choices=["q8_0", "q4_0"], default="q8_0", help="Weight quantization (q4_0 -> .asmbin v3, GGUF-style blocks)")
    ap.add_argument("--force-untied", action="store_true", help="Write lm_head as its own v3 section even for tied models (duplicates embed when no lm_head.weight exists)")
    args = ap.parse_args()
    export_model(args.model_dir, args.out, args.max_seq_len, scale_dtype=args.scale_dtype,
                 quant=args.quant, force_untied=args.force_untied)


if __name__ == "__main__":
    main()
