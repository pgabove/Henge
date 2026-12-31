// Lab: writes a file as Apple's inline compression, "stored" form: type 3, first byte 0xFF, nothing compressed.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/xattr.h>
int main(int c, char **v) {
    if (c < 3) return 2;
    static uint8_t b[4096]; int in = open(v[1], O_RDONLY); ssize_t n = read(in, b + 17, 3700); if (n < 0) return 3;
    uint32_t magic = 0x636d7066, type = 3; uint64_t sz = (uint64_t)n; // 'fpmc' little endian
    memcpy(b, &magic, 4); memcpy(b + 4, &type, 4); memcpy(b + 8, &sz, 8); b[16] = 0xFF;
    int fd = open(v[2], O_CREAT | O_TRUNC | O_RDWR, 0644); if (fd < 0) { perror("open"); return 4; }
    if (fsetxattr(fd, "com.apple.decmpfs", b, (size_t)n + 17, 0, XATTR_SHOWCOMPRESSION)) { perror("setxattr"); return 5; }
    if (fchflags(fd, UF_COMPRESSED)) { perror("fchflags"); return 6; }
    close(fd); return 0;
}
