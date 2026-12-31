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
    const char *t[] = {"(signing-identifier \"zz.zz\")","(target-signing-identifier \"zz.zz\")","(target signing-identifier \"zz.zz\")","(entitlement-is-present \"zz.zz\")","(require-entitlement \"zz.zz\")","(target-entitlement-is-present \"zz.zz\")","(target self)","(entitlement-is-bool-true \"zz.zz\")","(ancestor-signing-identifier \"zz.zz\")",0};
    for (int i = 0; t[i]; i++) { char src[300], *err = NULL; snprintf(src, sizeof src, "(version 1)(allow default)(deny signal %s)", t[i]); struct prof *p = comp(src, NULL, &err);
        printf("%s:", t[i]); if (!p) { printf(" %.80s\n", err ? err : "?"); continue; }
        for (size_t q = 8; q + 8 <= p->size; q += 2) { const unsigned char *d = p->data + q; unsigned y = d[4] | d[5] << 8, n = d[6] | d[7] << 8, a = d[2] | d[3] << 8; if (d[0] == 0 && d[1] > 5 && d[1] < 120 && a < 64 && y != n && y < 8 && n < 8) printf(" kind %d;", d[1]); } puts(""); }
    return 0;
}
