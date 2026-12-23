// The quick capture panel: a small window over any app that takes the keyboard without bringing Potion forward,
// and the keys that open it from anywhere. The panel is made ahead, so it is there the moment the keys are
// pressed. What is typed, looked for and picked goes to Blood as `around capture …`, which answers through
// rn_capture. Everything runs on the main thread.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#include <stdint.h>

void rn_notion_tell(NSString *text);
BOOL rn_capture_is(NSWindow *w);
void rn_capture_rest(BOOL on);
int32_t rn_capture(const uint8_t *what, uint64_t wn, const uint8_t *text, uint64_t tn);

// The colours Blood gives, in its order.
enum { PAPER, TEXT, SOFT, FAINT, RULE, HOVER, PICKED, ACCENT, ON_ACCENT, WARN, INKS };

static const CGFloat WIDE = 600, PAD = 18, FOOT = 46, LINE = 38, FIND = 50, LEAST = 66, MOST = 340;
static const NSInteger SHOWN = 8;
static const OSType SIGN = 'PoCa';

static void tell(NSString *what, NSString *body) { rn_notion_tell([NSString stringWithFormat:@"around capture %@ 200\n%@", what, body ?: @""]); }

static NSColor *g_ink[INKS];
static NSColor *ink(int i) { return g_ink[i] ?: (i == PAPER ? NSColor.windowBackgroundColor : NSColor.labelColor); }
static NSFont *face(CGFloat size, BOOL strong) { return [NSFont systemFontOfSize:size weight:strong ? NSFontWeightMedium : NSFontWeightRegular]; }

// One line of text, cut with … when there is no room, in the middle of `r`. Returns how wide it came out.
static CGFloat words(NSString *s, NSRect r, NSFont *f, NSColor *c) {
    NSMutableParagraphStyle *p = [NSMutableParagraphStyle new];
    p.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *a = @{NSFontAttributeName: f, NSForegroundColorAttributeName: c, NSParagraphStyleAttributeName: p};
    NSSize z = [s sizeWithAttributes:a];
    [s drawInRect:NSMakeRect(r.origin.x, r.origin.y + floor((r.size.height - z.height) / 2), r.size.width, z.height) withAttributes:a];
    return MIN(ceil(z.width), r.size.width);
}
static void symbol(NSString *name, NSRect r, CGFloat size, NSColor *c) {
    NSImageSymbolConfiguration *how = [[NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightRegular] configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[c]]];
    NSImage *i = [[NSImage imageWithSystemSymbolName:name accessibilityDescription:nil] imageWithSymbolConfiguration:how];
    NSSize z = i.size;
    [i drawInRect:NSMakeRect(NSMidX(r) - z.width / 2, NSMidY(r) - z.height / 2, z.width, z.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
}
// A page's emoji, or a sign for what it is.
static void mark(NSString *icon, BOOL table, NSRect r) {
    if (icon.length) {
        NSDictionary *a = @{NSFontAttributeName: face(15, NO)};
        NSSize z = [icon sizeWithAttributes:a];
        [icon drawAtPoint:NSMakePoint(NSMidX(r) - z.width / 2, NSMidY(r) - z.height / 2) withAttributes:a];
    } else symbol(table ? @"tablecells" : @"doc.text", r, 13.5, ink(SOFT));
}
static void slab(NSRect r, NSColor *c, CGFloat round) { [c setFill]; [[NSBezierPath bezierPathWithRoundedRect:r xRadius:round yRadius:round] fill]; }

// The character of a key without its modifiers, as `rn_listen` tells it.
static NSString *plain(NSEvent *e) {
    NSString *ch = [e charactersByApplyingModifiers:0].lowercaseString ?: @"";
    if (ch.length && [ch characterAtIndex:0] > 126 && [ch characterAtIndex:0] < 0xF700) ch = [e charactersByApplyingModifiers:NSEventModifierFlagCommand].lowercaseString ?: ch;
    return ch;
}

@interface RNGrab : NSObject <NSTextViewDelegate, NSTextFieldDelegate>
@end

// A window that types without its app being in front.
@interface RNGrabPanel : NSPanel
@end
// The card everything is on, and the list of places.
@interface RNGrabCard : NSView
@property(assign) NSInteger over;
@property(assign) CGFloat scroll;
@end
// The place it goes to, and the button that sends it.
@interface RNGrabButton : NSButton
@property(assign) BOOL hot;
@property(assign) BOOL main;
@end
// The text, with a hint while there is none.
@interface RNGrabText : NSTextView
@end

static RNGrab *g_grab;
static RNGrabPanel *g_panel;
static RNGrabCard *g_card;
static RNGrabText *g_text;
static NSScrollView *g_roll;
static NSTextField *g_find;
static RNGrabButton *g_to, *g_go;
static NSWindow *g_before;
static NSDictionary *g_face;
static NSArray<NSDictionary *> *g_rows;
static NSString *g_say, *g_sent;
static NSInteger g_pick;
static BOOL g_picking;
static uint64_t g_typed;

static BOOL ready(void) { return [g_face[@"ready"] boolValue]; }
static BOOL blank(void) { return [g_text.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length == 0; }
static NSString *said(void) { return g_say.length ? g_say : ready() ? @"" : g_face[@"say"] ?: @""; }

// ---- the shape of the panel

static CGFloat list_tall(void) { return g_rows.count ? 12 + LINE * MIN((NSInteger)g_rows.count, SHOWN) : 64; }

static void lay_out(void) {
    CGFloat tall, foot = FOOT;
    if (g_picking) tall = FIND + 1 + list_tall() + foot;
    else {
        [g_text.layoutManager ensureLayoutForTextContainer:g_text.textContainer];
        CGFloat need = ceil([g_text.layoutManager usedRectForTextContainer:g_text.textContainer].size.height);
        CGFloat h = MIN(MAX(need, LEAST), MOST);
        g_roll.frame = NSMakeRect(PAD - 5, 16, WIDE - PAD * 2 + 14, h);
        tall = 16 + h + 12 + (said().length ? 26 : 0) + foot;
    }
    NSRect r = g_panel.frame;
    if (r.size.height != tall) {
        r.origin.y += r.size.height - tall;
        r.size.height = tall;
        [g_panel setFrame:r display:NO];
        [g_panel invalidateShadow];
    }
    NSString *name = [g_face[@"name"] length] ? g_face[@"name"] : @"Choose a page or database";
    CGFloat w = MIN(ceil([name sizeWithAttributes:@{NSFontAttributeName: face(13, YES)}].width) + 56, 300);
    g_to.frame = NSMakeRect(PAD - 8, tall - foot + 8, w, 30);
    g_go.frame = NSMakeRect(WIDE - 12 - 76, tall - foot + 8, 76, 30);
    g_roll.hidden = g_to.hidden = g_go.hidden = g_picking;
    g_find.hidden = !g_picking;
    g_find.frame = NSMakeRect(PAD + 28, 14, WIDE - PAD * 2 - 28, 24);
    g_go.enabled = ready() && !blank();
    g_card.needsDisplay = g_to.needsDisplay = g_go.needsDisplay = g_text.needsDisplay = YES;
}

// A little room between the lines, as in a page.
static void air(void) {
    NSMutableParagraphStyle *p = [NSMutableParagraphStyle new];
    p.lineSpacing = 3;
    g_text.defaultParagraphStyle = p;
    g_text.typingAttributes = @{NSFontAttributeName: g_text.font ?: face(16, NO), NSForegroundColorAttributeName: ink(TEXT), NSParagraphStyleAttributeName: p};
    [g_text.textStorage addAttribute:NSParagraphStyleAttributeName value:p range:NSMakeRange(0, g_text.textStorage.length)];
}

static void paint(void) {
    g_panel.appearance = [NSAppearance appearanceNamed:[g_face[@"dark"] boolValue] ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    g_text.textColor = g_text.insertionPointColor = g_find.textColor = ink(TEXT);
    air();
    g_find.placeholderAttributedString = [[NSAttributedString alloc] initWithString:@"Find a page or database" attributes:@{NSForegroundColorAttributeName: ink(FAINT), NSFontAttributeName: face(15, NO)}];
}

// ---- opening and closing

static void write_mode(void) {
    g_picking = NO;
    lay_out();
    [g_panel makeFirstResponder:g_text];
}
static void pick_mode(void) {
    [g_text.inputContext discardMarkedText];
    g_picking = YES;
    g_pick = 0;
    g_card.scroll = 0;
    g_card.over = -1;
    g_find.stringValue = @"";
    tell(@"find", @"");
    lay_out();
    [g_panel makeFirstResponder:g_find];
}

static void hide(void) {
    g_say = nil;
    g_picking = NO;
    [g_panel orderOut:nil];
    // In Potion itself the window goes on where it was. Any other app never lost its place.
    if (NSApp.active && g_before.visible) [g_before makeKeyWindow];
    g_before = nil;
}
static void shut(void) {
    if (!g_panel.visible) return;
    g_typed++;
    [g_text.inputContext discardMarkedText];
    hide();
    tell(@"shut", g_text.string);
}

static void show(void) {
    if (g_panel.visible && g_panel.keyWindow) { shut(); return; }
    if (!g_panel.visible) {
        g_before = NSApp.keyWindow;
        NSScreen *on = NSScreen.mainScreen;
        for (NSScreen *s in NSScreen.screens) if (NSMouseInRect(NSEvent.mouseLocation, s.frame, NO)) on = s;
        NSRect v = on.visibleFrame, r = g_panel.frame;
        r.origin = NSMakePoint(floor(NSMidX(v) - r.size.width / 2), floor(NSMaxY(v) - v.size.height * 0.2 - r.size.height));
        [g_panel setFrame:r display:NO];
        g_picking = NO;
        lay_out();
        tell(@"open", @"");
    }
    [g_panel orderFrontRegardless];
    [g_panel makeKeyWindow];
    [g_panel makeFirstResponder:g_picking ? (NSResponder *)g_find : g_text];
}

static void hand_over(void) {
    if (g_text.hasMarkedText) [g_text unmarkText];
    if (blank()) { NSBeep(); return; }
    if (!ready()) { NSBeep(); if (![g_face[@"name"] length] && [g_face[@"can_pick"] boolValue]) pick_mode(); return; }
    g_typed++;
    g_sent = g_text.string.copy;
    // Gone at once. The words stay in here until Blood says they are on disk.
    hide();
    tell(@"send", g_sent);
}

static void choose(NSInteger i) {
    if (i < 0 || i >= (NSInteger)g_rows.count) return;
    tell(@"pick", g_rows[i][@"id"]);
    g_say = nil;
    write_mode();
}
static void step(NSInteger by) {
    NSInteger n = g_rows.count;
    if (!n) return;
    g_pick = (g_pick + by + n) % n;
    CGFloat y = g_pick * LINE, view = LINE * SHOWN;
    if (y < g_card.scroll) g_card.scroll = y;
    if (y + LINE > g_card.scroll + view) g_card.scroll = y + LINE - view;
    g_card.needsDisplay = YES;
}

// ---- lists that go on by themselves

// The spaces and the sign a line of a list starts with, or nothing.
static NSString *lead_of(NSString *line) {
    static NSRegularExpression *re;
    if (!re) re = [NSRegularExpression regularExpressionWithPattern:@"^[ \\t]*(?:(?:[-*+] )?\\[[ xX]?\\] |[-*+] |\\d{1,4}[.)] )" options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
    return m ? [line substringWithRange:m.range] : nil;
}
static NSRange line_at(NSUInteger at) {
    NSUInteger a, z;
    [g_text.string getLineStart:&a end:NULL contentsEnd:&z forRange:NSMakeRange(at, 0)];
    return NSMakeRange(a, z - a);
}
static void new_line(void) {
    NSRange sel = g_text.selectedRange, r = line_at(sel.location);
    NSString *line = [g_text.string substringWithRange:r], *lead = lead_of(line);
    if (!lead || sel.location < r.location + lead.length) { [g_text insertText:@"\n" replacementRange:sel]; return; }
    // An empty one ends the list.
    if (line.length == lead.length) { [g_text insertText:@"" replacementRange:r]; return; }
    NSString *next = [lead stringByReplacingOccurrencesOfString:@"[x]" withString:@"[ ]" options:NSCaseInsensitiveSearch range:NSMakeRange(0, lead.length)];
    NSString *bare = [lead stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSInteger n = bare.integerValue;
    if (n > 0) next = [lead stringByReplacingOccurrencesOfString:[NSString stringWithFormat:@"%ld", (long)n] withString:[NSString stringWithFormat:@"%ld", (long)n + 1]];
    [g_text insertText:[@"\n" stringByAppendingString:next] replacementRange:sel];
}
// Tab puts a line of a list inside the one above it.
static BOOL indent(BOOL in) {
    NSRange r = line_at(g_text.selectedRange.location);
    NSString *line = [g_text.string substringWithRange:r];
    if (!lead_of(line)) return NO;
    if (in) [g_text insertText:@"    " replacementRange:NSMakeRange(r.location, 0)];
    else if ([line hasPrefix:@"    "]) [g_text insertText:@"" replacementRange:NSMakeRange(r.location, 4)];
    return YES;
}

@implementation RNGrab
- (void)textDidChange:(NSNotification *)n {
    @autoreleasepool {
        (void)n;
        g_say = nil;
        lay_out();
        [g_text scrollRangeToVisible:g_text.selectedRange];
        uint64_t now = ++g_typed;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ @autoreleasepool { if (now == g_typed) tell(@"draft", g_text.string); } });
    }
}
- (BOOL)textView:(NSTextView *)v doCommandBySelector:(SEL)c {
    @autoreleasepool {
        (void)v;
        if (c == @selector(insertNewline:)) { NSEvent *e = NSApp.currentEvent; if (e.type == NSEventTypeKeyDown && (e.modifierFlags & (NSEventModifierFlagShift | NSEventModifierFlagOption))) new_line(); else hand_over(); return YES; }
        if (c == @selector(insertLineBreak:) || c == @selector(insertNewlineIgnoringFieldEditor:)) { new_line(); return YES; }
        if (c == @selector(insertTab:)) { if (!indent(YES)) [g_text insertText:@"    " replacementRange:g_text.selectedRange]; return YES; }
        if (c == @selector(insertBacktab:)) { (void)indent(NO); return YES; }
        if (c == @selector(cancelOperation:) || c == @selector(complete:)) { shut(); return YES; }
        return NO;
    }
}
- (void)controlTextDidChange:(NSNotification *)n {
    @autoreleasepool { (void)n; g_pick = 0; g_card.scroll = 0; g_card.over = -1; tell(@"find", g_find.stringValue); }
}
- (BOOL)control:(NSControl *)f textView:(NSTextView *)v doCommandBySelector:(SEL)c {
    @autoreleasepool {
        (void)f; (void)v;
        if (c == @selector(moveDown:) || c == @selector(insertTab:)) { step(1); return YES; }
        if (c == @selector(moveUp:) || c == @selector(insertBacktab:)) { step(-1); return YES; }
        if (c == @selector(insertNewline:)) { choose(g_pick); return YES; }
        if (c == @selector(cancelOperation:) || c == @selector(complete:)) { write_mode(); return YES; }
        return NO;
    }
}
- (void)to:(id)x { @autoreleasepool { (void)x; pick_mode(); } }
- (void)go:(id)x { @autoreleasepool { (void)x; hand_over(); } }
@end

@implementation RNGrabPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
- (BOOL)worksWhenModal { return YES; }
// Every key pressed here stays here: the commands of the menu bar are for the page in the main window.
- (BOOL)performKeyEquivalent:(NSEvent *)e {
    @autoreleasepool {
        if (e.type != NSEventTypeKeyDown) return NO;
        NSEventModifierFlags m = e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagFunction);
        if (!m) return NO;
        NSResponder *at = self.firstResponder;
        if (!(m & NSEventModifierFlagCommand)) { [at keyDown:e]; return YES; }
        NSString *ch = plain(e);
        unichar c = ch.length ? [ch characterAtIndex:0] : 0;
        BOOL shift = (e.modifierFlags & NSEventModifierFlagShift) != 0;
        NSTextView *in = [at isKindOfClass:NSTextView.class] ? (NSTextView *)at : nil;
        if (c == '\r' || c == 3) { if (g_picking) choose(g_pick); else hand_over(); }
        else if (c == 'p' && !shift) { if (g_picking) write_mode(); else pick_mode(); }
        else if (c == 'w' || c == '.') { if (g_picking && c == '.') write_mode(); else shut(); }
        else if (c == 'v') [in pasteAsPlainText:nil];
        else if (c == 'c') [in copy:nil];
        else if (c == 'x') [in cut:nil];
        else if (c == 'a') [in selectAll:nil];
        else if (c == 'z') { NSUndoManager *u = in.undoManager; if (shift) { if (u.canRedo) [u redo]; } else if (u.canUndo) [u undo]; }
        else if ((c >= NSUpArrowFunctionKey && c <= NSRightArrowFunctionKey) || c == 0x7f || c == 8 || c == NSDeleteFunctionKey) [in keyDown:e];
        return YES;
    }
}
- (void)cancelOperation:(id)x { @autoreleasepool { (void)x; shut(); } }
@end

@implementation RNGrabCard
- (BOOL)isFlipped { return YES; }
- (BOOL)mouseDownCanMoveWindow { return !g_picking; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }
- (void)updateTrackingAreas {
    @autoreleasepool {
        [super updateTrackingAreas];
        for (NSTrackingArea *a in self.trackingAreas.copy) [self removeTrackingArea:a];
        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:self userInfo:nil]];
    }
}
// The place under the pointer, or -1.
- (NSInteger)at:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    CGFloat top = FIND + 7;
    if (!g_picking || p.x < 6 || p.x > WIDE - 6 || p.y < top || p.y >= top + LINE * SHOWN) return -1;
    NSInteger i = (NSInteger)floor((p.y - top + self.scroll) / LINE);
    return i >= 0 && i < (NSInteger)g_rows.count ? i : -1;
}
- (void)mouseMoved:(NSEvent *)e {
    @autoreleasepool {
        NSInteger i = [self at:e];
        if (g_picking) { if (i >= 0) [NSCursor.pointingHandCursor set]; else [NSCursor.arrowCursor set]; }
        if (i != self.over) { self.over = i; if (i >= 0) g_pick = i; self.needsDisplay = YES; }
    }
}
- (void)mouseExited:(NSEvent *)e { @autoreleasepool { (void)e; self.over = -1; self.needsDisplay = YES; } }
- (void)mouseDown:(NSEvent *)e { @autoreleasepool { if (g_picking) choose([self at:e]); else [super mouseDown:e]; } }
- (void)scrollWheel:(NSEvent *)e {
    @autoreleasepool {
        if (!g_picking) return;
        CGFloat most = MAX(0, LINE * ((NSInteger)g_rows.count - SHOWN));
        self.scroll = MIN(MAX(self.scroll - e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 1 : LINE / 2), 0), most);
        self.over = -1;
        self.needsDisplay = YES;
    }
}
- (void)drawRect:(NSRect)dirty {
    @autoreleasepool {
        (void)dirty;
        NSRect b = self.bounds;
        slab(b, ink(PAPER), 12);
        // Dark on dark needs an edge.
        [ink(RULE) setStroke];
        NSBezierPath *edge = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(b, 0.5, 0.5) xRadius:11.5 yRadius:11.5];
        [edge stroke];
        CGFloat foot = b.size.height - FOOT;
        if (g_picking) {
            symbol(@"magnifyingglass", NSMakeRect(PAD - 2, 15, 22, 22), 14.5, ink(SOFT));
            slab(NSMakeRect(0, FIND, WIDE, 1), ink(RULE), 0);
            if (!g_rows.count) words(g_find.stringValue.length ? @"No page or database you can add to has that name" : @"No pages yet", NSMakeRect(PAD, FIND + 1, WIDE - PAD * 2, 64), face(14, NO), ink(SOFT));
            [NSGraphicsContext saveGraphicsState];
            NSRectClip(NSMakeRect(1, FIND + 7, WIDE - 2, LINE * SHOWN));
            for (NSInteger i = 0; i < (NSInteger)g_rows.count; i++) {
                NSRect r = NSMakeRect(8, FIND + 7 + i * LINE - self.scroll, WIDE - 16, LINE);
                if (NSMaxY(r) < FIND || r.origin.y > FIND + 7 + LINE * SHOWN) continue;
                NSDictionary *x = g_rows[i];
                if (i == g_pick) slab(NSInsetRect(r, 0, 1), ink(HOVER), 7);
                mark(x[@"icon"], [x[@"table"] boolValue], NSMakeRect(r.origin.x + 10, r.origin.y, 22, LINE));
                CGFloat w = words(x[@"name"], NSMakeRect(r.origin.x + 42, r.origin.y, 330, LINE), face(14, YES), ink(TEXT));
                if ([x[@"path"] length]) words(x[@"path"], NSMakeRect(r.origin.x + 42 + w + 10, r.origin.y, MAX(0, r.size.width - 42 - w - 24), LINE), face(12.5, NO), ink(SOFT));
            }
            [NSGraphicsContext restoreGraphicsState];
            slab(NSMakeRect(0, foot, WIDE, 1), ink(RULE), 0);
            words(@"↩  Choose      esc  Back", NSMakeRect(PAD, foot, 300, FOOT), face(12, NO), ink(SOFT));
            return;
        }
        if (said().length) words(said(), NSMakeRect(PAD, foot - 28, WIDE - PAD * 2, 24), face(13, NO), ink(g_say.length || !blank() ? WARN : SOFT));
        slab(NSMakeRect(0, foot, WIDE, 1), ink(RULE), 0);
        NSString *tip = @"⇧↩  New line";
        CGFloat w = ceil([tip sizeWithAttributes:@{NSFontAttributeName: face(12, NO)}].width);
        words(tip, NSMakeRect(g_go.frame.origin.x - w - 14, foot, w + 2, FOOT), face(12, NO), ink(SOFT));
    }
}
@end

@implementation RNGrabButton
- (BOOL)isFlipped { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }
- (void)updateTrackingAreas {
    @autoreleasepool {
        [super updateTrackingAreas];
        for (NSTrackingArea *a in self.trackingAreas.copy) if (a.owner == self) [self removeTrackingArea:a];
        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseEnteredAndExited | NSTrackingCursorUpdate | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:self userInfo:nil]];
    }
}
- (void)mouseEntered:(NSEvent *)e { (void)e; self.hot = YES; self.needsDisplay = YES; }
- (void)mouseExited:(NSEvent *)e { (void)e; self.hot = NO; self.needsDisplay = YES; }
- (void)cursorUpdate:(NSEvent *)e { @autoreleasepool { (void)e; if (self.enabled) [NSCursor.pointingHandCursor set]; } }
- (void)drawRect:(NSRect)dirty {
    @autoreleasepool {
        (void)dirty;
        NSRect b = self.bounds;
        if (self.main) {
            NSColor *c = !self.enabled ? ink(PICKED) : self.hot ? [ink(ACCENT) blendedColorWithFraction:0.12 ofColor:NSColor.blackColor] : ink(ACCENT);
            slab(b, c, 7);
            NSColor *on = self.enabled ? ink(ON_ACCENT) : ink(FAINT);
            words(@"Save", NSMakeRect(13, 0, 40, b.size.height), face(13, YES), on);
            words(@"↩", NSMakeRect(50, 0, 20, b.size.height), face(13, NO), on);
            return;
        }
        BOOL none = ![g_face[@"name"] length];
        if (self.hot || self.highlighted) slab(b, ink(HOVER), 7);
        if (none) symbol(@"tray.and.arrow.down", NSMakeRect(8, 0, 20, b.size.height), 13.5, ink(SOFT));
        else mark(g_face[@"icon"], [g_face[@"table"] boolValue], NSMakeRect(8, 0, 20, b.size.height));
        words(none ? @"Choose a page or database" : g_face[@"name"], NSMakeRect(33, 0, b.size.width - 55, b.size.height), face(13, YES), none ? ink(SOFT) : ink(TEXT));
        symbol(@"chevron.down", NSMakeRect(b.size.width - 21, 1, 14, b.size.height), 9.5, ink(SOFT));
    }
}
@end

@implementation RNGrabText
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (void)drawRect:(NSRect)r {
    @autoreleasepool {
        [super drawRect:r];
        if (!self.string.length) [@"Write something down…" drawAtPoint:NSMakePoint(5, 0) withAttributes:@{NSFontAttributeName: self.font, NSForegroundColorAttributeName: ink(FAINT)}];
    }
}
@end

static void make(void) {
    if (g_panel) return;
    g_grab = [RNGrab new];
    g_panel = [[RNGrabPanel alloc] initWithContentRect:NSMakeRect(0, 0, WIDE, 140) styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:YES];
    g_panel.title = @"Quick Capture";
    g_panel.opaque = NO;
    g_panel.backgroundColor = NSColor.clearColor;
    g_panel.hasShadow = YES;
    g_panel.level = NSFloatingWindowLevel;
    g_panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorTransient | NSWindowCollectionBehaviorIgnoresCycle;
    g_panel.hidesOnDeactivate = NO;
    // It opens also while Potion's own window is hidden, and leaves that one be.
    g_panel.canHide = NO;
    g_panel.excludedFromWindowsMenu = YES;
    g_panel.releasedWhenClosed = NO;
    g_panel.movableByWindowBackground = YES;
    g_panel.animationBehavior = NSWindowAnimationBehaviorNone;
    g_panel.allowsToolTipsWhenApplicationIsInactive = YES;
    g_card = [[RNGrabCard alloc] initWithFrame:NSMakeRect(0, 0, WIDE, 140)];
    g_card.over = -1;
    g_panel.contentView = g_card;

    g_roll = [[NSScrollView alloc] initWithFrame:NSMakeRect(PAD - 5, 16, WIDE - PAD * 2 + 14, LEAST)];
    g_roll.drawsBackground = NO;
    g_roll.borderType = NSNoBorder;
    g_roll.hasVerticalScroller = YES;
    g_roll.scrollerStyle = NSScrollerStyleOverlay;
    g_text = [[RNGrabText alloc] initWithFrame:NSMakeRect(0, 0, WIDE - PAD * 2 + 14, LEAST)];
    g_text.font = face(16, NO);
    g_text.drawsBackground = NO;
    g_text.richText = NO;
    g_text.importsGraphics = NO;
    g_text.allowsUndo = YES;
    g_text.verticallyResizable = YES;
    g_text.horizontallyResizable = NO;
    g_text.autoresizingMask = NSViewWidthSizable;
    g_text.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    g_text.textContainer.widthTracksTextView = YES;
    g_text.textContainerInset = NSZeroSize;
    g_text.continuousSpellCheckingEnabled = YES;
    // Markdown is made of plain quotes and dashes.
    g_text.automaticQuoteSubstitutionEnabled = NO;
    g_text.automaticDashSubstitutionEnabled = NO;
    g_text.automaticLinkDetectionEnabled = NO;
    g_text.delegate = g_grab;
    g_text.accessibilityLabel = @"Quick Capture";
    g_roll.documentView = g_text;
    [g_card addSubview:g_roll];

    g_find = [[NSTextField alloc] initWithFrame:NSZeroRect];
    g_find.bordered = NO;
    g_find.drawsBackground = NO;
    g_find.focusRingType = NSFocusRingTypeNone;
    g_find.font = face(15, NO);
    g_find.cell.scrollable = YES;
    g_find.cell.wraps = NO;
    g_find.delegate = g_grab;
    g_find.accessibilityLabel = @"Find a page or database";
    [g_card addSubview:g_find];

    g_to = [RNGrabButton buttonWithTitle:@"Where it goes" target:g_grab action:@selector(to:)];
    g_to.bordered = NO;
    g_to.toolTip = @"Choose where it goes  ⌘P";
    g_go = [RNGrabButton buttonWithTitle:@"Save" target:g_grab action:@selector(go:)];
    g_go.bordered = NO;
    g_go.main = YES;
    g_go.toolTip = @"Save to Notion  ↩";
    [g_card addSubview:g_to];
    [g_card addSubview:g_go];
    paint();
    lay_out();
}

// ---- the keys

static EventHotKeyRef g_key;
static NSString *g_wants;
static BOOL g_rest;
static UInt32 g_code, g_mods;

// The key that types a character on the keyboard in use, or -1.
static int code_of(unichar c) {
    static const struct { unichar c; int code; } fixed[] = {
        {'\r', 36}, {'\t', 48}, {0x19, 48}, {' ', 49}, {0x7f, 51}, {8, 51}, {0x1b, 53}, {0xF728, 117}, {0xF700, 126}, {0xF701, 125}, {0xF702, 123}, {0xF703, 124}, {0xF729, 115}, {0xF72B, 119}, {0xF72C, 116}, {0xF72D, 121},
        {0xF704, 122}, {0xF705, 120}, {0xF706, 99}, {0xF707, 118}, {0xF708, 96}, {0xF709, 97}, {0xF70A, 98}, {0xF70B, 100}, {0xF70C, 101}, {0xF70D, 109}, {0xF70E, 103}, {0xF70F, 111}, {0xF710, 105}, {0xF711, 107}, {0xF712, 113}, {0xF713, 106}, {0xF714, 64}, {0xF715, 79}, {0xF716, 80}};
    for (size_t i = 0; i < sizeof fixed / sizeof *fixed; i++) if (fixed[i].c == c) return fixed[i].code;
    TISInputSourceRef src = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef data = src ? TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) : NULL;
    int got = -1;
    // Keyboards in other scripts have the plain letters behind ⌘.
    for (UInt32 with = 0; data && got < 0 && with < 2; with++)
        for (int k = 0; k <= 95 && got < 0; k++) {
            // The number pad has keys of its own.
            if (k > 50 && k < 93) continue;
            UInt32 dead = 0;
            UniChar out[4];
            UniCharCount n = 0;
            if (UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(data), (UInt16)k, kUCKeyActionDisplay, with ? cmdKey >> 8 : 0, LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask, &dead, 4, &n, out) != noErr || n != 1) continue;
            if ([[NSString stringWithCharacters:out length:1].lowercaseString characterAtIndex:0] == c) got = k;
        }
    if (src) CFRelease(src);
    return got;
}

// Whether macOS has the keys for something, such as Spotlight.
static BOOL system_has(UInt32 code, UInt32 mods) {
    CFArrayRef all = NULL;
    if (CopySymbolicHotKeys(&all) != noErr || !all) return NO;
    for (NSDictionary *k in (__bridge_transfer NSArray *)all)
        if ([k[(__bridge NSString *)kHISymbolicHotKeyEnabled] boolValue] && [k[(__bridge NSString *)kHISymbolicHotKeyCode] unsignedIntValue] == code && [k[(__bridge NSString *)kHISymbolicHotKeyModifiers] unsignedIntValue] == mods) return YES;
    return NO;
}

static OSStatus pressed(EventHandlerCallRef next, EventRef ev, void *x) {
    @autoreleasepool {
        (void)next; (void)x;
        EventHotKeyID id;
        // The toolkit may have keys of its own.
        if (GetEventParameter(ev, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof id, NULL, &id) != noErr || id.signature != SIGN) return eventNotHandledErr;
        show();
        return noErr;
    }
}

static void let_go(void) { if (g_key) { UnregisterEventHotKey(g_key); g_key = NULL; } }

// Takes the keys in `g_wants`: 0 when they work, or are none, 1 when another app keeps them to itself, 2 when macOS does, and 3
// when this keyboard doesn't.
static int32_t take(void) {
    let_go();
    NSRange colon = [g_wants rangeOfString:@":"];
    if (!g_wants.length || colon.location == NSNotFound || NSMaxRange(colon) >= g_wants.length) return 0;
    NSString *m = [g_wants substringToIndex:colon.location];
    int code = code_of([[g_wants substringFromIndex:NSMaxRange(colon)].lowercaseString characterAtIndex:0]);
    if (code < 0) return 3;
    g_code = (UInt32)code;
    g_mods = ([m containsString:@"c"] ? cmdKey : 0) | ([m containsString:@"s"] ? shiftKey : 0) | ([m containsString:@"o"] ? optionKey : 0) | ([m containsString:@"^"] ? controlKey : 0);
    if (system_has(g_code, g_mods)) return 2;
    static BOOL on;
    if (!on) {
        EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
        on = InstallApplicationEventHandler(pressed, 1, &spec, NULL, NULL) == noErr;
    }
    // Asking for the keys alone tells whether an app keeps them to itself. One that shares them can't be found out,
    // and both open then. They are shared here too, so that no other app's keys stop working without a word.
    EventHotKeyRef alone = NULL;
    if (RegisterEventHotKey(g_code, g_mods, (EventHotKeyID){SIGN, 2}, GetApplicationEventTarget(), kEventHotKeyExclusive, &alone) != noErr) return 1;
    UnregisterEventHotKey(alone);
    return RegisterEventHotKey(g_code, g_mods, (EventHotKeyID){SIGN, 1}, GetApplicationEventTarget(), kEventHotKeyNoOptions, &g_key) == noErr ? 0 : 1;
}

// While a shortcut is being chosen the keys go to the settings.
void rn_capture_rest(BOOL on) {
    @autoreleasepool {
        if (on == g_rest) return;
        g_rest = on;
        if (on) let_go(); else (void)take();
    }
}
BOOL rn_capture_is(NSWindow *w) { return w && w == g_panel; }

static void colours(NSArray<NSString *> *all) {
    for (NSUInteger i = 0; i < INKS && i < all.count; i++) {
        unsigned rgb = 0;
        [[NSScanner scannerWithString:all[i]] scanHexInt:&rgb];
        g_ink[i] = [NSColor colorWithSRGBRed:(rgb >> 16) / 255.0 green:((rgb >> 8) & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1];
    }
}
static void put_text(NSString *t) {
    g_text.string = t;
    air();
    [g_panel.undoManager removeAllActions];
    [g_text.undoManager removeAllActions];
    g_text.selectedRange = NSMakeRange(g_text.string.length, 0);
}

// What Blood tells the panel: `keys` that open it, `show` it, how it looks as `face`, the places in `list`, the
// `draft` of the last run, `done` or `sorry` after something was sent, and `flush` to hear the draft at once.
int32_t rn_capture(const uint8_t *what, uint64_t wn, const uint8_t *text, uint64_t tn) {
    @autoreleasepool {
        NSString *w = [[NSString alloc] initWithBytes:what length:wn encoding:NSUTF8StringEncoding];
        NSString *t = tn ? [[NSString alloc] initWithBytes:text length:tn encoding:NSUTF8StringEncoding] ?: @"" : @"";
        if ([w isEqual:@"flush"]) { if (g_panel && !g_sent) { g_typed++; tell(@"draft", g_text.string); } return 0; }
        if ([w isEqual:@"keys"]) {
            static BOOL heard;
            if (!heard) {
                heard = YES;
                [NSDistributedNotificationCenter.defaultCenter addObserverForName:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                    @autoreleasepool {
                        (void)n;
                        NSRange colon = [g_wants rangeOfString:@":"];
                        if (!g_rest && g_wants.length && colon.location != NSNotFound && NSMaxRange(colon) < g_wants.length && code_of([[g_wants substringFromIndex:NSMaxRange(colon)].lowercaseString characterAtIndex:0]) != (int)g_code) (void)take();
                    }
                }];
            }
            g_wants = t.copy;
            return g_rest ? 0 : take();
        }
        make();
        if ([w isEqual:@"show"]) show();
        else if ([w isEqual:@"draft"]) { put_text(t); lay_out(); }
        else if ([w isEqual:@"face"]) {
            g_face = [NSJSONSerialization JSONObjectWithData:[t dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] ?: @{};
            colours(g_face[@"inks"]);
            g_to.accessibilityLabel = [NSString stringWithFormat:@"Goes to %@", g_face[@"name"]];
            paint();
            lay_out();
        } else if ([w isEqual:@"list"]) {
            NSString *had = g_pick < (NSInteger)g_rows.count ? g_rows[g_pick][@"id"] : nil;
            g_rows = [NSJSONSerialization JSONObjectWithData:[t dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] ?: @[];
            // What arrives late never moves the choice.
            NSUInteger still = g_pick > 0 ? [g_rows indexOfObjectPassingTest:^BOOL(NSDictionary *x, NSUInteger i, BOOL *s) { (void)i; (void)s; return [x[@"id"] isEqual:had]; }] : 0;
            g_pick = still == NSNotFound ? 0 : (NSInteger)still;
            g_card.scroll = MIN(g_card.scroll, MAX(0, LINE * ((NSInteger)g_rows.count - SHOWN)));
            if (g_picking) lay_out();
        } else if ([w isEqual:@"done"]) {
            // Anything typed since is the next one.
            NSString *now = g_text.string;
            if (g_sent && [now isEqual:g_sent]) put_text(@"");
            else if (g_sent && [now hasPrefix:g_sent]) { put_text([now substringFromIndex:g_sent.length]); tell(@"draft", g_text.string); }
            g_sent = nil;
            lay_out();
        } else if ([w isEqual:@"sorry"]) {
            g_sent = nil;
            if (!g_panel.visible) show();
            g_say = t.copy;
            lay_out();
        }
        return 0;
    }
}
