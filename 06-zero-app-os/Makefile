NASM    := nasm
LD      := ld
OBJCOPY := objcopy
CC      := gcc

SRC_DIR := src
BUILD   := build
# NET=1 links lwIP + BearSSL + a legacy virtio-net driver (needs gcc).
# The default build stays pure NASM.
NET     ?= 0
AFLAGS  := -f elf64 -I$(SRC_DIR)/
LDFLAGS := -m elf_x86_64 -T linker.ld --gc-sections -s -z max-page-size=0x1000 -z noexecstack

CFLAGS := -std=gnu11 -ffreestanding -fno-stack-protector -fno-pic -fno-asynchronous-unwind-tables \
	-mno-red-zone -mgeneral-regs-only -O2 -Wall -Wextra -Wno-unused-function -Wno-unused-parameter \
	-DBR_USE_URANDOM=0 -DBR_USE_UNIX_TIME=0 -DBR_USE_GETENTROPY=0 -DBR_RDRAND=0 \
	-DBR_AES_X86NI=0 -DBR_SSE2=0 \
	-I$(SRC_DIR) -Inet -Inet/port -Inet/compat \
	-Ithird_party/lwip/src/include \
	-Ithird_party/bearssl/inc -Ithird_party/bearssl/src

ELF64   := $(BUILD)/zero-app-os.elf64
ELF     := $(BUILD)/zero-app-os.elf
ISO     := $(BUILD)/zero-app-os.iso
MODEL   ?= minicpm5-2b-zeroapp-v21-q8_0.zappm

OBJS := \
	$(BUILD)/boot.o \
	$(BUILD)/avx_asm.o \
	$(BUILD)/ap_trampoline.o \
	$(BUILD)/drivers.o \
	$(BUILD)/usb2ps2.o \
	$(BUILD)/sandbox.o \
	$(BUILD)/uasm.o \
	$(BUILD)/demos.o \
	$(BUILD)/frame160.o \
	$(BUILD)/zapp_smp.o \
	$(BUILD)/zapp_llm.o \
	$(BUILD)/zapp_ai.o \
	$(BUILD)/kernel.o \
	$(BUILD)/remote.o \
	$(BUILD)/pci_wifi.o

ifeq ($(NET),1)
LWIP_SRC := \
	third_party/lwip/src/core/init.c \
	third_party/lwip/src/core/def.c \
	third_party/lwip/src/core/dns.c \
	third_party/lwip/src/core/inet_chksum.c \
	third_party/lwip/src/core/ip.c \
	third_party/lwip/src/core/mem.c \
	third_party/lwip/src/core/memp.c \
	third_party/lwip/src/core/netif.c \
	third_party/lwip/src/core/pbuf.c \
	third_party/lwip/src/core/stats.c \
	third_party/lwip/src/core/sys.c \
	third_party/lwip/src/core/tcp.c \
	third_party/lwip/src/core/tcp_in.c \
	third_party/lwip/src/core/tcp_out.c \
	third_party/lwip/src/core/timeouts.c \
	third_party/lwip/src/core/udp.c \
	third_party/lwip/src/core/ipv4/etharp.c \
	third_party/lwip/src/core/ipv4/icmp.c \
	third_party/lwip/src/core/ipv4/ip4.c \
	third_party/lwip/src/core/ipv4/ip4_addr.c \
	third_party/lwip/src/core/ipv4/dhcp.c \
	third_party/lwip/src/netif/ethernet.c
BEAR_SRC := $(shell find third_party/bearssl/src -name '*.c')
OBSD_SRC := $(wildcard third_party/openbsd/net80211/*.c) \
	$(wildcard third_party/openbsd/crypto/*.c) \
	third_party/openbsd/dev/pci/if_iwm.c \
	third_party/openbsd/dev/ic/re.c \
	third_party/openbsd/dev/pci/if_re_pci.c \
	third_party/openbsd/dev/ic/bwfm.c \
	third_party/openbsd/dev/sdmmc/if_bwfm_sdio.c \
	third_party/openbsd/dev/sdmmc/sdhc.c \
	third_party/openbsd/dev/sdmmc/sdmmc.c \
	third_party/openbsd/dev/sdmmc/sdmmc_io.c \
	third_party/openbsd/dev/sdmmc/sdmmc_cis.c \
	third_party/openbsd/kern/subr_tree.c
LAI_SRC := $(wildcard third_party/lai/core/*.c) third_party/lai/helpers/resource.c \
	net/lai_host.c net/acpi_enum.c
CFLAGS += -Ithird_party/lai/include
NET_SRC := net/glue.c net/virtio_net.c net/https_chat.c net/test_ca_ta.c \
	net/obsd_kern.c net/wpa_kdf.c net/eth_frame.c net/wifi_netif.c net/iwm_glue.c \
	net/re_glue.c net/bwfm_glue.c net/brcms_fw.c net/brcms_glue.c net/ehci_hid.c \
	$(LAI_SRC) $(OBSD_SRC) $(LWIP_SRC) $(BEAR_SRC)
NET_OBJ := $(patsubst %.c,$(BUILD)/%.o,$(NET_SRC))
OBJS += $(NET_OBJ)
LIBGCC := $(shell $(CC) -print-libgcc-file-name)
LDFLAGS += $(LIBGCC)
else
OBJS += $(BUILD)/remote_net_stub.o
endif

RAM     ?= 256M
VNC     ?= :1
CMDLINE ?=

.PHONY: all iso iso-full check run vnc test net clean wpa-test

all: $(ELF)
	bash scripts/safety_check.sh $(BUILD) $(OBJS)

$(BUILD):
	mkdir -p $(BUILD)

$(BUILD)/%.o: $(SRC_DIR)/%.asm $(SRC_DIR)/constants.inc | $(BUILD)
	$(NASM) $(AFLAGS) $< -o $@

OBSD_CFLAGS := $(CFLAGS) -D_KERNEL -include sys/cdefs.h \
	-Inet/obsd -Ithird_party/openbsd -Ithird_party/openbsd/dev/pci

$(BUILD)/third_party/openbsd/%.o: third_party/openbsd/%.c | $(BUILD)
	@mkdir -p $(dir $@)
	$(CC) $(OBSD_CFLAGS) -c $< -o $@

$(BUILD)/net/obsd_kern.o: net/obsd_kern.c | $(BUILD)
	$(CC) $(OBSD_CFLAGS) -c $< -o $@
$(BUILD)/net/wpa_kdf.o: net/wpa_kdf.c | $(BUILD)
	$(CC) $(OBSD_CFLAGS) -c $< -o $@
$(BUILD)/net/iwm_glue.o: net/iwm_glue.c | $(BUILD)
	$(CC) $(OBSD_CFLAGS) -c $< -o $@
$(BUILD)/net/eth_frame.o: net/eth_frame.c | $(BUILD)
	$(CC) $(OBSD_CFLAGS) -c $< -o $@
$(BUILD)/net/wifi_netif.o: net/wifi_netif.c | $(BUILD)
	$(CC) $(OBSD_CFLAGS) -c $< -o $@
$(BUILD)/net/re_glue.o: net/re_glue.c | $(BUILD)
	$(CC) $(OBSD_CFLAGS) -c $< -o $@
$(BUILD)/net/bwfm_glue.o: net/bwfm_glue.c | $(BUILD)
	$(CC) $(OBSD_CFLAGS) -c $< -o $@

$(BUILD)/%.o: %.c | $(BUILD)
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/usb2ps2.o: ../shared/usb2ps2.asm | $(BUILD)
	$(NASM) $(AFLAGS) $< -o $@

# Relink when switching between `make` and `make NET=1`. The object list changes
# but a previous ELF can look newer than the assembly objects that both share.
$(ELF64): $(OBJS) linker.ld $(BUILD)/netmode-$(NET)
	$(LD) $(LDFLAGS) $(OBJS) -o $@

$(BUILD)/netmode-$(NET): | $(BUILD)
	rm -f $(BUILD)/netmode-*
	touch $@

$(ELF): $(ELF64)
	$(OBJCOPY) -O elf32-i386 $< $@
	@ls -lh $@

iso: $(ELF) scripts/mkiso.sh
	bash scripts/mkiso.sh $(ELF) $(ISO)

iso-full: $(ELF) scripts/mkiso.sh
	bash scripts/mkiso.sh $(ELF) $(ISO) $(MODEL)

check: $(ELF)
	ls -la $(ELF)
	file $(ELF)
	readelf -S $(ELF)
	readelf -d $(ELF) || true

run: $(ELF)
	qemu-system-x86_64 -enable-kvm -cpu host -m $(RAM) -smp 1 \
		-vga std -display none -serial stdio \
		-kernel $(ELF) -append "$(CMDLINE)"

vnc: $(ELF)
	qemu-system-x86_64 -enable-kvm -cpu host -m $(RAM) -smp 1 \
		-vga std -vnc $(VNC) -serial stdio \
		-kernel $(ELF) -append "$(CMDLINE)"

test: $(ELF)
	python3 scripts/verify_qemu.py --kernel $(ELF)

wpa-test: $(BUILD)/net/wpa_kdf.o $(BUILD)/net/eth_frame.o $(BUILD)/net/obsd_kern.o
	gcc -std=gnu11 -no-pie -Ithird_party/openbsd net/wpa_vec_test.c $(BUILD)/net/wpa_kdf.o \
		$(BUILD)/third_party/openbsd/crypto/hmac.o $(BUILD)/third_party/openbsd/crypto/sha1.o \
		$(BUILD)/third_party/openbsd/crypto/md5.o $(BUILD)/third_party/openbsd/crypto/sha2.o \
		$(BUILD)/third_party/openbsd/crypto/aes.o $(BUILD)/third_party/openbsd/crypto/cmac.o \
		-o $(BUILD)/wpa_vec_test
	$(BUILD)/wpa_vec_test
	gcc -std=gnu11 net/fw_parse_test.c -o $(BUILD)/fw_parse_test
	gcc -std=gnu11 -no-pie -D_KERNEL -include sys/cdefs.h -Inet/obsd -Ithird_party/openbsd \
		net/eth_loop_test.c net/host_kern_stubs.c $(BUILD)/net/eth_frame.o $(BUILD)/net/obsd_kern.o \
		-o $(BUILD)/eth_loop_test
	$(BUILD)/eth_loop_test
	gcc -std=gnu11 net/nvram_check.c -o $(BUILD)/nvram_check
	gcc -std=gnu11 -Ithird_party/openbsd net/sdio_cmd_test.c -o $(BUILD)/sdio_cmd_test
	$(BUILD)/sdio_cmd_test /tmp/fw/brcmfmac43340-sdio.bin
	gcc -std=gnu11 -Inet net/brcms_fw_test.c net/brcms_fw.c -o $(BUILD)/brcms_fw_test
	$(BUILD)/brcms_fw_test /tmp/fw/bcm43xx-0.fw /tmp/fw/bcm43xx_hdr-0.fw

dsdt-test:
	@mkdir -p $(BUILD)
	gcc -std=gnu11 -O1 -Ithird_party/lai/include net/dsdt_lai_test.c third_party/lai/core/*.c \
		-o $(BUILD)/dsdt_lai_test
	$(BUILD)/dsdt_lai_test /tmp/dsdt/T100TAL-DSDT.dat

clean:
	rm -rf $(BUILD)

$(BUILD)/demos.o: apps/*.uasm apps160/*.uasm
$(BUILD)/zapp_ai.o: $(SRC_DIR)/zapp_demos_broken.inc
