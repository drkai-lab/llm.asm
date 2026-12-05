/* Attach OpenBSD re(4) when PCI 10ec:8168 (or 8169) is present. */
#include <stdint.h>
#include <string.h>
#include <sys/param.h>
#include <sys/sockio.h>
#include <sys/device.h>
#include <sys/timeout.h>
#include <sys/task.h>
#include <machine/bus.h>
#include <net/if.h>
#include <net/if_arp.h>
#include <dev/mii/miivar.h>
#include <dev/pci/pcivar.h>
#include <dev/pci/pcidevs.h>
#include <dev/ic/rtl81x9reg.h>

extern void re_pci_attach(struct device *, struct device *, void *);
extern int printf(const char *, ...);
void wifi_netif_bind(struct ifnet *);

struct re_pci_softc {
    struct rl_softc sc_rl;
    pci_chipset_tag_t sc_pc;
    pcitag_t sc_pcitag;
    bus_size_t sc_iosize;
};

static struct re_pci_softc re_sc;
static int re_found;

extern uint32_t pci_cfg_read(uint32_t bus, uint32_t dev, uint32_t fn, uint32_t off);

static int want_id(uint32_t id)
{
    uint16_t ven = (uint16_t)id;
    uint16_t did = (uint16_t)(id >> 16);
    if (ven != PCI_VENDOR_REALTEK)
        return 0;
    return did == PCI_PRODUCT_REALTEK_RT8168 || did == PCI_PRODUCT_REALTEK_RT8169 ||
           did == PCI_PRODUCT_REALTEK_RT8139;
}

void re_try_attach(void)
{
    if (re_found)
        return;
    for (uint8_t bus = 0; bus < 8 && !re_found; bus++) {
        for (uint8_t dev = 0; dev < 32 && !re_found; dev++) {
            uint32_t id0 = pci_cfg_read(bus, dev, 0, 0);
            if ((id0 & 0xffff) == 0xffff)
                continue;
            uint8_t hdr = (uint8_t)(pci_cfg_read(bus, dev, 0, 0x0c) >> 16);
            int nf = (hdr & 0x80) ? 8 : 1;
            for (uint8_t fn = 0; fn < nf; fn++) {
                uint32_t id = pci_cfg_read(bus, dev, fn, 0);
                if (!want_id(id))
                    continue;
                memset(&re_sc, 0, sizeof re_sc);
                memcpy(re_sc.sc_rl.sc_dev.dv_xname, "re0", 4);
                struct pci_attach_args pa;
                memset(&pa, 0, sizeof pa);
                pa.pa_tag = ((uint32_t)bus << 16) | ((uint32_t)dev << 11) | ((uint32_t)fn << 8);
                pa.pa_id = id;
                pa.pa_class = pci_cfg_read(bus, dev, fn, 0x08);
                pa.pa_bus = bus;
                pa.pa_device = dev;
                pa.pa_function = fn;
                printf("[re] %04x:%04x at %u:%u.%u, attaching OpenBSD re(4)\n",
                       (unsigned)(id & 0xffff), (unsigned)(id >> 16), bus, dev, fn);
                re_pci_attach(NULL, &re_sc.sc_rl.sc_dev, &pa);
                if (re_sc.sc_rl.sc_arpcom.ac_if.if_ioctl) {
                    struct ifnet *ifp = &re_sc.sc_rl.sc_arpcom.ac_if;
                    wifi_netif_bind(ifp);
                    ifp->if_flags |= IFF_UP;
                    ifp->if_ioctl(ifp, SIOCSIFFLAGS, NULL);
                }
                re_found = 1;
                break;
            }
        }
    }
}
