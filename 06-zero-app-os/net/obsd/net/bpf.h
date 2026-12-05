#ifndef _NET_BPF_H_
#define _NET_BPF_H_
#define DLT_IEEE802_11 105
#define DLT_IEEE802_11_RADIO 127
#define BPF_DIRECTION_OUT 1
#define BPF_DIRECTION_IN 0
#define bpf_mtap(b, m, d) do { (void)(b); (void)(m); (void)(d); } while (0)
#define bpf_mtap_hdr(b, h, hl, m, d) do { (void)(b); (void)(h); (void)(hl); (void)(m); (void)(d); } while (0)
#define bpfattach(a, b, c, d) do { (void)(a); (void)(b); (void)(c); (void)(d); } while (0)
#endif
