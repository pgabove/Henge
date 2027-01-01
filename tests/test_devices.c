#include "harness.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "sysreg.h"
#include "vmapple.h"

DECLARE_PROGRAM(p_timer_irq);
DECLARE_PROGRAM(p_uart);
extern const char devices_programs_begin[], devices_programs_finish[];

/* HV_TEST_WORK, or the system temporary directory: two small disk images go there. */
static const char *work_dir(void) {
    const char *w = getenv("HV_TEST_WORK");
    if (w && *w) return w;
    w = getenv("TMPDIR");
    return w && *w ? w : "/tmp";
}
#define RAM_SIZE (384ull << 20)

static HvMachine m;
static HvCpu cpu;
static HvVmapple board;
static int checks, failures;

static void check(const char *what, uint64_t got, uint64_t want) {
    checks++;
    if (got != want) {
        printf("  FAIL %s: %llx, expected %llx\n", what, (unsigned long long)got, (unsigned long long)want);
        failures++;
    }
}

static uint32_t rd32(uint64_t pa) {
    uint32_t v = 0;
    hv_phys_read(&m, pa, &v, 4);
    return v;
}
static uint8_t rd8(uint64_t pa) {
    uint8_t v = 0;
    hv_phys_read(&m, pa, &v, 1);
    return v;
}
static void wr32(uint64_t pa, uint32_t v) { hv_phys_write(&m, pa, &v, 4); }
static void wr16(uint64_t pa, uint16_t v) { hv_phys_write(&m, pa, &v, 2); }
static void wr8(uint64_t pa, uint8_t v) { hv_phys_write(&m, pa, &v, 1); }
static void wr64(uint64_t pa, uint64_t v) { hv_phys_write(&m, pa, &v, 8); }
static uint8_t *ram(uint64_t pa) { return hv_phys_ptr(&m, pa, 1); }

#define ICC(op0, op1, crn, crm, op2) ((op0) << 14 | (op1) << 11 | (crn) << 7 | (crm) << 3 | (op2))
#define ICC_IAR1 ICC(3, 0, 12, 12, 0)
#define ICC_EOIR1 ICC(3, 0, 12, 12, 1)
#define ICC_PMR ICC(3, 0, 4, 6, 0)
#define ICC_IGRPEN1 ICC(3, 0, 12, 12, 7)
#define ICC_SGI1R ICC(3, 0, 12, 11, 5)

static void test_gic(void) {
    HvGic *g = board.gic;
    check("GICD_TYPER ITLines", rd32(VMAPPLE_GIC_DIST + 4) & 0x1f, HV_GIC_NUM_IRQS / 32 - 1);
    check("GICD_PIDR2 arch rev", (rd32(VMAPPLE_GIC_DIST + 0xffe8) >> 4) & 0xf, 3);
    check("GICR_TYPER Last", (rd32(VMAPPLE_GIC_REDIST + 8) >> 4) & 1, 1);
    check("GICR_WAKER asleep at reset", rd32(VMAPPLE_GIC_REDIST + 0x14), 6);
    wr32(VMAPPLE_GIC_DIST, 3);
    wr32(VMAPPLE_GIC_REDIST + 0x14, 0);
    check("GICR_WAKER awake", rd32(VMAPPLE_GIC_REDIST + 0x14), 0);
    m.icc_write(&m, &cpu, ICC_PMR, 0xff);
    m.icc_write(&m, &cpu, ICC_IGRPEN1, 1);

    /* SPI 33 (UART), level, group 1, priority 0x80 */
    wr32(VMAPPLE_GIC_DIST + 0x84, 1u << 1);
    wr32(VMAPPLE_GIC_DIST + 0x104, 1u << 1);
    wr8(VMAPPLE_GIC_DIST + 0x400 + 33, 0x80);
    check("ISENABLER1 reads back", rd32(VMAPPLE_GIC_DIST + 0x104) & 2, 2);
    hv_gicv3_set_irq(g, 33, 1);
    check("level SPI raises IRQ", m.percpu[0].irq_line, 1);
    check("ISPENDR1 shows it", (rd32(VMAPPLE_GIC_DIST + 0x204) >> 1) & 1, 1);
    check("IAR1 = 33", m.icc_read(&m, &cpu, ICC_IAR1), 33);
    check("active: line drops", m.percpu[0].irq_line, 0);
    check("nothing else pending", m.icc_read(&m, &cpu, ICC_IAR1), 1023);
    m.icc_write(&m, &cpu, ICC_EOIR1, 33);
    check("still-high level re-pends after EOI", m.percpu[0].irq_line, 1);
    hv_gicv3_set_irq(g, 33, 0);
    check("level low: no IRQ", m.percpu[0].irq_line, 0);

    /* PMR masks; a higher-priority interrupt preempts a running one. */
    wr32(VMAPPLE_GIC_DIST + 0x84, 3u << 1);
    wr32(VMAPPLE_GIC_DIST + 0x104, 1u << 2);
    wr8(VMAPPLE_GIC_DIST + 0x400 + 34, 0x40);
    m.icc_write(&m, &cpu, ICC_PMR, 0x80);
    hv_gicv3_set_irq(g, 33, 1);
    check("priority 0x80 masked by PMR 0x80", m.percpu[0].irq_line, 0);
    m.icc_write(&m, &cpu, ICC_PMR, 0xff);
    check("unmasked", m.icc_read(&m, &cpu, ICC_IAR1), 33);
    hv_gicv3_set_irq(g, 34, 1);
    check("higher priority preempts", m.percpu[0].irq_line, 1);
    check("IAR1 = 34", m.icc_read(&m, &cpu, ICC_IAR1), 34);
    m.icc_write(&m, &cpu, ICC_EOIR1, 34);
    hv_gicv3_set_irq(g, 34, 0);
    m.icc_write(&m, &cpu, ICC_EOIR1, 33);
    hv_gicv3_set_irq(g, 33, 0);

    /* Edge SPI: one pulse, one interrupt. */
    wr32(VMAPPLE_GIC_DIST + 0xc08, 2u << 2);  /* ICFGR2: INTID 33 edge */
    hv_gicv3_set_irq(g, 33, 1);
    hv_gicv3_set_irq(g, 33, 0);
    check("edge latched", m.icc_read(&m, &cpu, ICC_IAR1), 33);
    m.icc_write(&m, &cpu, ICC_EOIR1, 33);
    check("edge consumed", m.percpu[0].irq_line, 0);
    wr32(VMAPPLE_GIC_DIST + 0xc08, 0);

    /* SGI 5 to ourselves (redistributor bank) */
    wr32(VMAPPLE_GIC_REDIST + 0x10000 + 0x80, 1u << 5);
    wr32(VMAPPLE_GIC_REDIST + 0x10000 + 0x100, 1u << 5);
    m.icc_write(&m, &cpu, ICC_SGI1R, 5ull << 24 | 1);
    check("SGI to self", m.icc_read(&m, &cpu, ICC_IAR1), 5);
    m.icc_write(&m, &cpu, ICC_EOIR1, 5);
    check("ICENABLER1 clears", (wr32(VMAPPLE_GIC_DIST + 0x184, 6), rd32(VMAPPLE_GIC_DIST + 0x104) & 6), 0);
}

static int make_disk(const char *path, uint64_t size, uint8_t salt) {
    int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return -1;
    static uint8_t buf[4096];
    for (uint64_t off = 0; off < size; off += sizeof buf) {
        for (size_t i = 0; i < sizeof buf; i++) buf[i] = (uint8_t)((off + i) / 512 * 7 + i + salt);
        if (write(fd, buf, sizeof buf) != (ssize_t)sizeof buf) return -1;
    }
    close(fd);
    return 0;
}

static void test_simple_devices(void) {
    /* cfg region */
    check("cfg version", rd32(VMAPPLE_CONFIG + 0), 2);
    check("cfg nr_cpus", rd32(VMAPPLE_CONFIG + 4), 1);
    uint64_t rs = 0;
    hv_phys_read(&m, VMAPPLE_CONFIG + 0x20, &rs, 8);
    check("cfg ram_size", rs, RAM_SIZE);
    char soc[20];
    for (int i = 0; i < 19; i++) soc[i] = (char)rd8(VMAPPLE_CONFIG + 0x584 + i);
    check("cfg soc_name", memcmp(soc, "Apple M1 (Virtual)", 19), 0);
    check("cfg mac_en0", rd8(VMAPPLE_CONFIG + 0x40 + 5), 0x56);
    uint32_t r1 = rd32(VMAPPLE_CONFIG + 0x38), r2 = rd32(VMAPPLE_CONFIG + 0x38);
    check("cfg rnd changes on every read", r1 != r2, 1);
    wr32(VMAPPLE_CONFIG + 0x3ac, 0x290001);
    check("cfg scratch is writable", rd32(VMAPPLE_CONFIG + 0x3ac), 0x290001);

    /* PL031 */
    uint32_t t = rd32(VMAPPLE_RTC);
    check("RTC within 2 s of host time", (uint64_t)((int64_t)t - (int64_t)time(NULL) + 2) <= 4, 1);
    wr32(VMAPPLE_RTC + 8, 1000000);
    check("RTC load", rd32(VMAPPLE_RTC) - 1000000 <= 2, 1);
    check("RTC PeriphID0", rd32(VMAPPLE_RTC + 0xfe0), 0x31);
    wr32(VMAPPLE_RTC + 0x10, 1);
    wr32(VMAPPLE_RTC + 4, rd32(VMAPPLE_RTC)); /* match now */
    check("RTC alarm on SPI 2", board.gic->level[32 + VMAPPLE_IRQ_RTC], 1);
    wr32(VMAPPLE_RTC + 0x1c, 1);
    check("RTC alarm cleared", board.gic->level[32 + VMAPPLE_IRQ_RTC], 0);

    /* PL011 receive side */
    wr32(VMAPPLE_UART + 0x38, 1u << 4);  /* IMSC: RX */
    check("UART RX empty", (rd32(VMAPPLE_UART + 0x18) >> 4) & 1, 1);
    hv_pl011_receive(board.uart, 'Z');
    check("UART RX line", board.gic->level[32 + VMAPPLE_IRQ_UART], 1);
    check("UART DR", rd32(VMAPPLE_UART), 'Z');
    check("UART RX line drops", board.gic->level[32 + VMAPPLE_IRQ_UART], 0);
    wr32(VMAPPLE_UART + 0x38, 0);
}

static void test_bdif(HvDisk *root, HvDisk *aux) {
    /* request at RAM+0x1000: sector cmd, data, retval */
    uint64_t base = VMAPPLE_MEM;
    uint64_t req = base + 0x1000, sec = base + 0x2000, data = base + 0x3000, ret = base + 0x4000;
    uint32_t sector[4] = {0, 0, 3, 0};
    memcpy(ram(sec), sector, 16);
    uint8_t r[48] = {0};
    uint64_t a;
    uint32_t l, f;
    a = sec; l = 16; f = 0; memcpy(r, &a, 8); memcpy(r + 8, &l, 4); memcpy(r + 12, &f, 4);
    a = data; l = 1024; f = 0x00030001; memcpy(r + 16, &a, 8); memcpy(r + 24, &l, 4); memcpy(r + 28, &f, 4);
    a = ret; l = 1; f = 0; memcpy(r + 32, &a, 8); memcpy(r + 40, &l, 4); memcpy(r + 44, &f, 4);
    memcpy(ram(req), r, 48);
    check("bdif status", rd32(VMAPPLE_BDOOR), 1);
    check("bdif root capacity", rd32(VMAPPLE_BDOOR + 0x420), root->size / 512);
    check("bdif aux capacity", rd32(VMAPPLE_BDOOR + 0x10000 + 0x420), aux->size / 512);
    uint64_t original_size = root->size;
    root->size = 96ull << 30;
    check("bdif expanded root capacity", rd32(VMAPPLE_BDOOR + 0x420), (96ull << 30) / 512);
    root->size = original_size;
    for (int which = 0; which < 2; which++) {
        HvDisk *d = which ? aux : root;
        ram(ret)[0] = 0xee;
        wr64(VMAPPLE_BDOOR + (which ? 0x10000 : 0) + 0x408, req);
        static uint8_t want[1024];
        hv_disk_read(d, 3 * 512, want, 1024);
        check(which ? "bdif aux read ok" : "bdif root read ok", ram(ret)[0], 0);
        check(which ? "bdif aux data" : "bdif root data", memcmp(ram(data), want, 1024), 0);
    }

    /* The 27.3 upgrade firmware reads this asset in one request. */
    const uint32_t large_length = 285216768;
    const uint64_t disk_offset = 4ull << 20;
    const uint64_t large_data = base + (32ull << 20);
    const uint8_t marker = 0xa7;
    check("large boot disk fixture", ftruncate(root->fd, (off_t)(disk_offset + large_length)), 0);
    root->size = disk_offset + large_length;
    check("large boot asset first marker", pwrite(root->fd, &marker, 1, (off_t)disk_offset), 1);
    check("large boot asset last marker", pwrite(root->fd, &marker, 1, (off_t)(root->size - 1)), 1);
    sector[2] = (uint32_t)(disk_offset / 512);
    memcpy(ram(sec), sector, sizeof sector);
    memcpy(r + 16, &large_data, sizeof large_data);
    memcpy(r + 24, &large_length, sizeof large_length);
    memcpy(ram(req), r, sizeof r);
    ram(ret)[0] = 0xee;
    wr64(VMAPPLE_BDOOR + 0x408, req);
    check("bdif large boot asset read", ram(ret)[0], 0);
    check("bdif large read first byte", ram(large_data)[0], marker);
    check("bdif large read last byte", ram(large_data)[large_length - 1], marker);

    uint64_t invalid_buffer = base + RAM_SIZE - 1024;
    memcpy(r + 16, &invalid_buffer, sizeof invalid_buffer);
    memcpy(ram(req), r, sizeof r);
    wr64(VMAPPLE_BDOOR + 0x408, req);
    check("bdif rejects large read outside guest RAM", ram(ret)[0], 1);
    check("restore boot disk fixture", ftruncate(root->fd, (off_t)original_size), 0);
    root->size = original_size;
}

/* A small virtio driver, as a guest would do it. */
static uint64_t find_slot(uint16_t vendor, uint16_t device, int nth) {
    for (int s = 0; s < 32; s++) {
        uint32_t id = rd32(VMAPPLE_PCIE_ECAM + ((uint64_t)s << 15));
        if (id == ((uint32_t)device << 16 | vendor) && nth-- == 0) return (uint64_t)s;
    }
    return ~0ull;
}

static uint64_t setup_virtio(int slot, uint64_t bar, uint64_t ring) {
    uint64_t cfg = VMAPPLE_PCIE_ECAM + ((uint64_t)slot << 15);
    wr32(cfg + 0x20, 0xffffffff);
    check("BAR4 size 16 KB, 64-bit", rd32(cfg + 0x20), 0xffffc004);
    wr32(cfg + 0x20, (uint32_t)bar);
    wr32(cfg + 0x24, 0);
    wr16(cfg + 0x04, 0x6); /* memory, bus master */
    /* walk the capabilities to the common config */
    uint8_t cap = rd8(cfg + 0x34);
    int found = 0;
    while (cap) {
        if (rd8(cfg + cap) == 0x09 && rd8(cfg + cap + 3) == 1 && rd8(cfg + cap + 4) == 4) found = 1;
        cap = rd8(cfg + cap + 1);
    }
    check("virtio common cfg capability", found, 1);
    wr8(bar + 0x14, 0);
    wr8(bar + 0x14, 1 | 2); /* ACKNOWLEDGE, DRIVER */
    wr32(bar + 0x00, 1);
    check("VERSION_1 offered", rd32(bar + 0x04) & 1, 1);
    wr32(bar + 0x08, 1);
    wr32(bar + 0x0c, 1);
    wr8(bar + 0x14, 1 | 2 | 8);
    check("FEATURES_OK", rd8(bar + 0x14) & 8, 8);
    for (int q = 0; q < 2; q++) {
        uint64_t qr = ring + (uint64_t)q * 0x4000;
        memset(ram(qr), 0, 0x4000);
        wr16(bar + 0x16, (uint16_t)q);
        wr16(bar + 0x18, 16);
        wr64(bar + 0x20, qr);
        wr64(bar + 0x28, qr + 0x1000);
        wr64(bar + 0x30, qr + 0x2000);
        wr16(bar + 0x1c, 1);
    }
    wr8(bar + 0x14, 1 | 2 | 8 | 4);
    return ring;
}

static void put_desc(uint64_t table, int i, uint64_t addr, uint32_t len, uint16_t flags, uint16_t next) {
    uint8_t *d = ram(table + 16u * i);
    memcpy(d, &addr, 8);
    memcpy(d + 8, &len, 4);
    memcpy(d + 12, &flags, 2);
    memcpy(d + 14, &next, 2);
}

static void offer(uint64_t ring, uint16_t head) {
    uint16_t *avail = (uint16_t *)ram(ring + 0x1000);
    avail[2 + avail[1] % 16] = head;
    avail[1]++;
}

static uint16_t used_idx(uint64_t ring) {
    return ((uint16_t *)ram(ring + 0x2000))[1];
}

/* virtio-fs: FUSE requests on the request queue, as Apple's driver sends them, against a folder in the work dir. */
static uint64_t fs_bar, fs_ring, fs_unique;
static uint16_t fs_used;

/* One request: header and arguments in one readable buffer, the reply in one writable one. The reply's error. */
static int32_t fs_call(uint32_t op, uint64_t node, const void *arg, uint32_t arglen, void *out, uint32_t cap, uint32_t *got) {
    uint64_t req = fs_ring + 0x8000, rep = fs_ring + 0x20000;
    uint32_t in[10] = {40 + arglen, op};
    uint64_t unique = ++fs_unique;
    memcpy(in + 2, &unique, 8);
    memcpy(in + 4, &node, 8);
    memcpy(ram(req), in, 40);
    memcpy(ram(req + 40), arg, arglen);
    memset(ram(rep), 0xee, 16);
    put_desc(fs_ring, 0, req, 40 + arglen, 1, 1);
    put_desc(fs_ring, 1, rep, 16 + cap, 2, 0);
    offer(fs_ring, 0);
    wr16(fs_bar + 0x3004, 1); /* the request queue */
    fs_used++;
    for (int i = 0; i < 2000 && used_idx(fs_ring) != fs_used; i++) {
        hv_virtio_fs_poll(board.fs);
        usleep(1000);
    }
    if (used_idx(fs_ring) != fs_used) return 1000; /* no answer */
    uint32_t len;
    int32_t err;
    uint64_t u;
    memcpy(&len, ram(rep), 4), memcpy(&err, ram(rep + 4), 4), memcpy(&u, ram(rep + 8), 8);
    if (u != unique || len < 16) return 1001;
    if (out) memcpy(out, ram(rep + 16), len - 16 < cap ? len - 16 : cap);
    if (got) *got = len - 16;
    return err;
}

static uint64_t fs_lookup(uint64_t parent, const char *name, int32_t *err, uint32_t *mode) {
    uint8_t e[128] = {0};
    *err = fs_call(1, parent, name, (uint32_t)strlen(name) + 1, e, sizeof e, NULL);
    uint64_t id;
    memcpy(&id, e, 8);
    if (mode) memcpy(mode, e + 40 + 60, 4); /* entry_out: 40 bytes, then fuse_attr with mode at 60 */
    return *err ? 0 : id;
}

static uint64_t fs_open(uint64_t node, uint32_t flags, int32_t *err) {
    uint32_t in[2] = {flags, 0};
    uint8_t o[16] = {0};
    *err = fs_call(14, node, in, 8, o, 16, NULL);
    uint64_t fh;
    memcpy(&fh, o, 8);
    return fh;
}

/* READDIR from the start through an open folder handle: whether name is listed. */
static int fs_lists_fh(uint64_t node, uint64_t fh, const char *name) {
    uint64_t rd[5] = {fh, 0, 8192};
    static uint8_t buf[8192];
    uint32_t n = 0;
    int found = 0;
    if (fs_call(28, node, rd, 40, buf, sizeof buf, &n) == 0)
        for (uint32_t at = 0; at + 24 <= n;) {
            uint32_t len;
            memcpy(&len, buf + at + 16, 4);
            if (len == strlen(name) && !memcmp(buf + at + 24, name, len)) found = 1;
            at += (24 + len + 7) & ~7u;
        }
    return found;
}

static uint64_t fs_opendir(uint64_t node) {
    uint64_t fh = 0;
    uint32_t in[2] = {0, 0}; /* OPENDIR: flags as OPEN's */
    uint8_t o[16] = {0};
    if (fs_call(27, node, in, 8, o, 16, NULL)) return UINT64_MAX;
    memcpy(&fh, o, 8);
    return fh;
}

static void fs_releasedir(uint64_t node, uint64_t fh) {
    uint64_t rel[3] = {fh};
    fs_call(29, node, rel, 24, NULL, 0, NULL);
}

static int fs_lists(uint64_t node, const char *name) {
    uint64_t fh = fs_opendir(node);
    if (fh == UINT64_MAX) return -1;
    int found = fs_lists_fh(node, fh, name);
    fs_releasedir(node, fh);
    return found;
}

static void test_virtio_fs(const char *dir) {
    HvVirtioFs *f = board.fs;
    check("virtio-fs present with a shared folder", f != NULL, 1);
    if (!f) return;
    int slot = (int)find_slot(0x1af4, 0x105a, 0);
    check("virtio-fs enumerated (type 26)", slot == (int)f->vio.pci.slot, 1);
    fs_bar = VMAPPLE_PCIE_MMIO + 0x600000;
    fs_ring = setup_virtio(slot, fs_bar, VMAPPLE_MEM + 0x3000000) + 0x4000; /* queue 1 */
    char tag[37] = {0};
    for (int i = 0; i < 36; i++) tag[i] = (char)rd8(fs_bar + 0x2000 + i);
    check("tag in the device config", strcmp(tag, HV_VFS_TAG), 0);
    check("one request queue", rd32(fs_bar + 0x2000 + 36), 1);

    uint32_t init[16] = {7, 36, 16384, 0x60000000};
    uint32_t io[16] = {0}, n = 0;
    check("INIT", (uint32_t)fs_call(26, 0, init, sizeof init, io, sizeof io, &n), 0);
    check("INIT reply size", n, 64);
    check("INIT version", io[0] << 8 | io[1], 7u << 8 | 36);
    check("INIT max_write", io[5], 1u << 20);

    int32_t err;
    uint32_t mode = 0;
    uint64_t hello = fs_lookup(1, "hello.txt", &err, &mode);
    check("LOOKUP a file", err == 0 && hello > 1, 1);
    check("LOOKUP mode", mode & S_IFMT, S_IFREG);
    uint64_t fh = fs_open(hello, 0, &err);
    check("OPEN", err == 0 && fh, 1);
    uint64_t rd[5] = {fh, 0, 4096};
    char text[64] = {0};
    check("READ", (uint32_t)fs_call(15, hello, rd, 40, text, sizeof text, &n), 0);
    check("READ data", n == 10 && !memcmp(text, "hello, mac", 10), 1);
    uint64_t rel[3] = {fh};
    check("RELEASE", (uint32_t)fs_call(18, hello, rel, 24, NULL, 0, NULL), 0);
    check("READ after RELEASE refused", (uint32_t)fs_call(15, hello, rd, 40, text, sizeof text, NULL), (uint32_t)-9);

    /* Nothing leads out of the folder: names are single components, ".." stops at the top, links aren't followed. */
    uint64_t up = fs_lookup(1, "..", &err, NULL);
    check("'..' of the folder is the folder", err == 0 && up == 1, 1);
    fs_lookup(1, "../hello.txt", &err, NULL);
    check("a path as a name refused", (uint32_t)err, (uint32_t)-22);
    uint64_t out = fs_lookup(1, "out", &err, &mode);
    check("a link looked up as a link", err == 0 && (mode & S_IFMT) == S_IFLNK, 1);
    fs_lookup(out, "hosts", &err, NULL);
    check("not through a link to a folder", err < 0, 1);
    fs_open(out, 0, &err);
    check("a link not opened", err < 0, 1);
    uint64_t sub = fs_lookup(1, "sub", &err, NULL);
    uint8_t ln[8 + 16];
    memcpy(ln, &out, 8);
    memcpy(ln + 8, "lnk", 4);
    fs_call(13, sub, ln, 12, NULL, 0, NULL); /* a hard link to the link: whatever it does, it stays a link */
    struct stat st;
    char path[1024];
    snprintf(path, sizeof path, "%s/sub/lnk", dir);
    check("a hard link of a link is a link", lstat(path, &st) != 0 || S_ISLNK(st.st_mode), 1);

    /* CREATE, WRITE, then RENAME into the subfolder. */
    uint8_t cr[16 + 16] = {0};
    uint32_t cflags = 01 | 0100, cmode = 0644;
    memcpy(cr, &cflags, 4), memcpy(cr + 4, &cmode, 4);
    memcpy(cr + 16, "new.txt", 8);
    uint8_t co[144] = {0};
    check("CREATE", (uint32_t)fs_call(35, 1, cr, 24, co, sizeof co, &n), 0);
    check("CREATE reply size", n, 144);
    uint64_t nid, nfh;
    memcpy(&nid, co, 8), memcpy(&nfh, co + 128, 8);
    uint8_t wr[40 + 3] = {0};
    memcpy(wr, &nfh, 8);
    uint32_t wsize = 3;
    memcpy(wr + 16, &wsize, 4);
    memcpy(wr + 40, "abc", 3);
    uint32_t wo[2] = {0};
    check("WRITE", (uint32_t)fs_call(16, nid, wr, sizeof wr, wo, 8, NULL), 0);
    check("WRITE size", wo[0], 3);
    rel[0] = nfh;
    fs_call(18, nid, rel, 24, NULL, 0, NULL);
    uint8_t rn[8 + 8 + 10] = {0};
    memcpy(rn, &sub, 8);
    memcpy(rn + 8, "new.txt", 8);
    memcpy(rn + 16, "moved.txt", 10);
    check("RENAME", (uint32_t)fs_call(12, 1, rn, sizeof rn, NULL, 0, NULL), 0);
    snprintf(path, sizeof path, "%s/sub/moved.txt", dir);
    char back[8] = {0};
    int fd = open(path, O_RDONLY);
    check("the write reached the folder", fd >= 0 && read(fd, back, sizeof back) == 3 && !memcmp(back, "abc", 3), 1);
    if (fd >= 0) close(fd);

    uint8_t sf[80] = {0};
    check("STATFS", (uint32_t)fs_call(17, 1, NULL, 0, sf, sizeof sf, NULL), 0);
    uint32_t bsize;
    memcpy(&bsize, sf + 40, 4);
    check("STATFS I/O size", bsize, 1u << 20);

    /* Saved and put back: the nodes the guest holds stay valid. */
    size_t len = hv_virtio_fs_state(f, NULL, 0);
    uint8_t *saved = malloc(len);
    check("state saved", hv_virtio_fs_state(f, saved, len), len);
    check("state put back", (uint32_t)hv_virtio_fs_set_state(f, saved, len), 0);
    free(saved);
    fh = fs_open(hello, 0, &err);
    check("a node from before still opens", err == 0 && fh, 1);
    rd[0] = fh;
    memset(text, 0, sizeof text);
    check("and reads", (uint32_t)fs_call(15, hello, rd, 40, text, sizeof text, &n) == 0 && n == 10, 1);

    /* macOS keeps a folder's handle open and lists through it again: each listing shows what changed since. */
    uint64_t dh = fs_opendir(1);
    check("not there yet", fs_lists_fh(1, dh, "late.txt"), 0);
    snprintf(path, sizeof path, "%s/late.txt", dir);
    close(open(path, O_CREAT | O_WRONLY, 0644));
    check("a file made on the iPad shows in the next listing", fs_lists_fh(1, dh, "late.txt"), 1);
    unlink(path);
    check("and is gone from the one after", fs_lists_fh(1, dh, "late.txt"), 0);
    fs_releasedir(1, dh);

    /* A folder added from elsewhere: at the top of the share, by name, in place of a real entry of that name. */
    char card[1100];
    snprintf(card, sizeof card, "%s-card", dir);
    mkdir(card, 0755);
    snprintf(path, sizeof path, "%s/card.txt", card);
    int cf = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    check("card fixture", cf >= 0 && write(cf, "on the card", 11) == 11, 1);
    if (cf >= 0) close(cf);
    snprintf(path, sizeof path, "%s/Card", dir);
    mkdir(path, 0755); /* a real folder by the same name, hidden while the card is shared */
    check("add a folder", (uint32_t)hv_virtio_fs_add_folder("Card", card), 0);
    check("a name with a slash refused", (uint32_t)hv_virtio_fs_add_folder("a/b", card), (uint32_t)-EINVAL);
    check("listed at the top", fs_lists(1, "Card"), 1);
    uint64_t top = fs_lookup(1, "Card", &err, &mode);
    check("looked up as a folder", err == 0 && top > 1 && (mode & S_IFMT) == S_IFDIR, 1);
    check("the same node again", fs_lookup(1, "Card", &err, NULL), top);
    check("its listing is the card's", fs_lists(top, "card.txt"), 1);
    uint64_t cardfile = fs_lookup(top, "card.txt", &err, NULL);
    fh = fs_open(cardfile, 0, &err);
    rd[0] = fh;
    memset(text, 0, sizeof text);
    check("read from the added folder", fs_call(15, cardfile, rd, 40, text, sizeof text, &n) == 0 && n == 11 && !memcmp(text, "on the card", 11), 1);
    rel[0] = fh;
    fs_call(18, cardfile, rel, 24, NULL, 0, NULL);
    memcpy(cr + 16, "made.txt", 9);
    check("CREATE in the added folder", (uint32_t)fs_call(35, top, cr, 25, co, sizeof co, NULL), 0);
    memcpy(&nfh, co + 128, 8);
    rel[0] = nfh;
    fs_call(18, top, rel, 24, NULL, 0, NULL);
    snprintf(path, sizeof path, "%s/made.txt", card);
    check("made on the card", access(path, F_OK), 0);
    uint64_t cards_up = fs_lookup(top, "..", &err, NULL);
    check("'..' of the added folder is the top", cards_up, 1);
    check("the Mac can't remove it", (uint32_t)fs_call(11, 1, "Card", 5, NULL, 0, NULL), (uint32_t)-1);
    uint8_t md[8 + 5] = {0};
    memcpy(md + 8, "Card", 5);
    check("or make one by its name", (uint32_t)fs_call(9, 1, md, sizeof md, co, 128, NULL), (uint32_t)-17);
    memcpy(rn, &sub, 8);
    memcpy(rn + 8, "Card\0x\0", 7);
    check("or rename it", (uint32_t)fs_call(12, 1, rn, 15, NULL, 0, NULL), (uint32_t)-1);
    uint8_t sfc[80] = {0};
    check("STATFS of the added folder", (uint32_t)fs_call(17, top, NULL, 0, sfc, sizeof sfc, NULL), 0);

    /* Saved and put back with the folder still added: its node finds it again by name. */
    len = hv_virtio_fs_state(f, NULL, 0);
    saved = malloc(len);
    hv_virtio_fs_state(f, saved, len);
    check("put back with an added folder", (uint32_t)hv_virtio_fs_set_state(f, saved, len), 0);
    free(saved);
    check("its node still reads the card", fs_lists(top, "card.txt"), 1);

    /* Shared again (the iPad does so each time Details opens): the same folder changes nothing; another folder at the
       same path (a drive connected anew) replaces it, and the old node is stale. */
    check("the same folder again", (uint32_t)hv_virtio_fs_add_folder("Card", card), 0);
    check("its node is kept", fs_lists(top, "card.txt"), 1);
    char moved[1200];
    snprintf(moved, sizeof moved, "%s-old", card);
    rename(card, moved);
    mkdir(card, 0755);
    check("a new folder at the same path", (uint32_t)hv_virtio_fs_add_folder("Card", card), 0);
    check("the old node is gone", fs_lookup(top, "card.txt", &err, NULL) == 0 && err == -2, 1);
    uint64_t fresh = fs_lookup(1, "Card", &err, NULL);
    check("the name finds the new folder", err == 0 && fresh != top && fs_lists(fresh, "card.txt") == 0, 1);
    rmdir(card);
    rename(moved, card);
    check("and back", (uint32_t)hv_virtio_fs_add_folder("Card", card), 0);
    check("the name finds the card again", fs_lists(fs_lookup(1, "Card", &err, NULL), "card.txt"), 1);

    /* Taken away while the Mac runs: gone from the top, the real folder is back, the old node is stale. */
    hv_virtio_fs_remove_folder("Card");
    check("no longer listed", fs_lists(1, "card.txt") == 0 && fs_lookup(top, "card.txt", &err, NULL) == 0 && err == -2, 1);
    uint64_t real = fs_lookup(1, "Card", &err, NULL);
    check("the real folder by that name is back", err == 0 && real != top && fs_lists(real, "card.txt") == 0, 1);
    unlink(path);
    snprintf(path, sizeof path, "%s/card.txt", card);
    unlink(path);
    rmdir(card);
    snprintf(path, sizeof path, "%s/Card", dir);
    rmdir(path);
}

static void test_virtio_blk(HvDisk *aux) {
    int slot = (int)find_slot(0x106b, 0x1a00, 0);
    check("Apple virtio-blk (aux) enumerated", slot != (int)~0u, 1);
    if (slot < 0 || slot >= 32) return;
    check("class: SCSI storage", rd32(VMAPPLE_PCIE_ECAM + ((uint64_t)slot << 15) + 8) >> 8, 0x010000);
    /* Walk the capabilities as AppleVirtIO's transport does: vendor data, cfg_type 9, vendor 0x106b. */
    {
        uint64_t c = VMAPPLE_PCIE_ECAM + ((uint64_t)slot << 15);
        int found = 0;
        for (uint8_t at = rd8(c + 0x34); at; at = rd8(c + at + 1)) {
            if (rd8(c + at) != 0x09 || rd8(c + at + 3) != 9) continue;
            uint16_t vend = (uint16_t)(rd8(c + at + 4) | rd8(c + at + 5) << 8);
            if (vend == 0x106b && rd8(c + at + 2) >= 6 + 8 && (rd8(c + at + 6) & 1)) found = 1;
        }
        check("Apple vendor data says: not inline-encrypted", found, 1);
    }
    uint64_t bar = VMAPPLE_PCIE_MMIO + 0x100000;
    uint64_t ring = setup_virtio(slot, bar, VMAPPLE_MEM + 0x100000);
    check("blk capacity", rd32(bar + 0x2000), (uint32_t)(aux->size / 512));
    check("apple type in max_secure_erase_sectors", rd32(bar + 0x2000 + 60), HV_VBLK_AUX);

    uint64_t hdr = VMAPPLE_MEM + 0x200000, data = hdr + 0x1000, status = hdr + 0x3000;
    /* read sectors 5-6 */
    uint32_t h[4] = {0, 0, 5, 0};
    memcpy(ram(hdr), h, 16);
    put_desc(ring, 0, hdr, 16, 1, 1);
    put_desc(ring, 1, data, 1024, 1 | 2, 2);
    put_desc(ring, 2, status, 1, 2, 0);
    ram(status)[0] = 0xff;
    offer(ring, 0);
    wr16(bar + 0x3000, 0);
    hv_virtio_blk_drain(board.aux_blk); /* requests complete on the worker thread */
    static uint8_t want[1024];
    hv_disk_read(aux, 5 * 512, want, 1024);
    check("blk read completed", used_idx(ring), 1);
    check("blk read status", ram(status)[0], 0);
    check("blk read data", memcmp(ram(data), want, 1024), 0);
    int line = 32 + VMAPPLE_IRQ_PCIE + slot;
    check("INTx raised", board.gic->level[line], 1);
    check("ISR", rd8(bar + 0x1000), 1);
    check("ISR read drops INTx", board.gic->level[line], 0);

    /* write sector 9, then read it back from the file */
    h[0] = 1;
    h[2] = 9;
    memcpy(ram(hdr), h, 16);
    for (int i = 0; i < 512; i++) ram(data)[i] = (uint8_t)(i ^ 0x5a);
    put_desc(ring, 3, hdr, 16, 1, 4);
    put_desc(ring, 4, data, 512, 1, 5);
    put_desc(ring, 5, status, 1, 2, 0);
    offer(ring, 3);
    wr16(bar + 0x3000, 0);
    hv_virtio_blk_drain(board.aux_blk); /* requests complete on the worker thread */
    uint8_t back[512];
    hv_disk_read(aux, 9 * 512, back, 512);
    check("blk write status", ram(status)[0], 0);
    check("blk write reached the file", memcmp(back, ram(data), 512), 0);

    /* Apple barrier, then an unknown type */
    h[0] = 0x10000;
    memcpy(ram(hdr), h, 16);
    put_desc(ring, 6, hdr, 16, 1, 7);
    put_desc(ring, 7, status, 1, 2, 0);
    offer(ring, 6);
    wr16(bar + 0x3000, 0);
    hv_virtio_blk_drain(board.aux_blk); /* requests complete on the worker thread */
    check("Apple barrier OK", ram(status)[0], 0);
    h[0] = 77;
    memcpy(ram(hdr), h, 16);
    offer(ring, 6);
    wr16(bar + 0x3000, 0);
    hv_virtio_blk_drain(board.aux_blk); /* requests complete on the worker thread */
    check("unknown request UNSUPP", ram(status)[0], 2);
    check("four requests used", used_idx(ring), 4);
    rd8(bar + 0x1000);

    /* A split OUT request may put data after the header in the same descriptor. */
    uint8_t original[512], joined[512];
    uint64_t end_sector = aux->size / 512 - 1;
    check("read last sector before gather", hv_disk_read(aux, end_sector * 512, original, 512), 0);
    h[0] = 1; h[2] = (uint32_t)end_sector;
    memcpy(ram(hdr), h, sizeof h);
    for (int i = 0; i < 512; i++) joined[i] = (uint8_t)(original[i] ^ 0xb3);
    memcpy(ram(hdr) + 16, joined, 193);
    memcpy(ram(data), joined + 193, 512 - 193);
    put_desc(ring, 0, hdr, 16 + 193, 1, 1);
    put_desc(ring, 1, data, 512 - 193 + 1, 1, 2);
    put_desc(ring, 2, status, 1, 2, 0);
    offer(ring, 0); wr16(bar + 0x3000, 0); hv_virtio_blk_drain(board.aux_blk);
    check("whole write crossing end refused", ram(status)[0], 1);
    check("read back rejected write", hv_disk_read(aux, end_sector * 512, back, 512), 0);
    check("out-of-range write preserves sector", memcmp(back, original, 512), 0);
    put_desc(ring, 1, data, 512 - 193, 1, 2);
    offer(ring, 0); wr16(bar + 0x3000, 0); hv_virtio_blk_drain(board.aux_blk);
    check("gather write status", ram(status)[0], 0);
    check("sync gather write", hv_disk_sync(aux), 0);
    check("read back gather write", hv_disk_read(aux, end_sector * 512, back, 512), 0);
    check("gather write both fragments", memcmp(back, joined, 512), 0);
    HvDisk alternate = *aux;
    alternate.wfd = aux->fd;
    alternate.fd = -1; /* test the explicit writer the uncached mode uses */
    struct iovec pieces[] = {{original, 193}, {original, 0}, {original + 193, 319}};
    alternate.readonly = 1;
    check("readonly gather refused", hv_disk_writev(&alternate, end_sector * 512, pieces, 3), 0);
    check("read after readonly request", hv_disk_read(aux, end_sector * 512, back, 512), 0);
    check("readonly gather preserves sector", memcmp(back, joined, 512), 0);
    alternate.readonly = 0;
    check("alternate writer and empty segment", hv_disk_writev(&alternate, end_sector * 512, pieces, 3), 512);
    check("read after alternate writer", hv_disk_read(aux, end_sector * 512, back, 512), 0);
    check("alternate gather offsets preserved", memcmp(back, original, 512), 0);

    /* Noncontiguous destinations; the trailing byte of the last buffer is status, not disk data. */
    status = hdr + 0x13000;
    h[0] = 0;
    h[2] = 5;
    memcpy(ram(hdr), h, sizeof h);
    put_desc(ring, 0, hdr, 16, 1, 1);
    put_desc(ring, 1, data, 333, 1 | 2, 2);
    put_desc(ring, 2, status, 1024 - 333 + 1, 2, 0);
    memset(ram(data), 0xcc, 334);
    memset(ram(status), 0xcc, 1024 - 333 + 2);
    offer(ring, 0);
    wr16(bar + 0x3000, 0);
    hv_virtio_blk_drain(board.aux_blk);
    check("scatter read first fragment", memcmp(ram(data), want, 333), 0);
    check("scatter read second fragment", memcmp(ram(status), want + 333, 1024 - 333), 0);
    check("scatter read trailing status", ram(status)[1024 - 333], 0);
    check("scatter read first guard", ram(data)[333], 0xcc);
    check("scatter read last guard", ram(status)[1024 - 333 + 1], 0xcc);

    h[2] = 0; h[3] = 1u << 23; /* sector * 512 would wrap back to offset zero */
    memcpy(ram(hdr), h, sizeof h);
    memset(ram(data), 0xcc, 333);
    offer(ring, 0);
    wr16(bar + 0x3000, 0);
    hv_virtio_blk_drain(board.aux_blk);
    check("wrapped sector is rejected", ram(status)[1024 - 333], 1);
    check("invalid read preserves buffer", ram(data)[0], 0xcc);

    /* Simulate a disconnected or truncated backing file after the VM learned its capacity. */
    check("truncate aux fixture mid-read", ftruncate(aux->fd, (off_t)(aux->offset + 5 * 512 + 401)), 0);
    h[2] = 5; h[3] = 0;
    memcpy(ram(hdr), h, sizeof h);
    memset(ram(status), 0xcc, 1024 - 333 + 1);
    HvRam *r = hv_ram_lookup(&m, data);
    uint64_t first_page = (data - r->pa) >> HV_TLB_PAGE_BITS;
    uint64_t second_page = (status - r->pa) >> HV_TLB_PAGE_BITS;
    r->code_pages[first_page] = r->code_pages[second_page] = 1;
    offer(ring, 0);
    wr16(bar + 0x3000, 0);
    hv_virtio_blk_drain(board.aux_blk);
    check("short scatter read fails", ram(status)[1024 - 333], 1);
    check("short scatter read first fragment", memcmp(ram(data), want, 333), 0);
    check("short scatter read partial fragment", memcmp(ram(status), want + 333, 401 - 333), 0);
    check("short scatter read untouched suffix", ram(status)[401 - 333], 0xcc);
    check("short scatter invalidates first code page", r->code_pages[first_page], 0);
    check("short scatter invalidates partly filled code page", r->code_pages[second_page], 0);
    check("restore aux fixture size", ftruncate(aux->fd, (off_t)(aux->offset + aux->size)), 0);
    rd8(bar + 0x1000);
}

static uint8_t sent[2048];
static uint32_t sent_len;
static void capture_tx(void *opaque, const uint8_t *frame, uint32_t len) {
    (void)opaque;
    memcpy(sent, frame, len < sizeof sent ? len : sizeof sent);
    sent_len = len;
}

static void test_virtio_net(void) {
    int slot = (int)find_slot(0x1af4, 0x1041, 0);
    check("virtio-net enumerated", slot >= 0 && slot < 32, 1);
    if (slot < 0 || slot >= 32) return;
    uint64_t bar = VMAPPLE_PCIE_MMIO + 0x200000;
    uint64_t ring = setup_virtio(slot, bar, VMAPPLE_MEM + 0x300000);
    check("net MAC in config", rd8(bar + 0x2000 + 5), 0x56);
    board.net->transmit = capture_tx;
    uint64_t rxq = ring, txq = ring + 0x4000, buf = VMAPPLE_MEM + 0x400000;
    /* transmit: 12-byte header + 60-byte frame */
    memset(ram(buf), 0, 12);
    for (int i = 0; i < 60; i++) ram(buf + 12)[i] = (uint8_t)i;
    put_desc(txq, 0, buf, 72, 0, 0);
    offer(txq, 0);
    wr16(bar + 0x3000 + 4, 1);
    check("TX frame length", sent_len, 60);
    check("TX frame bytes", sent[59], 59);
    /* receive */
    uint8_t frame[64];
    for (int i = 0; i < 64; i++) frame[i] = (uint8_t)(0xa0 + i);
    check("RX with no buffer drops", hv_virtio_net_receive(board.net, frame, 64), 0);
    put_desc(rxq, 0, buf + 0x1000, 2048, 2, 0);
    offer(rxq, 0);
    wr16(bar + 0x3000, 0);
    check("RX delivered", hv_virtio_net_receive(board.net, frame, 64), 1);
    check("RX bytes", memcmp(ram(buf + 0x1000 + 12), frame, 64), 0);
    uint32_t used_len;
    memcpy(&used_len, ram(rxq + 0x2000 + 8), 4);
    check("RX used length", used_len, 76);
}

/* The battery (Apple's virtual battery, PCI 106b:1a07): the driver's 12-byte buffer gets the host's state
   {type 1, f64 percent, plugged, charging, full} once per change, again after the driver resets. */
static void test_virtio_power(void) {
    int slot = (int)find_slot(0x106b, 0x1a07, 0);
    check("battery enumerated (HV_BATTERY)", slot >= 0 && slot < 32, 1);
    if (slot < 0 || slot >= 32 || !board.power) return;
    uint64_t bar = VMAPPLE_PCIE_MMIO + 0x700000;
    check("subsystem is Apple's battery", rd32(VMAPPLE_PCIE_ECAM + ((uint64_t)slot << 15) + 0x2c), 0x1a07106bu);
    uint64_t ring = setup_virtio(slot, bar, VMAPPLE_MEM + 0x3800000), buf = VMAPPLE_MEM + 0x3900000;
    check("config byte 0: a battery", rd8(bar + 0x2000), 0);
    memset(ram(buf), 0xee, 16);
    put_desc(ring, 0, buf, 12, 2, 0); /* device-writable */
    offer(ring, 0);
    wr16(bar + 0x3000, 0);
    check("state handed over at once (HV_BATTERY=37,charging)", used_idx(ring), 1);
    check("used length 12", rd32(ring + 0x2000 + 4 + 4), 12);
    double pct;
    memcpy(&pct, ram(buf + 1), 8);
    check("message type 1", ram(buf)[0], 1);
    check("percent 37", (uint64_t)(pct * 100), 3700);
    check("plugged, charging, not full", ram(buf)[9] << 16 | ram(buf)[10] << 8 | ram(buf)[11], 0x010100);
    check("bytes after the message untouched", ram(buf)[12], 0xee);
    hv_virtio_power_poll(board.power);
    check("no change: nothing more", board.power->messages, 1);
    hv_power_set(36.5, 0, 0, 0);
    hv_virtio_power_poll(board.power);
    check("a change waits for the driver's buffer", board.power->messages, 1);
    offer(ring, 0);
    wr16(bar + 0x3000, 0);
    memcpy(&pct, ram(buf + 1), 8);
    check("then goes: 36.5%, on battery", (uint64_t)(pct * 10) << 8 | ram(buf)[9] << 2 | ram(buf)[10] << 1 | ram(buf)[11], 365u << 8);
    hv_power_set(250, 1, 0, 1);
    offer(ring, 0);
    hv_virtio_power_poll(board.power);
    memcpy(&pct, ram(buf + 1), 8);
    check("percent kept within 0-100, full", (uint64_t)pct << 8 | ram(buf)[11], 100u << 8 | 1);
    wr8(bar + 0x14, 0); /* the driver resets and starts again */
    ring = setup_virtio(slot, bar, VMAPPLE_MEM + 0x3800000);
    put_desc(ring, 0, buf, 12, 2, 0);
    offer(ring, 0);
    wr16(bar + 0x3000, 0);
    check("a new driver gets the state again", board.power->messages, 4);
    put_desc(ring, 1, buf, 8, 2, 0);
    hv_power_set(50, 0, 0, 0);
    offer(ring, 1);
    wr16(bar + 0x3000, 0);
    check("a buffer too small: used with nothing", rd32(ring + 0x2000 + 4 + 8 + 4), 0);
}

/* The memory balloon: a new target reaches the driver (config change interrupt), inflated 16 KB pages go back
   to the OS (with the RAM file under the board, as holes: they read as zero at once), a page with only some
   of its 4 KB quarters stays, a driver listing one page number per 16 KB page works too, and deflate counts. */
static void put_pfns(uint64_t buf, const uint32_t *pfn, int n) { memcpy(ram(buf), pfn, 4u * n); }

static void test_virtio_balloon(void) {
    int slot = (int)find_slot(0x1af4, 0x1045, 0);
    check("virtio-balloon enumerated (HV_BALLOON)", slot >= 0 && slot < 32, 1);
    if (slot < 0 || slot >= 32 || !board.balloon) return;
    HvVirtioBalloon *b = board.balloon;
    check("balloon has the RAM file", b->ram_fd >= 0, 1);
    uint64_t bar = VMAPPLE_PCIE_MMIO + 0x300000;
    uint64_t ring = setup_virtio(slot, bar, VMAPPLE_MEM + 0x1000000);
    uint64_t inq = ring, deq = ring + 0x4000, list = VMAPPLE_MEM + 0x1800000, pages = VMAPPLE_MEM + 0x2000000;
    rd8(bar + 0x1000); /* clear the ISR */
    hv_virtio_balloon_set_target(b, 1 << 20);
    hv_virtio_balloon_poll(b);
    check("num_pages in 4 KB pages", rd32(bar + 0x2000), 256);
    check("config change in the ISR", rd8(bar + 0x1000) & 2, 2);
    /* three 16 KB pages of 0x5a: the first and third listed whole, the second missing a quarter */
    memset(ram(pages), 0x5a, 3 * 0x4000);
    uint32_t p0 = (uint32_t)(pages >> 12);
    uint32_t pfn[11] = {p0, p0 + 1, p0 + 2, p0 + 3, p0 + 4, p0 + 5, p0 + 7, p0 + 8, p0 + 9, p0 + 10, p0 + 11};
    put_pfns(list, pfn, 11);
    put_desc(inq, 0, list, 44, 0, 0);
    offer(inq, 0);
    wr16(bar + 0x3000, 0);
    check("inflate element used", used_idx(inq), 1);
    check("two whole pages given back", b->given_back, 2);
    check("the page missing a quarter kept", b->partial, 1);
    check("given-back page reads zero", rd32(pages), 0);
    check("given-back page's end reads zero", rd32(pages + 0x3ffc), 0);
    check("kept page keeps its bytes", rd8(pages + 0x4000), 0x5a);
    check("third page reads zero", rd32(pages + 0x8000), 0);
    /* a driver that lists one page number per 16 KB page (quarter 0 only) */
    memset(ram(pages + 0xc000), 0x77, 2 * 0x4000);
    uint32_t whole[2] = {p0 + 12, p0 + 16};
    put_pfns(list, whole, 2);
    put_desc(inq, 1, list, 8, 0, 0);
    offer(inq, 1);
    wr16(bar + 0x3000, 0);
    check("one number per 16 KB page: both given back", b->given_back, 4);
    check("...and read zero", rd8(pages + 0x10000) | rd8(pages + 0xc000), 0);
    /* the driver says how much it holds */
    wr32(bar + 0x2000 + 4, 256);
    check("actual read back", hv_virtio_balloon_actual(b), 1 << 20);
    check("num_pages stays the host's", (wr32(bar + 0x2000, 7), rd32(bar + 0x2000)), 256);
    /* deflate the first page */
    put_pfns(list, pfn, 4);
    put_desc(deq, 0, list, 16, 0, 0);
    offer(deq, 0);
    wr16(bar + 0x3000 + 4, 1);
    check("deflate element used", used_idx(deq), 1);
    check("deflated page taken back", b->taken_back, 1);
    check("page numbers outside RAM ignored", b->out_of_ram, 0);
    /* anonymous RAM (the phone's): pages are marked reusable */
    HvVirtioBalloon *a = hv_virtio_balloon_create(&m, board.pcie, board.ram, VMAPPLE_MEM, RAM_SIZE, -1);
    int aslot = (int)find_slot(0x1af4, 0x1045, 1);
    uint64_t abar = VMAPPLE_PCIE_MMIO + 0x380000;
    uint64_t aring = setup_virtio(aslot, abar, VMAPPLE_MEM + 0x1100000);
    put_pfns(list + 0x1000, pfn, 4);
    put_desc(aring, 0, list + 0x1000, 16, 0, 0);
    offer(aring, 0);
    wr16(abar + 0x3000, 0);
    check("anonymous: page given back", a->given_back, 1);
    check("anonymous: madvise did not fail", a->failed, 0);
}

/* FIPS-197 appendix C.1: AES-128, key 000102..0f, plaintext 00112233..ff. */
static void test_aes(void) {
    const uint64_t fifo = VMAPPLE_AES_1 + 0x200, src = VMAPPLE_MEM + 0x500000, dst = src + 0x100;
    static const uint8_t pt[16] = {0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
                                   0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff};
    static const uint8_t ct[16] = {0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30,
                                   0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a};
    memcpy(ram(src), pt, 16);
    check("aes status at reset", rd32(VMAPPLE_AES_1 + 0x0c), 0x3f80);
    wr32(fifo, 1u << 28 | 1u << 20); /* KEY: context 0, AES-128, encrypt, ECB */
    for (int i = 0; i < 4; i++) wr32(fifo, 0x03020100u + 0x04040404u * (uint32_t)i);
    wr32(fifo, 5u << 28 | 16); /* DATA: 16 bytes */
    wr32(fifo, 0);
    wr32(fifo, (uint32_t)src);
    wr32(fifo, (uint32_t)dst);
    check("aes-128 ECB known answer", memcmp(ram(dst), ct, 16), 0);
    wr32(VMAPPLE_AES_1 + 0x1c, 1u << 5);
    wr32(fifo, 8u << 28 | 1u << 27 | 0x42); /* FLAG with interrupt */
    check("aes flag raises SPI 0x12", board.gic->level[32 + VMAPPLE_IRQ_AES], 1);
    check("aes flag info", rd32(VMAPPLE_AES_1 + 0x30), 0x42);
    wr32(VMAPPLE_AES_1 + 0x18, 1u << 5);
    check("aes interrupt cleared", board.gic->level[32 + VMAPPLE_IRQ_AES], 0);
}

static char uart_out[128];
static int uart_n;
static void capture_uart(void *opaque, uint8_t c) {
    (void)opaque;
    if (uart_n < (int)sizeof uart_out - 1) uart_out[uart_n++] = (char)c;
}

static void test_guest_programs(void) {
    static HvCpu init;
    hv_machine_add_ram(&m, (uint64_t)(uintptr_t)devices_programs_begin, devices_programs_finish - devices_programs_begin,
                       (void *)devices_programs_begin, 1);
    static const TestProgram timer = TEST_PROGRAM(p_timer_irq), uart = TEST_PROGRAM(p_uart);

    /* Fresh GIC state for the guest to configure. */
    HvGic *g = board.gic;
    memset(g->enabled, 0, sizeof g->enabled);
    memset(g->cpu[0].enabled, 0, sizeof g->cpu[0].enabled);
    g->ctlr = 0;
    g->cpu[0].igrpen1 = 0;
    g->cpu[0].waker = 6;
    memset(&init, 0, sizeof init);
    seed_cpu(&init, 3, VMAPPLE_MEM + 0x10000);
    uint64_t t0 = hv_counter();
    if (run_jit(&m, &timer, &init, &cpu, NULL) == 0) {
        check("timer IRQ INTID", cpu.x[20], 27);
        check("one IRQ", cpu.x[21], 1);
        check("waited about 1 ms (counter delta >= 24000)", cpu.x[11] - cpu.x[10] >= 24000, 1);
        check("not absurdly long (< 50 ms)", hv_counter() - t0 < 24000 * 50, 1);
        check("no stray exceptions", cpu.x[23], 0);
        check("RPR idle after EOI", cpu.x[12], 0xff);
    } else {
        failures++;
    }

    board.uart->output = capture_uart;
    memset(&init, 0, sizeof init);
    seed_cpu(&init, 4, VMAPPLE_MEM + 0x10000);
    if (run_jit(&m, &uart, &init, &cpu, NULL) == 0) {
        check("UART output", strcmp(uart_out, "hello from the guest\n"), 0);
        check("PL011 PeriphID0", cpu.x[4], 0x11);
    } else {
        failures++;
    }
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    setenv("HV_VT", "0", 1); /* its start tries this Mac's own decoders, which can take seconds */
    if (hv_machine_init(&m, 4 << 20) != 0) return 1;
    char root_path[1024], aux_path[1024];
    snprintf(root_path, sizeof root_path, "%s/hv-test-root.img", work_dir());
    snprintf(aux_path, sizeof aux_path, "%s/hv-test-aux.img", work_dir());
    if (make_disk(root_path, 1 << 20, 1) || make_disk(aux_path, 256 << 10, 2)) {
        printf("cannot create test disks in %s\n", work_dir());
        return 1;
    }
    static HvDisk root, aux;
    hv_disk_open(&root, root_path, 0, 0);
    hv_disk_open(&aux, aux_path, 16384, 0); /* as with auxiliary.bin: skip the 16 KB header */
    HvCfgParams cfg = {.nr_cpus = 1, .ecid = 0x1234, .mac_en0 = {2, 0, 0, 0x12, 0x34, 0x56}};
    /* The balloon, over guest RAM in a file (holes read as zero at once) */
    char ram_path[1024];
    snprintf(ram_path, sizeof ram_path, "%s/hv-test-ram", work_dir());
    setenv("HV_BALLOON", "0", 1);
    setenv("HV_BATTERY", "37,charging", 1);
    setenv("HV_RAM_FILE", ram_path, 1);
    setenv("HV_RAM_NO_LEDGER", "1", 1);
    setenv("HV_RAM_NO_PREFAULT", "1", 1);
    /* A shared folder: a file, a subfolder and a link that points out of it. */
    char share[1024], path[1100];
    snprintf(share, sizeof share, "%s/hv-test-share-XXXXXX", work_dir());
    if (!mkdtemp(share)) return 1;
    snprintf(path, sizeof path, "%s/hello.txt", share);
    int hf = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (hf < 0 || write(hf, "hello, mac", 10) != 10) return 1;
    close(hf);
    snprintf(path, sizeof path, "%s/sub", share);
    mkdir(path, 0755);
    snprintf(path, sizeof path, "%s/out", share);
    symlink("/etc", path);
    hv_virtio_fs_set_folder(share);
    static const uint8_t mac[6] = {2, 0, 0, 0x12, 0x34, 0x56};
    if (hv_vmapple_create(&board, &m, &cpu, RAM_SIZE, &root, &aux, &cfg, mac) != 0) return 1;
    hv_vmapple_reset_cpu(&board);
    check("reset pc", cpu.pc, VMAPPLE_FIRMWARE);
    check("aux disk skips its 16 KB header", aux.size, (256 << 10) - 16384);

    test_gic();
    test_simple_devices();
    test_bdif(&root, &aux);
    test_virtio_blk(&aux);
    test_virtio_fs(share);
    test_virtio_net();
    test_virtio_balloon();
    test_virtio_power();
    test_aes();
    /* MSI frame: valid type register, doorbell pends the INTID */
    check("msi type valid", rd32(VMAPPLE_GIC_MSI + 8) >> 31, 1);
    check("msi base", (rd32(VMAPPLE_GIC_MSI + 8) >> 16) & 0x1fff, VMAPPLE_MSI_BASE);
    wr32(VMAPPLE_GIC_MSI + 0x40, VMAPPLE_MSI_BASE + 3);
    check("msi doorbell pends the INTID", board.gic->latch[VMAPPLE_MSI_BASE + 3], 1);
    /* PL061: the power button, as macOS sets it up (only the power pin unmasked, rising edge) */
    const unsigned pwr = 1u << HV_PL061_POWER_PIN;
    wr32(VMAPPLE_GPIO + 0x40c, pwr); /* IEV: rising edge */
    wr32(VMAPPLE_GPIO + 0x410, pwr);
    check("gpio PeriphID0", rd32(VMAPPLE_GPIO + 0xfe0), 0x61);
    hv_pl061_set_input(board.gpio, 3, 1);
    check("gpio masked pin raises nothing", board.gic->level[32 + VMAPPLE_IRQ_GPIO], 0);
    hv_pl061_set_input(board.gpio, 3, 0);
    wr32(VMAPPLE_GPIO + 0x41c, 0xff);
    hv_pl061_set_input(board.gpio, HV_PL061_POWER_PIN, 1);
    check("gpio power pin reads high", rd32(VMAPPLE_GPIO + (pwr << 2)), pwr);
    check("gpio edge raises SPI 5", board.gic->level[32 + VMAPPLE_IRQ_GPIO], 1);
    wr32(VMAPPLE_GPIO + 0x41c, pwr);
    check("gpio interrupt cleared", board.gic->level[32 + VMAPPLE_IRQ_GPIO], 0);
    hv_pl061_set_input(board.gpio, HV_PL061_POWER_PIN, 0);
    check("gpio release (falling edge) raises nothing", board.gic->level[32 + VMAPPLE_IRQ_GPIO], 0);
    check("gpio power pin reads low", rd32(VMAPPLE_GPIO + (pwr << 2)), 0);
    test_guest_programs();

    hv_disk_close(&root);
    hv_disk_close(&aux);
    unlink(root_path);
    unlink(aux_path);
    const char *made[] = {"sub/moved.txt", "sub/lnk", "out", "hello.txt", NULL};
    for (int i = 0; made[i]; i++) {
        snprintf(path, sizeof path, "%s/%s", share, made[i]);
        unlink(path);
    }
    snprintf(path, sizeof path, "%s/sub", share);
    rmdir(path);
    rmdir(share);
    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}
