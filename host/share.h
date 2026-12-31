#ifndef HENGEVM_SHARE_H
#define HENGEVM_SHARE_H

#include <stddef.h>

/* What the Mac and the device share: a folder and the clipboard (see share.c). The guest reaches this
   at HV_SHARE_ADDR, port 80, which the network hands to the Unix socket. Returns 0, or -1 if the socket
   can't be made. agent is the gzipped helper that runs inside macOS, served to the guest; it may be NULL. */
#define HV_SHARE_ADDR "10.0.2.4"
int hv_share_start(const char *folder, const char *socket_path, const char *agent);

/* The device's clipboard, for the guest to pick up. */
void hv_share_set_clipboard(const char *text);
/* What the guest last copied, once: a malloc'd string, or NULL if nothing is new. */
char *hv_share_take_clipboard(void);
/* Seconds since the helper in macOS was last heard from, or -1 if it never has been. */
long hv_share_agent_seen(void);
int hv_share_agent_legacy(void);

void hv_share_set_location(double lat, double lon, double alt, double acc, double ts);

/* What the setup inside macOS (tools/idream-setup.sh) goes by, and what it says came of it. It runs at every start of
   the Mac, asks for these settings, and hears within a second or so when one changes. */
void hv_share_set_timezone(const char *id);        /* the device's, e.g. America/New_York; anything that isn't a zone's name is ignored */
void hv_share_set_keep_updates(int keep);          /* 0 (from the start): macOS stops looking for updates by itself; 1: as macOS has it */
void hv_share_set_location_allowed(int on);        /* 0: this device doesn't tell where it is, so the Mac must not say it either (1 from the start) */
/* Its last report: lines of "key: value", a malloc'd string, or NULL if there is none yet. The keys: setup (working,
   waiting for someone to log in, done, or a problem), macos, timezone, updates, agent, touch, location. */
char *hv_share_setup_status(void);
/* Seconds since it was last heard from, or -1 if it never has been. It asks at most 5 minutes apart. */
long hv_share_setup_seen(void);
/* The two files that make a new Mac do all of that by itself, as they go on its Data volume before its first start
   (root:wheel, 0644): /Library/LaunchDaemons/com.idream.setup.plist, and macOS's switch for a touchscreen that Apple
   didn't build in, /Library/Preferences/FeatureFlags/Domain/backboardd.plist. */
const char *hv_share_setup_daemon_plist(void);
const char *hv_share_touch_flag_plist(void);

/* Who takes the running Mac's touchscreen out and puts it back when the guest asks (/.idream/touch-unplug,
   touch-plug, touch-plug-plain): called on a connection's thread, with hv_vm_ts_plug's arguments and answers.
   It must hold the machine still meanwhile: these threads outlive it. Without one the Mac has no touchscreen. */
typedef int (*hv_share_touch_plug_cb)(int in, int plain);
void hv_share_set_touch_plug(hv_share_touch_plug_cb cb);

#endif
