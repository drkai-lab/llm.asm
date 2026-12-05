#ifndef _SYS_SOCKET_H_
#define _SYS_SOCKET_H_
#include <sys/types.h>
struct sockaddr { uint8_t sa_len; sa_family_t sa_family; char sa_data[14]; };
#define AF_INET 2
#define AF_LINK 18
#define SOCK_DGRAM 2
struct sockproto { unsigned short sp_family; unsigned short sp_protocol; };
#endif
