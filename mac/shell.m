// The parts of the Mac that the toolkit does not cover: menus, pop-up menus, small dialogs, the
// clipboard and the system's light or dark setting. Everything runs on the main thread.
//
// Menu choices are queued and a byte is written to a pipe, which wakes the app's event loop.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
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
static int32_t g_look;
static id g_listener;

static NSString *str(const uint8_t *p, uint64_t n) {
    if (!p || n == 0) return @"";
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// Runs a block on the main thread. The toolkit runs the event loop itself and never empties that thread's pool
// of temporary objects, so blocks here, and every function Blood calls, have a pool of their own.
static void on_main(dispatch_block_t work) { dispatch_async(dispatch_get_main_queue(), ^{ @autoreleasepool { work(); } }); }

static void wake(void) {
    if (g_pipe[1] >= 0) (void)!write(g_pipe[1], "x", 1);
}

// For copy.m.
void rn_wake(void) { wake(); }
void rn_give(NSData *d) { g_result = d; }
uint64_t rn_copy_gen(void);
NSData *rn_copy_pic(NSString *url);
void rn_copy_keep(NSString *url, NSData *data, uint64_t gen);
BOOL rn_copy_has(NSString *url);

static void set_result(NSString *s) { g_result = [s dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]; }

BOOL rn_capture_is(NSWindow *w);
void rn_capture_rest(BOOL on);

// The window menus and dialogs belong to, which is never the quick capture panel.
static NSWindow *front(void) {
    if (NSApp.keyWindow && !rn_capture_is(NSApp.keyWindow)) return NSApp.keyWindow;
    if (NSApp.mainWindow) return NSApp.mainWindow;
    for (NSWindow *w in NSApp.windows) if (!rn_capture_is(w)) return w;
    return nil;
}

@interface RNTarget : NSObject
@end
@implementation RNTarget
- (void)queued:(NSMenuItem *)item {
    @autoreleasepool {
        [g_queue addObject:@(item.tag)];
        wake();
    }
}
- (void)picked:(NSMenuItem *)item { g_picked = (int32_t)item.tag; }
- (void)about:(id)sender {
    @autoreleasepool {
        (void)sender;
        NSString *ver = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
        if (!ver.length) ver = @"dev";
        NSString *build = NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"];
        NSString *shownBuild = (build.length && ![build isEqualToString:ver]) ? build : @"";
        [NSApp orderFrontStandardAboutPanelWithOptions:@{
            NSAboutPanelOptionApplicationVersion: ver,
            NSAboutPanelOptionVersion: shownBuild,
        }];
    }
}
- (void)observeValueForKeyPath:(NSString *)k ofObject:(id)o change:(NSDictionary *)c context:(void *)x {
    @autoreleasepool {
        (void)k; (void)o; (void)c; (void)x;
        wake();
    }
}
@end
static RNTarget *g_target;
int32_t rn_notion_ready(void);
void rn_notion_tell(NSString *text);
static void put_look(void);

// A letter in one of Notion's colours, or on one.
static NSImage *ink_sample(NSString *name) {
    BOOL behind = [name hasSuffix:@"_background"];
    NSString *hue = behind ? [name substringToIndex:name.length - 11] : name;
    NSDictionary *inks = @{@"gray": @0x9b9a97, @"brown": @0xa27763, @"orange": @0xd9730d, @"yellow": @0xcb912f, @"teal": @0x448361, @"blue": @0x337ea9, @"purple": @0x9065b0, @"pink": @0xc14c8a, @"red": @0xd44c47};
    unsigned rgb = [inks[hue] unsignedIntValue];
    NSColor *c = inks[hue] ? [NSColor colorWithSRGBRed:(rgb >> 16) / 255.0 green:((rgb >> 8) & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1] : NSColor.labelColor;
    return [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect r) {
        NSBezierPath *box = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 0.5, 0.5) xRadius:4 yRadius:4];
        if (behind) { [[c colorWithAlphaComponent:0.3] setFill]; [box fill]; }
        [[NSColor.labelColor colorWithAlphaComponent:0.2] setStroke];
        [box stroke];
        NSDictionary *how = @{NSFontAttributeName: [NSFont systemFontOfSize:12 weight:NSFontWeightMedium], NSForegroundColorAttributeName: behind ? NSColor.labelColor : c};
        NSSize n = [@"A" sizeWithAttributes:how];
        [@"A" drawAtPoint:NSMakePoint((18 - n.width) / 2, (18 - n.height) / 2) withAttributes:how];
        return YES;
    }];
}

static void give_key(NSMenuItem *item, NSString *key) {
    NSUInteger colon = [key rangeOfString:@":"].location;
    NSString *ch = colon == NSNotFound ? @"" : [key substringFromIndex:colon + 1];
    NSString *m = ch.length ? [key substringToIndex:colon] : @"";
    NSEventModifierFlags mask = 0;
    if ([m containsString:@"c"]) mask |= NSEventModifierFlagCommand;
    if ([m containsString:@"s"]) mask |= NSEventModifierFlagShift;
    if ([m containsString:@"o"]) mask |= NSEventModifierFlagOption;
    if ([m containsString:@"^"]) mask |= NSEventModifierFlagControl;
    item.keyEquivalent = ch;
    if (ch.length) item.keyEquivalentModifierMask = mask;
}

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
        NSMenuItem *item = [menu addItemWithTitle:f[3] action:action keyEquivalent:@""];
        give_key(item, f[2]);
        item.tag = f[0].integerValue;
        item.target = g_target;
        item.state = [f[1] containsString:@"c"] ? NSControlStateValueOn : NSControlStateValueOff;
        item.enabled = ![f[1] containsString:@"d"];
        if ([f[4] hasPrefix:@"ink:"]) item.image = ink_sample([f[4] substringFromIndex:4]);
        else if (f[4].length) item.image = [NSImage imageWithSystemSymbolName:f[4] accessibilityDescription:nil];
    }
}

// Gives every view that is drawn by the graphics card a new layer of the same kind, with nothing in it. The old
// ones are put in `kept`.
static void drop_surfaces(NSView *v, NSMutableArray *kept) {
    if ([v.layer isKindOfClass:CAMetalLayer.class]) {
        CAMetalLayer *old = (CAMetalLayer *)v.layer, *m = [CAMetalLayer layer];
        m.device = old.device;
        m.pixelFormat = old.pixelFormat;
        [kept addObject:old];
        v.layer = m;
    }
    for (NSView *x in v.subviews.copy) drop_surfaces(x, kept);
}

// A window that closes leaves the keyboard to nobody, so the one furthest in front of those left takes it.
// Moving a window wakes the loop so its new position is remembered without polling.
static void hand_over_keys(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidResignKeyNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        (void)n;
        dispatch_async(dispatch_get_main_queue(), ^{ @autoreleasepool {
            if (!NSApp.active || NSApp.keyWindow || NSApp.modalWindow) return;
            for (NSWindow *w in NSApp.orderedWindows)
                if (w.visible && w.canBecomeMainWindow && !rn_capture_is(w)) { [w makeKeyAndOrderFront:nil]; return; }
        } });
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidMoveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        @autoreleasepool {
            if (!rn_capture_is(n.object)) wake();
        }
    }];
}

// Adds the app's menus beside the toolkit's, and makes the Edit menu work with the mouse. The
// toolkit already sends Edit shortcuts to the focused view, so these only queue a command.
// Returns the pipe to watch, or -1.
int32_t rn_start(const uint8_t *spec, uint64_t len) {
    @autoreleasepool {
        if (!NSApp || g_target) return g_pipe[0];
        if (pipe(g_pipe) != 0) return -1;
        for (int i = 0; i < 2; i++) {
            fcntl(g_pipe[i], F_SETFL, O_NONBLOCK);
            fcntl(g_pipe[i], F_SETFD, FD_CLOEXEC);
        }
        g_queue = [NSMutableArray array];
        g_target = [RNTarget new];
        put_look();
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
            if ([top.title isEqualToString:@"Potion"]) {
                // What belongs in the app's own menu goes under "About".
                NSInteger at = 2;
                for (NSMenuItem *it in top.submenu.itemArray.copy) { [top.submenu removeItem:it]; [app insertItem:it atIndex:at++]; }
                [app insertItem:NSMenuItem.separatorItem atIndex:at];
                continue;
            }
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
        // The File menu has both ways to close, so the toolkit's own is one too many.
        for (NSMenuItem *it in NSApp.windowsMenu.itemArray.copy) if (it.action == @selector(performClose:)) [it.menu removeItem:it];
        hand_over_keys();
        [NSApp activateIgnoringOtherApps:YES];
        return g_pipe[0];
    }
}

// The next queued menu choice, or 0. Also empties the pipe.
int32_t rn_next(void) {
    @autoreleasepool {
        char junk[64];
        while (g_pipe[0] >= 0 && read(g_pipe[0], junk, sizeof junk) > 0) {}
        if (g_queue.count == 0) return 0;
        int32_t id = g_queue.firstObject.intValue;
        [g_queue removeObjectAtIndex:0];
        return id;
    }
}

// Finds a command wherever it is in the menus.
static void rekey(NSMenu *menu, NSDictionary<NSNumber *, NSString *> *keys) {
    for (NSMenuItem *it in menu.itemArray) {
        if (it.submenu) rekey(it.submenu, keys);
        else if (it.target == g_target && keys[@(it.tag)]) give_key(it, keys[@(it.tag)]);
    }
}

// Changes the keys of the menu bar to those in `spec`, which is written as for rn_start.
void rn_keys(const uint8_t *spec, uint64_t len) {
    @autoreleasepool {
        NSMutableDictionary *keys = [NSMutableDictionary dictionary];
        for (NSString *line in [str(spec, len) componentsSeparatedByString:@"\n"]) {
            NSArray<NSString *> *f = [line componentsSeparatedByString:@"|"];
            if (f.count >= 5) keys[@(f[0].integerValue)] = f[2];
        }
        // One command's old key can be another's new one, so all are let go first.
        NSMutableDictionary *none = [NSMutableDictionary dictionary];
        for (NSNumber *k in keys) none[k] = @"";
        rekey(NSApp.mainMenu, none);
        rekey(NSApp.mainMenu, keys);
    }
}

// While on, the next key pressed is told as `around key` and does nothing else.
void rn_listen(int32_t on) {
    @autoreleasepool {
        if (g_listener) { [NSEvent removeMonitor:g_listener]; g_listener = nil; }
        rn_capture_rest(on != 0);
        if (!on) return;
        (void)rn_notion_ready();
        g_listener = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
            @autoreleasepool {
                if (e.isARepeat) return nil;
                NSEventModifierFlags m = e.modifierFlags;
                NSString *ch = [e charactersByApplyingModifiers:0].lowercaseString ?: @"";
                // Keyboards in other scripts have the plain letters behind ⌘.
                if (ch.length && [ch characterAtIndex:0] > 126 && [ch characterAtIndex:0] < 0xF700)
                    ch = [e charactersByApplyingModifiers:NSEventModifierFlagCommand].lowercaseString ?: ch;
                NSString *mods = [NSString stringWithFormat:@"%@%@%@%@", m & NSEventModifierFlagCommand ? @"c" : @"", m & NSEventModifierFlagShift ? @"s" : @"",
                    m & NSEventModifierFlagOption ? @"o" : @"", m & NSEventModifierFlagControl ? @"^" : @""];
                rn_notion_tell([NSString stringWithFormat:@"around key 200\n%@:%@", mods, ch]);
                return nil;
            }
        }];
    }
}

// Light, dark, or as the Mac is.
static void put_look(void) {
    if (!NSApp) return;
    NSApp.appearance = g_look == 1 ? [NSAppearance appearanceNamed:NSAppearanceNameAqua] : g_look == 2 ? [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua] : nil;
}
void rn_look(int32_t how) { @autoreleasepool { g_look = how; put_look(); } }

int32_t rn_dark(void) {
    @autoreleasepool {
        if (g_look) return g_look == 2;
        // Before there is an app to ask, the setting itself says.
        if (!NSApp) return [[NSUserDefaults.standardUserDefaults stringForKey:@"AppleInterfaceStyle"] isEqualToString:@"Dark"];
        NSAppearance *a = NSApp.effectiveAppearance;
        return [[a bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
            isEqualToString:NSAppearanceNameDarkAqua];
    }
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
    @autoreleasepool {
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
}

static NSModalResponse run(NSAlert *a) {
    NSWindow *w = front();
    NSModalResponse r = [a runModal];
    if (w) { [w makeKeyAndOrderFront:nil]; release_mouse(w); }
    return r;
}

int32_t rn_zone(void) { @autoreleasepool { set_result(NSTimeZone.localTimeZone.name); return 1; } }

// Asks for one line of text. Returns 1 when accepted; read it with rn_result.
int32_t rn_ask(const uint8_t *t, uint64_t tn, const uint8_t *n, uint64_t nn, const uint8_t *v, uint64_t vn, const uint8_t *o, uint64_t on) {
    @autoreleasepool {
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
}

int32_t rn_confirm(const uint8_t *t, uint64_t tn, const uint8_t *n, uint64_t nn, const uint8_t *o, uint64_t on) {
    @autoreleasepool {
        NSAlert *a = [NSAlert new];
        a.messageText = str(t, tn);
        a.informativeText = str(n, nn);
        NSButton *ok = [a addButtonWithTitle:str(o, on)];
        ok.hasDestructiveAction = YES;
        [a addButtonWithTitle:@"Cancel"];
        return run(a) == NSAlertFirstButtonReturn;
    }
}

// Picks a date. Returns 1 when chosen (`2026-12-22` in rn_result), 2 to clear it, 0 to leave it.
int32_t rn_date(const uint8_t *v, uint64_t vn) {
    @autoreleasepool {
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
}

int32_t rn_save_to(const uint8_t *name, uint64_t n) {
    @autoreleasepool {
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
}

uint64_t rn_result(uint8_t *out, uint64_t cap) {
    @autoreleasepool {
        uint64_t n = g_result.length;
        if (out && n <= cap && (cap > 0 || n == 0)) {
            if (n > 0) [g_result getBytes:out length:n];
            g_result = nil;
        }
        return n;
    }
}

// Web and mail links only, so a note cannot start a program or open a file.
int32_t rn_open_url(const uint8_t *p, uint64_t n) {
    @autoreleasepool {
        NSURL *u = [NSURL URLWithString:str(p, n)];
        NSString *s = u.scheme.lowercaseString;
        if (![@[@"http", @"https", @"mailto"] containsObject:s ?: @""]) return 0;
        return [NSWorkspace.sharedWorkspace openURL:u];
    }
}

void rn_reveal(const uint8_t *p, uint64_t n) {
    @autoreleasepool {
        NSURL *u = [NSURL fileURLWithPath:str(p, n)];
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[u]];
    }
}

int32_t rn_copy(const uint8_t *p, uint64_t n) {
    @autoreleasepool {
        NSPasteboard *b = NSPasteboard.generalPasteboard;
        [b clearContents];
        return [b setString:str(p, n) forType:NSPasteboardTypeString];
    }
}

int32_t rn_paste(void) {
    @autoreleasepool {
        NSString *s = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
        if (!s) return 0;
        set_result(s);
        return 1;
    }
}

void rn_beep(void) { NSBeep(); }

// Dragging and double-clicking the empty part of the toolbar, as on any Mac window.
void rn_title_bar(int32_t clicks) {
    @autoreleasepool {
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
}

// With POTION_TRACE set, prints how long after the program started it got here.
void rn_trace(const uint8_t *label, uint64_t n) {
    @autoreleasepool {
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
}

// Runs one query on a database it can only read, and leaves the first column of every row, one a
// line, as the result. Returns 1, or 0 when there is no such file, or -1 with the reason.
static int32_t run_sql(NSString *file, NSString *query, NSData **got);

// Watches a read-only database file so the loop wakes immediately when it changes instead of polling.
static NSString *g_db_path;
static dispatch_source_t g_db_watch;
static BOOL g_db_told;

// Notion can write many times a second, and each look reads the whole file, so the writes of a while are one.
static void db_wrote(void) {
    if (g_db_told) return;
    g_db_told = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ g_db_told = NO; wake(); });
}

static void arm_db_watch(void) {
    if (g_db_watch) { dispatch_source_cancel(g_db_watch); g_db_watch = nil; }
    if (!g_db_path.length || g_pipe[1] < 0) return;
    int fd = open(g_db_path.fileSystemRepresentation, O_EVTONLY);
    if (fd < 0) return;
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_EXTEND | DISPATCH_VNODE_ATTRIB | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_REVOKE,
        dispatch_get_main_queue());
    if (!src) { close(fd); return; }
    g_db_watch = src;
    dispatch_source_set_event_handler(src, ^{
        @autoreleasepool {
            unsigned long f = dispatch_source_get_data(src);
            if (f & (DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_REVOKE)) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    arm_db_watch();
                    wake();
                });
            }
            db_wrote();
        }
    });
    dispatch_source_set_cancel_handler(src, ^{ close(fd); });
    dispatch_resume(src);
}

static void watch_db(NSString *file) {
    if (g_pipe[1] < 0 || !file.length) return;
    if ([g_db_path isEqualToString:file] && g_db_watch) return;
    g_db_path = file.copy;
    arm_db_watch();
}

int32_t rn_sql(const uint8_t *path, uint64_t pn, const uint8_t *query, uint64_t qn) {
    @autoreleasepool {
        NSString *file = str(path, pn);
        watch_db(file);
        NSData *got = nil;
        int32_t rc = run_sql(file, str(query, qn), &got);
        if (got) g_result = got;
        return rc;
    }
}

static int32_t run_sql(NSString *file, NSString *query, NSData **got) {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:file error:nil];
    if (!attrs) return 0;
    sqlite3 *db = NULL;
    sqlite3_stmt *st = NULL;
    NSUInteger est = (NSUInteger)([attrs fileSize] / 2);
    if (est > 16 * 1024 * 1024) est = 16 * 1024 * 1024;
    NSMutableData *out = [NSMutableData dataWithCapacity:est];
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
@interface RNNotion : NSObject <WKHTTPCookieStoreObserver, WKUIDelegate, NSWindowDelegate, NSURLSessionTaskDelegate>
@property(strong) NSWindow *window;
@property(strong) WKWebView *web;
@property(strong) NSArray<NSHTTPCookie *> *cookies;
@property(strong) NSURLSession *session;
@property(strong) NSMutableArray<NSString *> *replies;
@property(copy) NSString *host;
@property(copy) NSString *user;
// Goes up with each sign-out, and is set while its cookies are being deleted.
@property(assign) NSUInteger turn;
@property(assign) BOOL leaving;
@property(assign) BOOL looked;
// The turn that began with the last sign-out.
@property(assign) NSUInteger out;
// The session's token, and whether it was replaced by another one the app hasn't heard of yet.
@property(copy) NSString *token;
// The last user its cookies named, also while they name nobody.
@property(copy) NSString *last;
@property(assign) BOOL swapped;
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
        c.HTTPCookieStorage = nil;
        c.timeoutIntervalForRequest = 30;
        _session = [NSURLSession sessionWithConfiguration:c delegate:self delegateQueue:nil];
        [WKWebsiteDataStore.defaultDataStore.httpCookieStore addObserver:self];
        [self refresh];
    }
    return self;
}
- (void)refresh {
    [WKWebsiteDataStore.defaultDataStore.httpCookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *all) {
        @autoreleasepool {
            // On the way out, cookies that are still being deleted don't count.
            if (self.leaving) return;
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
            // Someone else may have signed in. Nothing goes out for the app until it knows that.
            if (token) {
                BOOL other = self.token && (![self.token isEqualToString:token.value] || (self.last && self.user && ![self.last isEqualToString:self.user]));
                self.token = token.value;
                if (self.user) self.last = self.user;
                if (other && !self.swapped) {
                    self.swapped = YES;
                    self.turn += 1;
                    [self.replies addObject:@"session 200\n"];
                    wake();
                }
            }
            if (self.host && self.window) [self.window close];
            if (was != (self.host != nil) || !self.looked) wake();
            self.looked = YES;
        }
    }];
}
- (void)cookiesDidChangeInCookieStore:(WKHTTPCookieStore *)store { @autoreleasepool { (void)store; [self refresh]; } }
- (void)windowWillClose:(NSNotification *)n { @autoreleasepool { (void)n; self.window = nil; self.web = nil; } }
// "Continue with …" buttons open a second window; keep them in this one.
- (WKWebView *)webView:(WKWebView *)w createWebViewWithConfiguration:(WKWebViewConfiguration *)c forNavigationAction:(WKNavigationAction *)a windowFeatures:(WKWindowFeatures *)f {
    @autoreleasepool {
        (void)c; (void)f;
        [w loadRequest:a.request];
        return nil;
    }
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
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)r newRequest:(NSURLRequest *)q completionHandler:(void (^)(NSURLRequest *))done {
    (void)s; (void)r;
    @autoreleasepool {
        NSString *was = t.originalRequest.URL.host.lowercaseString;
        NSString *to = q.URL.host.lowercaseString;
        BOOL same = was.length && [was isEqualToString:to] && [q.URL.scheme.lowercaseString isEqualToString:@"https"];
        done(same ? q : nil);
    }
}
- (void)post:(NSString *)name body:(NSData *)body tag:(NSString *)tag {
    if (self.swapped || !self.host) {
        [self.replies addObject:[NSString stringWithFormat:@"%@ 0\n", tag]];
        wake();
        return;
    }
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
    NSUInteger turn = self.turn;
    [[self.session dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        @autoreleasepool {
            NSInteger code = (!err && [resp isKindOfClass:NSHTTPURLResponse.class]) ? ((NSHTTPURLResponse *)resp).statusCode : 0;
            NSString *text = err ? err.localizedDescription : ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"");
            on_main(^{
                // An answer to someone who has signed out is nobody's.
                if (turn < self.out) return;
                // And one to a session that was replaced says nothing.
                BOOL mine = turn == self.turn;
                [self.replies addObject:[NSString stringWithFormat:@"%@ %ld\n%@", tag, mine ? (long)code : 0L, mine ? text : @""]];
                wake();
            });
        }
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
void rn_notion_tell(NSString *text) { @autoreleasepool { (void)rn_notion_ready(); [g_notion.replies addObject:text]; wake(); } }

// Whether there is a session: 1 or 0. The first call starts looking for one.
int32_t rn_notion_ready(void) {
    @autoreleasepool {
        if (!g_notion) g_notion = [RNNotion new];
        return g_notion.host != nil;
    }
}
// Whether the saved session has been looked for yet: 1 or 0.
int32_t rn_notion_looked(void) { return g_notion.looked; }
void rn_notion_sign_in(void) {
    @autoreleasepool {
        (void)rn_notion_ready();
        [g_notion open];
    }
}
void rn_notion_sign_out(void) {
    @autoreleasepool {
        (void)rn_notion_ready();
        WKHTTPCookieStore *store = WKWebsiteDataStore.defaultDataStore.httpCookieStore;
        NSArray<NSHTTPCookie *> *old = g_notion.cookies;
        g_notion.leaving = YES;
        g_notion.turn += 1;
        g_notion.out = g_notion.turn;
        g_notion.token = nil;
        g_notion.last = nil;
        g_notion.swapped = NO;
        g_notion.cookies = @[];
        g_notion.host = nil;
        g_notion.user = nil;
        [g_notion.replies removeAllObjects];
        dispatch_group_t all = dispatch_group_create();
        for (NSHTTPCookie *k in old) {
            dispatch_group_enter(all);
            [store deleteCookie:k completionHandler:^{ dispatch_group_leave(all); }];
        }
        dispatch_group_notify(all, dispatch_get_main_queue(), ^{ @autoreleasepool { g_notion.leaving = NO; [g_notion refresh]; } });
    }
}
// Sends a request to one of Notion's own endpoints. The answer comes back through rn_notion_reply.
int32_t rn_notion_post(const uint8_t *n, uint64_t nn, const uint8_t *b, uint64_t bn, const uint8_t *t, uint64_t tn) {
    @autoreleasepool {
        if (!rn_notion_ready()) return 0;
        [g_notion post:str(n, nn) body:[NSData dataWithBytes:b length:bn] tag:str(t, tn)];
        return 1;
    }
}
// Takes the next answer, as `tag status`, a new line, and the body.
int32_t rn_notion_reply(void) {
    @autoreleasepool {
        if (!g_notion.replies.count) return 0;
        set_result(g_notion.replies.firstObject);
        if ([g_notion.replies.firstObject hasPrefix:@"session "]) g_notion.swapped = NO;
        [g_notion.replies removeObjectAtIndex:0];
        return 1;
    }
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

static const NSUInteger PIC_LIMIT = 20 * 1024 * 1024;

// Only paths on Notion that hold pictures, covers or icons may carry the session.
static BOOL pic_path(NSString *p) {
    if (!p.length) return NO;
    for (NSString *pre in @[@"/image/", @"/images/", @"/icons/", @"/signed/"])
        if ([p hasPrefix:pre]) return YES;
    return NO;
}

static BOOL safe_pic_url(NSURL *u) {
    if (!u || !pic_path(u.path) || !pic_path(u.standardizedURL.path)) return NO;
    for (NSString *c in u.pathComponents) if ([c isEqualToString:@".."]) return NO;
    return YES;
}

@interface RNPicJob : NSObject
@property(copy) NSString *kept;
@property(copy) NSString *key;
@property(assign) BOOL own;
@property(assign) float max;
@property(assign) float crop;
@property(assign) float at;
@property(strong) NSMutableData *data;
@property(assign) BOOL tooBig;
@property(assign) uint64_t gen;
@end
@implementation RNPicJob
@end

static void show_pic(NSData *data, NSString *key, float max, float crop, float at);

@interface RNPicLoader : NSObject <NSURLSessionDataDelegate>
@property(strong) NSMutableDictionary<NSURLSessionTask *, RNPicJob *> *jobs;
@end
@implementation RNPicLoader
- (instancetype)init {
    if ((self = [super init])) _jobs = [NSMutableDictionary dictionary];
    return self;
}
- (RNPicJob *)jobFor:(NSURLSessionTask *)t {
    @synchronized(self.jobs) { return self.jobs[t]; }
}
// Notion passes file requests on to storage elsewhere, which must not see its cookies.
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)r newRequest:(NSURLRequest *)q completionHandler:(void (^)(NSURLRequest *))done {
    (void)s; (void)r;
    @autoreleasepool {
        if (![q.URL.scheme.lowercaseString isEqualToString:@"https"]) { done(nil); return; }
        RNPicJob *j = [self jobFor:t];
        NSMutableURLRequest *n = q.mutableCopy;
        if (!j || !j.own || !notion_host(n.URL.host) || !safe_pic_url(n.URL))
            [n setValue:nil forHTTPHeaderField:@"Cookie"];
        done(n);
    }
}
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)t didReceiveResponse:(NSURLResponse *)r completionHandler:(void (^)(NSURLSessionResponseDisposition))done {
    (void)s;
    @autoreleasepool {
        NSInteger code = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (code != 200 || r.expectedContentLength > (long long)PIC_LIMIT) {
            RNPicJob *j = [self jobFor:t];
            j.tooBig = YES;
            done(NSURLSessionResponseCancel);
            return;
        }
        done(NSURLSessionResponseAllow);
    }
}
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)t didReceiveData:(NSData *)data {
    (void)s;
    @autoreleasepool {
        RNPicJob *j = [self jobFor:t];
        if (!j || j.tooBig) return;
        if (j.data.length + data.length > PIC_LIMIT) {
            j.tooBig = YES;
            j.data = nil;
            [t cancel];
            return;
        }
        [j.data appendData:data];
    }
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)err {
    (void)s;
    @autoreleasepool {
        RNPicJob *j = nil;
        @synchronized(self.jobs) { j = self.jobs[t]; [self.jobs removeObjectForKey:t]; }
        if (!j || err || j.tooBig || !j.data.length) return;
        if (j.own) rn_copy_keep(j.kept, j.data, j.gen);
        if (j.key.length) show_pic(j.data, j.key, j.max, j.crop, j.at);
    }
}
@end

// Decodes a picture off the main thread, and hands it over there.
static void show_pic(NSData *data, NSString *key, float max, float crop, float at) {
    @autoreleasepool {
        int w = 0, h = 0;
        NSData *px = nil;
        CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (src) {
            NSDictionary *o = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES, (id)kCGImageSourceCreateThumbnailWithTransform: @YES, (id)kCGImageSourceThumbnailMaxPixelSize: @(crop > 0 ? 2400 : max)};
            CGImageRef image = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)o);
            if (image) { px = pixels_of(image, max, crop, at, &w, &h); CGImageRelease(image); }
            CFRelease(src);
        }
        on_main(^{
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
    }
}

// One without a key is only kept for later, on this Mac.
// Fetches a picture. An address starting with / is Notion's own. `crop` is height over width, or 0.
void rn_pic(const uint8_t *u, uint64_t un, const uint8_t *k, uint64_t kn, float max, float crop, float at) {
    @autoreleasepool {
        static NSURLSession *session;
        static RNPicLoader *loader;
        if (!session) {
            // Ephemeral so private pictures never land in ~/Library/Caches.
            NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
            c.URLCache = nil;
            c.HTTPShouldSetCookies = NO;
            c.HTTPCookieStorage = nil;
            c.timeoutIntervalForRequest = 30;
            c.timeoutIntervalForResource = 60;
            loader = [RNPicLoader new];
            session = [NSURLSession sessionWithConfiguration:c delegate:loader delegateQueue:nil];
            if (!g_pics) g_pics = [NSMutableArray array];
        }
        NSString *where = str(u, un), *key = str(k, kn);
        BOOL own = [where hasPrefix:@"/"];
        NSString *kept = where;
        if (own && !pic_path(where)) return;
        if (own && rn_copy_has(kept)) {
            if (key.length) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool { NSData *d = rn_copy_pic(kept); if (d) show_pic(d, key, max, crop, at); } });
            return;
        }
        if (own) {
            if (!rn_notion_ready()) return;
            where = [NSString stringWithFormat:@"https://%@%@", g_notion.host, where];
        }
        NSURL *url = [NSURL URLWithString:where];
        NSString *sch = url.scheme.lowercaseString;
        if (own) {
            if (![sch isEqualToString:@"https"] || ![url.host.lowercaseString isEqualToString:g_notion.host.lowercaseString] || !safe_pic_url(url)) return;
        } else {
            if (![sch isEqualToString:@"https"]) return;
        }
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
        if (own) {
            NSMutableArray *send = [NSMutableArray array];
            for (NSHTTPCookie *c in g_notion.cookies) {
                NSString *d = [c.domain hasPrefix:@"."] ? [c.domain substringFromIndex:1] : c.domain;
                if ([g_notion.host isEqualToString:d] || [g_notion.host hasSuffix:[@"." stringByAppendingString:d]]) [send addObject:c];
            }
            [r setValue:[NSHTTPCookie requestHeaderFieldsWithCookies:send][@"Cookie"] forHTTPHeaderField:@"Cookie"];
        }
        NSURLSessionDataTask *task = [session dataTaskWithRequest:r];
        RNPicJob *j = [RNPicJob new];
        j.kept = kept; j.key = key; j.own = own; j.max = max; j.crop = crop; j.at = at;
        j.gen = own ? rn_copy_gen() : 0;
        j.data = [NSMutableData data];
        @synchronized(loader.jobs) { loader.jobs[task] = j; }
        [task resume];
    }
}
// Describes the next finished picture as `width height key`. Its pixels come from rn_pic_take.
// Asked once every turn, so it also lets the next keys in.
void rn_input_turn(void);
int32_t rn_pic_next(void) {
    @autoreleasepool {
        rn_input_turn();
        if (!g_pics.count) return 0;
        NSDictionary *p = g_pics.firstObject;
        set_result([NSString stringWithFormat:@"%@ %@ %@", p[@"w"], p[@"h"], p[@"key"]]);
        return 1;
    }
}
int32_t rn_pic_take(void) {
    @autoreleasepool {
        if (!g_pics.count) return 0;
        g_result = g_pics.firstObject[@"px"];
        [g_pics removeObjectAtIndex:0];
        return 1;
    }
}

// ---- files
// Files come in by picking, pasting or dropping. Each is told as one line: `width height size`, then
// its type, name and path, parted by tabs. Width and height are 0 for what isn't a picture.

static NSString *told_file(NSURL *u) {
    NSNumber *size = nil, *dir = nil;
    [u getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    [u getResourceValue:&dir forKey:NSURLIsDirectoryKey error:nil];
    if (!u.isFileURL || dir.boolValue || !size) return nil;
    UTType *t = [UTType typeWithFilenameExtension:u.pathExtension];
    NSString *mime = t.preferredMIMEType ?: @"application/octet-stream";
    double w = 0, h = 0;
    if ([t conformsToType:UTTypeImage]) {
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)u, NULL);
        if (src) {
            NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
            w = [p[(id)kCGImagePropertyPixelWidth] doubleValue];
            h = [p[(id)kCGImagePropertyPixelHeight] doubleValue];
            // Photos can be stored on their side.
            if ([p[(id)kCGImagePropertyOrientation] intValue] > 4) { double x = w; w = h; h = x; }
            CFRelease(src);
        }
    }
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"\t\n\r"];
    NSString *name = [[u.lastPathComponent componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@" "];
    if ([u.path rangeOfCharacterFromSet:bad].location != NSNotFound) return nil;
    return [NSString stringWithFormat:@"%.0f %.0f %@\t%@\t%@\t%@", w, h, size, mime, name, u.path];
}

NSString *rn_told(NSString *path) { @autoreleasepool { return told_file([NSURL fileURLWithPath:path]); } }

static NSString *told_files(NSArray<NSURL *> *urls) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSURL *u in urls) { NSString *s = told_file(u); if (s) [out addObject:s]; }
    return [out componentsJoinedByString:@"\n"];
}

// Gives the window back what a panel took: the keyboard, and the mouse button it saw go down.
void rn_free_mouse(void) { @autoreleasepool { NSWindow *w = front(); if (w) { [w makeKeyAndOrderFront:nil]; release_mouse(w); } } }

// Folders that are dropped, for importing. Each is a line like a file's.
static NSString *folders_on(NSPasteboard *b) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSURL *u in [b readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}]) {
        NSNumber *dir = nil;
        [u getResourceValue:&dir forKey:NSURLIsDirectoryKey error:nil];
        if (dir.boolValue && [u.path rangeOfString:@"\n"].location == NSNotFound && [u.path rangeOfString:@"\t"].location == NSNotFound) [out addObject:[NSString stringWithFormat:@"0 0 0\tinode/directory\t%@\t%@", u.lastPathComponent, u.path]];
    }
    return [out componentsJoinedByString:@"\n"];
}

// Asks for files. `pictures` keeps it to those. Returns 1, with the files in rn_result.
int32_t rn_pick(int32_t pictures, int32_t many) {
    @autoreleasepool {
        NSOpenPanel *p = [NSOpenPanel openPanel];
        p.allowsMultipleSelection = many != 0;
        if (pictures) p.allowedContentTypes = @[UTTypeImage];
        NSWindow *w = front();
        NSModalResponse r = [p runModal];
        if (w) { [w makeKeyAndOrderFront:nil]; release_mouse(w); }
        if (r != NSModalResponseOK) return 0;
        set_result(told_files(p.URLs));
        return g_result.length > 0;
    }
}

// Files or a picture on a pasteboard. A picture that isn't a file yet becomes one.
static NSString *files_on(NSPasteboard *b) {
    NSArray<NSURL *> *urls = [b readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (urls.count) return told_files(urls);
    // Text with a picture of itself, as from a spreadsheet, is meant as text.
    if ([b stringForType:NSPasteboardTypeString].length) return @"";
    NSData *png = [b dataForType:NSPasteboardTypePNG];
    if (!png) {
        NSData *tiff = [b dataForType:NSPasteboardTypeTIFF];
        if (tiff) png = [[NSBitmapImageRep imageRepWithData:tiff] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    }
    if (!png) return @"";
    NSURL *dir = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[@"potion-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
    NSURL *file = [dir URLByAppendingPathComponent:@"image.png"];
    return [png writeToURL:file atomically:YES] ? told_files(@[file]) : @"";
}

int32_t rn_paste_files(void) {
    @autoreleasepool {
        set_result(files_on(NSPasteboard.generalPasteboard));
        return g_result.length > 0;
    }
}

// Lies over the window and only takes drops: the mouse goes through it.
@interface RNDrop : NSView
@property uint64_t host;
@end
static NSMutableArray<NSString *> *g_drops;
@implementation RNDrop
- (NSView *)hitTest:(NSPoint)p { (void)p; return nil; }
- (BOOL)isFlipped { return YES; }
- (void)tell:(NSString *)what at:(id<NSDraggingInfo>)d files:(NSString *)files {
    @autoreleasepool {
        NSPoint p = [self convertPoint:d.draggingLocation fromView:nil];
        // Only the last place it hovered matters.
        if ([g_drops.lastObject hasPrefix:@"over"]) [g_drops removeLastObject];
        [g_drops addObject:[NSString stringWithFormat:@"%@ %.1f %.1f %llu\n%@", what, p.x, p.y, self.host, files]];
        wake();
    }
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)d { return [self draggingUpdated:d]; }
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)d { @autoreleasepool { [self tell:@"over" at:d files:@""]; return NSDragOperationCopy; } }
- (void)draggingExited:(id<NSDraggingInfo>)d { @autoreleasepool { if (d) [self tell:@"away" at:d files:@""]; } }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)d {
    @autoreleasepool {
        NSString *files = files_on(d.draggingPasteboard), *folders = folders_on(d.draggingPasteboard);
        if (folders.length) files = files.length ? [NSString stringWithFormat:@"%@\n%@", files, folders] : folders;
        [self tell:files.length ? @"drop" : @"away" at:d files:files];
        return files.length > 0;
    }
}
@end

// The toolkit's window behind a handle, which is of no use once it closes.
void *blood_mac_nswindow(uint64_t host);

// The empty toolbar makes the strip at the top as high as the tabs need. In full screen macOS draws it as a bar of
// its own, over the tabs, so there it goes.
static void bare_in_full_screen(NSWindow *w) {
    NSNotificationCenter *c = NSNotificationCenter.defaultCenter;
    __weak NSWindow *weak = w;
    [c addObserverForName:NSWindowWillEnterFullScreenNotification object:w queue:nil usingBlock:^(NSNotification *n) { (void)n; weak.toolbar.visible = NO; }];
    [c addObserverForName:NSWindowWillExitFullScreenNotification object:w queue:nil usingBlock:^(NSNotification *n) { (void)n; weak.toolbar.visible = YES; }];
}

// Gives the bottom left corner of a window as `x y`. The first time it is asked about, the window
// starts taking dropped files.
int32_t rn_window(uint64_t host) {
    @autoreleasepool {
        NSWindow *w = (__bridge NSWindow *)blood_mac_nswindow(host);
        NSView *root = w.contentView;
        if (!root) return 0;
        set_result([NSString stringWithFormat:@"%.0f %.0f", w.frame.origin.x, w.frame.origin.y]);
        for (NSView *sub in root.subviews) if ([sub isKindOfClass:RNDrop.class]) return 1;
        if (!g_drops) g_drops = [NSMutableArray array];
        bare_in_full_screen(w);
        RNDrop *v = [[RNDrop alloc] initWithFrame:root.bounds];
        v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [v registerForDraggedTypes:@[NSPasteboardTypeFileURL, NSPasteboardTypePNG, NSPasteboardTypeTIFF]];
        v.host = host;
        [root addSubview:v];
        return 1;
    }
}

// Lets go of what is drawn in a window that is about to close. The window itself outlives that, and would keep tens
// of megabytes. It has to be done while the window is on the screen, or what puts it there keeps them.
void rn_window_empty(uint64_t host) {
    @autoreleasepool {
        NSWindow *w = (__bridge NSWindow *)blood_mac_nswindow(host);
        if (!w) return;
        NSMutableArray *kept = [NSMutableArray array];
        drop_surfaces(w.contentView, kept);
        [CATransaction flush];
        // The toolkit can still be using them in the turn that closes the window.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ @autoreleasepool { [kept removeAllObjects]; } });
    }
}

// The next thing that happened to a drag: `over`, `away` or `drop`, with where and the window, then the files.
int32_t rn_dropped(void) {
    @autoreleasepool {
        if (!g_drops.count) return 0;
        set_result(g_drops.firstObject);
        [g_drops removeObjectAtIndex:0];
        return 1;
    }
}

// Sends a file to the address Notion gave for it. `heads` has one `name: value` a line. The answer
// comes back through rn_notion_reply.
int32_t rn_put(const uint8_t *f, uint64_t fn, const uint8_t *u, uint64_t un, const uint8_t *h, uint64_t hn, const uint8_t *t, uint64_t tn) {
    @autoreleasepool {
        NSURL *url = [NSURL URLWithString:str(u, un)];
        NSURL *file = [NSURL fileURLWithPath:str(f, fn)];
        if (!g_notion || ![url.scheme isEqualToString:@"https"]) return 0;
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
        r.HTTPMethod = @"PUT";
        // A big file on a slow line is not a failure.
        r.timeoutInterval = 600;
        for (NSString *line in [str(h, hn) componentsSeparatedByString:@"\n"]) {
            NSRange at = [line rangeOfString:@": "];
            if (at.location == NSNotFound) continue;
            NSString *name = [line substringToIndex:at.location];
            // The session works this one out from the file.
            if ([name caseInsensitiveCompare:@"Content-Length"] == NSOrderedSame) continue;
            [r setValue:[line substringFromIndex:NSMaxRange(at)] forHTTPHeaderField:name];
        }
        NSString *tag = str(t, tn);
        static NSURLSession *upload_session;
        if (!upload_session) {
            NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
            c.URLCache = nil;
            c.HTTPShouldSetCookies = NO;
            c.HTTPCookieStorage = nil;
            upload_session = [NSURLSession sessionWithConfiguration:c];
        }
        NSUInteger turn = g_notion.turn;
        [[upload_session uploadTaskWithRequest:r fromFile:file completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            @autoreleasepool {
                (void)data;
                NSInteger code = (!err && [resp isKindOfClass:NSHTTPURLResponse.class]) ? ((NSHTTPURLResponse *)resp).statusCode : 0;
                on_main(^{
                    if (turn < g_notion.out) return;
                    [g_notion.replies addObject:[NSString stringWithFormat:@"%@ %ld\n%@", tag, (long)code, err.localizedDescription ?: @""]];
                    wake();
                });
            }
        }] resume];
        return 1;
    }
}

// A picture from a file someone chose, given like one that was fetched.
void rn_pic_file(const uint8_t *f, uint64_t fn, const uint8_t *k, uint64_t kn, float max, float crop) {
    @autoreleasepool {
        if (!g_pics) g_pics = [NSMutableArray array];
        NSURL *file = [NSURL fileURLWithPath:str(f, fn)];
        NSString *key = str(k, kn);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)file, NULL);
                if (!src) return;
                NSDictionary *o = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES, (id)kCGImageSourceCreateThumbnailWithTransform: @YES, (id)kCGImageSourceThumbnailMaxPixelSize: @(crop > 0 ? 2400 : max)};
                CGImageRef image = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)o);
                CFRelease(src);
                if (!image) return;
                int w = 0, h = 0;
                NSData *px = pixels_of(image, max, crop, 0.5, &w, &h);
                CGImageRelease(image);
                if (!px) return;
                on_main(^{
                    [g_pics addObject:@{@"key": key, @"w": @(w), @"h": @(h), @"px": px}];
                    wake();
                });
            }
        });
    }
}
