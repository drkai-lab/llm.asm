/* lwIP netif for an OpenBSD ifnet that carries Ethernet frames.
 * net80211 has already decapsulated 802.11 before if_input. TX goes
 * back through if_output (ieee80211_output -> iwm_start -> ieee80211_encap).
 * A second slot is the RTL8168 re(4) interface. Wi-Fi becomes the default
 * when its link comes up. */
#include <stdint.h>
#include <string.h>
#include "lwip/init.h"
#include "lwip/netif.h"
#include "lwip/etharp.h"
#include "lwip/dhcp.h"
#include "lwip/pbuf.h"
#include "lwip/ip4_addr.h"
#include "netif/ethernet.h"
#include <sys/types.h>
#include <sys/mbuf.h>
#include <sys/malloc.h>
#include <net/if.h>
#include <net/if_arp.h>

extern int printf(const char *, ...);
extern void obsd_set_rx(void (*fn)(struct ifnet *, struct mbuf *));
extern int eth_mbuf_store(struct mbuf *, const uint8_t *, int);
extern int eth_mbuf_load(struct mbuf *, uint8_t *, int);
extern int ether_output(struct ifnet *, struct mbuf *, struct sockaddr *, struct rtentry *);
void net_lwip_once(void);
void net_pump(void);

#define NSLOT 2
struct slot {
    struct netif nif;
    struct ifnet *ifp;
};
static struct slot slots[NSLOT];
static int nslot;
static int lwip_once_done;

void net_lwip_once(void)
{
    if (lwip_once_done)
        return;
    lwip_once_done = 1;
    lwip_init();
}

static struct slot *slot_of(struct ifnet *ifp)
{
    int i;
    for (i = 0; i < nslot; i++) {
        if (slots[i].ifp == ifp)
            return &slots[i];
    }
    return NULL;
}

static void wifi_rx(struct ifnet *ifp, struct mbuf *m)
{
    struct slot *s = slot_of(ifp);
    uint8_t frame[1600];
    int n;
    struct pbuf *p;
    if (!s) {
        m_freem(m);
        return;
    }
    n = eth_mbuf_load(m, frame, (int)sizeof frame);
    m_freem(m);
    if (n < 14)
        return;
    p = pbuf_alloc(PBUF_RAW, (u16_t)n, PBUF_RAM);
    if (!p)
        return;
    pbuf_take(p, frame, (u16_t)n);
    if (s->nif.input(p, &s->nif) != ERR_OK)
        pbuf_free(p);
}

static err_t wifi_linkoutput(struct netif *n, struct pbuf *p)
{
    struct slot *s = n->state;
    struct mbuf *m;
    uint8_t frame[1600];
    int off = 0;
    struct pbuf *q;
    if (!s || !s->ifp)
        return ERR_IF;
    for (q = p; q; q = q->next) {
        if (off + q->len > (int)sizeof frame)
            return ERR_MEM;
        memcpy(frame + off, q->payload, q->len);
        off += q->len;
    }
    if (off < 14)
        return ERR_ARG;
    m = m_gethdr(M_DONTWAIT, MT_DATA);
    if (!m)
        return ERR_MEM;
    if (eth_mbuf_store(m, frame, off) < 0) {
        m_freem(m);
        return ERR_MEM;
    }
    if (s->ifp->if_output)
        s->ifp->if_output(s->ifp, m, NULL, NULL);
    else
        ether_output(s->ifp, m, NULL, NULL);
    return ERR_OK;
}

static err_t wifi_if_init(struct netif *n)
{
    struct slot *s = n->state;
    struct arpcom *ac = (struct arpcom *)s->ifp;
    n->hwaddr_len = 6;
    memcpy(n->hwaddr, ac->ac_enaddr, 6);
    n->mtu = 1500;
    n->flags = NETIF_FLAG_BROADCAST | NETIF_FLAG_ETHARP | NETIF_FLAG_ETHERNET;
    n->output = etharp_output;
    n->linkoutput = wifi_linkoutput;
    n->name[0] = (s->ifp->if_xname[0] == 'r') ? 'r' : 'w';
    n->name[1] = 'l';
    return ERR_OK;
}

void wifi_netif_bind(struct ifnet *ifp)
{
    struct slot *s;
    ip4_addr_t zero;
    if (!ifp || nslot >= NSLOT)
        return;
    if (slot_of(ifp))
        return;
    s = &slots[nslot++];
    s->ifp = ifp;
    net_lwip_once();
    IP4_ADDR(&zero, 0, 0, 0, 0);
    netif_add(&s->nif, &zero, &zero, &zero, s, wifi_if_init, ethernet_input);
    netif_set_up(&s->nif);
    obsd_set_rx(wifi_rx);
    printf("[net] ethernet netif bound to %s\n", ifp->if_xname);
}

void wifi_netif_link(struct ifnet *ifp, int up)
{
    struct slot *s = slot_of(ifp);
    if (!s)
        return;
    if (up) {
        struct arpcom *ac = (struct arpcom *)ifp;
        extern uint8_t g_prefer_if;
        int wifi = s->nif.name[0] == 'w';
        int want = (g_prefer_if == 0) ? wifi : !wifi;
        memcpy(s->nif.hwaddr, ac->ac_enaddr, 6);
        netif_set_link_up(&s->nif);
        if (want || !netif_default || !netif_is_link_up(netif_default))
            netif_set_default(&s->nif);
        dhcp_start(&s->nif);
        printf("[net] %s link up, dhcp\n", ifp->if_xname);
    } else {
        netif_set_link_down(&s->nif);
    }
}

int wifi_netif_bound(void) { return nslot > 0; }

struct netif *wifi_netif(void) { return nslot ? &slots[0].nif : NULL; }

int wifi_wait_dhcp(void)
{
    uint32_t t0;
    int i;
    extern uint32_t sys_now(void);
    if (!nslot)
        return -1;
    for (i = 0; i < nslot; i++) {
        if (netif_is_link_up(&slots[i].nif))
            break;
    }
    if (i == nslot)
        return -1;
    t0 = sys_now();
    for (;;) {
        for (i = 0; i < nslot; i++) {
            if (dhcp_supplied_address(&slots[i].nif)) {
                netif_set_default(&slots[i].nif);
                return 0;
            }
        }
        net_pump();
        if (sys_now() - t0 > 15000)
            return -1;
    }
}
