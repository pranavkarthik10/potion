// What importing needs of the Mac: choosing files and folders, the words of a file in any encoding, and unpacking
// an archive in the background. Each asks through rn_files and leaves its answer in rn_result.
#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <stdatomic.h>
#include <stdint.h>
void rn_give(NSData *d);
NSString *rn_told(NSString *path);
void rn_free_mouse(void);

static void give(NSString *s) { rn_give([s dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]); }

// The archive being unpacked: 0 none, 1 under way, 2 done, 3 failed.
static atomic_int g_unpack;

static int32_t pick(void) {
    @autoreleasepool {
        NSOpenPanel *p = [NSOpenPanel openPanel];
        p.canChooseDirectories = YES;
        p.allowsMultipleSelection = YES;
        p.prompt = @"Choose";
        p.message = @"Choose Markdown, text, CSV or HTML files, folders of them, or a Zip archive.";
        // Without its own kind in the list a folder can be opened but not chosen.
        NSMutableArray<UTType *> *types = [NSMutableArray arrayWithObject:UTTypeFolder];
        for (NSString *x in @[@"md", @"markdown", @"txt", @"text", @"csv", @"tsv", @"html", @"htm", @"zip"]) { UTType *t = [UTType typeWithFilenameExtension:x]; if (t) [types addObject:t]; }
        p.allowedContentTypes = types;
        NSModalResponse r = [p runModal];
        rn_free_mouse();
        if (r != NSModalResponseOK) return 0;
        NSMutableArray<NSString *> *out = [NSMutableArray array];
        for (NSURL *u in p.URLs) if (u.path && [u.path rangeOfString:@"\n"].location == NSNotFound) [out addObject:u.path];
        give([out componentsJoinedByString:@"\n"]);
        return out.count > 0;
    }
}

// The words of a file that isn't UTF-8. Nothing when they can't all be read.
static int32_t words(NSString *path) {
    @autoreleasepool {
        NSData *d = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
        if (!d.length) return 0;
        NSString *s = nil;
        BOOL lossy = NO;
        NSArray *likely = @[@(NSWindowsCP1252StringEncoding), @(NSShiftJISStringEncoding), @(CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000)), @(CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingEUC_KR)), @(NSWindowsCP1251StringEncoding), @(NSMacOSRomanStringEncoding)];
        NSStringEncoding e = [NSString stringEncodingForData:d encodingOptions:@{NSStringEncodingDetectionSuggestedEncodingsKey: likely, NSStringEncodingDetectionAllowLossyKey: @NO} convertedString:&s usedLossyConversion:&lossy];
        if (!e || !s || lossy) return 0;
        give(s);
        return 1;
    }
}

static int32_t unpack(NSString *from, NSString *to) {
    @autoreleasepool {
        if (atomic_load(&g_unpack) == 1) return 0;
        NSTask *t = [NSTask new];
        t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
        t.arguments = @[@"-x", @"-k", from, to];
        t.standardInput = NSFileHandle.fileHandleWithNullDevice;
        t.standardOutput = NSFileHandle.fileHandleWithNullDevice;
        t.standardError = NSFileHandle.fileHandleWithNullDevice;
        t.terminationHandler = ^(NSTask *done) { @autoreleasepool { atomic_store(&g_unpack, done.terminationStatus == 0 ? 2 : 3); } };
        atomic_store(&g_unpack, 1);
        if (![t launchAndReturnError:nil]) { atomic_store(&g_unpack, 3); }
        return 1;
    }
}

int32_t rn_files(const uint8_t *w, uint64_t wn, const uint8_t *a, uint64_t an, const uint8_t *b, uint64_t bn) {
    @autoreleasepool {
        NSString *what = [[NSString alloc] initWithBytes:w length:wn encoding:NSUTF8StringEncoding] ?: @"";
        NSString *one = [[NSString alloc] initWithBytes:a length:an encoding:NSUTF8StringEncoding] ?: @"";
        NSString *two = [[NSString alloc] initWithBytes:b length:bn encoding:NSUTF8StringEncoding] ?: @"";
        if ([what isEqualToString:@"pick"]) return pick();
        if ([what isEqualToString:@"text"]) return words(one);
        if ([what isEqualToString:@"told"]) { NSString *s = rn_told(one); if (s) give(s); return s != nil; }
        if ([what isEqualToString:@"unpack"]) { give(@""); return unpack(one, two); }
        if ([what isEqualToString:@"unpacked"]) {
            int at = atomic_load(&g_unpack);
            if (at == 1) return 0;
            give(at == 2 ? @"good" : @"bad");
            return 1;
        }
        return 0;
    }
}
