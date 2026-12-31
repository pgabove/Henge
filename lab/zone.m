#import <Foundation/Foundation.h>
int main(void) { @autoreleasepool { // the zone as an app that is open sees it
  for (int i = 0; i < 400; i++) {
    static NSString *was; NSString *n = NSTimeZone.systemTimeZone.name; time_t t = time(NULL); struct tm tm; localtime_r(&t, &tm);
    NSString *s = [NSString stringWithFormat:@"%@ libc %s", n, tm.tm_zone];
    if (![s isEqual:was]) { printf("   app sees %s\n", s.UTF8String); fflush(stdout); was = s; }
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.25]]; } } }
