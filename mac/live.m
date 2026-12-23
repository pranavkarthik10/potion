// Hears from Notion the moment something changes. Its web client keeps one socket open to a
// "message store" and names the records it is showing; the store answers with each new version
// number. What changed is then asked for in the usual way. Nothing is ever written here.
//
// The socket speaks engine.io (one digit, then the message) with primus on top (JSON values, and
// strings that start with `primus::`).
#import <Foundation/Foundation.h>
#import <Network/Network.h>
#include <stdint.h>

NSString *rn_notion_host(void);
NSString *rn_notion_cookie(NSString *host);
void rn_notion_tell(NSString *text);
static NSString *const STORE = @"msgstore.www.notion.so";

// The toolkit runs the event loop itself and never empties the main thread's pool of temporary objects, so
// everything here that runs on that thread has a pool of its own. Without one no socket is ever freed.
@interface RNLive : NSObject <NSURLSessionTaskDelegate>
@property(strong) NSURLSession *session;
@property(strong) NSURLSessionWebSocketTask *task;
@property(strong) NSMutableDictionary<NSString *, NSNumber *> *want;
@property(strong) NSMutableSet<NSString *> *asked;
@property(assign) BOOL open;
@property(assign) int tries;
@property(assign) NSTimeInterval heard;
@property(strong) dispatch_source_t beat;
@property(strong) nw_path_monitor_t path;
@property(assign) int online;
@end
static RNLive *g_live;

@implementation RNLive
- (instancetype)init {
    if ((self = [super init])) {
        _want = [NSMutableDictionary dictionary];
        _asked = [NSMutableSet set];
        _online = -1;
        NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        c.HTTPShouldSetCookies = NO;
        c.HTTPCookieStorage = nil;
        _session = [NSURLSession sessionWithConfiguration:c delegate:self delegateQueue:nil];
        _path = nw_path_monitor_create();
        nw_path_monitor_set_queue(_path, dispatch_get_main_queue());
        nw_path_monitor_set_update_handler(_path, ^(nw_path_t p) {
            @autoreleasepool {
                int now = nw_path_get_status(p) == nw_path_status_satisfied;
                if (now == self.online) return;
                self.online = now;
                rn_notion_tell(now ? @"net 200\non" : @"net 200\noff");
                if (now) { self.tries = 0; [self connect]; } else [self drop];
            }
        });
        nw_path_monitor_start(_path);
        _beat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(_beat, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), 15 * NSEC_PER_SEC, 2 * NSEC_PER_SEC);
        // After a sleep the socket can look alive and be dead. The store says `2` every so often and closes on
        // anyone else who does, so silence is all there is to go by.
        dispatch_source_set_event_handler(_beat, ^{
            @autoreleasepool { if (self.task && NSDate.timeIntervalSinceReferenceDate - self.heard > 75) [self lost:self.task]; }
        });
        dispatch_resume(_beat);
    }
    return self;
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)r newRequest:(NSURLRequest *)q completionHandler:(void (^)(NSURLRequest *))done {
    (void)s; (void)r;
    @autoreleasepool {
        NSString *was = t.originalRequest.URL.host.lowercaseString;
        NSString *to = q.URL.host.lowercaseString;
        NSString *sch = q.URL.scheme.lowercaseString;
        BOOL same = was.length && [was isEqualToString:to] && ([sch isEqualToString:@"https"] || [sch isEqualToString:@"wss"]);
        done(same ? q : nil);
    }
}
- (void)put:(NSString *)text {
    [self.task sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:text] completionHandler:^(NSError *e) { (void)e; }];
}
- (void)say:(NSString *)method with:(NSDictionary *)more {
    NSMutableDictionary *m = [@{@"type": [@"/api/v1/" stringByAppendingString:method], @"requestId": NSUUID.UUID.UUIDString.lowercaseString} mutableCopy];
    [m addEntriesFromDictionary:more];
    NSData *d = [NSJSONSerialization dataWithJSONObject:m options:NSJSONWritingWithoutEscapingSlashes error:nil];
    [self put:[@"4" stringByAppendingString:[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]]];
}
- (void)connect {
    if (self.task || !self.want.count || !rn_notion_host() || self.online == 0) return;
    NSString *url = [NSString stringWithFormat:@"wss://%@/primus-v8/?sessionId=%@&_primuscb=%lx&EIO=4&transport=websocket", STORE, NSUUID.UUID.UUIDString.lowercaseString, (long)(NSDate.date.timeIntervalSince1970 * 1000)];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [r setValue:rn_notion_cookie(STORE) forHTTPHeaderField:@"Cookie"];
    [r setValue:[@"https://" stringByAppendingString:rn_notion_host()] forHTTPHeaderField:@"Origin"];
    self.heard = NSDate.timeIntervalSinceReferenceDate;
    self.task = [self.session webSocketTaskWithRequest:r];
    self.task.maximumMessageSize = 4 << 20;
    [self listen:self.task];
    [self.task resume];
}
- (void)drop {
    NSURLSessionWebSocketTask *t = self.task;
    self.task = nil;
    [self.asked removeAllObjects];
    if (self.open) { self.open = NO; rn_notion_tell(@"live 200\nclosed"); }
    [t cancel];
}
// Tries again soon at first, then up to a minute apart. Reading on a timer goes on meanwhile.
- (void)lost:(NSURLSessionWebSocketTask *)t {
    if (t != self.task) return;
    [self drop];
    int wait = MIN(60, 1 << MIN(self.tries, 6));
    self.tries++;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, wait * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ @autoreleasepool { [self connect]; } });
}
- (void)listen:(NSURLSessionWebSocketTask *)t {
    [t receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *m, NSError *e) {
        dispatch_async(dispatch_get_main_queue(), ^{
            @autoreleasepool {
                if (t != self.task) return;
                if (e || !m) { [self lost:t]; return; }
                self.heard = NSDate.timeIntervalSinceReferenceDate;
                if (m.string.length) [self take:m.string];
                if (t == self.task) [self listen:t];
            }
        });
    }];
}
- (void)take:(NSString *)s {
    unichar kind = [s characterAtIndex:0];
    if (kind == '0') { self.open = YES; self.tries = 0; rn_notion_tell(@"live 200\nopen"); [self register]; return; }
    if (kind == '2') { [self put:@"3"]; return; }
    if (kind == '1') { [self lost:self.task]; return; }
    if (kind != '4') return;
    NSData *d = [[s substringFromIndex:1] dataUsingEncoding:NSUTF8StringEncoding];
    id v = [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingFragmentsAllowed error:nil];
    if ([v isKindOfClass:NSString.class]) {
        if ([v hasPrefix:@"primus::ping::"]) [self put:[NSString stringWithFormat:@"4\"primus::pong::%@\"", [v substringFromIndex:14]]];
        return;
    }
    if (![v isKindOfClass:NSDictionary.class] || ![v[@"type"] isEqual:@"notification"]) return;
    NSString *key = v[@"key"];
    if (![key isKindOfClass:NSString.class] || !self.want[key]) return;
    NSNumber *ver = [v[@"value"] isKindOfClass:NSNumber.class] ? v[@"value"] : [v[@"version"] isKindOfClass:NSNumber.class] ? v[@"version"] : @0;
    self.want[key] = ver;
    rn_notion_tell([NSString stringWithFormat:@"live 200\n%@ %lld", key, ver.longLongValue]);
}
// Says what is new to listen for, and what no longer is.
- (void)register {
    if (!self.open) return;
    NSMutableArray *more = [NSMutableArray array], *less = [NSMutableArray array];
    for (NSString *k in self.want) if (![self.asked containsObject:k]) [more addObject:@{@"key": k, @"version": self.want[k]}];
    for (NSString *k in self.asked) if (!self.want[k]) [less addObject:k];
    for (NSUInteger i = 0; i < more.count; i += 100) [self say:@"registerBatchSubscriptions" with:@{@"subscriptions": [more subarrayWithRange:NSMakeRange(i, MIN(100, more.count - i))]}];
    if (less.count) [self say:@"unregisterBatchSubscriptions" with:@{@"keys": less}];
    self.asked = [NSMutableSet setWithArray:self.want.allKeys];
}
@end

// What to listen for, one a line: a record's key, a space, and the version already here. Replaces
// what was asked before. News comes through rn_notion_reply as `live 200`, a new line, key and version.
void rn_live(const uint8_t *p, uint64_t n) {
    @autoreleasepool {
        if (!g_live) g_live = [RNLive new];
        NSMutableDictionary *want = [NSMutableDictionary dictionary];
        NSString *all = n ? [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] : @"";
        for (NSString *line in [all componentsSeparatedByString:@"\n"]) {
            NSRange gap = [line rangeOfString:@" "];
            if (gap.location != NSNotFound) want[[line substringToIndex:gap.location]] = @([line substringFromIndex:gap.location + 1].longLongValue);
        }
        g_live.want = want;
        if (!want.count) { [g_live drop]; return; }
        if (g_live.open) [g_live register]; else [g_live connect];
    }
}
