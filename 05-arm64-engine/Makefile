# asm-llm ARM64 port — builds a static aarch64 Linux binary.
#
#   make            -> build/asm-llm-arm64 (cross-compiled with aarch64 gcc)
#   make run-qemu   -> smoke test under qemu-aarch64 (needs ../models/)
#   make verify     -> token-parity check vs the recorded x86 reference
#
# The binary is static so it can be dropped into the Pixel Linux terminal
# (Debian VM, route B) without matching the VM's libc, or onto any aarch64
# Linux for route A experiments.

CROSS   ?= aarch64-linux-gnu-
CC      := $(CROSS)gcc
CFLAGS  := -O2 -std=c11 -Wall -Wextra -Wno-unused-parameter \
           -ffp-contract=off -march=armv8.2-a+dotprod+fp16 \
           -static -pthread
SRC     := src/main.c src/transformer.c src/tokenizer.c src/threads.c \
           src/fp64.c src/kernels.S
BUILD   := build
BIN     := $(BUILD)/asm-llm-arm64

all: $(BIN)

$(BIN): $(SRC) src/engine.h | $(BUILD)
	$(CC) $(CFLAGS) -o $@ $(SRC) -lm

$(BUILD):
	mkdir -p $(BUILD)

MODEL ?= ../models/qwen3-0.6b-q8_0.asmbin
PROMPT ?= The capital of France is

run-qemu: $(BIN)
	qemu-aarch64 -cpu max $(BIN) -m $(MODEL) -p "$(PROMPT)" -n 24 -t 4 \
		--print-tokens

# Reference (x86 asm-llm, greedy, -t 4): see README.md "Verification"
verify: $(BIN)
	@echo "== Q8 chat =="
	qemu-aarch64 -cpu max $(BIN) -m ../models/qwen3-0.6b-q8_0.asmbin \
		-p "$(PROMPT)" -n 24 -t 4 --print-tokens 2>&1 | grep GEN_TOKENS
	@echo "expected: GEN_TOKENS:785,6722,315,9625,374,3070,59604,334,13"
	@echo "== Q4 chat =="
	qemu-aarch64 -cpu max $(BIN) -m ../models/qwen3-0.6b-q4_0.asmbin \
		-p "$(PROMPT)" -n 24 -t 4 --print-tokens 2>&1 | grep GEN_TOKENS
	@echo "expected: GEN_TOKENS:785,6722,315,9625,374,3070,59604,334,13"
	@echo "== Q8 raw =="
	qemu-aarch64 -cpu max $(BIN) -m ../models/qwen3-0.6b-q8_0.asmbin \
		-p "$(PROMPT)" -n 16 -t 4 --raw --print-tokens 2>&1 | grep GEN_TOKENS
	@echo "expected: GEN_TOKENS:12095,13,576,6722,315,9625,374,1083,279,6722,315,279,5429,315,9625,13"

clean:
	rm -rf $(BUILD)

.PHONY: all run-qemu verify clean
