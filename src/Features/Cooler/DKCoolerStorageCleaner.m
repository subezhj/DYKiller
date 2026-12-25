// DKCoolerStorageCleaner.m — M6：退后台安全保洁 + mtime LRU 限容 + MMKV 精准裁剪。
//
// 永久保护红线（严禁触碰）：
// - Documents/kAWEPublishLocalVideoStorageFolder（未发布草稿视频，最高优先级保护）
// - Documents/mmkv/com.BDUGFlow.authentication.storage（登录鉴权态）
// - Library/passportStorage（账号会话与通行证）
// - Documents/TIMXSDKWorkplace / Documents/IMFTS / Documents/AWEFriends（消息页聊天记录与好友库）
// - Library/Caches/com.apple.dyld（系统 dyld 闭包缓存）
// - Documents/mmkv/mmkv.default（核心配置，永不删除）

#import "DKCoolerStorageCleaner.h"
#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import "DKHookLogger.h"
#import <UIKit/UIKit.h>

static NSString *const kDKCoolerLastCleanTimestampKey = @"DYKillerCoolerLastCleanTimestamp";
static NSString *const kDKCoolerLastCleanSummaryKey   = @"DYKillerCoolerLastCleanSummary";
static const NSTimeInterval kDKCoolerCleanCooldown    = 24.0 * 3600.0; // 每 24 小时最多自动执行一次
static const unsigned long long kDKCoolerMB           = 1024ULL * 1024ULL;

static dispatch_queue_t DKCoolerCleanQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.dykiller.cooler.storage", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

BOOL DKCoolerIsProtectedPath(NSString *path) {
    if (!path.length) return YES;
    NSString *norm = [path stringByStandardizingPath];
    // 永久保护关键词：路径中只要包含任一保护目录/文件名，即无条件拒绝触碰。
    static NSArray<NSString *> *protectedTokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        protectedTokens = @[
            @"kAWEPublishLocalVideoStorageFolder",
            @"com.BDUGFlow.authentication.storage",
            @"passportStorage",
            @"TIMXSDKWorkplace",
            @"TIMXSDK",
            @"IMFTS",
            @"AWEFriends",
            @"com.apple.dyld",
            @"mmkv.default",
            @"bd.turing",
        ];
    });
    for (NSString *token in protectedTokens) {
        if ([norm rangeOfString:token options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

static unsigned long long DKCoolerFileSizeAtPath(NSFileManager *fm, NSString *path) {
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    return [attrs fileSize];
}

// 安全清空目录内子项（保留目录本身，逐项复核白名单）。
static unsigned long long DKCoolerClearDirectoryContents(NSFileManager *fm, NSString *dirPath) {
    if (!dirPath.length || DKCoolerIsProtectedPath(dirPath)) return 0;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) return 0;

    unsigned long long freed = 0;
    NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    for (NSString *name in children) {
        NSString *childPath = [dirPath stringByAppendingPathComponent:name];
        if (DKCoolerIsProtectedPath(childPath)) continue;

        BOOL childIsDir = NO;
        if (![fm fileExistsAtPath:childPath isDirectory:&childIsDir]) continue;

        unsigned long long itemBytes = 0;
        if (childIsDir) {
            NSDirectoryEnumerator *en = [fm enumeratorAtPath:childPath];
            NSString *rel = nil;
            BOOL containsProtected = NO;
            while ((rel = [en nextObject])) {
                NSString *sub = [childPath stringByAppendingPathComponent:rel];
                if (DKCoolerIsProtectedPath(sub)) {
                    containsProtected = YES;
                    break;
                }
                itemBytes += DKCoolerFileSizeAtPath(fm, sub);
            }
            if (containsProtected) continue;
        } else {
            itemBytes = DKCoolerFileSizeAtPath(fm, childPath);
        }

        if ([fm removeItemAtPath:childPath error:nil]) {
            freed += itemBytes;
        }
    }
    return freed;
}

// 按 mtime 从最旧到最新删除文件，直到目录总占用 <= maxBytes。
static unsigned long long DKCoolerTrimDirectoryLRU(NSFileManager *fm, NSString *dirPath, unsigned long long maxBytes) {
    if (!dirPath.length || DKCoolerIsProtectedPath(dirPath)) return 0;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) return 0;

    NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
    unsigned long long totalBytes = 0;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:dirPath];
    NSString *rel = nil;
    while ((rel = [en nextObject])) {
        NSString *fullPath = [dirPath stringByAppendingPathComponent:rel];
        if (DKCoolerIsProtectedPath(fullPath)) continue;
        NSDictionary *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
        if (!attrs || [attrs.fileType isEqualToString:NSFileTypeDirectory]) continue;
        unsigned long long size = [attrs fileSize];
        NSDate *mtime = attrs.fileModificationDate ?: [NSDate distantPast];
        totalBytes += size;
        [files addObject:@{
            @"path": fullPath,
            @"size": @(size),
            @"mtime": mtime,
        }];
    }

    if (totalBytes <= maxBytes) return 0;

    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSDate *)a[@"mtime"] compare:(NSDate *)b[@"mtime"]];
    }];

    unsigned long long freed = 0;
    for (NSDictionary *entry in files) {
        if (totalBytes <= maxBytes) break;
        NSString *path = entry[@"path"];
        unsigned long long size = [entry[@"size"] unsignedLongLongValue];
        if (DKCoolerIsProtectedPath(path)) continue;
        if ([fm removeItemAtPath:path error:nil]) {
            totalBytes = (totalBytes >= size) ? (totalBytes - size) : 0;
            freed += size;
        }
    }
    return freed;
}

// MMKV 精准治理：仅当指定膨胀存储文件超过阈值时清理，严禁触碰白名单（如 mmkv.default / authentication.storage）。
static unsigned long long DKCoolerTrimMMKVFileIfOversized(NSFileManager *fm,
                                                          NSString *mmkvDir,
                                                          NSString *fileName,
                                                          unsigned long long thresholdBytes) {
    NSString *dataPath = [mmkvDir stringByAppendingPathComponent:fileName];
    if (DKCoolerIsProtectedPath(dataPath)) return 0;
    if (![fm fileExistsAtPath:dataPath]) return 0;

    unsigned long long size = DKCoolerFileSizeAtPath(fm, dataPath);
    if (size <= thresholdBytes) return 0;

    unsigned long long freed = 0;
    if ([fm removeItemAtPath:dataPath error:nil]) {
        freed += size;
    }
    NSString *crcPath = [dataPath stringByAppendingString:@".crc"];
    if (!DKCoolerIsProtectedPath(crcPath) && [fm fileExistsAtPath:crcPath]) {
        unsigned long long crcSize = DKCoolerFileSizeAtPath(fm, crcPath);
        if ([fm removeItemAtPath:crcPath error:nil]) {
            freed += crcSize;
        }
    }
    return freed;
}

static unsigned long long DKCoolerPerformCleanSync(NSString **summaryOut) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *home = NSHomeDirectory();
    if (!home.length) return 0;

    // 1. 直接清空目录（严格按 DYLIB_DESIGN_SPEC.md §3 M6 清单，全部绕开草稿/登录态/IM）
    NSArray<NSString *> *directClearRelPaths = @[
        @"Library/Pitaya",
        @"Documents/com.bytedance.ies-effects",
        @"Documents/generic_template",
        @"Library/alog",
        @"Library/Heimdallr",
        @"Library/SplashBoard/Snapshots",
        @"Library/tma",
        @"Documents/applog.tttracker",
        @"Documents/BDUGLuckyCatPathName",
        @"Documents/shortvideouser/studio_log",
        @"tmp/CommentLivePhotoConsumeCache",
        @"Library/.datairis",
    ];
    unsigned long long directFreed = 0;
    for (NSString *rel in directClearRelPaths) {
        directFreed += DKCoolerClearDirectoryContents(fm, [home stringByAppendingPathComponent:rel]);
    }

    // 2. 按 mtime LRU 限容目录
    NSDictionary<NSString *, NSNumber *> *lruCaps = @{
        @"Library/Caches/TTPlayerCache": @(50ULL * kDKCoolerMB),
        @"Library/Caches/com.bdimage.diskcache": @(20ULL * kDKCoolerMB),
        @"Library/Caches/cronet": @(10ULL * kDKCoolerMB),
        @"Library/Application Support/TTNetDownloaderTopDir": @(10ULL * kDKCoolerMB),
    };
    unsigned long long lruFreed = 0;
    for (NSString *rel in lruCaps) {
        unsigned long long cap = lruCaps[rel].unsignedLongLongValue;
        lruFreed += DKCoolerTrimDirectoryLRU(fm, [home stringByAppendingPathComponent:rel], cap);
    }

    // 3. MMKV 精准治理（仅超过 5 MB 时清理 annie_redirect / BDXPrefetchStorageDomain）
    NSString *mmkvDir = [home stringByAppendingPathComponent:@"Documents/mmkv"];
    unsigned long long mmkvFreed = 0;
    mmkvFreed += DKCoolerTrimMMKVFileIfOversized(fm, mmkvDir, @"annie_redirect", 5ULL * kDKCoolerMB);
    mmkvFreed += DKCoolerTrimMMKVFileIfOversized(fm, mmkvDir, @"BDXPrefetchStorageDomain", 5ULL * kDKCoolerMB);

    // 4. 顺带清理 gurd_cache 中已落盘的非核心黑名单频道（保留核心 UI/搜索/评论/团购频道）
    NSString *gurdRoot = [home stringByAppendingPathComponent:@"Library/Application Support/gurd_cache"];
    NSArray<NSString *> *accessKeys = [fm contentsOfDirectoryAtPath:gurdRoot error:nil];
    for (NSString *ak in accessKeys) {
        if ([ak hasPrefix:@"."]) continue;
        NSString *akDir = [gurdRoot stringByAppendingPathComponent:ak];
        NSArray<NSString *> *channels = [fm contentsOfDirectoryAtPath:akDir error:nil];
        for (NSString *ch in channels) {
            if (!DKCoolerIsBlockedGeckoOrForestTarget(ch)) continue;
            NSString *chDir = [akDir stringByAppendingPathComponent:ch];
            if (DKCoolerIsProtectedPath(chDir)) continue;
            directFreed += DKCoolerClearDirectoryContents(fm, chDir);
            [fm removeItemAtPath:chDir error:nil];
        }
    }

    unsigned long long totalFreed = directFreed + lruFreed + mmkvFreed;
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"MM-dd HH:mm";
    NSString *timeStr = [fmt stringFromDate:[NSDate date]];
    NSString *summary = [NSString stringWithFormat:@"%@ 释放 %.2f MB（直清 %.2f / LRU %.2f / MMKV %.2f）",
                         timeStr,
                         (double)totalFreed / (double)kDKCoolerMB,
                         (double)directFreed / (double)kDKCoolerMB,
                         (double)lruFreed / (double)kDKCoolerMB,
                         (double)mmkvFreed / (double)kDKCoolerMB];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:[[NSDate date] timeIntervalSince1970] forKey:kDKCoolerLastCleanTimestampKey];
    [ud setObject:summary forKey:kDKCoolerLastCleanSummaryKey];

    DKCoolerRecordNote(@"M6-StorageCleaner", summary);
    DKLogHookEvent(@"Cooler", @"StorageCleaner", summary);
    if (summaryOut) *summaryOut = summary;
    return totalFreed;
}

void DKCoolerRunStorageCleanNow(void (^completion)(unsigned long long freedBytes, NSString *summary)) {
    UIApplication *app = [UIApplication sharedApplication];
    __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
    bgTask = [app beginBackgroundTaskWithName:@"DKCoolerStorageClean" expirationHandler:^{
        if (bgTask != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:bgTask];
            bgTask = UIBackgroundTaskInvalid;
        }
    }];

    dispatch_async(DKCoolerCleanQueue(), ^{
        NSString *summary = nil;
        unsigned long long freed = DKCoolerPerformCleanSync(&summary);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(freed, summary ?: @"清理完成");
            if (bgTask != UIBackgroundTaskInvalid) {
                [app endBackgroundTask:bgTask];
                bgTask = UIBackgroundTaskInvalid;
            }
        });
    });
}

NSString *DKCoolerLastCleanSummary(void) {
    NSString *s = [[NSUserDefaults standardUserDefaults] stringForKey:kDKCoolerLastCleanSummaryKey];
    return s.length ? s : @"尚未执行";
}

__attribute__((constructor))
static void DKCoolerStorageCleanerInit(void) {
    DKCoolerRecordNote(@"M6-StorageCleaner", @"已注册退后台安全保洁（24h 冷却，永久保护草稿/登录态/IM）");
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    if (!DKPrefBool(DKKeyCoolerAutoCleanStorage)) return;
                    NSTimeInterval last = [[NSUserDefaults standardUserDefaults] doubleForKey:kDKCoolerLastCleanTimestampKey];
                    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
                    if (last > 0 && (now - last) < kDKCoolerCleanCooldown) return;
                    DKCoolerRunStorageCleanNow(nil);
                }];
}
