#include "machine.h"
#include "virtio_input.h"
#include "xhci.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Real virtio / xHCI input paths; count device wakes without running a guest CPU. */
static HvMachine machine;
static HvVirtioInput mouse;
static HvXhci pad;
static uint32_t guest[8192];

static void mouse_reports(void) {
    mouse.vio.m = &machine;
    pthread_mutex_init(&mouse.mu, NULL);
    const HvInputEvent axes[] = {{HV_EV_REL, HV_REL_X, -9}, {HV_EV_REL, HV_REL_Y, 3}};
    const HvInputEvent syn = {HV_EV_SYN, 0, 0};
    _Static_assert(sizeof(HvInputEvent) == 8, "mouse event wire size");

    for (int i = 0; i < 2; i++)
        hv_virtio_input_send(&mouse, axes[i].type, axes[i].code, axes[i].value);
    hv_virtio_input_send(&mouse, syn.type, syn.code, syn.value);
    assert(machine.stats.kick_src[3] == 3 && mouse.tail == 3);
    hv_virtio_input_report(&mouse, axes, 2);
    assert(machine.stats.kick_src[3] == 4 && mouse.tail == 6);
    assert(!memcmp(mouse.ring, mouse.ring + 3, 3 * sizeof(*axes)));
    hv_virtio_input_report(&mouse, NULL, 0);
    assert(machine.stats.kick_src[3] == 4 && mouse.tail == 6);

    mouse.head = mouse.tail = UINT32_MAX - 1;
    hv_virtio_input_report(&mouse, axes, 2);
    assert(mouse.tail == 1 && mouse.dropped == 0);
    assert(!memcmp(&mouse.ring[HV_VINPUT_RING - 2], axes, sizeof(axes)));
    assert(!memcmp(&mouse.ring[0], &syn, sizeof(syn)));

    /* Idle poll skips when head == tail (lock-free fast path). */
    mouse.vio.status = 4;
    mouse.vio.q[0].enabled = 1;
    mouse.head = mouse.tail;
    hv_virtio_input_poll(&mouse);
    assert(mouse.delivered == 0);
    pthread_mutex_destroy(&mouse.mu);
}

static void touch_reports(void) {
    pad.m = &machine;
    pthread_mutex_init(&pad.mu, NULL);
    pad.slots[1].dev = 1;
    pad.slots[1].ep_running[2] = 1;
    pad.slots[1].ep[2].dequeue = 0x1000;
    pad.slots[1].ep[2].ccs = 1;
    for (int i = 0; i < 7; i++) {
        uint32_t trb[4] = {0x2000 + 64u * i, 0, 64, 1 << 10 | 1};
        memcpy((uint8_t *)guest + 16 * i, trb, sizeof(trb));
    }
    machine.stats.kick_src[3] = 0;
    hv_xhci_touch(&pad, 1, 0, 300, 500, 10);
    hv_xhci_touch(&pad, 2, 0, 900, 500, 11);
    hv_xhci_touch(&pad, 1, 1, 310, 505, 18);
    hv_xhci_touch(&pad, 2, 1, 910, 505, 18);
    assert(pad.tp_rtail == 2 && machine.stats.kick_src[3] == 2);
    hv_xhci_touch_frame(&pad, 18);
    assert(pad.tp_rtail == 3 && machine.stats.kick_src[3] == 3);
    hv_xhci_touch(&pad, 1, 2, 0, 0, 21);
    hv_xhci_touch(&pad, 2, 2, 0, 0, 21);
    assert(pad.tp_rtail == 7 && machine.stats.kick_src[3] == 5);
    hv_xhci_poll(&pad);
    assert(pad.tp_delivered == 7 && pad.tp_rhead == pad.tp_rtail);
    assert(pad.tp_multi_logs == (getenv("HV_XHCI_LOG") ? 3u : 0u));
    const uint8_t *delivered = (const uint8_t *)guest + 0x1000;
    assert(pad.tp_rlen[2] == 30 && !memcmp(delivered + 2 * 64, pad.tp_reports[2], 30));
    assert(pad.tp_rlen[6] == 12 && !memcmp(delivered + 6 * 64, pad.tp_reports[6], 12));
    assert(pad.tp_ts == 24);
    /* Idle xHCI poll returns immediately without touching queues. */
    hv_xhci_poll(&pad);
    assert(pad.tp_delivered == 7);
    pthread_mutex_destroy(&pad.mu);
}

/* Give an endpoint no guest transfers until after the entire input burst. */
static void drain(HvXhci *x, int dev, unsigned slots, unsigned stride) {
    memset(guest, 0, sizeof guest);
    x->slots[1].dev = dev;
    x->slots[1].ep_running[2] = 1;
    x->slots[1].ep[2].dequeue = 0x1000;
    x->slots[1].ep[2].ccs = 1;
    for (unsigned i = 0; i < slots; i++) {
        uint32_t trb[4] = {0x3000u + stride * i, 0, stride, 1 << 10 | 1};
        memcpy((uint8_t *)guest + i * 16, trb, sizeof trb);
    }
    hv_xhci_poll(x);
}

static unsigned sample_ms(const uint8_t *r) {
    return (r[9] >> 3) | ((unsigned)r[10] << 5) | ((unsigned)r[11] << 13);
}

static int sample_x(const uint8_t *f) {
    int x = f[0] | ((f[1] & 0x1f) << 8);
    return (x & 0x1000 ? x - 0x2000 : x) + HV_TP_SENSOR_X / 2;
}

static void stalled_input(void) {
    HvXhci x = {.m = &machine};
    pthread_mutex_init(&x.mu, NULL);
    x.tp_rhead = x.tp_rtail = UINT32_MAX - 19;
    hv_xhci_touch(&x, 1, 0, 200, 500, 100);
    hv_xhci_touch(&x, 2, 0, 800, 500, 101);
    for (int i = 1; i <= 180; ++i) {
        int pos = i <= 90 ? i : 180 - i; /* one finger reverses while the other keeps moving */
        hv_xhci_touch(&x, 1, 1, 200 + pos, 500, 101 + 8 * i);
        hv_xhci_touch(&x, 2, 1, 800 + i, 500, 101 + 8 * i);
        hv_xhci_touch_frame(&x, 101 + 8 * i);
    }
    hv_xhci_touch(&x, 1, 2, 0, 0, 1550);
    hv_xhci_touch(&x, 2, 2, 0, 0, 1551);
    hv_xhci_touch_button(&x, 1);
    hv_xhci_touch_button(&x, 0);
    drain(&x, 1, HV_TP_REPORTS, 64);
    const uint8_t *out = (const uint8_t *)guest + 0x2000;
    unsigned n = (unsigned)x.tp_delivered;
    assert(n >= 10 && n <= HV_TP_REPORTS && x.tp_rhead == x.tp_rtail);
    assert(out[(n-1)*64+7] == 2 && out[(n-2)*64+1] == 1 && out[(n-1)*64+1] == 0);
    assert(out[12+8] % 16 == 1 && out[64+21+8] % 16 == 2);
    assert(sample_ms(out) == 100 && sample_ms(out + 64) == 101);
    /* The last two motion samples still have their original speed and two-finger geometry. */
    const uint8_t *last = out + (n - 7) * 64, *prev = last - 64;
    assert(sample_ms(prev) == 101 + 8 * 179 && sample_ms(last) == 101 + 8 * 180);
    assert(sample_x(last+12) == 200 && sample_x(last+21) == 980);
    assert(sample_x(prev+12) == 201 && sample_x(prev+21) == 979);
    int reversed = 0;
    for (unsigned i = 1; i < n - 6; i++) {
        const uint8_t *p = out + i * 64;
        if (sample_ms(p) == 101 + 8 * 90 && sample_x(p+12) == 290 && sample_x(p+21) == 890) reversed++;
    }
    assert(reversed == 1);
    assert((last[64+15] >> 5) == 7 && (last[64+24] >> 5) == 4);
    assert((last[2*64+12+8] & 15) == 2 && (last[3*64+15] >> 5) == 7 && last[4*64+7] == 2);
    for (unsigned i = 1; i < n - 2; i++) assert(sample_ms(out + i*64) > sample_ms(out + (i-1)*64));
    printf("stalled pad: %u USB reports, final two of 180 motion samples plus all release/button edges delivered\n", n);

    /* A stall filled only with edges has no disposable movement; still deliver the final released state. */
    x.tp_rhead = x.tp_rtail = x.tp_delivered = 0;
    for (int i = 0; i < HV_TP_REPORTS + 1; ++i) hv_xhci_touch_button(&x, !(i & 1));
    drain(&x, 1, HV_TP_REPORTS, 64);
    assert(x.tp_delivered == HV_TP_REPORTS && out[(HV_TP_REPORTS-1)*64+1] == 1);
    hv_xhci_touch_button(&x, 0);
    drain(&x, 1, HV_TP_REPORTS, 64);
    assert(x.tp_delivered == HV_TP_REPORTS + 1 && out[1] == 0);

    for (int i = 0; i < HV_XHCI_REPORTS - 1; ++i) hv_xhci_key(&x, 4, !(i & 1));
    hv_xhci_key(&x, 0xe1, 1);
    hv_xhci_key(&x, 0xe1, 0);
    hv_xhci_key(&x, 4, 0);
    drain(&x, 0, HV_XHCI_REPORTS, 8);
    assert(x.delivered == HV_XHCI_REPORTS && !memcmp(out + (HV_XHCI_REPORTS - 1)*8, (uint8_t[8]){0}, 8));
    pthread_mutex_destroy(&x.mu);
}

static void saved_input_validation(void) {
    HvXhci x = {0};
    x.tp_rhead = UINT32_MAX;
    x.tp_rtail = x.tp_rhead + 2;
    x.tp_rlen[0] = HV_TP_REPORT_LEN;
    x.tp_rlen[1] = 255; /* inactive slots may contain old bytes */
    for (unsigned len = 0; len <= UINT8_MAX; len++) {
        x.tp_rlen[HV_TP_REPORTS - 1] = (uint8_t)len;
        assert(hv_xhci_input_state_valid(&x) == (len >= 12 && len <= HV_TP_REPORT_LEN && (len-12)%9 == 0));
    }
    x.tp_rlen[HV_TP_REPORTS - 1] = 12;
    x.tp_rtail = x.tp_rhead + HV_TP_REPORTS + 1;
    assert(!hv_xhci_input_state_valid(&x));
    x.tp_rtail = x.tp_rhead;
    x.rtail = HV_XHCI_REPORTS + 1;
    assert(!hv_xhci_input_state_valid(&x));
    x.rtail = HV_XHCI_REPORTS;
    x.tp_f1_len = -1;
    assert(!hv_xhci_input_state_valid(&x));
    x.tp_f1_len = sizeof x.tp_f1 + 1;
    assert(!hv_xhci_input_state_valid(&x));
    x.tp_f1_len = sizeof x.tp_f1;
    assert(hv_xhci_input_state_valid(&x));
    x.abs_tail = HV_XHCI_REPORTS + 1;
    assert(!hv_xhci_input_state_valid(&x));
    x.abs_tail = HV_XHCI_REPORTS;
    assert(hv_xhci_input_state_valid(&x));
}

static void absolute_pointer_reports(void) {
    HvXhci x = {.m = &machine};
    pthread_mutex_init(&x.mu, NULL);
    /* Out-of-range coordinates rejected. */
    assert(!hv_xhci_absolute(&x, -1, 100, 0));
    assert(!hv_xhci_absolute(&x, 32768, 100, 0));
    assert(!hv_xhci_absolute(&x, 100, 32768, 0));
    assert(x.abs_tail == 0);

    /* Consecutive motion with unchanged buttons coalesces in place; a button edge keeps its slot and its place. */
    assert(hv_xhci_absolute(&x, 1000, 2000, 0));
    assert(hv_xhci_absolute(&x, 1500, 2500, 0));
    assert(x.abs_tail == 1);
    assert(hv_xhci_absolute(&x, 1504, 2504, 1)); /* the press */
    assert(hv_xhci_absolute(&x, 1600, 2600, 1)); /* a drag's first move, before the guest has read the press */
    assert(x.abs_tail == 3);
    assert(hv_xhci_absolute(&x, 1800, 2800, 1));
    assert(x.abs_tail == 3);
    assert(hv_xhci_absolute(&x, 1800, 2800, 0)); /* the release */
    assert(hv_xhci_absolute(&x, 3000, 3000, 0)); /* the next touch */
    assert(x.abs_tail == 5);

    /* Cancel clears any held button cleanly. */
    assert(hv_xhci_absolute(&x, 2000, 3000, 1));
    assert(x.abs_state[1] == 1);
    hv_xhci_absolute_cancel(&x);
    assert(x.abs_state[1] == 0 && x.abs_tail == 7);

    drain(&x, 2, 7, 8);
    assert(x.abs_head == x.abs_tail);
    /* Report 1: buttons, then twelve bits of X and twelve of Y. */
    static const int want[7][3] = {{0, 1500, 2500}, {1, 1504, 2504}, {1, 1800, 2800}, {0, 1800, 2800}, {0, 3000, 3000}, {1, 2000, 3000}, {0, 2000, 3000}};
    for (int i = 0; i < 7; i++) {
        const uint8_t *r = (const uint8_t *)guest + 0x2000 + i * 8;
        assert(r[0] == 1 && r[1] == want[i][0]);
        assert((r[2] | (r[3] & 15) << 8) == want[i][1] >> 3 && (r[3] >> 4 | r[4] << 4) == want[i][2] >> 3);
    }
    pthread_mutex_destroy(&x.mu);
}

/* ---- the touchscreen on port 5, set up by a small xHCI driver over the controller's own registers and rings ---- */

#define HC_DCBAA 0x1000
#define HC_ERST 0x1080
#define HC_EVENTS 0x1400 /* 64 TRBs */
#define HC_COMMANDS 0x1800
#define HC_INPUT 0x2000 /* the input context */
#define HC_DATA 0x2800  /* what control transfers read */
#define HC_CONTEXT(slot) (0x2c00u + 0x400u * (unsigned)(slot))
#define HC_EP0(slot) (0x3e00u + 0x200u * (unsigned)(slot))
#define HC_IN(slot) (0x4600u + 0x200u * (unsigned)(slot))
#define HC_REPORTS(slot) (0x4800u + 0x800u * (unsigned)(slot))
#define HC_SLOTS 4 /* as many as there is room for above */
#define HC_PORTSC5 (0x440 + 4 * 16)
enum { CCS = 1, PED = 2, PR = 1 << 4, PP = 1 << 9, CSC = 1 << 17, PRC = 1 << 21, PLS_POLLING = 7 << 5, PLS_RXDETECT = 5 << 5, FULL_SPEED = 1 << 10 };

typedef struct HcRing {
    uint32_t at, i, cycle; /* 32 TRBs, the last a link back */
} HcRing;
static HvPcie bus;
static HvXhci *hc;
static HcRing hc_commands, hc_ep0[HC_SLOTS + 1], hc_in[HC_SLOTS + 1];
static uint32_t hc_event_i, hc_event_cycle;
static uint8_t hc_config[34], hc_report_desc[1024];
static int hc_report_desc_len;

static void *ram(uint32_t pa) { return (uint8_t *)guest + (pa - 0x1000); }
static uint32_t rd32(uint32_t pa) { uint32_t v; memcpy(&v, ram(pa), 4); return v; }
static void wr32(uint32_t pa, uint32_t v) { memcpy(ram(pa), &v, 4); }
static uint32_t reg(uint32_t off) { return (uint32_t)hc->pci.bar_read(&hc->pci, 0, off, 4); }
static void set_reg(uint32_t off, uint64_t v, unsigned size) { hc->pci.bar_write(&hc->pci, 0, off, v, size); }

static uint32_t hc_put(HcRing *r, uint32_t d0, uint32_t d2, uint32_t d3) {
    if (r->i == 31) {
        memcpy(ram(r->at + 16 * r->i), (uint32_t[4]){r->at, 0, 0, 6 << 10 | 2 | r->cycle}, 16);
        r->i = 0, r->cycle ^= 1;
    }
    uint32_t pa = r->at + 16 * r->i++;
    memcpy(ram(pa), (uint32_t[4]){d0, 0, d2, d3 | r->cycle}, 16);
    return pa;
}

static int hc_event(uint32_t ev[4]) {
    memcpy(ev, ram(HC_EVENTS + 16 * hc_event_i), 16);
    if ((ev[3] & 1) != hc_event_cycle) return 0;
    if (++hc_event_i == 64) hc_event_i = 0, hc_event_cycle ^= 1;
    return 1;
}

static int hc_quiet(void) { uint32_t ev[4]; return !hc_event(ev); }

/* Exactly one event waits, and it says port 5 changed. */
static int hc_port5_event(void) {
    uint32_t ev[4];
    return hc_event(ev) && ev[3] >> 10 == 34 && ev[0] == 5u << 24 && ev[2] >> 24 == 1 && hc_quiet();
}

/* A new Mac, or one that restarted: the controller is made with the machine. */
static void hc_create(void) {
    assert((hc = hv_xhci_create(&machine, &bus)));
    hc->pci.config[5] |= 4; /* INTx off: there is no interrupt controller here */
}

static void hc_free(void) {
    pthread_mutex_destroy(&hc->mu);
    free(hc);
    memset(&bus, 0, sizeof bus);
}

/* The controller from its reset to running; returns the ports it told of. */
static unsigned hc_init(int run) {
    memset(guest, 0, sizeof guest);
    memset(hc_ep0, 0, sizeof hc_ep0);
    memset(hc_in, 0, sizeof hc_in);
    set_reg(0x40, 2, 4); /* HCRST */
    assert(reg(0x44) & 1);
    set_reg(0x70, HC_DCBAA, 8);
    hc_commands = (HcRing){HC_COMMANDS, 0, 1};
    set_reg(0x58, HC_COMMANDS | 1, 8);
    memcpy(ram(HC_ERST), (uint32_t[4]){HC_EVENTS, 0, 64, 0}, 16);
    hc_event_i = 0, hc_event_cycle = 1;
    set_reg(0x1028, 1, 4);
    set_reg(0x1030, HC_ERST, 8);
    set_reg(0x1020, 2, 4);
    unsigned ports = 0;
    if (run) set_reg(0x40, 5, 4);
    for (uint32_t ev[4]; hc_event(ev);) {
        assert(ev[3] >> 10 == 34 && !(ports & 1u << (ev[0] >> 24)));
        ports |= 1u << (ev[0] >> 24);
    }
    return ports;
}

/* A command: returns its completion code. */
static int hc_command(int type, int slot, int dci, uint32_t ptr, int *new_slot) {
    uint32_t ev[4], at = hc_put(&hc_commands, ptr, 0, (uint32_t)type << 10 | (uint32_t)dci << 16 | (uint32_t)slot << 24);
    set_reg(0x2000, 0, 4);
    assert(hc_event(ev) && (ev[3] >> 10 & 63) == 33 && ev[0] == at && hc_quiet());
    if (new_slot) *new_slot = (int)(ev[3] >> 24);
    return (int)(ev[2] >> 24);
}

/* A control transfer that reads up to len bytes: returns how many came, or minus the completion code. */
static int hc_control(int slot, int type, int req, int value, int len) {
    uint32_t ev[4];
    int got = len;
    uint32_t setup = hc_put(&hc_ep0[slot], (uint32_t)(type | req << 8 | value << 16), 8, 2 << 10 | 1 << 6);
    memcpy(ram(setup + 4), &(uint32_t){(uint32_t)len << 16}, 4);
    if (len) hc_put(&hc_ep0[slot], HC_DATA, (uint32_t)len, 3 << 10 | (uint32_t)(type >> 7) << 16 | 1 << 2);
    hc_put(&hc_ep0[slot], 0, 0, 4 << 10 | 1 << 5);
    set_reg(0x2000 + 4 * (uint32_t)slot, 1, 4);
    while (hc_event(ev)) {
        assert((ev[3] >> 10 & 63) == 32 && ev[3] >> 24 == (uint32_t)slot && (ev[3] >> 16 & 31) == 1);
        int cc = (int)(ev[2] >> 24);
        if (cc == 13) got = len - (int)(ev[2] & 0xffffff);
        else if (cc == 1) return hc_quiet() ? got : -1000;
        else return assert(hc_quiet() && ev[0] == setup), -cc;
    }
    return -1000; /* no answer at all */
}

/* Endpoint 0 again after an error, as a driver recovers it: Reset Endpoint, then past what failed. */
static void hc_recover_ep0(int slot) {
    assert((rd32(HC_CONTEXT(slot) + 32) & 7) == 2); /* halted */
    assert(hc_command(14, slot, 1, 0, NULL) == 1);
    assert(hc_command(16, slot, 1, (hc_ep0[slot].at + 16 * hc_ep0[slot].i) | hc_ep0[slot].cycle, NULL) == 1);
}

static int hc_address(int slot) {
    memset(ram(HC_INPUT), 0, 0x420);
    memset(ram(HC_CONTEXT(slot)), 0, 0x400);
    memset(ram(HC_EP0(slot)), 0, 0x200);
    hc_ep0[slot] = (HcRing){HC_EP0(slot), 0, 1};
    wr32(HC_DCBAA + 8 * (uint32_t)slot, HC_CONTEXT(slot));
    wr32(HC_INPUT + 4, 3);
    wr32(HC_INPUT + 32, 1u << 27 | 1 << 20);
    wr32(HC_INPUT + 36, 5 << 16); /* on root port 5 */
    wr32(HC_INPUT + 64 + 4, 64 << 16 | 4 << 3);
    wr32(HC_INPUT + 64 + 8, HC_EP0(slot) | 1);
    return hc_command(11, slot, 0, HC_INPUT, NULL);
}

static void hc_reset_port5(void) {
    set_reg(HC_PORTSC5, PP | PR | CSC, 4);
    assert(hc_port5_event() && reg(HC_PORTSC5) == (PP | CCS | PED | PRC | FULL_SPEED));
    set_reg(HC_PORTSC5, PP | PRC, 4);
}

/* Reads what an addressed device is, configures it and listens to its interrupt endpoint. */
static void hc_configure(int slot) {
    assert(hc_control(slot, 0x80, 6, 0x0100, 18) == 18);
    assert(rd32(HC_DATA + 8) == 0x48541209);
    assert(hc_control(slot, 0x80, 6, 0x0200, 255) == 34);
    memcpy(hc_config, ram(HC_DATA), 34);
    assert(hc_control(slot, 0x80, 8, 0, 1) == 1 && !(rd32(HC_DATA) & 0xff)); /* not configured yet */
    assert(hc_control(slot, 0x00, 9, 1, 0) == 0);
    memset(ram(HC_IN(slot)), 0, 0x200);
    hc_in[slot] = (HcRing){HC_IN(slot), 0, 1};
    memset(ram(HC_INPUT), 0, 0x420);
    wr32(HC_INPUT + 4, 1 | 1 << 3);
    wr32(HC_INPUT + 32, 3u << 27 | 1 << 20);
    wr32(HC_INPUT + 36, 5 << 16);
    wr32(HC_INPUT + 128 + 4, 64 << 16 | 7 << 3);
    wr32(HC_INPUT + 128 + 8, HC_IN(slot) | 1);
    assert(hc_command(12, slot, 0, HC_INPUT, NULL) == 1);
    hc_report_desc_len = hc_control(slot, 0x81, 6, 0x2200, 1024);
    assert(hc_report_desc_len > 0);
    memcpy(hc_report_desc, ram(HC_DATA), sizeof hc_report_desc);
}

static void hc_listen(int slot, int n) {
    while (n--) hc_put(&hc_in[slot], HC_REPORTS(slot) + 64 * (hc_in[slot].i % 31), 64, 1 << 10 | 1 << 5 | 1 << 2);
    set_reg(0x2000 + 4 * (uint32_t)slot, 3, 4);
}

/* All of it, for a device just connected to port 5: returns its slot. */
static int hc_enumerate(void) {
    int slot;
    assert(hc_command(9, 0, 0, 0, &slot) == 1 && slot <= HC_SLOTS);
    hc_reset_port5();
    assert(hc_address(slot) == 1);
    hc_configure(slot);
    hc_listen(slot, 16);
    return slot;
}

/* The next report the guest got on this slot, or NULL; no other slot may get one. */
static const uint8_t *hc_report(int slot) {
    uint32_t ev[4];
    hv_xhci_poll(hc);
    if (!hc_event(ev)) return NULL;
    assert((ev[3] >> 10 & 63) == 32 && ev[3] >> 24 == (uint32_t)slot && (ev[3] >> 16 & 31) == 3 && ev[2] >> 24 == 13);
    return ram(rd32(ev[0]));
}

/* Reads every waiting report; returns the fingers (a bit per identifier) the guest then believes down. */
static unsigned hc_fingers(int slot, unsigned down, int *reports) {
    int n = 0;
    for (const uint8_t *r; (r = hc_report(slot)); n++) {
        assert(r[0] == 1 && r[3 + 6 * HV_TS_FINGERS] <= HV_TS_FINGERS);
        for (int i = 0; i < r[3 + 6 * HV_TS_FINGERS]; i++) {
            const uint8_t *b = r + 1 + 6 * i;
            down = b[0] & 1 ? down | 1u << b[1] : down & ~(1u << b[1]);
        }
    }
    if (reports) *reports = n;
    return down;
}

/* A HID report descriptor, item by item: every collection closes and the last item ends where the descriptor does.
   Finds the application collections (page << 16 | usage) and the bits of each report's input and feature. */
typedef struct Hid { int apps, input[8], feature[8]; uint32_t app[8]; } Hid;
static Hid hid_parse(const uint8_t *d, int len) {
    Hid h = {0};
    uint32_t page = 0, usage = 0, size = 0, count = 0, id = 0;
    int depth = 0, at = 0;
    while (at < len) {
        int tag = d[at] & 0xfc, n = d[at] & 3 ? 1 << ((d[at] & 3) - 1) : 0;
        uint32_t v = 0;
        assert(d[at] != 0xfe && at + 1 + n <= len);
        for (int i = 0; i < n; i++) v |= (uint32_t)d[at + 1 + i] << 8 * i;
        at += 1 + n;
        switch (tag) {
        case 0x04: page = v; break;
        case 0x08: usage = v; break;
        case 0x74: size = v; break;
        case 0x94: count = v; break;
        case 0x84: assert(v > 0 && v < 8); id = v; break;
        case 0x80: assert(depth > 0); h.input[id] += (int)(size * count); break;
        case 0xb0: assert(depth > 0); h.feature[id] += (int)(size * count); break;
        case 0xa0:
            assert((v == 1) == (depth == 0) && h.apps < 8);
            if (depth++ == 0) h.app[h.apps++] = page << 16 | usage;
            break;
        case 0xc0: assert(depth-- > 0); break;
        }
    }
    assert(depth == 0 && at == len);
    return h;
}

/* The descriptors hc_configure read are those of the panel with a mouse, or without. */
static void check_panel(int plain) {
    assert((hc_config[25] | hc_config[26] << 8) == hc_report_desc_len);
    Hid h = hid_parse(hc_report_desc, hc_report_desc_len);
    int i = 0;
    assert(h.apps == (plain ? 2 : 3) && h.app[i++] == 0x000d0004);
    if (!plain) assert(h.app[i++] == 0x00010002);
    assert(h.app[i] == 0x000d000e);
    assert(h.input[1] == 8 * (HV_TS_REPORT_LEN - 1) && h.feature[2] == 8 && h.feature[4] == 16);
    assert(h.input[3] == (plain ? 0 : 8 * (HV_TS_POINTER_LEN - 1)));
    assert(!h.input[0] && !h.input[2] && !h.input[4] && !h.feature[1] && !h.feature[3]);
}

static void touchscreen_cable(void) {
    /* A Mac without one: nothing to take out or put in, and nothing told. */
    hv_xhci_set_touchscreen(0, 0, 0);
    hc_create();
    assert(hc_init(1) == 0x1e && reg(HC_PORTSC5) == (PP | PLS_RXDETECT));
    assert(hv_xhci_ts_plug(hc, 0, 0) == 0 && hv_xhci_ts_plug(hc, 1, 0) == 0 && hv_xhci_ts_plug(hc, 1, 1) == 0);
    assert(reg(HC_PORTSC5) == (PP | PLS_RXDETECT) && hc_quiet());
    hc_free();

    hv_xhci_set_touchscreen(1, 344, 193);
    hc_create();
    assert(hc_init(1) == 0x3e && reg(HC_PORTSC5) == (PP | CCS | CSC | PLS_POLLING | FULL_SPEED));
    int first = hc_enumerate(), n;
    check_panel(0);
    int usual_len = hc_report_desc_len;
    /* The guest gives it up and sets it up again by itself, its cable untouched. */
    assert(hc_command(15, first, 3, 0, NULL) == 1 && hc_command(10, first, 0, 0, NULL) == 1);
    assert(hv_xhci_ts_mode(hc) == HV_TS_MODE_NONE && hc_enumerate() == first);
    assert(hv_xhci_ts_mode(hc) == HV_TS_MODE_POINTER);
    hv_xhci_ts_pointer(hc, 100, 200, 1);
    const uint8_t *r = hc_report(first);
    assert(r && r[0] == 3 && r[1] == 1 && r[2] == 100 && r[4] == 200);
    assert(hc_control(first, 0xa1, 1, 0x0103, 6) == 6);
    hv_xhci_ts_force_touch(hc, 1);
    assert(hv_xhci_ts_mode(hc) == HV_TS_MODE_TOUCH);
    hv_xhci_ts_touch(hc, 1, 0, 1000, 2000, 10);
    assert(hc_fingers(first, 0, &n) == 1 << 1 && n == 1);
    assert(hv_xhci_ts_plug(hc, 1, 0) == 1 && hv_xhci_ts_plug(hc, 1, 1) == -1 && hc_quiet()); /* it is in already: nothing moves */

    /* Out, with a finger down on it and a second one's report not read yet. */
    hv_xhci_ts_touch(hc, 2, 0, 3000, 4000, 20);
    assert(hc->ts_rtail != hc->ts_rhead);
    uint64_t wakes = machine.stats.kick_src[3];
    assert(hv_xhci_ts_plug(hc, 0, 0) == 1 && machine.stats.kick_src[3] == wakes + 1);
    assert(reg(HC_PORTSC5) == (PP | CSC | PLS_RXDETECT) && hc_port5_event());
    assert(hv_xhci_ts_plug(hc, 0, 0) == 1 && hc_quiet()); /* once is enough */
    assert(hv_xhci_ts_mode(hc) == HV_TS_MODE_NONE);
    set_reg(HC_PORTSC5, PP | CSC, 4);
    assert(reg(HC_PORTSC5) == (PP | PLS_RXDETECT));

    /* While it is out nothing comes, not from the fingers still there nor from new ones; its slot answers no request... */
    hv_xhci_ts_touch(hc, 1, 1, 1100, 2100, 30);
    hv_xhci_ts_frame(hc, 30);
    hv_xhci_ts_touch(hc, 3, 0, 500, 600, 31);
    for (int i = 0; i < HV_TS_FINGERS; i++) assert(!hc->ts_contacts[i].in);
    hv_xhci_ts_touch(hc, 1, 2, 1100, 2100, 32);
    hv_xhci_ts_pointer(hc, 5, 6, 1);
    hv_xhci_ts_release_all(hc, 33);
    hv_xhci_poll(hc);
    hc_listen(first, 1);
    assert(hc_quiet() && hc->ts_rtail == 0 && hv_xhci_input_state_valid(hc));
    assert(hc_control(first, 0x80, 6, 0x0100, 18) == -4); /* USB Transaction Error */
    hc_recover_ep0(first);
    assert(hc_control(first, 0x80, 0, 0, 2) == -4);
    hc_recover_ep0(first);

    /* ...and can be given up: the driver stops the endpoints, finds where it was and disables the slot. */
    assert(hc_command(15, first, 3, 0, NULL) == 1);
    assert((rd32(HC_CONTEXT(first) + 96) & 7) == 3 && rd32(HC_CONTEXT(first) + 96 + 8) == ((HC_IN(first) + 2 * 16) | 1)); /* two were read */
    assert(hc_command(15, first, 1, 0, NULL) == 1 && hc_command(10, first, 0, 0, NULL) == 1);
    assert(hc->slots[first].dev == -1 && !hc->slot_used[first]);
    int slot;
    assert(hc_command(9, 0, 0, 0, &slot) == 1 && hc_address(slot) == 4); /* setting up what has just gone fails... */
    assert(hc_command(10, slot, 0, 0, NULL) == 1);                       /* ...and can be given up too */

    /* Back in without its mouse: another device to the guest, that touches at once and has no finger left from before. */
    assert(hv_xhci_ts_plug(hc, 1, 1) == 1);
    assert(reg(HC_PORTSC5) == (PP | CCS | CSC | PLS_POLLING | FULL_SPEED) && hc_port5_event());
    hv_xhci_ts_touch(hc, 4, 0, 7, 8, 40);
    assert(hc->ts_rtail == 0); /* nobody has set it up yet */
    hv_xhci_ts_touch(hc, 4, 2, 7, 8, 41);
    slot = hc_enumerate();
    check_panel(1);
    assert(hc_report_desc_len < usual_len && hv_xhci_ts_mode(hc) == HV_TS_MODE_TOUCH);
    hv_xhci_ts_touch(hc, 1, 1, 1200, 2200, 50); /* the finger that was down all along: this panel never saw it land */
    hv_xhci_ts_frame(hc, 50);
    hv_xhci_ts_touch(hc, 1, 2, 1200, 2200, 51);
    assert(!hc_report(slot));
    hv_xhci_ts_touch(hc, 5, 0, 300, 400, 60);
    r = hc_report(slot);
    assert(r && r[0] == 1 && r[1] == 7 && r[2] == 5 && r[3 + 6 * HV_TS_FINGERS] == 2 && !hc_report(slot)); /* the finger and its hand */
    hv_xhci_ts_touch(hc, 5, 2, 300, 400, 61);
    assert(hc_fingers(slot, 1 << 5, &n) == 0 && n == 1);
    hv_xhci_ts_pointer(hc, 5, 6, 1); /* there is no report 3 to send */
    hv_xhci_ts_force_touch(hc, 0);
    hv_xhci_ts_pointer(hc, 6, 7, 0);
    assert(!hc_report(slot) && hc->ts_rtail == hc->ts_rhead);
    assert(hc_control(slot, 0xa1, 1, 0x0103, 6) == -6); /* nor to read: a stall */
    hc_recover_ep0(slot);
    assert(hc_control(slot, 0xa1, 1, 0x0101, HV_TS_REPORT_LEN) == HV_TS_REPORT_LEN);
    assert(hv_xhci_ts_plug(hc, 1, 0) == -1 && hc_quiet());

    /* Out and in before the guest has done anything about it: the old slot stays dead, the new one gets the touches. */
    hv_xhci_ts_touch(hc, 6, 0, 1, 1, 70);
    assert(hv_xhci_ts_plug(hc, 0, 0) == 1 && hc_port5_event() && hv_xhci_ts_plug(hc, 1, 0) == 1 && hc_port5_event());
    int stale = slot;
    slot = hc_enumerate();
    assert(slot != stale);
    check_panel(0);
    assert(hc_report_desc_len == usual_len && hv_xhci_ts_mode(hc) == HV_TS_MODE_POINTER); /* powered up again */
    hv_xhci_ts_force_touch(hc, 1);
    hc_listen(stale, 4);
    hv_xhci_ts_touch(hc, 7, 0, 10, 20, 80);
    assert(hc_fingers(slot, 0, &n) == 1 << 7 && n == 1); /* (hc_report allows none on the stale slot) */
    assert(hc_control(stale, 0x80, 6, 0x0100, 18) == -4);
    assert(hc_command(15, stale, 3, 0, NULL) == 1 && hc_command(10, stale, 0, 0, NULL) == 1);
    hv_xhci_ts_touch(hc, 7, 2, 10, 20, 81);
    assert(hc_fingers(slot, 1 << 7, &n) == 0 && n == 1);

    /* A setting changed while it is out holds when it is back. */
    assert(hv_xhci_ts_plug(hc, 0, 0) == 1 && hc_port5_event());
    hv_xhci_ts_force_touch(hc, 0);

    /* The guest resets the controller meanwhile: the panel is as it was left, first out, then plain. A halted
       controller sends nothing; running, it tells of the change. */
    assert(hc_init(1) == 0x1e && reg(HC_PORTSC5) == (PP | PLS_RXDETECT));
    assert(hv_xhci_ts_plug(hc, 1, 1) == 1 && hc_port5_event());
    slot = hc_enumerate();
    check_panel(1);
    assert(hv_xhci_ts_mode(hc) == HV_TS_MODE_POINTER);
    assert(hc_init(0) == 0 && reg(HC_PORTSC5) == (PP | CCS | CSC | PLS_POLLING | FULL_SPEED));
    assert(hv_xhci_ts_plug(hc, 0, 0) == 1 && hv_xhci_ts_plug(hc, 1, 1) == 1 && hc_quiet());
    set_reg(0x40, 5, 4);
    unsigned ports = 0;
    for (uint32_t ev[4]; hc_event(ev);) ports |= 1u << (ev[0] >> 24);
    assert(ports == 0x3e);
    slot = hc_enumerate();
    check_panel(1);
    /* The guest's own request for touches is the panel's, so it goes with the power. */
    wr32(HC_DATA, 0x000204);
    assert(hc_control(slot, 0x21, 9, 0x0304, 3) == 3 && hv_xhci_ts_mode(hc) == HV_TS_MODE_TOUCH);
    hv_xhci_ts_touch(hc, 8, 0, 10, 20, 90);
    assert(hc_fingers(slot, 0, &n) == 1 << 8 && n == 1);
    assert(hv_xhci_ts_plug(hc, 0, 0) == 1 && hc_port5_event() && !hc->ts_touches);
    hc_free();

    /* The Mac restarts (a new machine) while the panel was out: it is in, with its mouse. */
    hc_create();
    assert(hc_init(1) == 0x3e);
    slot = hc_enumerate();
    check_panel(0);
    assert(hv_xhci_ts_mode(hc) == HV_TS_MODE_POINTER);
    printf("touchscreen out and in again: report descriptor %d bytes with its mouse", hc_report_desc_len);
    assert(hv_xhci_ts_plug(hc, 0, 0) == 1 && hc_port5_event() && hv_xhci_ts_plug(hc, 1, 1) == 1 && hc_port5_event());
    hc_enumerate();
    printf(", %d without\n", hc_report_desc_len);
    hc_free();
    hv_xhci_set_touchscreen(0, 0, 0);
}

/* A guest that reads more slowly than the fingers move gets where they are now, not every place they have been,
   and still every landing and every lift. */
static void touchscreen_behind(void) {
    hv_xhci_set_touchscreen(1, 344, 193);
    hc_create();
    hc_init(1);
    int slot = hc_enumerate(), n;
    hv_xhci_ts_force_touch(hc, 1);
    hv_xhci_ts_touch(hc, 1, 0, 100, 1000, 1000);
    for (int i = 1; i <= 120; i++) { /* a second of dragging */
        hv_xhci_ts_touch(hc, 1, 1, 100 + i, 1000 + i, 1000 + (uint32_t)i * 8);
        hv_xhci_ts_frame(hc, 1000 + (uint32_t)i * 8);
    }
    assert(hc->ts_rtail - hc->ts_rhead == 2);
    const uint8_t *r = hc_report(slot);
    assert(r && r[1] == 7 && r[2] == 1 && (r[3] | r[4] << 8) == 100);
    unsigned scan = r[1 + 6 * HV_TS_FINGERS] | (unsigned)r[2 + 6 * HV_TS_FINGERS] << 8;
    r = hc_report(slot);
    assert(r && r[1] == 7 && r[2] == 1 && (r[3] | r[4] << 8) == 220 && (r[5] | r[6] << 8) == 1120);
    assert((uint16_t)((r[1 + 6 * HV_TS_FINGERS] | (unsigned)r[2 + 6 * HV_TS_FINGERS] << 8) - scan) == 120 * 8 * 10);
    assert(!hc_report(slot));

    /* Move, a second finger lands, both move, the first lifts, the other moves on, and lifts. */
    uint32_t t = 3000;
    for (int k = 0; k < 5; k++, t += 8) hv_xhci_ts_touch(hc, 1, 1, 300 + k, 1200, t), hv_xhci_ts_frame(hc, t);
    hv_xhci_ts_touch(hc, 2, 0, 5000, 6000, t++);
    for (int k = 0; k < 5; k++, t += 8) hv_xhci_ts_touch(hc, 1, 1, 400 + k, 1200, t), hv_xhci_ts_touch(hc, 2, 1, 5100 + k, 6000, t), hv_xhci_ts_frame(hc, t);
    hv_xhci_ts_touch(hc, 1, 2, 404, 1200, t++);
    for (int k = 0; k < 5; k++, t += 8) hv_xhci_ts_touch(hc, 2, 1, 5200 + k, 6000, t), hv_xhci_ts_frame(hc, t);
    hv_xhci_ts_touch(hc, 2, 2, 5204, 6000, t++);
    static const struct { int id0, down0, x0, id1, down1, x1; } want[6] = {
        {1, 1, 304, 15, 0, 304}, {1, 1, 304, 2, 1, 5000}, {1, 1, 404, 2, 1, 5104},
        {1, 0, 404, 2, 1, 5104}, {2, 1, 5204, 15, 0, 5204}, {2, 0, 5204, 15, 0, 5204},
    };
    assert(hc->ts_rtail - hc->ts_rhead == 6);
    for (int k = 0; k < 6; k++) {
        r = hc_report(slot);
        assert(r && r[2] == want[k].id0 && (r[1] & 1) == want[k].down0 && (r[3] | r[4] << 8) == want[k].x0);
        assert(r[8] == want[k].id1 && (r[7] & 1) == want[k].down1 && (r[9] | r[10] << 8) == want[k].x1);
    }
    assert(!hc_report(slot) && !hc->ts_guest_down);

    /* Reports lost to a guest that had stopped reading: the one that makes up for them is not written over. */
    hv_xhci_ts_touch(hc, 3, 0, 1, 1, t++);
    assert(hc_fingers(slot, 0, &n) == 1 << 3);
    for (int k = 0; k < HV_TS_REPORTS / 2; k++) hv_xhci_ts_touch(hc, 4, 0, 9, 9, t++), hv_xhci_ts_touch(hc, 4, 2, 9, 9, t++);
    hv_xhci_ts_touch(hc, 3, 2, 1, 1, t++); /* full: this lift starts the queue again */
    hv_xhci_ts_touch(hc, 5, 0, 50, 60, t++);
    for (int k = 0; k < 5; k++, t += 8) hv_xhci_ts_touch(hc, 5, 1, 70 + k, 80, t), hv_xhci_ts_frame(hc, t);
    assert(hc_fingers(slot, 1 << 3, &n) == 1 << 5 && n == 3);
    hc_free();
    hv_xhci_set_touchscreen(0, 0, 0);
}

int main(void) {
    assert(!hv_machine_add_ram(&machine, 0x1000, sizeof(guest), guest, 0));
    pthread_mutexattr_t recursive;
    pthread_mutexattr_init(&recursive);
    pthread_mutexattr_settype(&recursive, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&machine.dev_mu, &recursive);
    machine.stats_interval = 1;
    mouse_reports();
    touch_reports();
    stalled_input();
    saved_input_validation();
    absolute_pointer_reports();
    touchscreen_cable();
    touchscreen_behind();
    pthread_mutex_destroy(&machine.dev_mu);
    hv_machine_free(&machine);
    puts("input delivery: identical mouse events, 3 -> 1 wakes; two-finger movement: one wake, all seven USB reports delivered");
    return 0;
}
