#pragma once
#include <stdint.h>

/* Brought up by remote_boot_init. 0 = a NIC has an address, -1 = none. */
int net_ops_init(void);
void net_ops_status(void);

/* OpenAI-compatible chat completion over the NIC. Plain text out. -1 on error. */
int net_chat_complete(const char *prompt, char *out, int max_out, int max_tokens);

int net_tcp_open(uint32_t ip_host, uint16_t port);
int net_tcp_send(const void *buf, int len);
int net_tcp_recv(void *buf, int cap, uint32_t timeout_ms);
void net_tcp_close(void);
int net_has_addr(void);
void net_pump(void);
