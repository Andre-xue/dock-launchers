#import "DLUpdateEngine.h"
#import <sys/stat.h>
#import <unistd.h>

static NSString *const DLUpdateSkippedKey = @"centerAppUpdateSkipped";
static NSString *const DLUpdateBackupFolder = @"Backups";

#pragma mark - helpers

static NSString *DLSupportDir(void) {
    static NSString *dir = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/DockLaunchers"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    });
    return dir;
}

static NSString *DLBrewCatalogPath(void) {
    return [DLSupportDir() stringByAppendingPathComponent:@"brew_catalog.json"];
}


static NSString *DLGroupListsDir(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *cands = @[
        [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/DockLaunchers.noindex/lists"],
        [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/DockLaunchers/lists"],
        [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/DockLaunchers 分组/lists"],
    ];
    for (NSString *p in cands) {
        if ([fm fileExistsAtPath:p]) return p;
    }
    return cands.firstObject;
}

static NSString *DLSharedUpdatesPath(void) {
    return [DLSupportDir() stringByAppendingPathComponent:@"app_updates.json"];
}

static NSString *DLTrim(NSString *s) {
    if (![s isKindOfClass:[NSString class]]) return @"";
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *DLTrimVersion(NSString *v) {
    v = DLTrim(v);
    if (v.length > 1 && [v.lowercaseString hasPrefix:@"v"]) v = [v substringFromIndex:1];
    return v;
}

static NSComparisonResult DLCompareVersions(NSString *a, NSString *b) {
    a = DLTrimVersion(a);
    b = DLTrimVersion(b);
    if (!a.length && !b.length) return NSOrderedSame;
    if (!a.length) return NSOrderedAscending;
    if (!b.length) return NSOrderedDescending;
    return [a compare:b options:NSCaseInsensitiveSearch | NSNumericSearch];
}

static NSString *DLSystemVersion(void) {
    NSOperatingSystemVersion v = [NSProcessInfo processInfo].operatingSystemVersion;
    return [NSString stringWithFormat:@"%ld.%ld.%ld", (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion];
}

static BOOL DLIsAppleSilicon(void) {
#if defined(__arm64__)
    return YES;
#else
    return NO;
#endif
}

static NSDictionary *DLInfoPlist(NSString *appPath) {
    if (!appPath.length) return @{};
    NSString *p = [appPath stringByAppendingPathComponent:@"Contents/Info.plist"];
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
    return [d isKindOfClass:[NSDictionary class]] ? d : @{};
}

static BOOL DLIsInstallableArchive(NSString *url) {
    if (![url isKindOfClass:[NSString class]] || !url.length) return NO;
    NSURL *u = [NSURL URLWithString:url];
    NSString *scheme = u.scheme.lowercaseString;
    if (!([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) return NO;
    NSString *lower = u.path.lowercaseString;
    return [lower hasSuffix:@".dmg"] || [lower hasSuffix:@".zip"] || [lower hasSuffix:@".tar.gz"] ||
           [lower hasSuffix:@".tgz"] || [lower hasSuffix:@".tar.xz"];
}

static NSString *DLRunCommand(NSString *launchPath, NSArray<NSString *> *args, NSDictionary<NSString *, NSString *> *extraEnv,
                              NSTimeInterval timeout, NSInteger *outStatus) {
    if (outStatus) *outStatus = -1;
    if (!launchPath.length || ![[NSFileManager defaultManager] isExecutableFileAtPath:launchPath]) return nil;
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = launchPath;
    task.arguments = args ?: @[];
    NSMutableDictionary *env = [[[NSProcessInfo processInfo] environment] mutableCopy];
    if (extraEnv.count) [env addEntriesFromDictionary:extraEnv];
    task.environment = env;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    NSMutableData *acc = [NSMutableData data];
    pipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *h) {
        NSData *d = h.availableData;
        if (d.length) @synchronized (acc) { [acc appendData:d]; }
    };
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    task.terminationHandler = ^(NSTask *t) { dispatch_semaphore_signal(sem); };
    @try {
        [task launch];
    } @catch (NSException *e) {
        return nil;
    }
    long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    if (waited != 0) {
        @try { [task terminate]; } @catch (NSException *e) {}
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
        pipe.fileHandleForReading.readabilityHandler = nil;
        return nil;
    }
    pipe.fileHandleForReading.readabilityHandler = nil;
    NSData *rest = [pipe.fileHandleForReading readDataToEndOfFile];
    if (rest.length) @synchronized (acc) { [acc appendData:rest]; }
    if (outStatus) *outStatus = task.terminationStatus;
    return [[NSString alloc] initWithData:acc encoding:NSUTF8StringEncoding] ?: @"";
}

static NSString *DLFindAppInDirectory(NSString *root) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([root.pathExtension isEqualToString:@"app"]) return root;
    NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:[NSURL fileURLWithPath:root]
                                  includingPropertiesForKeys:nil
                                                     options:0
                                                errorHandler:nil];
    for (NSURL *u in en) {
        if ([u.pathExtension isEqualToString:@"app"]) {
            NSString *rel = [u.path substringFromIndex:root.length];
            if (rel.pathComponents.count <= 3) return u.path;
        }
    }
    return nil;
}

static NSString *DLExtractApp(NSString *archive, NSString *dest, NSString **err) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *lower = archive.lowercaseString;
    if ([lower hasSuffix:@".dmg"]) {
        NSString *mnt = [dest stringByAppendingPathComponent:@"mnt"];
        [fm createDirectoryAtPath:mnt withIntermediateDirectories:YES attributes:nil error:NULL];
        NSInteger st = 0;
        DLRunCommand(@"/usr/bin/hdiutil", @[@"attach", @"-nobrowse", @"-readonly", @"-mountpoint", mnt, archive], nil, 180, &st);
        if (st != 0) {
            if (err) *err = @"无法挂载 DMG";
            return nil;
        }
        @try {
            NSString *app = DLFindAppInDirectory(mnt);
            if (!app) {
                if (err) *err = @"DMG 中没有找到 App";
                return nil;
            }
            NSString *dst = [dest stringByAppendingPathComponent:app.lastPathComponent];
            NSInteger st2 = 0;
            DLRunCommand(@"/usr/bin/ditto", @[app, dst], nil, 900, &st2);
            if (st2 != 0) {
                if (err) *err = @"复制 App 失败";
                return nil;
            }
            return dst;
        } @finally {
            DLRunCommand(@"/usr/bin/hdiutil", @[@"detach", mnt, @"-force"], nil, 60, NULL);
        }
    }
    NSString *cmd = nil;
    NSArray<NSString *> *args = nil;
    if ([lower hasSuffix:@".zip"]) {
        cmd = @"/usr/bin/ditto";
        args = @[@"-x", @"-k", archive, dest];
    } else if ([lower hasSuffix:@".tar.gz"] || [lower hasSuffix:@".tgz"]) {
        cmd = @"/usr/bin/tar";
        args = @[@"-xzf", archive, @"-C", dest];
    } else if ([lower hasSuffix:@".tar.xz"]) {
        cmd = @"/usr/bin/tar";
        args = @[@"-xJf", archive, @"-C", dest];
    } else {
        if (err) *err = @"不支持的安装包格式";
        return nil;
    }
    NSInteger st = 0;
    DLRunCommand(cmd, args, nil, 900, &st);
    if (st != 0) {
        if (err) *err = @"解压失败";
        return nil;
    }
    NSString *app = DLFindAppInDirectory(dest);
    if (!app && err) *err = @"安装包中没有找到 App";
    return app;
}

static BOOL DLValidateApp(NSString *app, DLUpdateItem *item, NSString **msg) {
    NSDictionary *plist = DLInfoPlist(app);
    NSString *bid = plist[@"CFBundleIdentifier"];
    if (item.bundleID.length && bid.length && ![bid isEqualToString:item.bundleID]) {
        if (msg) *msg = @"安装包中的应用标识不匹配";
        return NO;
    }
    NSString *nv = plist[@"CFBundleVersion"] ?: plist[@"CFBundleShortVersionString"];
    if (!nv.length) {
        if (msg) *msg = @"安装包版本信息缺失";
        return NO;
    }
    if (item.availableBuild.length && DLCompareVersions(nv, item.availableBuild) == NSOrderedAscending) {
        if (msg) *msg = @"下载到的版本低于预期";
        return NO;
    }
    NSInteger st = 0;
    NSString *out = DLRunCommand(@"/usr/bin/codesign", @[@"--verify", @"--deep", @"--strict", app], nil, 120, &st);
    if (st != 0) {
        NSString *tail = out.length > 160 ? [out substringFromIndex:out.length - 160] : out;
        if (msg) *msg = [NSString stringWithFormat:@"签名校验失败：%@", DLTrim(tail)];
        return NO;
    }
    return YES;
}

static BOOL DLReplaceApp(NSString *src, NSString *dest, DLUpdateItem *item, NSString **msg) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *parent = dest.stringByDeletingLastPathComponent;
    if (access(parent.fileSystemRepresentation, W_OK) != 0) {
        if (msg) *msg = @"没有写入权限，无法安装";
        return NO;
    }
    NSString *key = item.bundleID.length ? item.bundleID : dest.lastPathComponent;
    NSString *backupDir = [[DLSupportDir() stringByAppendingPathComponent:DLUpdateBackupFolder] stringByAppendingPathComponent:key];
    [fm createDirectoryAtPath:backupDir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *stamp = [df stringFromDate:[NSDate date]];
    NSString *ver = item.installedVersion.length ? item.installedVersion : @"old";
    NSString *backup = [backupDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@.app", ver, stamp]];
    if ([fm fileExistsAtPath:backup]) backup = [backupDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@-1.app", ver, stamp]];

    NSError *e = nil;
    if (![fm moveItemAtPath:dest toPath:backup error:&e]) {
        NSInteger st = 0;
        DLRunCommand(@"/usr/bin/ditto", @[dest, backup], nil, 900, &st);
        if (st != 0) {
            if (msg) *msg = @"备份旧版本失败";
            return NO;
        }
        if (![fm removeItemAtPath:dest error:&e]) {
            if (msg) *msg = @"删除旧版本失败";
            return NO;
        }
    }
    NSInteger st = 0;
    DLRunCommand(@"/usr/bin/ditto", @[src, dest], nil, 1200, &st);
    if (st != 0 || ![fm fileExistsAtPath:dest]) {
        [fm removeItemAtPath:dest error:NULL];
        [fm moveItemAtPath:backup toPath:dest error:NULL];
        if (msg) *msg = @"安装新版本失败，已回滚";
        return NO;
    }
    DLRunCommand(@"/usr/bin/xattr", @[@"-dr", @"com.apple.quarantine", dest], nil, 90, NULL);
    DLRunCommand(@"/usr/bin/touch", @[dest], nil, 10, NULL);

    NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:backupDir error:NULL];
    if (files.count > 3) {
        NSArray *sorted = [files sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [a compare:b];
        }];
        for (NSUInteger i = 0; i + 3 < sorted.count; i++) {
            [fm removeItemAtPath:[backupDir stringByAppendingPathComponent:sorted[i]] error:NULL];
        }
    }
    return YES;
}

#pragma mark - appcast parser

@interface DLAppcastParser : NSObject <NSXMLParserDelegate>
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *items;
@property (nonatomic, strong) NSMutableDictionary *current;
@property (nonatomic, strong) NSMutableString *text;
@end

@implementation DLAppcastParser

- (instancetype)init {
    if ((self = [super init])) {
        _items = [NSMutableArray array];
        _text = [NSMutableString string];
    }
    return self;
}

- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI
 qualifiedName:(NSString *)qName attributes:(NSDictionary<NSString *, NSString *> *)attributeDict {
    NSString *name = elementName.lowercaseString;
    if ([name isEqualToString:@"item"]) {
        self.current = [NSMutableDictionary dictionary];
        [self.text setString:@""];
        return;
    }
    if (!self.current) return;
    if ([name isEqualToString:@"enclosure"]) {
        for (NSString *k in attributeDict) {
            NSString *lk = k.lowercaseString;
            NSString *v = attributeDict[k];
            if ([lk isEqualToString:@"url"] || [lk hasSuffix:@":url"] || [lk isEqualToString:@"fileurl"]) {
                self.current[@"url"] = v;
            } else if ([lk hasSuffix:@"arm64url"]) {
                self.current[@"arm64Url"] = v;
            } else if ([lk hasSuffix:@"shortversionstring"]) {
                self.current[@"shortVersion"] = v;
            } else if ([lk hasSuffix:@"minimumsystemversion"]) {
                self.current[@"minSystem"] = v;
            } else if ([lk hasSuffix:@":version"]) {
                self.current[@"version"] = v;
            }
        }
    }
    [self.text setString:@""];
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    if (string.length) [self.text appendString:string];
}

- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI
 qualifiedName:(NSString *)qName {
    NSString *name = elementName.lowercaseString;
    if ([name isEqualToString:@"item"]) {
        if (self.current) [self.items addObject:self.current];
        self.current = nil;
        return;
    }
    if (!self.current) return;
    NSString *t = DLTrim(self.text);
    if ([name isEqualToString:@"version"]) {
        if (t.length) self.current[@"version"] = t;
    } else if ([name isEqualToString:@"shortversionstring"]) {
        if (t.length) self.current[@"shortVersion"] = t;
    } else if ([name isEqualToString:@"minimumsystemversion"]) {
        if (t.length) self.current[@"minSystem"] = t;
    } else if ([name isEqualToString:@"channel"]) {
        if (t.length) self.current[@"channel"] = t;
    } else if ([name isEqualToString:@"title"]) {
        if (t.length) self.current[@"title"] = t;
    } else if ([name isEqualToString:@"pubdate"]) {
        if (t.length) self.current[@"pubDate"] = t;
    }
    [self.text setString:@""];
}

@end

#pragma mark - item

@implementation DLUpdateItem

- (NSString *)identifier {
    return self.bundleID.length ? self.bundleID : self.path;
}

- (NSString *)sourceText {
    switch (self.source) {
        case DLUpdateSourceSparkle: return @"Sparkle";
        case DLUpdateSourceHomebrew: return @"Homebrew";
        case DLUpdateSourceAppStore: return @"App Store";
        default: return @"";
    }
}

- (NSString *)versionText {
    if (!self.installedVersion.length) return self.availableVersion.length ? [NSString stringWithFormat:@"→ %@", self.availableVersion] : @"";
    if (self.hasUpdate && self.availableVersion.length && ![self.availableVersion isEqualToString:self.installedVersion]) {
        return [NSString stringWithFormat:@"%@ → %@", self.installedVersion, self.availableVersion];
    }
    return self.installedVersion;
}

@end

#pragma mark - engine

@interface DLUpdateEngine ()
@property (nonatomic, strong) dispatch_queue_t workQueue;
@property (nonatomic, strong) NSMutableArray<DLUpdateItem *> *mutableItems;
@property (nonatomic, strong) NSMutableArray<NSString *> *logCache;
@property (nonatomic, assign) BOOL checkingFlag;
@property (nonatomic, assign) BOOL installingAllFlag;
@property (nonatomic, assign) BOOL notifyScheduled;
@property (nonatomic, strong) NSMutableSet<NSString *> *scannedPaths;
@property (nonatomic, strong) NSDictionary *brewCatalogByApp;
@property (nonatomic, strong) NSDictionary *brewCatalogByBundle;
@property (nonatomic, assign) NSTimeInterval brewCatalogStamp;
@property (nonatomic, assign) BOOL catalogFetching;
@end

@implementation DLUpdateEngine

+ (instancetype)sharedEngine {
    static DLUpdateEngine *engine = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ engine = [[DLUpdateEngine alloc] init]; });
    return engine;
}

- (instancetype)init {
    if ((self = [super init])) {
        _workQueue = dispatch_queue_create("com.docklaunchers.update-engine", DISPATCH_QUEUE_SERIAL);
        _mutableItems = [NSMutableArray array];
        _logCache = [NSMutableArray array];
    }
    return self;
}

- (BOOL)busy {
    return self.checkingFlag || self.installingAllFlag;
}

- (NSString *)brewPath {
    if (_brewPath.length) return _brewPath;
    NSArray<NSString *> *cands = @[@"/opt/homebrew/bin/brew", @"/usr/local/bin/brew", @"/home/linuxbrew/.linuxbrew/bin/brew"];
    for (NSString *p in cands) {
        if ([[NSFileManager defaultManager] isExecutableFileAtPath:p]) {
            _brewPath = p;
            return p;
        }
    }
    return nil;
}

- (NSString *)masPath {
    NSArray<NSString *> *cands = @[@"/opt/homebrew/bin/mas", @"/usr/local/bin/mas", @"/usr/bin/mas"];
    for (NSString *p in cands) {
        if ([[NSFileManager defaultManager] isExecutableFileAtPath:p]) return p;
    }
    return nil;
}

- (NSArray<DLUpdateItem *> *)snapshotItems {
    return [self.mutableItems copy];
}

- (NSInteger)updateCount {
    NSInteger n = 0;
    for (DLUpdateItem *i in self.mutableItems) if (i.hasUpdate && !i.skipped) n++;
    return n;
}

- (NSMutableSet<NSString *> *)skippedIdentifiers {
    NSArray *arr = [[NSUserDefaults standardUserDefaults] arrayForKey:DLUpdateSkippedKey];
    NSMutableSet *set = [NSMutableSet set];
    for (id v in arr) if ([v isKindOfClass:[NSString class]]) [set addObject:v];
    return set;
}

- (void)reloadItems {
    NSMutableArray<DLUpdateItem *> *list = [NSMutableArray array];
    NSMutableDictionary<NSString *, DLUpdateItem *> *byPath = [NSMutableDictionary dictionary];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = DLGroupListsDir();
    NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:dir error:NULL];
    NSMutableSet<NSString *> *skipped = [self skippedIdentifiers];
    NSArray<NSString *> *sortedFiles = [files sortedArrayUsingSelector:@selector(localizedStandardCompare:)];

    for (NSString *file in sortedFiles) {
        if (![file.pathExtension.lowercaseString isEqualToString:@"txt"]) continue;
        NSString *group = file.stringByDeletingPathExtension;
        NSString *content = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:file]
                                                     encoding:NSUTF8StringEncoding error:NULL];
        if (!content.length) continue;
        for (NSString *raw in [content componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            NSString *line = DLTrim(raw);
            if (!line.length || [line hasPrefix:@"#"]) continue;
            NSRange bar = [line rangeOfString:@"|"];
            if (bar.location == NSNotFound) continue;
            NSString *name = DLTrim([line substringToIndex:bar.location]);
            NSString *path = DLTrim([line substringFromIndex:bar.location + 1]);
            path = [path stringByExpandingTildeInPath];
            if (![path isAbsolutePath]) {
                NSString *cand = [@"/Applications" stringByAppendingPathComponent:path];
                NSString *cand2 = [NSHomeDirectory() stringByAppendingPathComponent:[@"Applications/" stringByAppendingString:path]];
                if ([fm fileExistsAtPath:cand]) path = cand;
                else if ([fm fileExistsAtPath:cand2]) path = cand2;
            }
            if (![path hasPrefix:@"/"] || ![fm fileExistsAtPath:path]) continue;
            if ([path hasPrefix:@"/System/"]) continue;
            DLUpdateItem *exist = byPath[path];
            if (exist) {
                if (group.length && ![exist.groupsText containsString:group]) {
                    exist.groupsText = exist.groupsText.length ? [exist.groupsText stringByAppendingFormat:@" · %@", group] : group;
                }
                continue;
            }
            DLUpdateItem *item = [[DLUpdateItem alloc] init];
            item.path = path;
            NSDictionary *plist = DLInfoPlist(path);
            item.bundleID = plist[@"CFBundleIdentifier"] ?: @"";
            if ([item.bundleID hasPrefix:@"com.apple."]) continue;
            if ([item.bundleID isEqualToString:@"com.docklaunchers.center"]) continue;
            item.name = name.length ? name : [path.lastPathComponent stringByDeletingPathExtension];
            item.installedVersion = plist[@"CFBundleShortVersionString"] ?: @"";
            item.installedBuild = plist[@"CFBundleVersion"] ?: @"";
            item.feedURL = plist[@"SUFeedURL"] ?: plist[@"SUUpdateFeedURL"] ?: @"";
            if (![item.feedURL.lowercaseString hasPrefix:@"http"]) item.feedURL = @"";
            item.icon = [[NSWorkspace sharedWorkspace] iconForFile:path];
            item.icon.size = NSMakeSize(32, 32);
            item.groupsText = group;
            item.detail = @"尚未检查";
            item.skipped = [skipped containsObject:item.identifier];
            item.running = [NSRunningApplication runningApplicationsWithBundleIdentifier:item.bundleID].count > 0;
            byPath[path] = item;
            [list addObject:item];
        }
    }
    self.mutableItems = list;
    [self notify];
}

#pragma mark - notify & log

- (void)notify {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.notifyScheduled) return;
        self.notifyScheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            self.notifyScheduled = NO;
            if (self.onChange) self.onChange();
        });
    });
}

- (NSString *)logFilePath {
    return [DLSupportDir() stringByAppendingPathComponent:@"updates.log"];
}

- (void)logLine:(NSString *)line {
    if (!line.length) return;
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *entry = [NSString stringWithFormat:@"[%@] %@", [df stringFromDate:[NSDate date]], line];
    @synchronized (self.logCache) {
        [self.logCache addObject:entry];
        while (self.logCache.count > 500) [self.logCache removeObjectAtIndex:0];
    }
    NSString *path = [self logFilePath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (fh) {
        @try {
            [fh seekToEndOfFile];
            [fh writeData:[[entry stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        } @catch (NSException *e) {}
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onLog) self.onLog(entry);
    });
}

- (NSArray<NSString *> *)recentLogLines:(NSInteger)count {
    @synchronized (self.logCache) {
        NSUInteger n = MIN((NSUInteger)MAX(count, 0), self.logCache.count);
        return [self.logCache subarrayWithRange:NSMakeRange(self.logCache.count - n, n)];
    }
}

- (void)loadCachedUpdates {
    NSData *data = [NSData dataWithContentsOfFile:DLSharedUpdatesPath()];
    if (!data.length) return;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    NSArray *ups = [obj isKindOfClass:[NSDictionary class]] ? obj[@"updates"] : nil;
    if (![ups isKindOfClass:[NSArray class]]) return;
    for (NSDictionary *u in ups) {
        if (![u isKindOfClass:[NSDictionary class]]) continue;
        NSString *path = u[@"path"];
        if (!path.length) continue;
        for (DLUpdateItem *it in self.mutableItems) {
            if (![it.path isEqualToString:path]) continue;
            NSString *src = u[@"source"] ?: @"";
            it.hasUpdate = YES;
            it.availableVersion = u[@"version"] ?: @"";
            if ([src isEqualToString:@"Sparkle"]) it.source = DLUpdateSourceSparkle;
            else if ([src isEqualToString:@"Homebrew"]) it.source = DLUpdateSourceHomebrew;
            else if ([src isEqualToString:@"App Store"]) it.source = DLUpdateSourceAppStore;
            it.detail = src.length ? src : @"有可用更新";
            if (u[@"auto"] != nil) it.autoInstallable = [u[@"auto"] boolValue];
            else it.autoInstallable = (it.source == DLUpdateSourceSparkle || it.source == DLUpdateSourceAppStore);
            break;
        }
    }
}

#pragma mark - check

- (void)checkForUpdatesWithCompletion:(void (^)(void))completion {
    if (self.busy) {
        if (completion) completion();
        return;
    }
    self.checkingFlag = YES;
    [self logLine:@"开始检查 Dock 分组应用更新"];
    [self reloadItems];
    [self loadCachedUpdates];
    self.scannedPaths = [NSMutableSet set];
    for (DLUpdateItem *item in self.mutableItems) {
        item.checking = YES;
        if (!item.hasUpdate) {
            item.availableVersion = @"";
            item.availableBuild = @"";
            item.downloadURL = @"";
            item.source = DLUpdateSourceUnknown;
            item.detail = @"检查中…";
        }
        item.progress = 0;
    }
    NSDictionary *catApp = nil, *catBundle = nil;
    [self loadBrewCatalogCacheIntoAppMap:&catApp bundleMap:&catBundle];
    [self applyBrewCatalogAppMap:catApp bundleMap:catBundle];
    [self refreshBrewCatalogIfNeeded];
    [self notify];
    __weak typeof(self) weakSelf = self;
    dispatch_group_t group = dispatch_group_create();

    dispatch_group_enter(group);
    dispatch_async(self.workQueue, ^{
        NSDictionary *brewMap = [weakSelf brewUpdatesMap];
        NSDictionary *masMap = [weakSelf masUpdatesMap];
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) s = weakSelf;
            if (!s) return;
            [s applyBrewMap:brewMap];
            [s applyMasMap:masMap];
            [s notify];
            dispatch_group_leave(group);
        });
    });

    dispatch_group_enter(group);
    [self startSparkleChecksWithCompletion:^{
        dispatch_group_leave(group);
    }];

    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        typeof(self) s = weakSelf;
        if (!s || !s.checkingFlag) return;
        [s finalizeCheck];
        if (completion) completion();
    });
}

- (void)startSparkleChecksWithCompletion:(void (^)(void))completion {
    NSMutableArray<DLUpdateItem *> *feeds = [NSMutableArray array];
    for (DLUpdateItem *item in self.mutableItems) {
        if (item.hasUpdate) continue;
        if (item.feedURL.length) [feeds addObject:item];
    }
    if (!feeds.count) {
        if (completion) completion();
        return;
    }
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 8;
    cfg.timeoutIntervalForResource = 15;
    cfg.HTTPMaximumConnectionsPerHost = 4;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_group_t group = dispatch_group_create();
    __block BOOL finished = NO;
    void (^finish)(void) = ^{
        if (finished) return;
        finished = YES;
        [session invalidateAndCancel];
        if (completion) completion();
    };
    for (DLUpdateItem *item in feeds) {
        dispatch_group_enter(group);
        NSURL *url = [NSURL URLWithString:item.feedURL];
        NSURLRequest *req = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:8];
        NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
            NSDictionary *entry = nil;
            NSString *err = nil;
            if (data.length) {
                entry = [self bestAppcastEntry:data error:&err];
            } else {
                err = error.localizedDescription.length ? error.localizedDescription : @"没有响应";
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (finished) { dispatch_group_leave(group); return; }
                [self applySparkleEntry:entry error:err toItem:item];
                dispatch_group_leave(group);
            });
        }];
        [task resume];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        finish();
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        finish();
    });
}

- (void)reportProgress:(double)p forItem:(DLUpdateItem *)item {
    dispatch_async(dispatch_get_main_queue(), ^{
        item.progress = p;
        if (self.onItemProgress) self.onItemProgress(item);
    });
}

- (NSDictionary *)bestAppcastEntry:(NSData *)data error:(NSString **)err {
    DLAppcastParser *parser = [[DLAppcastParser alloc] init];
    NSXMLParser *xml = [[NSXMLParser alloc] initWithData:data];
    xml.shouldProcessNamespaces = YES;
    xml.delegate = parser;
    if (![xml parse]) {
        if (err) *err = @"appcast 解析失败";
        return nil;
    }
    NSDictionary *best = nil;
    NSString *bestKey = nil;
    for (NSDictionary *e in parser.items) {
        NSString *minSys = e[@"minSystem"];
        if (minSys.length && DLCompareVersions(DLSystemVersion(), minSys) == NSOrderedAscending) continue;
        NSString *channel = e[@"channel"];
        if (channel.length) {
            NSString *lc = channel.lowercaseString;
            if ([lc containsString:@"beta"] || [lc containsString:@"alpha"] || [lc containsString:@"dev"]) continue;
        }
        NSString *ver = e[@"version"];
        NSString *shortV = e[@"shortVersion"];
        if (!ver.length && !shortV.length) continue;
        NSString *key = ver.length ? ver : shortV;
        if (!best || DLCompareVersions(key, bestKey) == NSOrderedDescending) {
            best = e;
            bestKey = key;
        }
    }
    if (!best && err) *err = @"appcast 中没有可用版本";
    return best;
}

- (void)applySparkleEntry:(NSDictionary *)entry error:(NSString *)err toItem:(DLUpdateItem *)item {
    item.checking = NO;
    if (item.path) [self.scannedPaths addObject:item.path];
    if (!entry) {
        item.detail = err.length ? [@"检查失败：" stringByAppendingString:err] : @"检查失败";
        return;
    }
    NSString *bestBuild = entry[@"version"];
    NSString *bestShort = entry[@"shortVersion"];
    NSString *curBuild = item.installedBuild.length ? item.installedBuild : item.installedVersion;
    NSString *curShort = item.installedVersion;
    BOOL newer = NO;
    if (bestBuild.length) {
        NSComparisonResult r = DLCompareVersions(bestBuild, curBuild);
        if (r == NSOrderedDescending) newer = YES;
        else if (r == NSOrderedSame && bestShort.length && curShort.length &&
                 DLCompareVersions(bestShort, curShort) == NSOrderedDescending) newer = YES;
    } else if (bestShort.length) {
        newer = DLCompareVersions(bestShort, curShort) == NSOrderedDescending;
    }
    item.source = DLUpdateSourceSparkle;
    if (!newer) {
        item.hasUpdate = NO;
        item.availableVersion = @"";
        item.availableBuild = @"";
        item.detail = @"已是最新";
        return;
    }
    NSString *url = DLIsAppleSilicon() && [entry[@"arm64Url"] length] ? entry[@"arm64Url"] : entry[@"url"];
    item.hasUpdate = YES;
    item.availableVersion = bestShort.length ? bestShort : bestBuild;
    item.availableBuild = bestBuild;
    item.downloadURL = url ?: @"";
    item.autoInstallable = DLIsInstallableArchive(url);
    item.detail = item.autoInstallable ? @"Sparkle" : @"需手动安装";
}

- (void)writeSharedState {
    NSMutableArray<NSDictionary *> *updates = [NSMutableArray array];
    for (DLUpdateItem *item in self.mutableItems) {
        if (!item.hasUpdate || item.skipped) continue;
        [updates addObject:@{@"bundleID": item.bundleID ?: @"",
                             @"path": item.path ?: @"",
                             @"name": item.name ?: @"",
                             @"version": item.availableVersion ?: @"",
                             @"source": item.sourceText ?: @"",
                             @"auto": @(item.autoInstallable)}];
    }
    NSDictionary *root = @{@"generatedAt": @([[NSDate date] timeIntervalSince1970]),
                           @"updates": updates};
    NSData *json = [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
    [json writeToFile:DLSharedUpdatesPath() atomically:YES];
    [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@"DockLaunchersUpdatesChanged"
                                                                   object:nil
                                                                 userInfo:nil
                                                       deliverImmediately:YES];
}

- (BOOL)appHasSelfUpdater:(NSString *)path {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *probes = @[
        @"Contents/Frameworks/Sparkle.framework",
        @"Contents/Frameworks/Squirrel.framework",
        @"Contents/Frameworks/Squirrel.framework/Versions/A/Resources/ShipIt",
        @"Contents/Resources/app-update.yml"
    ];
    for (NSString *rel in probes) {
        if ([fm fileExistsAtPath:[path stringByAppendingPathComponent:rel]]) return YES;
    }
    return NO;
}

- (NSString *)bestCatalogVersion:(NSString *)raw installed:(NSString *)installed {
    if (!raw.length || !installed.length) return nil;
    NSString *v = [[raw componentsSeparatedByString:@","] firstObject];
    v = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!v.length) return nil;
    unichar c = [v characterAtIndex:0];
    if (c < '0' || c > '9') return nil;
    NSInteger dotsV = [[v componentsSeparatedByString:@"."] count];
    NSInteger dotsI = [[installed componentsSeparatedByString:@"."] count];
    if (dotsV != dotsI) return nil;
    return DLCompareVersions(v, installed) == NSOrderedDescending ? v : nil;
}

static NSString *DLFirstCatalogVersion(NSString *raw) {
    NSString *v = [[raw componentsSeparatedByString:@","] firstObject] ?: @"";
    return [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

- (void)parseBrewCatalogData:(NSData *)data {
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![obj isKindOfClass:[NSArray class]]) return;
    NSMutableDictionary *byApp = [NSMutableDictionary dictionary];
    NSMutableDictionary *byBundle = [NSMutableDictionary dictionary];
    for (NSDictionary *cask in (NSArray *)obj) {
        if (![cask isKindOfClass:[NSDictionary class]]) continue;
        NSString *token = cask[@"token"];
        NSString *version = cask[@"version"];
        if (![token isKindOfClass:[NSString class]] || !token.length) continue;
        if (![version isKindOfClass:[NSString class]] || !version.length) continue;
        if ([token rangeOfString:@"@"].location != NSNotFound) continue;
        NSDictionary *entry = @{@"token": token, @"version": version};
        id arts = cask[@"artifacts"];
        if (![arts isKindOfClass:[NSArray class]]) continue;
        for (NSDictionary *art in (NSArray *)arts) {
            if (![art isKindOfClass:[NSDictionary class]]) continue;
            id appNames = art[@"app"];
            if ([appNames isKindOfClass:[NSArray class]]) {
                for (id a in (NSArray *)appNames) {
                    NSString *name = nil;
                    if ([a isKindOfClass:[NSString class]]) name = a;
                    else if ([a isKindOfClass:[NSDictionary class]]) name = a[@"target"] ?: a[@"source"];
                    if (![name isKindOfClass:[NSString class]] || !name.length) continue;
                    NSString *base = [[name lastPathComponent] lowercaseString];
                    if (base.length) {
                        NSDictionary *old = byApp[base];
                        if (!old || DLCompareVersions(DLFirstCatalogVersion(entry[@"version"]), DLFirstCatalogVersion(old[@"version"])) == NSOrderedDescending) byApp[base] = entry;
                    }
                }
            }
            id un = art[@"uninstall"];
            if ([un isKindOfClass:[NSArray class]]) {
                for (NSDictionary *u in (NSArray *)un) {
                    if (![u isKindOfClass:[NSDictionary class]]) continue;
                    id q = u[@"quit"];
                    NSArray *ids = [q isKindOfClass:[NSString class]] ? @[q] : ([q isKindOfClass:[NSArray class]] ? q : nil);
                    for (NSString *bid in ids) {
                        if (![bid isKindOfClass:[NSString class]] || !bid.length) continue;
                        NSDictionary *old = byBundle[bid];
                        if (!old || DLCompareVersions(DLFirstCatalogVersion(entry[@"version"]), DLFirstCatalogVersion(old[@"version"])) == NSOrderedDescending) byBundle[bid] = entry;
                    }
                }
            }
        }
    }
    self.brewCatalogByApp = byApp;
    self.brewCatalogByBundle = byBundle;
    self.brewCatalogStamp = [[NSDate date] timeIntervalSince1970];
}

- (void)loadBrewCatalogCacheIntoAppMap:(NSDictionary **)appMapOut bundleMap:(NSDictionary **)bundleMapOut {
    if (!self.brewCatalogByApp) {
        NSData *data = [NSData dataWithContentsOfFile:DLBrewCatalogPath()];
        if (data.length) [self parseBrewCatalogData:data];
    }
    if (appMapOut) *appMapOut = self.brewCatalogByApp;
    if (bundleMapOut) *bundleMapOut = self.brewCatalogByBundle;
}

- (void)refreshBrewCatalogIfNeeded {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (self.brewCatalogByApp && now - self.brewCatalogStamp < 86400) return;
    if (self.catalogFetching) return;
    self.catalogFetching = YES;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 60;
    cfg.timeoutIntervalForResource = 240;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://formulae.brew.sh/api/cask.json"]];
    req.timeoutInterval = 240;
    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (data.length > 1000000) {
            [data writeToFile:DLBrewCatalogPath() atomically:YES];
            [weakSelf parseBrewCatalogData:data];
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf notify]; });
        }
        weakSelf.catalogFetching = NO;
        [session finishTasksAndInvalidate];
    }];
    [task resume];
}

- (void)applyBrewCatalogAppMap:(NSDictionary *)appMap bundleMap:(NSDictionary *)bundleMap {

    if (!appMap.count) return;
    for (DLUpdateItem *item in self.mutableItems) {
        if (item.skipped) continue;
        if (item.hasUpdate && item.autoInstallable) continue;
        if (!item.installedVersion.length) continue;
        NSString *base = [[item.path lastPathComponent] lowercaseString];
        NSDictionary *entry = base.length ? appMap[base] : nil;
        if (!entry && item.bundleID.length) entry = bundleMap[item.bundleID];
        if (!entry) continue;
        NSString *v = [self bestCatalogVersion:entry[@"version"] installed:item.installedVersion];
        if (!v) {
            if (item.source == DLUpdateSourceHomebrew && !item.autoInstallable) {
                item.hasUpdate = NO;
                item.availableVersion = @"";
                item.detail = @"已是最新";
            }
            continue;
        }
        item.availableVersion = v;
        item.availableBuild = @"";
        item.source = DLUpdateSourceHomebrew;
        item.caskName = entry[@"token"] ?: @"";
        item.autoInstallable = NO;
        item.hasUpdate = YES;
        [self.scannedPaths addObject:item.path];
        item.detail = [self appHasSelfUpdater:item.path] ? @"Homebrew 目录 · 在线更新" : @"Homebrew 目录";
    }
}

- (void)finalizeCheck {
    for (DLUpdateItem *item in self.mutableItems) {
        item.checking = NO;
        item.running = [NSRunningApplication runningApplicationsWithBundleIdentifier:item.bundleID].count > 0;
        if (![self.scannedPaths containsObject:item.path]) {
            item.hasUpdate = NO;
            item.availableVersion = @"";
            item.availableBuild = @"";
            item.downloadURL = @"";
            item.source = DLUpdateSourceUnknown;
        }
        if (item.source == DLUpdateSourceUnknown) item.detail = @"无自动更新源";
    }
    self.checkingFlag = NO;
    NSInteger n = [self updateCount];
    [self logLine:[NSString stringWithFormat:@"检查完成：%lu 个应用，%ld 个可更新", (unsigned long)self.mutableItems.count, (long)n]];
    [self writeSharedState];
    [self notify];
}

#pragma mark - homebrew / mas

- (NSDictionary *)brewUpdatesMap {
    NSString *brew = self.brewPath;
    if (!brew) return @{};
    NSDictionary *env = @{@"HOMEBREW_NO_AUTO_UPDATE": @"1", @"HOMEBREW_NO_ANALYTICS": @"1",
                          @"HOMEBREW_NO_ENV_HINTS": @"1", @"NONINTERACTIVE": @"1"};
    NSInteger st = 0;
    NSString *out = DLRunCommand(brew, @[@"list", @"--cask"], env, 30, &st);
    if (st != 0 || !out.length) return @{};
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    for (NSString *line in [out componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *t = DLTrim(line);
        if (t.length) [tokens addObject:t];
    }
    if (!tokens.count) return @{};

    NSMutableArray *infoArgs = [@[@"info", @"--json=v2", @"--cask"] mutableCopy];
    [infoArgs addObjectsFromArray:tokens];
    NSInteger st2 = 0;
    NSString *info = DLRunCommand(brew, infoArgs, env, 90, &st2);
    if (st2 != 0 || !info.length) return @{};
    id obj = [NSJSONSerialization JSONObjectWithData:[info dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    if (![obj isKindOfClass:[NSDictionary class]]) return @{};

    NSMutableDictionary<NSString *, NSString *> *appToToken = [NSMutableDictionary dictionary];
    for (NSDictionary *c in obj[@"casks"] ?: @[]) {
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        NSString *token = c[@"token"] ?: c[@"name"];
        if (!token.length) continue;
        appToToken[token.lowercaseString] = token;
        id artifacts = c[@"artifacts"];
        if ([artifacts isKindOfClass:[NSArray class]]) {
            for (id a in artifacts) {
                if (![a isKindOfClass:[NSDictionary class]]) continue;
                id apps = a[@"app"];
                if ([apps isKindOfClass:[NSArray class]]) {
                    for (NSString *an in apps) {
                        NSString *key = [[an stringByDeletingPathExtension] lowercaseString];
                        if (key.length) appToToken[key] = token;
                    }
                }
                id bin = a[@"binary"];
                if ([bin isKindOfClass:[NSString class]]) {
                    NSString *key = [[bin lastPathComponent] lowercaseString];
                    if (key.length) appToToken[key] = token;
                }
            }
        }
    }

    NSInteger st3 = 0;
    NSString *outd = DLRunCommand(brew, @[@"outdated", @"--cask", @"--json=v2"], env, 90, &st3);
    if (st3 != 0 || !outd.length) return @{};
    id oo = [NSJSONSerialization JSONObjectWithData:[outd dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    if (![oo isKindOfClass:[NSDictionary class]]) return @{};

    NSMutableDictionary *res = [NSMutableDictionary dictionary];
    for (NSDictionary *c in oo[@"casks"] ?: @[]) {
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        NSString *token = c[@"name"] ?: c[@"token"];
        NSString *newV = c[@"current_version"];
        if (!token.length || !newV.length) continue;
        NSString *oldV = @"";
        id iv = c[@"installed_versions"];
        if ([iv isKindOfClass:[NSArray class]] && [iv count]) oldV = [iv firstObject];
        NSDictionary *val = @{@"token": token, @"new": newV, @"old": oldV ?: @""};
        for (NSString *key in appToToken) {
            if ([appToToken[key] isEqualToString:token]) res[key] = val;
        }
        res[token.lowercaseString] = val;
    }
    return res;
}

- (void)applyBrewMap:(NSDictionary *)map {
    if (!map.count) return;
    for (DLUpdateItem *item in self.mutableItems) {
        if (item.hasUpdate) continue;
        NSString *base = [[item.path.lastPathComponent stringByDeletingPathExtension] lowercaseString];
        NSDictionary *r = map[base];
        if (!r) continue;
        if (item.path) [self.scannedPaths addObject:item.path];
        item.source = DLUpdateSourceHomebrew;
        item.caskName = r[@"token"];
        item.availableVersion = r[@"new"];
        item.hasUpdate = YES;
        item.autoInstallable = YES;
        item.detail = @"Homebrew";
    }
}

- (NSDictionary *)masUpdatesMap {
    NSString *mas = [self masPath];
    if (!mas) return @{};
    NSInteger st = 0;
    NSString *out = DLRunCommand(mas, @[@"outdated"], nil, 45, &st);
    if (st != 0 || !out.length) return @{};
    NSMutableDictionary *res = [NSMutableDictionary dictionary];
    for (NSString *line in [out componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *l = DLTrim(line);
        if (!l.length) continue;
        NSRange open = [l rangeOfString:@"("];
        if (open.location == NSNotFound) continue;
        NSString *left = DLTrim([l substringToIndex:open.location]);
        NSRange space = [left rangeOfString:@" "];
        if (space.location == NSNotFound) continue;
        NSString *idPart = DLTrim([left substringToIndex:space.location]);
        NSString *name = DLTrim([left substringFromIndex:space.location + 1]);
        if (![idPart integerValue] || !name.length) continue;
        NSRange close = [l rangeOfString:@")" options:NSBackwardsSearch];
        NSString *inside = close.location != NSNotFound ? [l substringWithRange:NSMakeRange(open.location + 1, close.location - open.location - 1)] : @"";
        NSString *newV = DLTrim(inside);
        NSRange arrow = [inside rangeOfString:@"->"];
        if (arrow.location != NSNotFound) newV = DLTrim([inside substringFromIndex:arrow.location + 2]);
        res[name.lowercaseString] = @{@"id": @([idPart integerValue]), @"new": newV};
    }
    return res;
}

- (void)applyMasMap:(NSDictionary *)map {
    if (!map.count) return;
    for (DLUpdateItem *item in self.mutableItems) {
        if (item.hasUpdate) continue;
        NSDictionary *r = map[item.name.lowercaseString];
        if (!r) {
            NSDictionary *plist = DLInfoPlist(item.path);
            NSString *display = [plist[@"CFBundleDisplayName"] lowercaseString];
            if (display.length) r = map[display];
        }
        if (!r) continue;
        if (item.path) [self.scannedPaths addObject:item.path];
        item.source = DLUpdateSourceAppStore;
        item.storeID = [r[@"id"] integerValue];
        item.availableVersion = r[@"new"];
        item.hasUpdate = YES;
        item.autoInstallable = item.storeID > 0;
        item.detail = @"App Store";
    }
}

#pragma mark - install

- (void)installItem:(DLUpdateItem *)item completion:(void (^)(BOOL, NSString *))completion {
    if (!item || item.installing) {
        if (completion) completion(NO, @"正在处理");
        return;
    }
    if (self.busy) {
        if (completion) completion(NO, @"正在检查更新");
        return;
    }
    [self performInstall:item completion:completion];
}

- (void)performInstall:(DLUpdateItem *)item completion:(void (^)(BOOL, NSString *))completion {
    item.installing = YES;
    item.progress = item.source == DLUpdateSourceHomebrew || item.source == DLUpdateSourceAppStore ? -1 : 0;
    item.detail = @"准备更新…";
    [self notify];
    if (self.onItemProgress) self.onItemProgress(item);
    [self logLine:[NSString stringWithFormat:@"开始更新 %@（%@ → %@）", item.name, item.installedVersion, item.availableVersion]];
    dispatch_async(self.workQueue, ^{
        NSString *message = nil;
        BOOL ok = NO;
        if (item.source == DLUpdateSourceHomebrew) {
            ok = [self brewUpgradeItem:item message:&message];
        } else if (item.source == DLUpdateSourceAppStore) {
            ok = [self masUpgradeItem:item message:&message];
        } else if (item.source == DLUpdateSourceSparkle) {
            ok = [self sparkleInstallItem:item message:&message];
        } else {
            message = @"该应用没有可用的自动更新来源";
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            item.installing = NO;
            if (ok) {
                item.hasUpdate = NO;
                item.installedVersion = item.availableVersion.length ? item.availableVersion : item.installedVersion;
                item.installedBuild = item.availableBuild.length ? item.availableBuild : item.installedBuild;
                item.detail = @"已更新";
                item.progress = 1;
                [self logLine:[NSString stringWithFormat:@"%@ 更新完成", item.name]];
                [self writeSharedState];
                [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@"DockLaunchersAppUpdated" object:nil userInfo:@{@"path": item.path ?: @""}];
            } else {
                item.progress = 0;
                item.detail = message.length ? message : @"更新失败";
                [self logLine:[NSString stringWithFormat:@"%@ 更新失败：%@", item.name, item.detail]];
            }
            [self notify];
            if (completion) completion(ok, message ?: item.detail);
        });
    });
}

- (void)installAllAvailableWithCompletion:(void (^)(NSInteger, NSInteger))completion {
    if (self.busy) {
        if (completion) completion(0, 0);
        return;
    }
    NSMutableArray<DLUpdateItem *> *targets = [NSMutableArray array];
    for (DLUpdateItem *item in self.mutableItems) {
        if (item.hasUpdate && item.autoInstallable && !item.skipped) [targets addObject:item];
    }
    if (!targets.count) {
        if (completion) completion(0, 0);
        return;
    }
    self.installingAllFlag = YES;
    __block NSInteger ok = 0;
    __block NSInteger failed = 0;
    __block NSUInteger index = 0;
    __block void (^next)(void) = nil;
    next = ^{
        if (index >= targets.count) {
            self.installingAllFlag = NO;
            [self logLine:[NSString stringWithFormat:@"批量更新结束：成功 %ld，失败 %ld", (long)ok, (long)failed]];
            [self notify];
            if (completion) completion(ok, failed);
            next = nil;
            return;
        }
        DLUpdateItem *item = targets[index++];
        if (!item.hasUpdate || item.skipped || !item.autoInstallable) {
            next();
            return;
        }
        [self performInstall:item completion:^(BOOL success, NSString *message) {
            if (success) ok++;
            else failed++;
            next();
        }];
    };
    next();
}

- (BOOL)brewUpgradeItem:(DLUpdateItem *)item message:(NSString **)msg {
    NSString *brew = self.brewPath;
    if (!brew || !item.caskName.length) {
        if (msg) *msg = @"未找到对应的 Homebrew cask";
        return NO;
    }
    NSString *old = item.installedVersion;
    [self updateItem:item detail:@"正在通过 Homebrew 升级…"];
    NSDictionary *env = @{@"HOMEBREW_NO_AUTO_UPDATE": @"1", @"HOMEBREW_NO_ANALYTICS": @"1", @"NONINTERACTIVE": @"1"};
    NSInteger st = 0;
    DLRunCommand(brew, @[@"upgrade", @"--cask", item.caskName], env, 2400, &st);
    if (st != 0) {
        if (msg) *msg = [NSString stringWithFormat:@"Homebrew 升级失败（退出码 %ld）", (long)st];
        return NO;
    }
    NSString *newV = DLInfoPlist(item.path)[@"CFBundleShortVersionString"];
    if (newV.length && old.length && [newV isEqualToString:old]) {
        if (msg) *msg = @"Homebrew 未能升级该应用（可能使用自带更新）";
        return NO;
    }
    return YES;
}

- (BOOL)masUpgradeItem:(DLUpdateItem *)item message:(NSString **)msg {
    NSString *mas = [self masPath];
    if (!mas || item.storeID <= 0) {
        if (msg) *msg = @"未找到 mas 或 App Store 信息";
        return NO;
    }
    [self updateItem:item detail:@"正在通过 App Store 升级…"];
    NSInteger st = 0;
    DLRunCommand(mas, @[@"upgrade", [@(item.storeID) stringValue]], nil, 2400, &st);
    if (st != 0) {
        if (msg) *msg = [NSString stringWithFormat:@"App Store 升级失败（退出码 %ld）", (long)st];
        return NO;
    }
    return YES;
}

- (void)updateItem:(DLUpdateItem *)item detail:(NSString *)detail {
    dispatch_async(dispatch_get_main_queue(), ^{
        item.detail = detail;
        [self notify];
    });
}

- (BOOL)sparkleInstallItem:(DLUpdateItem *)item message:(NSString **)msg {
    if (!DLIsInstallableArchive(item.downloadURL)) {
        if (msg) *msg = @"安装包格式不支持自动安装，请打开应用更新";
        return NO;
    }
    NSString *work = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"dlappupdate-%@", [[NSUUID UUID] UUIDString]]];
    [[NSFileManager defaultManager] createDirectoryAtPath:work withIntermediateDirectories:YES attributes:nil error:NULL];
    @try {
        [self updateItem:item detail:@"正在下载安装包…"];
        [self reportProgress:0 forItem:item];
        NSString *err = nil;
        NSURL *archive = [self downloadArchive:item.downloadURL into:work progress:^(double f) {
            [self reportProgress:f * 0.75 forItem:item];
        } error:&err];
        if (!archive) {
            if (msg) *msg = err.length ? err : @"下载失败";
            return NO;
        }
        [self reportProgress:0.8 forItem:item];
        [self updateItem:item detail:@"正在解压…"];
        NSString *extractDir = [work stringByAppendingPathComponent:@"extract"];
        NSString *app = DLExtractApp(archive.path, extractDir, &err);
        if (!app) {
            if (msg) *msg = err.length ? err : @"无法从安装包中找到 App";
            return NO;
        }
        [self reportProgress:0.9 forItem:item];
        [self updateItem:item detail:@"正在校验…"];
        if (!DLValidateApp(app, item, msg)) return NO;

        BOOL wasRunning = NO;
        [self terminateApp:item.bundleID wasRunning:&wasRunning];
        usleep(500000);
        [self reportProgress:0.96 forItem:item];
        [self updateItem:item detail:@"正在安装…"];
        if (!DLReplaceApp(app, item.path, item, msg)) return NO;
        if (wasRunning) {
            usleep(400000);
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:item.path]];
        }
        return YES;
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:work error:NULL];
    }
}

- (NSURL *)downloadArchive:(NSString *)urlString into:(NSString *)dir progress:(void (^)(double))progress error:(NSString **)err {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        if (err) *err = @"下载地址无效";
        return nil;
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSURL *result = nil;
    __block NSString *fail = nil;
    __block volatile BOOL finished = NO;
    NSURLSessionDownloadTask *task = [[NSURLSession sharedSession] downloadTaskWithURL:url completionHandler:^(NSURL *loc, NSURLResponse *resp, NSError *error) {
        if (loc && !error) {
            NSString *name = resp.suggestedFilename.length ? resp.suggestedFilename : url.lastPathComponent;
            if (!name.length) name = @"download";
            if (!name.pathExtension.length && url.pathExtension.length) {
                name = [name stringByAppendingPathExtension:url.pathExtension];
            }
            NSString *dest = [dir stringByAppendingPathComponent:name];
            [[NSFileManager defaultManager] removeItemAtPath:dest error:NULL];
            NSError *mv = nil;
            if ([[NSFileManager defaultManager] moveItemAtURL:loc toURL:[NSURL fileURLWithPath:dest] error:&mv]) {
                result = [NSURL fileURLWithPath:dest];
            } else {
                fail = mv.localizedDescription ?: @"保存下载文件失败";
            }
        } else {
            fail = error.localizedDescription ?: @"下载失败";
        }
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        while (!finished) {
            usleep(120000);
            if (finished) break;
            double f = task.progress.fractionCompleted;
            if (progress && f > 0.0 && f < 1.0) progress(f);
        }
    });
    long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1800 * NSEC_PER_SEC)));
    finished = YES;
    if (waited != 0) {
        [task cancel];
        if (err) *err = @"下载超时";
        return nil;
    }
    if (!result && err) *err = fail;
    return result;
}

- (void)terminateApp:(NSString *)bundleID wasRunning:(BOOL *)wasRunning {
    BOOL running = NO;
    if (bundleID.length) {
        NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleID];
        running = apps.count > 0;
        for (NSRunningApplication *app in apps) [app terminate];
        for (int i = 0; i < 40; i++) {
            BOOL alive = NO;
            for (NSRunningApplication *app in apps) {
                if (!app.terminated) alive = YES;
            }
            if (!alive) break;
            usleep(100000);
        }
        for (NSRunningApplication *app in [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleID]) {
            [app forceTerminate];
        }
        usleep(300000);
    }
    if (wasRunning) *wasRunning = running;
}

- (void)setSkipped:(BOOL)skipped forItem:(DLUpdateItem *)item {
    if (!item) return;
    item.skipped = skipped;
    NSMutableArray *arr = [[[NSUserDefaults standardUserDefaults] arrayForKey:DLUpdateSkippedKey] mutableCopy];
    if (!arr) arr = [NSMutableArray array];
    NSString *key = [item identifier];
    if (skipped) {
        if (![arr containsObject:key]) [arr addObject:key];
    } else {
        [arr removeObject:key];
    }
    [[NSUserDefaults standardUserDefaults] setObject:arr forKey:DLUpdateSkippedKey];
    [self writeSharedState];
    [self notify];
}

@end
