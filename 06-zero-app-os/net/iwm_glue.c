/* Attach OpenBSD iwm(4) when PCI 8086:2526 is present, and the wifi console. */
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include "bpfilter.h"
#include <sys/param.h>
#include <sys/systm.h>
#include <sys/mbuf.h>
#include <sys/device.h>
#include <sys/sockio.h>
#include <sys/rwlock.h>
#include <sys/refcnt.h>
#include <sys/timeout.h>
#include <machine/bus.h>
#include <net/if_media.h>
#include <dev/pci/pcivar.h>
#include <dev/pci/pcidevs.h>
#include <net/if.h>
#include <net/if_arp.h>
#include <net80211/ieee80211_var.h>
#include <net80211/ieee80211_proto.h>
#include <net80211/ieee80211_ioctl.h>
#include <net80211/ieee80211_amrr.h>
#include <net80211/ieee80211_ra.h>
#include <net80211/ieee80211_ra_vht.h>
#include <net80211/ieee80211_radiotap.h>
#include <dev/pci/if_iwmreg.h>
#include <dev/pci/if_iwmvar.h>

extern void iwm_attach(struct device *, struct device *, void *);
extern void obsd_poll(void);
void wifi_netif_bind(struct ifnet *);
extern int printf(const char *, ...);
void wpa_pbkdf2_sha1(const uint8_t *, size_t, const uint8_t *, size_t,
                     unsigned, uint8_t *, size_t);

static struct iwm_softc iwm_sc;
static int iwm_found;
struct ieee80211com *g_wifi_ic;

extern uint32_t pci_cfg_read(uint32_t bus, uint32_t dev, uint32_t fn, uint32_t off);

void iwm_try_attach(void)
{
    if (iwm_found)
        return;
    for (uint8_t bus = 0; bus < 8 && !iwm_found; bus++) {
        for (uint8_t dev = 0; dev < 32 && !iwm_found; dev++) {
            uint32_t id0 = pci_cfg_read(bus, dev, 0, 0);
            if ((id0 & 0xffff) == 0xffff)
                continue;
            uint8_t hdr = (uint8_t)(pci_cfg_read(bus, dev, 0, 0x0c) >> 16);
            int nf = (hdr & 0x80) ? 8 : 1;
            for (uint8_t fn = 0; fn < nf; fn++) {
                uint32_t id = pci_cfg_read(bus, dev, fn, 0);
                if ((id & 0xffff) != PCI_VENDOR_INTEL)
                    continue;
                if ((id >> 16) != PCI_PRODUCT_INTEL_WL_9260_1)
                    continue;
                memset(&iwm_sc, 0, sizeof iwm_sc);
                memcpy(iwm_sc.sc_dev.dv_xname, "iwm0", 5);
                struct pci_attach_args pa;
                memset(&pa, 0, sizeof pa);
                pa.pa_tag = ((uint32_t)bus << 16) | ((uint32_t)dev << 11) | ((uint32_t)fn << 8);
                pa.pa_id = id;
                pa.pa_bus = bus;
                pa.pa_device = dev;
                pa.pa_function = fn;
                printf("[iwm] 8086:2526 at %u:%u.%u, attaching OpenBSD iwm(4)\n", bus, dev, fn);
                iwm_attach(NULL, &iwm_sc.sc_dev, &pa);
                wifi_netif_bind(&iwm_sc.sc_ic.ic_if);
                g_wifi_ic = &iwm_sc.sc_ic;
                iwm_found = 1;
                break;
            }
        }
    }
}

static int tok(const char *s, char *out, int cap)
{
    while (*s == ' ')
        s++;
    int n = 0;
    while (*s && *s != ' ' && n + 1 < cap)
        out[n++] = *s++;
    out[n] = 0;
    return n;
}

static void wifi_status(void)
{
    extern uint32_t g_sdio_base, g_sdio_irq;
    extern int g_brcms_present, g_brcms_fw_ok;
    extern uint16_t g_brcms_devid;
    extern uint32_t g_brcms_ucode_len;
    if (g_sdio_base)
        printf("[wifi] sdio host mem %x irq %u (INT33BB)\n", g_sdio_base, g_sdio_irq);
    if (g_brcms_present)
        printf("[wifi] brcmsmac BCM43224 14e4:%x firmware %s ucode %u\n",
               (unsigned long)g_brcms_devid, g_brcms_fw_ok ? "loaded" : "missing",
               g_brcms_ucode_len);
    if (!g_wifi_ic) {
        printf("[wifi] no radio (want 8086:2526 or INT33BB)\n");
        return;
    }
    struct ieee80211com *ic = g_wifi_ic;
    printf("[wifi] %s state %u flags 0x%x ssid %.*s\n",
           ic->ic_if.if_xname, ic->ic_state, ic->ic_flags, ic->ic_des_esslen, ic->ic_des_essid);
}

static void wifi_scan(void)
{
    if (!g_wifi_ic) {
        wifi_status();
        return;
    }
    struct ifnet *ifp = &g_wifi_ic->ic_if;
    ifp->if_flags |= IFF_UP;
    if (ifp->if_ioctl)
        ifp->if_ioctl(ifp, SIOCSIFFLAGS, NULL);
    ieee80211_begin_scan(ifp);
    printf("[wifi] scan requested\n");
    for (int i = 0; i < 200; i++)
        obsd_poll();
}

static void wifi_connect(const char *args)
{
    char ssid[33], pass[64];
    while (*args == ' ')
        args++;
    int sl = tok(args, ssid, sizeof ssid);
    args += sl;
    while (*args == ' ')
        args++;
    int pl = tok(args, pass, sizeof pass);
    if (!g_wifi_ic || sl < 1 || pl < 8) {
        printf("[wifi] connect <ssid> <pass> needs a radio and an 8..63 char passphrase\n");
        return;
    }
    struct ieee80211com *ic = g_wifi_ic;
    wpa_pbkdf2_sha1((const uint8_t *)pass, (size_t)pl,
                    (const uint8_t *)ssid, (size_t)sl, 4096, ic->ic_psk, 32);
    ic->ic_des_esslen = (u_int)sl;
    memcpy(ic->ic_des_essid, ssid, (size_t)sl);
    ic->ic_flags |= IEEE80211_F_PSK | IEEE80211_F_RSNON;
    printf("[wifi] PSK derived for %s, scanning\n", ssid);
    wifi_scan();
}

int wifi_command(const char *line)
{
    if (strncmp(line, "wifi", 4) != 0)
        return 0;
    const char *rest = line + 4;
    while (*rest == ' ')
        rest++;
    if (rest[0] == 0 || strncmp(rest, "status", 6) == 0)
        wifi_status();
    else if (strncmp(rest, "scan", 4) == 0)
        wifi_scan();
    else if (strncmp(rest, "connect ", 8) == 0)
        wifi_connect(rest + 8);
    else
        printf("[wifi] scan | connect <ssid> <pass> | status\n");
    return 1;
}
