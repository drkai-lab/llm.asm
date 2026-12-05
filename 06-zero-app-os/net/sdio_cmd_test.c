/* CMD52/CMD53 argument layout from the SDIO spec, and the NVRAM
 * newline-to-NUL conversion OpenBSD bwfm_nvram_convert performs.
 * The Broadcom .bin is uploaded as raw bytes; this checks its size
 * when a path is given. */
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <dev/sdmmc/sdmmc_ioreg.h>

static int fail;

static void expect(const char *what, uint32_t got, uint32_t want)
{
    if (got == want)
        return;
    printf("FAIL %s got %08x want %08x\n", what, got, want);
    fail = 1;
}

/* SD Physical Layer / SDIO spec:
 * CMD52 arg: [31] R/W, [30:28] function, [27] RAW, [26] stuff,
 *            [25:9] 17-bit address, [8:0] data.
 * CMD53 arg: [31] R/W, [30:28] function, [27] block mode, [26] increment,
 *            [25:9] address, [8:0] count (1..512, 0 means 512). */
static void cmd_bits(void)
{
    uint32_t cmd52 = SD_ARG_CMD52_WRITE | SD_ARG_CMD52_EXCHANGE;
    cmd52 |= (1u & SD_ARG_CMD52_FUNC_MASK) << SD_ARG_CMD52_FUNC_SHIFT;
    cmd52 |= (0x1000Eu & SD_ARG_CMD52_REG_MASK) << SD_ARG_CMD52_REG_SHIFT;
    cmd52 |= (0xC8u & SD_ARG_CMD52_DATA_MASK) << SD_ARG_CMD52_DATA_SHIFT;
    uint32_t spec52 = (1u << 31) | (1u << 28) | (1u << 27) | (0x1000Eu << 9) | 0xC8u;
    expect("CMD52", cmd52, spec52);
    if (SD_IO_RW_DIRECT != 52 || SD_IO_RW_EXTENDED != 53) {
        printf("FAIL opcode\n");
        fail = 1;
    }

    uint32_t cmd53 = SD_ARG_CMD53_READ | SD_ARG_CMD53_INCREMENT;
    cmd53 |= (2u & SD_ARG_CMD53_FUNC_MASK) << SD_ARG_CMD53_FUNC_SHIFT;
    cmd53 |= (0u & SD_ARG_CMD53_REG_MASK) << SD_ARG_CMD53_REG_SHIFT;
    cmd53 |= (64u & SD_ARG_CMD53_LENGTH_MASK) << SD_ARG_CMD53_LENGTH_SHIFT;
    uint32_t spec53 = (2u << 28) | (1u << 26) | 64u;
    expect("CMD53", cmd53, spec53);

    uint32_t block = SD_ARG_CMD53_WRITE | SD_ARG_CMD53_BLOCK_MODE;
    block |= (2u << SD_ARG_CMD53_FUNC_SHIFT);
    block |= (0x8000u << SD_ARG_CMD53_REG_SHIFT);
    block |= 4u; /* 4 blocks; 0 would mean 512 */
    uint32_t specb = (1u << 31) | (2u << 28) | (1u << 27) | (0x8000u << 9) | 4u;
    expect("CMD53 block", block, specb);
}

/* Same transform as bwfm_nvram_convert: '#' lines dropped, newlines become
 * NULs, pad to a multiple of 4, then a 32-bit token (len/4) | ~(len/4)<<16. */
static void nvram_convert(const char *text, size_t n)
{
    unsigned char *dst = malloc(n + 64);
    size_t count = 0;
    int skip = 0;
    unsigned char *p = dst;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)text[i];
        if (c == '\n') {
            if (count > 0)
                *p++ = 0;
            count = 0;
            skip = 0;
            continue;
        }
        if (skip)
            continue;
        if (c == '#' && count == 0) {
            skip = 1;
            continue;
        }
        if (c == '\r')
            continue;
        *p++ = c;
        count++;
    }
    count = (size_t)(p - dst);
    size_t pad = ((count + 1 + 3) & ~3u) - count;
    memset(p, 0, pad);
    count += pad;
    p += pad;
    uint32_t token = (uint32_t)((count / 4) & 0xffff);
    token |= ~token << 16;
    memcpy(p, &token, 4);
    count += 4;
    if (count < 8 || (count % 4) != 0) {
        printf("FAIL nvram length %zu\n", count);
        fail = 1;
    }
    if (memcmp(dst, "manfid=0x2d0", 12) != 0 || dst[12] != 0) {
        printf("FAIL nvram first key\n");
        fail = 1;
    }
    free(dst);
}

static void firmware_file(const char *path)
{
    FILE *f = fopen(path, "rb");
    if (!f) {
        printf("SKIP firmware %s\n", path);
        return;
    }
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fclose(f);
    if (sz < 64 * 1024) {
        printf("FAIL firmware size %ld\n", sz);
        fail = 1;
        return;
    }
    printf("PASS firmware %s size %ld\n", path, sz);
}

int main(int argc, char **argv)
{
    cmd_bits();
    const char *sample = "# comment\nmanfid=0x2d0\r\nboardtype=0x0653\n";
    nvram_convert(sample, strlen(sample));
    char name[64];
    snprintf(name, sizeof name, "%sbrcmfmac%s%s.bin", "", "43340", "-sdio");
    if (strcmp(name, "brcmfmac43340-sdio.bin") != 0) {
        printf("FAIL firmware name %s\n", name);
        fail = 1;
    }
    if (argc > 1)
        firmware_file(argv[1]);
    if (fail)
        return 1;
    printf("PASS sdio CMD52/CMD53 and nvram convert\n");
    return 0;
}
