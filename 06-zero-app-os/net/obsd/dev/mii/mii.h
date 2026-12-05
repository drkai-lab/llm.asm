#ifndef _DEV_MII_MII_H_
#define _DEV_MII_MII_H_
#define MII_BMCR 0x00
#define MII_BMSR 0x01
#define MII_PHYIDR1 0x02
#define MII_PHYIDR2 0x03
#define MII_ANAR 0x04
#define MII_ANLPAR 0x05
#define MII_ANER 0x06
#define BMCR_ISO 0x0400
#define BMCR_LOOP 0x4000
#define BMSR_LINK 0x0004
#define MII_PHY_ANY (-1)
#define MII_OFFSET_ANY (-1)
#define MIIF_DOPAUSE 0x0001
#endif
