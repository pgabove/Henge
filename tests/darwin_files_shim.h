/* Apple's file calls that devices/virtio_fs.c makes, for running tests/test_virtio_fs.c on Linux (clang -include this).
   Only for tests: the flags that refuse symbolic links on the way go to Linux's own (openat2), so the tests of what
   leads out of the folder mean something there too. */
#ifndef DARWIN_FILES_SHIM_H
#define DARWIN_FILES_SHIM_H
#ifdef __linux__

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/openat2.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/syscall.h>
#include <sys/xattr.h>
#include <unistd.h>

#define st_atimespec st_atim
#define st_mtimespec st_mtim
#define st_ctimespec st_ctim
#define ENOATTR ENODATA
#undef ENOTSUP
#define ENOTSUP 524 /* its own number, as on Apple's systems */
#define F_NOCACHE 48 /* none here: refused, as some file systems do */
#define O_NOFOLLOW_ANY 0x20000000
#define AT_SYMLINK_NOFOLLOW_ANY 0x40000000
#define RENAME_EXCL 4
#define RENAME_SWAP 2
#define IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES 0
#define IOPOL_SCOPE_THREAD 0
#define IOPOL_MATERIALIZE_DATALESS_FILES_ON 0
#define setiopolicy_np(type, scope, policy) ((void)0)

static inline int shim_openat(int dir, const char *path, int flags, ...) {
    va_list ap;
    va_start(ap, flags);
    unsigned mode = flags & O_CREAT ? va_arg(ap, unsigned) : 0;
    va_end(ap);
    if (!(flags & O_NOFOLLOW_ANY)) return openat(dir, path, flags, mode);
    struct open_how how = {.flags = (uint64_t)(flags & ~O_NOFOLLOW_ANY), .mode = mode, .resolve = RESOLVE_NO_SYMLINKS};
    return (int)syscall(SYS_openat2, dir, path, &how, sizeof how);
}

/* The folder a path's last part is in, with no link on the way, and that part. */
static inline int shim_parent(int dir, const char *path, char *copy, const char **last) {
    snprintf(copy, PATH_MAX, "%s", path);
    char *slash = strrchr(copy, '/');
    *last = slash ? slash + 1 : copy;
    if (!slash) return shim_openat(dir, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    *slash = 0;
    return shim_openat(dir, copy, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
}
#define SHIM_AT(flag, plain, last_call) do { \
        if (!((flag) & AT_SYMLINK_NOFOLLOW_ANY)) return plain; \
        char copy[PATH_MAX]; \
        const char *last; \
        int in = shim_parent(dir, path, copy, &last); \
        if (in < 0) return -1; \
        int r = last_call, e = errno; \
        close(in); \
        errno = e; \
        return r; \
    } while (0)
static inline int shim_fstatat(int dir, const char *path, struct stat *st, int flag) {
    SHIM_AT(flag, fstatat(dir, path, st, flag), fstatat(in, last, st, AT_SYMLINK_NOFOLLOW));
}
static inline int shim_fchownat(int dir, const char *path, uid_t u, gid_t g, int flag) {
    SHIM_AT(flag, fchownat(dir, path, u, g, flag), fchownat(in, last, u, g, AT_SYMLINK_NOFOLLOW));
}
static inline int shim_utimensat(int dir, const char *path, const struct timespec ts[2], int flag) {
    SHIM_AT(flag, utimensat(dir, path, ts, flag), utimensat(in, last, ts, AT_SYMLINK_NOFOLLOW));
}
static inline int shim_fchmodat(int dir, const char *path, mode_t mode, int flag) {
    if (!(flag & AT_SYMLINK_NOFOLLOW_ANY)) return fchmodat(dir, path, mode, flag);
    int fd = shim_openat(dir, path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC), r = fd < 0 ? -1 : fchmod(fd, mode), e = errno;
    if (fd >= 0) close(fd);
    errno = e;
    return r;
}
static inline int renameatx_np(int from, const char *a, int to, const char *b, unsigned flags) {
    return (int)syscall(SYS_renameat2, from, a, to, b, flags & RENAME_EXCL ? 1u : flags & RENAME_SWAP ? 2u : 0u);
}
#define openat shim_openat
#define fstatat shim_fstatat
#define fchownat shim_fchownat
#define utimensat shim_utimensat
#define fchmodat shim_fchmodat
#define flistxattr(fd, buf, n, opt) (flistxattr)(fd, buf, n)
#define fgetxattr(fd, name, buf, n, pos, opt) (fgetxattr)(fd, name, buf, n)
#define fsetxattr(fd, name, buf, n, pos, opt) (fsetxattr)(fd, name, buf, n, opt)
#define fremovexattr(fd, name, opt) (fremovexattr)(fd, name)

#endif
#endif
