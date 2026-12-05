/* WPA2-PSK PBKDF2-HMAC-SHA1 (IEEE 802.11). Uses the OpenBSD HMAC. */
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <sys/types.h>
#include <crypto/md5.h>
#include <crypto/sha1.h>
#include <crypto/sha2.h>
#include <crypto/hmac.h>

static void xor_block(uint8_t *d, const uint8_t *s, size_t n)
{
    for (size_t i = 0; i < n; i++)
        d[i] ^= s[i];
}

void wpa_pbkdf2_sha1(const uint8_t *pass, size_t plen,
                     const uint8_t *salt, size_t slen,
                     unsigned rounds, uint8_t *out, size_t dklen)
{
    uint8_t block[SHA1_DIGEST_LENGTH];
    uint8_t u[SHA1_DIGEST_LENGTH];
    uint32_t count = 1;
    size_t done = 0;
    while (done < dklen) {
        HMAC_SHA1_CTX ctx;
        uint8_t be[4] = {
            (uint8_t)(count >> 24), (uint8_t)(count >> 16),
            (uint8_t)(count >> 8), (uint8_t)count
        };
        HMAC_SHA1_Init(&ctx, pass, (u_int)plen);
        HMAC_SHA1_Update(&ctx, salt, (u_int)slen);
        HMAC_SHA1_Update(&ctx, be, 4);
        HMAC_SHA1_Final(u, &ctx);
        memcpy(block, u, sizeof block);
        for (unsigned i = 1; i < rounds; i++) {
            HMAC_SHA1_Init(&ctx, pass, (u_int)plen);
            HMAC_SHA1_Update(&ctx, u, SHA1_DIGEST_LENGTH);
            HMAC_SHA1_Final(u, &ctx);
            xor_block(block, u, sizeof block);
        }
        size_t n = dklen - done;
        if (n > sizeof block)
            n = sizeof block;
        memcpy(out + done, block, n);
        done += n;
        count++;
    }
}
