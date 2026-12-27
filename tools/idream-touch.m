// Runs inside macOS on an iDream virtual Mac, as its own LaunchAgent (com.idream.touch), beside henge-agent.
//
// Native touch, as on the touchscreen MacBook Pro. macOS 27 takes a HID touchscreen as a real one only when its
// event service carries a "displayUUID" property naming the display it sits on; without one WindowServer logs
// "digitizer service has no usable displayUUID property; treating as no digitizer added" and drops every touch.
// iDream's USB touchscreen (port 5, 1209:4854) can't carry that property: USB HID services get their properties
// from Apple's own driver. So this helper takes that touchscreen's reports and hands them to a virtual HID
// touchscreen (IOHIDUserDevice) that it makes with the display's UUID, which macOS does take. This is the route
// that Virtual Touch (kduma-OSS), Sill and Vibepollo found works on macOS 27.2 and 27.3.
//
// Making a virtual HID device needs the com.apple.developer.hid.virtual.device entitlement. This binary is signed
// ad hoc with it; iDream boots macOS with amfi_get_out_of_my_way=1, which lets an ad-hoc signature carry it.
// macOS may also ask for two permissions (Privacy & Security): one before a virtual HID device may be made
// (System & App Protection Override on 27.3), and Input Monitoring to read the USB touchscreen.
//
// It is a separate process from henge-agent on purpose: if macOS refuses this binary's entitlement, only touch
// is lost, never the clipboard or the shared folder.
//
// Log: ~/Library/Logs/idream-touch.log
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hid/IOHIDManager.h>
#import <IOKit/hidsystem/IOHIDUserDevice.h>
#import <IOKit/hid/IOHIDLib.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#include <mach/mach_time.h>
#include <sys/sysctl.h>

#define USB_VID 0x1209
#define USB_PID 0x4854
#define USB_FINGERS 5
#define USB_REPORT_LEN (1 + 6 * USB_FINGERS + 2 + 1)
/* The virtual touchscreen has one more contact than the USB one: a "hand" that is in range while a finger
   touches but never touches itself. The Dock (and Mission Control, which it draws) ignores touches that are
   not part of a hand with fingers, and macOS's generic driver makes that shape only for a panel that reports
   Confidence and more than one contact (Virtual Touch's finding). */
#define V_FINGERS (USB_FINGERS + 1)
#define V_REPORT_LEN (1 + 6 * V_FINGERS + 2 + 1)
#define HAND_ID 15
#define SPARE_ID 10 /* unused slots get 10..14: a zeroed slot reads as "finger 0 lifted" */

static void tlog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void tlog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"];
    NSString *path = [dir stringByAppendingPathComponent:@"idream-touch.log"];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
    if ([attrs[NSFileSize] unsignedLongLongValue] > 512 * 1024) [fm removeItemAtPath:path error:NULL];
    NSData *data = [[NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg] dataUsingEncoding:NSUTF8StringEncoding];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [data writeToFile:path atomically:NO];
    } else {
        [fh seekToEndOfFile];
        [fh writeData:data];
        [fh closeFile];
    }
}

static IOHIDManagerRef manager;
static IOHIDDeviceRef usbPanel;
static IOHIDUserDeviceRef virtualPanel;
static dispatch_queue_t deviceQueue;
static NSString *boundDisplay;
static NSString *serial;
static int made;
static BOOL serviceSeen;
static unsigned long forwarded, dropped;
static uint8_t lastReport[V_REPORT_LEN];

/* ---- the virtual touchscreen's report descriptor ---- */

static NSData *descriptor(double widthMM, double heightMM) {
    NSMutableData *d = [NSMutableData data];
#define PUT(...) do { const uint8_t b_[] = {__VA_ARGS__}; [d appendBytes:b_ length:sizeof b_]; } while (0)
    uint32_t w = (uint32_t)(widthMM * 10), h = (uint32_t)(heightMM * 10); /* 0.1 mm */
    if (w < 100 || w > 32767) w = 2460;
    if (h < 100 || h > 32767) h = 1770;
    PUT(0x05, 0x0d, 0x09, 0x04, 0xa1, 0x01, /* digitizers: touch screen, application */
        0x85, 0x01);                        /* report ID 1 */
    for (int i = 0; i < V_FINGERS; i++) {
        PUT(0x05, 0x0d, 0x09, 0x22, 0xa1, 0x02, /* finger, logical */
            0x15, 0x00, 0x25, 0x01, 0x35, 0x00, 0x45, 0x00, 0x55, 0x00, 0x65, 0x00,
            0x75, 0x01, 0x95, 0x01,
            0x09, 0x42, 0x81, 0x02, /* tip switch */
            0x09, 0x32, 0x81, 0x02, /* in range */
            0x09, 0x47, 0x81, 0x02, /* confidence */
            0x95, 0x05, 0x81, 0x03, /* padding */
            0x75, 0x08, 0x95, 0x01, 0x25, 0x0f,
            0x09, 0x51, 0x81, 0x02, /* contact identifier 0..15 */
            0x05, 0x01, 0x75, 0x10, 0x26, 0xff, 0x7f, 0x55, 0x0e, 0x65, 0x11,
            0x46, (uint8_t)w, (uint8_t)(w >> 8), 0x09, 0x30, 0x81, 0x02, /* X */
            0x46, (uint8_t)h, (uint8_t)(h >> 8), 0x09, 0x31, 0x81, 0x02, /* Y */
            0xc0);
    }
    PUT(0x05, 0x0d,
        0x55, 0x0c, 0x66, 0x01, 0x10, 0x47, 0xff, 0xff, 0x00, 0x00, 0x27, 0xff, 0xff, 0x00, 0x00,
        0x75, 0x10, 0x95, 0x01, 0x09, 0x56, 0x81, 0x02, /* scan time, 100 us */
        0x55, 0x00, 0x65, 0x00, 0x45, 0x00, 0x25, V_FINGERS,
        0x75, 0x08, 0x95, 0x01, 0x09, 0x54, 0x81, 0x02, /* contact count */
        0x85, 0x02, 0x09, 0x55, 0xb1, 0x02,             /* report ID 2: contact count maximum (feature) */
        0xc0);
    PUT(0x05, 0x0d, 0x09, 0x0e, 0xa1, 0x01, /* device configuration */
        0x85, 0x04, 0x09, 0x23, 0xa1, 0x02,
        0x09, 0x52, 0x09, 0x53, 0x25, 0x0a, 0x35, 0x00, 0x45, 0x00, 0x75, 0x08, 0x95, 0x02, 0xb1, 0x02,
        0xc0, 0xc0);
#undef PUT
    return d;
}

/* ---- which display ---- */

static NSString *mainDisplayUUID(double *wmm, double *hmm) {
    CGDirectDisplayID display = CGMainDisplayID();
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(display);
    if (!uuid) return nil;
    NSString *s = CFBridgingRelease(CFUUIDCreateString(kCFAllocatorDefault, uuid));
    CFRelease(uuid);
    CGSize size = CGDisplayScreenSize(display);
    if (wmm) *wmm = size.width;
    if (hmm) *hmm = size.height;
    return s;
}

/* Whether macOS has put its event service on the virtual touchscreen: reports before that are dropped. */
static BOOL hasEventService(void) {
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDUserDevice"), &it) != KERN_SUCCESS) return NO;
    BOOL found = NO;
    io_object_t dev;
    while (!found && (dev = IOIteratorNext(it))) {
        CFTypeRef sn = IORegistryEntryCreateCFProperty(dev, CFSTR(kIOHIDSerialNumberKey), kCFAllocatorDefault, 0);
        if (sn && [(__bridge NSString *)sn isEqual:serial]) {
            io_iterator_t under = 0;
            if (IORegistryEntryCreateIterator(dev, kIOServicePlane, kIORegistryIterateRecursively, &under) == KERN_SUCCESS) {
                io_object_t e;
                while ((e = IOIteratorNext(under))) {
                    if (IOObjectConformsTo(e, "IOHIDEventService")) found = YES;
                    IOObjectRelease(e);
                }
                IOObjectRelease(under);
            }
        }
        if (sn) CFRelease(sn);
        IOObjectRelease(dev);
    }
    IOObjectRelease(it);
    return found;
}

static void removeVirtual(void) {
    if (!virtualPanel) return;
    IOHIDUserDeviceCancel(virtualPanel);
    virtualPanel = NULL; /* the cancel handler releases it */
    boundDisplay = nil;
    serviceSeen = NO;
    tlog(@"virtual touchscreen removed");
}

static void makeVirtual(void) {
    double wmm = 0, hmm = 0;
    NSString *uuid = mainDisplayUUID(&wmm, &hmm);
    if (!uuid) {
        tlog(@"no display UUID for the main display; touch stays off");
        return;
    }
    if (virtualPanel && [uuid isEqual:boundDisplay]) return;
    removeVirtual();
    made++;
    serial = [NSString stringWithFormat:@"iDream-touch-%d-%d", getpid(), made];
    NSData *desc = descriptor(wmm, hmm);
    NSDictionary *props = @{
        @kIOHIDReportDescriptorKey: desc,
        @kIOHIDVendorIDKey: @(USB_VID),
        @kIOHIDProductIDKey: @(USB_PID + 1),
        @kIOHIDProductKey: @"iDream Native Touchscreen",
        @kIOHIDManufacturerKey: @"iDream",
        @kIOHIDSerialNumberKey: serial,
        @kIOHIDTransportKey: @"Virtual",
        @"displayUUID": uuid,
        @"DisplayIntegrated": @YES,
        @"DigitizerCollectionDispatch": @YES,
    };
    IOHIDUserDeviceRef dev = IOHIDUserDeviceCreateWithProperties(kCFAllocatorDefault, (__bridge CFDictionaryRef)props, 0);
    if (!dev) {
        tlog(@"could not make the virtual touchscreen. macOS refused it: either the entitlement was not honoured "
             @"(is amfi_get_out_of_my_way=1 in the boot args? see the first lines of this log) or the permission in "
             @"System Settings > Privacy & Security (System & App Protection Override on 27.3, Device Control and Data "
             @"Access on 27.0-27.2) is missing for %@. Allow it there, then: launchctl kickstart -k gui/%d/com.idream.touch",
             NSProcessInfo.processInfo.arguments.firstObject, getuid());
        return;
    }
    IOHIDUserDeviceSetDispatchQueue(dev, deviceQueue);
    IOHIDUserDeviceRegisterGetReportBlock(dev, ^IOReturn(IOHIDReportType type, uint32_t reportID, uint8_t *report, CFIndex *length) {
        if (type != kIOHIDReportTypeFeature) return kIOReturnUnsupported;
        if (reportID == 2 && *length >= 2) {
            report[0] = 2, report[1] = V_FINGERS;
            *length = 2;
            return kIOReturnSuccess;
        }
        if (reportID == 4 && *length >= 3) {
            report[0] = 4, report[1] = 2, report[2] = 0;
            *length = 3;
            return kIOReturnSuccess;
        }
        return kIOReturnUnsupported;
    });
    IOHIDUserDeviceRegisterSetReportBlock(dev, ^IOReturn(IOHIDReportType type, uint32_t reportID, const uint8_t *report, CFIndex length) {
        (void)report;
        tlog(@"macOS set report type %d id %u (%ld bytes)", (int)type, reportID, (long)length);
        return kIOReturnSuccess;
    });
    IOHIDUserDeviceSetCancelHandler(dev, ^{ CFRelease(dev); });
    IOHIDUserDeviceActivate(dev);
    virtualPanel = dev;
    boundDisplay = uuid;
    serviceSeen = NO;
    tlog(@"virtual touchscreen made for display %@ (%.0f x %.0f mm), %lu-byte descriptor; waiting for macOS to take it",
         uuid, wmm, hmm, (unsigned long)desc.length);
    for (int i = 1; i <= 150; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, i * 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (serviceSeen || virtualPanel != dev) return;
            if (hasEventService()) {
                serviceSeen = YES;
                tlog(@"macOS took the virtual touchscreen after %d ms. To watch WindowServer bind it: log stream "
                     @"--predicate 'eventMessage CONTAINS \"digitizer\"'", i * 20);
            } else if (i == 150) {
                tlog(@"macOS has not put an event service on the virtual touchscreen after 3 s; touches may be ignored");
            }
        });
    }
}

/* ---- the USB touchscreen's reports ---- */

static void forward(const uint8_t *usb, CFIndex len) {
    if (len < USB_REPORT_LEN || usb[0] != 0x01) return;
    if (!virtualPanel) {
        dropped++;
        return;
    }
    uint8_t out[V_REPORT_LEN];
    memset(out, 0, sizeof out);
    out[0] = 0x01;
    int n = usb[3 + 6 * USB_FINGERS];
    if (n > USB_FINGERS) n = USB_FINGERS;
    BOOL anyDown = NO;
    for (int i = 0; i < n; i++) {
        const uint8_t *s = usb + 1 + 6 * i;
        uint8_t *t = out + 1 + 6 * i;
        memcpy(t, s, 6);
        if (t[1] >= SPARE_ID) t[1] = (uint8_t)(1 + (t[1] % 9)); /* keep the ids clear of the spare and hand ids */
        if (t[0] & 1) anyDown = YES;
    }
    int count = n;
    if (n > 0) {
        /* The hand: in range (and confident) while a finger touches, out of range in the last report of a touch. */
        uint8_t *h = out + 1 + 6 * count++;
        h[0] = anyDown ? 0x06 : 0x04;
        h[1] = HAND_ID;
        memcpy(h + 2, out + 1 + 2, 4); /* where the first finger is */
    }
    for (int i = count; i < V_FINGERS; i++) out[1 + 6 * i + 1] = (uint8_t)(SPARE_ID + (i - count) % 5);
    out[1 + 6 * V_FINGERS] = usb[1 + 6 * USB_FINGERS];
    out[2 + 6 * V_FINGERS] = usb[2 + 6 * USB_FINGERS];
    out[3 + 6 * V_FINGERS] = (uint8_t)count;
    memcpy(lastReport, out, sizeof out);
    IOReturn r = IOHIDUserDeviceHandleReportWithTimeStamp(virtualPanel, mach_absolute_time(), out, sizeof out);
    forwarded++;
    if (r != kIOReturnSuccess || forwarded <= 5 || forwarded % 2000 == 0)
        tlog(@"report %lu: %d contact(s)%@, result 0x%x", forwarded, n, anyDown ? @" down" : @"", r);
}

static void inputReport(void *ctx, IOReturn result, void *sender, IOHIDReportType type, uint32_t reportID, uint8_t *report, CFIndex length) {
    (void)ctx, (void)result, (void)sender, (void)type, (void)reportID;
    forward(report, length);
}

static void panelArrived(void *ctx, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)ctx, (void)result, (void)sender;
    usbPanel = device;
    tlog(@"iDream's USB touchscreen is here (1209:4854)");
    dispatch_async(dispatch_get_main_queue(), ^{ makeVirtual(); });
}

static void panelLeft(void *ctx, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)ctx, (void)result, (void)sender;
    if (device != usbPanel) return;
    usbPanel = NULL;
    tlog(@"iDream's USB touchscreen left (touchscreen turned off in iDream, or the Mac is shutting down)");
    dispatch_async(dispatch_get_main_queue(), ^{ removeVirtual(); });
}

static void displaysChanged(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *ctx) {
    (void)display, (void)ctx;
    if (flags & kCGDisplayBeginConfigurationFlag) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (usbPanel) makeVirtual(); /* only acts when the main display's UUID changed */
    });
}

static NSString *bootArgs(void) {
    char buf[1024] = {0};
    size_t len = sizeof buf - 1;
    if (sysctlbyname("kern.bootargs", buf, &len, NULL, 0) != 0) return @"(unreadable)";
    return [NSString stringWithUTF8String:buf] ?: @"";
}

static BOOL openPanels(void) {
    IOReturn r = IOHIDManagerOpen(manager, kIOHIDOptionsTypeSeizeDevice);
    if (r == kIOReturnSuccess) {
        tlog(@"reading the USB touchscreen (seized)");
        return YES;
    }
    tlog(@"could not seize the USB touchscreen (0x%x); trying to share it", r);
    r = IOHIDManagerOpen(manager, kIOHIDOptionsTypeNone);
    if (r == kIOReturnSuccess) {
        tlog(@"reading the USB touchscreen (shared)");
        return YES;
    }
    tlog(@"could not read the USB touchscreen (0x%x). Allow %@ under System Settings > Privacy & Security > Input "
         @"Monitoring; this helper tries again every 10 s.", r, NSProcessInfo.processInfo.arguments.firstObject);
    return NO;
}

int main(int argc, char **argv) {
    (void)argc, (void)argv;
    @autoreleasepool {
        tlog(@"idream-touch started (v1). macOS %@. Boot args: %@", NSProcessInfo.processInfo.operatingSystemVersionString, bootArgs());
        if (![bootArgs() containsString:@"amfi_get_out_of_my_way"])
            tlog(@"amfi_get_out_of_my_way is not in the boot args: macOS may refuse this helper's virtual-device entitlement");
        IOHIDAccessType access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent);
        tlog(@"Input Monitoring: %@", access == kIOHIDAccessTypeGranted ? @"allowed" : access == kIOHIDAccessTypeDenied ? @"denied" : @"not decided yet");
        if (access != kIOHIDAccessTypeGranted) IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
        deviceQueue = dispatch_queue_create("idream.touch.device", DISPATCH_QUEUE_SERIAL);
        manager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
        IOHIDManagerSetDeviceMatching(manager, (__bridge CFDictionaryRef)@{
            @kIOHIDVendorIDKey: @(USB_VID),
            @kIOHIDProductIDKey: @(USB_PID),
            @kIOHIDTransportKey: @"USB",
        });
        IOHIDManagerRegisterDeviceMatchingCallback(manager, panelArrived, NULL);
        IOHIDManagerRegisterDeviceRemovalCallback(manager, panelLeft, NULL);
        IOHIDManagerRegisterInputReportCallback(manager, inputReport, NULL);
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
        if (!openPanels()) {
            [NSTimer scheduledTimerWithTimeInterval:10 repeats:YES block:^(NSTimer *t) {
                if (openPanels()) [t invalidate];
            }];
        }
        CGDisplayRegisterReconfigurationCallback(displaysChanged, NULL);
        [NSTimer scheduledTimerWithTimeInterval:60 repeats:YES block:^(NSTimer *t) {
            (void)t;
            if (dropped) {
                tlog(@"%lu report(s) dropped: no virtual touchscreen", dropped);
                dropped = 0;
            }
        }];
        [NSRunLoop.mainRunLoop run];
    }
    return 0;
}
