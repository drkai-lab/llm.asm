# Build BOOTX64.EFI (asm-llm UEFI loader) with the host gcc/binutils:
# freestanding C -> ELF64 shared object -> PE via elf2efi.py.
CC      := gcc
LD      := ld
CFLAGS  := -fpic -fvisibility=hidden -fno-plt -ffreestanding \
           -fno-stack-protector -mno-red-zone -O2 -Wall -Wextra

all: BOOTX64.EFI

loader.o: loader.c efi.h bootinfo.h
	$(CC) $(CFLAGS) -c $< -o $@

crt0.o: crt0.S
	$(CC) -c $< -o $@

relocate.o: relocate.c
	$(CC) $(CFLAGS) -c $< -o $@

loader.so: crt0.o loader.o relocate.o uefi.ld
	$(LD) -shared -Bsymbolic -z noexecstack -T uefi.ld -o $@ crt0.o loader.o relocate.o

BOOTX64.EFI: loader.so elf2efi.py
	python3 elf2efi.py loader.so BOOTX64.EFI

clean:
	rm -f *.o loader.so BOOTX64.EFI

.PHONY: all clean
