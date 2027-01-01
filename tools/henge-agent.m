// Runs inside macOS on a Henge/iDream virtual Mac, as a LaunchAgent. It keeps the clipboard in step with the device,
// keeps the shared folder mounted, and shuts macOS down when the iPad's Shut Down asks (loginwindow's own event, so
// apps quit as usual and one with unsaved changes still asks). Where the device is takes root to tell macOS:
// tools/idream-setup.sh does that.
#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define HOST "10.0.2.4"

static void agentLog(NSString *msg) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"];
    NSString *path = [dir stringByAppendingPathComponent:@"henge-agent.log"];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
    if ([attrs[NSFileSize] unsignedLongLongValue] > 256 * 1024) {
        [fm removeItemAtPath:path error:NULL];
    }
    if (msg.length > 200) msg = [[msg substringToIndex:200] stringByAppendingString:@"..."];
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], [msg stringByReplacingOccurrencesOfString:@"\n" withString:@" "]];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [data writeToFile:path atomically:NO];
    } else {
        [fh seekToEndOfFile];
        [fh writeData:data];
        [fh closeFile];
    }
}

static int send_all(int fd, const void *p, size_t n) {
    const char *c = p;
    while (n) {
        ssize_t w = send(fd, c, n, 0);
        if (w <= 0) return -1;
        c += w, n -= (size_t)w;
    }
    return 0;
}

static NSData *request(NSString *method, NSString *path, NSData *body, int *status, unsigned long *seq) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct timeval timeout = {.tv_sec = 40};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons(80)};
    inet_pton(AF_INET, HOST, &addr.sin_addr);
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
        close(fd);
        return nil;
    }
    NSString *head = [NSString stringWithFormat:@"%@ %@ HTTP/1.1\r\nHost: " HOST "\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n", method, path,
                                                (unsigned long)body.length];
    const char *text = head.UTF8String;
    if (send_all(fd, text, strlen(text)) != 0 || (body.length && send_all(fd, body.bytes, body.length) != 0)) {
        close(fd);
        return nil;
    }
    NSMutableData *all = [NSMutableData data];
    char piece[16384];
    for (;;) {
        ssize_t got = recv(fd, piece, sizeof piece, 0);
        if (got <= 0) break;
        [all appendBytes:piece length:(NSUInteger)got];
    }
    close(fd);
    NSRange end = [all rangeOfData:[NSData dataWithBytes:"\r\n\r\n" length:4] options:0 range:NSMakeRange(0, all.length)];
    if (end.location == NSNotFound) return nil;
    NSString *headers = [[NSString alloc] initWithData:[all subdataWithRange:NSMakeRange(0, end.location)] encoding:NSUTF8StringEncoding];
    if (sscanf(headers.UTF8String, "HTTP/1.1 %d", status) != 1) return nil;
    NSRange found = [headers rangeOfString:@"X-Henge-Seq: "];
    if (found.location != NSNotFound && seq) *seq = strtoul(headers.UTF8String + NSMaxRange(found), NULL, 10);
    NSUInteger start = NSMaxRange(end);
    return [all subdataWithRange:NSMakeRange(start, all.length - start)];
}

static NSInteger lastChange;

static void followDevice(void) {
    unsigned long seq = 0;
    for (BOOL first = YES;; first = NO) {
        int status = 0;
        unsigned long now = seq;
        NSData *body = request(@"GET", [NSString stringWithFormat:@"/.idream/clipboard?since=%lu", first ? ULONG_MAX >> 1 : seq], nil, &status, &now);
        if (!body) {
            sleep(5);
            continue;
        }
        BOOL news = !first && status == 200 && now != seq;
        seq = now;
        if (!news) continue;
        NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
        if (!text) continue;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSPasteboard *board = NSPasteboard.generalPasteboard;
            [board clearContents];
            [board setString:text forType:NSPasteboardTypeString];
            lastChange = board.changeCount;
        });
    }
}

static void checkClipboard(void) {
    NSPasteboard *board = NSPasteboard.generalPasteboard;
    if (board.changeCount == lastChange) return;
    lastChange = board.changeCount;
    if ([board.types containsObject:@"org.nspasteboard.ConcealedType"]) return;
    NSString *text = [board stringForType:NSPasteboardTypeString];
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        int status = 0;
        request(@"PUT", @"/.idream/clipboard", data, &status, NULL);
    });
}

static BOOL hostReachable(int *errOut) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        if (errOut) *errOut = errno;
        return NO;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons(80)};
    inet_pton(AF_INET, HOST, &addr.sin_addr);
    int rc = connect(fd, (struct sockaddr *)&addr, sizeof addr);
    BOOL ok = NO;
    int err = 0;
    if (rc == 0) {
        ok = YES;
    } else if (errno == EINPROGRESS) {
        struct pollfd pfd = {.fd = fd, .events = POLLOUT};
        int pr = poll(&pfd, 1, 2000);
        if (pr > 0) {
            socklen_t len = sizeof err;
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0) ok = YES;
            else if (err == 0) err = errno;
        } else {
            err = (pr == 0) ? ETIMEDOUT : errno;
        }
    } else {
        err = errno;
    }
    close(fd);
    if (errOut) *errOut = err;
    return ok;
}

static NSString *runCmd(NSString *exe, NSArray<NSString *> *args, int *statusOut) {
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"idream-mount.out"];
    [NSFileManager.defaultManager createFileAtPath:tmpPath contents:nil attributes:nil];
    NSFileHandle *outHandle = [NSFileHandle fileHandleForWritingAtPath:tmpPath];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:exe];
    task.arguments = args;
    task.standardOutput = outHandle ?: NSFileHandle.fileHandleWithNullDevice;
    task.standardError = outHandle ?: NSFileHandle.fileHandleWithNullDevice;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    task.terminationHandler = ^(NSTask *t) { (void)t; dispatch_semaphore_signal(done); };
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        [outHandle closeFile];
        [NSFileManager.defaultManager removeItemAtPath:tmpPath error:NULL];
        if (statusOut) *statusOut = -1;
        return err.localizedDescription ?: @"launch failed";
    }
    long timedOut = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    if (timedOut != 0) {
        [task terminate];
        dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    }
    [outHandle closeFile];
    NSString *out = [NSString stringWithContentsOfFile:tmpPath encoding:NSUTF8StringEncoding error:NULL] ?: @"";
    [NSFileManager.defaultManager removeItemAtPath:tmpPath error:NULL];
    out = [out stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (timedOut != 0) {
        if (statusOut) *statusOut = -2;
        return out.length ? [NSString stringWithFormat:@"timed out after 30s: %@", out] : @"timed out after 30s";
    }
    if (statusOut) *statusOut = task.terminationStatus;
    return out;
}

static NSString *mountPoint(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"iDream"]; }

static atomic_int mountBusy = 0;
static atomic_int fastRetries = 0;
static atomic_long lastMountTry = 0;
static int lastReachErr = -1;
static time_t lastReachLog = 0;

static void keepMounted(void) {
    time_t now = time(NULL);
    long prev = atomic_load(&lastMountTry);
    int tries = atomic_load(&fastRetries);
    int waitSec = (tries < 20) ? 3 : 30;
    if (prev > 0 && (now - prev) < waitSec) return;
    if (atomic_exchange(&mountBusy, 1) != 0) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            @try {
                NSString *home = NSHomeDirectory();
                struct stat parent;
                if (stat(home.fileSystemRepresentation, &parent) != 0) return;

                NSString *oldPoint = [home stringByAppendingPathComponent:@"Henge"];
                struct stat oldSt;
                if (lstat(oldPoint.fileSystemRepresentation, &oldSt) == 0 && S_ISDIR(oldSt.st_mode)) {
                    if (oldSt.st_dev != parent.st_dev) {
                        int rc = 0;
                        NSString *out = runCmd(@"/sbin/umount", @[ @"-f", oldPoint ], &rc);
                        agentLog([NSString stringWithFormat:@"umount legacy ~/Henge rc=%d %@", rc, out]);
                        if (rc != 0) {
                            out = runCmd(@"/usr/sbin/diskutil", @[ @"unmount", @"force", oldPoint ], &rc);
                            agentLog([NSString stringWithFormat:@"diskutil unmount legacy ~/Henge rc=%d %@", rc, out]);
                        }
                    }
                    if (rmdir(oldPoint.fileSystemRepresentation) == 0) {
                        agentLog(@"removed empty legacy ~/Henge");
                    }
                }

                NSString *point = mountPoint();
                [NSFileManager.defaultManager createDirectoryAtPath:point withIntermediateDirectories:YES attributes:nil error:NULL];
                struct stat folder;
                if (stat(point.fileSystemRepresentation, &folder) != 0) return;
                if (folder.st_dev != parent.st_dev) {
                    atomic_store(&fastRetries, 0);
                    atomic_store(&lastMountTry, 0);
                    lastReachErr = -1;
                    return;
                }

                int reachErr = 0;
                if (!hostReachable(&reachErr)) {
                    time_t tnow = time(NULL);
                    atomic_store(&lastMountTry, (long)tnow);
                    int cur = atomic_load(&fastRetries);
                    if (cur < 20) atomic_store(&fastRetries, cur + 1);
                    if (reachErr != lastReachErr || (tnow - lastReachLog) >= 30) {
                        agentLog([NSString stringWithFormat:@"skip mount: " HOST ":80 unreachable (errno=%d %s)", reachErr, strerror(reachErr)]);
                        lastReachErr = reachErr;
                        lastReachLog = tnow;
                    }
                    return;
                }
                lastReachErr = -1;
                int rc = 0;
                NSString *out = runCmd(@"/sbin/mount_webdav", @[ @"-S", @"-v", @"iDream", @"http://" HOST "/", point ], &rc);
                if (rc == 0) {
                    atomic_store(&fastRetries, 0);
                    atomic_store(&lastMountTry, 0);
                    agentLog(@"mounted ~/iDream");
                } else {
                    atomic_store(&lastMountTry, (long)time(NULL));
                    int cur = atomic_load(&fastRetries);
                    if (cur < 20) atomic_store(&fastRetries, cur + 1);
                    agentLog([NSString stringWithFormat:@"mount_webdav failed rc=%d %@", rc, out]);
                }
            } @finally {
                atomic_store(&mountBusy, 0);
            }
        }
    });
}

// ---- shutting down ----

/* Shut Down on the iPad: macOS shuts down as from its Apple menu, without asking first. Apps quit as usual, so one
   with unsaved changes still asks, and one can stop it. loginwindow's own event (Apple QA1134), which takes no
   permission prompt. */
static void shutDown(void) {
    ProcessSerialNumber loginwindow = {0, 1}; /* kSystemProcess */
    AEAddressDesc target;
    AppleEvent event, reply = {typeNull, NULL};
    OSStatus err = AECreateDesc(typeProcessSerialNumber, &loginwindow, sizeof loginwindow, &target);
    if (!err) {
        err = AECreateAppleEvent(kCoreEventClass, kAEShutDown, &target, kAutoGenerateReturnID, kAnyTransactionID, &event);
        AEDisposeDesc(&target);
    }
    if (!err) {
        err = AESendMessage(&event, &reply, kAENoReply, kAEDefaultTimeout);
        AEDisposeDesc(&event);
    }
    agentLog([NSString stringWithFormat:@"asked macOS to shut down: %d", (int)err]);
}

/* The iPad's Shut Down reaches the guest through /.idream/shutdown (host/share.c), a long-poll like the clipboard's:
   a fresh value each time it is tapped, acted on once. A Henge without that endpoint answers 404; this then waits
   and tries again, doing nothing, so it is harmless on an older host. The power button is iDream's other way down. */
static void followShutdown(void) {
    NSString *done = nil;
    unsigned long seq = 0;
    for (BOOL first = YES;; first = NO) {
        int status = 0;
        unsigned long now = seq;
        NSData *body = request(@"GET", [NSString stringWithFormat:@"/.idream/shutdown?since=%lu", first ? ULONG_MAX >> 1 : seq], nil, &status, &now);
        if (!body) { sleep(5); continue; }
        if (status == 404) { sleep(60); continue; } /* this host serves no shutdown endpoint */
        if (status != 200) { sleep(5); continue; }  /* 204: no change within the long-poll window */
        BOOL news = !first && now != seq;
        seq = now;
        NSString *token = [[[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding]
                              stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!token.length) continue;
        if (first) { done = token; continue; } /* a value left from before this agent started: don't act on it */
        if (news && ![token isEqual:done]) {
            done = token;
            dispatch_async(dispatch_get_main_queue(), ^{ shutDown(); });
        }
    }
}

int main(void) {
    // Setup Assistant and the like: no person, so nothing to share. launchd would start it again if it ended.
    if (getuid() < 500)
        for (;;) pause();
    @autoreleasepool {
        agentLog(@"agent started (idream v3)");
        lastChange = NSPasteboard.generalPasteboard.changeCount;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ followDevice(); });
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ followShutdown(); });
        keepMounted();
        [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) { (void)timer; checkClipboard(); }];
        [NSTimer scheduledTimerWithTimeInterval:3 repeats:YES block:^(NSTimer *timer) { (void)timer; keepMounted(); }];
        [NSRunLoop.mainRunLoop run];
    }
    return 0;
}
