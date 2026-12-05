/* Host check of the brcmsmac N-PHY firmware blobs. Not committed; pass paths. */
#include <stdio.h>
#include <stdlib.h>
#include "brcms_fw.h"

static uint8_t *slurp(const char *path, size_t *n)
{
    FILE *f = fopen(path, "rb");
    long sz;
    uint8_t *b;
    if (!f) {
        perror(path);
        return NULL;
    }
    fseek(f, 0, SEEK_END);
    sz = ftell(f);
    rewind(f);
    b = malloc((size_t)sz);
    if (!b || fread(b, 1, (size_t)sz, f) != (size_t)sz) {
        fclose(f);
        return NULL;
    }
    fclose(f);
    *n = (size_t)sz;
    return b;
}

int main(int argc, char **argv)
{
    const char *binp = argc > 1 ? argv[1] : "/tmp/fw/bcm43xx-0.fw";
    const char *hdrp = argc > 2 ? argv[2] : "/tmp/fw/bcm43xx_hdr-0.fw";
    size_t binsz = 0, hdrsz = 0;
    uint32_t ulen = 0;
    const uint8_t *u = NULL;
    uint8_t *bin = slurp(binp, &binsz);
    uint8_t *hdr = slurp(hdrp, &hdrsz);
    if (!bin || !hdr)
        return 2;
    if (brcms_fw_check(bin, binsz, hdr, hdrsz) != 0) {
        printf("FAIL firmware bounds\n");
        return 1;
    }
    if (brcms_fw_find(bin, binsz, hdr, hdrsz, BRCMS_UCODE_N_MIMO, &u, &ulen) != 0 ||
        ulen < 1000) {
        printf("FAIL N-PHY ucode idx %u\n", BRCMS_UCODE_N_MIMO);
        return 1;
    }
    printf("PASS brcmsmac fw bin %zu hdr %zu N-PHY ucode %u\n", binsz, hdrsz, ulen);
    return 0;
}
