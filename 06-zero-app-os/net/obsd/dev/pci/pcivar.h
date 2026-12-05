#ifndef _DEV_PCI_PCIVAR_H_
#define _DEV_PCI_PCIVAR_H_
#include <sys/types.h>
#include <machine/bus.h>
typedef void *pci_chipset_tag_t;
typedef uint32_t pcitag_t;
typedef uint32_t pcireg_t;
typedef void *pci_intr_handle_t;
struct pci_attach_args {
    pci_chipset_tag_t pa_pc;
    pcitag_t pa_tag;
    bus_dma_tag_t pa_dmat;
    pcireg_t pa_id;
    int pa_bus, pa_device, pa_function;
    pcireg_t pa_class;
    uint8_t pa_busnum;
};
struct pci_matchid { uint16_t pm_vid; uint16_t pm_pid; };
/* OpenBSD names the fields differently in some versions. iwm uses PCI_VENDOR in the initializer as two integers. */
pcireg_t pci_conf_read(pci_chipset_tag_t, pcitag_t, int);
void pci_conf_write(pci_chipset_tag_t, pcitag_t, int, pcireg_t);
int pci_get_capability(pci_chipset_tag_t, pcitag_t, int, int *, pcireg_t *);
pcireg_t pci_mapreg_type(pci_chipset_tag_t, pcitag_t, int);
int pci_mapreg_map(struct pci_attach_args *, int, pcireg_t, int, bus_space_tag_t *, bus_space_handle_t *, bus_addr_t *, bus_size_t *, bus_size_t);
int pci_intr_map(struct pci_attach_args *, pci_intr_handle_t *);
int pci_intr_map_msi(struct pci_attach_args *, pci_intr_handle_t *);
int pci_intr_map_msix(struct pci_attach_args *, int, pci_intr_handle_t *);
void *pci_intr_establish(pci_chipset_tag_t, pci_intr_handle_t, int, int (*)(void *), void *, const char *);
const char *pci_intr_string(pci_chipset_tag_t, pci_intr_handle_t);
int pci_matchbyid(struct pci_attach_args *, const struct pci_matchid *, int);
/* iwm_devices initializer is { vendor, product } so the struct fields must be in that order. */
#endif
