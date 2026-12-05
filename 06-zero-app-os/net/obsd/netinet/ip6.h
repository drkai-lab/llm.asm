#ifndef _NETINET_IP6_H_
#define _NETINET_IP6_H_
#include <sys/types.h>
struct ip6_hdr { uint8_t ip6_vfc; uint8_t ip6_nxt; uint16_t ip6_plen; uint8_t ip6_src[16]; uint8_t ip6_dst[16]; };
#endif
