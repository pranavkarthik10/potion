// What the toolkit leaves out of the mouse and the keyboard.
//
// Fast typing. It keeps sixteen pieces of typed text for a turn of the app, each of up to 1,023
// bytes, and drops what comes after without a word. Keys sent by another app, dictation, and keys pressed
// while the app was busy come faster than that. Here they wait in macOS's own queue for the next turn.
#import <AppKit/AppKit.h>
#import <objc/runtime.h>

static const NSUInteger MOST = 8;    // pieces a turn, well under what is kept
static const NSUInteger PIECE = 900; // bytes of a piece
static NSUInteger g_taken;
static NSTimeInterval g_full;
static NSMutableArray<NSString *> *g_rest;
static __weak id g_into;

static void took(void) { if (++g_taken == MOST) g_full = NSProcessInfo.processInfo.systemUptime; }

// A loop that has no turns, such as one in a dialog, has to get its events all the same.
static BOOL full(void) { return g_taken >= MOST && NSProcessInfo.processInfo.systemUptime - g_full < 0.1; }

typedef NSEvent *(*Next)(id, SEL, NSEventMask, NSDate *, NSRunLoopMode, BOOL);
static Next g_next;
static NSEvent *next_event(id me, SEL cmd, NSEventMask mask, NSDate *until, NSRunLoopMode mode, BOOL take) {
    BOOL ours = take && mask == NSEventMaskAny && [mode isEqualToString:NSDefaultRunLoopMode];
    if (ours && full()) return nil;
    NSEvent *e = g_next(me, cmd, mask, until, mode, take);
    if (ours && e.type == NSEventTypeKeyDown) took();
    return e;
}

typedef void (*Insert)(id, SEL, id, NSRange);
static Insert g_insert;
static void insert(id me, SEL cmd, id what, NSRange over) {
    NSString *s = [what isKindOfClass:NSAttributedString.class] ? [what string] : what;
    if (!g_rest.count && [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= PIECE) { g_insert(me, cmd, what, over); return; }
    // Cut where a character ends.
    if (!g_rest) g_rest = [NSMutableArray array];
    NSMutableString *part = [NSMutableString string];
    __block NSUInteger n = 0;
    [s enumerateSubstringsInRange:NSMakeRange(0, s.length) options:NSStringEnumerationByComposedCharacterSequences usingBlock:^(NSString *c, NSRange a, NSRange b, BOOL *stop) {
        (void)a; (void)b; (void)stop;
        NSUInteger k = [c lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (n + k > PIECE) { [g_rest addObject:[part copy]]; [part setString:@""]; n = 0; }
        [part appendString:c];
        n += k;
    }];
    if (part.length) [g_rest addObject:[part copy]];
    g_into = me;
    // The first goes now, which also ends what an input method was composing.
    NSString *first = g_rest.firstObject;
    if (first && g_rest.count) { [g_rest removeObjectAtIndex:0]; g_insert(me, cmd, first, over); }
}

// The right and middle buttons, which the toolkit can tell apart but is never told about on the Mac.
uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);
void rn_wake(void);
@interface NSView (RNShell)
- (uint64_t)shellHandle;
@end

static void press(NSView *v, NSEvent *e, BOOL down, uint64_t button) {
    NSPoint p = [v convertPoint:e.locationInWindow fromView:nil];
    NSEventModifierFlags f = e.modifierFlags;
    uint64_t mods = (f & NSEventModifierFlagCommand ? 1 : 0) | (f & NSEventModifierFlagShift ? 2 : 0) | (f & NSEventModifierFlagOption ? 4 : 0);
    blood_ui_post_event(v.shellHandle, down ? 4 : 5, mods | button << 16, llround(p.x * 16), llround(p.y * 16));
}
static void right_down(NSView *v, SEL c, NSEvent *e) { (void)c; press(v, e, YES, 1); }
static void right_up(NSView *v, SEL c, NSEvent *e) { (void)c; press(v, e, NO, 1); }
static void other_down(NSView *v, SEL c, NSEvent *e) { (void)c; if (e.buttonNumber == 2) press(v, e, YES, 2); }
static void other_up(NSView *v, SEL c, NSEvent *e) { (void)c; if (e.buttonNumber == 2) press(v, e, NO, 2); }

// A click with Control held is a right click, as anywhere on the Mac.
typedef void (*Mouse)(id, SEL, NSEvent *);
static Mouse g_left;
static void left_down(NSView *v, SEL c, NSEvent *e) {
    if (e.modifierFlags & NSEventModifierFlagControl) { press(v, e, YES, 1); press(v, e, NO, 1); } else g_left(v, c, e);
}

// Once a turn, when what was typed has been taken in.
void rn_input_turn(void) {
    if (!g_next) {
        Method m = class_getInstanceMethod(NSApplication.class, @selector(nextEventMatchingMask:untilDate:inMode:dequeue:));
        g_next = (Next)method_setImplementation(m, (IMP)next_event);
        Class view = NSClassFromString(@"UiMetalView");
        Method t = class_getInstanceMethod(view, @selector(insertText:replacementRange:));
        if (t) g_insert = (Insert)method_setImplementation(t, (IMP)insert);
        Method l = class_getInstanceMethod(view, @selector(mouseDown:));
        if (view && l && [view instancesRespondToSelector:@selector(shellHandle)]) {
            g_left = (Mouse)method_setImplementation(l, (IMP)left_down);
            class_addMethod(view, @selector(rightMouseDown:), (IMP)right_down, "v@:@");
            class_addMethod(view, @selector(rightMouseUp:), (IMP)right_up, "v@:@");
            class_addMethod(view, @selector(otherMouseDown:), (IMP)other_down, "v@:@");
            class_addMethod(view, @selector(otherMouseUp:), (IMP)other_up, "v@:@");
        }
    }
    g_taken = 0;
    if (!g_rest.count) return;
    id me = g_into;
    if (!me) { [g_rest removeAllObjects]; return; }
    for (NSUInteger i = 0; i < MOST && g_rest.count; i++) {
        NSString *s = g_rest.firstObject;
        [g_rest removeObjectAtIndex:0];
        g_insert(me, @selector(insertText:replacementRange:), s, NSMakeRange(NSNotFound, 0));
        took();
    }
    if (g_rest.count) rn_wake();
}
