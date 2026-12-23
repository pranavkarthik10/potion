// The version of this app, and asking GitHub which one is newest. Nothing is downloaded or replaced here.
#import <AppKit/AppKit.h>
#include <stdint.h>

void rn_wake(void);
void rn_give(NSData *d);

static NSString *const LATEST = @"https://api.github.com/repos/pranavkarthik10/potion/releases/latest";
static const NSUInteger MOST = 256 * 1024;

// Only used on the main thread.
static NSString *g_reply;

// GitHub's own address is the only one asked, also when it sends one elsewhere.
@interface RNUpdate : NSObject <NSURLSessionTaskDelegate>
@end
@implementation RNUpdate
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)r newRequest:(NSURLRequest *)q completionHandler:(void (^)(NSURLRequest *))done {
    @autoreleasepool {
        (void)s; (void)t; (void)r;
        done([q.URL.scheme isEqual:@"https"] && [q.URL.host isEqual:@"api.github.com"] ? q : nil);
    }
}
@end

static void ask(void) {
    // No cookies, nothing kept, and no word about who asks.
    NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    c.HTTPShouldSetCookies = NO;
    c.HTTPCookieStorage = nil;
    c.URLCache = nil;
    c.timeoutIntervalForRequest = 20;
    NSURLSession *s = [NSURLSession sessionWithConfiguration:c delegate:[RNUpdate new] delegateQueue:nil];
    NSMutableURLRequest *q = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:LATEST]];
    [q setValue:@"Potion" forHTTPHeaderField:@"User-Agent"];
    [q setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [[s dataTaskWithRequest:q completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        @autoreleasepool {
            NSInteger code = !e && [r isKindOfClass:NSHTTPURLResponse.class] && d.length <= MOST ? ((NSHTTPURLResponse *)r).statusCode : 0;
            NSString *body = code ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"" : @"";
            NSString *all = [NSString stringWithFormat:@"%ld\n%@", (long)code, body];
            dispatch_async(dispatch_get_main_queue(), ^{ @autoreleasepool { g_reply = all; rn_wake(); } });
        }
    }] resume];
    [s finishTasksAndInvalidate];
}

// `version` gives this app's, `check` asks for the newest, and `reply` gives the answer once it is there: the
// status, 0 when nothing came, and what GitHub said on the lines after it.
int32_t rn_update(const uint8_t *what, uint64_t n) {
    @autoreleasepool {
        NSString *w = [[NSString alloc] initWithBytes:what length:n encoding:NSUTF8StringEncoding];
        NSString *out = nil;
        if ([w isEqual:@"version"]) out = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
        else if ([w isEqual:@"check"]) { ask(); out = @""; }
        else if ([w isEqual:@"reply"]) { out = g_reply; g_reply = nil; }
        if (!out) return 0;
        rn_give([out dataUsingEncoding:NSUTF8StringEncoding]);
        return 1;
    }
}
