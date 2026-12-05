#ifndef _SYS_DEVICE_H_
#define _SYS_DEVICE_H_
#include <sys/types.h>
struct device {
    char dv_xname[16];
    struct device *dv_parent;
    int dv_unit;
    void *dv_cfdata;
};
struct cfdriver {
    void **cd_devs;
    const char *cd_name;
    int cd_class;
};
struct cfattach;
struct cfdata {
    struct cfdriver *cf_driver;
    struct cfattach *cf_attach;
};
struct cfattach {
    size_t ca_devsize;
    int (*ca_match)(struct device *, void *, void *);
    void (*ca_attach)(struct device *, struct device *, void *);
    int (*ca_detach)(struct device *, int);
    int (*ca_activate)(struct device *, int);
};
#define DV_IFNET 1
#define DV_DULL 0
#define DVACT_QUIESCE 1
#define DVACT_POWERDOWN 5
#define DETACH_FORCE 1
#define DVACT_SUSPEND 2
#define DVACT_RESUME 3
#define DVACT_WAKEUP 4
/* Firmware is already a Multiboot module, so run the hook now. */
#define config_mountroot(self, fn) (fn)(self)
extern int cold;
#endif
