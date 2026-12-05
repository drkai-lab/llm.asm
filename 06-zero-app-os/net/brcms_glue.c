/* Probe the MacBookAir5,2 Wi-Fi: BCM43224 PCI 14e4:4353 (also 14e4:0576).
 * Linux brcmsmac (ISC) loads brcm/bcm43xx-0.fw and brcm/bcm43xx_hdr-0.fw
 * and runs the N-PHY. The bus driver it attaches through (bcma) is GPL-2.0,
 * so it is not linked. This file identifies the card, loads those two
 * Multiboot modules, and checks the N-PHY microcode section. It does not
 * program the radio. */
#include <stdint.h>
#include <stddef.h>
#include "brcms_fw.h"

extern int printf(const char *, ...);
extern int loadfirmware(const char *name, uint8_t **data, size_t *len);
extern uint32_t pci_cfg_read(uint32_t bus, uint32_t dev, uint32_t fn, uint32_t off);

int g_brcms_present;
uint16_t g_brcms_devid;
int g_brcms_fw_ok;
uint32_t g_brcms_ucode_len;

static int is_43224(uint32_t id)
{
    uint16_t dev = (uint16_t)(id >> 16);
    if ((id & 0xffff) != 0x14e4)
        return 0;
    return dev == 0x4353 || dev == 0x0576;
}

void brcms_try_attach(void)
{
    uint8_t *bin = NULL, *hdr = NULL;
    size_t binsz = 0, hdrsz = 0;
    const uint8_t *ucode = NULL;
    uint32_t ulen = 0;
    int found = 0;
    if (g_brcms_present)
        return;
    for (uint32_t bus = 0; bus < 8 && !found; bus++) {
        for (uint32_t dev = 0; dev < 32 && !found; dev++) {
            uint32_t id0 = pci_cfg_read(bus, dev, 0, 0);
            if ((id0 & 0xffff) == 0xffff)
                continue;
            uint8_t hdrt = (uint8_t)(pci_cfg_read(bus, dev, 0, 0x0c) >> 16);
            int nf = (hdrt & 0x80) ? 8 : 1;
            for (uint32_t fn = 0; fn < (uint32_t)nf; fn++) {
                uint32_t id = pci_cfg_read(bus, dev, fn, 0);
                uint32_t rev, sub;
                if (!is_43224(id))
                    continue;
                rev = pci_cfg_read(bus, dev, fn, 0x08);
                sub = pci_cfg_read(bus, dev, fn, 0x2c);
                g_brcms_devid = (uint16_t)(id >> 16);
                g_brcms_present = 1;
                found = 1;
                printf("[brcmsmac] BCM43224 14e4:%x rev %x subsys %x:%x at %u:%u.%u\n",
                       (unsigned long)g_brcms_devid, (unsigned long)(rev & 0xff),
                       (unsigned long)(sub & 0xffff), (unsigned long)(sub >> 16),
                       bus, dev, fn);
                break;
            }
        }
    }
    if (!found) {
        printf("[brcmsmac] BCM43224 14e4:4353 not in this PCI scan\n");
        return;
    }
    if (loadfirmware("bcm43xx-0.fw", &bin, &binsz) != 0 ||
        loadfirmware("bcm43xx_hdr-0.fw", &hdr, &hdrsz) != 0) {
        printf("[brcmsmac] firmware bcm43xx-0.fw + bcm43xx_hdr-0.fw not in a Multiboot module\n");
        return;
    }
    if (brcms_fw_find(bin, binsz, hdr, hdrsz, BRCMS_UCODE_N_MIMO, &ucode, &ulen) != 0) {
        printf("[brcmsmac] firmware present but N-PHY ucode tag %u is missing\n",
               BRCMS_UCODE_N_MIMO);
        return;
    }
    g_brcms_fw_ok = 1;
    g_brcms_ucode_len = ulen;
    printf("[brcmsmac] loaded bcm43xx-0.fw (%u bytes), N-PHY ucode %u bytes\n",
           (unsigned)binsz, ulen);
    printf("[brcmsmac] PHY and bcma are not linked (bcma is GPL). scan cannot start\n");
    (void)ucode;
}
