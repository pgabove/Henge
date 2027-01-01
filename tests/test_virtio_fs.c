/* devices/virtio_fs.c behind the real queues (devices/virtio.c), with a stand-in for the machine: no Mac, no CPU. FUSE
   requests as Apple's driver sends them, what must not lead out of the folder, saving and putting back, a machine
   paused with requests waiting, and a driver that resets the device. Runs on macOS (make test-virtio-fs) and on Linux:
     clang -std=c11 -D_GNU_SOURCE -g -fsanitize=address,undefined -Icore -Ihost -Idevices \
       -include tests/darwin_files_shim.h tests/test_virtio_fs.c devices/virtio_fs.c devices/virtio.c -pthread */
#include "virtio_fs.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int failures, checks;
#define CHECK(x) do { checks++; if (!(x)) { failures++; fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); } } while (0)

/* ---- the machine ---- */

#define RAM_PA 0x70000000ull
#define RAM_BYTES (64u << 20)
static uint8_t *mem;
static int irq;
static pthread_t guest;
static int held, hold; /* workers waiting in the middle of a request, while hold is set */
void *hv_phys_ptr(HvMachine *m, uint64_t pa, uint64_t len) {
    (void)m;
    if (__atomic_load_n(&hold, __ATOMIC_ACQUIRE) && !pthread_equal(pthread_self(), guest)) {
        __atomic_add_fetch(&held, 1, __ATOMIC_RELEASE);
        while (__atomic_load_n(&hold, __ATOMIC_ACQUIRE)) usleep(200);
        __atomic_sub_fetch(&held, 1, __ATOMIC_RELEASE);
    }
    return pa >= RAM_PA && len <= RAM_BYTES && pa - RAM_PA <= RAM_BYTES - len ? mem + (pa - RAM_PA) : NULL;
}
void hv_dma_written(HvMachine *m, uint64_t pa, uint64_t len) { (void)m, (void)pa, (void)len; }
void hv_machine_wake(HvMachine *m) { (void)m; }
void hv_pci_init(HvPciDev *d, uint16_t vendor, uint16_t device, uint32_t class_rev, uint16_t sub_vendor, uint16_t sub_id) {
    (void)class_rev, (void)sub_vendor, (void)sub_id;
    memcpy(d->config, &vendor, 2), memcpy(d->config + 2, &device, 2);
}
void hv_pci_add_bar(HvPciDev *d, int bar, uint64_t size, int is64) { (void)d, (void)bar, (void)size, (void)is64; }
int hv_pcie_attach(HvPcie *p, HvPciDev *d) { return d->bus = p, 0; }
void hv_pci_set_intx(HvPciDev *d, int level) { d->intx = level, irq = level; }

/* ---- the guest's driver ---- */

static HvMachine machine;
static HvPcie bus;
static HvVirtioFs *f;
static uint64_t next_unique;
enum { Q_BYTES = 0x8000, AVAIL = 0x4000, USED = 0x6000, SLOT = 0x140000, SLOTS = 32 };
#define QUEUE(q) (RAM_PA + (uint64_t)(q) * Q_BYTES)
#define REQ(slot) (RAM_PA + 0x100000 + (uint64_t)(slot) * SLOT) /* a slot: the request, and from its middle the reply */
#define REP(slot) (REQ(slot) + 0x10000)
static uint8_t *ram(uint64_t pa) { return hv_phys_ptr(&machine, pa, 1); }

static void wr(uint64_t off, uint64_t v, unsigned size) { f->vio.pci.bar_write(&f->vio.pci, 4, off, v, size); }
static uint64_t rd(uint64_t off, unsigned size) { return f->vio.pci.bar_read(&f->vio.pci, 4, off, size); }
static void driver_reset(void) { wr(0x14, 0, 1); }
static void driver_up(void) {
    memset(mem, 0, 2 * Q_BYTES);
    wr(0x14, 1, 1), wr(0x14, 3, 1);
    wr(0x08, 1, 4), wr(0x0c, 1, 4); /* VERSION_1 */
    wr(0x14, 11, 1);
    for (int q = 0; q < 2; q++) {
        wr(0x16, (uint64_t)q, 2);
        wr(0x18, 256, 2);
        wr(0x20, QUEUE(q), 8), wr(0x28, QUEUE(q) + AVAIL, 8), wr(0x30, QUEUE(q) + USED, 8);
        wr(0x1c, 1, 2);
    }
    wr(0x14, 15, 1);
}
static uint16_t used_idx(int q) {
    uint16_t n;
    memcpy(&n, ram(QUEUE(q) + USED + 2), 2);
    return n;
}
static void desc(int q, int i, uint64_t addr, uint32_t len, uint16_t flags, uint16_t next) {
    uint8_t *d = ram(QUEUE(q)) + 16 * i;
    memcpy(d, &addr, 8), memcpy(d + 8, &len, 4), memcpy(d + 12, &flags, 2), memcpy(d + 14, &next, 2);
}
/* A request in a slot of its own (descriptors 2 * slot and the next), made available; tell: the driver says so too. */
static uint64_t submit(int q, int slot, uint32_t op, uint64_t node, const void *arg, uint32_t arglen, uint32_t cap, int tell) {
    uint32_t in[10] = {40 + arglen, op};
    uint64_t unique = ++next_unique;
    memcpy(in + 2, &unique, 8), memcpy(in + 4, &node, 8);
    memcpy(ram(REQ(slot)), in, 40);
    if (arglen) memcpy(ram(REQ(slot) + 40), arg, arglen);
    memset(ram(REP(slot)), 0xee, 16);
    desc(q, 2 * slot, REQ(slot), 40 + arglen, 1, (uint16_t)(2 * slot + 1));
    desc(q, 2 * slot + 1, REP(slot), 16 + cap, 2, 0);
    uint8_t *avail = ram(QUEUE(q) + AVAIL);
    uint16_t idx, head = (uint16_t)(2 * slot);
    memcpy(&idx, avail + 2, 2);
    memcpy(avail + 4 + 2 * (idx % 256), &head, 2);
    idx++;
    memcpy(avail + 2, &idx, 2);
    if (tell) wr(0x3000 + 4 * (uint64_t)q, (uint64_t)q, 2);
    return unique;
}
static int answered(int q, uint16_t to) {
    for (int i = 0; i < 5000 && used_idx(q) != to; i++) {
        hv_virtio_fs_poll(f);
        if (used_idx(q) != to) usleep(200);
    }
    return used_idx(q) == to;
}
/* The reply's error; 1000 and up: no such reply. */
static int32_t call(uint32_t op, uint64_t node, const void *arg, uint32_t arglen, void *out, uint32_t cap, uint32_t *got) {
    uint16_t to = (uint16_t)(used_idx(1) + 1);
    uint64_t unique = submit(1, 0, op, node, arg, arglen, cap, 1), u;
    if (got) *got = 0;
    if (!answered(1, to)) return 1000;
    uint32_t len;
    int32_t err;
    memcpy(&len, ram(REP(0)), 4), memcpy(&err, ram(REP(0) + 4), 4), memcpy(&u, ram(REP(0) + 8), 8);
    if (u != unique || len < 16 || len > 16 + cap) return 1001;
    if (out) memcpy(out, ram(REP(0) + 16), len - 16);
    if (got) *got = len - 16;
    return err;
}

/* Arguments with a name or two after a fixed part. */
static uint8_t args[1 << 16];
static uint32_t with_names(const void *fixed, uint32_t n, const char *a, const char *b) {
    if (n) memcpy(args, fixed, n);
    memcpy(args + n, a, strlen(a) + 1), n += (uint32_t)strlen(a) + 1;
    if (b) memcpy(args + n, b, strlen(b) + 1), n += (uint32_t)strlen(b) + 1;
    return n;
}
static uint32_t entry_mode;
static uint64_t entry_size;
static int32_t lookup(uint64_t parent, const char *name, uint64_t *id) {
    uint8_t e[128] = {0};
    int32_t err = call(1, parent, args, with_names(NULL, 0, name, NULL), e, sizeof e, NULL);
    memcpy(id, e, 8), memcpy(&entry_size, e + 48, 8), memcpy(&entry_mode, e + 100, 4);
    return err;
}
static uint64_t find(uint64_t parent, const char *name) {
    uint64_t id;
    return lookup(parent, name, &id) ? 0 : id;
}
static int32_t open_node(uint64_t node, uint32_t flags, int dir, uint64_t *fh) {
    uint32_t in[2] = {flags, 0};
    uint64_t o[2] = {0};
    int32_t err = call(dir ? 27 : 14, node, in, 8, o, 16, NULL);
    *fh = o[0];
    return err;
}
static void release(uint64_t node, uint64_t fh, int dir) {
    uint64_t in[3] = {fh};
    CHECK(call(dir ? 29 : 18, node, in, 24, NULL, 0, NULL) == 0);
}
static int32_t create(uint64_t parent, const char *name, uint32_t flags, uint64_t *id, uint64_t *fh) {
    uint32_t in[4] = {flags | 0100, 0644};
    uint64_t o[18] = {0};
    int32_t err = call(35, parent, args, with_names(in, 16, name, NULL), o, sizeof o, NULL);
    *id = o[0], *fh = o[16];
    return err;
}
static int32_t write_fh(uint64_t node, uint64_t fh, uint64_t at, const void *d, uint32_t n) {
    uint64_t in[5] = {fh, at, n};
    uint32_t o[2] = {0};
    memcpy(args, in, 40), memcpy(args + 40, d, n);
    int32_t err = call(16, node, args, 40 + n, o, 8, NULL);
    return err ? err : (int32_t)o[0];
}
static int32_t read_fh(uint64_t node, uint64_t fh, uint64_t at, void *d, uint32_t n) {
    uint64_t in[5] = {fh, at, n};
    uint32_t got;
    int32_t err = call(15, node, in, 40, d, n, &got);
    return err ? err : (int32_t)got;
}
static int listed(uint64_t node, uint64_t fh, const char *name) {
    static uint8_t buf[300];
    int found = 0;
    for (uint64_t off = 0;;) { /* a small buffer: a listing takes several requests */
        uint64_t in[5] = {fh, off, sizeof buf};
        uint32_t n = 0;
        if (call(28, node, in, 40, buf, sizeof buf, &n)) return -1;
        if (!n) return found;
        for (uint32_t at = 0; at + 24 <= n;) {
            uint32_t len;
            memcpy(&off, buf + at + 8, 8), memcpy(&len, buf + at + 16, 4);
            if (len == strlen(name) && !memcmp(buf + at + 24, name, len)) found++;
            at += (24 + len + 7) & ~7u;
        }
    }
}
static int lists(uint64_t node, const char *name) {
    uint64_t fh;
    if (open_node(node, 0, 1, &fh)) return -1;
    int r = listed(node, fh, name);
    release(node, fh, 1);
    return r;
}
typedef struct {
    uint32_t valid, padding;
    uint64_t fh, size, lock_owner, atime, mtime, ctime;
    uint32_t atimensec, mtimensec, ctimensec, mode, unused4, uid, gid, unused5;
} Setattr;
static int32_t setattr(uint64_t node, Setattr s) { return call(4, node, &s, sizeof s, NULL, 104, NULL); }
static void mount_fs(void) {
    uint32_t in[16] = {7, 36, 16384, 0x60000000}, o[16] = {0}, n;
    CHECK(call(26, 0, in, sizeof in, o, sizeof o, &n) == 0 && n == 64);
    CHECK(o[0] == 7 && o[1] == 36 && o[5] == 1u << 20);
}

/* ---- the host's side ---- */

static char share[64], outside[64];
static const char *at(const char *dir, const char *name) {
    static char p[4][256];
    static int i;
    i = (i + 1) % 4;
    snprintf(p[i], sizeof p[i], "%s/%s", dir, name);
    return p[i];
}
static void put(const char *path, const char *text) {
    FILE *h = fopen(path, "w");
    if (!h || fputs(text, h) < 0) exit(2);
    fclose(h);
}
static int holds(const char *path, const char *text) {
    char b[256] = {0};
    FILE *h = fopen(path, "r");
    if (!h) return 0;
    size_t n = fread(b, 1, sizeof b - 1, h);
    fclose(h);
    return n == strlen(text) && !memcmp(b, text, n);
}
static struct stat secret_was;
static void outside_untouched(void) {
    struct stat st;
    CHECK(holds(at(outside, "secret"), "not for the guest"));
    CHECK(!lstat(at(outside, "secret"), &st) && st.st_mode == secret_was.st_mode && st.st_size == secret_was.st_size &&
          st.st_mtime == secret_was.st_mtime && st.st_nlink == 1 && st.st_ino == secret_was.st_ino);
    int n = 0;
    DIR *d = opendir(outside);
    for (struct dirent *e; d && (e = readdir(d));) n++;
    if (d) closedir(d);
    CHECK(n == 3); /* ., .. and the one file */
}

static void test_files(void) {
    uint64_t id, fh, sub;
    char b[64];
    CHECK(lookup(1, "hello.txt", &id) == 0 && id > 1 && S_ISREG(entry_mode) && entry_size == 10);
    CHECK(lookup(1, "missing", &sub) == -2);
    uint64_t attr[13] = {0};
    uint32_t n;
    CHECK(call(3, id, (uint64_t[2]){0}, 16, attr, sizeof attr, &n) == 0 && n == 104 && attr[3] == 10);
    CHECK(open_node(id, 0, 0, &fh) == 0 && read_fh(id, fh, 0, b, 64) == 10 && !memcmp(b, "hello, mac", 10));
    CHECK(read_fh(id, fh, 7, b, 2) == 2 && !memcmp(b, "ma", 2) && read_fh(id, fh, 10, b, 8) == 0);
    release(id, fh, 0);
    CHECK(read_fh(id, fh, 0, b, 64) == -9);

    uint64_t nid, nfh;
    CHECK(create(1, "new.txt", 02, &nid, &nfh) == 0 && nid > 1 && nfh);
    CHECK(write_fh(nid, nfh, 0, "abcdef", 6) == 6 && write_fh(nid, nfh, 2, "XY", 2) == 2);
    CHECK(read_fh(nid, nfh, 0, b, 64) == 6 && !memcmp(b, "abXYef", 6) && holds(at(share, "new.txt"), "abXYef"));
    CHECK(call(20, nid, (uint64_t[2]){nfh}, 16, NULL, 0, NULL) == 0);
    uint64_t sk[3] = {nfh, 0, 2}, where = 0;
    CHECK(call(46, nid, sk, 24, &where, 8, NULL) == 0 && where == 6);
    CHECK(create(1, "new.txt", 02 | 0200, &id, &fh) == -17); /* O_EXCL */

    /* A name is kept up with: renamed by the guest with the file open, and by the iPad. */
    CHECK(lookup(1, "sub", &sub) == 0 && S_ISDIR(entry_mode));
    CHECK(call(12, 1, args, with_names(&sub, 8, "new.txt", "moved.txt"), NULL, 0, NULL) == 0);
    CHECK(holds(at(share, "sub/moved.txt"), "abXYef") && call(3, nid, (uint64_t[2]){0}, 16, attr, sizeof attr, NULL) == 0);
    release(nid, nfh, 0);
    CHECK(open_node(nid, 0, 0, &nfh) == 0);
    release(nid, nfh, 0);
    rename(at(share, "sub/moved.txt"), at(share, "sub/again.txt"));
    CHECK(find(sub, "again.txt") == nid && open_node(nid, 0, 0, &nfh) == 0);
    release(nid, nfh, 0);
    CHECK(lists(sub, "again.txt") == 1 && lists(sub, "moved.txt") == 0 && lists(1, "hello.txt") == 1);
    put(at(share, "sub/other"), "x");
    uint64_t r2[2] = {sub, 1}; /* RENAME_NOREPLACE */
    CHECK(call(45, sub, args, with_names(r2, 16, "again.txt", "other"), NULL, 0, NULL) == -17);
    CHECK(call(12, sub, args, with_names(&sub, 8, "again.txt", "other"), NULL, 0, NULL) == 0 && holds(at(share, "sub/other"), "abXYef"));

    /* Two files change places (a safe save): each node goes with its file. */
    uint64_t one = 0, two = 0, r3[2] = {sub, 2}; /* RENAME_EXCHANGE */
    put(at(share, "swap-a"), "first"), put(at(share, "sub/swap-b"), "second");
    CHECK((one = find(1, "swap-a")) && (two = find(sub, "swap-b")) && one != two);
    CHECK(call(45, 1, args, with_names(r3, 16, "swap-a", "swap-b"), NULL, 0, NULL) == 0);
    CHECK(holds(at(share, "swap-a"), "second") && holds(at(share, "sub/swap-b"), "first"));
    CHECK(open_node(one, 0, 0, &fh) == 0 && read_fh(one, fh, 0, b, 64) == 5 && !memcmp(b, "first", 5));
    release(one, fh, 0);
    CHECK(open_node(two, 0, 0, &fh) == 0 && read_fh(two, fh, 0, b, 64) == 6 && !memcmp(b, "second", 6));
    release(two, fh, 0);
    r3[1] = 3;
    CHECK(call(45, 1, args, with_names(r3, 16, "swap-a", "swap-b"), NULL, 0, NULL) == -22);
    unlink(at(share, "swap-a")), unlink(at(share, "sub/swap-b"));

    /* A folder's handle stays open and is listed through again: what the iPad added since shows. */
    CHECK(open_node(1, 0, 1, &fh) == 0 && listed(1, fh, "late.txt") == 0);
    put(at(share, "late.txt"), "late");
    for (int i = 0; i < 40; i++) {
        char name[32];
        snprintf(name, sizeof name, "many/%02d-of-many", i);
        put(at(share, name), "");
    }
    CHECK(listed(1, fh, "late.txt") == 1);
    release(1, fh, 1);
    CHECK(lists(find(1, "many"), "39-of-many") == 1 && lists(find(1, "many"), "00-of-many") == 1);

    Setattr s = {.valid = 1 << 0 | 1 << 3 | 1 << 5, .mode = 0600, .size = 3, .mtime = 1000000000, .mtimensec = 5};
    uint64_t late = find(1, "late.txt");
    struct stat st;
    CHECK(setattr(late, s) == 0 && !stat(at(share, "late.txt"), &st) && (st.st_mode & 07777) == 0600 && st.st_size == 3 && st.st_mtime == 1000000000);
    s = (Setattr){.valid = 1 << 1 | 1 << 2, .uid = getuid(), .gid = getgid()};
    CHECK(setattr(late, s) == 0);
    CHECK(open_node(late, 1, 0, &fh) == 0 && setattr(late, (Setattr){.valid = 1 << 3 | 1 << 6, .size = 1, .fh = fh}) == 0);
    release(late, fh, 0);
    CHECK(holds(at(share, "late.txt"), "l"));

    /* Extended attributes, Finder's tags among them. */
    uint32_t sx[2] = {3, 0}, out[2];
    uint32_t k = with_names(sx, 8, "user.test", NULL);
    memcpy(args + k, "tag", 3);
    int32_t x = call(21, late, args, k + 3, NULL, 0, NULL);
    if (x != -95) { /* a file system without them */
        CHECK(x == 0);
        sx[0] = 0;
        CHECK(call(22, late, args, with_names(sx, 8, "user.test", NULL), out, 8, NULL) == 0 && out[0] == 3);
        sx[0] = 64;
        CHECK(call(22, late, args, with_names(sx, 8, "user.test", NULL), b, 64, &n) == 0 && n == 3 && !memcmp(b, "tag", 3));
        CHECK(call(23, late, sx, 8, b, 64, &n) == 0 && n >= 10);
        CHECK(call(24, late, args, with_names(NULL, 0, "user.test", NULL), NULL, 0, NULL) == 0);
        CHECK(call(22, late, args, with_names(sx, 8, "user.test", NULL), b, 64, &n) == -61);
    }

    uint32_t md[2] = {0755, 022};
    uint64_t e[16] = {0};
    CHECK(call(9, 1, args, with_names(md, 8, "dir", NULL), e, 128, NULL) == 0 && e[0] > 1);
    CHECK(call(10, 1, args, with_names(NULL, 0, "dir", NULL), NULL, 0, NULL) != 0); /* UNLINK of a folder */
    CHECK(call(11, 1, args, with_names(NULL, 0, "dir", NULL), NULL, 0, NULL) == 0);
    CHECK(call(3, e[0], (uint64_t[2]){0}, 16, attr, sizeof attr, NULL) == -2);
    CHECK(call(6, 1, args, with_names(NULL, 0, "ln", "hello.txt"), e, 128, NULL) == 0);
    CHECK(call(5, e[0], NULL, 0, b, 64, &n) == 0 && n == 9 && !memcmp(b, "hello.txt", 9));
    CHECK(call(13, 1, args, with_names(&late, 8, "hard", NULL), e, 128, NULL) == 0 && e[0] == late); /* one file, one node */
    CHECK(call(10, 1, args, with_names(NULL, 0, "hard", NULL), NULL, 0, NULL) == 0 && call(10, 1, args, with_names(NULL, 0, "ln", NULL), NULL, 0, NULL) == 0);
    CHECK(access(at(share, "late.txt"), F_OK) == 0);
    uint8_t sf[80] = {0};
    uint32_t bsize;
    CHECK(call(17, 1, NULL, 0, sf, sizeof sf, &n) == 0 && n == 80);
    memcpy(&bsize, sf + 40, 4);
    CHECK(bsize == 1u << 20);
    CHECK(call(8, 1, args, with_names(md, 8, "node", NULL), e, 128, NULL) == -38 && call(34, 1, md, 8, NULL, 0, NULL) == -38);

    /* Forgotten, on the high priority queue, without an answer: the node is gone. */
    uint64_t fg = find(1, "hello.txt");
    uint16_t to = (uint16_t)(used_idx(0) + 1);
    submit(0, 1, 2, fg, (uint64_t[1]){1000}, 8, 0, 1);
    CHECK(answered(0, to) && call(3, fg, (uint64_t[2]){0}, 16, attr, sizeof attr, NULL) == -116);
    CHECK(find(1, "hello.txt") > fg);
}

/* Nothing leads out of the folder, whatever the guest asks for, and whatever becomes of a folder it holds. Here dir's
   name is a link to the outside folder and node (0: none) a file under it: the host itself gets through, the guest is
   refused for the link (-40, ELOOP; -95 for extended attributes). */
static void refused_through(uint64_t node, uint64_t dir, const char *way_out) {
    uint64_t id, fh, attr[13], e[18], held_file = find(1, "hello.txt"), sub = find(1, "sub");
    char b[256];
    CHECK(holds(at(share, way_out), "not for the guest"));
    if (node) {
        CHECK(call(3, node, (uint64_t[2]){0}, 16, attr, sizeof attr, NULL) == -40);
        CHECK(open_node(node, 0, 0, &fh) == -40 && open_node(node, 01 | 01000, 0, &fh) == -40);
        CHECK(setattr(node, (Setattr){.valid = 1 << 0, .mode = 0777}) == -40 && setattr(node, (Setattr){.valid = 1 << 3}) == -40);
        CHECK(setattr(node, (Setattr){.valid = 1 << 5, .mtime = 5}) == -40);
        CHECK(setattr(node, (Setattr){.valid = 1 << 1, .uid = 12345}) == -40);
        uint32_t sx[2] = {64, 0};
        CHECK(call(23, node, sx, 8, b, 64, NULL) == -95 && call(22, node, args, with_names(sx, 8, "user.a", NULL), b, 64, NULL) == -95);
        sx[0] = 1;
        uint32_t k = with_names(sx, 8, "user.a", NULL);
        args[k] = 'x';
        CHECK(call(21, node, args, k + 1, NULL, 0, NULL) == -95 && call(24, node, args, with_names(NULL, 0, "user.a", NULL), NULL, 0, NULL) == -95);
        CHECK(call(13, sub, args, with_names(&node, 8, "got", NULL), e, 128, NULL) == -40); /* LINK */
        CHECK(call(5, node, NULL, 0, b, 64, NULL) == -40);
    }
    CHECK(lookup(dir, "secret", &id) == -40 && open_node(dir, 0, 1, &fh) == -40);
    CHECK(create(dir, "made", 02, &id, &fh) == -40 && call(9, dir, args, with_names((uint32_t[2]){0755}, 8, "made", NULL), e, 128, NULL) == -40);
    CHECK(call(6, dir, args, with_names(NULL, 0, "made", "x"), e, 128, NULL) == -40);
    CHECK(call(10, dir, args, with_names(NULL, 0, "secret", NULL), NULL, 0, NULL) == -40);
    CHECK(call(12, dir, args, with_names(&sub, 8, "secret", "got"), NULL, 0, NULL) == -40);
    CHECK(call(12, 1, args, with_names(&dir, 8, "hello.txt", "made"), NULL, 0, NULL) == -40);
    CHECK(call(13, dir, args, with_names(&held_file, 8, "made", NULL), e, 128, NULL) == -40);
    outside_untouched();
}

static void test_inside(void) {
    uint64_t id, fh, e[18];
    /* Ways out that, were they taken, lead to this test's own folder outside. */
    char up[100], up2[120], whole[100];
    snprintf(up, sizeof up, "../%s/secret", strrchr(outside, '/') + 1), snprintf(up2, sizeof up2, "sub/../%s", up);
    snprintf(whole, sizeof whole, "%s/secret", outside);
    const char *bad[] = {up, up2, whole, "", "sub/", "a/b"};
    CHECK(holds(at(share, up), "not for the guest") && holds(at(share, up2), "not for the guest"));
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
        uint64_t one = 1;
        CHECK(lookup(1, bad[i], &id) == -22 && create(1, bad[i], 02, &id, &fh) == -22);
        CHECK(call(10, 1, args, with_names(NULL, 0, bad[i], NULL), NULL, 0, NULL) == -22);
        CHECK(call(9, 1, args, with_names((uint32_t[2]){0755}, 8, bad[i], NULL), e, 128, NULL) == -22);
        CHECK(call(6, 1, args, with_names(NULL, 0, bad[i], "x"), e, 128, NULL) == -22);
        CHECK(call(12, 1, args, with_names(&one, 8, "hello.txt", bad[i]), NULL, 0, NULL) == -22);
        CHECK(call(12, 1, args, with_names(&one, 8, bad[i], "x"), NULL, 0, NULL) == -22);
    }
    CHECK(create(1, "..", 02, &id, &fh) == -22 && call(11, 1, args, with_names(NULL, 0, "..", NULL), NULL, 0, NULL) == -22);
    CHECK(call(1, 1, "no end", 6, e, 128, NULL) == -22); /* a name that is not ended */
    CHECK(lookup(1, "..", &id) == 0 && id == 1 && lookup(find(1, "sub"), "..", &id) == 0 && id == 1); /* the top stays the top */
    CHECK(call(3, 999999, (uint64_t[2]){0}, 16, e, 104, NULL) == -116 && call(3, ~0ull, (uint64_t[2]){0}, 16, e, 104, NULL) == -116);

    /* The guest's own link to the outside: seen as a link, and not gone through. */
    CHECK(call(6, 1, args, with_names(NULL, 0, "out", outside), e, 128, NULL) == 0);
    uint64_t out = e[0];
    CHECK(find(1, "out") == out && S_ISLNK(entry_mode));
    CHECK(open_node(out, 0, 0, &fh) == -40 && open_node(out, 02, 0, &fh) == -40 && create(1, "out", 02, &id, &fh) < 0);
    refused_through(0, out, "out/secret");
    CHECK(call(6, 1, args, with_names(NULL, 0, "outfile", at(outside, "secret")), e, 128, NULL) == 0);
    CHECK(open_node(e[0], 02, 0, &fh) == -40 && open_node(e[0], 01 | 01000, 0, &fh) == -40 && create(1, "outfile", 02 | 01000, &id, &fh) == -40);
    CHECK(setattr(e[0], (Setattr){.valid = 1 << 3}) == -40);
    uint64_t sub = find(1, "sub");
    CHECK(call(13, sub, args, with_names(&e[0], 8, "lnk", NULL), e, 128, NULL) != 0 || find(sub, "lnk")); /* of the link itself */
    struct stat st;
    CHECK(lstat(at(share, "sub/lnk"), &st) != 0 || S_ISLNK(st.st_mode));
    unlink(at(share, "sub/lnk"));
    outside_untouched();

    /* A folder the guest holds, and a file in it, and then a link to the outside by the folder's name: made by the guest
       once it emptied and removed the folder, or on the iPad's side without the guest knowing. */
    uint64_t dir, file;
    CHECK(call(9, 1, args, with_names((uint32_t[2]){0755}, 8, "trap", NULL), e, 128, NULL) == 0);
    dir = e[0];
    CHECK(create(dir, "secret", 02, &file, &fh) == 0);
    release(file, fh, 0);
    CHECK(call(10, dir, args, with_names(NULL, 0, "secret", NULL), NULL, 0, NULL) == 0);
    CHECK(call(11, 1, args, with_names(NULL, 0, "trap", NULL), NULL, 0, NULL) == 0);
    CHECK(call(6, 1, args, with_names(NULL, 0, "trap", outside), e, 128, NULL) == 0);
    refused_through(file, dir, "trap/secret");
    mkdir(at(share, "trap2"), 0755);
    put(at(share, "trap2/secret"), "inside");
    dir = find(1, "trap2"), file = find(dir, "secret");
    CHECK(dir && file && open_node(file, 02, 0, &fh) == 0);
    rename(at(share, "trap2"), at(share, "elsewhere"));
    CHECK(symlink(outside, at(share, "trap2")) == 0);
    refused_through(file, dir, "trap2/secret");
    CHECK(write_fh(file, fh, 0, "INSIDE", 6) == 6 && holds(at(share, "elsewhere/secret"), "INSIDE")); /* an open file is still that file */
    /* Saved and put back, the file is opened again by name: not through the link either. */
    size_t n = hv_virtio_fs_state(f, NULL, 0);
    uint8_t *saved = malloc(n), b[8];
    CHECK(hv_virtio_fs_state(f, saved, n) == n && hv_virtio_fs_set_state(f, saved, n) == 0);
    free(saved);
    CHECK(write_fh(file, fh, 0, "INSIDE", 6) == -40 && read_fh(file, fh, 0, b, 8) == -40);
    release(file, fh, 0);
    /* A folder moved by the guest takes what it holds along, and the name it had may lead out. */
    CHECK(call(12, 1, args, with_names((uint64_t[1]){1}, 8, "elsewhere", "kept"), NULL, 0, NULL) == 0);
    CHECK(find(find(1, "kept"), "secret") == file && open_node(file, 0, 0, &fh) == 0 && read_fh(file, fh, 0, b, 8) == 6);
    release(file, fh, 0);
    outside_untouched();
}

/* Apps save by writing a new file and renaming it over the old one: what the Mac then says of the old file, still open,
   must not change the new one, also when the iPad replaced it while the Mac was saved. */
static void test_replaced(void) {
    uint64_t old, fh, tmp, tfh;
    CHECK(create(1, "doc", 02, &old, &fh) == 0 && write_fh(old, fh, 0, "OLD-OLD", 7) == 7);
    CHECK(create(1, "doc.tmp", 02, &tmp, &tfh) == 0 && write_fh(tmp, tfh, 0, "NEW-CONTENT", 11) == 11);
    release(tmp, tfh, 0);
    CHECK(call(12, 1, args, with_names((uint64_t[1]){1}, 8, "doc.tmp", "doc"), NULL, 0, NULL) == 0);
    CHECK(setattr(old, (Setattr){.valid = 1 << 3}) == 0 && holds(at(share, "doc"), "NEW-CONTENT")); /* no handle named: the open one */
    char b[8];
    CHECK(read_fh(old, fh, 0, b, 8) == 0);
    release(old, fh, 0);
    CHECK(create(1, "j", 02, &old, &fh) == 0 && call(10, 1, args, with_names(NULL, 0, "j", NULL), NULL, 0, NULL) == 0);
    CHECK(setattr(old, (Setattr){.valid = 1 << 3, .size = 4}) == 0 && read_fh(old, fh, 0, b, 8) == 4); /* deleted and still open */
    put(at(share, "j"), "journal");
    CHECK(setattr(old, (Setattr){.valid = 1 << 3}) == 0 && holds(at(share, "j"), "journal"));
    release(old, fh, 0);

    put(at(share, "pages"), "version-1 of the text");
    uint64_t pages = find(1, "pages");
    CHECK(pages && open_node(pages, 02, 0, &fh) == 0);
    size_t n = hv_virtio_fs_state(f, NULL, 0);
    uint8_t *saved = malloc(n);
    CHECK(hv_virtio_fs_state(f, saved, n) == n);
    put(at(share, "pages.new"), "version-2 from the iPad");
    CHECK(rename(at(share, "pages.new"), at(share, "pages")) == 0 && hv_virtio_fs_set_state(f, saved, n) == 0);
    free(saved);
    CHECK(write_fh(pages, fh, 0, "VERSION-1", 9) == -116 && setattr(pages, (Setattr){.valid = 1 << 3}) == -116);
    CHECK(holds(at(share, "pages"), "version-2 from the iPad"));
    release(pages, fh, 0);
    CHECK((pages = find(1, "pages")) && open_node(pages, 02, 0, &fh) == 0 && write_fh(pages, fh, 0, "VERSION", 7) == 7);
    CHECK(holds(at(share, "pages"), "VERSION-2 from the iPad"));
    release(pages, fh, 0);
    CHECK(!unlink(at(share, "pages")) && !unlink(at(share, "doc")) && !unlink(at(share, "j")));
}

/* A named pipe in the folder: nothing the guest does with it waits for the pipe's other end. */
static void test_pipe(void) {
    uint64_t pipe = find(1, "pipe"), id, fh;
    uint32_t sx[2] = {64, 0};
    char b[64];
    CHECK(pipe && S_ISFIFO(entry_mode) && lists(1, "pipe") == 1);
    for (uint32_t flags = 0; flags < 3; flags++) CHECK(open_node(pipe, flags, 0, &fh) == -6 && create(1, "pipe", flags, &id, &fh) == -6);
    CHECK(call(23, pipe, sx, 8, b, 64, NULL) == -95 && call(22, pipe, args, with_names(sx, 8, "user.a", NULL), b, 64, NULL) == -95);
    CHECK(setattr(pipe, (Setattr){.valid = 1 << 3}) == -6);
}

/* A folder added beside the shared one (not offered by iDream; kept as it came). */
static void test_added(void) {
    uint64_t id = 0, fh = 0, top = 0;
    char b[32];
    CHECK(hv_virtio_fs_add_folder("a/b", outside) == -EINVAL && hv_virtio_fs_add_folder("Card", outside) == 0);
    CHECK(lists(1, "Card") == 1 && (top = find(1, "Card")) > 1 && find(1, "Card") == top);
    CHECK((id = find(top, "secret")) && open_node(id, 0, 0, &fh) == 0 && read_fh(id, fh, 0, b, 32) == 17);
    release(id, fh, 0);
    CHECK(call(11, 1, args, with_names(NULL, 0, "Card", NULL), NULL, 0, NULL) == -1 && lookup(top, "..", &id) == 0 && id == 1);
    hv_virtio_fs_remove_folder("Card");
    CHECK(lists(1, "Card") == 0 && lookup(top, "secret", &id) == -2);
}

static void test_state(void) {
    uint64_t hello = find(1, "hello.txt"), sub = find(1, "sub"), other = find(sub, "other"), fh = 0, dh = 0;
    char b[64];
    CHECK(open_node(hello, 0, 0, &fh) == 0 && open_node(sub, 0, 1, &dh) == 0);
    size_t n = hv_virtio_fs_state(f, NULL, 0);
    uint8_t *saved = malloc(n), *again = malloc(n), *bad = malloc(n + 1);
    CHECK(hv_virtio_fs_state(f, saved, n) == n);

    /* Into a device made anew, as after the app was closed. */
    hv_virtio_fs_destroy(f);
    f = hv_virtio_fs_create(&machine, &bus, share, HV_VFS_TAG);
    CHECK(f != NULL);
    driver_up();
    CHECK(hv_virtio_fs_set_state(f, saved, n) == 0);
    CHECK(hv_virtio_fs_state(f, again, n) == n && !memcmp(saved, again, n));
    CHECK(read_fh(hello, fh, 0, b, 64) == 10 && listed(sub, dh, "other") == 1);
    CHECK(call(3, other, (uint64_t[2]){0}, 16, NULL, 104, NULL) == 0 && find(sub, "other") == other);
    release(hello, fh, 0), release(sub, dh, 1);
    uint64_t made, mfh;
    CHECK(create(sub, "after", 02, &made, &mfh) == 0 && made > other && mfh);
    release(made, mfh, 0);

    /* Bytes that don't make sense are refused, and the device goes on with nothing held. */
    for (size_t k = 0; k < n; k++) {
        uint8_t *cut = malloc(k ? k : 1); /* its own size, so a read past the end shows */
        memcpy(cut, saved, k);
        CHECK(hv_virtio_fs_set_state(f, cut, k) == -1);
        free(cut);
    }
    memcpy(bad, saved, n), bad[n] = 0;
    CHECK(hv_virtio_fs_set_state(f, bad, n + 1) == -1);
    const char *names[] = {"..", "a/b", "."};
    for (int i = 0; i < 3; i++) { /* the first node: 8 * 5 bytes of numbers, its name's length, its name */
        uint32_t len;
        uint8_t *name = bad + 28 + 44;
        memcpy(bad, saved, n);
        memcpy(&len, bad + 28 + 40, 4);
        if (len < 3) exit(2);
        memset(name, 0, len), memcpy(name, names[i], strlen(names[i]));
        CHECK(hv_virtio_fs_set_state(f, bad, n) == -1);
    }
    uint64_t huge[] = {~0ull, 1ull << 63, 1ull << 40};
    for (int i = 0; i < 3; i++) {
        memcpy(bad, saved, n), memcpy(bad + 12, &huge[i], 8);
        CHECK(hv_virtio_fs_set_state(f, bad, n) == -1);
    }
    srand(1);
    for (int i = 0; i < 200; i++) {
        hv_virtio_fs_destroy(f);
        f = hv_virtio_fs_create(&machine, &bus, share, HV_VFS_TAG);
        driver_up();
        memcpy(bad, saved, n);
        for (int k = 0; k < 1 + i % 4; k++) bad[28 + (size_t)rand() % (n - 28)] ^= (uint8_t)(1 << rand() % 8);
        if (!hv_virtio_fs_set_state(f, bad, n)) /* still a table: using it must be safe */
            for (uint64_t id = 1; id < 12; id++) call(3, id, (uint64_t[2]){0}, 16, NULL, 104, NULL);
    }
    CHECK(hv_virtio_fs_set_state(f, saved, n) == 0 && hv_virtio_fs_set_state(NULL, NULL, 0) == 0 && hv_virtio_fs_set_state(NULL, saved, n) == -1);
    free(saved), free(again), free(bad);
    outside_untouched();
}

/* A pause: no worker is left, every request taken is answered, and one only just made waits for the machine to run on. */
static void test_pause(void) {
    for (int round = 0; round < 50; round++) {
        uint16_t was = used_idx(1);
        int n = SLOTS - 2;
        for (int i = 0; i < n; i++) submit(1, 1 + i, 3, 1, (uint64_t[2]){0}, 16, 104, 1);
        submit(1, SLOTS - 1, 3, 1, (uint64_t[2]){0}, 16, 104, 0); /* the CPU stopped before it told the device */
        hv_virtio_fs_stop(f);
        CHECK(f->workers_started == 0 && hv_virtio_fs_idle(f));
        CHECK(used_idx(1) == (uint16_t)(was + n));
        CHECK(hv_virtio_fs_idle(f) && used_idx(1) == (uint16_t)(was + n));
        CHECK(hv_virtio_fs_start(f) == 0 && f->workers_started > 0 && hv_virtio_fs_start(f) == 0);
        CHECK(answered(1, (uint16_t)(was + n + 1)));
    }
    for (int i = 0; i < SLOTS; i++) CHECK(!memcmp(ram(REP(i) + 4), (uint32_t[1]){0}, 4) || !i);
    rd(0x1000, 1);
    CHECK(irq == 0);
    hv_virtio_fs_poll(f);
    CHECK(irq == 0 && call(3, 1, (uint64_t[2]){0}, 16, NULL, 104, NULL) == 0 && irq == 1);
}

/* The driver resets the device with requests under way: what no worker took is not run, and the reset is over only once
   nothing of the device's can write into the guest's memory any more. */
static int reset_over;
static void *let_go(void *arg) {
    (void)arg;
    usleep(50000);
    CHECK(!__atomic_load_n(&reset_over, __ATOMIC_ACQUIRE));
    __atomic_store_n(&hold, 0, __ATOMIC_RELEASE);
    return NULL;
}
static void test_reset(void) {
    uint32_t in[4] = {01 | 0100, 0644};
    __atomic_store_n(&hold, 1, __ATOMIC_RELEASE);
    for (int i = 0; i < HV_VFS_WORKERS; i++) submit(1, 1 + i, 3, 1, (uint64_t[2]){0}, 16, 104, 1);
    for (int i = 0; i < 5000 && __atomic_load_n(&held, __ATOMIC_ACQUIRE) != HV_VFS_WORKERS; i++) usleep(1000);
    CHECK(__atomic_load_n(&held, __ATOMIC_ACQUIRE) == HV_VFS_WORKERS);
    submit(1, 10, 35, 1, args, with_names(in, 16, "stale.txt", NULL), 144, 1);
    rd(0x1000, 1);
    pthread_t t;
    if (pthread_create(&t, NULL, let_go, NULL)) exit(2);
    driver_reset();
    __atomic_store_n(&reset_over, 1, __ATOMIC_RELEASE);
    CHECK(f->inflight == 0 && f->submitted == f->published);
    pthread_join(t, NULL);
    driver_up();
    for (int i = 0; i < 20; i++) hv_virtio_fs_poll(f), usleep(1000);
    CHECK(used_idx(1) == 0 && irq == 0);
    mount_fs(); /* the same entries again */
    CHECK(used_idx(1) == 1 && access(at(share, "stale.txt"), F_OK) != 0);
    CHECK(call(3, 1, (uint64_t[2]){0}, 16, NULL, 104, NULL) == 0);
    hv_virtio_fs_stop(f);
    CHECK(hv_virtio_fs_idle(f) && hv_virtio_fs_start(f) == 0);
}

/* Every worker busy on the same few files and folders, as when the guest copies a folder while Finder shows it. */
static void test_at_once(int rounds) {
    const char *names[] = {"p", "q", "r", "sub", "many"};
    uint64_t dirs[] = {1, find(1, "sub"), find(1, "many")}, file = find(1, "hello.txt"), fh, dh;
    CHECK(open_node(file, 02, 0, &fh) == 0 && open_node(1, 0, 1, &dh) == 0);
    size_t n = hv_virtio_fs_state(f, NULL, 0);
    uint8_t *saved = malloc(n);
    hv_virtio_fs_state(f, saved, n);
    for (int i = 0; i < rounds; i++) {
        uint16_t to = (uint16_t)(used_idx(1) + SLOTS - 1);
        if (i % 100 == 0) CHECK(hv_virtio_fs_set_state(f, saved, n) == 0); /* the files are opened again by name, by whoever comes first */
        for (int slot = 1; slot < SLOTS; slot++) {
            const char *a = names[rand() % 5], *b = names[rand() % 5];
            uint64_t dir = dirs[rand() % 3], dir2 = dirs[rand() % 3], io[5] = {fh, (uint64_t)(rand() % 8), 2}, ls[5] = {dh, (uint64_t)(rand() % 4), 4096}, one = 1;
            uint32_t cr[4] = {02 | 0100, 0644}, md[2] = {0755};
            switch (rand() % 11) {
            case 0: case 1: submit(1, slot, 1, dir, args, with_names(NULL, 0, a, NULL), 128, 1); break;
            case 2: submit(1, slot, 35, dir, args, with_names(cr, 16, a, NULL), 144, 1); break;
            case 3: submit(1, slot, 12, dir, args, with_names(&dir2, 8, a, b), 0, 1); break;
            case 4: submit(1, slot, 10, dir, args, with_names(NULL, 0, a, NULL), 0, 1); break;
            case 5: submit(1, slot, 15, file, io, 40, 2, 1); break;
            case 6: memcpy(args, io, 40), memcpy(args + 40, "he", 2), submit(1, slot, 16, file, args, 42, 8, 1); break;
            case 7: submit(1, slot, 28, 1, ls, 40, 4096, 1); break;
            case 8: submit(1, slot, 3, 2 + (uint64_t)rand() % 60, (uint64_t[2]){0}, 16, 104, 1); break;
            case 9: submit(1, slot, 2, 2 + (uint64_t)rand() % 60, &one, 8, 0, 1); break;
            default: submit(1, slot, 9, dir, args, with_names(md, 8, a, NULL), 128, 1); break;
            }
        }
        if (!answered(1, to)) {
            CHECK(!"answered");
            break;
        }
    }
    free(saved);
    put(at(share, "hello.txt"), "hello, mac");
    outside_untouched();
    driver_reset(), driver_up(), mount_fs();
}

/* Requests of any kind with any bytes: no crash, and nothing outside touched. */
static void test_any_bytes(int rounds) {
    static uint8_t junk[600];
    const char *names[] = {"out", "sub", "..", "hello.txt", "trap", "x", "kept", "pipe", "outfile"};
    for (int i = 0; i < rounds; i++) {
        uint32_t op = (uint32_t)rand() % 50, n = (uint32_t)rand() % 120;
        for (uint32_t k = 0; k < n; k++) junk[k] = rand() % 3 ? 0 : (uint8_t)rand();
        if (rand() % 2 && n >= 16) { /* handles and nodes that exist */
            uint64_t small = (uint64_t)rand() % 12;
            memcpy(junk, &small, 8);
        }
        uint32_t at_ = (uint32_t[]){0, 8, 16}[rand() % 3];
        strcpy((char *)junk + at_, names[rand() % 9]);
        strcpy((char *)junk + at_ + strlen((char *)junk + at_) + 1, names[rand() % 9]);
        uint32_t len = n > at_ + 30 ? n : at_ + 30;
        uint16_t to = (uint16_t)(used_idx(1) + 1);
        submit(1, 0, op, (uint64_t)rand() % 40, junk, len, (uint32_t)rand() % 200, 1);
        if (rand() % 20 == 0) { /* lengths that disagree */
            uint32_t lie = (uint32_t)rand();
            memcpy(ram(REQ(0)), &lie, 4);
        }
        if (!answered(1, to)) {
            CHECK(!"answered");
            break;
        }
    }
    outside_untouched();
}

int main(int argc, char **argv) {
    const char *tmp = getenv("TMPDIR") && strlen(getenv("TMPDIR")) < 40 ? getenv("TMPDIR") : "/tmp";
    snprintf(share, sizeof share, "%s/hv-fs-XXXXXX", tmp), snprintf(outside, sizeof outside, "%s/hv-out-XXXXXX", tmp);
    if (!mkdtemp(share) || !mkdtemp(outside) || !(mem = calloc(1, RAM_BYTES))) return 2;
    char real[PATH_MAX]; /* /tmp is a link on a Mac */
    if (!realpath(share, real) || strlen(real) >= sizeof share) return 2;
    strcpy(share, real);
    if (!realpath(outside, real) || strlen(real) >= sizeof outside) return 2;
    strcpy(outside, real);
    put(at(outside, "secret"), "not for the guest");
    lstat(at(outside, "secret"), &secret_was);
    guest = pthread_self();
    put(at(share, "hello.txt"), "hello, mac");
    mkdir(at(share, "sub"), 0755), mkdir(at(share, "many"), 0755), mkfifo(at(share, "pipe"), 0600);

    hv_virtio_fs_set_folder(at(share, "sub/.."));
    CHECK(hv_virtio_fs_folder() && !strcmp(hv_virtio_fs_folder(), share));
    CHECK(hv_virtio_fs_create(&machine, &bus, at(share, "nowhere"), HV_VFS_TAG) == NULL);
    f = hv_virtio_fs_create(&machine, &bus, hv_virtio_fs_folder(), HV_VFS_TAG);
    if (!f) return 2;
    char tag[37] = {0};
    for (int i = 0; i < 36; i++) tag[i] = (char)rd(0x2000 + (uint64_t)i, 1);
    CHECK(!strcmp(tag, "com.apple.virtio-fs.automount") && rd(0x2000 + 36, 4) == 1);
    driver_up();
    mount_fs();
    test_files();
    test_inside();
    test_replaced();
    test_pipe();
    test_added();
    test_state();
    test_pause();
    test_reset();
    test_at_once(argc > 1 ? atoi(argv[1]) / 20 : 1000);
    test_any_bytes(argc > 1 ? atoi(argv[1]) : 20000);
    CHECK(call(38, 0, NULL, 0, NULL, 0, NULL) == 0); /* DESTROY */
    hv_virtio_fs_destroy(f);
    hv_virtio_fs_set_folder(NULL);
    free(mem);
    fprintf(stderr, "virtio-fs: %d checks, %d failures\n", checks, failures);
    /* The any-bytes requests leave files and folders with any mode: readable again first, or rm is refused on a Mac. */
    char cmd[400];
    snprintf(cmd, sizeof cmd, "chmod -R u+rwx '%s' '%s'; rm -rf '%s' '%s'", share, outside, share, outside);
    if (system(cmd)) return 2;
    return failures != 0;
}
