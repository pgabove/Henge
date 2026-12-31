/* host/apfs_add.c: see apfs_add.h. The structures are those of Apple's "Apple File System Reference";
   offsets are written out here because every field is read from an image that may hold anything. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif
#include "apfs_add.h"

#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define BS 4096u /* the only block size Apple's formatter makes for a disk of this kind; anything else is refused */

/* Object types (low half of o_type) and storage flags. */
#define OT_NXSB 0x80000001u
#define OT_CHECKPOINT_MAP 0x4000000cu
#define OT_SPACEMAN 0x80000005u
#define OT_REAPER 0x80000011u
#define OT_REAP_LIST 0x80000012u
#define OT_CIB 0x40000007u
#define OT_OMAP 0x4000000bu
#define OT_FS 0x0000000du
#define OT_BTREE 0x2u
#define OT_BTREE_NODE 0x3u
#define OT_PHYSICAL 0x40000000u
#define SUB_OMAP 0xbu
#define SUB_FSTREE 0xeu

/* B-tree node flags. */
#define BTN_ROOT 1u
#define BTN_LEAF 2u
#define BTN_FIXED 4u
#define NODE_DATA 56u /* where a node's table of contents starts */
#define FOOTER 40u    /* btree_info_t at the end of a root */
#define MAX_DEPTH 12

/* File system records: the type is the top four bits of a key's first eight bytes. */
enum { REC_INODE = 3, REC_XATTR = 4, REC_SIBLING = 5, REC_FEXT = 8, REC_DREC = 9, REC_FILE_INFO = 13 };
#define ID_MASK 0x0fffffffffffffffull
#define FSKEY(id, type) ((uint64_t)(type) << 60 | (id))
#define KEY_MAX 1100

/* Inode bits. */
#define INO_DIR_STATS 0x6u /* MAINTAIN_DIR_STATS | DIR_STATS_ORIGIN */
#define INO_NO_RSRC 0x8000u
#define INO_HAS_USIZE 0x40000u
#define BSD_COMPRESSED 0x20u
#define BSD_FIRMLINK 0x00800000u
#define BSD_DATALESS 0x40000000u
#define DT_DIR_ 4
#define DT_REG_ 8

#define DECMPFS "com.apple.decmpfs"
#define DECMPFS_MAGIC 0x636d7066u

/* ---- small things ---- */

static uint16_t g16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t g32(const uint8_t *p) { return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24; }
static uint64_t g64(const uint8_t *p) { return g32(p) | (uint64_t)g32(p + 4) << 32; }
static void p16(uint8_t *p, uint32_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); }
static void p32(uint8_t *p, uint32_t v) { p16(p, v); p16(p + 2, v >> 16); }
static void p64(uint8_t *p, uint64_t v) { p32(p, (uint32_t)v); p32(p + 4, (uint32_t)(v >> 32)); }

/* Fletcher-64 the way APFS stores it: over everything after the checksum's own eight bytes. */
static uint64_t fletcher(const uint8_t *b, size_t len) {
    uint64_t a = 0, s = 0;
    for (size_t i = 8; i + 4 <= len;) {
        size_t end = len - i > BS ? i + BS : len; /* no overflow within 1024 words */
        for (; i + 4 <= end; i += 4) a += g32(b + i), s += a;
        a %= 0xffffffffu, s %= 0xffffffffu;
    }
    uint64_t lo = 0xffffffffu - (a + s) % 0xffffffffu, hi = 0xffffffffu - (a + lo) % 0xffffffffu;
    return hi << 32 | lo;
}
static int sum_ok(const uint8_t *b, size_t len) { return g64(b) == fletcher(b, len); }
static void seal(uint8_t *b) { p64(b, fletcher(b, BS)); }

static uint32_t crc32_ieee(const uint8_t *p, size_t n) {
    uint32_t c = ~0u;
    while (n--) {
        c ^= *p++;
        for (int k = 0; k < 8; k++) c = c >> 1 ^ (0xedb88320u & (0u - (c & 1)));
    }
    return ~c;
}

static int lower(int ch) { return ch >= 'A' && ch <= 'Z' ? ch + 32 : ch; }

/* A folder entry's name hash: CRC-32C, not inverted at the end, over the name's UTF-32LE characters,
   22 bits of it. An ASCII name is its own normalised form. */
static uint32_t name_hash(const char *s, int fold) {
    uint32_t c = ~0u;
    for (; *s; s++) {
        uint8_t u[4] = {(uint8_t)(fold ? lower(*s) : *s), 0, 0, 0};
        for (int i = 0; i < 4; i++) {
            c ^= u[i];
            for (int k = 0; k < 8; k++) c = c >> 1 ^ (0x82f63b78u & (0u - (c & 1)));
        }
    }
    return c & 0x3fffff;
}

/* ---- the disk, and what will change on it ---- */

typedef struct {
    uint64_t addr;      /* container block */
    uint8_t *old, *cur; /* BS bytes each, one allocation */
    int fresh;          /* was a free block before */
} Block;

typedef struct { uint64_t oid, xid, addr; } Mapping;
typedef struct { Mapping *e; size_t n, cap; } Omap;

enum { OLD, NEW }; /* which disk a reader sees: as it is, or with the changes */
enum { T_OMAP, T_FS };

typedef struct {
    int kind;
    uint64_t root;     /* where the root is */
    uint64_t root_oid; /* what it is called (T_FS), the same as root for T_OMAP */
    Omap *om;          /* T_FS: finds the nodes */
} Tree;

typedef struct {
    uint64_t sb_addr, xid;
    uint8_t sb[BS];
    uint64_t sm_addr;
    uint8_t *sm;       /* the space manager */
    uint32_t sm_size, sm_ring; /* its size; how many blocks lie before the ring of checkpoint data wraps */
    uint64_t vol_addr, vol_oid, vol_xid;
    uint8_t vol[BS];
    int fold;          /* names ignore case */
    Tree omap, fs;
    Omap map;
} State; /* everything found from the superblock down, for one view of the disk */

typedef struct { uint8_t *k, *v; uint32_t kl, vl; } Rec;
typedef struct { uint64_t ino; uint32_t add, seen, had; } Parent;

typedef struct {
    int fd;
    uint64_t base, nblocks, size; /* the container: where it starts, its blocks; the file's size */
    uint8_t uuid[16];
    uint64_t desc_base, data_base;
    uint32_t desc_n, data_n;
    Block *blk;
    int nblk, capblk;
    State st;
    uint64_t now;
    Rec ins[HV_APFS_FILES_MAX * 24];
    int nins;
    Parent par[HV_APFS_FILES_MAX * 8];
    int npar;
    uint64_t files_new, dirs_new, next_id;
    uint32_t allocated; /* blocks taken */
    int fs_nodes, omap_nodes;
    Mapping added[256];
    int nadded;
    char *why;
    size_t why_len;
} Ctx;

#ifdef HV_APFS_TEST
void (*hv_apfs_test_step)(int step);
HvApfsStats hv_apfs_stats;
int hv_apfs_test_fail = -1;
static int test_step;
#define STEP() do { if (hv_apfs_test_step) hv_apfs_test_step(test_step++); } while (0)
#else
#define STEP() ((void)0)
#endif

#if defined(__GNUC__)
__attribute__((format(printf, 2, 3)))
#endif
static int no(Ctx *c, const char *fmt, ...) {
    if (c->why && c->why_len) {
        va_list ap;
        va_start(ap, fmt);
        vsnprintf(c->why, c->why_len, fmt, ap);
        va_end(ap);
    }
    return -1;
}

static int read_all(int fd, void *buf, size_t n, uint64_t off) {
    uint8_t *p = buf;
    while (n) {
        ssize_t r = pread(fd, p, n, (off_t)off);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return -1;
        p += r, off += (uint64_t)r, n -= (size_t)r;
    }
    return 0;
}
static int write_all(int fd, const void *buf, size_t n, uint64_t off) {
    const uint8_t *p = buf;
#ifdef HV_APFS_TEST
    if (hv_apfs_test_fail >= 0 && hv_apfs_test_fail-- == 0) { errno = ENOSPC; return -1; }
#endif
    while (n) {
        ssize_t r = pwrite(fd, p, n, (off_t)off);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return -1;
        p += r, off += (uint64_t)r, n -= (size_t)r;
    }
    return 0;
}
static int flush(int fd) {
#ifdef F_FULLFSYNC
    if (fcntl(fd, F_FULLFSYNC) == 0) return 0;
#endif
    int r;
    do r = fsync(fd); while (r != 0 && errno == EINTR);
    return r;
}

static Block *changed(Ctx *c, uint64_t addr) {
    for (int i = 0; i < c->nblk; i++)
        if (c->blk[i].addr == addr) return &c->blk[i];
    return NULL;
}

/* One block of the container as `view` has it. */
static int rd(Ctx *c, int view, uint64_t addr, uint8_t *buf) {
    if (addr >= c->nblocks) return no(c, "the disk's file system points outside of itself (block %llu)", (unsigned long long)addr);
    Block *b = view == NEW ? changed(c, addr) : NULL;
    if (b) { memcpy(buf, b->cur, BS); return 0; }
    if (read_all(c->fd, buf, BS, c->base + addr * BS) != 0) return no(c, "the disk could not be read (block %llu)", (unsigned long long)addr);
    return 0;
}

/* The block to edit in memory. Its caller seals it again when it has a header. */
static uint8_t *touch(Ctx *c, uint64_t addr) {
    Block *b = changed(c, addr);
    if (b) return b->cur;
    if (c->nblk == c->capblk) {
        int cap = c->capblk ? c->capblk * 2 : 64;
        Block *n = realloc(c->blk, (size_t)cap * sizeof *n);
        if (!n) { no(c, "out of memory"); return NULL; }
        c->blk = n, c->capblk = cap;
    }
    uint8_t *mem = malloc(2 * BS);
    if (!mem) { no(c, "out of memory"); return NULL; }
    if (rd(c, OLD, addr, mem) != 0) { free(mem); return NULL; }
    memcpy(mem + BS, mem, BS);
    c->blk[c->nblk++] = (Block){addr, mem, mem + BS, 0};
    return mem + BS;
}

/* ---- tree nodes ---- */

typedef struct {
    uint8_t b[BS];
    uint64_t addr, xid;
    uint32_t nk, i;
    uint16_t level;
    int leaf, root, fixed;
    uint32_t keys, keys_end, vals, vend; /* areas, from the block's start */
} Node;

static int node_parse(Ctx *c, const Tree *t, Node *n) {
    const uint8_t *b = n->b;
    uint32_t flags = g16(b + 32), toc = g16(b + 42);
    n->xid = g64(b + 16);
    n->level = g16(b + 34);
    n->nk = g32(b + 36);
    n->leaf = (flags & BTN_LEAF) != 0;
    n->root = (flags & BTN_ROOT) != 0;
    n->fixed = (flags & BTN_FIXED) != 0;
    n->vend = BS - (n->root ? FOOTER : 0);
    n->keys = NODE_DATA + toc;
    n->keys_end = n->keys + g16(b + 44);
    n->vals = n->keys_end + g16(b + 46);
    n->i = 0;
    if ((flags & ~7u) || n->leaf != (n->level == 0) || n->fixed != (t->kind == T_OMAP) || n->level >= MAX_DEPTH || g16(b + 40) != 0 ||
        n->vals > n->vend || (uint64_t)n->nk * (n->fixed ? 4 : 8) > toc || (n->nk == 0 && !(n->root && n->leaf)))
        return no(c, "a node of the disk's file system is damaged (block %llu)", (unsigned long long)n->addr);
    return 0;
}

static int node_rec(Ctx *c, const Node *n, uint32_t i, const uint8_t **k, uint32_t *kl, const uint8_t **v, uint32_t *vl) {
    uint32_t ko, vo;
    if (n->fixed) {
        ko = g16(n->b + NODE_DATA + 4 * i), vo = g16(n->b + NODE_DATA + 4 * i + 2);
        *kl = 16, *vl = n->leaf ? 16 : 8;
    } else {
        const uint8_t *e = n->b + NODE_DATA + 8 * i;
        ko = g16(e), *kl = g16(e + 2), vo = g16(e + 4), *vl = g16(e + 6);
    }
    if (n->keys + ko + *kl > n->keys_end || vo > n->vend || n->vend - vo < n->vals || *vl > vo || *kl < 8 || *kl > KEY_MAX ||
        (!n->leaf && *vl != 8))
        return no(c, "a record of the disk's file system is damaged (block %llu)", (unsigned long long)n->addr);
    *k = n->b + n->keys + ko;
    *v = n->b + n->vend - vo;
    return 0;
}

static const Mapping *map_find(const Omap *m, uint64_t oid) {
    size_t lo = 0, hi = m->n;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (m->e[mid].oid < oid) lo = mid + 1;
        else hi = mid;
    }
    return lo < m->n && m->e[lo].oid == oid ? &m->e[lo] : NULL;
}

/* Reads the node called `oid` (T_OMAP: at that block) and checks all there is to check about it by itself. */
static int node_load(Ctx *c, int view, const Tree *t, uint64_t oid, int level, uint64_t max_xid, Node *n) {
    uint64_t addr = oid, xid = 0;
    if (t->kind == T_FS) {
        const Mapping *m = map_find(t->om, oid);
        if (!m) return no(c, "a node of the disk's file system is missing (%llu)", (unsigned long long)oid);
        addr = m->addr, xid = m->xid;
    }
    if (rd(c, view, addr, n->b) != 0) return -1;
    n->addr = addr;
    if (!sum_ok(n->b, BS)) return no(c, "a checksum in the disk's file system is wrong (block %llu)", (unsigned long long)addr);
    if (node_parse(c, t, n) != 0) return -1;
    uint32_t type = (n->root ? OT_BTREE : OT_BTREE_NODE) | (t->kind == T_OMAP ? OT_PHYSICAL : 0);
    if (g64(n->b + 8) != oid || g32(n->b + 24) != type || g32(n->b + 28) != (t->kind == T_OMAP ? SUB_OMAP : SUB_FSTREE) ||
        n->root != (level < 0) || (level >= 0 && n->level != level) || n->xid > max_xid || (t->kind == T_FS && n->xid != xid))
        return no(c, "a node of the disk's file system is not the one it should be (block %llu)", (unsigned long long)addr);
    return 0;
}

static int cmp64(uint64_t a, uint64_t b) { return a < b ? -1 : a > b; }

static int cmp_name(const uint8_t *a, uint32_t al, const uint8_t *b, uint32_t bl) {
    int r = memcmp(a, b, al < bl ? al : bl);
    return r ? r : cmp64(al, bl);
}

/* <0, 0, >0. Two entries of one folder with the same hash and other names compare by name here; Apple's
   rule for those is not relied on (find_entry refuses to add one). */
static int key_cmp(int kind, const uint8_t *a, uint32_t al, const uint8_t *b, uint32_t bl) {
    uint64_t x = g64(a), y = g64(b);
    int r;
    if (kind == T_OMAP) return (r = cmp64(x, y)) ? r : cmp64(g64(a + 8), g64(b + 8));
    if ((r = cmp64(x & ID_MASK, y & ID_MASK)) || (r = cmp64(x >> 60, y >> 60))) return r;
    switch (x >> 60) {
    case REC_DREC:
        if (al >= 12 && bl >= 12) return (r = cmp64(g32(a + 8) >> 10, g32(b + 8) >> 10)) ? r : cmp_name(a + 12, al - 12, b + 12, bl - 12);
        break;
    case REC_XATTR:
        if (al >= 10 && bl >= 10) return cmp_name(a + 10, al - 10, b + 10, bl - 10);
        break;
    case REC_SIBLING: case REC_FEXT: case REC_FILE_INFO:
        if (al >= 16 && bl >= 16) return cmp64(g64(a + 8), g64(b + 8));
        break;
    }
    return cmp_name(a + 8, al - 8, b + 8, bl - 8);
}

static int same_hash(const uint8_t *a, uint32_t al, const uint8_t *b, uint32_t bl) {
    return al >= 12 && bl >= 12 && g64(a) == g64(b) && g64(a) >> 60 == REC_DREC && (g32(a + 8) >> 10) == (g32(b + 8) >> 10);
}

/* ---- reading a whole tree, in order, checking as it goes ---- */

typedef struct {
    Ctx *c;
    int view, depth;
    Tree t;
    Node *lv[MAX_DEPTH];
    uint64_t nodes, keys, max_xid;
    uint8_t last[KEY_MAX], footer[FOOTER];
    uint32_t last_len, max_key, max_val;
} Walk;

static void walk_end(Walk *w) {
    while (w->depth > 0) free(w->lv[--w->depth]);
}
static int walk_push(Walk *w, uint64_t oid, int level, uint64_t max_xid) {
    if (w->depth == MAX_DEPTH) return no(w->c, "the disk's file system tree is too deep");
    Node *n = malloc(sizeof *n);
    if (!n) return no(w->c, "out of memory");
    if (node_load(w->c, w->view, &w->t, oid, level, max_xid, n) != 0) { free(n); return -1; }
    w->lv[w->depth++] = n;
    w->nodes++;
    return 0;
}
static int walk_start(Walk *w, Ctx *c, int view, const Tree *t, uint64_t max_xid) {
    memset(w, 0, sizeof *w);
    w->c = c, w->view = view, w->t = *t, w->max_xid = max_xid;
    if (walk_push(w, t->root_oid, -1, max_xid) != 0) return -1;
    memcpy(w->footer, w->lv[0]->b + BS - FOOTER, FOOTER);
    return 0;
}
/* 1: the next record (pointers good until the next call); 0: the end, and the totals in the root are right. */
static int walk_next(Walk *w, const uint8_t **k, uint32_t *kl, const uint8_t **v, uint32_t *vl) {
    Ctx *c = w->c;
    while (w->depth) {
        Node *n = w->lv[w->depth - 1];
        if (n->i == n->nk) { free(n); w->depth--; continue; }
        uint32_t i = n->i++;
        if (node_rec(c, n, i, k, kl, v, vl) != 0) return -1;
        if (*kl > w->max_key) w->max_key = *kl;
        /* A node's first key is also the key its parent has for it. */
        int first = i == 0 && !n->root;
        int o = w->last_len ? key_cmp(w->t.kind, w->last, w->last_len, *k, *kl) : -1;
        if (first ? o != 0 : (o >= 0 && !(o > 0 && same_hash(w->last, w->last_len, *k, *kl))))
            return no(c, "the disk's file system is out of order (block %llu)", (unsigned long long)n->addr);
        memcpy(w->last, *k, *kl);
        w->last_len = *kl;
        if (n->leaf) {
            if (*vl > w->max_val) w->max_val = *vl;
            w->keys++;
            return 1;
        }
        if (w->t.kind == T_FS) {
            if (walk_push(w, g64(*v), n->level - 1, w->max_xid) != 0) return -1;
        } else if (walk_push(w, g64(*v), n->level - 1, n->xid) != 0) return -1; /* a moved node is written into its parent */
        Node *child = w->lv[w->depth - 1];
        if (child->nk == 0) return no(c, "an empty node in the disk's file system (block %llu)", (unsigned long long)child->addr);
        /* so that an index key directly above another node's first key passes the check above */
    }
    const uint8_t *f = w->footer;
    uint32_t want = w->t.kind == T_OMAP ? 16 : 0;
    if (g64(f + 24) != w->keys || g64(f + 32) != w->nodes || g32(f + 4) != BS || g32(f + 8) != want || g32(f + 12) != want ||
        g32(f + 16) < w->max_key || g32(f + 20) < w->max_val)
        return no(c, "the totals of the disk's file system do not add up");
    return 0;
}

/* The object map as a sorted list. Without snapshots an object has one address. */
static int map_load(Ctx *c, int view, const Tree *t, uint64_t max_xid, Omap *m) {
    Walk w;
    const uint8_t *k, *v;
    uint32_t kl, vl;
    int r;
    m->n = 0;
    if (walk_start(&w, c, view, t, max_xid) != 0) return -1;
    while ((r = walk_next(&w, &k, &kl, &v, &vl)) == 1) {
        uint64_t oid = g64(k), xid = g64(k + 8);
        uint32_t flags = g32(v);
        if (xid > max_xid || g32(v + 4) != BS || g64(v + 8) == 0 || g64(v + 8) >= c->nblocks || (flags & ~1u)) {
            r = no(c, "the disk's object map holds something unknown");
            break;
        }
        if (m->n && m->e[m->n - 1].oid == oid) { r = no(c, "the disk's object map holds an object twice"); break; }
        if (flags & 1) continue; /* deleted */
        if (m->n == m->cap) {
            size_t cap = m->cap ? m->cap * 2 : 1024;
            Mapping *e = realloc(m->e, cap * sizeof *e);
            if (!e) { r = no(c, "out of memory"); break; }
            m->e = e, m->cap = cap;
        }
        m->e[m->n++] = (Mapping){oid, xid, g64(v + 8)};
    }
    walk_end(&w);
    return r;
}

/* ---- from the partition table to the volume ---- */

static const uint8_t guid_apfs[16] = {0xef, 0x57, 0x34, 0x7c, 0, 0, 0xaa, 0x11, 0xaa, 0x11, 0, 0x30, 0x65, 0x43, 0xec, 0xac};

static int popcount_free(const uint8_t *bm, uint32_t bits) {
    int n = 0;
    for (uint32_t i = 0; i < bits; i++) n += !(bm[i / 8] >> (i % 8) & 1);
    return n;
}

static void state_free(State *s) {
    free(s->sm);
    free(s->map.e);
    memset(s, 0, sizeof *s);
}

/* The space manager's blocks lie in the ring of checkpoint data, where an object can wrap around the end. */
static uint64_t ring_addr(const Ctx *c, uint64_t first, uint32_t i) {
    return c->data_base + (first - c->data_base + i) % c->data_n;
}

/* The newest checkpoint, the space manager, and the one volume with the Data role. 1: no such volume here. */
static int state_load(Ctx *c, int view, State *s) {
    uint8_t b[BS];
    memset(s, 0, sizeof *s);
    /* The newest whole superblock in the ring of checkpoints; the copy in block 0 may be older. */
    for (uint32_t i = 0; i < c->desc_n; i++) {
        if (rd(c, view, c->desc_base + i, b) != 0) return -1;
        if (g32(b + 24) != OT_NXSB || g32(b + 32) != 0x4253584eu || !sum_ok(b, BS) || memcmp(b + 72, c->uuid, 16) != 0) continue;
        if (g64(b + 16) > s->xid) s->xid = g64(b + 16), s->sb_addr = c->desc_base + i, memcpy(s->sb, b, BS);
    }
    const uint8_t *sb = s->sb;
    if (!s->xid) return no(c, "the disk has no whole checkpoint");
    if (g64(sb + 8) != 1 || g32(sb + 36) != BS || g64(sb + 40) != c->nblocks || g64(sb + 112) != c->desc_base || g64(sb + 120) != c->data_base ||
        g32(sb + 104) != c->desc_n || g32(sb + 108) != c->data_n || g64(sb + 96) <= s->xid || g64(sb + 88) < 1024)
        return no(c, "the disk's newest checkpoint does not match the rest of it");
    if (g64(sb + 56) != 0 || g64(sb + 64) != 2) return no(c, "the disk uses a kind of APFS this does not know (%llx/%llx)", (unsigned long long)g64(sb + 56), (unsigned long long)g64(sb + 64));

    /* Which block of the checkpoint holds which of the objects that live in memory. */
    uint32_t index = g32(sb + 136), len = g32(sb + 140), maps = 0;
    uint64_t sm_addr = 0, reaper = 0, lists[16];
    int nlists = 0;
    if (index >= c->desc_n || len < 2 || len > c->desc_n) return no(c, "the disk's newest checkpoint is damaged");
    for (uint32_t i = 0; i + 1 < len; i++) {
        if (rd(c, view, c->desc_base + (index + i) % c->desc_n, b) != 0) return -1;
        uint32_t n = g32(b + 36);
        if (!sum_ok(b, BS) || g32(b + 24) != OT_CHECKPOINT_MAP || g64(b + 16) != s->xid || n > (BS - 40) / 40 || (g32(b + 32) & 1) != (i + 2 == len))
            return no(c, "the disk's newest checkpoint is not whole");
        maps++;
        for (uint32_t j = 0; j < n; j++) {
            const uint8_t *e = b + 40 + 40 * j;
            uint32_t type = g32(e), size = g32(e + 8);
            uint64_t oid = g64(e + 24), addr = g64(e + 32);
            if (addr < c->data_base || addr >= c->data_base + c->data_n || size == 0 || size % BS || size / BS > c->data_n)
                return no(c, "the disk's newest checkpoint is damaged");
            if (type == OT_SPACEMAN && oid == g64(sb + 152)) sm_addr = addr, s->sm_size = size;
            if (type == OT_REAPER && oid == g64(sb + 168)) reaper = addr;
            if (type == OT_REAP_LIST) {
                if (nlists == 16) return no(c, "the disk is still busy deleting something");
                lists[nlists++] = addr;
            }
        }
    }
    if (g64(sb + 16) != s->xid || s->sb_addr != c->desc_base + (index + maps) % c->desc_n) return no(c, "the disk's newest checkpoint is not whole");

    /* The space manager. */
    if (!sm_addr || !reaper || s->sm_size > 64 * BS) return no(c, "the disk's list of free space was not found");
    s->sm_addr = sm_addr;
    if (!(s->sm = malloc(s->sm_size))) return no(c, "out of memory");
    for (uint32_t i = 0; i < s->sm_size / BS; i++)
        if (rd(c, view, ring_addr(c, sm_addr, i), s->sm + i * BS) != 0) return -1;
    const uint8_t *sm = s->sm;
    uint64_t blocks = g64(sm + 48), chunks = g64(sm + 56);
    uint32_t cibs = g32(sm + 64), off = g32(sm + 80);
    if (!sum_ok(sm, s->sm_size) || g64(sm + 8) != g64(sb + 152) || g64(sm + 16) != s->xid || g32(sm + 32) != BS || g32(sm + 36) != 8 * BS ||
        blocks != c->nblocks || chunks != (blocks + 8 * BS - 1) / (8 * BS) || g64(sm + 96) != 0)
        return no(c, "the disk's list of free space is not one this knows");
    if (g32(sm + 68) != 0) return no(c, "the disk is too big for this");
    if (cibs == 0 || off % 8 || (uint64_t)off + 8ull * cibs > s->sm_size) return no(c, "the disk's list of free space is damaged");

    /* The volumes. */
    Tree ct = {T_OMAP, 0, 0, NULL};
    if (rd(c, view, g64(sb + 160), b) != 0) return -1;
    if (!sum_ok(b, BS) || g32(b + 24) != OT_OMAP || g64(b + 8) != g64(sb + 160) || g64(b + 16) > s->xid || (g32(b + 32) & ~1u) || g32(b + 36) != 0)
        return no(c, "the disk's map of volumes is damaged");
    ct.root = ct.root_oid = g64(b + 48);
    Omap vols = {0};
    int r = map_load(c, view, &ct, s->xid, &vols), found = 0;
    for (int i = 0; r == 0 && i < 100; i++) {
        uint64_t oid = g64(sb + 184 + 8 * i);
        if (!oid) continue;
        const Mapping *m = map_find(&vols, oid);
        if (!m) { r = no(c, "a volume of the disk is missing"); break; }
        if ((r = rd(c, view, m->addr, b)) != 0) break;
        if (!sum_ok(b, BS) || g32(b + 24) != OT_FS || g32(b + 32) != 0x42535041u || g64(b + 8) != oid || g64(b + 16) != m->xid) {
            r = no(c, "a volume of the disk is damaged");
            break;
        }
        if (g16(b + 964) != 0x40) continue; /* not Data */
        if (found++) { r = no(c, "the disk has two Data volumes"); break; }
        s->vol_addr = m->addr, s->vol_oid = oid, s->vol_xid = m->xid;
        memcpy(s->vol, b, BS);
    }
    free(vols.e);
    if (r != 0) return r;
    if (!found) return 1;

    /* What this volume may be. */
    const uint8_t *v = s->vol;
    uint64_t inc = g64(v + 56), flags = g64(v + 0x108);
    if (!(flags & 1) || (flags & 0xaull)) return no(c, "the Data volume is encrypted");
    if ((flags & ~0x245ull)) return no(c, "the Data volume has settings this does not know (%llx)", (unsigned long long)flags);
    if (g64(v + 48) != 0 || (inc & ~0x8bull) || !(inc & 9)) return no(c, "the Data volume is a kind of APFS this does not know (%llx/%llx)", (unsigned long long)g64(v + 48), (unsigned long long)inc);
    if (g64(v + 0xd8) != 0) return no(c, "the Data volume has snapshots");
    if (g64(v + 0xa0) || g64(v + 0xa8)) return no(c, "the Data volume is about to go back to a snapshot");
    if (g64(v + 0x3d0)) return no(c, "the Data volume is being encrypted or decrypted");
    if (g64(v + 0x400) || g64(v + 0x408) || g64(v + 0x3c8) || g64(v + 0x448)) return no(c, "the Data volume is sealed, or more than one tree");
    if (g32(v + 0x74) != OT_BTREE || g64(v + 0xb0) < 16 || g64(v + 0xb0) >= ID_MASK >> 5) return no(c, "the Data volume is damaged");
    s->fold = (inc & 1) != 0;

    /* The reaper deletes big things bit by bit; not on this volume, please. */
    if (rd(c, view, reaper, b) != 0) return -1;
    if (!sum_ok(b, BS) || g64(b + 16) != s->xid) return no(c, "the disk's newest checkpoint is damaged");
    if (g64(b + 48) && g64(b + 80) == s->vol_oid) return no(c, "the Data volume is still busy deleting something");
    for (int i = 0; i < nlists; i++) {
        if (rd(c, view, lists[i], b) != 0) return -1;
        uint32_t cnt = g32(b + 48), at = g32(b + 52), max = (BS - 64) / 40;
        if (!sum_ok(b, BS) || cnt > max) return no(c, "the disk's newest checkpoint is damaged");
        for (uint32_t j = 0; j < cnt && at < max; j++) {
            const uint8_t *e = b + 64 + 40 * at;
            if (g64(e + 16) == s->vol_oid) return no(c, "the Data volume is still busy deleting something");
            at = g32(e);
        }
    }

    /* Its own object map, and its tree of files. */
    if (rd(c, view, g64(v + 128), b) != 0) return -1;
    if (!sum_ok(b, BS) || g32(b + 24) != OT_OMAP || g64(b + 8) != g64(v + 128) || g64(b + 16) > s->xid)
        return no(c, "the Data volume's object map is damaged");
    if ((g32(b + 32) & ~1u) || g32(b + 36) || g64(b + 72) || g64(b + 80)) return no(c, "the Data volume's object map is in use for snapshots or encryption");
    s->omap = (Tree){T_OMAP, g64(b + 48), g64(b + 48), NULL};
    if (map_load(c, view, &s->omap, s->xid, &s->map) != 0) return -1;
    const Mapping *root = map_find(&s->map, g64(v + 136));
    if (!root) return no(c, "the Data volume's files were not found");
    if (s->map.n && s->map.e[s->map.n - 1].oid >= g64(sb + 88)) return no(c, "the Data volume uses an object number that is still free");
    s->fs = (Tree){T_FS, root->addr, g64(v + 136), &s->map};
    return 0;
}

/* Finds the APFS container with the Data volume and loads it as it is on the disk. */
static int open_disk(Ctx *c, const char *disk) {
    uint8_t b[BS], g[BS];
    struct stat st;
    c->fd = open(disk, O_RDONLY | O_CLOEXEC);
    if (c->fd < 0 || fstat(c->fd, &st) != 0) return no(c, "the disk could not be opened: %s", strerror(errno));
    c->size = (uint64_t)st.st_size;
#ifdef HV_APFS_TEST
    if (S_ISBLK(st.st_mode)) c->size = ~0ull >> 1; /* the lab reads a real Mac's own disk */
    else
#endif
    if (!S_ISREG(st.st_mode) || st.st_size < 1 << 20) return no(c, "this is not a disk image");

    struct { uint64_t off, len; } part[128];
    int np = 0;
    uint32_t ss = 0;
    if (read_all(c->fd, b, BS, 0) != 0) return no(c, "the disk could not be read");
    if (g32(b + 32) == 0x4253584eu) part[np].off = 0, part[np++].len = c->size; /* a container without a partition table (tests) */
    for (uint32_t s = 512; np == 0 && s <= 4096 && !ss; s += 3584) {
        if (read_all(c->fd, g, s, s) != 0) return no(c, "the disk could not be read");
        if (memcmp(g, "EFI PART", 8) == 0) ss = s;
    }
    if (np == 0 && !ss) return no(c, "the disk has no partition table");
    if (ss) {
        uint32_t hl = g32(g + 12), crc = g32(g + 16), n = g32(g + 80), es = g32(g + 84);
        uint64_t lba = g64(g + 72);
        p32(g + 16, 0);
        if (hl < 92 || hl > ss || crc32_ieee(g, hl) != crc || g64(g + 24) != 1 || es < 128 || es > 4096 || n == 0 || (uint64_t)n * es > 1 << 20 ||
            lba > c->size / ss)
            return no(c, "the disk's partition table is damaged");
        uint8_t *tab = malloc((size_t)n * es);
        if (!tab) return no(c, "out of memory");
        if (read_all(c->fd, tab, (size_t)n * es, lba * ss) != 0 || crc32_ieee(tab, (size_t)n * es) != g32(g + 88)) {
            free(tab);
            return no(c, "the disk's partition table is damaged");
        }
        for (uint32_t i = 0; i < n && np < 128; i++) {
            const uint8_t *e = tab + (size_t)i * es;
            uint64_t a = g64(e + 32), z = g64(e + 40);
            if (memcmp(e, guid_apfs, 16) != 0) continue;
            if (z < a || z >= c->size / ss) { free(tab); return no(c, "the disk's partition table is damaged"); }
            part[np].off = a * ss, part[np++].len = (z + 1 - a) * ss;
        }
        free(tab);
    }

    int found = 0;
    Ctx keep = *c;
    for (int i = 0; i < np; i++) {
        c->base = part[i].off;
        if (part[i].len < 1 << 20 || read_all(c->fd, b, BS, c->base) != 0 || g32(b + 32) != 0x4253584eu) continue;
        c->nblocks = g64(b + 40);
        c->desc_n = g32(b + 104), c->data_n = g32(b + 108);
        c->desc_base = g64(b + 112), c->data_base = g64(b + 120);
        memcpy(c->uuid, b + 72, 16);
        if (g32(b + 36) != BS || !sum_ok(b, BS) || c->nblocks < 16 || c->nblocks > part[i].len / BS || c->desc_n < 2 || c->desc_n > 1 << 16 ||
            c->data_n < 2 || c->data_n > 1 << 20 || c->desc_base >= c->nblocks || c->desc_n > c->nblocks - c->desc_base ||
            c->data_base >= c->nblocks || c->data_n > c->nblocks - c->data_base) {
            state_free(&keep.st);
            return no(c, "an APFS container on the disk is damaged");
        }
        State s;
        int r = state_load(c, OLD, &s);
        if (r == 0 && found++) r = no(c, "the disk has two Data volumes");
        if (r != 0) state_free(&s);
        if (r < 0) { state_free(&keep.st); return -1; }
        if (r == 0) keep = *c, keep.st = s;
    }
    if (!found) return no(c, "the disk has no Data volume yet");
    *c = keep;
    c->st.fs.om = &c->st.map;
    return 0;
}

/* ---- finding records ---- */

typedef struct { int n; struct { uint64_t addr; uint32_t at; } at[MAX_DEPTH]; } Path; /* from the root down */

/* The leaf that holds the key, or would. *pos: the record itself (1) or where it would go in (0). */
static int find(Ctx *c, int view, const Tree *t, const uint8_t *key, uint32_t kl, Path *p, Node *n, uint32_t *pos) {
    uint64_t oid = t->root_oid;
    int level = -1;
    p->n = 0;
    for (;;) {
        if (node_load(c, view, t, oid, level, c->st.xid, n) != 0) return -1;
        uint32_t lo = 0, hi = n->nk; /* the first record that is greater */
        const uint8_t *k, *v;
        uint32_t l, vl;
        while (lo < hi) {
            uint32_t mid = (lo + hi) / 2;
            if (node_rec(c, n, mid, &k, &l, &v, &vl) != 0) return -1;
            if (key_cmp(t->kind, k, l, key, kl) <= 0) lo = mid + 1;
            else hi = mid;
        }
        if (p->n == MAX_DEPTH) return no(c, "the disk's file system tree is too deep");
        p->at[p->n].addr = n->addr;
        p->at[p->n++].at = lo ? lo - 1 : 0;
        if (n->leaf) {
            if (lo) {
                if (node_rec(c, n, lo - 1, &k, &l, &v, &vl) != 0) return -1;
                if (key_cmp(t->kind, k, l, key, kl) == 0) { *pos = lo - 1; return 1; }
            }
            *pos = lo;
            return 0;
        }
        if (node_rec(c, n, lo ? lo - 1 : 0, &k, &l, &v, &vl) != 0) return -1;
        oid = g64(v), level = n->level - 1;
    }
}

/* Calls fn for every record from key on whose first eight bytes are the same. fn: 0 go on, 1 stop, -1 error. */
typedef int (*EachFn)(Ctx *c, const uint8_t *k, uint32_t kl, const uint8_t *v, uint32_t vl, void *arg);
static int each_from(Ctx *c, int view, const State *s, const Node *n, uint32_t i, const Path *p, uint64_t head, EachFn fn, void *arg) {
    /* This leaf, then its right neighbours by way of the parents. */
    Node *m = malloc(sizeof *m);
    if (!m) return no(c, "out of memory");
    memcpy(m, n, sizeof *m);
    Path q = *p;
    int r = 0;
    for (;;) {
        const uint8_t *k, *v;
        uint32_t kl, vl;
        for (; i < m->nk; i++) {
            if ((r = node_rec(c, m, i, &k, &kl, &v, &vl)) != 0) goto out;
            if (g64(k) != head) goto out;
            if ((r = fn(c, k, kl, v, vl, arg)) != 0) goto out;
        }
        int lv = q.n - 2;
        for (; lv >= 0; lv--) { /* up to a node with something further right */
            if ((r = rd(c, view, q.at[lv].addr, m->b)) != 0) goto out;
            m->addr = q.at[lv].addr;
            if ((r = node_parse(c, &s->fs, m)) != 0) goto out;
            if (q.at[lv].at + 1 < m->nk) break;
        }
        if (lv < 0) goto out;
        q.at[lv].at++;
        for (; lv < q.n - 1; lv++) { /* and down its left edge */
            if ((r = node_rec(c, m, q.at[lv].at, &k, &kl, &v, &vl)) != 0) goto out;
            if ((r = node_load(c, view, &s->fs, g64(v), m->level - 1, s->xid, m)) != 0) goto out;
            q.at[lv + 1].addr = m->addr, q.at[lv + 1].at = 0;
        }
        i = 0;
    }
out:
    free(m);
    return r < 0 ? -1 : r;
}
static int each(Ctx *c, int view, const State *s, uint64_t head, EachFn fn, void *arg) {
    /* The smallest key there can be with these first eight bytes; type REC_DREC etc. all sort after it. */
    uint8_t key[16] = {0};
    p64(key, head);
    uint32_t kl = 8;
    switch (head >> 60) {
    case REC_DREC: kl = 12; break;
    case REC_XATTR: kl = 10; break;
    case REC_SIBLING: case REC_FEXT: case REC_FILE_INFO: kl = 16; break;
    }
    Node *n = malloc(sizeof *n);
    Path p;
    uint32_t pos = 0;
    if (!n) return no(c, "out of memory");
    int r = find(c, view, &s->fs, key, kl, &p, n, &pos);
    if (r >= 0) r = each_from(c, view, s, n, pos, &p, head, fn, arg);
    free(n);
    return r;
}

static int name_eq(const char *want, const uint8_t *name, uint32_t len, int fold) { /* len with the final 0 */
    size_t n = strlen(want);
    if (len != n + 1 || name[n]) return 0;
    for (size_t i = 0; i < n; i++)
        if ((fold ? lower(name[i]) : name[i]) != (fold ? lower((uint8_t)want[i]) : (uint8_t)want[i])) return 0;
    return 1;
}

typedef struct { const char *name; uint32_t hash; int fold; uint64_t id; int type, found; } Entry;
static int on_entry(Ctx *c, const uint8_t *k, uint32_t kl, const uint8_t *v, uint32_t vl, void *arg) {
    Entry *e = arg;
    if (kl < 13 || vl < 18 || (g32(k + 8) & 0x3ff) != kl - 12) return no(c, "a folder of the Data volume is damaged");
    if (g32(k + 8) >> 10 != e->hash) return 0;
    if (!name_eq(e->name, k + 12, kl - 12, e->fold)) return no(c, "the Data volume has a file whose name cannot be told from \"%s\"", e->name);
    e->id = g64(v), e->type = g16(v + 16) & 15, e->found = 1;
    return 0;
}
/* An entry of a folder: 1 found, 0 none. */
static int find_entry(Ctx *c, int view, const State *s, uint64_t dir, const char *name, Entry *e) {
    *e = (Entry){name, name_hash(name, s->fold), s->fold, 0, 0, 0};
    if (each(c, view, s, FSKEY(dir, REC_DREC), on_entry, e) < 0) return -1;
    return e->found;
}

typedef struct { uint8_t v[512]; uint32_t vl; } Inode;
static int get_inode(Ctx *c, int view, const State *s, uint64_t ino, Inode *out) {
    uint8_t key[8];
    p64(key, FSKEY(ino, REC_INODE));
    Node *n = malloc(sizeof *n);
    Path p;
    uint32_t pos;
    const uint8_t *k, *v;
    uint32_t kl, vl;
    if (!n) return no(c, "out of memory");
    int r = find(c, view, &s->fs, key, 8, &p, n, &pos);
    if (r == 0) r = no(c, "the Data volume has a file entry without a file (%llu)", (unsigned long long)ino);
    if (r > 0) r = node_rec(c, n, pos, &k, &kl, &v, &vl);
    if (r == 0) {
        out->vl = vl;
        if (vl < 92) r = no(c, "a file of the Data volume is damaged (%llu)", (unsigned long long)ino);
        else memcpy(out->v, v, vl < sizeof out->v ? vl : sizeof out->v);
    }
    free(n);
    return r;
}

/* An inode's extra field, or NULL; *any: the flags of all of them together. */
static const uint8_t *xfield(const Inode *in, int type, uint32_t *size, uint32_t *any) {
    const uint8_t *x = in->v + 92, *got = NULL;
    *any = 0;
    if (in->vl <= 96 || in->vl > sizeof in->v) return NULL;
    uint32_t left = in->vl - 92, n = g16(x), at = 4 + 4 * n;
    for (uint32_t i = 0; i < n && 4 + 4 * i + 4 <= left; i++) {
        const uint8_t *f = x + 4 + 4 * i;
        uint32_t len = g16(f + 2);
        if (at + len > left) break;
        *any |= f[1];
        if (f[0] == type) got = x + at, *size = len;
        at += (len + 7) & ~7u;
    }
    return got;
}

/* Reads a small stream (a file's data, or a big attribute's) by its extents. */
typedef struct { int view; uint8_t *buf; uint64_t size, at; } Stream;
static int on_extent(Ctx *c, const uint8_t *k, uint32_t kl, const uint8_t *v, uint32_t vl, void *arg) {
    Stream *s = arg;
    if (kl != 16 || vl < 16) return no(c, "a file of the Data volume is damaged");
    uint64_t pos = g64(k + 8), len = g64(v) & 0x00ffffffffffffffull, blk = g64(v + 8);
    uint8_t b[BS];
    if (pos != s->at || pos >= s->size) return 1;
    for (uint64_t i = 0; i < len / BS && s->at < s->size; i++) {
        uint64_t left = s->size - s->at, n = left < BS ? left : BS;
        if (blk) { if (rd(c, s->view, blk + i, b) != 0) return -1; }
        else memset(b, 0, BS);
        memcpy(s->buf + s->at, b, n);
        s->at += n;
    }
    return 0;
}
static int read_stream(Ctx *c, int view, const State *st, uint64_t id, uint8_t *buf, uint64_t size) {
    Stream s = {view, buf, size, 0};
    if (each(c, view, st, FSKEY(id, REC_FEXT), on_extent, &s) < 0) return -1;
    return s.at == size;
}

typedef struct { uint8_t b[HV_APFS_FILE_MAX + 64]; uint32_t len; uint64_t stream; int found; } Attr;
static int on_attr(Ctx *c, const uint8_t *k, uint32_t kl, const uint8_t *v, uint32_t vl, void *arg) {
    Attr *a = arg;
    if (kl < 11 || vl < 4 || g16(k + 8) != kl - 10) return no(c, "an attribute on the Data volume is damaged");
    if (kl - 10 != sizeof DECMPFS || memcmp(k + 10, DECMPFS, sizeof DECMPFS) != 0) return 0;
    a->found = 1;
    if (g16(v) & 1) { /* kept outside of the tree */
        if (vl < 20) return no(c, "an attribute on the Data volume is damaged");
        a->stream = g64(v + 4);
        a->len = g64(v + 12) > sizeof a->b ? 0 : (uint32_t)g64(v + 12);
    } else if (vl - 4 <= sizeof a->b) memcpy(a->b, v + 4, a->len = vl - 4);
    return 1;
}

/* 1: the file is there exactly as asked for; 0: it is something else; -1: trouble. */
static int same_file(Ctx *c, int view, const State *s, uint64_t ino, const HvApfsFile *f) {
    Inode in;
    if (get_inode(c, view, s, ino, &in) != 0) return -1;
    if (g16(in.v + 80) != (0100000 | f->mode) || g32(in.v + 72) != 0 || g32(in.v + 76) != 0) return 0;
    if (g32(in.v + 68) & BSD_COMPRESSED) {
        Attr a = {0};
        if (each(c, view, s, FSKEY(ino, REC_XATTR), on_attr, &a) < 0) return -1;
        if (!a.found || !a.len) return 0;
        if (a.stream) {
            int r = read_stream(c, view, s, a.stream, a.b, a.len);
            if (r <= 0) return r;
        }
        uint32_t type = a.len >= 16 ? g32(a.b + 4) : 0, skip = type == 3 ? 17 : 16;
        if (a.len < skip || g32(a.b) != DECMPFS_MAGIC || (type != 1 && !(type == 3 && a.b[16] == 0xff))) return 0;
        return g64(a.b + 8) == f->len && a.len - skip == f->len && memcmp(a.b + skip, f->data, f->len) == 0;
    }
    uint32_t n = 0, any;
    const uint8_t *d = xfield(&in, 8, &n, &any);
    if (!d || n < 8) return f->len == 0;
    if (g64(d) != f->len) return 0;
    uint8_t buf[HV_APFS_FILE_MAX + 1];
    int r = read_stream(c, view, s, g64(in.v + 8), buf, f->len);
    return r <= 0 ? r : memcmp(buf, f->data, f->len) == 0;
}

/* ---- the plan: which records make up the new files ---- */

typedef struct { uint64_t id, parent; char name[256]; int dir; uint32_t kids; const HvApfsFile *f; } Item;

static int add_rec(Ctx *c, const uint8_t *k, uint32_t kl, const uint8_t *v, uint32_t vl) {
    if (c->nins == (int)(sizeof c->ins / sizeof *c->ins)) return no(c, "too many files at once");
    uint8_t *m = malloc((size_t)kl + vl);
    if (!m) return no(c, "out of memory");
    memcpy(m, k, kl);
    memcpy(m + kl, v, vl);
    /* sorted, as the tree has them */
    int i = c->nins++;
    for (; i > 0 && key_cmp(T_FS, c->ins[i - 1].k, c->ins[i - 1].kl, k, kl) > 0; i--) c->ins[i] = c->ins[i - 1];
    c->ins[i] = (Rec){m, m + kl, kl, vl};
    return 0;
}

static int plan_item(Ctx *c, const Item *it) {
    uint8_t k[8 + 4 + 256], v[4 + 17 + HV_APFS_FILE_MAX + 8];
    uint32_t nl = (uint32_t)strlen(it->name) + 1;
    /* The folder's entry for it. */
    p64(k, FSKEY(it->parent, REC_DREC));
    p32(k + 8, name_hash(it->name, c->st.fold) << 10 | nl);
    memcpy(k + 12, it->name, nl);
    p64(v, it->id);
    p64(v + 8, c->now);
    p16(v + 16, it->dir ? DT_DIR_ : DT_REG_);
    if (add_rec(c, k, 12 + nl, v, 18) != 0) return -1;
    /* The file or folder. Its one extra field is the name, padded to eight bytes. */
    uint32_t pad = (nl + 7) & ~7u;
    memset(v, 0, 100 + pad);
    p64(k, FSKEY(it->id, REC_INODE));
    p64(v, it->parent);
    p64(v + 8, it->id);
    for (int i = 0; i < 4; i++) p64(v + 16 + 8 * i, c->now);
    int packed = !it->dir && it->f->len > 0; /* an empty file needs no contents */
    p64(v + 48, INO_NO_RSRC | (packed ? INO_HAS_USIZE : 0));
    p32(v + 56, it->dir ? it->kids : 1); /* what is in it, or its links */
    p32(v + 64, 1 + it->kids);           /* changes so far */
    p32(v + 68, packed ? BSD_COMPRESSED : 0);
    p16(v + 80, it->dir ? 040755 : 0100000u | it->f->mode);
    p64(v + 84, it->dir ? 0 : it->f->len);
    p16(v + 92, 1);
    p16(v + 94, pad);
    v[96] = 4, v[97] = 2;
    p16(v + 98, nl);
    memcpy(v + 100, it->name, nl);
    if (add_rec(c, k, 8, v, 100 + pad) != 0) return -1;
    if (!packed) return 0;
    /* Its contents: Apple's transparent compression, method 3, whose first byte 0xff says "stored as it is". */
    p64(k, FSKEY(it->id, REC_XATTR));
    p16(k + 8, sizeof DECMPFS);
    memcpy(k + 10, DECMPFS, sizeof DECMPFS);
    p16(v, 2); /* inside the record */
    p16(v + 2, (uint32_t)(17 + it->f->len));
    p32(v + 4, DECMPFS_MAGIC);
    p32(v + 8, 3);
    p64(v + 12, it->f->len);
    v[20] = 0xff;
    memcpy(v + 21, it->f->data, it->f->len);
    return add_rec(c, k, 10 + sizeof DECMPFS, v, (uint32_t)(21 + it->f->len));
}

/* May something be added to this folder that is on the disk already? */
static int dir_ok(Ctx *c, uint64_t ino, const char *name) {
    Inode in;
    uint32_t n, any;
    if (get_inode(c, OLD, &c->st, ino, &in) != 0) return -1;
    uint32_t bsd = g32(in.v + 68);
    if ((g16(in.v + 80) & 0170000) != 040000) return no(c, "\"%s\" on the Data volume is not a folder", name);
    if ((bsd & (BSD_FIRMLINK | BSD_DATALESS)) || in.vl > sizeof in.v) return no(c, "\"%s\" on the Data volume is a special folder", name);
    if (g64(in.v + 48) & INO_DIR_STATS) return no(c, "\"%s\" on the Data volume keeps totals", name);
    xfield(&in, 0, &n, &any);
    if (any & 8) return no(c, "\"%s\" on the Data volume hands settings down", name);
    return 0;
}

static int plan(Ctx *c, const HvApfsFile *files, int count) {
    Item *it = calloc(HV_APFS_FILES_MAX * 8, sizeof *it);
    int n = 0, r = -1;
    uint64_t first = g64(c->st.vol + 0xb0);
    c->next_id = first;
    if (!it) return no(c, "out of memory");
    for (int i = 0; i < count; i++) {
        const HvApfsFile *f = &files[i];
        if (!f->path || f->path[0] != '/' || (f->len && !f->data) || (f->mode & ~07777)) { no(c, "a file to add is not described properly"); goto out; }
        if (f->len > HV_APFS_FILE_MAX) { no(c, "\"%s\" is too big to add", f->path); goto out; }
        uint64_t cur = 2;
        for (const char *p = f->path + 1;;) {
            size_t l = strcspn(p, "/");
            int last = p[l] == 0;
            char name[256];
            if (l == 0 || l > 255 || (l == 1 && p[0] == '.') || (l == 2 && p[0] == '.' && p[1] == '.')) { no(c, "\"%s\" is not a proper path", f->path); goto out; }
            for (size_t j = 0; j < l; j++)
                if (p[j] < 0x20 || p[j] > 0x7e || p[j] == ':') { no(c, "a path to add has a character this cannot write"); goto out; }
            memcpy(name, p, l);
            name[l] = 0;
            /* On the disk already, or planned already? */
            Entry e = {0};
            uint64_t next = 0;
            int dir = 0, on_disk = 0;
            if (cur < first) {
                if ((on_disk = find_entry(c, OLD, &c->st, cur, name, &e)) < 0) goto out;
                next = e.id, dir = e.type == DT_DIR_;
            }
            for (int j = 0; !on_disk && j < n; j++) {
                if (it[j].parent != cur || name_hash(it[j].name, c->st.fold) != name_hash(name, c->st.fold)) continue;
                if (!name_eq(name, (const uint8_t *)it[j].name, (uint32_t)strlen(it[j].name) + 1, c->st.fold)) { no(c, "two names to add cannot be told apart"); goto out; }
                next = it[j].id, dir = it[j].dir;
            }
            if (next && last) {
                if (!on_disk) { no(c, "\"%s\" is to be added twice", f->path); goto out; }
                int same = e.type == DT_REG_ ? same_file(c, OLD, &c->st, next, f) : 0;
                if (same < 0) goto out;
                if (!same) { no(c, "\"%s\" is on the Data volume already and is different", f->path); goto out; }
                break;
            }
            if (next && !dir) { no(c, "\"%s\" in \"%s\" is not a folder on the Data volume", name, f->path); goto out; }
            if (!next) {
                if (n == HV_APFS_FILES_MAX * 8) { no(c, "too many files at once"); goto out; }
                if (cur < first) {
                    int j = 0;
                    while (j < c->npar && c->par[j].ino != cur) j++;
                    if (j == c->npar) {
                        if (dir_ok(c, cur, cur == 2 ? "/" : f->path) != 0) goto out;
                        c->par[c->npar++] = (Parent){cur, 0, 0, 0};
                    }
                    c->par[j].add++;
                } else for (int j = 0; j < n; j++) if (it[j].id == cur) it[j].kids++;
                Item *m = &it[n++];
                m->id = next = c->next_id++;
                m->parent = cur;
                memcpy(m->name, name, l + 1);
                m->dir = !last;
                m->f = f;
                if (last) c->files_new++;
                else c->dirs_new++;
            }
            if (last) break;
            cur = next;
            p += l + 1;
        }
    }
    for (int i = 0; i < n; i++)
        if (plan_item(c, &it[i]) != 0) goto out;
    r = 0;
out:
    free(it);
    return r;
}

/* ---- changing the trees, in memory ---- */

/* Takes a free block: its bit in the chunk's bitmap, and the three counts of free blocks above it. */
static int take_block(Ctx *c, uint64_t *addr) {
    State *s = &c->st;
    uint32_t cibs = g32(s->sm + 64), off = g32(s->sm + 80);
    if (g64(s->sm + 72) < 4096) return no(c, "the disk is full");
    for (uint32_t i = 0; i < cibs; i++) {
        uint64_t cib = g64(s->sm + off + 8 * i);
        uint8_t b[BS], bm[BS];
        if (rd(c, NEW, cib, b) != 0) return -1;
        uint32_t n = g32(b + 36);
        if (!sum_ok(b, BS) || g32(b + 24) != OT_CIB || g64(b + 8) != cib || g32(b + 32) != i || n > (BS - 40) / 32)
            return no(c, "the disk's list of free space is damaged");
        for (uint32_t j = 0; j < n; j++) {
            const uint8_t *e = b + 40 + 32 * j;
            uint32_t blocks = g32(e + 16) & 0xfffff, freeb = g32(e + 20) & 0xfffff;
            uint64_t start = g64(e + 8), at = g64(e + 24);
            if (!at || !freeb) continue; /* a chunk that was never used has no bitmap yet */
            if (blocks > 8 * BS || start % (8 * BS) || start + blocks > c->nblocks) return no(c, "the disk's list of free space is damaged");
            if (rd(c, NEW, at, bm) != 0) return -1;
            if ((uint32_t)popcount_free(bm, blocks) != freeb) return no(c, "the disk's list of free space does not add up");
            uint32_t bit = 0;
            while (bm[bit / 8] >> (bit % 8) & 1) bit++;
            *addr = start + bit;
            if ((*addr >= c->desc_base && *addr < c->desc_base + c->desc_n) || (*addr >= c->data_base && *addr < c->data_base + c->data_n) || *addr == 0)
                return no(c, "the disk's list of free space is wrong");
            uint8_t *w = touch(c, at);
            if (!w) return -1;
            w[bit / 8] |= (uint8_t)(1u << (bit % 8));
            if (!(w = touch(c, cib))) return -1;
            p32(w + 40 + 32 * j + 20, g32(e + 20) - 1);
            seal(w);
            p64(s->sm + 72, g64(s->sm + 72) - 1);
            p64(s->sm, fletcher(s->sm, s->sm_size));
            if (!(w = touch(c, s->sm_addr))) return -1;
            memcpy(w, s->sm, BS);
            c->allocated++;
            if (!touch(c, *addr)) return -1;
            changed(c, *addr)->fresh = 1;
            memset(changed(c, *addr)->cur, 0, BS);
            return 0;
        }
    }
    return no(c, "the disk has no free block where it could be taken");
}

static uint32_t toc_size(int kind, int leaf, uint32_t n) {
    /* Fixed-size records: room for as many as fit. Otherwise eight entries at a time, as macOS does it. */
    if (kind == T_OMAP) return (BS - NODE_DATA) / (16 + (leaf ? 16 : 8) + 4) * 4;
    return (n + 7) / 8 * 8 * 8;
}
static int fits(int kind, int leaf, int root, const Rec *r, uint32_t n) {
    uint32_t used = NODE_DATA + (root ? FOOTER : 0) + toc_size(kind, leaf, n);
    if (kind == T_OMAP && n * 4 > toc_size(kind, leaf, n)) return 0;
    for (uint32_t i = 0; i < n && used <= BS; i++) used += r[i].kl + r[i].vl;
    return used <= BS;
}

/* Writes a node anew with these records (which must not lie in it), without gaps. Header and footer stay. */
static void build(int kind, uint8_t *b, const Rec *r, uint32_t n) {
    uint32_t flags = g16(b + 32), leaf = flags & BTN_LEAF, end = BS - (flags & BTN_ROOT ? FOOTER : 0), toc = toc_size(kind, leaf != 0, n);
    uint32_t ko = 0, vo = 0, keys = NODE_DATA + toc;
    memset(b + 36, 0, end - 36);
    for (uint32_t i = 0; i < n; i++) {
        vo += r[i].vl;
        if (kind == T_OMAP) p16(b + NODE_DATA + 4 * i, ko), p16(b + NODE_DATA + 4 * i + 2, vo);
        else p16(b + NODE_DATA + 8 * i, ko), p16(b + NODE_DATA + 8 * i + 2, r[i].kl), p16(b + NODE_DATA + 8 * i + 4, vo), p16(b + NODE_DATA + 8 * i + 6, r[i].vl);
        memcpy(b + keys + ko, r[i].k, r[i].kl);
        memcpy(b + end - vo, r[i].v, r[i].vl);
        ko += r[i].kl;
    }
    p32(b + 36, n);
    p16(b + 42, toc);
    p16(b + 44, ko);
    p16(b + 46, end - vo - keys - ko);
    p16(b + 48, 0xffff); /* no holes among the keys or the values */
    p16(b + 52, 0xffff);
    seal(b);
}

static int insert(Ctx *c, Tree *t, const uint8_t *k, uint32_t kl, const uint8_t *v, uint32_t vl);

/* A new, empty node. For the file system tree it also gets a name and its line in the object map. */
static int new_node(Ctx *c, Tree *t, uint16_t flags, uint16_t level, uint64_t xid, uint64_t *oid, uint64_t *addr) {
    if (take_block(c, addr) != 0) return -1;
    if (t->kind == T_FS) {
        uint8_t *sb = touch(c, c->st.sb_addr);
        if (!sb) return -1;
        *oid = g64(sb + 88);
        /* The node counts as made when the map's leaf it goes into was last written: a map's node is never
           older than what it lists. */
        uint8_t key[16], val[16] = {0};
        Node *n = malloc(sizeof *n);
        Path p;
        uint32_t pos;
        if (!n) return no(c, "out of memory");
        p64(key, *oid);
        p64(key + 8, c->st.xid);
        int r = find(c, NEW, &c->st.omap, key, 16, &p, n, &pos);
        xid = n->xid;
        free(n);
        if (r < 0) return -1;
        if (r > 0) return no(c, "the disk's object map holds an object twice");
        p64(sb + 88, *oid + 1);
        seal(sb);
        p64(key + 8, xid);
        p32(val + 4, BS);
        p64(val + 8, *addr);
        if (insert(c, &c->st.omap, key, 16, val, 16) != 0) return -1;
        Omap *m = &c->st.map;
        if (c->nadded == (int)(sizeof c->added / sizeof *c->added)) return no(c, "too many changes at once");
        c->added[c->nadded++] = (Mapping){*oid, xid, *addr};
        if (m->n == m->cap) {
            size_t cap = m->cap ? m->cap * 2 : 1024;
            Mapping *e = realloc(m->e, cap * sizeof *e);
            if (!e) return no(c, "out of memory");
            m->e = e, m->cap = cap;
        }
        m->e[m->n++] = (Mapping){*oid, xid, *addr}; /* the highest number so far: stays sorted */
        c->fs_nodes++;
    } else {
        *oid = *addr;
        c->omap_nodes++;
    }
    uint8_t *b = changed(c, *addr)->cur;
    p64(b + 8, *oid);
    p64(b + 16, xid);
    p32(b + 24, OT_BTREE_NODE | (t->kind == T_OMAP ? OT_PHYSICAL : 0));
    p32(b + 28, t->kind == T_OMAP ? SUB_OMAP : SUB_FSTREE);
    p16(b + 32, flags);
    p16(b + 34, level);
    return 0;
}

/* Where to cut n records that do not fit one node: into two halves, or, when a very big record stands in
   the way, into as many pieces as it takes. cut[i] is the first record of piece i + 1. */
static int cuts(int kind, int leaf, const Rec *r, uint32_t n, uint32_t *cut, int max) {
    uint32_t total = 0, left = 0, best = 0, best_d = ~0u;
    for (uint32_t i = 0; i < n; i++) total += r[i].kl + r[i].vl + 8;
    for (uint32_t i = 1; i < n; i++) {
        left += r[i - 1].kl + r[i - 1].vl + 8;
        uint32_t right = total - left, d = left > right ? left - right : right - left;
        if (d < best_d && fits(kind, leaf, 0, r, i) && fits(kind, leaf, 0, r + i, n - i)) best = i, best_d = d;
    }
    if (best) { cut[0] = best; return 1; }
    int k = 0;
    for (uint32_t from = 0, i = 1; i < n; i++) {
        if (fits(kind, leaf, 0, r + from, i - from + 1)) continue;
        if (k == max) return -1;
        cut[k++] = from = i;
    }
    return k;
}

/* Gives the node at depth lv of the path these records, splitting it and the ones above as needed. */
static int store(Ctx *c, Tree *t, Path *p, int lv, const Rec *r, uint32_t n, uint64_t *made) {
    uint8_t *b = touch(c, p->at[lv].addr);
    if (!b) return -1;
    uint16_t level = g16(b + 34), flags = g16(b + 32);
    int leaf = level == 0;
    if (fits(t->kind, leaf, lv == 0, r, n)) { build(t->kind, b, r, n); return 0; }
    uint64_t oid, addr, xid = g64(b + 16);
    uint8_t ptr[8][8];
    if (lv == 0) {
        /* The root keeps its place and its name: what it held moves into a node below it. */
        if (p->n == MAX_DEPTH) return no(c, "the disk's file system tree is too deep");
        flags &= (uint16_t)~BTN_ROOT;
        if (new_node(c, t, flags, level, xid, &oid, &addr) != 0) return -1;
        ++*made;
        p64(ptr[0], oid);
        Rec one = {r[0].k, ptr[0], r[0].kl, 8};
        p16(b + 32, (g16(b + 32) & ~BTN_LEAF));
        p16(b + 34, level + 1u);
        build(t->kind, b, &one, 1);
        memmove(&p->at[1], &p->at[0], (size_t)p->n * sizeof p->at[0]);
        p->n++;
        p->at[0].at = 0;
        p->at[1].addr = addr;
        lv = 1;
        b = changed(c, addr)->cur;
    }
    uint32_t cut[8];
    int k = cuts(t->kind, leaf, r, n, cut, 7);
    if (k <= 0) return no(c, "a file is too big for the disk's file system tree");
    /* The parent as it is, plus a line for each new piece. */
    Node *up = malloc(sizeof *up);
    Rec *pr = malloc(sizeof *pr * (BS / 8 + 8));
    int res = -1;
    if (!up || !pr) { no(c, "out of memory"); goto out; }
    if (rd(c, NEW, p->at[lv - 1].addr, up->b) != 0) goto out;
    up->addr = p->at[lv - 1].addr;
    if (node_parse(c, t, up) != 0) goto out;
    uint32_t pn = 0;
    for (uint32_t i = 0; i < up->nk; i++) {
        const uint8_t *pk, *pv;
        uint32_t pkl, pvl;
        if (node_rec(c, up, i, &pk, &pkl, &pv, &pvl) != 0) goto out;
        pr[pn++] = (Rec){(uint8_t *)(uintptr_t)pk, (uint8_t *)(uintptr_t)pv, pkl, pvl};
        if (i != p->at[lv - 1].at) continue;
        for (int j = 0; j < k; j++) {
            uint32_t from = cut[j], to = j + 1 < k ? cut[j + 1] : n;
            if (new_node(c, t, flags, level, xid, &oid, &addr) != 0) goto out;
            ++*made;
            build(t->kind, changed(c, addr)->cur, r + from, to - from);
            p64(ptr[j], oid);
            pr[pn++] = (Rec){r[from].k, ptr[j], r[from].kl, 8};
        }
    }
    build(t->kind, b, r, cut[0]);
    res = store(c, t, p, lv - 1, pr, pn, made);
out:
    free(up);
    free(pr);
    return res;
}

static int insert(Ctx *c, Tree *t, const uint8_t *k, uint32_t kl, const uint8_t *v, uint32_t vl) {
    Node *n = malloc(sizeof *n);
    Rec *r = malloc(sizeof *r * (BS / 8 + 8));
    Path p;
    uint32_t pos = 0;
    uint64_t made = 0;
    int res = -1;
    if (!n || !r) { no(c, "out of memory"); goto out; }
    int f = find(c, NEW, t, k, kl, &p, n, &pos);
    if (f < 0) goto out;
    if (f > 0) { no(c, "a record to add is there already"); goto out; }
    if (pos == 0 && n->nk) { no(c, "the Data volume has no root folder"); goto out; } /* nothing sorts before that */
    for (uint32_t i = 0, j = 0; i <= n->nk; i++) {
        if (i == pos) { r[i] = (Rec){(uint8_t *)(uintptr_t)k, (uint8_t *)(uintptr_t)v, kl, vl}; continue; }
        const uint8_t *nk, *nv;
        if (node_rec(c, n, j++, &nk, &r[i].kl, &nv, &r[i].vl) != 0) goto out;
        r[i].k = (uint8_t *)(uintptr_t)nk, r[i].v = (uint8_t *)(uintptr_t)nv;
    }
    if (store(c, t, &p, p.n - 1, r, n->nk + 1, &made) != 0) goto out;
    uint8_t *root = touch(c, t->root);
    if (!root) goto out;
    uint8_t *foot = root + BS - FOOTER;
    if (g32(foot + 16) < kl) p32(foot + 16, kl);
    if (g32(foot + 20) < vl) p32(foot + 20, vl);
    p64(foot + 24, g64(foot + 24) + 1);
    p64(foot + 32, g64(foot + 32) + made);
    seal(root);
    res = 0;
out:
    free(n);
    free(r);
    return res;
}

static int change(Ctx *c) {
    State *s = &c->st;
    for (int i = 0; i < c->nins; i++)
        if (insert(c, &s->fs, c->ins[i].k, c->ins[i].kl, c->ins[i].v, c->ins[i].vl) != 0) return -1;
    /* The folders that got something new: how much is in them, and when they changed. */
    for (int i = 0; i < c->npar; i++) {
        uint8_t key[8];
        Path p;
        uint32_t pos, kl, vl;
        const uint8_t *k, *v;
        p64(key, FSKEY(c->par[i].ino, REC_INODE));
        Node *n = malloc(sizeof *n);
        if (!n) return no(c, "out of memory");
        int r = find(c, NEW, &s->fs, key, 8, &p, n, &pos);
        if (r == 1) r = node_rec(c, n, pos, &k, &kl, &v, &vl);
        else if (r == 0) r = no(c, "a folder of the Data volume is missing");
        size_t at = r == 0 ? (size_t)(v - n->b) : 0;
        uint64_t addr = n->addr;
        free(n);
        if (r != 0) return -1;
        uint8_t *b = touch(c, addr);
        if (!b) return -1;
        uint8_t *in = b + at;
        p64(in + 24, c->now);
        p64(in + 32, c->now);
        p32(in + 56, g32(in + 56) + c->par[i].add);
        p32(in + 64, g32(in + 64) + c->par[i].add);
        seal(b);
    }
    /* The volume's totals. */
    uint8_t *v = touch(c, s->vol_addr);
    if (!v) return -1;
    p64(v + 0xb0, c->next_id);
    p64(v + 0xb8, g64(v + 0xb8) + c->files_new);
    p64(v + 0xc0, g64(v + 0xc0) + c->dirs_new);
    if (g64(v + 0x100) < c->now) p64(v + 0x100, c->now);
    if (c->allocated) {
        uint64_t quota = g64(v + 0x50), used = g64(v + 0x58) + c->allocated;
        if (g64(v + 0x48)) return no(c, "the Data volume has space set aside for it");
        if (quota && used > quota) return no(c, "the Data volume is full");
        p64(v + 0x58, used);
        p64(v + 0xe0, g64(v + 0xe0) + c->allocated);
        /* Block 0 is a copy of the superblock after a clean stop. Keep it one. */
        uint8_t z[BS], y[BS];
        if (rd(c, OLD, 0, z) != 0) return -1;
        memcpy(y, z, BS);
        memcpy(y, s->sb, 8);              /* the checksum */
        memcpy(y + 984, s->sb + 984, 256); /* counters of checksums made: may be a few apart */
        if (memcmp(y, s->sb, BS) == 0) {
            const uint8_t *sb = touch(c, s->sb_addr);
            uint8_t *w = touch(c, 0);
            if (!sb || !w) return -1;
            p64(w + 88, g64(sb + 88));
            seal(w);
        }
    }
    seal(v);
    return 0;
}

/* ---- the proof, before anything is written ---- */

static Parent *is_parent(Ctx *c, uint64_t ino) {
    for (int i = 0; i < c->npar; i++)
        if (c->par[i].ino == ino) return &c->par[i];
    return NULL;
}

/* Reads both trees through side by side: the new one has to be the old one, plus the planned records, with
   the folders' totals changed and nothing else. */
static int prove_files(Ctx *c, const State *was, const State *is) {
    Walk *o = malloc(sizeof *o), *n = malloc(sizeof *n);
    const uint8_t *ok, *ov, *nk, *nv;
    uint32_t okl = 0, ovl = 0, nkl = 0, nvl = 0;
    uint64_t limit = g64(was->vol + 0xb0);
    int ins = 0, r = -1, a, b;
    if (!o || !n) { free(o); free(n); return no(c, "out of memory"); }
    o->depth = n->depth = 0;
    if (walk_start(o, c, OLD, &was->fs, was->xid) != 0 || walk_start(n, c, NEW, &is->fs, is->xid) != 0) goto out;
    a = walk_next(o, &ok, &okl, &ov, &ovl);
    for (;;) {
        if (a < 0 || (b = walk_next(n, &nk, &nkl, &nv, &nvl)) < 0) goto out;
        if (a == 0 && b == 0) break;
        if (a == 1 && b == 1 && okl == nkl && memcmp(ok, nk, nkl) == 0) {
            uint64_t id = g64(ok) & ID_MASK;
            int type = (int)(g64(ok) >> 60);
            Parent *p = is_parent(c, id);
            if (type == REC_INODE && id >= limit) { no(c, "the Data volume uses a file number that is still free"); goto out; }
            if (type == REC_DREC && p) p->seen++;
            if (type == REC_INODE && p) {
                uint8_t x[BS];
                if (ovl != nvl || ovl < 92 || ovl > BS) { no(c, "the changed file system did not pass its check (folder)"); goto out; }
                memcpy(x, ov, ovl);
                p->had = g32(x + 56);
                p64(x + 24, c->now);
                p64(x + 32, c->now);
                p32(x + 56, g32(x + 56) + p->add);
                p32(x + 64, g32(x + 64) + p->add);
                if (memcmp(x, nv, nvl) != 0) { no(c, "the changed file system did not pass its check (folder)"); goto out; }
            } else if (ovl != nvl || memcmp(ov, nv, nvl) != 0) { no(c, "the changed file system did not pass its check (record)"); goto out; }
            a = walk_next(o, &ok, &okl, &ov, &ovl);
            continue;
        }
        if (b == 1 && ins < c->nins && nkl == c->ins[ins].kl && nvl == c->ins[ins].vl && memcmp(nk, c->ins[ins].k, nkl) == 0 &&
            memcmp(nv, c->ins[ins].v, nvl) == 0) { ins++; continue; }
        no(c, "the changed file system did not pass its check (order)");
        goto out;
    }
    if (ins != c->nins) { no(c, "the changed file system did not pass its check (missing)"); goto out; }
    for (int i = 0; i < c->npar; i++)
        if (c->par[i].had != c->par[i].seen) { no(c, "a folder of the Data volume does not hold what it says"); goto out; }
    r = 0;
out:
    walk_end(o);
    walk_end(n);
    free(o);
    free(n);
    return r;
}

/* Every count of free blocks, on the disk as it will be. */
static int prove_space(Ctx *c, const State *is) {
    uint32_t cibs = g32(is->sm + 64), off = g32(is->sm + 80);
    uint64_t next = 0, freeb = 0;
    uint8_t b[BS], bm[BS];
    int fresh = 0;
    for (uint32_t i = 0; i < cibs; i++) {
        uint64_t cib = g64(is->sm + off + 8 * i);
        if (rd(c, NEW, cib, b) != 0) return -1;
        uint32_t n = g32(b + 36);
        if (!sum_ok(b, BS) || g32(b + 24) != OT_CIB || g64(b + 8) != cib || g32(b + 32) != i || n > (BS - 40) / 32) return no(c, "the disk's list of free space is damaged");
        for (uint32_t j = 0; j < n; j++) {
            const uint8_t *e = b + 40 + 32 * j;
            uint32_t blocks = g32(e + 16) & 0xfffff, f = g32(e + 20) & 0xfffff;
            uint64_t at = g64(e + 24);
            if (g64(e + 8) != next || blocks > 8 * BS || f > blocks) return no(c, "the disk's list of free space is damaged");
            if (!at && f != blocks) return no(c, "the disk's list of free space is damaged");
            for (int q = 0; q < c->nblk; q++) {
                Block *k = &c->blk[q];
                if (!k->fresh || k->addr < next || k->addr >= next + blocks) continue;
                Block *m = at ? changed(c, at) : NULL;
                uint64_t bit = k->addr - next;
                if (!m || (m->old[bit / 8] >> (bit % 8) & 1) || !(m->cur[bit / 8] >> (bit % 8) & 1)) return no(c, "the changed file system did not pass its check (space)");
                fresh++;
            }
            if (at && changed(c, at)) {
                if (rd(c, NEW, at, bm) != 0) return -1;
                if ((uint32_t)popcount_free(bm, blocks) != f) return no(c, "the changed file system did not pass its check (space)");
            }
            next += blocks;
            freeb += f;
        }
    }
    if (next != c->nblocks || freeb != g64(is->sm + 72) || fresh != (int)c->allocated) return no(c, "the disk's list of free space does not add up");
    return 0;
}

static int prove(Ctx *c, const State *was, const HvApfsFile *files, int count) {
    State is;
    int r = state_load(c, NEW, &is);
    if (r != 0) { state_free(&is); return r < 0 ? -1 : no(c, "the changed file system did not pass its check (volume)"); }
    is.fs.om = &is.map;
    r = -1;
    /* The object map: the old one plus the new nodes, which come last because their numbers are new. */
    size_t extra = (size_t)c->nadded;
    if (is.xid != was->xid || is.sb_addr != was->sb_addr || is.vol_addr != was->vol_addr || is.map.n != was->map.n + extra ||
        memcmp(is.map.e, was->map.e, was->map.n * sizeof *was->map.e) != 0 || (extra && memcmp(is.map.e + was->map.n, c->added, extra * sizeof *c->added) != 0)) {
        no(c, "the changed file system did not pass its check (map)");
        goto out;
    }
    if (g64(is.vol + 0xb0) != g64(was->vol + 0xb0) + c->files_new + c->dirs_new || g64(is.vol + 0x58) != g64(was->vol + 0x58) + c->allocated ||
        (int)c->allocated != c->fs_nodes + c->omap_nodes || g64(is.sb + 88) != g64(was->sb + 88) + (uint64_t)c->fs_nodes) {
        no(c, "the changed file system did not pass its check (totals)");
        goto out;
    }
    if (prove_files(c, was, &is) != 0 || prove_space(c, &is) != 0) goto out;
    /* And the files, looked up by name the way macOS would. */
    for (int i = 0; i < count; i++) {
        uint64_t cur = 2;
        for (const char *p = files[i].path + 1;;) {
            size_t l = strcspn(p, "/");
            char name[256];
            Entry e;
            memcpy(name, p, l);
            name[l] = 0;
            int f = find_entry(c, NEW, &is, cur, name, &e);
            if (f < 0) goto out;
            if (!f || e.type != (p[l] ? DT_DIR_ : DT_REG_)) { no(c, "the changed file system did not pass its check (path)"); goto out; }
            cur = e.id;
            if (!p[l]) break;
            p += l + 1;
        }
        int same = same_file(c, NEW, &is, cur, &files[i]);
        if (same < 0) goto out;
        if (!same) { no(c, "the changed file system did not pass its check (contents)"); goto out; }
    }
    r = 0;
out:
    state_free(&is);
    return r;
}

/* ---- writing, and taking it back ---- */

/* The undo file: 64 bytes (a checksum over all of it, magic, how many blocks, the checkpoint, the container and
   its UUID), then for each block its place in the image and what was there. It appears under its name only
   once it is complete and on the disk. */
#define UNDO_MAGIC "HVAPFSU1"

static int undo_path(const char *disk, const char *end, char *out, size_t n) {
    int l = snprintf(out, n, "%s%s", disk, end);
    return l > 0 && (size_t)l < n ? 0 : -1;
}
static void sync_dir(const char *path) {
    char dir[4096];
    const char *s = strrchr(path, '/');
    if (s && (size_t)(s - path) < sizeof dir) memcpy(dir, path, (size_t)(s - path)), dir[s - path] = 0;
    int fd = open(s ? (s == path ? "/" : dir) : ".", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) { flush(fd); close(fd); }
}

static int write_out(Ctx *c, const char *disk) {
    char undo[4096], tmp[4096];
    if (undo_path(disk, ".apfs-undo", undo, sizeof undo) != 0 || undo_path(disk, ".apfs-undo.tmp", tmp, sizeof tmp) != 0) return no(c, "the disk's path is too long");
    size_t len = 64 + (size_t)c->nblk * (8 + BS);
    uint8_t *j = calloc(1, len), b[BS];
    int fd = -1, r = -1, wrote = 0;
    if (!j) return no(c, "out of memory");
    memcpy(j + 8, UNDO_MAGIC, 8);
    p64(j + 16, (uint64_t)c->nblk);
    p64(j + 24, c->st.xid);
    p64(j + 32, c->base);
    p64(j + 40, c->size);
    memcpy(j + 48, c->uuid, 16);
    for (int i = 0; i < c->nblk; i++) {
        p64(j + 64 + (size_t)i * (8 + BS), c->base + c->blk[i].addr * BS);
        memcpy(j + 72 + (size_t)i * (8 + BS), c->blk[i].old, BS);
    }
    p64(j, fletcher(j, len));
    STEP();
    fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    int saved = fd >= 0 && write_all(fd, j, len, 0) == 0 && flush(fd) == 0;
    if (fd >= 0 && close(fd) != 0) saved = 0;
    fd = -1;
    STEP();
    if (!saved || rename(tmp, undo) != 0) { unlink(tmp); no(c, "there is no room to prepare the change: %s", strerror(errno)); goto out; }
    sync_dir(undo);

    fd = open(disk, O_RDWR | O_CLOEXEC);
    if (fd < 0) { no(c, "the disk could not be opened for writing: %s", strerror(errno)); goto back; }
    for (int i = 0; i < c->nblk; i++)
        if (read_all(fd, b, BS, c->base + c->blk[i].addr * BS) != 0 || memcmp(b, c->blk[i].old, BS) != 0) { no(c, "something else is changing the disk"); goto back; }
    /* New blocks first: should the iPad be out of space, that shows before anything in use has changed. */
    for (int pass = 1; pass >= 0; pass--)
        for (int i = 0; i < c->nblk; i++) {
            Block *k = &c->blk[i];
            if (k->fresh != pass) continue;
            STEP();
            wrote = 1;
            if (write_all(fd, k->cur, BS, c->base + k->addr * BS) != 0) { no(c, "the disk could not be written: %s", strerror(errno)); goto back; }
        }
    STEP();
    if (flush(fd) != 0) { no(c, "the disk could not be written: %s", strerror(errno)); goto back; }
    for (int i = 0; i < c->nblk; i++)
        if (read_all(fd, b, BS, c->base + c->blk[i].addr * BS) != 0 || memcmp(b, c->blk[i].cur, BS) != 0) { no(c, "the disk did not keep what was written"); goto back; }
    STEP();
    r = 0;
back:
    if (r != 0 && wrote) {
        int bad = 0;
        for (int i = 0; i < c->nblk; i++)
            if (write_all(fd, c->blk[i].old, BS, c->base + c->blk[i].addr * BS) != 0 && !c->blk[i].fresh) bad = 1;
        if (flush(fd) != 0) bad = 1;
        if (bad) goto out; /* the undo file stays: hv_apfs_recover tries again */
    }
    unlink(undo);
    sync_dir(undo);
out:
    if (fd >= 0) close(fd);
    free(j);
    return r;
}

int hv_apfs_undo_pending(const char *disk) {
    char undo[4096];
    return undo_path(disk, ".apfs-undo", undo, sizeof undo) == 0 && access(undo, F_OK) == 0;
}

int hv_apfs_recover(const char *disk, char *why, size_t why_len) {
    Ctx *c = calloc(1, sizeof *c);
    char undo[4096], tmp[4096];
    uint8_t *j = NULL, b[BS];
    int fd = -1, r = -1;
    struct stat st, ds;
    if (why && why_len) why[0] = 0;
    if (!c) return -1;
    c->why = why, c->why_len = why_len;
    if (undo_path(disk, ".apfs-undo", undo, sizeof undo) != 0 || undo_path(disk, ".apfs-undo.tmp", tmp, sizeof tmp) != 0) { no(c, "the disk's path is too long"); goto out; }
    if (access(tmp, F_OK) == 0) unlink(tmp); /* never got as far as the disk */
    fd = open(undo, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        if (errno == ENOENT) r = 0;
        else no(c, "the undo file could not be opened: %s", strerror(errno));
        goto out;
    }
    if (fstat(fd, &st) != 0 || st.st_size < 64 || st.st_size > 64 << 20 || !(j = malloc((size_t)st.st_size)) || read_all(fd, j, (size_t)st.st_size, 0) != 0) {
        no(c, "the undo file could not be read");
        goto out;
    }
    close(fd);
    fd = -1;
    size_t len = (size_t)st.st_size;
    uint64_t n = g64(j + 16);
    if (memcmp(j + 8, UNDO_MAGIC, 8) != 0 || n > len / (8 + BS) || len != 64 + n * (8 + BS) || !sum_ok(j, len)) { no(c, "the undo file is damaged"); goto out; }
    uint64_t base = g64(j + 32);
    if ((fd = open(disk, O_RDWR | O_CLOEXEC)) < 0) {
        if (errno == ENOENT) { unlink(undo); r = 0; } /* the Mac it was for is gone */
        else no(c, "the disk could not be opened for writing: %s", strerror(errno));
        goto out;
    }
    /* Only the container it was made for, in the state it was made for: a newer checkpoint means that the Mac
       has run since. Its size says nothing: the disk may have been made bigger before the first start. */
    if (fstat(fd, &ds) != 0) { no(c, "the disk could not be read"); goto out; }
    int ours = (uint64_t)ds.st_size >= BS && base <= (uint64_t)ds.st_size - BS;
    if (ours && read_all(fd, b, BS, base) != 0) { no(c, "the disk could not be read"); goto out; }
    for (uint64_t i = 0; ours && i < n; i++) /* block 0 as it was, should it be cut short right now */
        if (g64(j + 64 + i * (8 + BS)) == base) memcpy(b, j + 72 + i * (8 + BS), BS);
    if (ours && (g32(b + 32) != 0x4253584eu || g32(b + 36) != BS || !sum_ok(b, BS) || memcmp(b + 72, j + 48, 16) != 0)) ours = 0;
    if (ours) {
        uint64_t desc = g64(b + 112), top = 0;
        uint32_t dn = g32(b + 104);
        for (uint32_t i = 0; i < dn && dn <= 1 << 16; i++) {
            if (read_all(fd, b, BS, base + (desc + i) * BS) != 0) { no(c, "the disk could not be read"); goto out; }
            if (g32(b + 24) != OT_NXSB || g32(b + 32) != 0x4253584eu || !sum_ok(b, BS) || memcmp(b + 72, j + 48, 16) != 0) continue;
            if (g64(b + 16) > top) top = g64(b + 16);
        }
        if (top > g64(j + 24)) ours = 0;
    }
    if (ours) {
        for (uint64_t i = 0; i < n; i++) {
            STEP();
            if (g64(j + 64 + i * (8 + BS)) > (uint64_t)ds.st_size - BS || write_all(fd, j + 72 + i * (8 + BS), BS, g64(j + 64 + i * (8 + BS))) != 0) {
                no(c, "the disk could not be put back: %s", strerror(errno));
                goto out;
            }
        }
        STEP();
        if (flush(fd) != 0) { no(c, "the disk could not be put back: %s", strerror(errno)); goto out; }
        STEP();
    }
    unlink(undo);
    sync_dir(undo);
    r = 0;
out:
    if (fd >= 0) close(fd);
    free(j);
    free(c);
    return r;
}

/* ---- all of it ---- */

static int add(const char *disk, const HvApfsFile *files, int count, int write, char *why, size_t why_len) {
    if (why && why_len) why[0] = 0;
#ifdef HV_APFS_TEST
    test_step = 0;
    memset(&hv_apfs_stats, 0, sizeof hv_apfs_stats);
#endif
    if (write && hv_apfs_recover(disk, why, why_len) != 0) return -1;
    Ctx *c = calloc(1, sizeof *c);
    State was = {0};
    struct timespec ts;
    int r = -1;
    if (!c) return -1;
    c->fd = -1;
    c->why = why, c->why_len = why_len;
    if (count < 0 || count > HV_APFS_FILES_MAX || (count && !files)) { no(c, "too many files at once"); goto out; }
    if (!write && hv_apfs_undo_pending(disk)) { no(c, "an earlier change to the disk was cut short"); goto out; }
    if (open_disk(c, disk) != 0) goto out;
    clock_gettime(CLOCK_REALTIME, &ts);
    c->now = (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
    if (plan(c, files, count) != 0) goto out;
    if (c->nins == 0) { r = 0; goto out; } /* all there already */
    /* A second copy of what was found, to hold the result against. */
    if (state_load(c, OLD, &was) != 0) goto out;
    was.fs.om = &was.map;
    if (change(c) != 0 || prove(c, &was, files, count) != 0) goto out;
#ifdef HV_APFS_TEST
    hv_apfs_stats = (HvApfsStats){c->nblk, c->fs_nodes, c->omap_nodes, c->nins};
#endif
    r = write ? write_out(c, disk) : 0;
out:
    if (c->fd >= 0) close(c->fd);
    for (int i = 0; i < c->nblk; i++) free(c->blk[i].old);
    for (int i = 0; i < c->nins; i++) free(c->ins[i].k);
    free(c->blk);
    state_free(&c->st);
    state_free(&was);
    free(c);
    return r;
}

int hv_apfs_add(const char *disk, const HvApfsFile *files, int count, char *why, size_t why_len) {
    return add(disk, files, count, 1, why, why_len);
}
int hv_apfs_check(const char *disk, const HvApfsFile *files, int count, char *why, size_t why_len) {
    return add(disk, files, count, 0, why, why_len);
}
