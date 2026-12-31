// Asks Apple's own sandbox compiler which number each process attribute gets.
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
struct prof { char *builtin; const unsigned char *data; size_t size; };
int main(void) {
    void *h = dlopen("/usr/lib/libsandbox.1.dylib", RTLD_NOW); if (!h) { printf("no libsandbox\n"); return 1; }
    struct prof *(*comp)(const char *, void *, char **) = dlsym(h, "sandbox_compile_string"); printf("compiler %s\n", comp ? "found" : "missing");
    const char *names[] = {"is-plugin","is-installer","is-restricted","is-initproc","is-platform-binary","is-datavault-controller","is-apple-signed-executable","is-nvram-privileged","is-protoboxed","is-sandboxed","is-sandcastle-constrained","is-autoboxed","is-rsr-binary","is-adhoc-signed-binary","is-unsigned-binary","is-catalyst-binary","is-translated-binary","is-system-session-persona","sip-protected","sip-protected-device","sip-protected-filesystem","platform-binary",0};
    const char *kinds[] = {"process-attribute","system-attribute","file-attribute",0};
    for (int k = 0; kinds[k]; k++) {
        struct prof *base = NULL; 
        for (int i = 0; names[i]; i++) {
            char src[300], *err = NULL; snprintf(src, sizeof src, "(version 1)(allow default)(deny %s (%s %s))", k == 2 ? "file-write-data" : "signal", kinds[k], names[i]);
            struct prof *p = comp(src, NULL, &err); if (!p) { if (!i) printf("%s: %s\n", kinds[k], err ? err : "?"); continue; }
            printf("%s %s: size %zu, tests", kinds[k], names[i], p->size);
            // nodes are 8 bytes; a test node starts 00 KIND ARG(2) YES(2) NO(2) with small numbers
            for (size_t q = 8; q + 8 <= p->size; q += 2) { const unsigned char *d = p->data + q; unsigned y = d[4] | d[5] << 8, n = d[6] | d[7] << 8, a = d[2] | d[3] << 8; if (d[0] == 0 && d[1] > 20 && d[1] < 100 && a < 64 && y != n && y < 8 && n < 8) printf(" kind %d number %u;", d[1], a); }
            puts(""); if (!base) base = p;
        }
    }
    return 0;
}
