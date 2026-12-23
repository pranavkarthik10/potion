// Turns a web page into a PDF file, paged like a printout, without a window or a print panel.
#import <WebKit/WebKit.h>
#include <stdint.h>
void rn_notion_tell(NSString *text);

@interface RNPrint : NSObject <WKNavigationDelegate>
@property WKWebView *web;
@property NSWindow *window;
@property NSString *path;
@property BOOL done;
@property BOOL printing;
@end
static NSMutableSet<RNPrint *> *g_prints;

@implementation RNPrint
- (void)end:(BOOL)good {
    if (!self.done) {
        self.done = YES;
        rn_notion_tell([NSString stringWithFormat:@"around printed %d\n%@", good ? 200 : 500, self.path]);
    }
    self.web.navigationDelegate = nil;
    [self.web stopLoading];
    // NSPrintOperation does not retain its delegate, so keep this job until ran:good:info: runs.
    if (self.printing) return;
    self.window.contentView = nil;
    [self.window close];
    self.web = nil;
    self.window = nil;
    [g_prints removeObject:self];
}
- (void)webView:(WKWebView *)w decidePolicyForNavigationAction:(WKNavigationAction *)a decisionHandler:(void (^)(WKNavigationActionPolicy))done {
    @autoreleasepool {
        (void)w;
        NSURL *u = a.request.URL;
        BOOL initial = a.navigationType == WKNavigationTypeOther && (!u || [u.absoluteString isEqualToString:@"about:blank"] || ([u.scheme.lowercaseString isEqualToString:@"https"] && [u.host.lowercaseString isEqualToString:@"www.notion.so"] && ([u.path isEqualToString:@"/"] || !u.path.length)));
        done(initial ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
    }
}
- (void)webView:(WKWebView *)w didFinishNavigation:(WKNavigation *)n {
    @autoreleasepool {
        (void)n;
        if (self.done) return;
        NSPrintInfo *i = [[NSPrintInfo alloc] initWithDictionary:@{NSPrintJobDisposition: NSPrintSaveJob, NSPrintJobSavingURL: [NSURL fileURLWithPath:self.path]}];
        i.topMargin = i.bottomMargin = 48; i.leftMargin = i.rightMargin = 40;
        i.horizontalPagination = NSPrintingPaginationModeFit;
        i.verticalPagination = NSPrintingPaginationModeAutomatic;
        NSPrintOperation *op = [w printOperationWithPrintInfo:i];
        op.showsPrintPanel = NO;
        op.showsProgressPanel = NO;
        op.canSpawnSeparateThread = YES;
        op.view.frame = NSMakeRect(0, 0, i.paperSize.width, i.paperSize.height);
        self.printing = YES;
        [op runOperationModalForWindow:self.window delegate:self didRunSelector:@selector(ran:good:info:) contextInfo:NULL];
    }
}
- (void)ran:(NSPrintOperation *)op good:(BOOL)good info:(void *)c {
    @autoreleasepool {
        (void)op; (void)c;
        dispatch_async(dispatch_get_main_queue(), ^{
            @autoreleasepool {
                self.printing = NO;
                [self end:good];
            }
        });
    }
}
- (void)webView:(WKWebView *)w didFailNavigation:(WKNavigation *)n withError:(NSError *)e { @autoreleasepool { (void)w; (void)n; (void)e; [self end:NO]; } }
- (void)webView:(WKWebView *)w didFailProvisionalNavigation:(WKNavigation *)n withError:(NSError *)e { @autoreleasepool { (void)w; (void)n; (void)e; [self end:NO]; } }
@end

// The answer comes as `around printed 200` through rn_notion_reply. Scripts never run.
int32_t rn_pdf(const uint8_t *h, uint64_t hn, const uint8_t *p, uint64_t pn) {
    @autoreleasepool {
        NSString *html = [[NSString alloc] initWithBytes:h length:hn encoding:NSUTF8StringEncoding];
        NSString *path = [[NSString alloc] initWithBytes:p length:pn encoding:NSUTF8StringEncoding];
        if (!html || !path) return 0;
        if (!g_prints) g_prints = [NSMutableSet set];
        RNPrint *r = [RNPrint new];
        r.path = path;
        WKWebViewConfiguration *c = [WKWebViewConfiguration new];
        c.defaultWebpagePreferences.allowsContentJavaScript = NO;
        // It has to be in a window to be laid out, but the window is never shown.
        r.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 720, 900) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:YES];
        r.window.releasedWhenClosed = NO;
        r.web = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 720, 900) configuration:c];
        r.window.contentView = r.web;
        r.web.navigationDelegate = r;
        [g_prints addObject:r];
        [r.web loadHTMLString:html baseURL:[NSURL URLWithString:@"https://www.notion.so/"]];
        // A picture that never comes must not hold it up for good.
        __weak RNPrint *weak = r;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 40 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ @autoreleasepool { [weak end:NO]; } });
        return 1;
    }
}
