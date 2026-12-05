/* Firmware section walk used by Linux brcmsmac (ISC, Broadcom 2010).
 * The on-disk header is the same 12-byte record brcms_ucode_init_buf reads
 * from brcm/bcm43xx_hdr-0.fw. Index 10 is the N-PHY MIMO microcode
 * (D11UCODE_OVERSIGHT16_MIMO) for the BCM43224. */
#include <stdint.h>
#include <stddef.h>
#include "brcms_fw.h"

int brcms_fw_check(const uint8_t *bin, size_t binsz,
                   const uint8_t *hdr, size_t hdrsz)
{
    size_t i, n;
    if (!bin || !hdr)
        return -1;
    if (hdrsz == 0 || (hdrsz % 12) != 0)
        return -1;
    if (binsz < 40000 || binsz > 150000)
        return -1;
    n = hdrsz / 12;
    for (i = 0; i < n; i++) {
        uint32_t off = (uint32_t)hdr[i * 12] | ((uint32_t)hdr[i * 12 + 1] << 8) |
                       ((uint32_t)hdr[i * 12 + 2] << 16) | ((uint32_t)hdr[i * 12 + 3] << 24);
        uint32_t len = (uint32_t)hdr[i * 12 + 4] | ((uint32_t)hdr[i * 12 + 5] << 8) |
                       ((uint32_t)hdr[i * 12 + 6] << 16) | ((uint32_t)hdr[i * 12 + 7] << 24);
        if ((size_t)off + (size_t)len > binsz)
            return -1;
    }
    return 0;
}

int brcms_fw_find(const uint8_t *bin, size_t binsz,
                  const uint8_t *hdr, size_t hdrsz,
                  uint32_t idx, const uint8_t **out, uint32_t *outlen)
{
    size_t i, n;
    if (brcms_fw_check(bin, binsz, hdr, hdrsz) != 0)
        return -1;
    n = hdrsz / 12;
    for (i = 0; i < n; i++) {
        uint32_t off = (uint32_t)hdr[i * 12] | ((uint32_t)hdr[i * 12 + 1] << 8) |
                       ((uint32_t)hdr[i * 12 + 2] << 16) | ((uint32_t)hdr[i * 12 + 3] << 24);
        uint32_t len = (uint32_t)hdr[i * 12 + 4] | ((uint32_t)hdr[i * 12 + 5] << 8) |
                       ((uint32_t)hdr[i * 12 + 6] << 16) | ((uint32_t)hdr[i * 12 + 7] << 24);
        uint32_t id = (uint32_t)hdr[i * 12 + 8] | ((uint32_t)hdr[i * 12 + 9] << 8) |
                      ((uint32_t)hdr[i * 12 + 10] << 16) | ((uint32_t)hdr[i * 12 + 11] << 24);
        if (id == idx) {
            if (out)
                *out = bin + off;
            if (outlen)
                *outlen = len;
            return 0;
        }
    }
    return -1;
}
