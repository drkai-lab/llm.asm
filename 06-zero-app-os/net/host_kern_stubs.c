/* Host-only symbols so the Ethernet mbuf test can link obsd_kern.o. */
#include <stdint.h>
void console_write_cstr(const char *s) { (void)s; }
uint64_t timer_ns(void) { return 0; }
void pit_delay_us(unsigned n) { (void)n; }
uint32_t g_mb_magic, g_mb_info;
void wifi_netif_link(void *ifp, int up) { (void)ifp; (void)up; }
uint64_t pd_tables[8];
