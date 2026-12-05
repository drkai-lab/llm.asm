#ifndef _NETINET_IF_ETHER_H_
#define _NETINET_IF_ETHER_H_
#include <net/if_arp.h>
struct ether_header { uint8_t ether_dhost[6]; uint8_t ether_shost[6]; uint16_t ether_type; };
struct ether_addr { uint8_t ether_addr_octet[6]; };
extern const uint8_t etherbroadcastaddr[6];
extern const uint8_t etheranyaddr[6];
#define ETHERTYPE_EAPOL 0x888e
#define ETHERTYPE_IP 0x0800
#define ETHERTYPE_ARP 0x0806
#define ETHERTYPE_IPV6 0x86dd
#define ETHERTYPE_VLAN 0x8100
#define ETHER_ALIGN 2
#endif
