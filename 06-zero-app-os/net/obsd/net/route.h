#ifndef _NET_ROUTE_H_
#define _NET_ROUTE_H_
#include <sys/socket.h>
struct rtentry { int rt_flags; struct sockaddr *rt_gateway; };
struct rt_msghdr { int rtm_msglen; int rtm_version; int rtm_type; };
#endif
