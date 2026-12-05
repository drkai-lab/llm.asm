#ifndef BRCMS_FW_H
#define BRCMS_FW_H
#include <stdint.h>
#include <stddef.h>
/* Same tag numbers as brcmsmac ucode_loader.c. */
#define BRCMS_UCODE_N_MIMO 10
int brcms_fw_check(const uint8_t *bin, size_t binsz, const uint8_t *hdr, size_t hdrsz);
int brcms_fw_find(const uint8_t *bin, size_t binsz, const uint8_t *hdr, size_t hdrsz,
                  uint32_t idx, const uint8_t **out, uint32_t *outlen);
#endif
