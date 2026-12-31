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
    for (unsigned i = 0; i < _dyld_image_count(); i++) {
        if (!strstr(_dyld_get_image_name(i), "libsandbox.1")) continue;
        unsigned long n = 0; const char *s = (const char *)getsectiondata((void *)_dyld_get_image_header(i), "__TEXT", "__cstring", &n), *e = s + n;
        printf("text %lu bytes\n", n);
        for (; s < e; s += strlen(s) + 1) {
            size_t l = strlen(s); if (l < 4 || l > 60 || strchr(s, ' ') || strchr(s, '%')) continue;
            if (strncmp(s, "is-", 3) && !strstr(s, "approval") && !strstr(s, "attribute") && !strstr(s, "platform") && !strstr(s, "csr") && !strstr(s, "sip") && !strstr(s, "tcc")) continue;
            if (!comp) { puts(s); continue; }
            const char *forms[] = {"(version 1)(allow default)(deny signal (process-attribute %s))", "(version 1)(allow default)(deny signal (system-attribute %s))"};
            for (int k = 0; k < 2; k++) {
                char src[300], *err = NULL; snprintf(src, sizeof src, forms[k], s); struct prof *p = comp(src, NULL, &err);
                if (!p) { if (k == 1 && strncmp(s, "is-", 3)) printf("  word %s\n", s); continue; }
                printf("  %s %s:", k ? "system-attribute" : "process-attribute", s);
                for (size_t q = p->size & 7; q + 8 <= p->size; q += 8) if (p->data[q] == 0 && (p->data[q+1] == 43 || p->data[q+1] == 49 || p->data[q+1] == 42 || p->data[q+1] == 44) && p->data[q+3] == 0 && p->data[q+2] < 40) { printf(" kind %d number %d", p->data[q+1], p->data[q+2]); break; }
                puts("");
            }
        }
    }
    return 0;
}
