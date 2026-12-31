// axdump APPNAME [press TITLE]: every readable text in an app's windows, or press one button.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
static int gN; static NSString *gPress; static BOOL gDone;
static NSString *attr(AXUIElementRef e, CFStringRef a) { CFTypeRef v = NULL; if (AXUIElementCopyAttributeValue(e, a, &v) || !v) return nil; id o = CFBridgingRelease(v); return [o isKindOfClass:NSString.class] && [o length] ? o : nil; }
static void walk(AXUIElementRef e, int d) {
    if (d > 28 || gN > 4000 || gDone) return; gN++;
    NSString *role = attr(e, kAXRoleAttribute), *t = attr(e, kAXTitleAttribute), *v = attr(e, kAXValueAttribute), *c = attr(e, kAXDescriptionAttribute);
    if ([role isEqual:@"AXMenuBar"]) return;
    if (gPress) { if ([t isEqual:gPress] || [c isEqual:gPress]) { AXError r = AXUIElementPerformAction(e, kAXPressAction); printf("pressed %s rc=%d\n", gPress.UTF8String, r); gDone = r == 0; } }
    else if (t || v || c) printf("  %s%s%s%s%s%s%s\n", role.UTF8String, t ? " title=" : "", t ? t.UTF8String : "", v ? " value=" : "", v ? [v substringToIndex:MIN(v.length, 90)].UTF8String : "", c ? " desc=" : "", c ? [c substringToIndex:MIN(c.length, 140)].UTF8String : "");
    CFTypeRef k = NULL; if (AXUIElementCopyAttributeValue(e, kAXChildrenAttribute, &k) || !k) return;
    for (id x in CFBridgingRelease(k)) walk((__bridge AXUIElementRef)x, d + 1);
}
int main(int c, char **v) { @autoreleasepool {
    NSString *n = @(v[1]); if (c > 3) gPress = @(v[3]);
    for (NSRunningApplication *a in NSWorkspace.sharedWorkspace.runningApplications)
        if ([a.localizedName isEqual:n] || [a.bundleURL.lastPathComponent.stringByDeletingPathExtension isEqual:n]) { AXUIElementRef e = AXUIElementCreateApplication(a.processIdentifier); AXUIElementSetMessagingTimeout(e, 3); walk(e, 0); }
    printf("(%d elements, trusted=%d)\n", gN, AXIsProcessTrusted());
} return 0; }
