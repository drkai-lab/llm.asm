CC      = aarch64-linux-gnu-gcc
OBJCOPY = aarch64-linux-gnu-objcopy

stub.elf: boot_stub.S link.ld
	$(CC) -nostdlib -ffreestanding -T link.ld boot_stub.S -o $@

stub.bin: stub.elf
	$(OBJCOPY) -O binary $< $@

run: stub.bin
	qemu-system-aarch64 -M virt -cpu cortex-a72 -m 512M \
	    -kernel stub.bin -nographic -serial mon:stdio

.PHONY: run
