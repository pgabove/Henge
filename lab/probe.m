// A plain CoreLocation client. argv: seconds, output file.
#import <AppKit/AppKit.h>
#import <CoreLocation/CoreLocation.h>
static FILE *gOut;
#define LOG(fmt, ...) do { fprintf(gOut, "%s\n", [[NSString stringWithFormat:fmt, ##__VA_ARGS__] UTF8String]); fflush(gOut); } while (0)
@interface Probe : NSObject <CLLocationManagerDelegate>
@property CLLocationManager *m; @property int n; @property BOOL geo;
@end
@implementation Probe
- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)m { LOG(@"AUTH status=%d accuracy=%ld", (int)m.authorizationStatus, (long)m.accuracyAuthorization); }
- (void)locationManager:(CLLocationManager *)m didUpdateLocations:(NSArray<CLLocation *> *)a {
    for (CLLocation *l in a) {
        self.n++;
        if (self.n <= 6 || self.n % 10 == 0)
            LOG(@"FIX #%d %.4f,%.4f hacc=%.1f alt=%.1f vacc=%.1f age=%.1f simulatedBySoftware=%d accessory=%d", self.n, l.coordinate.latitude, l.coordinate.longitude,
                l.horizontalAccuracy, l.altitude, l.verticalAccuracy, -l.timestamp.timeIntervalSinceNow, l.sourceInformation.isSimulatedBySoftware, l.sourceInformation.isProducedByAccessory);
        if (!self.geo) {
            self.geo = YES;
            [[CLGeocoder new] reverseGeocodeLocation:l completionHandler:^(NSArray<CLPlacemark *> *p, NSError *e) {
                LOG(@"GEOCODE country=%@ locality=%@ tz=%@ err=%@", p.firstObject.ISOcountryCode, p.firstObject.locality, p.firstObject.timeZone.name, e ? [NSString stringWithFormat:@"%@/%ld", e.domain, (long)e.code] : @"none"); }];
        }
    }
}
- (void)locationManager:(CLLocationManager *)m didFailWithError:(NSError *)e { LOG(@"FAIL %@/%ld", e.domain, (long)e.code); }
@end
int main(int argc, char **argv) { @autoreleasepool {
    int secs = argc > 1 ? atoi(argv[1]) : 15;
    gOut = fopen(argc > 2 ? argv[2] : "/tmp/probe.out", "w");
    [NSApplication sharedApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    Probe *p = [Probe new]; p.m = [CLLocationManager new]; p.m.delegate = p; p.m.desiredAccuracy = kCLLocationAccuracyBest;
    LOG(@"START servicesEnabled=%d status=%d", [CLLocationManager locationServicesEnabled], (int)p.m.authorizationStatus);
    [NSApp activateIgnoringOtherApps:YES];
    [p.m requestWhenInUseAuthorization]; [p.m startUpdatingLocation];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, secs * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ LOG(@"END fixes=%d status=%d", p.n, (int)p.m.authorizationStatus); exit(0); });
    [NSApp run];
} return 0; }
