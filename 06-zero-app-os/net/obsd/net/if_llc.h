#ifndef _NET_IF_LLC_H_
#define _NET_IF_LLC_H_
#include <stdint.h>
struct llc_snap {
    uint8_t org_code[3];
    uint16_t ether_type;
};
struct llc {
    uint8_t llc_dsap;
    uint8_t llc_ssap;
    uint8_t llc_control;
    struct llc_snap llc_snap;
};
#define LLC_SNAPFRAMELEN 8
#define LLC_SNAP_LSAP 0xaa
#define LLC_UI 0x03
#endif
