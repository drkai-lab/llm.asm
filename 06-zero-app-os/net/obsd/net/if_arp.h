#ifndef _NET_IF_ARP_H_
#define _NET_IF_ARP_H_
#include <net/if.h>
#define ETHER_ADDR_LEN 6
#define ETHER_HDR_LEN 14
#define ETHER_MAX_LEN 1518
#define ETHER_TYPE_IP 0x0800
#define ETHER_TYPE_ARP 0x0806
#define ETHER_TYPE_PAE 0x888e
struct arpcom {
    struct ifnet ac_if;
    uint8_t ac_enaddr[ETHER_ADDR_LEN];
};
#define ETHER_IS_MULTICAST(a) ((a)[0] & 0x01)
#define ETHER_IS_EQ(a, b) (memcmp((a), (b), ETHER_ADDR_LEN) == 0)
char *ether_sprintf(const uint8_t *);
#endif
