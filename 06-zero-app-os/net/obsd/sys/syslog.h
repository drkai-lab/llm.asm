#ifndef _SYS_SYSLOG_H_
#define _SYS_SYSLOG_H_
#define LOG_ERR 3
#define LOG_WARNING 4
#define LOG_INFO 6
#define LOG_DEBUG 7
#define log(level, ...) do { (void)(level); } while (0)
#endif
