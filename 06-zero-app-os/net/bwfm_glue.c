/* Attach OpenBSD sdhc + sdmmc + bwfm SDIO when lai finds INT33BB. */
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include "bpfilter.h"
#include <sys/param.h>
#include <sys/systm.h>
#include <sys/device.h>
#include <sys/kthread.h>
#include <machine/bus.h>
#include <net/if.h>
#include <net/if_arp.h>
#include <net/if_media.h>
#include <net80211/ieee80211_var.h>
#include <dev/ic/bwfmvar.h>
#include <dev/sdmmc/sdhcvar.h>
#include <dev/sdmmc/sdmmcvar.h>
#include <dev/sdmmc/sdmmc_scsi.h>

struct device *rootdv;

int kthread_create(void (*fn)(void *), void *arg, struct proc **td, const char *name)
{
    (void)fn;
    (void)arg;
    (void)name;
    if (td)
        *td = (struct proc *)1;
    return 0;
}

void kthread_create_deferred(void (*fn)(void *), void *arg)
{
    if (fn)
        fn(arg);
}

void kthread_exit(int code)
{
    (void)code;
}

void sdmmc_scsi_attach(struct sdmmc_softc *sc) { (void)sc; }
void sdmmc_scsi_detach(struct sdmmc_softc *sc) { (void)sc; }

/* sdmmc_mem.c is not linked. These refuse memory-card init if a caller
 * still has SMF_MEM_MODE set. */
int sdmmc_mem_enable(struct sdmmc_softc *sc)
{
    CLR(sc->sc_flags, SMF_MEM_MODE);
    printf("[safety] sdmmc memory card refused\n");
    return 0;
}
void sdmmc_mem_scan(struct sdmmc_softc *sc) { (void)sc; }
int sdmmc_mem_init(struct sdmmc_softc *sc, struct sdmmc_function *sf)
{
    (void)sc;
    (void)sf;
    return 0;
}
void config_pending_incr(void) {}
void config_pending_decr(void) {}
int config_activate_children(struct device *d, int act)
{
    (void)d;
    (void)act;
    return 0;
}
int config_detach(struct device *d, int flags)
{
    (void)d;
    (void)flags;
    return 0;
}

extern void sdmmc_attach(struct device *, struct device *, void *);
extern void bwfm_sdio_attach(struct device *, struct device *, void *);
extern int sdhc_intr(void *);
extern void obsd_set_irq(int (*)(void *), void *);
extern void obsd_mark_uncached(uint64_t, uint64_t);
void wifi_netif_bind(struct ifnet *);
extern struct ieee80211com *g_wifi_ic;

static struct sdhc_softc sdhc_sc;
static struct sdhc_host *sdhc_hosts[1];
static struct sdmmc_softc sdmmc_sc;
static uint8_t bwfm_mem[262144];

void bwfm_netif_ready(struct bwfm_softc *sc)
{
    wifi_netif_bind(&sc->sc_ic.ic_if);
    g_wifi_ic = &sc->sc_ic;
    printf("[bwfm] netif %s bound\n", sc->sc_ic.ic_if.if_xname);
}

void *config_found(struct device *parent, void *aux, int (*print)(void *, const char *))
{
    (void)print;
    memset(&sdmmc_sc, 0, sizeof sdmmc_sc);
    memcpy(sdmmc_sc.sc_dev.dv_xname, "sdmmc0", 7);
    sdmmc_attach(parent, &sdmmc_sc.sc_dev, aux);
    return &sdmmc_sc.sc_dev;
}

void *config_found_sm(struct device *parent, void *aux,
                      int (*print)(void *, const char *),
                      int (*submatch)(struct device *, void *, void *))
{
    (void)print;
    (void)submatch;
    struct device *self = (struct device *)bwfm_mem;
    memset(bwfm_mem, 0, sizeof bwfm_mem);
    memcpy(self->dv_xname, "bwfm0", 6);
    bwfm_sdio_attach(parent, self, aux);
    return self;
}

void bwfm_sdio_start(uint32_t base, uint32_t irq)
{
    printf("[bwfm] INT33BB SDIO MMIO %x len 1000 irq %u\n", base, irq);
    obsd_mark_uncached(base, 0x1000);
    memset(&sdhc_sc, 0, sizeof sdhc_sc);
    memcpy(sdhc_sc.sc_dev.dv_xname, "sdhc0", 6);
    sdhc_sc.sc_host = sdhc_hosts;
    sdhc_sc.sc_flags = SDHC_F_NONREMOVABLE;
    obsd_set_irq(sdhc_intr, &sdhc_sc);
    sdhc_host_found(&sdhc_sc, NULL, (bus_space_handle_t)(uintptr_t)base, 0x1000, 0, 0, 0);
}
