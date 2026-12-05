#ifndef _SYS_ENDIAN_H_
#define _SYS_ENDIAN_H_
#include <stdint.h>
#define LITTLE_ENDIAN 1234
#define BIG_ENDIAN 4321
#define BYTE_ORDER LITTLE_ENDIAN
#define htole16(x) ((uint16_t)(x))
#define le16toh(x) ((uint16_t)(x))
#define htole32(x) ((uint32_t)(x))
#define le32toh(x) ((uint32_t)(x))
#define htole64(x) ((uint64_t)(x))
#define le64toh(x) ((uint64_t)(x))
#define htobe16(x) __builtin_bswap16((uint16_t)(x))
#define be16toh(x) __builtin_bswap16((uint16_t)(x))
#define htobe32(x) __builtin_bswap32((uint32_t)(x))
#define be32toh(x) __builtin_bswap32((uint32_t)(x))
#define betoh16 be16toh
#define betoh32 be32toh
#define htons(x) htobe16(x)
#define ntohs(x) be16toh(x)
#define htonl(x) htobe32(x)
#define ntohl(x) be32toh(x)
#define letoh16 le16toh
#define letoh32 le32toh
#define letoh64 le64toh
static inline void htolem32(uint32_t *p, int n) { (void)p; (void)n; }
#define htobe64(x) __builtin_bswap64((uint64_t)(x))
#define be64toh(x) __builtin_bswap64((uint64_t)(x))
#endif
