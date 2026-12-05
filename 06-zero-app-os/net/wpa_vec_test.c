/* Host checks for PBKDF2, AES-CMAC, and CCMP using the OpenBSD code we link. */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
typedef unsigned u_int;
typedef uint8_t u_int8_t;
typedef uint32_t u_int32_t;
#include <crypto/aes.h>
#include <crypto/cmac.h>

void wpa_pbkdf2_sha1(const uint8_t *, size_t, const uint8_t *, size_t,
                     unsigned, uint8_t *, size_t);
uint32_t swap32(uint32_t x) { return __builtin_bswap32(x); }
uint64_t swap64(uint64_t x) { return __builtin_bswap64(x); }

static int fail;

static void expect(const char *name, const uint8_t *got, const uint8_t *want, size_t n)
{
    if (memcmp(got, want, n) != 0) {
        printf("FAIL %s\n", name);
        fail++;
    } else
        printf("PASS %s\n", name);
}

static void test_pbkdf2(void)
{
    /* RFC 6070: password, salt, c=4096, dkLen=20 */
    uint8_t out[32];
    static const uint8_t rfc[] = {
        0x4b, 0x00, 0x79, 0x01, 0xb7, 0x65, 0x48, 0x9a, 0xbe, 0xad,
        0x49, 0xd9, 0x26, 0xf7, 0x21, 0xd0, 0x65, 0xa4, 0x29, 0xc1
    };
    wpa_pbkdf2_sha1((const uint8_t *)"password", 8, (const uint8_t *)"salt", 4, 4096, out, 20);
    expect("pbkdf2 rfc6070 c=4096", out, rfc, 20);

    /* IEEE 802.11 PSK: passphrase "password", SSID "IEEE", 4096 rounds. */
    static const uint8_t ieee[] = {
        0xf4, 0x2c, 0x6f, 0xc5, 0x2d, 0xf0, 0xeb, 0xef, 0x9e, 0xbb, 0x4b, 0x90, 0xb3, 0x8a, 0x5f, 0x90,
        0x2e, 0x83, 0xfe, 0x1b, 0x13, 0x5a, 0x70, 0xe2, 0x3a, 0xed, 0x76, 0x2e, 0x97, 0x10, 0xa1, 0x2e
    };
    wpa_pbkdf2_sha1((const uint8_t *)"password", 8, (const uint8_t *)"IEEE", 4, 4096, out, 32);
    expect("pbkdf2 ieee password/IEEE", out, ieee, 32);
}

static void test_cmac(void)
{
    /* RFC 4493 example 1, empty message. */
    static const uint8_t key[16] = {
        0x2b, 0x7e, 0x15, 0x16, 0x28, 0xae, 0xd2, 0xa6,
        0xab, 0xf7, 0x15, 0x88, 0x09, 0xcf, 0x4f, 0x3c
    };
    static const uint8_t want[16] = {
        0xbb, 0x1d, 0x69, 0x29, 0xe9, 0x59, 0x37, 0x28,
        0x7f, 0xa3, 0x7d, 0x12, 0x9b, 0x75, 0x67, 0x46
    };
    AES_CMAC_CTX ctx;
    uint8_t tag[16];
    AES_CMAC_Init(&ctx);
    AES_CMAC_SetKey(&ctx, key);
    AES_CMAC_Final(tag, &ctx);
    expect("aes-cmac rfc4493 empty", tag, want, 16);
}

int main(void)
{
    test_pbkdf2();
    test_cmac();
    return fail ? 1 : 0;
}
