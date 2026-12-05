#ifndef _NET_IF_H_
#define _NET_IF_H_
#include <sys/types.h>
#include <sys/queue.h>
#include <sys/socket.h>
#include <sys/mbuf.h>
#include <net/route.h>
#define IFNAMSIZ 16
#define IFF_UP 0x1
#define IFF_BROADCAST 0x2
#define IFF_DEBUG 0x4
#define IFF_LOOPBACK 0x8
#define IFF_POINTOPOINT 0x10
#define IFF_RUNNING 0x40
#define IFF_PROMISC 0x100
#define IFF_ALLMULTI 0x200
#define IFF_SIMPLEX 0x800
#define IFF_MULTICAST 0x8000
#define LINK_STATE_UNKNOWN 0
#define LINK_STATE_DOWN 1
#define LINK_STATE_UP 2
#define LINK_STATE_IS_UP(s) ((s) == LINK_STATE_UP)
#define IFF_LINK0 0x1000
#define IFF_LINK1 0x2000
#define IFF_LINK2 0x4000
#define IFCAP_CSUM_IPv4 0
struct ifnet;
struct ifqueue {
    struct mbuf *ifq_head;
    struct mbuf *ifq_tail;
    struct ifnet *ifq_if;
    int ifq_len;
    int ifq_maxlen;
    int ifq_oactive;
};
#define ifq_is_oactive(q) ((q)->ifq_oactive)
#define ifq_set_oactive(q) do { (q)->ifq_oactive = 1; } while (0)
#define ifq_clr_oactive(q) do { (q)->ifq_oactive = 0; } while (0)
struct mbuf *ifq_dequeue(struct ifqueue *);
#define ifq_empty(q) ((q)->ifq_len == 0)
struct ifnet;
struct ifiqueue {
    struct ifnet *ifiq_if;
};
struct ifnet {
    char if_xname[IFNAMSIZ];
    void *if_softc;
    uint32_t if_flags;
    uint32_t if_xflags;
    int if_link_state;
    int if_mtu;
    int if_hardmtu;
    int if_hdrlen;
    int if_timer;
    int if_capabilities;
    uint64_t if_baudrate;
    uint64_t if_ipackets, if_ierrors, if_opackets, if_oerrors, if_ibytes, if_obytes, if_imcasts, if_collisions;
    int if_priority;
    struct ifqueue if_snd;
    void *if_bpf;
    int (*if_output)(struct ifnet *, struct mbuf *, struct sockaddr *, void *);
    void (*if_start)(struct ifnet *);
    void (*if_qstart)(struct ifnet *);
    int (*if_ioctl)(struct ifnet *, unsigned long, caddr_t);
    void (*if_watchdog)(struct ifnet *);
    int if_wol;
    struct ifiqueue if_rcv;
};
struct if_rxring {
    unsigned rxr_limit;
    unsigned rxr_inuse;
};
struct if_rxrinfo { int dummy; };
#define IFXF_MPSAFE 0x1
#define IFXF_MBUF_64BIT 0x2
#define IFCAP_CSUM_TCPv4 0x2
#define IFCAP_CSUM_UDPv4 0x4
#define IFCAP_VLAN_HWTAGGING 0x8
#define IFCAP_WOL 0x10
#define SIOCGIFRXR 0xc0206981u
struct ifmediareq;
void if_attach(struct ifnet *);
int if_setlladdr(struct ifnet *, const uint8_t *);
int ifioctl(struct ifnet *, unsigned long, caddr_t);
struct if_ieee80211_data {
  uint8_t ifie_nwid_len;
  uint8_t ifie_nwid[32];
  uint8_t ifie_addr[6];
  uint16_t ifie_channel;
  uint32_t ifie_flags;
  uint32_t ifie_xflags;
};
#endif


#define IFQ_MAXLEN 256
