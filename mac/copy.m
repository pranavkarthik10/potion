// The offline copy: a SQLite file and a folder of small pictures in Potion's own folder, which only
// this user can read. It is a cache of what Notion said, so a broken one is thrown away and made
// again. What is kept, and how it is asked for, is up to `src/copy.blood`: this only runs its SQL.
//
// Writing happens on a queue of its own, so that it never holds up the window. Reading has its own
// connection and is done at once.
#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#include <os/lock.h>
#include <sqlite3.h>
#include <sys/mount.h>
#include <sys/stat.h>

void rn_wake(void);
void rn_give(NSData *d);

static sqlite3 *g_write, *g_read;
static os_unfair_lock g_dir_lock = OS_UNFAIR_LOCK_INIT;
static NSString *g_dir, *g_schema;
static long long g_most = 0;
static dispatch_queue_t g_line;
static NSMutableArray<NSData *> *g_said;
// Bytes of pictures kept, counted once. Only changed on the queue.
static _Atomic long long g_pics = -1;
// Bumped whenever the copy is opened, paused, cleared or shut, so late writes are dropped.
static _Atomic uint64_t g_gen = 0;
static _Atomic BOOL g_paused = NO;

static NSString *dir_snap(void) {
    os_unfair_lock_lock(&g_dir_lock);
    NSString *d = g_dir;
    os_unfair_lock_unlock(&g_dir_lock);
    return d;
}
static void set_dir(NSString *d) {
    os_unfair_lock_lock(&g_dir_lock);
    g_dir = d;
    os_unfair_lock_unlock(&g_dir_lock);
}

static const long long PIC_MOST = 1000 * 1000;
static const long long PICS_MOST = 300LL * 1000 * 1000;
static const long long KEEP_FREE = 5LL * 1000 * 1000 * 1000;

static NSString *text_of(const uint8_t *p, uint64_t n) {
    if (!p || n == 0) return @"";
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// Text as it is searched: no capitals, accents or wide letters.
static void fold(sqlite3_context *c, int n, sqlite3_value **v) {
    (void)n;
    const char *t = (const char *)sqlite3_value_text(v[0]);
    if (!t) { sqlite3_result_null(c); return; }
    @autoreleasepool {
        NSString *s = [@(t) stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch locale:nil];
        sqlite3_result_text(c, s.UTF8String ?: "", -1, SQLITE_TRANSIENT);
    }
}

static NSString *db_file_in(NSString *d) { return [d stringByAppendingPathComponent:@"copy.db"]; }
static NSString *pic_dir_in(NSString *d) { return [d stringByAppendingPathComponent:@"pictures"]; }
static NSString *db_file(void) { return db_file_in(g_dir); }
static NSString *pic_dir(void) { return pic_dir_in(g_dir); }

static long long size_of(NSString *path) {
    struct stat st;
    return stat(path.fileSystemRepresentation, &st) == 0 ? st.st_size : 0;
}
static long long db_size(void) {
    NSString *d = dir_snap();
    if (!d) return 0;
    NSString *f = db_file_in(d);
    return size_of(f) + size_of([f stringByAppendingString:@"-wal"]);
}
static long long room_left(void) {
    NSString *d = dir_snap();
    struct statfs s;
    return d && statfs(d.fileSystemRepresentation, &s) == 0 ? (long long)s.f_bavail * s.f_bsize : 0;
}

// Runs every statement of a script with the same values. Rows go to `out`, first column only.
static int run(sqlite3 *db, NSString *script, NSArray<NSString *> *with, NSMutableData *out) {
    const char *at = script.UTF8String;
    int rc = SQLITE_OK;
    while (at && *at) {
        sqlite3_stmt *st = NULL;
        rc = sqlite3_prepare_v2(db, at, -1, &st, &at);
        if (rc != SQLITE_OK) break;
        if (!st) continue;
        int most = sqlite3_bind_parameter_count(st);
        for (int i = 1; i <= most && i <= (int)with.count; i++) {
            NSData *d = [with[(NSUInteger)i - 1] dataUsingEncoding:NSUTF8StringEncoding];
            sqlite3_bind_text64(st, i, d.length ? d.bytes : "", d.length, SQLITE_TRANSIENT, SQLITE_UTF8);
        }
        while ((rc = sqlite3_step(st)) == SQLITE_ROW) {
            const void *t = sqlite3_column_text(st, 0);
            if (!t) continue;
            [out appendBytes:t length:(NSUInteger)sqlite3_column_bytes(st, 0)];
            [out appendBytes:"\n" length:1];
        }
        sqlite3_finalize(st);
        if (rc != SQLITE_DONE) break;
        rc = SQLITE_OK;
    }
    return rc;
}

static void shut(void) {
    if (g_read) sqlite3_close(g_read);
    if (g_write) sqlite3_close(g_write);
    g_read = g_write = NULL;
}

static void drop_files(void) {
    for (NSString *end in @[@"", @"-wal", @"-shm", @"-journal"]) unlink([db_file() stringByAppendingString:end].fileSystemRepresentation);
}

// Opens the file, making it when it isn't there. The schema's hash is its version: another one, or
// a file that can't be read, starts over.
static int try_open(BOOL *made) {
    NSString *file = db_file();
    // SQLite gives its side files the same mode as this one.
    int fd = open(file.fileSystemRepresentation, O_CREAT | O_RDWR | O_NOFOLLOW, 0600);
    if (fd < 0) return SQLITE_CANTOPEN;
    fchmod(fd, 0600);
    close(fd);
    int rc = sqlite3_open_v2(file.fileSystemRepresentation, &g_write, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI, NULL);
    if (rc == SQLITE_OK) rc = sqlite3_open_v2(file.fileSystemRepresentation, &g_read, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, NULL);
    if (rc != SQLITE_OK) return rc;
    for (int i = 0; i < 2; i++) {
        sqlite3 *db = i ? g_read : g_write;
        sqlite3_busy_timeout(db, 3000);
        sqlite3_create_function(db, "fold", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, NULL, fold, NULL, NULL);
    }
    rc = run(g_write, @"pragma journal_mode=wal; pragma synchronous=normal; pragma temp_store=memory", @[], [NSMutableData data]);
    if (rc != SQLITE_OK) return rc;
    unsigned char sum[CC_SHA256_DIGEST_LENGTH];
    NSData *s = [g_schema dataUsingEncoding:NSUTF8StringEncoding];
    CC_SHA256(s.bytes, (CC_LONG)s.length, sum);
    int want = (sum[0] << 16 | sum[1] << 8 | sum[2]) + 1;
    NSMutableData *got = [NSMutableData data];
    rc = run(g_write, @"pragma user_version", @[], got);
    if (rc != SQLITE_OK) return rc;
    int have = [[NSString alloc] initWithData:got encoding:NSUTF8StringEncoding].intValue;
    if (have != 0 && have != want) return SQLITE_SCHEMA;
    if (have == 0) {
        *made = YES;
        rc = run(g_write, [NSString stringWithFormat:@"begin; %@; pragma user_version=%d; commit", g_schema, want], @[], [NSMutableData data]);
    }
    if (rc == SQLITE_OK && g_most > 0) rc = run(g_write, [NSString stringWithFormat:@"pragma max_page_count=%lld", g_most / 4096], @[], [NSMutableData data]);
    return rc;
}

static int32_t open_copy(BOOL *made) {
    [NSFileManager.defaultManager createDirectoryAtPath:pic_dir() withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
    chmod(g_dir.fileSystemRepresentation, 0700);
    // Anyone can fetch it again, so it needn't be in a backup.
    [[NSURL fileURLWithPath:g_dir isDirectory:YES] setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    for (int i = 0; i < 2; i++) {
        int rc = try_open(made);
        if (rc == SQLITE_OK) return 1;
        shut();
        // Only a file that is no use as it is goes. One that is busy or can't be reached stays.
        if (rc != SQLITE_CORRUPT && rc != SQLITE_NOTADB && rc != SQLITE_SCHEMA && rc != SQLITE_ERROR) return 0;
        drop_files();
    }
    return 0;
}

static NSString *pic_file_in(NSString *dir, NSString *url) {
    unsigned char sum[CC_SHA256_DIGEST_LENGTH];
    NSData *d = [url dataUsingEncoding:NSUTF8StringEncoding];
    CC_SHA256(d.bytes, (CC_LONG)d.length, sum);
    NSMutableString *name = [NSMutableString string];
    for (int i = 0; i < 20; i++) [name appendFormat:@"%02x", sum[i]];
    return [pic_dir_in(dir) stringByAppendingPathComponent:name];
}

static void count_pics(void) {
    if (g_pics >= 0 || !g_dir) return;
    long long all = 0;
    for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:pic_dir() error:nil]) all += size_of([pic_dir() stringByAppendingPathComponent:f]);
    g_pics = all;
}

// Over the limit, the ones kept longest go first.
static void thin_pics(void) {
    if (g_pics <= PICS_MOST || !g_dir) return;
    NSMutableArray<NSDictionary *> *all = [NSMutableArray array];
    for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:pic_dir() error:nil]) {
        NSString *path = [pic_dir() stringByAppendingPathComponent:f];
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) == 0) [all addObject:@{@"path": path, @"at": @(st.st_mtimespec.tv_sec), @"size": @(st.st_size)}];
    }
    [all sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"at" ascending:YES]]];
    for (NSDictionary *d in all) {
        if (g_pics <= PICS_MOST * 9 / 10) break;
        if (unlink([d[@"path"] fileSystemRepresentation]) == 0) g_pics -= [d[@"size"] longLongValue];
    }
}

// For shell.m: current generation, a picture kept earlier, or nil, and one to keep.
uint64_t rn_copy_gen(void) { return g_gen; }
NSData *rn_copy_pic(NSString *url) {
    @autoreleasepool {
        NSString *d = dir_snap();
        return d ? [NSData dataWithContentsOfFile:pic_file_in(d, url)] : nil;
    }
}
void rn_copy_keep(NSString *url, NSData *data, uint64_t gen) {
    @autoreleasepool {
        if (!dir_snap() || !g_line || g_paused || gen != g_gen || (long long)data.length > PIC_MOST) return;
        dispatch_async(g_line, ^{
            @autoreleasepool {
                if (!g_dir || !g_write || g_paused || gen != g_gen || room_left() < KEEP_FREE) return;
                NSString *file = pic_file_in(g_dir, url);
                if (access(file.fileSystemRepresentation, F_OK) == 0) return;
                count_pics();
                if (![data writeToFile:file options:NSDataWritingAtomic error:nil]) return;
                chmod(file.fileSystemRepresentation, 0600);
                g_pics += (long long)data.length;
                thin_pics();
            }
        });
    }
}
BOOL rn_copy_has(NSString *url) {
    @autoreleasepool {
        NSString *d = dir_snap();
        return d && access(pic_file_in(d, url).fileSystemRepresentation, F_OK) == 0;
    }
}

static void give_text(NSString *s) { rn_give([s dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]); }

static void put(NSString *tag, NSString *script, NSArray<NSString *> *with, BOOL whole) {
    uint64_t gen = g_gen;
    dispatch_async(g_line, ^{
        @autoreleasepool {
            if (gen != g_gen) return;
            NSMutableData *out = [NSMutableData data];
            int rc = SQLITE_MISUSE;
            if (g_write) {
                rc = whole ? run(g_write, @"begin immediate", @[], out) : SQLITE_OK;
                if (rc == SQLITE_OK) {
                    rc = run(g_write, script, with, out);
                    if (rc == SQLITE_OK && whole) rc = run(g_write, @"commit", @[], out);
                    if (rc != SQLITE_OK) { [out setData:[@(sqlite3_errmsg(g_write)) dataUsingEncoding:NSUTF8StringEncoding]]; if (whole) run(g_write, @"rollback", @[], [NSMutableData data]); }
                }
                // An `ask` can attach another file; detach it even if a later statement failed.
                if (sqlite3_db_filename(g_write, "n")) (void)sqlite3_exec(g_write, "detach database n", NULL, NULL, NULL);
            }
            if (tag.length && gen == g_gen) {
                NSMutableData *say = [[NSString stringWithFormat:@"%@ %d\n", tag, rc] dataUsingEncoding:NSUTF8StringEncoding].mutableCopy;
                [say appendData:out];
                @synchronized(g_said) { [g_said addObject:say]; }
                rn_wake();
            }
        }
    });
}

// `what` is `open`, `pause`, `put TAG`, `ask TAG`, `get`, `reply`, `wait`, `room`, `has`, `clear` or `shut`.
// Returns 1 with a result, 0 with none, or -1 with what went wrong.
int32_t rn_store(const uint8_t *w, uint64_t wn, const uint8_t *q, uint64_t qn, const uint8_t *a, uint64_t an, const uint8_t *b, uint64_t bn, const uint8_t *c, uint64_t cn) {
    @autoreleasepool {
        NSString *what = text_of(w, wn), *sql = text_of(q, qn);
        NSArray<NSString *> *with = @[text_of(a, an), text_of(b, bn), text_of(c, cn)];
        if (!g_line) { g_line = dispatch_queue_create("potion.copy", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)); g_said = [NSMutableArray array]; }
        if ([what isEqualToString:@"reply"]) {
            @synchronized(g_said) {
                if (!g_said.count) return 0;
                rn_give(g_said.firstObject);
                [g_said removeObjectAtIndex:0];
            }
            return 1;
        }
        if ([what isEqualToString:@"wait"]) { dispatch_sync(g_line, ^{}); return 1; }
        if ([what isEqualToString:@"open"]) {
            __block int32_t ok = 0;
            __block BOOL made = NO;
            // Pictures asked for before the first opening belong in it.
            if (dir_snap()) g_gen += 1;
            g_paused = NO;
            dispatch_sync(g_line, ^{ shut(); set_dir(with[0]); g_schema = sql; g_most = with[1].longLongValue * 1000 * 1000; g_pics = -1; ok = open_copy(&made); });
            give_text(made ? @"new" : @"old");
            return ok;
        }
        if (!dir_snap()) return 0;
        if ([what isEqualToString:@"pause"]) {
            BOOL on = [with[0] isEqualToString:@"yes"];
            g_paused = on;
            if (on) g_gen += 1;
            dispatch_sync(g_line, ^{});
            return 1;
        }
        // An `ask` is the same as a `put`, but not all or nothing, which joining another file can't be.
        if ([what hasPrefix:@"put"] || [what hasPrefix:@"ask"]) { put(what.length > 4 ? [what substringFromIndex:4] : @"", sql, with, [what hasPrefix:@"put"]); return 1; }
        if ([what isEqualToString:@"has"]) return rn_copy_has(with[0]);
        if ([what isEqualToString:@"room"]) {
            // Counted behind the scenes, as this must not wait for what is being written.
            if (g_pics < 0) dispatch_async(g_line, ^{ @autoreleasepool { count_pics(); } });
            long long pics = MAX(g_pics, 0);
            give_text([NSString stringWithFormat:@"%lld %lld %lld", db_size(), pics, room_left()]);
            return 1;
        }
        if ([what isEqualToString:@"clear"] || [what isEqualToString:@"shut"]) {
            BOOL again = [what isEqualToString:@"clear"];
            __block int32_t ok = 1;
            g_gen += 1;
            g_paused = YES;
            dispatch_sync(g_line, ^{
                shut();
                if (!again) { set_dir(nil); return; }
                drop_files();
                [NSFileManager.defaultManager removeItemAtPath:pic_dir() error:nil];
                g_pics = -1;
                BOOL made = NO;
                ok = open_copy(&made);
            });
            @synchronized(g_said) { [g_said removeAllObjects]; }
            return ok;
        }
        if (!g_read) return 0;
        NSMutableData *out = [NSMutableData data];
        int rc = run(g_read, sql, with, out);
        if (rc != SQLITE_OK) {
            give_text(@(sqlite3_errmsg(g_read)));
            if (sqlite3_db_filename(g_read, "n")) (void)sqlite3_exec(g_read, "detach database n", NULL, NULL, NULL);
            return -1;
        }
        if (sqlite3_db_filename(g_read, "n")) (void)sqlite3_exec(g_read, "detach database n", NULL, NULL, NULL);
        rn_give(out);
        return 1;
    }
}
