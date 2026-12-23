// macOS Core Spotlight indexing and incoming Spotlight / URL scheme opens.
// What to add, change, remove and open is decided in `src/spotlight.blood`; this file only talks
// to Core Spotlight and hooks into the toolkit's NSApplication delegate.
#import <AppKit/AppKit.h>
#import <CoreSpotlight/CoreSpotlight.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#include <stdint.h>

void rn_wake(void);
void rn_give(NSData *d);
BOOL rn_capture_is(NSWindow *w);

static NSMutableArray<NSString *> *g_opens;
static NSMutableArray<NSString *> *g_replies;
static dispatch_queue_t g_queue;
static NSCache<NSString *, NSData *> *g_emoji;
static BOOL g_delegate_set = NO;
static IMP g_orig_set_delegate = NULL;

static NSString *text_of(const uint8_t *p, uint64_t n) {
    if (!p || n == 0) return @"";
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

static void give_text(NSString *s) { rn_give([s dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]); }

static void ensure_queues(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_opens = [NSMutableArray array];
        g_replies = [NSMutableArray array];
        g_queue = dispatch_queue_create("potion.spotlight", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        g_emoji = [NSCache new];
        g_emoji.countLimit = 256;
    });
}

static void send_reply(NSString *msg) {
    ensure_queues();
    @synchronized(g_replies) { [g_replies addObject:msg]; }
    rn_wake();
}

static void enqueue_open(NSString *raw) {
    if (!raw.length) return;
    ensure_queues();
    @synchronized(g_opens) { [g_opens addObject:raw]; }
    rn_wake();
}

static void bring_front(NSApplication *app) {
    [app activateIgnoringOtherApps:YES];
    NSWindow *w = app.keyWindow && !rn_capture_is(app.keyWindow) ? app.keyWindow : app.mainWindow;
    // While the window is minimized nothing is key or main. The one furthest in front comes first. Helper windows that never show are passed over.
    for (NSWindow *one in [app.orderedWindows arrayByAddingObjectsFromArray:app.windows]) {
        if (w) break;
        if (one.isMiniaturized || (one.isVisible && one.canBecomeMainWindow)) w = one;
    }
    if (!w) return;
    if (w.isMiniaturized) [w deminiaturize:nil];
    [w makeKeyAndOrderFront:nil];
}

// ---- NSApplicationDelegate hooks (added onto the toolkit's delegate class before finishLaunching)

static void rn_app_open_urls(id self, SEL _cmd, NSApplication *app, NSArray<NSURL *> *urls) {
    @autoreleasepool {
        (void)self; (void)_cmd;
        for (NSURL *u in urls) {
            if ([u isKindOfClass:NSURL.class] && u.absoluteString.length > 0) enqueue_open(u.absoluteString);
        }
        bring_front(app);
    }
}

static BOOL rn_app_will_continue(id self, SEL _cmd, NSApplication *app, NSString *type) {
    @autoreleasepool {
        (void)self; (void)_cmd; (void)app;
        return [type isEqualToString:CSSearchableItemActionType];
    }
}

static BOOL rn_app_continue_activity(id self, SEL _cmd, NSApplication *app, NSUserActivity *act, void (^restore)(NSArray<id<NSUserActivityRestoring>> *)) {
    @autoreleasepool {
        (void)self; (void)_cmd; (void)restore;
        if (![act.activityType isEqualToString:CSSearchableItemActionType]) return NO;
        id ident = act.userInfo[CSSearchableItemActivityIdentifier];
        if (![ident isKindOfClass:NSString.class] || ((NSString *)ident).length == 0) return NO;
        enqueue_open((NSString *)ident);
        bring_front(app);
        return YES;
    }
}

static void attach_delegate_methods(Class cls) {
    if (!cls) return;
    class_addMethod(cls, @selector(application:openURLs:), (IMP)rn_app_open_urls, "v@:@@");
    class_addMethod(cls, @selector(application:willContinueUserActivityWithType:), (IMP)rn_app_will_continue, "B@:@@");
    class_addMethod(cls, @selector(application:continueUserActivity:restorationHandler:), (IMP)rn_app_continue_activity, "B@:@@@");
}

static void rn_set_delegate(id self, SEL _cmd, id<NSApplicationDelegate> delegate) {
    @autoreleasepool {
        if (delegate) attach_delegate_methods(object_getClass(delegate));
        ((void (*)(id, SEL, id))g_orig_set_delegate)(self, _cmd, delegate);
    }
}

static void install_hooks(void) {
    ensure_queues();
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method m = class_getInstanceMethod([NSApplication class], @selector(setDelegate:));
        if (m) g_orig_set_delegate = method_setImplementation(m, (IMP)rn_set_delegate);
    });
    if (NSApp && NSApp.delegate) {
        id<NSApplicationDelegate> cur = NSApp.delegate;
        attach_delegate_methods(object_getClass(cur));
        // Refresh NSApplication's cached delegate selector flags.
        NSApp.delegate = nil;
        NSApp.delegate = cur;
    }
}

// ---- Core Spotlight delegate (for reindex requests while running)

@interface RNSpotlightDelegate : NSObject <CSSearchableIndexDelegate>
@end
@implementation RNSpotlightDelegate
- (void)searchableIndex:(CSSearchableIndex *)index reindexAllSearchableItemsWithAcknowledgementHandler:(void (^)(void))ack {
    @autoreleasepool {
        (void)index;
        send_reply(@"reindex_all");
        if (ack) ack();
    }
}
- (void)searchableIndex:(CSSearchableIndex *)index reindexSearchableItemsWithIdentifiers:(NSArray<NSString *> *)identifiers acknowledgementHandler:(void (^)(void))ack {
    @autoreleasepool {
        (void)index;
        if (identifiers.count > 0) send_reply([@"reindex_ids\n" stringByAppendingString:[identifiers componentsJoinedByString:@"\n"]]);
        if (ack) ack();
    }
}
@end
static RNSpotlightDelegate *g_index_delegate;

static BOOL spotlight_available(void) {
    return CSSearchableIndex.isIndexingAvailable && NSBundle.mainBundle.bundleIdentifier.length > 0;
}

static CSSearchableIndex *spotlight_index(void) {
    CSSearchableIndex *idx = [CSSearchableIndex defaultSearchableIndex];
    if (!g_delegate_set && idx) {
        g_delegate_set = YES;
        g_index_delegate = [RNSpotlightDelegate new];
        idx.indexDelegate = g_index_delegate;
    }
    return idx;
}

// ---- Emoji thumbnail rendering (runs on g_queue, off the main thread)

static NSData *emoji_png(NSString *emoji) {
    if (!emoji.length) return nil;
    NSData *cached = [g_emoji objectForKey:emoji];
    if (cached) return cached;
    const size_t px = 96;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, px, px, 8, px * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    CGContextClearRect(ctx, CGRectMake(0, 0, px, px));
    CTFontRef font = CTFontCreateWithName(CFSTR("AppleColorEmoji"), 64.0, NULL);
    if (!font) font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 64.0, NULL);
    NSDictionary *attrs = @{ (__bridge id)kCTFontAttributeName: (__bridge id)font };
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:emoji attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    CGRect bounds = CTLineGetImageBounds(line, ctx);
    if (bounds.size.width > 0 && bounds.size.height > 0) {
        CGFloat scale = MIN((px - 12.0) / bounds.size.width, (px - 12.0) / bounds.size.height);
        if (scale > 1.0) scale = 1.0;
        CGFloat dw = bounds.size.width * scale;
        CGFloat dh = bounds.size.height * scale;
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, (px - dw) / 2.0 - bounds.origin.x * scale, (px - dh) / 2.0 - bounds.origin.y * scale);
        CGContextScaleCTM(ctx, scale, scale);
        CTLineDraw(line, ctx);
        CGContextRestoreGState(ctx);
    } else {
        CGContextSetTextPosition(ctx, 12.0, 22.0);
        CTLineDraw(line, ctx);
    }
    CFRelease(line);
    CFRelease(font);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!img) return nil;
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    if (dst) {
        CGImageDestinationAddImage(dst, img, NULL);
        CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    CGImageRelease(img);
    if (out.length) [g_emoji setObject:out forKey:emoji];
    return out.length ? out : nil;
}

static NSArray<NSString *> *non_empty_lines(NSString *data) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *line in [data componentsSeparatedByString:@"\n"]) {
        if (line.length > 0) [out addObject:line];
    }
    return out;
}

// `what` is `hook`, `open`, `reply`, `available`, `index <seq>`, `delete_ids <seq>`, `delete_domain <seq>`, or `clear_all <seq>`.
int32_t rn_spotlight(const uint8_t *w, uint64_t wn, const uint8_t *d, uint64_t dn) {
    @autoreleasepool {
        NSString *what = text_of(w, wn);
        NSString *data = text_of(d, dn);
        if ([what isEqualToString:@"hook"]) {
            install_hooks();
            return 1;
        }
        ensure_queues();
        if ([what isEqualToString:@"open"]) {
            NSString *next = nil;
            @synchronized(g_opens) {
                if (g_opens.count > 0) { next = g_opens.firstObject; [g_opens removeObjectAtIndex:0]; }
            }
            if (!next) return 0;
            give_text(next);
            return 1;
        }
        if ([what isEqualToString:@"reply"]) {
            NSString *next = nil;
            @synchronized(g_replies) {
                if (g_replies.count > 0) { next = g_replies.firstObject; [g_replies removeObjectAtIndex:0]; }
            }
            if (!next) return 0;
            give_text(next);
            return 1;
        }
        if ([what isEqualToString:@"available"]) {
            BOOL ok = spotlight_available();
            if (ok) (void)spotlight_index();
            give_text(ok ? @"1" : @"0");
            return 1;
        }
        if ([what hasPrefix:@"index "]) {
            NSString *seq = [what substringFromIndex:6];
            dispatch_async(g_queue, ^{
                @autoreleasepool {
                    if (!spotlight_available()) { send_reply([NSString stringWithFormat:@"index %@ err", seq]); return; }
                    NSData *raw = [data dataUsingEncoding:NSUTF8StringEncoding];
                    id parsed = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
                    if (![parsed isKindOfClass:NSArray.class]) { send_reply([NSString stringWithFormat:@"index %@ err", seq]); return; }
                    NSMutableArray<CSSearchableItem *> *items = [NSMutableArray array];
                    for (id one in (NSArray *)parsed) {
                        if (![one isKindOfClass:NSDictionary.class]) continue;
                        NSDictionary *m = (NSDictionary *)one;
                        NSString *ident = [m[@"id"] isKindOfClass:NSString.class] ? m[@"id"] : @"";
                        if (!ident.length) continue;
                        NSString *domain = [m[@"domain"] isKindOfClass:NSString.class] ? m[@"domain"] : @"";
                        NSString *title = [m[@"title"] isKindOfClass:NSString.class] ? m[@"title"] : @"";
                        NSString *desc = [m[@"desc"] isKindOfClass:NSString.class] ? m[@"desc"] : @"";
                        NSString *emoji = [m[@"emoji"] isKindOfClass:NSString.class] ? m[@"emoji"] : @"";
                        NSString *text = [m[@"text"] isKindOfClass:NSString.class] ? m[@"text"] : @"";
                        double edited = [m[@"edited"] isKindOfClass:NSNumber.class] ? [m[@"edited"] doubleValue] : 0.0;

                        CSSearchableItemAttributeSet *attr = [[CSSearchableItemAttributeSet alloc] initWithContentType:UTTypeText];
                        attr.title = title;
                        attr.displayName = title;
                        if (desc.length) attr.contentDescription = desc;
                        if (text.length) attr.textContent = text;
                        if (edited > 0.0) attr.contentModificationDate = [NSDate dateWithTimeIntervalSince1970:edited / 1000.0];
                        if (emoji.length) {
                            NSData *png = emoji_png(emoji);
                            if (png.length) attr.thumbnailData = png;
                        }
                        attr.userCreated = @YES;
                        CSSearchableItem *it = [[CSSearchableItem alloc] initWithUniqueIdentifier:ident domainIdentifier:domain.length ? domain : nil attributeSet:attr];
                        it.expirationDate = NSDate.distantFuture;
                        [items addObject:it];
                    }
                    if (!items.count) { send_reply([NSString stringWithFormat:@"index %@ ok", seq]); return; }
                    [spotlight_index() indexSearchableItems:items completionHandler:^(NSError *err) {
                        @autoreleasepool { send_reply([NSString stringWithFormat:@"index %@ %@", seq, err ? @"err" : @"ok"]); }
                    }];
                }
            });
            return 1;
        }
        if ([what hasPrefix:@"delete_ids "]) {
            NSString *seq = [what substringFromIndex:11];
            dispatch_async(g_queue, ^{
                @autoreleasepool {
                    if (!spotlight_available()) { send_reply([NSString stringWithFormat:@"delete_ids %@ ok", seq]); return; }
                    NSArray<NSString *> *ids = non_empty_lines(data);
                    if (!ids.count) { send_reply([NSString stringWithFormat:@"delete_ids %@ ok", seq]); return; }
                    [spotlight_index() deleteSearchableItemsWithIdentifiers:ids completionHandler:^(NSError *err) {
                        @autoreleasepool { send_reply([NSString stringWithFormat:@"delete_ids %@ %@", seq, err ? @"err" : @"ok"]); }
                    }];
                }
            });
            return 1;
        }
        if ([what hasPrefix:@"delete_domain "]) {
            NSString *seq = [what substringFromIndex:14];
            dispatch_async(g_queue, ^{
                @autoreleasepool {
                    if (!spotlight_available()) { send_reply([NSString stringWithFormat:@"delete_domain %@ ok", seq]); return; }
                    NSArray<NSString *> *domains = non_empty_lines(data);
                    if (!domains.count) { send_reply([NSString stringWithFormat:@"delete_domain %@ ok", seq]); return; }
                    [spotlight_index() deleteSearchableItemsWithDomainIdentifiers:domains completionHandler:^(NSError *err) {
                        @autoreleasepool { send_reply([NSString stringWithFormat:@"delete_domain %@ %@", seq, err ? @"err" : @"ok"]); }
                    }];
                }
            });
            return 1;
        }
        if ([what hasPrefix:@"clear_all "]) {
            NSString *seq = [what substringFromIndex:10];
            dispatch_async(g_queue, ^{
                @autoreleasepool {
                    if (!spotlight_available()) { send_reply([NSString stringWithFormat:@"clear_all %@ ok", seq]); return; }
                    [spotlight_index() deleteAllSearchableItemsWithCompletionHandler:^(NSError *err) {
                        @autoreleasepool { send_reply([NSString stringWithFormat:@"clear_all %@ %@", seq, err ? @"err" : @"ok"]); }
                    }];
                }
            });
            return 1;
        }
        return 0;
    }
}
