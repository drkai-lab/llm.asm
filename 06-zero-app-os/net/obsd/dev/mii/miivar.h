#ifndef _DEV_MII_MIIVAR_H_
#define _DEV_MII_MIIVAR_H_
#include <sys/queue.h>
#include <sys/device.h>
#include <net/if.h>
#include <net/if_media.h>
#include <dev/mii/mii.h>
struct mii_softc;
LIST_HEAD(mii_list, mii_softc);
struct mii_data {
    struct ifmedia mii_media;
    struct ifnet *mii_ifp;
    int (*mii_readreg)(struct device *, int, int);
    void (*mii_writereg)(struct device *, int, int, int);
    void (*mii_statchg)(struct device *);
    int mii_media_status;
    int mii_media_active;
    struct mii_list mii_phys;
};
int mii_mediachg(struct mii_data *);
#endif
