#ifndef _NET_IF_MEDIA_H_
#define _NET_IF_MEDIA_H_
#include <sys/types.h>
struct ifnet;
#define IFM_AUTO 0
#define IFM_NONE 0
#define IFM_AVALID 1
#define IFM_ACTIVE 2
#define IFM_INST_ANY (-1)
#define IFM_IEEE80211_IBSS 0x10
#define IFM_IEEE80211_HOSTAP 0x20
#define IFM_IEEE80211_ADHOC 0x30
#define IFM_IEEE80211_MONITOR 0x40
#define IFM_IEEE80211_11AX 0x600
#define IFM_IEEE80211_HT_MCS0 0x80
#define IFM_IEEE80211_HT_MCS76 0xcc
#define IFM_IEEE80211_VHT_MCS0 0x100
#define IFM_IEEE80211_VHT_MCS9 0x109
#define IFM_IEEE80211_HE_MCS0 0x110
#define IFCAP_VLAN_MTU 0x1
#define IF_WIRELESS_DEFAULT_PRIORITY 0
#define IFM_ETHER 0x20
#define IFM_IEEE80211 0x80
#define IFM_IEEE80211_11A 0x100
#define IFM_IEEE80211_11B 0x200
#define IFM_IEEE80211_11G 0x300
#define IFM_IEEE80211_11N 0x400
#define IFM_IEEE80211_11AC 0x500
#define IFM_MODE(x) ((x) & 0xff00)
#define IFM_SUBTYPE(x) ((x) & 0xff)
#define IFM_IMASK 0x1f
#define IFM_10_T 0x02
#define IFM_100_TX 0x03
#define IFM_1000_T 0x06
struct ifmedia_entry { int ifm_media; int ifm_data; struct ifmedia_entry *ifm_next; };
struct ifmediareq { int ifm_current; int ifm_mask; int ifm_status; int ifm_active; int ifm_count; int *ifm_ulist; };
typedef int (*ifm_change_cb_t)(struct ifnet *);
typedef void (*ifm_stat_cb_t)(struct ifnet *, struct ifmediareq *);
struct ifmedia {
    struct ifmedia_entry *ifm_cur;
    int ifm_media;
    int ifm_mask;
    int ifm_status;
    struct ifmedia_entry *ifm_list;
};
struct ifreq { char ifr_name[16]; union { caddr_t ifr_data; int ifr_media; int ifr_mtu; short ifr_flags; } u; };
#define ifr_data u.ifr_data
#define ifr_media u.ifr_media
#define ifr_mtu u.ifr_mtu
#define ifr_flags u.ifr_flags
void ifmedia_init(struct ifmedia *, int, ifm_change_cb_t, ifm_stat_cb_t);
void ifmedia_add(struct ifmedia *, int, int, void *);
void ifmedia_set(struct ifmedia *, int);
int ifmedia_ioctl(struct ifnet *, struct ifreq *, struct ifmedia *, unsigned long);
#define IFM_IEEE80211_DS1 4096
#define IFM_IEEE80211_DS11 4097
#define IFM_IEEE80211_DS2 4098
#define IFM_IEEE80211_DS22 4099
#define IFM_IEEE80211_DS5 4100
#define IFM_IEEE80211_OFDM12 4101
#define IFM_IEEE80211_OFDM18 4102
#define IFM_IEEE80211_OFDM24 4103
#define IFM_IEEE80211_OFDM36 4104
#define IFM_IEEE80211_OFDM48 4105
#define IFM_IEEE80211_OFDM54 4106
#define IFM_IEEE80211_OFDM6 4107
#define IFM_IEEE80211_OFDM72 4108
#define IFM_IEEE80211_OFDM9 4109
#define IFM_MAKEWORD(t, s, o, i) ((t) | (s) | (o))
#define IFM_MANUAL 4111
#endif
