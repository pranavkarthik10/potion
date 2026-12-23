// The parts of the Mac that the toolkit does not cover: menus, pop-up menus, small dialogs, the
// clipboard and the system's light or dark setting. Everything runs on the main thread.
//
// Menu choices are queued and a byte is written to a pipe, which wakes the app's event loop.
#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <WebKit/WebKit.h>
#include <fcntl.h>
#include <sqlite3.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <stdint.h>
#include <unistd.h>

static int g_pipe[2] = {-1, -1};
static NSMutableArray<NSNumber *> *g_queue;
static NSData *g_result;
static int32_t g_picked;

static NSString *str(const uint8_t *p, uint64_t n) {
    if (!p || n == 0) return @"";
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

static void wake(void) {
    if (g_pipe[1] >= 0) (void)!write(g_pipe[1], "x", 1);
}

static void set_result(NSString *s) { g_result = [s dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]; }

static NSWindow *front(void) { return NSApp.keyWindow ?: NSApp.mainWindow ?: NSApp.windows.firstObject; }

@interface RNTarget : NSObject
@end
@implementation RNTarget
- (void)queued:(NSMenuItem *)item {
    [g_queue addObject:@(item.tag)];
    wake();
}
- (void)picked:(NSMenuItem *)item { g_picked = (int32_t)item.tag; }
- (void)about:(id)sender {
    (void)sender;
    [NSApp orderFrontStandardAboutPanel:nil];
}
- (void)observeValueForKeyPath:(NSString *)k ofObject:(id)o change:(NSDictionary *)c context:(void *)x {
    (void)k; (void)o; (void)c; (void)x;
    wake();
}
@end
static RNTarget *g_target;

// One line per entry: `id|flags|key|title|symbol`. `-` is a separator, `>title` opens a submenu and
// `<` closes it. Flags: `c` ticked, `d` disabled. Keys: modifiers from `c s o ^`, `:`, the character.
static void fill(NSMenu *root, NSArray<NSString *> *lines, SEL action) {
    NSMutableArray<NSMenu *> *stack = [NSMutableArray arrayWithObject:root];
    for (NSString *line in lines) {
        NSMenu *menu = stack.lastObject;
        if (line.length == 0) continue;
        if ([line isEqualToString:@"-"]) { [menu addItem:NSMenuItem.separatorItem]; continue; }
        if ([line isEqualToString:@"<"]) { if (stack.count > 1) [stack removeLastObject]; continue; }
        if ([line hasPrefix:@">"]) {
            NSString *title = [line substringFromIndex:1];
            NSMenuItem *item = [menu addItemWithTitle:title action:nil keyEquivalent:@""];
            item.submenu = [[NSMenu alloc] initWithTitle:title];
            item.submenu.autoenablesItems = NO;
            [stack addObject:item.submenu];
            continue;
        }
        NSArray<NSString *> *f = [line componentsSeparatedByString:@"|"];
        if (f.count < 5) continue;
        NSString *key = f[2];
        NSUInteger colon = [key rangeOfString:@":"].location;
        NSString *ch = colon == NSNotFound ? @"" : [key substringFromIndex:colon + 1];
        NSMenuItem *item = [menu addItemWithTitle:f[3] action:action keyEquivalent:ch];
        if (ch.length) {
            NSString *m = [key substringToIndex:colon];
            NSEventModifierFlags mask = 0;
            if ([m containsString:@"c"]) mask |= NSEventModifierFlagCommand;
            if ([m containsString:@"s"]) mask |= NSEventModifierFlagShift;
            if ([m containsString:@"o"]) mask |= NSEventModifierFlagOption;
            if ([m containsString:@"^"]) mask |= NSEventModifierFlagControl;
            item.keyEquivalentModifierMask = mask;
        }
        item.tag = f[0].integerValue;
        item.target = g_target;
        item.state = [f[1] containsString:@"c"] ? NSControlStateValueOn : NSControlStateValueOff;
        item.enabled = ![f[1] containsString:@"d"];
        if (f[4].length) item.image = [NSImage imageWithSystemSymbolName:f[4] accessibilityDescription:nil];
    }
}

// Adds the app's menus beside the toolkit's, and makes the Edit menu work with the mouse. The
// toolkit already sends Edit shortcuts to the focused view, so these only queue a command.
// Returns the pipe to watch, or -1.
int32_t rn_start(const uint8_t *spec, uint64_t len) {
    if (!NSApp || g_target) return g_pipe[0];
    if (pipe(g_pipe) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        fcntl(g_pipe[i], F_SETFL, O_NONBLOCK);
        fcntl(g_pipe[i], F_SETFD, FD_CLOEXEC);
    }
    g_queue = [NSMutableArray array];
    g_target = [RNTarget new];
    [NSApp addObserver:g_target forKeyPath:@"effectiveAppearance" options:0 context:NULL];

    NSMenu *bar = NSApp.mainMenu;
    NSMenu *app = bar.itemArray.firstObject.submenu;
    NSMenuItem *about = [app insertItemWithTitle:@"About Potion" action:@selector(about:) keyEquivalent:@"" atIndex:0];
    about.target = g_target;
    [app insertItem:NSMenuItem.separatorItem atIndex:1];

    NSMenu *made = [NSMenu new];
    fill(made, [str(spec, len) componentsSeparatedByString:@"\n"], @selector(queued:));
    for (NSMenuItem *top in made.itemArray.copy) {
        [made removeItem:top];
        NSInteger have = -1;
        for (NSInteger i = 1; i < bar.numberOfItems; i++)
            if ([[bar itemAtIndex:i].submenu.title isEqualToString:top.title]) have = i;
        if (have >= 0 && [top.title isEqualToString:@"Edit"]) {
            // Keep the toolkit's own Edit menu object, which it treats specially.
            NSMenu *edit = [bar itemAtIndex:have].submenu;
            [edit removeAllItems];
            edit.autoenablesItems = NO;
            for (NSMenuItem *it in top.submenu.itemArray.copy) { [top.submenu removeItem:it]; [edit addItem:it]; }
        } else if (have >= 0) {
            NSMenu *old = [bar itemAtIndex:have].submenu;
            NSInteger at = 0;
            for (NSMenuItem *it in top.submenu.itemArray.copy) { [top.submenu removeItem:it]; [old insertItem:it atIndex:at++]; }
        } else {
            BOOL file = [top.title isEqualToString:@"File"];
            NSInteger view = bar.numberOfItems;
            for (NSInteger i = 1; i < bar.numberOfItems; i++)
                if ([[bar itemAtIndex:i].submenu.title isEqualToString:@"View"]) view = i;
            [bar insertItem:top atIndex:file ? 1 : view];
        }
    }
    [NSApp activateIgnoringOtherApps:YES];
    return g_pipe[0];
}

// The next queued menu choice, or 0. Also empties the pipe.
int32_t rn_next(void) {
    char junk[64];
    while (g_pipe[0] >= 0 && read(g_pipe[0], junk, sizeof junk) > 0) {}
    if (g_queue.count == 0) return 0;
    int32_t id = g_queue.firstObject.intValue;
    [g_queue removeObjectAtIndex:0];
    return id;
}

int32_t rn_dark(void) {
    // Before there is an app to ask, the setting itself says.
    if (!NSApp) return [[NSUserDefaults.standardUserDefaults stringForKey:@"AppleInterfaceStyle"] isEqualToString:@"Dark"];
    NSAppearance *a = NSApp.effectiveAppearance;
    return [[a bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
        isEqualToString:NSAppearanceNameDarkAqua];
}

// A menu or dialog swallows the mouse-up that ends the click which opened it. Send one, so the view
// under the pointer does not believe the button is still down.
static void release_mouse(NSWindow *w) {
    NSPoint p = w.mouseLocationOutsideOfEventStream;
    for (int right = 0; right < 2; right++) {
        NSEvent *e = [NSEvent mouseEventWithType:right ? NSEventTypeRightMouseUp : NSEventTypeLeftMouseUp location:p
            modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:w.windowNumber
            context:nil eventNumber:0 clickCount:1 pressure:0];
        if (e) [NSApp postEvent:e atStart:NO];
    }
}

// Shows a menu at a point measured from the window's top left. Returns the chosen id, or 0.
int32_t rn_menu(const uint8_t *spec, uint64_t len, float x, float y) {
    NSWindow *w = front();
    if (!w) return 0;
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    fill(menu, [str(spec, len) componentsSeparatedByString:@"\n"], @selector(picked:));
    g_picked = 0;
    NSView *v = w.contentView;
    NSPoint at = NSMakePoint(x, v.isFlipped ? y : v.bounds.size.height - y);
    [menu popUpMenuPositioningItem:nil atLocation:at inView:v];
    release_mouse(w);
    return g_picked;
}

static NSModalResponse run(NSAlert *a) {
    NSWindow *w = front();
    NSModalResponse r = [a runModal];
    if (w) { [w makeKeyAndOrderFront:nil]; release_mouse(w); }
    return r;
}

// Asks for one line of text. Returns 1 when accepted; read it with rn_result.
int32_t rn_ask(const uint8_t *t, uint64_t tn, const uint8_t *n, uint64_t nn, const uint8_t *v, uint64_t vn, const uint8_t *o, uint64_t on) {
    NSAlert *a = [NSAlert new];
    a.messageText = str(t, tn);
    a.informativeText = str(n, nn);
    [a addButtonWithTitle:str(o, on)];
    [a addButtonWithTitle:@"Cancel"];
    NSTextField *f = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
    f.stringValue = str(v, vn);
    a.accessoryView = f;
    a.window.initialFirstResponder = f;
    if (run(a) != NSAlertFirstButtonReturn) return 0;
    set_result(f.stringValue);
    return 1;
}

int32_t rn_confirm(const uint8_t *t, uint64_t tn, const uint8_t *n, uint64_t nn, const uint8_t *o, uint64_t on) {
    NSAlert *a = [NSAlert new];
    a.messageText = str(t, tn);
    a.informativeText = str(n, nn);
    NSButton *ok = [a addButtonWithTitle:str(o, on)];
    ok.hasDestructiveAction = YES;
    [a addButtonWithTitle:@"Cancel"];
    return run(a) == NSAlertFirstButtonReturn;
}

// Picks a date. Returns 1 when chosen (`2026-12-22` in rn_result), 2 to clear it, 0 to leave it.
int32_t rn_date(const uint8_t *v, uint64_t vn) {
    NSDateFormatter *iso = [NSDateFormatter new];
    iso.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    iso.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    iso.dateFormat = @"yyyy-MM-dd";
    NSAlert *a = [NSAlert new];
    a.messageText = @"Choose a Date";
    [a addButtonWithTitle:@"Set Date"];
    [a addButtonWithTitle:@"Cancel"];
    [a addButtonWithTitle:@"Clear"];
    NSDatePicker *p = [NSDatePicker new];
    p.datePickerStyle = NSDatePickerStyleClockAndCalendar;
    p.datePickerElements = NSDatePickerElementFlagYearMonthDay;
    p.dateValue = [iso dateFromString:str(v, vn)] ?: NSDate.date;
    [p sizeToFit];
    a.accessoryView = p;
    NSModalResponse r = run(a);
    if (r == NSAlertThirdButtonReturn) return 2;
    if (r != NSAlertFirstButtonReturn) return 0;
    set_result([iso stringFromDate:p.dateValue]);
    return 1;
}

int32_t rn_save_to(const uint8_t *name, uint64_t n) {
    NSSavePanel *p = [NSSavePanel savePanel];
    p.nameFieldStringValue = str(name, n);
    p.canCreateDirectories = YES;
    NSWindow *w = front();
    NSModalResponse r = [p runModal];
    if (w) { [w makeKeyAndOrderFront:nil]; release_mouse(w); }
    if (r != NSModalResponseOK || !p.URL.path) return 0;
    set_result(p.URL.path);
    return 1;
}

uint64_t rn_result(uint8_t *out, uint64_t cap) {
    uint64_t n = g_result.length;
    if (out && n <= cap) [g_result getBytes:out length:n];
    return n;
}

// Web and mail links only, so a note cannot start a program or open a file.
int32_t rn_open_url(const uint8_t *p, uint64_t n) {
    NSURL *u = [NSURL URLWithString:str(p, n)];
    NSString *s = u.scheme.lowercaseString;
    if (![@[@"http", @"https", @"mailto"] containsObject:s ?: @""]) return 0;
    return [NSWorkspace.sharedWorkspace openURL:u];
}

void rn_reveal(const uint8_t *p, uint64_t n) {
    NSURL *u = [NSURL fileURLWithPath:str(p, n)];
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[u]];
}

int32_t rn_copy(const uint8_t *p, uint64_t n) {
    NSPasteboard *b = NSPasteboard.generalPasteboard;
    [b clearContents];
    return [b setString:str(p, n) forType:NSPasteboardTypeString];
}

int32_t rn_paste(void) {
    NSString *s = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
    if (!s) return 0;
    set_result(s);
    return 1;
}

void rn_beep(void) { NSBeep(); }

// Dragging and double-clicking the empty part of the toolbar, as on any Mac window.
void rn_title_bar(int32_t clicks) {
    NSWindow *w = front();
    if (!w) return;
    if (clicks >= 2) {
        NSString *does = [NSUserDefaults.standardUserDefaults stringForKey:@"AppleActionOnDoubleClick"];
        if ([does isEqualToString:@"Minimize"]) [w performMiniaturize:nil];
        else if (![does isEqualToString:@"None"]) [w performZoom:nil];
        return;
    }
    NSEvent *e = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:w.mouseLocationOutsideOfEventStream
        modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:w.windowNumber
        context:nil eventNumber:0 clickCount:1 pressure:1];
    if (e) [w performWindowDragWithEvent:e];
    release_mouse(w);
}

// With POTION_TRACE set, prints how long after the program started it got here.
void rn_trace(const uint8_t *label, uint64_t n) {
    static int on = -1;
    static double born = 0;
    if (on < 0) {
        on = getenv("POTION_TRACE") != NULL;
        struct kinfo_proc me;
        size_t size = sizeof me;
        int name[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
        if (sysctl(name, 4, &me, &size, NULL, 0) == 0) born = me.kp_proc.p_starttime.tv_sec + me.kp_proc.p_starttime.tv_usec / 1e6;
    }
    if (!on) return;
    struct timeval now;
    gettimeofday(&now, NULL);
    fprintf(stderr, "%9.2f ms  %.*s\n", (now.tv_sec + now.tv_usec / 1e6 - born) * 1000, (int)n, label);
}

// Runs one query on a database it can only read, and leaves the first column of every row, one a
// line, as the result. Returns 1, or 0 when there is no such file, or -1 with the reason.
static int32_t run_sql(NSString *file, NSString *query, NSData **got);

int32_t rn_sql(const uint8_t *path, uint64_t pn, const uint8_t *query, uint64_t qn) {
    NSString *file = str(path, pn);
    NSData *got = nil;
    int32_t rc = run_sql(file, str(query, qn), &got);
    if (got) g_result = got;
    return rc;
}

static int32_t run_sql(NSString *file, NSString *query, NSData **got) {
    if (![NSFileManager.defaultManager fileExistsAtPath:file]) return 0;
    sqlite3 *db = NULL;
    sqlite3_stmt *st = NULL;
    NSMutableData *out = [NSMutableData data];
    int rc = sqlite3_open_v2(file.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, NULL);
    if (rc == SQLITE_OK) {
        // Notion may be writing.
        sqlite3_busy_timeout(db, 3000);
        rc = sqlite3_prepare_v2(db, query.UTF8String, -1, &st, NULL);
    }
    if (rc == SQLITE_OK) {
        while ((rc = sqlite3_step(st)) == SQLITE_ROW) {
            const void *text = sqlite3_column_text(st, 0);
            if (!text) continue;
            [out appendBytes:text length:(NSUInteger)sqlite3_column_bytes(st, 0)];
            [out appendBytes:"\n" length:1];
        }
    }
    *got = rc == SQLITE_DONE ? out : [@(db ? sqlite3_errmsg(db) : "out of memory") dataUsingEncoding:NSUTF8StringEncoding];
    sqlite3_finalize(st);
    sqlite3_close(db);
    return rc == SQLITE_DONE ? 1 : -1;
}

// ---- Notion
// Potion signs in to Notion in a window of its own and keeps its own session, in this app's web
// data. It never looks at the Notion app's login. Requests go to Notion's servers and nowhere else.
@interface RNNotion : NSObject <WKHTTPCookieStoreObserver, WKUIDelegate, NSWindowDelegate>
@property(strong) NSWindow *window;
@property(strong) WKWebView *web;
@property(strong) NSArray<NSHTTPCookie *> *cookies;
@property(strong) NSURLSession *session;
@property(strong) NSMutableArray<NSString *> *replies;
@property(copy) NSString *host;
@property(copy) NSString *user;
@end
static RNNotion *g_notion;

@implementation RNNotion
static BOOL notion_host(NSString *h) {
    if ([h hasPrefix:@"."]) h = [h substringFromIndex:1];
    for (NSString *d in @[ @"notion.so", @"notion.com" ])
        if ([h isEqualToString:d] || [h hasSuffix:[@"." stringByAppendingString:d]]) return YES;
    return NO;
}
- (instancetype)init {
    if ((self = [super init])) {
        _replies = [NSMutableArray array];
        NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        c.HTTPShouldSetCookies = NO;
        c.timeoutIntervalForRequest = 30;
        _session = [NSURLSession sessionWithConfiguration:c];
        [WKWebsiteDataStore.defaultDataStore.httpCookieStore addObserver:self];
        [self refresh];
    }
    return self;
}
- (void)refresh {
    [WKWebsiteDataStore.defaultDataStore.httpCookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *all) {
        NSHTTPCookie *token = nil;
        NSMutableArray *mine = [NSMutableArray array];
        for (NSHTTPCookie *k in all) {
            if (!notion_host(k.domain)) continue;
            [mine addObject:k];
            if ([k.name isEqualToString:@"token_v2"]) token = k;
        }
        BOOL was = self.host != nil;
        self.cookies = mine;
        self.host = !token ? nil : [token.domain hasSuffix:@"notion.com"] ? @"app.notion.com" : @"www.notion.so";
        self.user = nil;
        for (NSHTTPCookie *k in mine) if ([k.name isEqualToString:@"notion_user_id"]) self.user = k.value;
        if (self.host && self.window) [self.window close];
        if (was != (self.host != nil)) wake();
    }];
}
- (void)cookiesDidChangeInCookieStore:(WKHTTPCookieStore *)store { (void)store; [self refresh]; }
- (void)windowWillClose:(NSNotification *)n { (void)n; self.window = nil; self.web = nil; }
// "Continue with …" buttons open a second window; keep them in this one.
- (WKWebView *)webView:(WKWebView *)w createWebViewWithConfiguration:(WKWebViewConfiguration *)c forNavigationAction:(WKNavigationAction *)a windowFeatures:(WKWindowFeatures *)f {
    (void)c; (void)f;
    [w loadRequest:a.request];
    return nil;
}
- (void)open {
    if (self.window) { [self.window makeKeyAndOrderFront:nil]; return; }
    self.web = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 520, 680) configuration:[WKWebViewConfiguration new]];
    self.web.UIDelegate = self;
    self.window = [[NSWindow alloc] initWithContentRect:self.web.frame styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
    self.window.releasedWhenClosed = NO;
    self.window.title = @"Sign In to Notion";
    self.window.contentView = self.web;
    self.window.delegate = self;
    [self.web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"https://www.notion.so/login"]]];
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
}
- (void)post:(NSString *)name body:(NSData *)body tag:(NSString *)tag {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://%@/api/v3/%@", self.host, name]]];
    r.HTTPMethod = @"POST";
    r.HTTPBody = body;
    NSMutableArray *send = [NSMutableArray array];
    for (NSHTTPCookie *k in self.cookies) {
        NSString *d = [k.domain hasPrefix:@"."] ? [k.domain substringFromIndex:1] : k.domain;
        if ([self.host isEqualToString:d] || [self.host hasSuffix:[@"." stringByAppendingString:d]]) [send addObject:k];
    }
    r.allHTTPHeaderFields = [NSHTTPCookie requestHeaderFieldsWithCookies:send];
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (self.user) [r setValue:self.user forHTTPHeaderField:@"x-notion-active-user-header"];
    // Copying is done where the workspace is kept, which has to be named outside the body.
    if ([name isEqualToString:@"duplicateSubtree"]) {
        id source = [[NSJSONSerialization JSONObjectWithData:body options:0 error:nil] valueForKeyPath:@"request.source.spaceId"];
        if ([source isKindOfClass:NSString.class]) [r setValue:source forHTTPHeaderField:@"x-notion-space-id"];
    }
    [[self.session dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        NSString *text = err ? err.localizedDescription : ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"");
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.replies addObject:[NSString stringWithFormat:@"%@ %ld\n%@", tag, (long)code, text]];
            wake();
        });
    }] resume];
}
@end

// For live.m: the session as headers for a host, and a way to hand the app an answer.
NSString *rn_notion_host(void) { return g_notion.host; }
NSString *rn_notion_cookie(NSString *host) {
    NSMutableArray *send = [NSMutableArray array];
    for (NSHTTPCookie *k in g_notion.cookies) {
        NSString *d = [k.domain hasPrefix:@"."] ? [k.domain substringFromIndex:1] : k.domain;
        if ([host isEqualToString:d] || [host hasSuffix:[@"." stringByAppendingString:d]]) [send addObject:k];
    }
    return [NSHTTPCookie requestHeaderFieldsWithCookies:send][@"Cookie"];
}
void rn_notion_tell(NSString *text) { [g_notion.replies addObject:text]; wake(); }

// Whether there is a session: 1 or 0. The first call starts looking for one.
int32_t rn_notion_ready(void) {
    if (!g_notion) g_notion = [RNNotion new];
    return g_notion.host != nil;
}
void rn_notion_sign_in(void) {
    (void)rn_notion_ready();
    [g_notion open];
}
void rn_notion_sign_out(void) {
    (void)rn_notion_ready();
    WKHTTPCookieStore *store = WKWebsiteDataStore.defaultDataStore.httpCookieStore;
    for (NSHTTPCookie *k in g_notion.cookies) [store deleteCookie:k completionHandler:nil];
}
// Sends a request to one of Notion's own endpoints. The answer comes back through rn_notion_reply.
int32_t rn_notion_post(const uint8_t *n, uint64_t nn, const uint8_t *b, uint64_t bn, const uint8_t *t, uint64_t tn) {
    if (!rn_notion_ready()) return 0;
    [g_notion post:str(n, nn) body:[NSData dataWithBytes:b length:bn] tag:str(t, tn)];
    return 1;
}
// Takes the next answer, as `tag status`, a new line, and the body.
int32_t rn_notion_reply(void) {
    if (!g_notion.replies.count) return 0;
    set_result(g_notion.replies.firstObject);
    [g_notion.replies removeObjectAtIndex:0];
    return 1;
}

// ---- pictures

// Each finished picture: its key, size and pixels.
static NSMutableArray<NSDictionary *> *g_pics;

static NSData *pixels_of(CGImageRef image, CGFloat max, CGFloat crop, CGFloat at, int *w, int *h) {
    CGFloat iw = CGImageGetWidth(image), ih = CGImageGetHeight(image);
    if (iw < 1 || ih < 1) return nil;
    CGImageRef part = NULL;
    // A cover shows only a band of its picture.
    if (crop > 0 && ih > iw * crop) {
        CGFloat ch = iw * crop;
        part = CGImageCreateWithImageInRect(image, CGRectMake(0, (ih - ch) * at, iw, ch));
        if (part) { image = part; ih = ch; }
    }
    CGFloat k = MIN(1.0, max / MAX(iw, ih));
    *w = MAX(1, (int)round(iw * k));
    *h = MAX(1, (int)round(ih * k));
    NSMutableData *d = [NSMutableData dataWithLength:(NSUInteger)*w * *h * 4];
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(d.mutableBytes, *w, *h, 8, *w * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (c) {
        CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
        CGContextDrawImage(c, CGRectMake(0, 0, *w, *h), image);
        CGContextRelease(c);
        // The toolkit wants colour that is not yet multiplied by how solid it is.
        uint8_t *p = d.mutableBytes;
        for (NSUInteger i = 0; i < d.length; i += 4) {
            uint8_t a = p[i + 3];
            if (a == 0 || a == 255) continue;
            for (int j = 0; j < 3; j++) p[i + j] = (uint8_t)MIN(255, p[i + j] * 255 / a);
        }
    }
    if (part) CGImageRelease(part);
    return c ? d : nil;
}

@interface RNRedirect : NSObject <NSURLSessionTaskDelegate>
@end
@implementation RNRedirect
// Notion passes file requests on to storage elsewhere, which must not see its cookies.
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)r newRequest:(NSURLRequest *)q completionHandler:(void (^)(NSURLRequest *))done {
    (void)s; (void)t; (void)r;
    NSMutableURLRequest *n = q.mutableCopy;
    if (!notion_host(n.URL.host)) [n setValue:nil forHTTPHeaderField:@"Cookie"];
    done(n);
}
@end

// Fetches a picture. An address starting with / is Notion's own. `crop` is height over width, or 0.
void rn_pic(const uint8_t *u, uint64_t un, const uint8_t *k, uint64_t kn, float max, float crop, float at) {
    static NSURLSession *session;
    static RNRedirect *redirect;
    if (!session) {
        NSURLSessionConfiguration *c = NSURLSessionConfiguration.defaultSessionConfiguration;
        c.HTTPShouldSetCookies = NO;
        c.HTTPCookieStorage = nil;
        c.timeoutIntervalForRequest = 30;
        session = [NSURLSession sessionWithConfiguration:c];
        redirect = [RNRedirect new];
        g_pics = [NSMutableArray array];
    }
    NSString *where = str(u, un), *key = str(k, kn);
    BOOL own = [where hasPrefix:@"/"];
    if (own) {
        if (!rn_notion_ready()) return;
        where = [NSString stringWithFormat:@"https://%@%@", g_notion.host, where];
    }
    NSURL *url = [NSURL URLWithString:where];
    if (![url.scheme isEqualToString:@"https"]) return;
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
    if (own) {
        NSMutableArray *send = [NSMutableArray array];
        for (NSHTTPCookie *c in g_notion.cookies) {
            NSString *d = [c.domain hasPrefix:@"."] ? [c.domain substringFromIndex:1] : c.domain;
            if ([g_notion.host isEqualToString:d] || [g_notion.host hasSuffix:[@"." stringByAppendingString:d]]) [send addObject:c];
        }
        [r setValue:[NSHTTPCookie requestHeaderFieldsWithCookies:send][@"Cookie"] forHTTPHeaderField:@"Cookie"];
    }
    NSURLSessionDataTask *task = [session dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        if (err || code != 200 || !data.length) return;
        int w = 0, h = 0;
        NSData *px = nil;
        CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (src) {
            NSDictionary *o = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES, (id)kCGImageSourceCreateThumbnailWithTransform: @YES, (id)kCGImageSourceThumbnailMaxPixelSize: @(crop > 0 ? 2400 : max)};
            CGImageRef image = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)o);
            if (image) { px = pixels_of(image, max, crop, at, &w, &h); CGImageRelease(image); }
            CFRelease(src);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            NSData *got = px;
            int gw = w, gh = h;
            if (!got) {
                // Notion's own icons are SVG, which only NSImage reads.
                NSImage *im = [[NSImage alloc] initWithData:data];
                NSRect box = NSMakeRect(0, 0, max, max);
                CGImageRef image = [im CGImageForProposedRect:&box context:nil hints:nil];
                if (image) got = pixels_of(image, max, crop, at, &gw, &gh);
            }
            if (!got) return;
            [g_pics addObject:@{@"key": key, @"w": @(gw), @"h": @(gh), @"px": got}];
            wake();
        });
    }];
    task.delegate = redirect;
    [task resume];
}
// Describes the next finished picture as `width height key`. Its pixels come from rn_pic_take.
int32_t rn_pic_next(void) {
    if (!g_pics.count) return 0;
    NSDictionary *p = g_pics.firstObject;
    set_result([NSString stringWithFormat:@"%@ %@ %@", p[@"w"], p[@"h"], p[@"key"]]);
    return 1;
}
int32_t rn_pic_take(void) {
    if (!g_pics.count) return 0;
    g_result = g_pics.firstObject[@"px"];
    [g_pics removeObjectAtIndex:0];
    return 1;
}
