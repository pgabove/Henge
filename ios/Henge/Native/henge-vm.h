/* The engine (HengeVM, ../host/vm.h) as the Swift side sees it. */
#ifndef HENGE_VM_H
#define HENGE_VM_H

#include <stddef.h>
#include <stdint.h>

/* Builds the machine from imported files, on the JIT region the app holds
   (henge_ios_jit_prewarm), and starts it. 0, or -1 with a reason in err. */
int henge_vm_boot(const char *rom, const char *disk, const char *aux, uint64_t ecid, uint64_t seed, uint64_t ram_mb,
                  int cpus, char *err, size_t errlen);
/* Installs macOS from an IPSW onto a new machine (blank disk and auxiliary
   storage): boots the ROM in DFU mode and runs the restore over its USB port,
   as Virtualization.framework's installer does. workdir is scratch space.
   0, or -1 with a reason in err; progress below. */
int henge_vm_install(const char *rom, const char *disk, const char *aux, uint64_t ecid, const char *ipsw,
                     const char *workdir, uint64_t ram_mb, int cpus, char *err, size_t errlen);
/* The restore's step (0 detect, 1 prepare, 2 system image, 3 verify, 4 firmware,
   6 FUD, 7 personalized images; 100 done, 101 failed) and how far it is (0..1). */
int henge_install_step(void);
double henge_install_progress(void);
/* Writes a blank auxiliary storage file (what VZMacAuxiliaryStorage makes). 0 or -1. */
int henge_make_aux(const char *path);

/* Instant resume (../host/snapshot.h). henge_vm_suspend stops a running Mac where it is and writes it to path; it
   stays paused (state 4) until henge_vm_continue runs it on, or henge_vm_stop ends it. 0 if saved; -1 with a
   reason if not (the Mac then still runs, unless it stopped by itself meanwhile). henge_vm_resume is henge_vm_boot
   from a saved Mac: the same settings, and the disk exactly as it was saved, or it fails and nothing runs. ident is
   what the file is valid for (the app's build, the Mac, its disk). henge_vm_saved_ok: 0 if path is a whole saved
   Mac for ident, and its size and save time. */
int henge_vm_suspend(const char *path, const char *ident, char *err, size_t errlen);
/* The two halves of henge_vm_suspend. Pausing needs the GPU (what only it holds goes back into the Mac's memory), which
   iOS refuses an app in the background: pause when Henge stops being active, save once it is in the background. */
int henge_vm_pause(char *err, size_t errlen);
int henge_vm_save(const char *path, const char *ident, char *err, size_t errlen);
int henge_vm_continue(void);
int henge_vm_resume(const char *rom, const char *disk, const char *aux, uint64_t ecid, uint64_t seed, uint64_t ram_mb,
                    int cpus, const char *path, const char *ident, char *err, size_t errlen);
int henge_vm_saved_ok(const char *path, const char *ident, uint64_t *bytes, int64_t *saved_at);

/* 0 not started, 1 running, 2 stopped, 3 starting/stopping, 4 paused (saved, or being saved).
   Normal guests are fully released before state 2; installer sessions retain
   their restore stack and can_start stays false. */
int henge_vm_state(void);
/* A new generation starts with each successful boot, even in the same view. */
uint64_t henge_vm_generation(void);
int henge_vm_can_start(void);
/* Human-readable terminal reason, once state is 2. */
const char *henge_vm_exit_reason(void);
/* Terminal outcome after state == 2. Generic HALT alone does not prove a
   guest shutdown (it also covers reset, host stop and guest panic). */
enum HengeVmOutcome {
    HENGE_VM_OUTCOME_ERROR, HENGE_VM_OUTCOME_SHUTDOWN, HENGE_VM_OUTCOME_RESTART,
    HENGE_VM_OUTCOME_HOST_STOP, HENGE_VM_OUTCOME_PANIC, HENGE_VM_OUTCOME_STORAGE_ERROR
};
int henge_vm_exit_outcome(void);
void henge_vm_stop(void);
/* The Mac's power button, pressed briefly: macOS asks whether to shut down, restart or sleep. Blocks 0.1 s. */
void henge_vm_power_button(void);
void henge_vm_set_host_thermal_pressure(int high);
/* Testing: sets a translation knob (core/machine.h) in the running machine; nonzero if it exists. */
int henge_vm_knob(const char *name, int value);
/* The memory balloon (only with HV_BALLOON set before boot): asks the guest to hand over target_mb (when >= 0)
   and returns how many MB it has handed over, or -1 without a balloon. */
long henge_vm_balloon(long target_mb);

/* Progress, for the session screen. */
uint64_t henge_vm_blocks(void);            /* blocks the CPUs entered */
uint64_t henge_vm_net_frames(int sent);    /* Ethernet frames out (sent = 1) and in */
uint64_t henge_vm_dns(int which);          /* guest DNS queries answered through iOS's resolver (0), handed to libslirp (1), unanswered in time (2) */
int henge_vm_cpus_on(void);                /* CPUs the guest has started */
int henge_vm_guest_el0(void);              /* any CPU running user code right now */

/* Input: Linux key codes, relative pointer, buttons 0 left 1 right 2 middle. */
/* The shared folder and clipboard (host/share.c). henge_vm_share goes before henge_vm_boot; agent may be NULL.
   henge_share_take_clipboard returns what the guest copied, once: a malloc'd string, or NULL. */
void henge_vm_share(const char *folder, const char *socket_path, const char *agent);
void henge_share_set_clipboard(const char *text);
char *henge_share_take_clipboard(void);
long henge_share_agent_seen(void);
int henge_share_agent_legacy(void);
void henge_vm_set_location(double lat, double lon, double alt, double acc, double ts);
/* What a new Mac sets up by itself, and what it says came of it (host/share.h, tools/idream-setup.sh).
   henge_share_setup_status returns a malloc'd string, or NULL; henge_share_setup_seen seconds, or -1. The two plists
   are the exact contents of the files that go on the Mac's Data volume before its first start. */
void henge_share_set_timezone(const char *id);
void henge_share_set_keep_updates(int keep);
void henge_share_set_location_allowed(int on);
char *henge_share_setup_status(void);
long henge_share_setup_seen(void);
const char *henge_setup_daemon_plist(void);
const char *henge_touch_flag_plist(void);
/* Puts them there, in the disk image of a Mac that was just installed, never started, and is not running
   (host/apfs_add.h). 0, or -1 with nothing changed and why in one line. henge_disk_recover_setup takes back what an
   interrupted one left half written: before every start; -1 means the disk must not be used. */
int henge_disk_add_setup(const char *disk, char *why, size_t why_len);
int henge_disk_recover_setup(const char *disk, char *why, size_t why_len);
typedef void (*henge_mdns_tx_cb)(const uint8_t *payload, uint32_t len);
void henge_vm_set_mdns_handler(henge_mdns_tx_cb cb);
void henge_vm_inject_mdns_ipv4(const uint8_t *payload, uint32_t len, uint32_t src_ip_be, uint16_t src_port);
typedef int (*henge_mic_start_cb)(unsigned channels, unsigned format, unsigned rate_hz);
typedef void (*henge_mic_stop_cb)(void);
void henge_vm_set_mic_callbacks(henge_mic_start_cb start_cb, henge_mic_stop_cb stop_cb);
uint32_t henge_vm_mic_push(const void *pcm, uint32_t len);
typedef void (*henge_cam_state_cb)(int active);
void henge_vm_set_camera_callback(henge_cam_state_cb cb);
int henge_vm_camera_push(const uint8_t *jpeg, uint32_t len);




/* The size macOS is told its screen is. Before henge_vm_boot. */
void henge_vm_set_display(uint32_t width, uint32_t height);
/* What the guest's About This Mac says, for the next boot (NULL leaves the vmapple
   identity): the chip's name, the product name, and — experimental — the model
   identifier (hw.model). The chip goes through the config region; the other two
   are fixed up in the guest's device tree while iBoot runs (host/dt_fixup.c). */
void henge_vm_set_identity(const char *soc_name, const char *product_name, const char *model_id);
void henge_vm_set_hardware_identity(const char *soc_name, const char *product_name, const char *model_id,
                                    const char *board_id, const char *serial, const char *mac_en0,
                                    const char *mlb);
void henge_vm_set_recovery(int enabled);
/* Start as the virtual Mac it is, without the identity set above (HvVmConfig.plain). For a macOS update. Before boot. */
void henge_vm_set_plain(int on);
/* The panel's physical size; 0, 0 for the default (a ~122 ppi, 1x screen). Before boot. */
void henge_vm_set_display_mm(uint32_t width_mm, uint32_t height_mm);
/* The Mac gets a USB touchscreen the size of its screen (the kind a touch monitor's panel is). After
   henge_vm_set_display and henge_vm_set_display_mm, before henge_vm_boot. */
void henge_vm_set_touchscreen(int on);
void henge_vm_key(uint16_t code, int down);
void henge_vm_key_hid(uint8_t usage, int down); /* a hardware keyboard: iOS gives each key's HID usage */
void henge_vm_mouse_move(int dx, int dy);
void henge_vm_mouse_button(int button, int down);
/* Wheel units: dy > 0 up, dx > 0 right. */
void henge_vm_mouse_scroll(int dx, int dy);
/* The device's audio came back (an interruption ended, media services were reset, the output changed): a sound
   the Mac is playing gets a new player. */
void henge_vm_audio_kick(void);
void henge_vm_set_cursor_style(int scale, int sharp);
/* The Magic Trackpad 2 the Mac sees on its USB bus: a finger on it. phase: 0 down, 1 move, 2 up;
   finger a stable 1..15 per touch; x, y sensor units 0..8134, 0..5206. ts_ms is the touch
   sample's own clock in ms, so the guest computes finger speed from real sample timing. */
void henge_vm_touch(int finger, int phase, int x, int y, uint32_t ts_ms);
void henge_vm_touch_frame(uint32_t ts_ms); /* commit one frame with every finger that moved */
void henge_vm_touch_button(int down); /* the pad's full press (a click) */
void henge_vm_absolute_pointer(int px, int py, int buttons); /* 0..32767 absolute touch pointer */
void henge_vm_absolute_cancel(void);
/* What the running Mac takes its touchscreen as: 0 nothing (it has none, or macOS has not set it up yet),
   1 a pointer (macOS has not asked the panel for touches), 2 touches (macOS asked, or they are forced). */
int henge_vm_ts_mode(void);
/* While the Mac runs: fingers go to its touchscreen as touches (1), or only once macOS asks for them (0). */
void henge_vm_ts_force_touch(int on);
/* A finger on the Mac's screen. phase: 0 down, 1 move, 2 up; finger a stable 1..15 per touch; x, y
   0..32767 across the Mac's screen from its top left. A move waits for henge_vm_ts_frame, which sends one
   report for all the fingers that moved together. */
void henge_vm_ts_touch(int finger, int phase, int x, int y, uint32_t ts_ms);
void henge_vm_ts_frame(uint32_t ts_ms);
void henge_vm_ts_release_all(uint32_t ts_ms); /* every finger is off the screen */
/* Where the guest has its pointer, in display pixels. 0, or -1 before it has one. */
int henge_vm_pointer(int *x, int *y);
/* A small picture of the display, BGRA, width * height * 4 bytes. 0, or -1 before anything shows. */
int henge_vm_snapshot(uint8_t *bgra, int width, int height);

/* The boot framebuffer (Apple logo and progress bar), 32-bit BGRA, or -1 if
   the kernel has not got that far. A successful call returns an owned copy;
   release it with henge_vm_free_display after use. */
/// Where the Mac's GPU frames go: a CAMetalLayer. Keep it alive while the machine runs.
void henge_vm_set_display_layer(void *layer);
/// How many frames have gone to it.
uint64_t henge_vm_gpu_frames(void);
/* 1 while the Mac has its display off (it turns it off after some idle minutes, 2 on battery); any input from here
   turns it on again. */
int henge_vm_display_off(void);
/* This device's battery, for the Mac to show as its own (devices/virtio_power.c). Any time, also before a Mac starts:
   percent 0-100; plugged: on external power. */
void henge_vm_set_battery(double percent, int plugged, int charging, int full);
int henge_vm_boot_display(const uint8_t **pixels, int *width, int *height, int *stride);
void henge_vm_free_display(const uint8_t *pixels);

/* The largest single mapping the address space takes right now, in MB (the
   increased virtual addressing entitlement raises it). */
uint64_t henge_largest_reservation_gb(void); /* measuring: the biggest PROT_NONE reservation, in GB */
uint64_t henge_largest_mapping_mb(void);
/* Bytes this process may still allocate before jetsam (os_proc_available_memory). */
size_t henge_available_memory(void);
/* Current guest RAM backing mode: 1 = LEDGER_NO_FOOTPRINT, 2 = file mmap, 3 = anonymous mmap, 0 = not running. */
int henge_vm_ram_mode(void);
/* 1 if mach_memory_entry_ownership(LEDGER_NO_FOOTPRINT) succeeds right now, else 0. */
int henge_vm_can_no_footprint(void);

#endif
