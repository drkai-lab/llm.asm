# 04-pixel-baremetal — Pixel (ARM64) ベアメタル調査用スタブ

`boot_stub.S` は QEMU の `virt` マシンで起動し、PL011 UART (0x09000000) に
バナーを出すだけの最小 AArch64 ブートスタブ。

```sh
make stub.bin
make run        # qemu-system-aarch64 -M virt -kernel stub.bin -nographic
```

確認済み出力:

```
llm-os pixel-baremetal stub: hello from AArch64 on QEMU virt
```

注意: これは「汎用 ARM64 イメージが QEMU virt で起動し MMIO UART 出力できる」
ことの実証であり、Tensor (zumapro) 実機で起動することの実証ではない。
実機向けの論点 (boot.img 化、DTB、bootfb、UART@0x10870000 等) は
~/workspace/llm-os/PIXEL-DESIGN.md に整理した。

QEMU virt のマシンモデル (PL011 / virtio / FDT) は crosvm ゲストに近く、
PIXEL-DESIGN.md の路線B (AVF/pKVM ゲスト) のゲストカーネル雛形としても使う。
