// Runs inside macOS on an iDream virtual Mac, as a root LaunchDaemon (com.idream.touchmode).
//
// A second, independent route to native touch, ported from the macOS-on-iPad project (nfzerox/macOSOniPad).
// It does NOT make a virtual HID device, so it needs no entitlement and no amfi_get_out_of_my_way boot arg
// (unlike idream-touch). Instead it talks to the digitizer macOS has ALREADY enumerated for iDream's USB
// touchscreen and flips it into real-touch mode.
//
// macOS's MultitouchHID.plugin brings a digitizer up in "detection mode 255" (pointer/off). An Admin
// IOHIDEventSystemClient that sets InputDetectionMode=0 (and TouchDetectionMode=0, ScreenOn=1) on the
// digitizer's HID service switches it to emit real macOS touch events. That client is privileged, which is
// why this runs as root (a LaunchDaemon), not as the logged-in user.
//
// As a best effort it also tries to set a displayUUID on the service (the property WindowServer wants before
// it treats a digitizer as a touchscreen); iDream's USB panel can't carry one on its own. This may fail from
// a daemon that has no window-server session; the log says what happened either way.
//
// It changes nothing it cannot undo and holds no restricted entitlement, so if macOS refuses any step only
// touch is affected. It leaves idream-touch (the virtual-device route) untouched; whichever works, wins.
//
// Log: /var/log/idream-touchmode.log  (set by the LaunchDaemon's StandardErrorPath)

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <dispatch/dispatch.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* ---- IOHIDEventSystemClient SPI (weak so a missing symbol can't crash us) ---- */
typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;
typedef struct __IOHIDServiceClient *IOHIDServiceClientRef;
typedef void (*IOHIDEventSystemClientDeviceMatchingCallback)(void *target, void *refcon, IOHIDServiceClientRef service);
typedef void (*IOHIDEventSystemClientResetCallback)(void *target, void *refcon);
extern IOHIDEventSystemClientRef IOHIDEventSystemClientCreateWithType(CFAllocatorRef, int, CFDictionaryRef) __attribute__((weak_import));
extern CFArrayRef IOHIDEventSystemClientCopyServices(IOHIDEventSystemClientRef) __attribute__((weak_import));
extern CFTypeRef IOHIDServiceClientCopyProperty(IOHIDServiceClientRef, CFStringRef) __attribute__((weak_import));
extern Boolean IOHIDServiceClientSetProperty(IOHIDServiceClientRef, CFStringRef, CFTypeRef) __attribute__((weak_import));
extern CFTypeRef IOHIDServiceClientGetRegistryID(IOHIDServiceClientRef) __attribute__((weak_import));
extern Boolean IOHIDServiceClientConformsTo(IOHIDServiceClientRef, uint32_t, uint32_t) __attribute__((weak_import));
extern void IOHIDEventSystemClientSetMatchingMultiple(IOHIDEventSystemClientRef, CFArrayRef) __attribute__((weak_import));
extern void IOHIDEventSystemClientRegisterDeviceMatchingCallback(IOHIDEventSystemClientRef, IOHIDEventSystemClientDeviceMatchingCallback, void *, void *) __attribute__((weak_import));
extern void IOHIDEventSystemClientRegisterResetCallback(IOHIDEventSystemClientRef, IOHIDEventSystemClientResetCallback, void *, void *) __attribute__((weak_import));
extern void IOHIDEventSystemClientScheduleWithRunLoop(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef) __attribute__((weak_import));

static void tlog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void tlog(const char *fmt, ...) {
    char ts[32];
    time_t t = time(NULL);
    struct tm tmv;
    localtime_r(&t, &tmv);
    strftime(ts, sizeof ts, "%Y-%m-%d %H:%M:%S", &tmv);
    fprintf(stderr, "[%s] ", ts);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    fflush(stderr);
}

static IOHIDEventSystemClientRef g_client;
static io_connect_t g_pm_root;

/* The main display's UUID string, or NULL if no window-server session is reachable from here. */
static CFStringRef copy_main_display_uuid(void) {
    CGDirectDisplayID display = CGMainDisplayID();
    if (display == kCGNullDirectDisplay) return NULL;
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(display);
    if (!uuid) return NULL;
    CFStringRef s = CFUUIDCreateString(kCFAllocatorDefault, uuid);
    CFRelease(uuid);
    return s;
}

static void log_prop(IOHIDServiceClientRef s, const char *name) {
    if (!IOHIDServiceClientCopyProperty) return;
    CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingUTF8);
    CFTypeRef v = IOHIDServiceClientCopyProperty(s, key);
    CFRelease(key);
    if (!v) { tlog("    %s = (none)", name); return; }
    CFTypeID tid = CFGetTypeID(v);
    if (tid == CFStringGetTypeID()) {
        char buf[160];
        if (CFStringGetCString((CFStringRef)v, buf, sizeof buf, kCFStringEncodingUTF8)) tlog("    %s = \"%s\"", name, buf);
    } else if (tid == CFNumberGetTypeID()) {
        long long n = 0; CFNumberGetValue((CFNumberRef)v, kCFNumberLongLongType, &n); tlog("    %s = %lld", name, n);
    } else if (tid == CFBooleanGetTypeID()) {
        tlog("    %s = %s", name, CFBooleanGetValue((CFBooleanRef)v) ? "true" : "false");
    } else {
        tlog("    %s = <type %lu>", name, (unsigned long)tid);
    }
    CFRelease(v);
}

static int set_i16(IOHIDServiceClientRef s, const char *name, int16_t val) {
    if (!IOHIDServiceClientSetProperty) return 0;
    CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingUTF8);
    CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt16Type, &val);
    Boolean ok = IOHIDServiceClientSetProperty(s, key, num);
    CFRelease(num);
    CFRelease(key);
    return ok ? 1 : 0;
}

static int set_bool(IOHIDServiceClientRef s, const char *name, Boolean val) {
    if (!IOHIDServiceClientSetProperty) return 0;
    CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingUTF8);
    Boolean ok = IOHIDServiceClientSetProperty(s, key, val ? kCFBooleanTrue : kCFBooleanFalse);
    CFRelease(key);
    return ok ? 1 : 0;
}

static int set_str(IOHIDServiceClientRef s, const char *name, CFStringRef val) {
    if (!IOHIDServiceClientSetProperty || !val) return 0;
    CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingUTF8);
    Boolean ok = IOHIDServiceClientSetProperty(s, key, val);
    CFRelease(key);
    return ok ? 1 : 0;
}

/* Flip one digitizer service into real-touch mode and report what macOS accepted. */
static int enable_service(IOHIDServiceClientRef s, CFStringRef displayUUID) {
    if (!s || !IOHIDServiceClientConformsTo) return 0;
    if (!IOHIDServiceClientConformsTo(s, 0x0d, 0x04) && !IOHIDServiceClientConformsTo(s, 0x0d, 0x20)) return 0;

    uint64_t rid = 0;
    if (IOHIDServiceClientGetRegistryID) {
        CFNumberRef r = IOHIDServiceClientGetRegistryID(s);
        if (r) CFNumberGetValue(r, kCFNumberSInt64Type, &rid);
    }
    tlog("digitizer service 0x%llx found; before:", (unsigned long long)rid);
    log_prop(s, "Transport");
    log_prop(s, "Built-In");
    log_prop(s, "displayUUID");
    log_prop(s, "DisplayUUID");
    log_prop(s, "InputDetectionMode");
    log_prop(s, "TouchDetectionMode");

    int im = set_i16(s, "InputDetectionMode", 0);
    int tm = set_i16(s, "TouchDetectionMode", 0);
    int so = set_bool(s, "ScreenOn", true);
    int du = 0, du2 = 0;
    if (displayUUID) {
        du = set_str(s, "displayUUID", displayUUID);
        du2 = set_str(s, "DisplayUUID", displayUUID);
    }
    tlog("  set InputDetectionMode=0 -> %d, TouchDetectionMode=0 -> %d, ScreenOn=1 -> %d, displayUUID -> %d/%d",
         im, tm, so, du, du2);
    tlog("  after:");
    log_prop(s, "InputDetectionMode");
    log_prop(s, "TouchDetectionMode");
    log_prop(s, "displayUUID");
    return im || tm;
}

static int enable_all(void) {
    if (!g_client || !IOHIDEventSystemClientCopyServices) return 0;
    CFStringRef uuid = copy_main_display_uuid();
    if (uuid) {
        char buf[160];
        if (CFStringGetCString(uuid, buf, sizeof buf, kCFStringEncodingUTF8)) tlog("main display UUID: %s", buf);
    } else {
        tlog("no main-display UUID reachable from this daemon; setting detection mode only");
    }
    CFArrayRef svcs = IOHIDEventSystemClientCopyServices(g_client);
    int applied = 0;
    if (svcs) {
        CFIndex n = CFArrayGetCount(svcs);
        tlog("%ld HID service(s) visible", (long)n);
        for (CFIndex i = 0; i < n; i++)
            applied += enable_service((IOHIDServiceClientRef)CFArrayGetValueAtIndex(svcs, i), uuid);
        CFRelease(svcs);
    }
    if (uuid) CFRelease(uuid);
    return applied;
}

static void on_match(void *t, void *r, IOHIDServiceClientRef service) {
    (void)t; (void)r;
    CFStringRef uuid = copy_main_display_uuid();
    (void)enable_service(service, uuid);
    if (uuid) CFRelease(uuid);
}

static void on_reset(void *t, void *r) {
    (void)t; (void)r;
    tlog("IOHIDEventSystem reset (WindowServer restarted); exiting for clean launchd respawn");
    CFRunLoopStop(CFRunLoopGetMain());
}

static void on_power(void *refcon, io_service_t service, natural_t type, void *arg) {
    (void)refcon; (void)service;
    if (type == kIOMessageCanSystemSleep || type == kIOMessageSystemWillSleep) {
        IOAllowPowerChange(g_pm_root, (long)arg);
    } else if (type == kIOMessageSystemHasPoweredOn) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ (void)enable_all(); });
    }
}

int main(void) {
    tlog("idream-touchmode started (v1), uid=%d. Setting the enumerated digitizer to real-touch mode "
         "(InputDetectionMode=0). No entitlement, no virtual device.", getuid());
    if (!IOHIDEventSystemClientCreateWithType) {
        tlog("IOHIDEventSystemClient SPI unavailable; cannot continue");
        return 1;
    }
    if (getuid() != 0)
        tlog("warning: not running as root. The Admin HID client usually needs root; "
             "install this as the com.idream.touchmode LaunchDaemon, not a user agent.");

    signal(SIGINT, SIG_IGN);
    signal(SIGTERM, SIG_IGN);

    /* Match the two digitizer usages (finger touch + stylus). */
    CFMutableArrayRef matches = CFArrayCreateMutable(kCFAllocatorDefault, 2, &kCFTypeArrayCallBacks);
    const int32_t pairs[2][2] = {{0x0d, 0x04}, {0x0d, 0x20}};
    for (int p = 0; p < 2; p++) {
        CFMutableDictionaryRef m = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFNumberRef up = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pairs[p][0]);
        CFNumberRef u = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pairs[p][1]);
        CFDictionarySetValue(m, CFSTR("PrimaryUsagePage"), up);
        CFDictionarySetValue(m, CFSTR("PrimaryUsage"), u);
        CFRelease(up); CFRelease(u);
        CFArrayAppendValue(matches, m);
        CFRelease(m);
    }

    /* Wait for WindowServer / IOHIDEventSystem to enumerate >= 1 digitizer (up to 90s on a cold boot),
       recreating the client on empty tries so we don't pin a pre-WindowServer Mach port. */
    IOHIDEventSystemClientRef client = NULL;
    for (int attempt = 0; attempt < 90; attempt++) {
        IOHIDEventSystemClientRef c = IOHIDEventSystemClientCreateWithType(kCFAllocatorDefault, 0, NULL);
        if (!c) c = IOHIDEventSystemClientCreateWithType(kCFAllocatorDefault, 1, NULL);
        if (c) {
            IOHIDEventSystemClientSetMatchingMultiple(c, matches);
            CFArrayRef svcs = IOHIDEventSystemClientCopyServices(c);
            CFIndex n = svcs ? CFArrayGetCount(svcs) : 0;
            if (svcs) CFRelease(svcs);
            if (n > 0 || attempt == 89) { client = c; break; }
            CFRelease(c);
        } else if (attempt == 0) {
            tlog("could not create an Admin IOHIDEventSystemClient yet; retrying");
        }
        sleep(1);
    }
    CFRelease(matches);
    if (!client) {
        tlog("failed to create an Admin IOHIDEventSystemClient after 90s. macOS likely refused the Admin "
             "client (needs root, which this LaunchDaemon has, or a private entitlement the stock kernel "
             "won't grant). Touch not enabled by this route.");
        return 1;
    }
    g_client = client;

    if (IOHIDEventSystemClientRegisterDeviceMatchingCallback)
        IOHIDEventSystemClientRegisterDeviceMatchingCallback(client, on_match, NULL, NULL);
    if (IOHIDEventSystemClientRegisterResetCallback)
        IOHIDEventSystemClientRegisterResetCallback(client, on_reset, NULL, NULL);
    if (IOHIDEventSystemClientScheduleWithRunLoop)
        IOHIDEventSystemClientScheduleWithRunLoop(client, CFRunLoopGetMain(), kCFRunLoopDefaultMode);

    IONotificationPortRef pm_port = NULL;
    io_object_t pm_notifier = 0;
    g_pm_root = IORegisterForSystemPower(NULL, &pm_port, on_power, &pm_notifier);
    if (g_pm_root && pm_port)
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(pm_port), kCFRunLoopDefaultMode);

    int applied = enable_all();
    tlog("initial pass applied to %d digitizer service(s)", applied);
    /* Re-apply a couple of times to catch late MultitouchHID / WindowServer init. */
    for (int i = 1; i <= 3; i++)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ (void)enable_all(); });

    CFRunLoopRun();
    return 0;
}
