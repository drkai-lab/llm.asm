/* HTTPS (BearSSL) and HTTP client for OpenAI-compatible /v1/chat/completions.
 * The trust anchor in test_ca_ta.c is the test CA used by host/certs. */
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include "bearssl.h"
#include "net_port.h"
#include "lwip/err.h"
#include "lwip/dns.h"
#include "lwip/ip_addr.h"
#include "lwip/sys.h"

extern void console_write_cstr(const char *s);
extern void console_write_dec(unsigned long n);
extern void pit_delay_us(unsigned n);
extern uint32_t sys_rand_u32(void);
extern char g_endpoint[];
extern char g_model[];
extern char g_apikey[];
extern const br_x509_trust_anchor TAs[];
extern const size_t TAs_NUM;

#define JSON_CAP (96 * 1024)
#define RESP_CAP (48 * 1024)

static char json_body[JSON_CAP];
static char http_resp[RESP_CAP];
static uint8_t ssl_iobuf[BR_SSL_BUFSIZE_BIDI] __attribute__((aligned(16)));

static void puts(const char *s) { console_write_cstr(s); }

static int append(char *d, int cap, int pos, const char *s)
{
    while (*s) {
        if (pos + 1 >= cap)
            return -1;
        d[pos++] = *s++;
    }
    d[pos] = 0;
    return pos;
}

static int append_json_str(char *d, int cap, int pos, const char *s)
{
    while (*s) {
        unsigned char c = (unsigned char)*s++;
        char tmp[8];
        const char *esc;
        if (c == '"' || c == '\\') {
            tmp[0] = '\\';
            tmp[1] = (char)c;
            tmp[2] = 0;
            esc = tmp;
        } else if (c == '\n') {
            esc = "\\n";
        } else if (c == '\r') {
            esc = "\\r";
        } else if (c == '\t') {
            esc = "\\t";
        } else if (c < 0x20) {
            static const char H[] = "0123456789abcdef";
            tmp[0] = '\\'; tmp[1] = 'u'; tmp[2] = '0'; tmp[3] = '0';
            tmp[4] = H[c >> 4]; tmp[5] = H[c & 0xF]; tmp[6] = 0;
            esc = tmp;
        } else {
            tmp[0] = (char)c;
            tmp[1] = 0;
            esc = tmp;
        }
        pos = append(d, cap, pos, esc);
        if (pos < 0)
            return -1;
    }
    return pos;
}

static int u32_dec(char *d, unsigned v)
{
    char tmp[16];
    int n = 0;
    if (v == 0) {
        d[0] = '0';
        d[1] = 0;
        return 1;
    }
    while (v) {
        tmp[n++] = '0' + (v % 10);
        v /= 10;
    }
    int i;
    for (i = 0; i < n; i++)
        d[i] = tmp[n - 1 - i];
    d[n] = 0;
    return n;
}

static int parse_url(const char *url, int *tls, char *host, int hostcap,
                     int *port, const char **path)
{
    *tls = 0;
    *port = 80;
    if (strncmp(url, "https://", 8) == 0) {
        *tls = 1;
        *port = 443;
        url += 8;
    } else if (strncmp(url, "http://", 7) == 0) {
        url += 7;
    } else {
        return -1;
    }
    int i = 0;
    while (url[i] && url[i] != '/' && url[i] != ':') {
        if (i + 1 >= hostcap)
            return -1;
        host[i] = url[i];
        i++;
    }
    host[i] = 0;
    if (i == 0)
        return -1;
    url += i;
    if (*url == ':') {
        int p = 0;
        url++;
        if (*url < '0' || *url > '9')
            return -1;
        while (*url >= '0' && *url <= '9') {
            p = p * 10 + (*url - '0');
            url++;
        }
        *port = p;
    }
    *path = (*url == 0) ? "/" : url;
    return 0;
}

static int parse_ipv4(const char *s, uint32_t *ip_host)
{
    unsigned p[4];
    int i = 0, acc = -1;
    const char *q = s;
    while (*q) {
        if (*q >= '0' && *q <= '9') {
            if (acc < 0)
                acc = 0;
            acc = acc * 10 + (*q - '0');
            if (acc > 255)
                return -1;
        } else if (*q == '.' && acc >= 0 && i < 3) {
            p[i++] = (unsigned)acc;
            acc = -1;
        } else {
            return -1;
        }
        q++;
    }
    if (acc < 0 || i != 3)
        return -1;
    p[3] = (unsigned)acc;
    *ip_host = (p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3];
    return 0;
}

static int dns_state;
static ip_addr_t dns_found;

static void on_dns(const char *name, const ip_addr_t *ip, void *arg)
{
    (void)name;
    (void)arg;
    if (ip && !ip_addr_isany(ip)) {
        dns_found = *ip;
        dns_state = 1;
    } else {
        dns_state = -1;
    }
}

/* ip_host is the address in host order, first octet in the high byte. */
static int resolve_host(const char *host, uint32_t *ip_host)
{
    if (parse_ipv4(host, ip_host) == 0)
        return 0;
    ip_addr_t tmp;
    dns_state = 0;
    err_t e = dns_gethostbyname(host, &tmp, on_dns, NULL);
    if (e == ERR_OK) {
        *ip_host = lwip_ntohl(ip4_addr_get_u32(ip_2_ip4(&tmp)));
        return 0;
    }
    if (e != ERR_INPROGRESS) {
        puts("[net] DNS lookup failed\n");
        return -1;
    }
    uint32_t t0 = sys_now();
    while (dns_state == 0) {
        net_pump();
        if (sys_now() - t0 > 5000) {
            puts("[net] DNS timeout\n");
            return -1;
        }
    }
    if (dns_state != 1) {
        puts("[net] DNS lookup failed\n");
        return -1;
    }
    *ip_host = lwip_ntohl(ip4_addr_get_u32(ip_2_ip4(&dns_found)));
    return 0;
}

static int hex_nibble(char c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

/* Copy the last JSON string value of "content" into out. */
static int extract_content(const char *s, int n, char *out, int cap)
{
    const char *last = NULL;
    int i;
    for (i = 0; i + 9 < n; i++) {
        if (s[i] == '"' && strncmp(s + i, "\"content\"", 9) == 0) {
            int j = i + 9;
            while (j < n && (s[j] == ' ' || s[j] == '\t' || s[j] == '\r' || s[j] == '\n'))
                j++;
            if (j < n && s[j] == ':') {
                j++;
                while (j < n && (s[j] == ' ' || s[j] == '\t' || s[j] == '\r' || s[j] == '\n'))
                    j++;
                if (j < n && s[j] == '"')
                    last = s + j + 1;
            }
        }
    }
    if (!last)
        return -1;
    int o = 0;
    const char *p = last;
    while (*p && (p - s) < n) {
        if (*p == '"')
            break;
        char c = *p++;
        if (c == '\\') {
            if ((p - s) >= n || !*p)
                break;
            char e = *p++;
            if (e == 'n') c = '\n';
            else if (e == 'r') c = '\r';
            else if (e == 't') c = '\t';
            else if (e == 'u') {
                int k, cp = 0;
                for (k = 0; k < 4; k++) {
                    if ((p - s) >= n) return -1;
                    int h = hex_nibble(*p++);
                    if (h < 0) return -1;
                    cp = (cp << 4) | h;
                }
                c = (cp < 128) ? (char)cp : '?';
            } else {
                c = e;
            }
        }
        if (o + 1 >= cap)
            return -1;
        out[o++] = c;
    }
    out[o] = 0;
    return o;
}

static int http_body_off(const char *buf, int n)
{
    int i;
    for (i = 0; i + 3 < n; i++) {
        if (buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n')
            return i + 4;
    }
    return -1;
}

static int status_ok(const char *buf, int n)
{
    /* HTTP/1.x 200 */
    int i;
    for (i = 0; i + 3 < n && buf[i] != ' '; i++)
        ;
    if (i + 3 >= n)
        return 0;
    return buf[i + 1] == '2' && buf[i + 2] == '0' && buf[i + 3] == '0';
}

static int sock_read(void *ctx, unsigned char *buf, size_t len)
{
    (void)ctx;
    int n = net_tcp_recv(buf, (int)len, 2000);
    if (n <= 0)
        return -1;
    return n;
}

static int sock_write(void *ctx, const unsigned char *buf, size_t len)
{
    (void)ctx;
    int n = net_tcp_send(buf, (int)len);
    if (n != (int)len)
        return -1;
    return (int)len;
}

static int read_http(int tls, br_sslio_context *ioc, char *dst, int cap)
{
    int n = 0;
    while (n + 1 < cap) {
        unsigned char tmp[512];
        int r;
        if (tls)
            r = br_sslio_read(ioc, tmp, sizeof tmp);
        else
            r = net_tcp_recv(tmp, (int)sizeof tmp, 20000);
        if (r < 0)
            break;
        if (r == 0)
            break;
        if (n + r >= cap)
            r = cap - 1 - n;
        memcpy(dst + n, tmp, (size_t)r);
        n += r;
        dst[n] = 0;
    }
    dst[n] = 0;
    return n;
}

int net_chat_complete(const char *prompt, char *out, int max_out, int max_tokens)
{
    if (!prompt || !out || max_out < 2)
        return -1;
    if (!net_has_addr()) {
        if (net_ops_init() != 0) {
            puts("[net] no address, cannot reach the API\n");
            return -1;
        }
    }
    if (g_endpoint[0] == 0) {
        puts("[net] endpoint is empty (set endpoint=https://host:port/v1)\n");
        return -1;
    }
    const char *model = g_model[0] ? g_model : "gpt-4o-mini";
    if (max_tokens < 1)
        max_tokens = 1;
    if (max_tokens > 4096)
        max_tokens = 4096;

    int tls = 0, port = 0;
    char host[128];
    const char *path = "/";
    if (parse_url(g_endpoint, &tls, host, (int)sizeof host, &port, &path) != 0) {
        puts("[net] endpoint must start with http:// or https://\n");
        return -1;
    }
    uint32_t ip = 0;
    if (resolve_host(host, &ip) != 0)
        return -1;

    char tok[8];
    u32_dec(tok, (unsigned)max_tokens);
    int pos = 0;
    pos = append(json_body, JSON_CAP, pos, "{\"model\":\"");
    pos = append_json_str(json_body, JSON_CAP, pos, model);
    pos = append(json_body, JSON_CAP, pos, "\",\"temperature\":0,\"max_tokens\":");
    pos = append(json_body, JSON_CAP, pos, tok);
    pos = append(json_body, JSON_CAP, pos, ",\"messages\":[{\"role\":\"user\",\"content\":\"");
    pos = append_json_str(json_body, JSON_CAP, pos, prompt);
    pos = append(json_body, JSON_CAP, pos, "\"}]}");
    if (pos < 0) {
        puts("[net] prompt does not fit the JSON buffer\n");
        return -1;
    }

    char pathbuf[192];
    int pp = 0;
    pp = append(pathbuf, (int)sizeof pathbuf, pp, path);
    /* Avoid doubling the suffix if the user already included it. */
    int plen = 0;
    while (pathbuf[plen])
        plen++;
    const char *suf = "/chat/completions";
    int sl = 17;
    int has = plen >= sl && strcmp(pathbuf + plen - sl, suf) == 0;
    if (!has) {
        if (plen > 0 && pathbuf[plen - 1] == '/')
            pathbuf[plen - 1] = 0;
        pp = append(pathbuf, (int)sizeof pathbuf, (int)strlen(pathbuf), suf);
    }
    if (pp < 0)
        return -1;

    char clen[16];
    u32_dec(clen, (unsigned)pos);
    char hdr[640];
    int hp = 0;
    hp = append(hdr, (int)sizeof hdr, hp, "POST ");
    hp = append(hdr, (int)sizeof hdr, hp, pathbuf);
    hp = append(hdr, (int)sizeof hdr, hp, " HTTP/1.1\r\nHost: ");
    hp = append(hdr, (int)sizeof hdr, hp, host);
    hp = append(hdr, (int)sizeof hdr, hp, "\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: ");
    hp = append(hdr, (int)sizeof hdr, hp, clen);
    if (g_apikey[0]) {
        hp = append(hdr, (int)sizeof hdr, hp, "\r\nAuthorization: Bearer ");
        hp = append(hdr, (int)sizeof hdr, hp, g_apikey);
    }
    hp = append(hdr, (int)sizeof hdr, hp, "\r\n\r\n");
    if (hp < 0) {
        puts("[net] request header does not fit\n");
        return -1;
    }

    puts("[net] ");
    puts(tls ? "https" : "http");
    puts(" ");
    puts(host);
    puts(" ");
    puts(pathbuf);
    puts("\n");

    if (net_tcp_open(ip, (uint16_t)port) != 0) {
        puts("[net] TCP connect failed\n");
        net_tcp_close();
        return -1;
    }

    int n = 0;
    if (!tls) {
        if (net_tcp_send(hdr, hp) != hp || net_tcp_send(json_body, pos) != pos) {
            puts("[net] send failed\n");
            net_tcp_close();
            return -1;
        }
        n = read_http(0, NULL, http_resp, RESP_CAP);
    } else {
        br_ssl_client_context sc;
        br_x509_minimal_context xc;
        br_sslio_context ioc;
        br_ssl_client_init_full(&sc, &xc, TAs, TAs_NUM);
        /* 2026-12-04 in BearSSL's day count (days since year 0, proleptic Gregorian). */
        /* Noon on 2026-12-05, inside the test certificate window. */
        br_x509_minimal_set_time(&xc, 740320, 12 * 3600);
        uint8_t seed[32];
        uint32_t r = sys_rand_u32();
        int i;
        for (i = 0; i < 32; i++) {
            r = r * 1664525u + 1013904223u;
            seed[i] = (uint8_t)(r >> 16);
        }
        br_ssl_engine_set_buffer(&sc.eng, ssl_iobuf, sizeof ssl_iobuf, 1);
        br_ssl_engine_inject_entropy(&sc.eng, seed, sizeof seed);
        if (!br_ssl_client_reset(&sc, host, 0)) {
            puts("[net] TLS reset failed\n");
            net_tcp_close();
            return -1;
        }
        br_sslio_init(&ioc, &sc.eng, sock_read, NULL, sock_write, NULL);
        if (br_sslio_write_all(&ioc, hdr, (size_t)hp) != 0 ||
            br_sslio_write_all(&ioc, json_body, (size_t)pos) != 0 ||
            br_sslio_flush(&ioc) != 0) {
            puts("[net] TLS write failed, err ");
            char ebuf[16];
            u32_dec(ebuf, (unsigned)br_ssl_engine_last_error(&sc.eng));
            puts(ebuf);
            puts("\n");
            net_tcp_close();
            return -1;
        }
        n = read_http(1, &ioc, http_resp, RESP_CAP);
        if (br_ssl_engine_last_error(&sc.eng) != 0 && n <= 0) {
            puts("[net] TLS read failed\n");
            net_tcp_close();
            return -1;
        }
    }
    net_tcp_close();
    if (n <= 0) {
        puts("[net] empty HTTP response\n");
        return -1;
    }
    if (!status_ok(http_resp, n)) {
        puts("[net] HTTP status is not 200\n");
        return -1;
    }
    int body = http_body_off(http_resp, n);
    if (body < 0)
        body = 0;
    int got = extract_content(http_resp + body, n - body, out, max_out);
    if (got < 0) {
        puts("[net] response has no JSON content string\n");
        return -1;
    }
    puts("[net] completion ");
    char nb[16];
    u32_dec(nb, (unsigned)got);
    puts(nb);
    puts(" bytes\n");
    return got;
}
