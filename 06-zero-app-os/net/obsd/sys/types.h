#ifndef _SYS_TYPES_H_
#define _SYS_TYPES_H_
#include <stdint.h>
#include <stddef.h>
typedef unsigned char u_char;
typedef unsigned short u_short;
typedef unsigned int u_int;
typedef unsigned long u_long;
typedef uint8_t u_int8_t;
typedef uint16_t u_int16_t;
typedef uint32_t u_int32_t;
typedef uint64_t u_int64_t;
typedef int64_t quad_t;
typedef char *caddr_t;
typedef int32_t daddr_t;
typedef int64_t off_t;
typedef uint32_t dev_t;
typedef uint32_t uid_t;
typedef uint32_t gid_t;
typedef uint32_t mode_t;
typedef int64_t time_t;
typedef long suseconds_t;
typedef int32_t pid_t;
typedef unsigned long vaddr_t;
typedef unsigned long paddr_t;
typedef uint16_t sa_family_t;
typedef uint32_t in_addr_t;
typedef uint16_t in_port_t;
#endif
