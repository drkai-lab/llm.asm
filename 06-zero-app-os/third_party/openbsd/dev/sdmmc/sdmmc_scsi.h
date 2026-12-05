#ifndef _DEV_SDMMC_SDMMC_SCSI_H_
#define _DEV_SDMMC_SDMMC_SCSI_H_
struct sdmmc_softc;
void sdmmc_scsi_attach(struct sdmmc_softc *);
void sdmmc_scsi_detach(struct sdmmc_softc *);
#endif
