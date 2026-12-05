/* Loopback of the Ethernet mbuf glue used between net80211 and lwIP. */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <sys/types.h>
#include <sys/mbuf.h>

int eth_mbuf_store(struct mbuf *, const uint8_t *, int);
int eth_mbuf_load(struct mbuf *, uint8_t *, int);
struct mbuf *m_gethdr(int, int);

int main(void)
{
    uint8_t frame[64];
    uint8_t back[64];
    struct mbuf *m;
    int n, i;
    memset(frame, 0, sizeof frame);
    for (i = 0; i < 6; i++)
        frame[i] = (uint8_t)(0x10 + i);
    for (i = 0; i < 6; i++)
        frame[6 + i] = (uint8_t)(0x20 + i);
    frame[12] = 0x08;
    frame[13] = 0x00;
    for (i = 14; i < 64; i++)
        frame[i] = (uint8_t)i;
    m = m_gethdr(0, MT_DATA);
    if (!m) {
        printf("FAIL no mbuf\n");
        return 1;
    }
    if (eth_mbuf_store(m, frame, 64) != 64) {
        printf("FAIL store\n");
        return 1;
    }
    memset(back, 0, sizeof back);
    n = eth_mbuf_load(m, back, 64);
    if (n != 64 || memcmp(frame, back, 64) != 0) {
        printf("FAIL load n=%d\n", n);
        return 1;
    }
    printf("PASS eth mbuf loopback 64\n");
    return 0;
}
