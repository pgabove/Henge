/* Puts files on a restored Mac's Data volume from the command line (host/apfs_add.h). For the lab.

     apfs_add DISK.img /Library/x.plist=local.plist ...        add (root:wheel 0644; "=" may be ":0600=")
     apfs_add -n DISK.img /Library/x.plist=local.plist ...     only say whether it would work
     apfs_add -r DISK.img                                      take an interrupted add back               */
#include "apfs_add.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef HV_APFS_TEST
#include <unistd.h>
static int die_at = -1;
static void step(int n) { if (n == die_at) _exit(9); }
#endif

int main(int argc, char **argv) {
    char why[300] = "";
    int dry = 0, i = 1, n = 0, r;
#ifdef HV_APFS_TEST
    if (getenv("APFS_DIE_AT")) die_at = atoi(getenv("APFS_DIE_AT")), hv_apfs_test_step = step;
#endif
    if (argc == 3 && strcmp(argv[1], "-r") == 0) {
        r = hv_apfs_recover(argv[2], why, sizeof why);
        printf(r ? "not put back: %s\n" : "in one piece\n", why);
        return r ? 1 : 0;
    }
    if (argc > 1 && strcmp(argv[1], "-n") == 0) dry = 1, i++;
    if (argc - i < 2 || argc - i - 1 > HV_APFS_FILES_MAX) {
        fprintf(stderr, "usage: apfs_add [-n] DISK.img /path/on/data[:mode]=file ... | -r DISK.img\n");
        return 2;
    }
    const char *disk = argv[i++];
    HvApfsFile f[HV_APFS_FILES_MAX];
    for (; i < argc; i++, n++) {
        char *eq = strchr(argv[i], '='), *colon;
        if (!eq) { fprintf(stderr, "%s: no =\n", argv[i]); return 2; }
        *eq = 0;
        f[n].mode = 0644;
        if ((colon = strrchr(argv[i], ':'))) *colon = 0, f[n].mode = (uint16_t)strtoul(colon + 1, NULL, 8);
        FILE *in = fopen(eq + 1, "rb");
        char *buf = malloc(HV_APFS_FILE_MAX + 1);
        if (!in || !buf) { perror(eq + 1); return 2; }
        f[n].path = argv[i];
        f[n].data = buf;
        f[n].len = fread(buf, 1, HV_APFS_FILE_MAX + 1, in);
        fclose(in);
    }
    r = (dry ? hv_apfs_check : hv_apfs_add)(disk, f, n, why, sizeof why);
    if (r) printf("nothing changed: %s\n", why);
    else {
        printf(dry ? "would work" : "done");
#ifdef HV_APFS_TEST
        printf(" (%d records, %d blocks written, %d new tree nodes, %d new map nodes)", hv_apfs_stats.records, hv_apfs_stats.blocks,
               hv_apfs_stats.fs_nodes, hv_apfs_stats.map_nodes);
#endif
        printf("\n");
    }
    for (int k = 0; k < n; k++) free((void *)(uintptr_t)f[k].data);
    return r ? 1 : 0;
}
