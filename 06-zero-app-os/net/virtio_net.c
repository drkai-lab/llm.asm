/* Legacy virtio-net (PCI 1af4:1000, I/O BAR) for QEMU -device virtio-net-pci,disable-modern=on.
 * The device model follows the virtio 0.9.5/1.0 legacy PCI layout used by QEMU.
 * Frames are handed to lwIP. A future iwx/bwfm driver would use the same netif. */
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include "lwip/init.h"
#include "lwip/netif.h"
#include "lwip/etharp.h"
#include "lwip/dhcp.h"
#include "lwip/tcp.h"
#include "lwip/pbuf.h"
#include "lwip/ip4_addr.h"
#include "lwip/timeouts.h"
#include "lwip/sys.h"
#include "lwip/dns.h"
#include "netif/ethernet.h"
#include "net_port.h"

extern void console_write_cstr(const char *s);

#define VIRTIO_VENDOR 0x1AF4u
#define VIRTIO_NET_LEGACY 0x1000u
#define QSZ_MAX 256
#define NRX 32
#define VIRTIO_HDR 10

static inline void outb(uint16_t p, uint8_t v) { __asm__ volatile("outb %0, %1" :: "a"(v), "Nd"(p)); }
static inline void outw(uint16_t p, uint16_t v) { __asm__ volatile("outw %0, %1" :: "a"(v), "Nd"(p)); }
static inline void outl(uint16_t p, uint32_t v) { __asm__ volatile("outl %0, %1" :: "a"(v), "Nd"(p)); }
static inline uint8_t inb(uint16_t p) { uint8_t v; __asm__ volatile("inb %1, %0" : "=a"(v) : "Nd"(p)); return v; }
static inline uint16_t inw(uint16_t p) { uint16_t v; __asm__ volatile("inw %1, %0" : "=a"(v) : "Nd"(p)); return v; }
static inline uint32_t inl(uint16_t p) { uint32_t v; __asm__ volatile("inl %1, %0" : "=a"(v) : "Nd"(p)); return v; }

static uint32_t pci_read(uint8_t bus, uint8_t dev, uint8_t fn, uint8_t off)
{
    uint32_t addr = 0x80000000u | ((uint32_t)bus << 16) | ((uint32_t)dev << 11) |
                    ((uint32_t)fn << 8) | (off & 0xFCu);
    outl(0xCF8, addr);
    return inl(0xCFC);
}

static void pci_write(uint8_t bus, uint8_t dev, uint8_t fn, uint8_t off, uint32_t val)
{
    uint32_t addr = 0x80000000u | ((uint32_t)bus << 16) | ((uint32_t)dev << 11) |
                    ((uint32_t)fn << 8) | (off & 0xFCu);
    outl(0xCF8, addr);
    outl(0xCFC, val);
}

struct vq_desc { uint64_t addr; uint32_t len; uint16_t flags; uint16_t next; };
struct vq_avail { uint16_t flags; volatile uint16_t idx; uint16_t ring[QSZ_MAX]; uint16_t used_event; };
struct vq_used_elem { uint32_t id; uint32_t len; };
struct vq_used { uint16_t flags; volatile uint16_t idx; struct vq_used_elem ring[QSZ_MAX]; };

struct vq {
    uint8_t *mem;
    struct vq_desc *desc;
    struct vq_avail *avail;
    struct vq_used *used;
    uint16_t qsz;
    uint16_t last;
    int queue;
};

static uint8_t rx_arena[16384] __attribute__((aligned(4096)));
static uint8_t tx_arena[16384] __attribute__((aligned(4096)));
static uint8_t rx_bufs[NRX][2048] __attribute__((aligned(16)));
static uint8_t tx_buf[2048] __attribute__((aligned(16)));

static struct vq rxq, txq;
static uint16_t io_base;
static int nic_up;
static struct netif nif;
static uint8_t mac[6];

static struct tcp_pcb *g_pcb;
static int conn_state;
static int need_ack;
static uint8_t tcp_rx[65536];
static int tcp_rx_len;

static void puts(const char *s) { console_write_cstr(s); }

static void put_hex8(uint8_t v)
{
    static const char H[] = "0123456789abcdef";
    char b[3] = { H[v >> 4], H[v & 0xF], 0 };
    puts(b);
}

static void put_ip(const ip4_addr_t *a)
{
    char b[20];
    unsigned x = ip4_addr_get_u32(a);
    /* lwIP stores addresses in network order. */
    unsigned b0 = x & 0xFF, b1 = (x >> 8) & 0xFF, b2 = (x >> 16) & 0xFF, b3 = (x >> 24) & 0xFF;
    int n = 0;
    unsigned parts[4] = { b0, b1, b2, b3 };
    int i;
    for (i = 0; i < 4; i++) {
        unsigned v = parts[i];
        char tmp[4];
        int k = 0;
        if (v >= 100) tmp[k++] = '0' + v / 100;
        if (v >= 10) tmp[k++] = '0' + (v / 10) % 10;
        tmp[k++] = '0' + v % 10;
        int j;
        for (j = 0; j < k; j++) b[n++] = tmp[j];
        if (i != 3) b[n++] = '.';
    }
    b[n] = 0;
    puts(b);
}

static void vq_layout(struct vq *q, uint8_t *mem, uint16_t qsz, int queue)
{
    size_t head = 16u * qsz + (6u + 2u * qsz);
    size_t used_off = (head + 4095u) & ~4095u;
    q->mem = mem;
    q->qsz = qsz;
    q->last = 0;
    q->queue = queue;
    q->desc = (struct vq_desc *)mem;
    q->avail = (struct vq_avail *)(mem + 16u * qsz);
    q->used = (struct vq_used *)(mem + used_off);
}

static void vq_notify(int queue)
{
    __asm__ volatile("mfence" ::: "memory");
    outw(io_base + 16, (uint16_t)queue);
}

static int find_legacy_net(uint8_t *bus, uint8_t *dev, uint8_t *fn, uint16_t *iobase)
{
    int b, d, f;
    for (b = 0; b < 8; b++) {
        for (d = 0; d < 32; d++) {
            uint32_t id0 = pci_read((uint8_t)b, (uint8_t)d, 0, 0);
            if ((id0 & 0xFFFF) == 0xFFFF)
                continue;
            uint8_t hdr = (uint8_t)(pci_read((uint8_t)b, (uint8_t)d, 0, 0x0C) & 0xFF);
            int nf = (hdr & 0x80) ? 8 : 1;
            for (f = 0; f < nf; f++) {
                uint32_t id = pci_read((uint8_t)b, (uint8_t)d, (uint8_t)f, 0);
                uint16_t ven = (uint16_t)(id & 0xFFFF);
                uint16_t did = (uint16_t)(id >> 16);
                if (ven != VIRTIO_VENDOR || did != VIRTIO_NET_LEGACY)
                    continue;
                uint32_t bar = pci_read((uint8_t)b, (uint8_t)d, (uint8_t)f, 0x10);
                if ((bar & 1u) == 0 || (bar & ~3u) == 0)
                    continue;
                uint16_t cmd = (uint16_t)(pci_read((uint8_t)b, (uint8_t)d, (uint8_t)f, 0x04) & 0xFFFF);
                cmd |= 0x0007; /* IO + MEM + bus master */
                pci_write((uint8_t)b, (uint8_t)d, (uint8_t)f, 0x04,
                          (pci_read((uint8_t)b, (uint8_t)d, (uint8_t)f, 0x04) & 0xFFFF0000u) | cmd);
                *bus = (uint8_t)b;
                *dev = (uint8_t)d;
                *fn = (uint8_t)f;
                *iobase = (uint16_t)(bar & ~3u);
                return 1;
            }
        }
    }
    return 0;
}

static err_t linkoutput(struct netif *n, struct pbuf *p)
{
    (void)n;
    if (!nic_up)
        return ERR_IF;
    for (int spin = 0; spin < 100000; spin++) {
        __asm__ volatile("" ::: "memory");
        if ((uint16_t)(txq.used->idx - txq.last) != 0 || txq.avail->idx == txq.last)
            break;
    }
    if ((uint16_t)(txq.used->idx - txq.last) == 0 && txq.avail->idx != txq.last)
        return ERR_IF;
    txq.last = txq.used->idx;
    int off = VIRTIO_HDR;
    struct pbuf *q;
    for (q = p; q; q = q->next) {
        if (off + q->len > (int)sizeof tx_buf)
            return ERR_MEM;
        memcpy(tx_buf + off, q->payload, q->len);
        off += q->len;
    }
    memset(tx_buf, 0, VIRTIO_HDR);
    txq.desc[0].addr = (uint64_t)(uintptr_t)tx_buf;
    txq.desc[0].len = (uint32_t)off;
    txq.desc[0].flags = 0;
    txq.desc[0].next = 0;
    uint16_t ai = txq.avail->idx;
    txq.avail->ring[ai % txq.qsz] = 0;
    __asm__ volatile("mfence" ::: "memory");
    txq.avail->idx = (uint16_t)(ai + 1);
    vq_notify(1);
    for (int spin = 0; spin < 100000; spin++) {
        __asm__ volatile("" ::: "memory");
        if (txq.used->idx != txq.last)
            break;
    }
    if (txq.used->idx == txq.last)
        return ERR_IF;
    txq.last = txq.used->idx;
    return ERR_OK;
}

static void rx_post_all(void)
{
    int i;
    for (i = 0; i < NRX; i++) {
        rxq.desc[i].addr = (uint64_t)(uintptr_t)rx_bufs[i];
        rxq.desc[i].len = 2048;
        rxq.desc[i].flags = 2; /* WRITE */
        rxq.desc[i].next = 0;
        rxq.avail->ring[i] = (uint16_t)i;
    }
    __asm__ volatile("mfence" ::: "memory");
    rxq.avail->idx = NRX;
    vq_notify(0);
}

static void rx_requeue(uint16_t id)
{
    uint16_t ai = rxq.avail->idx;
    rxq.avail->ring[ai % rxq.qsz] = id;
    __asm__ volatile("mfence" ::: "memory");
    rxq.avail->idx = (uint16_t)(ai + 1);
    vq_notify(0);
}

static void virtio_poll(void)
{
    if (!nic_up)
        return;
    uint16_t idx = rxq.used->idx;
    __asm__ volatile("mfence" ::: "memory");
    while (rxq.last != idx) {
        uint16_t slot = rxq.last % rxq.qsz;
        struct vq_used_elem e = rxq.used->ring[slot];
        rxq.last++;
        if (e.id < NRX && e.len > VIRTIO_HDR + 14) {
            uint8_t *frame = rx_bufs[e.id] + VIRTIO_HDR;
            uint16_t flen = (uint16_t)(e.len - VIRTIO_HDR);
            struct pbuf *p = pbuf_alloc(PBUF_RAW, flen, PBUF_RAM);
            if (p) {
                pbuf_take(p, frame, flen);
                if (nif.input(p, &nif) != ERR_OK)
                    pbuf_free(p);
            }
        }
        if (e.id < NRX)
            rx_requeue((uint16_t)e.id);
        idx = rxq.used->idx;
    }
}

static err_t if_init(struct netif *n)
{
    n->hwaddr_len = 6;
    memcpy(n->hwaddr, mac, 6);
    n->mtu = 1500;
    n->flags = NETIF_FLAG_BROADCAST | NETIF_FLAG_ETHARP | NETIF_FLAG_ETHERNET | NETIF_FLAG_LINK_UP;
    n->output = etharp_output;
    n->linkoutput = linkoutput;
    n->name[0] = 'v';
    n->name[1] = 'n';
    return ERR_OK;
}

void net_lwip_once(void);
void obsd_poll(void);
int wifi_netif_bound(void);
int wifi_wait_dhcp(void);

void net_pump(void)
{
    obsd_poll();
    virtio_poll();
    if (need_ack && g_pcb) {
        need_ack = 0;
        tcp_output(g_pcb);
    }
    sys_check_timeouts();
}

int net_has_addr(void)
{
    struct netif *n = netif_default;
    if (n && dhcp_supplied_address(n))
        return 1;
    return nic_up && dhcp_supplied_address(&nif);
}

int net_ops_init(void)
{
    if (nic_up)
        return net_has_addr() ? 0 : -1;
    uint8_t bus, dev, fn;
    uint16_t bar;
    if (!find_legacy_net(&bus, &dev, &fn, &bar)) {
        if (wifi_netif_bound())
            return wifi_wait_dhcp();
        puts("[net] no legacy virtio-net and wifi has no netif yet\n");
        return -1;
    }
    io_base = bar;
    outb(io_base + 18, 0);
    outb(io_base + 18, 1);          /* ACK */
    outb(io_base + 18, 1 | 2);      /* DRIVER */
    uint32_t host_f = inl(io_base + 0);
    uint32_t guest_f = 0;
    if (host_f & (1u << 5))
        guest_f |= (1u << 5);       /* MAC */
    if (host_f & (1u << 16))
        guest_f |= (1u << 16);      /* STATUS */
    outl(io_base + 4, guest_f);
    outb(io_base + 18, 1 | 2 | 8);  /* FEATURES_OK */

    outw(io_base + 14, 0);
    uint16_t rq = inw(io_base + 12);
    outw(io_base + 14, 1);
    uint16_t tq = inw(io_base + 12);
    if (rq == 0 || tq == 0 || rq > QSZ_MAX || tq > QSZ_MAX) {
        puts("[net] virtio queue size unsupported\n");
        return -1;
    }
    memset(rx_arena, 0, sizeof rx_arena);
    memset(tx_arena, 0, sizeof tx_arena);
    vq_layout(&rxq, rx_arena, rq, 0);
    vq_layout(&txq, tx_arena, tq, 1);
    outw(io_base + 14, 0);
    outl(io_base + 8, (uint32_t)((uintptr_t)rx_arena >> 12));
    outw(io_base + 14, 1);
    outl(io_base + 8, (uint32_t)((uintptr_t)tx_arena >> 12));

    int i;
    for (i = 0; i < 6; i++)
        mac[i] = inb((uint16_t)(io_base + 20 + i));
    rx_post_all();
    /* Mark the posted RX descriptors as "in device" so last matches a full ring. */
    rxq.last = 0;
    txq.last = 0;
    outb(io_base + 18, 1 | 2 | 8 | 4); /* DRIVER_OK */
    nic_up = 1;

    net_lwip_once();
    ip4_addr_t zero;
    IP4_ADDR(&zero, 0, 0, 0, 0);
    netif_add(&nif, &zero, &zero, &zero, NULL, if_init, ethernet_input);
    netif_set_default(&nif);
    netif_set_up(&nif);
    netif_set_link_up(&nif);
    dhcp_start(&nif);

    puts("[net] virtio-net mac ");
    for (i = 0; i < 6; i++) {
        put_hex8(mac[i]);
        if (i != 5)
            puts(":");
    }
    puts(" dhcp");
    uint32_t t0 = sys_now();
    while (!dhcp_supplied_address(&nif)) {
        net_pump();
        if (sys_now() - t0 > 8000) {
            puts(" timeout\n");
            return -1;
        }
    }
    puts(" ");
    put_ip(netif_ip4_addr(&nif));
    puts(" gw ");
    put_ip(netif_ip4_gw(&nif));
    puts("\n");
    /* QEMU slirp's resolver. A real DHCP offer that already set DNS is kept. */
    if (ip_addr_isany_val(*dns_getserver(0))) {
        ip_addr_t dns;
        IP_ADDR4(&dns, 10, 0, 2, 3);
        dns_setserver(0, &dns);
    }
    return 0;
}

void net_ops_status(void)
{
    if (!nic_up) {
        puts("[net] NIC down\n");
        return;
    }
    puts("[net] ip ");
    if (dhcp_supplied_address(&nif))
        put_ip(netif_ip4_addr(&nif));
    else
        puts("(none)");
    puts("\n");
}

static err_t on_recv(void *arg, struct tcp_pcb *tpcb, struct pbuf *p, err_t err)
{
    (void)arg;
    (void)err;
    if (!p) {
        conn_state = 2;
        return ERR_OK;
    }
    if ((size_t)tcp_rx_len + p->tot_len > sizeof tcp_rx) {
        return ERR_MEM;
    }
    struct pbuf *q;
    for (q = p; q; q = q->next) {
        memcpy(tcp_rx + tcp_rx_len, q->payload, q->len);
        tcp_rx_len += q->len;
    }
    tcp_recved(tpcb, p->tot_len);
    pbuf_free(p);
    need_ack = 1;
    return ERR_OK;
}

static err_t on_connected(void *arg, struct tcp_pcb *tpcb, err_t err)
{
    (void)arg;
    if (err != ERR_OK) {
        conn_state = -1;
        return err;
    }
    conn_state = 1;
    tcp_nagle_disable(tpcb);
    tcp_recv(tpcb, on_recv);
    return ERR_OK;
}

static void on_err(void *arg, err_t err)
{
    (void)arg;
    (void)err;
    g_pcb = NULL;
    if (conn_state == 0)
        conn_state = -1;
    else if (conn_state == 1)
        conn_state = 2;
}

int net_tcp_open(uint32_t ip_host, uint16_t port)
{
    if (!net_has_addr() && wifi_netif_bound())
        wifi_wait_dhcp();
    if (g_pcb)
        net_tcp_close();
    tcp_rx_len = 0;
    conn_state = 0;
    g_pcb = tcp_new();
    if (!g_pcb)
        return -1;
    tcp_err(g_pcb, on_err);
    ip_addr_t dst;
    IP_ADDR4(&dst, (ip_host >> 24) & 0xFF, (ip_host >> 16) & 0xFF,
             (ip_host >> 8) & 0xFF, ip_host & 0xFF);
    err_t e = tcp_connect(g_pcb, &dst, port, on_connected);
    if (e != ERR_OK) {
        tcp_abort(g_pcb);
        g_pcb = NULL;
        puts("[net] tcp_connect err\n");
        return -1;
    }
    uint32_t t0 = sys_now();
    while (conn_state == 0) {
        net_pump();
        if (sys_now() - t0 > 5000) {
            puts("[net] tcp timeout\n");
            return -1;
        }
    }
    return conn_state == 1 ? 0 : -1;
}

int net_tcp_send(const void *buf, int len)
{
    const uint8_t *p = buf;
    int off = 0;
    uint32_t t0 = sys_now();
    if (!g_pcb || conn_state != 1)
        return -1;
    while (off < len) {
        u16_t space = tcp_sndbuf(g_pcb);
        if (space < 64) {
            net_pump();
            if (sys_now() - t0 > 15000)
                return -1;
            continue;
        }
        int chunk = len - off;
        if (chunk > (int)space)
            chunk = (int)space;
        if (chunk > 1024)
            chunk = 1024;
        err_t e = tcp_write(g_pcb, p + off, (u16_t)chunk, TCP_WRITE_FLAG_COPY);
        if (e == ERR_MEM) {
            net_pump();
            if (sys_now() - t0 > 15000)
                return -1;
            continue;
        }
        if (e != ERR_OK)
            return -1;
        tcp_output(g_pcb);
        off += chunk;
        net_pump();
    }
    return off;
}

int net_tcp_recv(void *buf, int cap, uint32_t timeout_ms)
{
    uint32_t t0 = sys_now();
    uint32_t spins = 0;
    while (tcp_rx_len == 0) {
        if (conn_state == 2 || conn_state < 0 || !g_pcb)
            return 0;
        net_pump();
        if (++spins > 20000 || sys_now() - t0 > timeout_ms)
            return -1;
    }
    int n = tcp_rx_len < cap ? tcp_rx_len : cap;
    memcpy(buf, tcp_rx, (size_t)n);
    memmove(tcp_rx, tcp_rx + n, (size_t)(tcp_rx_len - n));
    tcp_rx_len -= n;
    return n;
}

void net_tcp_close(void)
{
    if (g_pcb) {
        tcp_recv(g_pcb, NULL);
        tcp_err(g_pcb, NULL);
        tcp_close(g_pcb);
        g_pcb = NULL;
    }
    conn_state = 2;
    tcp_rx_len = 0;
    net_pump();
}
