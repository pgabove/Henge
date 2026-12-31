/* What host/share.c takes from macOS, on Linux (clang -include, tests only). */
#define _GNU_SOURCE
#include <sys/stat.h>
#include <sys/vfs.h>
#define st_mtimespec st_mtim
#define st_birthtimespec st_ctim
#define SO_NOSIGPIPE SO_KEEPALIVE /* the tests ignore SIGPIPE */
