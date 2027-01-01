/* TRIM and flushes behind the real queue (devices/virtio_blk.c, devices/virtio.c, host/disk.c), with a stand-in for the
   machine: what a discard gives back and what it leaves alone, which requests are refused, and that nothing is given
   back when flushes are off. make test-virtio-blk. */
#include "virtio_blk.h"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int failures, checks;
#define CHECK(x) do { checks++; if (!(x)) { failures++; fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); } } while (0)

#define RAM_PA 0x70000000ull
#define RAM_BYTES (16u << 20)
static uint8_t *mem;
int hv_knob[HV_K_COUNT];
void *hv_phys_ptr(HvMachine *m, uint64_t pa, uint64_t len) {
    (void)m;
    return pa >= RAM_PA && len <= RAM_BYTES && pa - RAM_PA <= RAM_BYTES - len ? mem + (pa - RAM_PA) : NULL;
}
void hv_dma_written(HvMachine *m, uint64_t pa, uint64_t len) { (void)m, (void)pa, (void)len; }
void hv_machine_wake(HvMachine *m) { (void)m; }
void hv_pci_init(HvPciDev *d, uint16_t vendor, uint16_t device, uint32_t class_rev, uint16_t sub_vendor, uint16_t sub_id) {
    (void)class_rev, (void)sub_vendor, (void)sub_id;
    memcpy(d->config, &vendor, 2), memcpy(d->config + 2, &device, 2);
}
void hv_pci_add_bar(HvPciDev *d, int bar, uint64_t size, int is64) { (void)d, (void)bar, (void)size, (void)is64; }
int hv_pcie_attach(HvPcie *bus, HvPciDev *d) { return (void)bus, (void)d, 0; }
void hv_pci_set_intx(HvPciDev *d, int level) { d->intx = level; }

enum { SIZE = 8 << 20, BLOCK = 4096, HDR = 0x100000, RANGES = 0x101000, STATUS = 0x102000, DATA = 0x200000 };
static uint16_t avail;

static void start(HvVirtioBlk *b, uint64_t features) {
    HvVirtio *v = &b->vio;
    memset(mem, 0, 0x10000);
    avail = 0;
    v->driver_features = features;
    v->q[0] = (HvVirtq){.size = 64, .enabled = 1, .desc = RAM_PA, .avail = RAM_PA + 0x4000, .used = RAM_PA + 0x8000};
    v->status = 15;
}
static void desc(int i, uint32_t at, uint32_t len, uint16_t flags, uint16_t next) {
    uint64_t pa = RAM_PA + at;
    uint8_t *d = mem + 16 * i;
    memcpy(d, &pa, 8), memcpy(d + 8, &len, 4), memcpy(d + 12, &flags, 2), memcpy(d + 14, &next, 2);
}
/* One request: header, `bytes` of payload at `at` (the device writes it if `in`), status. The status byte. */
static int request(HvVirtioBlk *b, uint32_t type, uint64_t sector, uint32_t at, uint32_t bytes, int in) {
    struct { uint32_t type, reserved; uint64_t sector; } h = {type, 0, sector};
    memcpy(mem + HDR, &h, sizeof h);
    mem[STATUS] = 0xee;
    desc(0, HDR, 16, 1, bytes ? 1 : 2);
    if (bytes) desc(1, at, bytes, (uint16_t)(1 | (in ? 2 : 0)), 2);
    desc(2, STATUS, 1, 2, 0);
    uint16_t head = 0;
    memcpy(mem + 0x4000 + 4 + 2 * (avail % 64), &head, 2);
    avail++;
    memcpy(mem + 0x4000 + 2, &avail, 2);
    b->vio.notify(&b->vio, 0);
    hv_virtio_blk_drain(b);
    return mem[STATUS];
}
typedef struct { uint64_t sector; uint32_t sectors, flags; } Range;
static int trim(HvVirtioBlk *b, const Range *r, uint32_t n) {
    memcpy(mem + RANGES, r, n * sizeof *r);
    return request(b, 11, 0, RANGES, n * (uint32_t)sizeof *r, 0);
}

static char path[256];
static void fill(void) {
    int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0600);
    static uint8_t block[64 << 10];
    memset(block, 0xa5, sizeof block);
    for (int i = 0; i < SIZE / (int)sizeof block; i++)
        if (fd < 0 || write(fd, block, sizeof block) != (ssize_t)sizeof block) exit(2);
    fsync(fd);
    close(fd);
}
static long long taken(void) {
    struct stat st;
    int fd = open(path, O_RDONLY);
    fsync(fd);
    int bad = fstat(fd, &st);
    close(fd);
    return bad ? -1 : (long long)st.st_blocks * 512;
}
/* 1 if [from, to) of the file holds only `byte`. */
static int all(uint64_t from, uint64_t to, uint8_t byte) {
    int fd = open(path, O_RDONLY), ok = fd >= 0;
    for (uint64_t at = from; ok && at < to; at++) {
        static uint8_t b[BLOCK];
        if ((at - from) % BLOCK == 0) ok = pread(fd, b, to - at < BLOCK ? to - at : BLOCK, (off_t)at) > 0;
        ok = ok && b[(at - from) % BLOCK] == byte;
    }
    close(fd);
    return ok;
}

#define DISCARD (1ull << 13)

static void test_root(void) {
    HvDisk d;
    fill();
    CHECK(hv_disk_open(&d, path, 0, 0) == 0 && !d.discard);
    HvVirtioBlk *b = hv_virtio_blk_create(NULL, NULL, &d, HV_VBLK_ROOT);
    CHECK(b && !(b->vio.features & DISCARD)); /* only where the board says so */
    start(b, b->vio.features);
    CHECK(trim(b, &(Range){64, 64, 0}, 1) == 2);
    hv_virtio_blk_destroy(b);

    d.discard = 1;
    b = hv_virtio_blk_create(NULL, NULL, &d, HV_VBLK_ROOT);
    uint32_t c[3];
    memcpy(c, b->vio.config + 36, 12);
    CHECK((b->vio.features & DISCARD) && c[0] == 1u << 22 && c[1] == 64 && c[2] == 8);
    start(b, 0);
    CHECK(trim(b, &(Range){64, 64, 0}, 1) == 2); /* not agreed on */
    start(b, b->vio.features);
    long long before = taken();

    /* Whole blocks go, and what shares a block with something else stays. */
    CHECK(trim(b, &(Range){2049, 4096, 0}, 1) == 0); /* 1 MB + 512 to 3 MB + 512 */
    CHECK(all(0, (1 << 20) + BLOCK, 0xa5) && all((1 << 20) + BLOCK, 3 << 20, 0) && all(3 << 20, SIZE, 0xa5));
    if (d.no_punch) printf("this file system gives no space back: sizes not checked\n");
    else CHECK(before - taken() >= (2 << 20) - 2 * BLOCK && d.discarded == (2 << 20) - BLOCK);
    CHECK(trim(b, &(Range){2049, 1, 0}, 1) == 0 && all((1 << 20), (1 << 20) + BLOCK, 0xa5)); /* less than a block: nothing */

    /* Nothing of a request is done when one of its ranges is refused. */
    Range two[2] = {{8192, 2048, 0}, {SIZE / 512 - 8, 9, 0}};
    CHECK(trim(b, two, 2) == 1 && all(4 << 20, 5 << 20, 0xa5));
    two[1] = (Range){0, 8, 1};
    CHECK(trim(b, two, 2) == 2 && all(4 << 20, 5 << 20, 0xa5));
    CHECK(trim(b, &(Range){~0ull, 8, 0}, 1) == 1 && trim(b, &(Range){SIZE / 512 + 1, 0, 0}, 1) == 1);
    CHECK(request(b, 11, 0, RANGES, 15, 0) == 2 && request(b, 11, 0, RANGES, 0, 0) == 2 && request(b, 11, 0, RANGES, 65 * 16, 0) == 2);
    CHECK(request(b, 11, 0, RANGES, 16, 1) == 2); /* ranges in a buffer for the device to write */

    /* A space given back can be written again, and flushes work in each way. */
    memset(mem + DATA, 0x3c, 64 << 10);
    CHECK(request(b, 1, 4096, DATA, 64 << 10, 0) == 0 && all(2 << 20, (2 << 20) + (64 << 10), 0x3c));
    for (int how = 0; how < 3; how++) {
        hv_knob[HV_K_FLUSH] = how;
        CHECK(request(b, 4, 0, 0, 0, 0) == 0);
        CHECK(request(b, 0x10000, 0, 0, 0, 0) == 0); /* Apple's barrier */
    }
    /* A disk that can't keep the order says so, for a barrier as for a flush. */
    int fd = b->disk->fd, pipes[2];
    hv_knob[HV_K_FLUSH] = 0;
    CHECK(!pipe(pipes));
    b->disk->fd = pipes[1];
    CHECK(request(b, 4, 0, 0, 0, 0) == 1 && request(b, 0x10000, 0, 0, 0, 0) == 1);
    b->disk->fd = fd;
    close(pipes[0]), close(pipes[1]);

    /* With flushes off there is no order between holes and writes: nothing is given back, and the Mac is not told off. */
    hv_knob[HV_K_FLUSH] = 1;
    CHECK(trim(b, &(Range){12288, 2048, 0}, 1) == 0 && all(6 << 20, 7 << 20, 0xa5));
    hv_knob[HV_K_FLUSH] = 2;
    CHECK(trim(b, &(Range){0, SIZE / 512, 0}, 1) == 0 && all(0, SIZE, 0)); /* the whole disk in one */
    CHECK(b->errors > 0);
    hv_virtio_blk_destroy(b);
    hv_disk_close(&d);

    CHECK(hv_disk_open(&d, path, 0, 1) == 0);
    d.discard = 1;
    CHECK(hv_disk_discard(&d, 0, BLOCK) == -1 && hv_disk_zero(&d, 0, BLOCK) == -1);
    b = hv_virtio_blk_create(NULL, NULL, &d, HV_VBLK_ROOT);
    CHECK(b && !(b->vio.features & DISCARD));
    hv_virtio_blk_destroy(b);
    hv_disk_close(&d);
}

static void test_aux(void) {
    HvDisk d;
    fill();
    CHECK(hv_disk_open(&d, path, 16384, 0) == 0);
    d.discard = 1;
    HvVirtioBlk *b = hv_virtio_blk_create(NULL, NULL, &d, HV_VBLK_AUX);
    start(b, b->vio.features);
    hv_knob[HV_K_FLUSH] = 1; /* zeros are written like anything else */
    CHECK(trim(b, &(Range){9, 3, 0}, 1) == 0); /* to the sector: an old panic report must read as gone */
    CHECK(all(0, 16384 + 9 * 512, 0xa5) && all(16384 + 9 * 512, 16384 + 12 * 512, 0) && all(16384 + 12 * 512, SIZE, 0xa5));
    hv_knob[HV_K_FLUSH] = 0;
    CHECK(d.discarded == 0);
    hv_virtio_blk_destroy(b);
    hv_disk_close(&d);
}

int main(void) {
    mem = calloc(1, RAM_BYTES);
    const char *dir = getenv("TMPDIR");
    snprintf(path, sizeof path, "%s/idream-blk-%d.img", dir && *dir ? dir : "/tmp", (int)getpid());
    test_root();
    test_aux();
    unlink(path);
    free(mem);
    printf("virtio-blk: %d checks, %d failures\n", checks, failures);
    return failures != 0;
}
