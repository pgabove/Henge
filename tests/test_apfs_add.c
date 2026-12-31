/* host/apfs_add.c, on disks made here from random numbers: a partition table, an APFS container and a Data
   volume whose tree of files is full or empty in every which way. After each add the tree is read back by
   the small reader below (which shares no code with the one under test) and held against the list of records
   it was made from. Also: a write that is cut short at every step, and disks that have to be refused.

     test_apfs_add [disks [first seed]]        the tests
     test_apfs_add --make DISK SEED            only make a disk, for apfsck or Apple's fsck_apfs         */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "apfs_add.h"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define BS 4096u
static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: %s: ", __FILE__, __LINE__, #cond); fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); failures++; } } while (0)

static uint64_t rng;
static uint32_t rnd(uint32_t n) { /* 0 .. n-1 */
    rng ^= rng << 13, rng ^= rng >> 7, rng ^= rng << 17;
    return n ? (uint32_t)((rng * 0x2545f4914f6cdd1dull >> 32) % n) : 0;
}
static uint32_t g16(const uint8_t *p) { return p[0] | (uint32_t)p[1] << 8; }
static uint32_t g32(const uint8_t *p) { return g16(p) | g16(p + 2) << 16; }
static uint64_t g64(const uint8_t *p) { return g32(p) | (uint64_t)g32(p + 4) << 32; }
static void p16(uint8_t *p, uint32_t v) { p[0] = (uint8_t)v, p[1] = (uint8_t)(v >> 8); }
static void p32(uint8_t *p, uint32_t v) { p16(p, v & 0xffff), p16(p + 2, v >> 16); }
static void p64(uint8_t *p, uint64_t v) { p32(p, (uint32_t)v), p32(p + 4, (uint32_t)(v >> 32)); }

static uint64_t sum(const uint8_t *b) {
    uint64_t a = 0, s = 0, m = 0xffffffffu;
    for (uint32_t i = 8; i < BS; i += 4) a = (a + g32(b + i)) % m, s = (s + a) % m;
    uint64_t lo = m - (a + s) % m;
    return (m - (a + lo) % m) << 32 | lo;
}
static uint32_t crc(uint32_t poly, const uint8_t *p, size_t n) {
    uint32_t c = ~0u;
    while (n--) {
        c ^= *p++;
        for (int k = 0; k < 8; k++) c = c & 1 ? c >> 1 ^ poly : c >> 1;
    }
    return c;
}
static uint32_t name_hash(const char *s, int fold) {
    uint8_t u[4 * 256] = {0};
    size_t n = strlen(s);
    for (size_t i = 0; i < n; i++) u[4 * i] = (uint8_t)(fold && s[i] >= 'A' && s[i] <= 'Z' ? s[i] + 32 : s[i]);
    return crc(0x82f63b78u, u, 4 * n) & 0x3fffff;
}

/* ---- the disk that is made ---- */

typedef struct { uint8_t k[300], v[3900]; uint32_t kl, vl; } R;
typedef struct { uint64_t id, parent; char name[200]; int dir; uint32_t kids; } F;

typedef struct {
    uint8_t *img;       /* the container */
    uint64_t blocks, size, base;
    uint32_t ss;        /* size of the partition table's sectors */
    R *r; int nr;       /* what is in the tree of files */
    F *f; int nf;
    uint64_t next_id, next_oid, files, dirs, links;
    uint32_t used;      /* blocks of the volume */
    uint64_t vol, xid;
    int fold;
} D;

static uint8_t *at(D *d, uint64_t b) { return d->img + b * BS; }
static void head(uint8_t *b, uint64_t oid, uint64_t xid, uint32_t type, uint32_t sub) {
    p64(b + 8, oid), p64(b + 16, xid), p32(b + 24, type), p32(b + 28, sub);
    p64(b, sum(b));
}
static uint8_t *bitmap;
static uint64_t take(D *d) { /* some free block, not always the next one */
    uint64_t b;
    do b = 200 + rnd(rnd(4) ? 3000 : (uint32_t)d->blocks - 200); while (b >= 32768 || bitmap[b / 8] >> (b % 8) & 1);
    bitmap[b / 8] |= (uint8_t)(1 << (b % 8));
    return b;
}

static int rcmp(const void *x, const void *y) {
    const R *a = x, *b = y;
    uint64_t i = g64(a->k) & ~0ull >> 4, j = g64(b->k) & ~0ull >> 4;
    if (i != j) return i < j ? -1 : 1;
    int t = a->k[7] >> 4, u = b->k[7] >> 4;
    if (t != u) return t - u;
    if (t == 9) {
        uint32_t h = g32(a->k + 8) >> 10, g = g32(b->k + 8) >> 10;
        return h != g ? (h < g ? -1 : 1) : strcmp((const char *)a->k + 12, (const char *)b->k + 12);
    }
    return t == 4 ? strcmp((const char *)a->k + 10, (const char *)b->k + 10) : 0;
}
static R *rec(D *d, uint64_t id, int type) {
    R *r = &d->r[d->nr++];
    memset(r, 0, sizeof *r);
    p64(r->k, (uint64_t)type << 60 | id);
    r->kl = 8;
    return r;
}
static void put_xattr(D *d, uint64_t id, const char *name, const void *data, uint32_t n, int flags) {
    R *r = rec(d, id, 4);
    p16(r->k + 8, (uint32_t)strlen(name) + 1);
    strcpy((char *)r->k + 10, name);
    r->kl = 10 + (uint32_t)strlen(name) + 1;
    p16(r->v, (uint32_t)flags), p16(r->v + 2, n);
    memcpy(r->v + 4, data, n);
    r->vl = 4 + n;
}
static void put_drec(D *d, uint64_t parent, const char *name, uint64_t id, int type) {
    R *r = rec(d, parent, 9);
    uint32_t n = (uint32_t)strlen(name) + 1;
    p32(r->k + 8, name_hash(name, d->fold) << 10 | n);
    memcpy(r->k + 12, name, n);
    r->kl = 12 + n;
    p64(r->v, id), p64(r->v + 8, 1700000000000000000ull + id), p16(r->v + 16, (uint32_t)type);
    r->vl = 18;
}
static R *put_inode(D *d, uint64_t id, uint64_t parent, const char *name, uint32_t mode, uint32_t kids) {
    R *r = rec(d, id, 3);
    uint32_t n = (uint32_t)strlen(name) + 1, pad = (n + 7) & ~7u;
    p64(r->v, parent), p64(r->v + 8, id);
    for (int i = 2; i < 6; i++) p64(r->v + 8 * i, 1700000000000000000ull + id * 10);
    p64(r->v + 48, 0x8000);
    p32(r->v + 56, kids), p32(r->v + 64, 1 + rnd(9));
    p16(r->v + 80, mode);
    p16(r->v + 92, 1), p16(r->v + 94, pad);
    r->v[96] = 4, r->v[97] = 2;
    p16(r->v + 98, n);
    memcpy(r->v + 100, name, n);
    r->vl = 100 + pad;
    return r;
}
static int dir_of(D *d, uint64_t id) {
    for (int i = 0; i < d->nf; i++) if (d->f[i].id == id) return i;
    return 0;
}
static uint64_t new_file(D *d, uint64_t parent, const char *name, int dir) {
    F *f = &d->f[d->nf++];
    d->next_id += rnd(5) ? 0 : rnd(40);
    *f = (F){d->next_id++, parent, "", dir, 0};
    strcpy(f->name, name);
    d->f[dir_of(d, parent)].kids++;
    return f->id;
}
static void random_name(char *s) {
    int n = 1 + (int)rnd(rnd(8) ? 24 : 160);
    for (int i = 0; i < n; i++) s[i] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._- "[rnd(66)];
    sprintf(s + n, "%u", rnd(1u << 30));
}

typedef struct { uint64_t oid, addr, xid; } M;
/* Lays sorted records out in a tree. fixed: an object map (16 byte keys and values, found by address).
   fill: how full a node gets, in percent; 0: each as it comes; -1 (fixed): all full but the first ones. */
static uint64_t lay(D *d, const R *r, int n, int fixed, int fill, M *map, int *nmap, uint64_t *root_oid, uint64_t root_addr) {
    int level = 0, nodes = 0, total = n;
    uint32_t maxk = 0, maxv = 0;
    R *cur = malloc((size_t)(n + 1) * sizeof *cur), *up = malloc((size_t)(n + 1) * sizeof *up);
    memcpy(cur, r, (size_t)n * sizeof *r);
    for (int i = 0; i < n; i++) maxk = r[i].kl > maxk ? r[i].kl : maxk, maxv = r[i].vl > maxv ? r[i].vl : maxv;
    for (;; level++) {
        int nu = 0, i = 0;
        for (;;) {
            /* How many go into this node? A root also holds the 40 byte footer. */
            uint32_t vl = level ? 8 : 16, cap = (BS - 56) / (16 + vl + 4);
            uint32_t bytes = 0;
            int k = 0, root = 0;
            int limit = (int)(BS - 56) * (fill < 0 ? 100 : fill ? fill : 55 + (int)rnd(46)) / 100;
            uint32_t fit = fill < 0 && i == 0 && n > 111 && n % (int)cap ? (uint32_t)n % cap : cap;
            for (;; k++) {
                if (i + k == n) break;
                uint32_t more = cur[i + k].kl + cur[i + k].vl, toc = fixed ? cap * 4 : ((uint32_t)k + 8) / 8 * 64;
                if (56 + toc + bytes + more > BS || (fixed && (uint32_t)k == fit)) break;
                if (k && (int)(toc + bytes + more) > limit) break;
                bytes += more;
            }
            if (i == 0 && k == n && 56 + 40 + (fixed ? cap * 4 : ((uint32_t)n + 7) / 8 * 64) + bytes <= BS) root = 1;
            uint64_t a = root && fixed ? root_addr : take(d), oid = fixed ? a : root ? *root_oid : d->next_oid++;
            uint64_t xid = d->xid - rnd(d->xid > 9 ? 5 : 1);
            if (fixed) xid = d->xid; /* a map's nodes are as new as what is in them */
            uint8_t *b = at(d, a);
            uint32_t end = BS - (root ? 40 : 0), toc = fixed ? cap * 4 : ((uint32_t)k + 7) / 8 * 64, ko = 0, vo = 0;
            memset(b, 0, BS);
            p16(b + 32, (uint32_t)root | (level ? 0 : 2) | (fixed ? 4 : 0));
            p16(b + 34, (uint32_t)level), p32(b + 36, (uint32_t)k), p16(b + 42, toc);
            for (int j = 0; j < k; j++) {
                const R *x = &cur[i + j];
                vo += x->vl;
                if (fixed) p16(b + 56 + 4 * j, ko), p16(b + 58 + 4 * j, vo);
                else p16(b + 56 + 8 * j, ko), p16(b + 58 + 8 * j, x->kl), p16(b + 60 + 8 * j, vo), p16(b + 62 + 8 * j, x->vl);
                memcpy(b + 56 + toc + ko, x->k, x->kl);
                memcpy(b + end - vo, x->v, x->vl);
                ko += x->kl;
            }
            p16(b + 44, ko), p16(b + 46, end - vo - 56 - toc - ko), p16(b + 48, 0xffff), p16(b + 52, 0xffff);
            nodes++, d->used++;
            if (root) {
                p32(b + end, fixed ? 0x10 : 0x40), p32(b + end + 4, BS);
                if (fixed) p32(b + end + 8, 16), p32(b + end + 12, 16);
                p32(b + end + 16, maxk), p32(b + end + 20, maxv);
                p64(b + end + 24, (uint64_t)total), p64(b + end + 32, (uint64_t)nodes);
            }
            head(b, oid, xid, (root ? 2 : 3) | (fixed ? 0x40000000u : 0), fixed ? 0xb : 0xe);
            if (map) map[(*nmap)++] = (M){oid, a, xid};
            if (root) { free(cur); free(up); return a; }
            up[nu] = cur[i];
            up[nu].vl = 8;
            p64(up[nu++].v, oid);
            if ((i += k) == n) break;
        }
        R *t = cur;
        cur = up, up = t, n = nu;
    }
}
static int mcmp(const void *a, const void *b) { uint64_t x = ((const M *)a)->oid, y = ((const M *)b)->oid; return x < y ? -1 : x > y; }

static void empty_tree(D *d, uint64_t a, uint64_t oid, uint32_t type, uint32_t sub, int fixed) {
    uint8_t *b = at(d, a);
    uint32_t toc = fixed ? (BS - 56) / 28 * 4 : 128;
    memset(b, 0, BS);
    p16(b + 32, 3 | (fixed ? 4 : 0)), p16(b + 42, toc), p16(b + 46, BS - 96 - toc), p16(b + 48, 0xffff), p16(b + 52, 0xffff);
    p32(b + BS - 40, fixed ? 0xc : 0x50), p32(b + BS - 36, BS);
    if (fixed) p32(b + BS - 32, 16), p32(b + BS - 28, 8), p32(b + BS - 24, 16), p32(b + BS - 20, 8);
    p64(b + BS - 8, 1);
    head(b, oid, d->xid, type, sub);
}

enum { BARE = 1, NO_LIBRARY = 2, NO_DAEMONS = 4, NO_PREFS = 8 };
/* Makes the disk for a seed and writes it. */
static void make(D *d, const char *path, uint64_t seed) {
    memset(d, 0, sizeof *d);
    rng = seed * 0x9e3779b97f4a7c15ull ^ 0x1234567;
    for (int i = 0; i < 20; i++) rnd(2);
    d->blocks = rnd(3) ? 9000 + rnd(9000) : 34000 + rnd(70000);
    d->ss = rnd(4) ? 512 : 4096;
    d->base = rnd(12) ? (40 + rnd(100)) * (uint64_t)4096 : 0; /* sometimes no partition table */
    d->size = d->base + d->blocks * BS + (d->base ? 100 * 4096 : 0);
    d->img = calloc(d->blocks, BS);
    d->fold = rnd(5) != 0;
    d->xid = 2 + rnd(1000);
    d->next_oid = 1030 + rnd(5000);
    d->next_id = 16;
    int want = rnd(4) == 0 ? 0 : (int)rnd(rnd(3) ? 400 : 4000), missing = 1 << rnd(6);
    d->f = calloc((size_t)want + 40, sizeof *d->f);
    d->r = calloc((size_t)want * 4 + 200, sizeof *d->r);
    bitmap = calloc(1, 32768 / 8 * 4);

    /* What is in it. */
    d->f[d->nf++] = (F){2, 1, "root", 1, 0};
    uint64_t lib = 0;
    if (!(missing & NO_LIBRARY)) lib = new_file(d, 2, "Library", 1);
    if (lib && !(missing & NO_DAEMONS)) new_file(d, lib, "LaunchDaemons", 1);
    int prefs = lib && !(missing & NO_PREFS);
    for (int i = 0; i < want; i++) {
        char name[200];
        random_name(name);
        F *p = &d->f[rnd((uint32_t)d->nf)];
        while (!p->dir) p = &d->f[rnd((uint32_t)d->nf)];
        if (prefs && i == want / 2) new_file(d, lib, "Preferences", 1), prefs = 0;
        new_file(d, p->id, name, rnd(6) == 0);
    }
    if (prefs) new_file(d, lib, "Preferences", 1);
    put_drec(d, 1, "root", 2, 4);
    put_drec(d, 1, "private-dir", 3, 4);
    put_inode(d, 3, 1, "private-dir", 040755, 0);
    int big = (int)rnd(4) * 10; /* percent of files with contents of some size */
    for (int i = 0; i < d->nf; i++) {
        F *f = &d->f[i];
        if (f->id != 2) put_drec(d, f->parent, f->name, f->id, f->dir ? 4 : 8);
        R *r = put_inode(d, f->id, f->parent, f->name, f->dir ? 040755 : 0100644, f->dir ? f->kids : 1);
        if (f->dir) { d->dirs += f->id != 2; continue; }
        d->files++;
        uint8_t x[3804];
        if ((int)rnd(100) < big) {
            uint32_t n = 1 + rnd(rnd(3) ? 300 : HV_APFS_FILE_MAX);
            p32(x, 0x636d7066), p32(x + 4, 3), p64(x + 8, n), x[16] = 0xff;
            for (uint32_t j = 0; j < n; j++) x[17 + j] = (uint8_t)rnd(256);
            p32(r->v + 68, 0x20), p64(r->v + 48, 0x48000), p64(r->v + 84, n);
            put_xattr(d, f->id, "com.apple.decmpfs", x, 17 + n, 2);
        }
        if (!rnd(12)) put_xattr(d, f->id, "org.test.note", x, rnd(200), 2);
    }
    qsort(d->r, (size_t)d->nr, sizeof *d->r, rcmp);

    /* Where things go: block 0, checkpoints 1..8, their data 9..60, the bitmaps' own bitmaps, the pool. */
    uint32_t chunks = (uint32_t)((d->blocks + 32767) / 32768), pool = 77, npool = (chunks + 1) * 3;
    for (uint32_t b = 0; b < pool + npool; b++) bitmap[b / 8] |= (uint8_t)(1 << (b % 8));
    uint64_t volomap = take(d), voltree = take(d), ext = take(d), snap = take(d), nxomap = take(d), nxtree = take(d), root_oid = d->next_oid++, vol_oid = 1026;
    d->vol = take(d);
    M *map = calloc((size_t)d->nr + 100, sizeof *map);
    int nmap = 0;
    lay(d, d->r, d->nr, 0, rnd(2) ? 0 : rnd(3) ? 100 : 60, map, &nmap, &root_oid, 0);
    qsort(map, (size_t)nmap, sizeof *map, mcmp);
    R *mr = calloc((size_t)nmap + 1, sizeof *mr);
    for (int i = 0; i < nmap; i++) {
        mr[i].kl = mr[i].vl = 16;
        p64(mr[i].k, map[i].oid), p64(mr[i].k + 8, map[i].xid), p32(mr[i].v + 4, BS), p64(mr[i].v + 8, map[i].addr);
    }
    lay(d, mr, nmap, 1, (int)rnd(3) * 50 - 50 ? (rnd(3) ? -1 : 100) : 0, NULL, NULL, NULL, voltree);
    uint8_t *b = at(d, volomap);
    p32(b + 40, 0x40000002), p32(b + 44, 0x40000002), p64(b + 48, voltree);
    head(b, volomap, d->xid, 0x4000000b, 0);
    empty_tree(d, ext, ext, 0x40000002, 0xf, 0);
    empty_tree(d, snap, snap, 0x40000002, 0x10, 0);
    d->used += 3;

    b = at(d, d->vol);
    p32(b + 32, 0x42535041), p64(b + 40, 2), p64(b + 56, d->fold ? 1 : 8), p64(b + 0x58, d->used);
    p16(b + 0x60, 5), p32(b + 0x68, 6), p16(b + 0x70, 1);
    p32(b + 0x74, 2), p32(b + 0x78, 0x40000002), p32(b + 0x7c, 0x40000002);
    p64(b + 128, volomap), p64(b + 136, root_oid), p64(b + 144, ext), p64(b + 152, snap);
    p64(b + 0xb0, d->next_id), p64(b + 0xb8, d->files), p64(b + 0xc0, d->dirs);
    p64(b + 0xe0, d->used), memset(b + 0xf0, 0x11, 16), p64(b + 0x100, 1700000000000000000ull), p64(b + 0x108, 1);
    strcpy((char *)b + 0x110, "test"), p64(b + 0x130, 1700000000000000000ull), p64(b + 0x138, 1);
    strcpy((char *)b + 0x2c0, "Data"), p32(b + 0x3c0, 3), p16(b + 0x3c4, 0x40);
    head(b, vol_oid, d->xid, 0xd, 0);

    R vr = {.kl = 16, .vl = 16};
    p64(vr.k, vol_oid), p64(vr.k + 8, d->xid), p32(vr.v + 4, BS), p64(vr.v + 8, d->vol);
    uint32_t keep = d->used;
    lay(d, &vr, 1, 1, 0, NULL, NULL, NULL, nxtree);
    d->used = keep;
    b = at(d, nxomap);
    p32(b + 32, 1), p32(b + 40, 0x40000002), p32(b + 44, 0x40000002), p64(b + 48, nxtree);
    head(b, nxomap, d->xid, 0x4000000b, 0);

    /* Free space: one bitmap a chunk; only the first chunk has one, the rest was never used. */
    uint64_t bm = pool, cib = pool + 1;
    memcpy(at(d, bm), bitmap, BS);
    uint64_t freeb = 0;
    b = at(d, cib);
    p32(b + 36, chunks);
    for (uint32_t i = 0; i < chunks; i++) {
        uint32_t n = d->blocks - i * 32768ull < 32768 ? (uint32_t)(d->blocks - i * 32768ull) : 32768, f = 0;
        for (uint32_t j = 0; j < n; j++) f += i ? 1 : !(bitmap[j / 8] >> (j % 8) & 1);
        uint8_t *e = b + 40 + 32 * i;
        p64(e, i ? 1 : d->xid), p64(e + 8, i * 32768ull), p32(e + 16, n), p32(e + 20, f), p64(e + 24, i ? 0 : bm);
        freeb += f;
    }
    head(b, cib, d->xid, 0x40000007, 0);
    at(d, 61)[0] = 3; /* of the pool, the bitmap and the list are in use */

    /* The checkpoint: a list and the superblock in the first ring, four objects in the second. */
    uint32_t idx = rnd(8), di = rnd(52);
    uint64_t obj[4];
    for (uint32_t i = 0; i < 4; i++) obj[i] = 9 + (di + i) % 52;
    b = at(d, obj[0]);
    p64(b + 32, 1), p32(b + 64, 1), p32(b + 108, BS - 112);
    head(b, 1025, d->xid, 0x80000011, 0);
    uint32_t limit = 1 + (uint32_t)((d->blocks - 1) / 4544); /* of the free queue's tree; these disks stay below 1 GB */
    if (limit == 2) limit = 3;
    b = at(d, obj[1]);
    p32(b + 32, BS), p32(b + 36, 32768), p32(b + 40, 126), p32(b + 44, 507);
    p64(b + 48, d->blocks), p64(b + 56, chunks), p32(b + 64, 1), p64(b + 72, freeb), p32(b + 80, 0x180), p32(b + 128, 0x188);
    p32(b + 148, 16), p64(b + 152, npool), p32(b + 160, 1), p32(b + 164, 16), p64(b + 168, 61), p64(b + 176, pool);
    p64(b + 208, 1028), p16(b + 224, 1), p64(b + 248, 1029), p16(b + 264, limit);
    p16(b + 320, 1), p16(b + 322, 15), p32(b + 324, 0x150), p32(b + 328, 0x158), p32(b + 332, 0x160);
    p64(b + 0x150, d->xid);
    p16(b + 0x160, 0xffff);
    for (uint32_t i = 1; i < 16; i++) p16(b + 0x160 + 2 * i, i == 15 ? 0xffff : i + 1);
    p64(b + 0x180, cib);
    head(b, 1024, d->xid, 0x80000005, 0);
    empty_tree(d, obj[2], 1028, 0x80000002, 9, 1);
    empty_tree(d, obj[3], 1029, 0x80000002, 9, 1);
    b = at(d, 1 + idx);
    static const uint32_t types[4] = {0x80000011, 0x80000005, 0x80000002, 0x80000002};
    static const uint32_t oids[4] = {1025, 1024, 1028, 1029};
    p32(b + 32, 1), p32(b + 36, 4);
    for (int i = 0; i < 4; i++) {
        uint8_t *e = b + 40 + 40 * i;
        p32(e, types[i]), p32(e + 4, i < 2 ? 0 : 9), p32(e + 8, BS), p64(e + 24, oids[i]), p64(e + 32, obj[i]);
    }
    head(b, 1 + idx, d->xid, 0x4000000c, 0);
    b = at(d, 1 + (idx + 1) % 8);
    p32(b + 32, 0x4253584e), p32(b + 36, BS), p64(b + 40, d->blocks), p64(b + 64, 2);
    for (int i = 0; i < 16; i++) b[72 + i] = (uint8_t)rnd(256);
    p64(b + 88, d->next_oid), p64(b + 96, d->xid + 1), p32(b + 104, 8), p32(b + 108, 52), p64(b + 112, 1), p64(b + 120, 9);
    p32(b + 128, (idx + 2) % 8), p32(b + 132, (di + 4) % 52), p32(b + 136, idx), p32(b + 140, 2), p32(b + 144, di), p32(b + 148, 4);
    p64(b + 152, 1024), p64(b + 160, nxomap), p64(b + 168, 1025), p32(b + 180, (uint32_t)((d->blocks * BS + (512u << 20) - 1) / (512u << 20))), p64(b + 184, vol_oid);
    p64(b + 0x520, d->blocks * BS < 128u << 20 ? ((uint64_t)limit << 32 | 4 << 16 | 1) : (8ull << 32 | 4 << 16 | 1));
    head(b, 1, d->xid, 0x80000001, 0);
    memcpy(at(d, 0), b, BS);
    if (d->xid > 1 && !rnd(3)) { /* not stopped cleanly: block 0 is older */
        b = at(d, 0);
        p64(b + 96, d->xid);
        head(b, 1, d->xid - 1, 0x80000001, 0);
    }

    /* On the host's disk. */
    int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0600);
    if (fd < 0 || ftruncate(fd, (off_t)d->size) != 0) { perror(path); exit(2); }
    if (d->base) {
        uint32_t ss = d->ss;
        uint8_t *g = calloc(1, d->base), *tab = g + 2 * ss, *h = g + ss;
        static const uint8_t isc[16] = {0x61, 0x69, 0x64, 0x69, 0, 0x67, 0xaa, 0x11, 0xaa, 0x11, 0, 0x30, 0x65, 0x43, 0xec, 0xac};
        static const uint8_t apfs[16] = {0xef, 0x57, 0x34, 0x7c, 0, 0, 0xaa, 0x11, 0xaa, 0x11, 0, 0x30, 0x65, 0x43, 0xec, 0xac};
        memcpy(tab, isc, 16), tab[16] = 1, p64(tab + 32, d->size / ss - 50), p64(tab + 40, d->size / ss - 41);
        memcpy(tab + 128, apfs, 16), tab[144] = 2, p64(tab + 160, d->base / ss), p64(tab + 168, (d->base + d->blocks * BS) / ss - 1);
        memcpy(h, "EFI PART", 8), p32(h + 8, 0x10000), p32(h + 12, 92), p64(h + 24, 1), p64(h + 32, d->size / ss - 1);
        p64(h + 40, 34), p64(h + 48, d->size / ss - 34), h[56] = 9, p64(h + 72, 2), p32(h + 80, 128), p32(h + 84, 128);
        p32(h + 88, ~crc(0xedb88320u, tab, 128 * 128));
        p32(h + 16, ~crc(0xedb88320u, h, 92));
        /* What macOS also wants to see: a protective MBR, and a second copy at the end. */
        uint32_t tn = (128 * 128 + ss - 1) / ss;
        uint64_t last = d->size / ss - 1;
        g[446 + 4] = 0xee, p32(g + 446 + 8, 1), p32(g + 446 + 12, last > 0xffffffffu ? 0xffffffffu : (uint32_t)last), g[510] = 0x55, g[511] = 0xaa;
        if (pwrite(fd, g, d->base, 0) != (ssize_t)d->base || pwrite(fd, tab, 128 * 128, (off_t)((last - tn) * ss)) != 128 * 128) exit(2);
        p64(h + 24, last), p64(h + 32, 1), p64(h + 72, last - tn), p32(h + 16, 0);
        p32(h + 16, ~crc(0xedb88320u, h, 92));
        if (pwrite(fd, h, ss, (off_t)(last * ss)) != (ssize_t)ss) exit(2);
        free(g);
    }
    for (uint64_t i = 0; i < d->blocks; i++) { /* sparse, as the app's disks are */
        static const uint8_t zero[BS];
        if (memcmp(at(d, i), zero, BS) != 0 && pwrite(fd, at(d, i), BS, (off_t)(d->base + i * BS)) != (ssize_t)BS) exit(2);
    }
    close(fd);
    free(map), free(mr), free(bitmap);
    bitmap = NULL;
}
static void drop(D *d) { free(d->img), free(d->r), free(d->f); }

/* ---- reading it back ---- */

static uint8_t *slurp(const char *path, size_t *n) {
    int fd = open(path, O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0) { perror(path); exit(2); }
    uint8_t *b = malloc((size_t)st.st_size);
    size_t at_ = 0;
    while (at_ < (size_t)st.st_size) {
        ssize_t r = pread(fd, b + at_, (size_t)st.st_size - at_, (off_t)at_);
        if (r <= 0) { perror(path); exit(2); }
        at_ += (size_t)r;
    }
    close(fd);
    *n = (size_t)st.st_size;
    return b;
}
static uint64_t look(const uint8_t *c, uint64_t node, uint64_t oid) { /* object map, one xid each */
    for (;;) {
        const uint8_t *b = c + node * BS, *hit = NULL;
        CHECK(g64(b) == sum(b), "map node");
        uint32_t end = BS - (b[32] & 1 ? 40 : 0), keys = 56 + g16(b + 42);
        for (uint32_t i = 0; i < g32(b + 36); i++) {
            const uint8_t *k = b + keys + g16(b + 56 + 4 * i), *v = b + end - g16(b + 58 + 4 * i);
            if (g64(k) > oid) break;
            if (!(b[32] & 2) || g64(k) == oid) hit = v;
        }
        if (!hit) return 0;
        if (b[32] & 2) return g64(hit + 8);
        node = g64(hit);
    }
}
static void collect(const uint8_t *c, uint64_t map, uint64_t oid, int level, R *out, int *n, int *nodes) {
    uint64_t a = look(c, map, oid);
    CHECK(a != 0, "node %llu not in the map", (unsigned long long)oid);
    if (!a) return;
    const uint8_t *b = c + a * BS;
    CHECK(g64(b) == sum(b) && g64(b + 8) == oid && (level < 0 || g16(b + 34) == (uint32_t)level), "node %llu", (unsigned long long)oid);
    ++*nodes;
    uint32_t end = BS - (b[32] & 1 ? 40 : 0), keys = 56 + g16(b + 42);
    for (uint32_t i = 0; i < g32(b + 36); i++) {
        const uint8_t *e = b + 56 + 8 * i, *v = b + end - g16(e + 4);
        if (!(b[32] & 2)) { collect(c, map, g64(v), (int)g16(b + 34) - 1, out, n, nodes); continue; }
        R *r = &out[(*n)++];
        memset(r, 0, sizeof *r);
        r->kl = g16(e + 2), r->vl = g16(e + 6);
        memcpy(r->k, b + keys + g16(e), r->kl);
        memcpy(r->v, v, r->vl);
    }
}

/* The disk after an add has the old records, the wanted files, and right totals. */
static void verify(D *d, const char *path, const HvApfsFile *f, int count, uint64_t seed) {
    size_t n;
    uint8_t *img = slurp(path, &n), *c = img + d->base, *sb = NULL;
    for (int i = 1; i < 9; i++) {
        uint8_t *b = c + i * BS;
        if (g32(b + 32) == 0x4253584e && g64(b) == sum(b) && (!sb || g64(b + 16) > g64(sb + 16))) sb = b;
    }
    uint8_t *v = c + look(c, g64(c + g64(sb + 160) * BS + 48), g64(sb + 184)) * BS;
    uint64_t map = g64(c + g64(v + 128) * BS + 48);
    CHECK(g64(v) == sum(v) && g64(v + 8) == 1026, "volume, seed %llu", (unsigned long long)seed);
    R *r = calloc((size_t)d->nr + 40 + 5 * (size_t)count + 100, sizeof *r);
    int got = 0, nodes = 0, extra = 0, j = 0;
    collect(c, map, g64(v + 136), -1, r, &got, &nodes);
    const uint8_t *foot = c + look(c, map, g64(v + 136)) * BS + BS - 40;
    CHECK(g64(foot + 24) == (uint64_t)got && g64(foot + 32) == (uint64_t)nodes, "totals, seed %llu", (unsigned long long)seed);
    uint64_t files = 0, dirs = 0, freeb = 0;
    for (int i = 0; i < got; i++) {
        CHECK(i == 0 || rcmp(&r[i - 1], &r[i]) < 0, "order, seed %llu record %d", (unsigned long long)seed, i);
        int type = r[i].k[7] >> 4;
        uint64_t id = g64(r[i].k) & ~0ull >> 4;
        if (type == 3) {
            uint32_t kids = 0;
            if ((g16(r[i].v + 80) & 0170000) == 040000) {
                for (int q = i + 1; q < got && (g64(r[q].k) & ~0ull >> 4) == id; q++) kids += r[q].k[7] >> 4 == 9;
                CHECK(kids == g32(r[i].v + 56), "folder %llu has %u, says %u, seed %llu", (unsigned long long)id, kids, g32(r[i].v + 56), (unsigned long long)seed);
                dirs += id >= 16;
            } else files++;
            CHECK(id < g64(v + 0xb0), "file number, seed %llu", (unsigned long long)seed);
        }
        if (j < d->nr && r[i].kl == d->r[j].kl && memcmp(r[i].k, d->r[j].k, r[i].kl) == 0) {
            uint8_t a[3900];
            memcpy(a, r[i].v, sizeof a);
            if (type == 3) memcpy(a + 24, d->r[j].v + 24, 16), memcpy(a + 56, d->r[j].v + 56, 4), memcpy(a + 64, d->r[j].v + 64, 4);
            CHECK(r[i].vl == d->r[j].vl && memcmp(a, d->r[j].v, r[i].vl) == 0, "an old record changed, seed %llu", (unsigned long long)seed);
            j++;
        } else extra++;
    }
    CHECK(j == d->nr && files == g64(v + 0xb8) && dirs == g64(v + 0xc0), "old records or totals, seed %llu", (unsigned long long)seed);
    CHECK(extra >= 2 * count, "new records, seed %llu", (unsigned long long)seed);
    for (int i = 0; i < count; i++) { /* by name, from the root */
        uint64_t id = 2;
        char p[600], *s = NULL;
        strcpy(p, f[i].path + 1);
        for (char *t = strtok_r(p, "/", &s); t; t = strtok_r(NULL, "/", &s)) {
            uint64_t next = 0;
            for (int q = 0; q < got; q++)
                if (g64(r[q].k) == (9ull << 60 | id) && (d->fold ? strcasecmp : strcmp)((char *)r[q].k + 12, t) == 0) next = g64(r[q].v);
            CHECK(next, "%s not found at %s, seed %llu", f[i].path, t, (unsigned long long)seed);
            id = next;
        }
        for (int q = 0; q < got; q++) {
            if (g64(r[q].k) == (3ull << 60 | id)) CHECK(g16(r[q].v + 80) == (0100000u | f[i].mode) && !g32(r[q].v + 72) && !g32(r[q].v + 76), "%s: mode or owner, seed %llu", f[i].path, (unsigned long long)seed);
            if (g64(r[q].k) == (4ull << 60 | id)) CHECK(r[q].vl == 21 + f[i].len && memcmp(r[q].v + 21, f[i].data, f[i].len) == 0, "%s: contents, seed %llu", f[i].path, (unsigned long long)seed);
        }
    }
    /* Every free block counted three times over. */
    const uint8_t *cib = c + 78 * BS, *bm = c + 77 * BS;
    for (uint32_t i = 0; i < g32(cib + 36); i++) freeb += g32(cib + 40 + 32 * i + 20);
    uint32_t f0 = 0, lim = d->blocks < 32768 ? (uint32_t)d->blocks : 32768;
    for (uint32_t i = 0; i < lim; i++) f0 += !(bm[i / 8] >> (i % 8) & 1);
    CHECK(f0 == g32(cib + 60) && g64(cib) == sum(cib), "free blocks, seed %llu", (unsigned long long)seed);
    for (int i = 9; i < 61; i++) if (g32(c + i * BS + 24) == 0x80000005) CHECK(g64(c + i * BS + 72) == freeb && g64(c + i * BS) == sum(c + i * BS), "free total, seed %llu", (unsigned long long)seed);
    free(r), free(img);
}

/* ---- the tests ---- */

static char dir[200], disk[260];
static int same(const uint8_t *a, size_t n) {
    size_t m;
    uint8_t *b = slurp(disk, &m);
    int r = m == n && memcmp(a, b, n) == 0;
    free(b);
    return r;
}
static void spill(const uint8_t *a, size_t n) { /* writes only what differs */
    static uint8_t b[1 << 16];
    int fd = open(disk, O_RDWR);
    if (fd < 0) { perror(disk); exit(2); }
    for (size_t i = 0; i < n; i += sizeof b) {
        size_t k = n - i < sizeof b ? n - i : sizeof b;
        if (pread(fd, b, k, (off_t)i) != (ssize_t)k || (memcmp(b, a + i, k) != 0 && pwrite(fd, a + i, k, (off_t)i) != (ssize_t)k)) { perror(disk); exit(2); }
    }
    close(fd);
}
static int die_at;
static void die(int step) { if (step == die_at) _exit(9); }

static uint8_t text[2][HV_APFS_FILE_MAX];
static HvApfsFile want[4];
static int wanted(void) { /* the two files the app adds, of random length */
    static const char *path[] = {"/Library/LaunchDaemons/com.idream.setup.plist", "/Library/Preferences/FeatureFlags/Domain/backboardd.plist"};
    for (int i = 0; i < 2; i++) {
        uint32_t n = 1 + rnd(rnd(6) ? (i ? 400 : 1500) : HV_APFS_FILE_MAX);
        for (uint32_t j = 0; j < n; j++) text[i][j] = (uint8_t)rnd(256);
        want[i] = (HvApfsFile){path[i], text[i], n, 0644};
    }
    return 2;
}

static void test_random(int disks, uint64_t first) {
    int splits = 0, maps = 0, steps = 0, fulls = 0;
    for (int s = 0; s < disks; s++) {
        uint64_t seed = first + (uint64_t)s;
        D d;
        char why[300];
        size_t n;
        make(&d, disk, seed);
        uint8_t *before = slurp(disk, &n);
        int count = wanted();
        CHECK(hv_apfs_check(disk, want, count, why, sizeof why) == 0, "seed %llu: %s", (unsigned long long)seed, why);
        CHECK(same(before, n), "a check wrote, seed %llu", (unsigned long long)seed);
        int r = hv_apfs_add(disk, want, count, why, sizeof why);
        CHECK(r == 0, "seed %llu: %s", (unsigned long long)seed, why);
        CHECK(!hv_apfs_undo_pending(disk), "undo file left, seed %llu", (unsigned long long)seed);
        if (r == 0) {
            splits += hv_apfs_stats.fs_nodes, maps += hv_apfs_stats.map_nodes;
            verify(&d, disk, want, count, seed);
            size_t m;
            uint8_t *after = slurp(disk, &m);
            CHECK(hv_apfs_add(disk, want, count, why, sizeof why) == 0 && same(after, m), "a second add is not nothing, seed %llu: %s", (unsigned long long)seed, why);
            want[0].len--;
            CHECK(hv_apfs_add(disk, want, count, why, sizeof why) != 0 && same(after, m), "another file under the same name, seed %llu", (unsigned long long)seed);
            want[0].len++;
            if (s % 10 == 5) { /* no room on the host, at every write */
                for (int k = 0;; k++) {
                    spill(before, n);
                    hv_apfs_test_fail = k;
                    int e = hv_apfs_add(disk, want, count, why, sizeof why), hit = hv_apfs_test_fail < 0;
                    hv_apfs_test_fail = -1;
                    if (!hit) { CHECK(e == 0, "no write failed, seed %llu: %s", (unsigned long long)seed, why); break; }
                    CHECK(e != 0 && same(before, n) && !hv_apfs_undo_pending(disk), "write %d failed, seed %llu", k, (unsigned long long)seed);
                    fulls++;
                }
            }
            if (s % 10 == 0) { /* cut short at every step, then taken back */
                for (die_at = 0;; die_at++) {
                    spill(before, n);
                    pid_t p = fork();
                    if (!p) { hv_apfs_test_step = die; _exit(hv_apfs_add(disk, want, count, why, sizeof why) ? 1 : 0); }
                    int st;
                    waitpid(p, &st, 0);
                    if (WIFEXITED(st) && WEXITSTATUS(st) == 0) break;
                    CHECK(WIFEXITED(st) && WEXITSTATUS(st) == 9, "step %d, seed %llu", die_at, (unsigned long long)seed);
                    if (hv_apfs_undo_pending(disk) && rnd(2)) { /* a block that was only half written */
                        char u[300];
                        snprintf(u, sizeof u, "%s.apfs-undo", disk);
                        size_t ul;
                        uint8_t *ub = slurp(u, &ul), junk[2048];
                        memset(junk, 0xa5, sizeof junk);
                        uint64_t off = g64(ub + 64 + rnd((uint32_t)g64(ub + 16)) * (8 + BS));
                        int fd = open(disk, O_RDWR);
                        if (pwrite(fd, junk, sizeof junk, (off_t)(off + 1024)) != (ssize_t)sizeof junk) exit(2);
                        close(fd);
                        free(ub);
                    }
                    if (rnd(3) == 0) { /* and the taking back is cut short, too */
                        int keep = die_at;
                        p = fork();
                        if (!p) { die_at = (int)rnd(8), hv_apfs_test_step = die; _exit(hv_apfs_recover(disk, why, sizeof why) ? 1 : 0); }
                        waitpid(p, &st, 0);
                        die_at = keep;
                    }
                    if (rnd(2)) CHECK(hv_apfs_recover(disk, why, sizeof why) == 0 && same(before, n), "not taken back at step %d, seed %llu: %s", die_at, (unsigned long long)seed, why);
                    else CHECK(hv_apfs_add(disk, want, count, why, sizeof why) == 0, "no second try at step %d, seed %llu: %s", die_at, (unsigned long long)seed, why);
                    CHECK(!hv_apfs_undo_pending(disk), "undo file left at step %d, seed %llu", die_at, (unsigned long long)seed);
                    steps++;
                }
                verify(&d, disk, want, count, seed);
            }
            free(after);
        }
        free(before);
        drop(&d);
    }
    printf("%d random disks: %d new tree nodes, %d new map nodes, %d interrupted and %d failed writes taken back\n", disks, splits, maps, steps, fulls);
}

/* Many files in new and old folders, several times over on the same disk, so that its tree keeps growing. */
static void test_many(int disks, uint64_t first) {
    static const char *folder[] = {"/Library/LaunchDaemons", "/library/preferences", "/usr/local/bin", "/a/b/c/d/e/f/g", "/Library/a folder/with a name that is quite a bit longer than most"};
    static uint8_t data[HV_APFS_FILES_MAX * 4][HV_APFS_FILE_MAX];
    static char path[HV_APFS_FILES_MAX * 4][400];
    static HvApfsFile f[HV_APFS_FILES_MAX * 4];
    int files = 0, splits = 0, maps = 0;
    for (int s = 0; s < disks; s++) {
        D d;
        char why[300];
        make(&d, disk, first + (uint64_t)s);
        int n = 0;
        for (int round = 0; round < 4; round++) {
            int add = 1 + (int)rnd(HV_APFS_FILES_MAX);
            for (int i = n; i < n + add; i++) {
                char name[200];
                random_name(name);
                const char *in = folder[rnd(5)];
                if (!d.fold && in[1] == 'l') in = folder[0];
                snprintf(path[i], sizeof path[i], "%s/x%s", in, name);
                uint32_t len = rnd(5) ? rnd(rnd(3) ? 600 : HV_APFS_FILE_MAX + 1) : 0;
                for (uint32_t j = 0; j < len; j++) data[i][j] = (uint8_t)rnd(256);
                f[i] = (HvApfsFile){path[i], data[i], len, rnd(2) ? 0644 : 0755};
            }
            CHECK(hv_apfs_add(disk, f + n, add, why, sizeof why) == 0, "many, seed %llu: %s", (unsigned long long)(first + (uint64_t)s), why);
            splits += hv_apfs_stats.fs_nodes, maps += hv_apfs_stats.map_nodes;
            n += add;
            verify(&d, disk, f, n, first + (uint64_t)s);
        }
        files += n;
        drop(&d);
    }
    printf("%d disks, %d files: %d new tree nodes, %d new map nodes\n", disks, files, splits, maps);
}

static void reseal(uint8_t *b) { p64(b, sum(b)); }

/* The first 128 MB have no free block: a new node has to go into the next part of the disk. Where that part
   was never used either (no bitmap yet), the add is refused. */
static void test_full_chunk(void) {
    for (int t = 0; t < 2; t++) {
        D d;
        char why[300] = "";
        size_t n;
        uint64_t seed = 9000;
        do seed++, make(&d, disk, seed); while ((d.blocks < 33000 || d.nr < 1000) && (drop(&d), 1));
        uint8_t *img = slurp(disk, &n), *c = img + d.base, *cib = c + 78 * BS, *sm = NULL;
        for (int i = 9; i < 61; i++) if (g32(c + i * BS + 24) == 0x80000005) sm = c + i * BS;
        p64(sm + 72, g64(sm + 72) - g32(cib + 60)), reseal(sm);
        memset(c + 77 * BS, 0xff, BS), p32(cib + 60, 0);
        if (t == 0) p64(cib + 96, 79); /* an empty bitmap for the second part */
        reseal(cib);
        spill(img, n);
        wanted();
        want[0].len = want[1].len = HV_APFS_FILE_MAX; /* no leaf has room for both of these */
        int r = hv_apfs_add(disk, want, 2, why, sizeof why);
        CHECK((r != 0) == t, "full first part, %d: %s", t, why);
        if (t) CHECK(same(img, n), "full disk changed");
        else {
            size_t m;
            uint8_t *a = slurp(disk, &m), *bm = a + d.base + 79 * BS;
            CHECK((bm[0] & 1) && hv_apfs_stats.fs_nodes > 0, "no block from the second part");
            free(a);
            verify(&d, disk, want, 2, seed);
        }
        free(img), drop(&d);
    }
}
/* Each of these has to be refused with the disk left alone. */
static void test_refusals(void) {
    static const char *what[] = {"encrypted", "snapshot", "unknown feature", "unknown container feature", "fusion", "wrong sum in the root", "wrong sum in the volume",
                                 "two Data volumes", "no Data volume", "a link in the way", "a file in the way", "free count", "dir stats", "torn checkpoint list", "sealed", "full disk", "reaper busy", "revert"};
    for (int t = 0; t < (int)(sizeof what / sizeof *what); t++) {
        D d;
        char why[300] = "";
        size_t n, m;
        uint64_t seed = 70 + (uint64_t)t;
        do { seed += 100; make(&d, disk, seed); } while ((dir_of(&d, 17) == 0 || d.nf < 20) && (drop(&d), 1));
        uint8_t *img = slurp(disk, &n), *c = img + d.base, *sb = NULL, *v = c + d.vol * BS, *sm = NULL, *reap = NULL;
        for (int i = 1; i < 9; i++) if (g32(c + i * BS + 32) == 0x4253584e) sb = c + i * BS;
        for (int i = 9; i < 61; i++) {
            if (g32(c + i * BS + 24) == 0x80000005) sm = c + i * BS;
            if (g32(c + i * BS + 24) == 0x80000011) reap = c + i * BS;
        }
        int count = wanted();
        uint64_t map = g64(c + g64(v + 128) * BS + 48), root = look(c, map, g64(v + 136));
        switch (t) {
        case 0: p64(v + 0x108, 0), reseal(v); break;
        case 1: p64(v + 0xd8, 1), reseal(v); break;
        case 2: p64(v + 56, g64(v + 56) | 0x4000), reseal(v); break;
        case 3: p64(sb + 64, 0x402), reseal(sb); break;
        case 4: p64(sb + 64, 0x102), reseal(sb); break;
        case 5: c[root * BS + 700] ^= 1; break;
        case 6: v[720] ^= 1; break;
        case 7: { /* a second volume that is the same one */
            uint8_t *tree = c + g64(c + g64(sb + 160) * BS + 48) * BS;
            uint8_t *nv = c + (d.blocks - 1) * BS;
            memcpy(nv, v, BS), p64(nv + 8, 1027), reseal(nv);
            p32(tree + 36, 2), p16(tree + 60, 16), p16(tree + 62, 32);
            memcpy(tree + 56 + 448 + 16, tree + 56 + 448, 16), p64(tree + 56 + 448 + 16, 1027);
            memcpy(tree + BS - 72, tree + BS - 56, 16), p64(tree + BS - 64, d.blocks - 1);
            p16(tree + 44, 32), p16(tree + 46, g16(tree + 46) - 32), p64(tree + BS - 16, 2);
            reseal(tree), p64(sb + 192, 1027), reseal(sb);
            break;
        }
        case 8: p16(v + 0x3c4, 0), reseal(v); break;
        case 9: case 10: { /* /Library is something else */
            for (uint64_t a = 0; a < d.blocks; a++) {
                uint8_t *b = c + a * BS;
                if (g32(b + 28) != 0xe || !(b[32] & 2)) continue;
                for (uint32_t i = 0; i < g32(b + 36); i++) {
                    uint8_t *e = b + 56 + 8 * i, *k = b + 56 + g16(b + 42) + g16(e), *val = b + BS - (b[32] & 1 ? 40 : 0) - g16(e + 4);
                    if (g64(k) == (9ull << 60 | 2) && strcmp((char *)k + 12, "Library") == 0) p16(val + 16, t == 9 ? 10 : 8), reseal(b);
                }
            }
            break;
        }
        case 11: p64(sm + 72, g64(sm + 72) - 1), reseal(sm); break;
        case 12:
            for (uint64_t a = 0; a < d.blocks; a++) {
                uint8_t *b = c + a * BS;
                if (g32(b + 28) != 0xe || !(b[32] & 2)) continue;
                for (uint32_t i = 0; i < g32(b + 36); i++) {
                    uint8_t *e = b + 56 + 8 * i, *k = b + 56 + g16(b + 42) + g16(e), *val = b + BS - (b[32] & 1 ? 40 : 0) - g16(e + 4);
                    if (k[7] >> 4 == 3 && (g16(val + 80) & 0170000) == 040000) p64(val + 48, g64(val + 48) | 2), reseal(b);
                }
            }
            break;
        case 13: for (int i = 1; i < 9; i++) if (g32(c + i * BS + 24) == 0x4000000c) c[i * BS + 60] ^= 4; break;
        case 14: p64(v + 0x400, 77), reseal(v); break;
        case 15: p64(sm + 72, 1000), reseal(sm); break;
        case 16: p64(reap + 48, 5), p64(reap + 80, 1026), reseal(reap); break;
        case 17: p64(v + 0xa0, 3), reseal(v); break;
        }
        spill(img, n);
        /* A disk that is so full that nothing can be split shows only where a split is needed. */
        int r = hv_apfs_add(disk, want, count, why, sizeof why);
        CHECK(r != 0 && why[0], "%s was not refused", what[t]);
        uint8_t *after = slurp(disk, &m);
        CHECK(m == n && memcmp(img, after, n) == 0, "%s: the disk changed", what[t]);
        CHECK(!hv_apfs_undo_pending(disk), "%s: undo file left", what[t]);
        printf("  refused: %-26s %s\n", what[t], why);
        free(after), free(img), drop(&d);
    }
    /* Paths and sizes. */
    D d;
    char why[300];
    size_t n;
    make(&d, disk, 5);
    uint8_t *before = slurp(disk, &n);
    static uint8_t big[HV_APFS_FILE_MAX + 1];
    const HvApfsFile bad[] = {{"Library/x", "a", 1, 0644}, {"/", "a", 1, 0644}, {"/a//b", "a", 1, 0644}, {"/a/../b", "a", 1, 0644}, {"/a/", "a", 1, 0644},
                              {"/caf\xc3\xa9", "a", 1, 0644}, {"/a", big, sizeof big, 0644}, {"/a", NULL, 1, 0644}, {NULL, "a", 1, 0644}, {"/a", "a", 1, 0100644}};
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) CHECK(hv_apfs_add(disk, &bad[i], 1, why, sizeof why) != 0 && same(before, n), "bad path %zu", i);
    HvApfsFile twice[2] = {{"/x/y", "a", 1, 0644}, {"/x/Y", "b", 1, 0644}};
    CHECK((hv_apfs_add(disk, twice, 2, why, sizeof why) != 0) == d.fold, "the same name twice: %s", why);
    CHECK(hv_apfs_add("/nonexistent/disk", bad, 1, why, sizeof why) != 0, "no disk");
    free(before), drop(&d);
}

/* Odd bytes anywhere, with sums made right again: no crash, and a refusal leaves everything alone. */
static void test_noise(int rounds, uint64_t first) {
    int refused = 0;
    for (int s = 0; s < rounds; s++) {
        D d;
        char why[300];
        size_t n;
        make(&d, disk, first + (uint64_t)s % 7 * 13);
        rng = first * 77 + (uint64_t)s * 0x9e3779b97f4a7c15ull + 1;
        uint8_t *img = slurp(disk, &n), *c = img + d.base;
        for (int k = 1 + (int)rnd(3); k > 0; k--) {
            uint8_t *b;
            do b = c + rnd((uint32_t)(d.blocks < 3300 ? d.blocks : 3300)) * BS; while (g64(b) == 0);
            uint32_t off = rnd(3) ? 32 + rnd(100) : 32 + rnd(BS - 32);
            if (rnd(2)) b[off] = (uint8_t)rnd(256);
            else b[off] ^= (uint8_t)(1 << rnd(8));
            if (rnd(10)) reseal(b);
        }
        spill(img, n);
        int count = wanted();
        if (hv_apfs_add(disk, want, count, why, sizeof why) != 0) { refused++; CHECK(same(img, n), "noise %d: refused, but the disk changed", s); }
        CHECK(!hv_apfs_undo_pending(disk), "noise %d: undo file left", s);
        free(img), drop(&d);
    }
    printf("%d disks with noise: %d refused\n", rounds, refused);
}

/* What a cut short add leaves, on a disk made from this seed; the disk as it was before. */
static uint8_t *cut_short(D *d, uint64_t seed, int step, size_t *n) {
    char why[300];
    make(d, disk, seed);
    int count = wanted();
    uint8_t *before = slurp(disk, n);
    pid_t p = fork();
    if (!p) { die_at = step, hv_apfs_test_step = die; _exit(hv_apfs_add(disk, want, count, why, sizeof why) ? 1 : 0); }
    waitpid(p, NULL, 0);
    CHECK(hv_apfs_undo_pending(disk) && !same(before, *n), "nothing was cut short at step %d", step);
    return before;
}

static void test_undo_later(void) {
    /* The disk was made bigger before the Mac's first start: the half done change is taken back all the same. */
    D d;
    char why[300];
    size_t n;
    uint8_t *before = cut_short(&d, 1234, 6, &n);
    if (truncate(disk, (off_t)n * 2) != 0) exit(2);
    CHECK(hv_apfs_recover(disk, why, sizeof why) == 0 && !hv_apfs_undo_pending(disk), "a bigger disk was not put back: %s", why);
    if (truncate(disk, (off_t)n) != 0) exit(2);
    CHECK(same(before, n), "a bigger disk was not put back");
    free(before), drop(&d);
    /* The Mac has run since (there is a newer checkpoint): what it wrote stays, down to the last byte. */
    before = cut_short(&d, 1234, 6, &n);
    uint8_t *img = slurp(disk, &n), *c = img + d.base, *sb = NULL, *other = NULL;
    for (int i = 1; i < 9; i++) {
        uint8_t *b = c + i * BS;
        if (g32(b + 32) == 0x4253584e && (!sb || g64(b + 16) > g64(sb + 16))) sb = b;
    }
    for (int i = 1; i < 9; i++) if (c + i * BS != sb && g32(c + i * BS + 24) != 0x4000000c) other = c + i * BS;
    if (!sb || !other) exit(2);
    memcpy(other, sb, BS);
    p64(other + 16, g64(sb + 16) + 1), p64(other + 96, g64(sb + 96) + 1), reseal(other);
    spill(img, n);
    CHECK(hv_apfs_recover(disk, why, sizeof why) == 0 && same(img, n) && !hv_apfs_undo_pending(disk), "a Mac that has run since was rolled back: %s", why);
    free(before), free(img), drop(&d);
}

static void test_undo_guard(void) {
    /* An undo file that belongs to an older state of the disk, or to another disk, must not be used. */
    D d;
    char why[300], u[300];
    size_t n, ul;
    make(&d, disk, 1234);
    int count = wanted();
    snprintf(u, sizeof u, "%s.apfs-undo", disk);
    pid_t p = fork();
    if (!p) { die_at = 6, hv_apfs_test_step = die; _exit(hv_apfs_add(disk, want, count, why, sizeof why) ? 1 : 0); }
    waitpid(p, NULL, 0);
    CHECK(hv_apfs_undo_pending(disk), "no undo file");
    CHECK(hv_apfs_check(disk, want, count, why, sizeof why) != 0, "a half written disk passed");
    uint8_t *ub = slurp(u, &ul);
    drop(&d);
    make(&d, disk, 4321); /* a new disk in its place */
    uint8_t *img = slurp(disk, &n);
    CHECK(hv_apfs_recover(disk, why, sizeof why) == 0 && same(img, n) && !hv_apfs_undo_pending(disk), "another disk's undo file was used: %s", why);
    ub[80] ^= 1; /* a damaged one is reported */
    int fd = open(u, O_RDWR | O_CREAT | O_TRUNC, 0600);
    if (write(fd, ub, ul) != (ssize_t)ul) exit(2);
    close(fd);
    CHECK(hv_apfs_recover(disk, why, sizeof why) != 0 && same(img, n), "a damaged undo file was used");
    CHECK(hv_apfs_add(disk, want, count, why, sizeof why) != 0 && same(img, n), "an add went ahead over a damaged undo file");
    unlink(u);
    /* A half made undo file goes, and nothing else happens: the disk was not touched yet. */
    snprintf(u, sizeof u, "%s.apfs-undo.tmp", disk);
    fd = open(u, O_RDWR | O_CREAT | O_TRUNC, 0600);
    if (write(fd, ub, ul / 2) != (ssize_t)(ul / 2)) exit(2);
    close(fd);
    CHECK(!hv_apfs_undo_pending(disk) && hv_apfs_recover(disk, why, sizeof why) == 0 && same(img, n) && access(u, F_OK) != 0, "a half made undo file: %s", why);
    free(ub), free(img), drop(&d);
}

int main(int argc, char **argv) {
    if (argc == 4 && strcmp(argv[1], "--make") == 0) {
        D d;
        make(&d, argv[2], strtoull(argv[3], NULL, 10));
        printf("%d files and folders, %d records, %llu blocks, sectors of %u\n", d.nf, d.nr, (unsigned long long)d.blocks, d.base ? d.ss : 0);
        drop(&d);
        return 0;
    }
    int disks = argc > 1 ? atoi(argv[1]) : 25;
    uint64_t first = argc > 2 ? strtoull(argv[2], NULL, 10) : 1;
    const char *tmp = getenv("TMPDIR");
    snprintf(dir, sizeof dir, "%s/apfsaddXXXXXX", tmp && *tmp ? tmp : "/tmp");
    if (!mkdtemp(dir)) { perror(dir); return 2; }
    snprintf(disk, sizeof disk, "%s/disk.img", dir);
    test_random(disks, first);
    test_many(disks / 4 + 1, first + 500);
    test_refusals();
    test_full_chunk();
    test_undo_later();
    test_undo_guard();
    test_noise(disks * 2, first);
    unlink(disk);
    rmdir(dir);
    if (failures) { fprintf(stderr, "%d failed\n", failures); return 1; }
    printf("apfs_add: all good\n");
    return 0;
}
