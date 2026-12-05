/* Walk a real iwlwifi-9260 *.ucode the way OpenBSD iwm_read_firmware does. */
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define IWM_TLV_UCODE_MAGIC 0x0a4c5749u
#define roundup(x, y) ((((x) + ((y) - 1)) / (y)) * (y))

struct ucode_hdr {
    uint32_t zero;
    uint32_t magic;
    uint8_t human[64];
    uint32_t ver;
    uint32_t build;
    uint64_t ignore;
    uint8_t data[];
};

int main(int argc, char **argv)
{
    const char *path = argc > 1 ? argv[1] : "/tmp/iwl9260.ucode";
    FILE *f = fopen(path, "rb");
    if (!f) {
        perror(path);
        return 2;
    }
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    rewind(f);
    uint8_t *buf = malloc((size_t)sz);
    if (!buf || fread(buf, 1, (size_t)sz, f) != (size_t)sz)
        return 2;
    fclose(f);
    struct ucode_hdr *uh = (void *)buf;
    if ((size_t)sz < sizeof(*uh) || uh->zero != 0 || uh->magic != IWM_TLV_UCODE_MAGIC) {
        printf("FAIL magic\n");
        return 1;
    }
    printf("PASS magic IWL ver 0x%x (low byte %u) size %ld\n", uh->ver, uh->ver & 0xff, sz);
    uint8_t *p = uh->data;
    size_t len = (size_t)sz - sizeof(*uh);
    int n = 0;
    while (len >= 8) {
        uint32_t type, tlen;
        memcpy(&type, p, 4);
        memcpy(&tlen, p + 4, 4);
        if (8 + (size_t)tlen > len) {
            printf("FAIL truncated type %u\n", type);
            return 1;
        }
        n++;
        size_t step = roundup(tlen, 4);
        if (step > len - 8)
            break;
        p += 8 + step;
        len -= 8 + step;
        if (n > 10000) {
            printf("FAIL loop\n");
            return 1;
        }
    }
    printf("PASS walked %d TLVs\n", n);
    return n > 0 ? 0 : 1;
}
