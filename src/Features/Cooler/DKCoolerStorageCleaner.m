// DKCoolerStorageCleaner.m — M6：退后台安全保洁 + mtime LRU 限容 + MMKV 精准裁剪。
//
// 审核加固要点（P0 #5 + P1 #8）：
// 1. 严禁删活库与活跃状态目录：移除 Library/.datairis、Library/SplashBoard/Snapshots、Library/Heimdallr；
//    Library/alog 仅清理各子目录 ready/ 下的历史归档文件，绝不触碰正在 mmap 的 prepare/*.mmap2。
// 2. M6 清理 gurd_cache 仅使用纯杂项黑名单（DKCoolerIsNonCoreJunkTarget），绝不删除团购/收银台频道；
//    删除父目录改用 POSIX rmdir()（仅删空目录，杜绝递归误删保护子项）；路径校验解析符号链接。
// 3. 单飞保护（atomic in-flight）+ 协作取消（expirationHandler 与切回前台 WillEnterForeground 立即中止清理循环），
//    彻底消除退后台清理抢占磁盘 I/O 导致的热启动变慢。

#import "DKCoolerStorageCleaner.h"
#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import "DKHookLogger.h"
#import <UIKit/UIKit.h>
#import <stdatomic.h>
#import <unistd.h>

static NSString *const kDKCoolerLastCleanTimestampKey = @"DYKillerCoolerLastCleanTimestamp";
static NSString *const kDKCoolerLastCleanSummaryKey   = @"DYKillerCoolerLastCleanSummary";
static const NSTimeInterval kDKCoolerCleanCooldown    = 24.0 * 3600.0;
static const unsigned long long kDKCoolerMB           = 1024ULL * 1024ULL;

static atomic_bool gDKCleanInFlight = false;
static atomic_bool gDKCleanCancelled = false;

static dispatch_queue_t DKCoolerCleanQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0);
        queue = dispatch_queue_create("com.dykiller.cooler.storage", attr);
    });
    return queue;
}

static inline BOOL DKCoolerCleanShouldAbort(void) {
    return atomic_load_explicit(&gDKCleanCancelled, memory_order_relaxed);
}

BOOL DKCoolerIsProtectedPath(NSString *path) {
    if (!path.length) return YES;
    // 解析符号链接并标准化，防止通过 symlink 绕过保护白名单
    NSString *norm = [[path stringByResolvingSymlinksInPath] stringByStandardizingPath];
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

// 安全清空目录内子项（支持协作取消、逐项复核白名单）。
static unsigned long long DKCoolerClearDirectoryContents(NSFileManager *fm, NSString *dirPath) {
    if (DKCoolerCleanShouldAbort() || !dirPath.length || DKCoolerIsProtectedPath(dirPath)) return 0;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) return 0;

    unsigned long long freed = 0;
    NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    for (NSString *name in children) {
        if (DKCoolerCleanShouldAbort()) break;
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
                if (DKCoolerCleanShouldAbort()) return freed;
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

// 仅清理 Library/alog/<instance>/ready/ 下的历史归档文件，绝不触碰 prepare/*.mmap2。
static unsigned long long DKCoolerCleanALogReadyArchives(NSFileManager *fm, NSString *alogRoot) {
    if (DKCoolerCleanShouldAbort() || !alogRoot.length) return 0;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:alogRoot isDirectory:&isDir] || !isDir) return 0;

    unsigned long long freed = 0;
    NSArray<NSString *> *instances = [fm contentsOfDirectoryAtPath:alogRoot error:nil];
    for (NSString *inst in instances) {
        if (DKCoolerCleanShouldAbort()) break;
        NSString *readyDir = [[alogRoot stringByAppendingPathComponent:inst] stringByAppendingPathComponent:@"ready"];
        BOOL readyIsDir = NO;
        if (![fm fileExistsAtPath:readyDir isDirectory:&readyIsDir] || !readyIsDir) continue;
        NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:readyDir error:nil];
        for (NSString *name in files) {
            if (DKCoolerCleanShouldAbort()) break;
            if ([name rangeOfString:@"mmap" options:NSCaseInsensitiveSearch].location != NSNotFound) continue;
            NSString *filePath = [readyDir stringByAppendingPathComponent:name];
            if (DKCoolerIsProtectedPath(filePath)) continue;
            unsigned long long sz = DKCoolerFileSizeAtPath(fm, filePath);
            if ([fm removeItemAtPath:filePath error:nil]) {
                freed += sz;
            }
        }
    }
    return freed;
}

// 按 mtime 从最旧到最新删除文件，直到目录总占用 <= maxBytes（支持协作取消）。
static unsigned long long DKCoolerTrimDirectoryLRU(NSFileManager *fm, NSString *dirPath, unsigned long long maxBytes) {
    if (DKCoolerCleanShouldAbort() || !dirPath.length || DKCoolerIsProtectedPath(dirPath)) return 0;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) return 0;

    NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
    unsigned long long totalBytes = 0;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:dirPath];
    NSString *rel = nil;
    while ((rel = [en nextObject])) {
        if (DKCoolerCleanShouldAbort()) return 0;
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

    if (totalBytes <= maxBytes || DKCoolerCleanShouldAbort()) return 0;

    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSDate *)a[@"mtime"] compare:(NSDate *)b[@"mtime"]];
    }];

    unsigned long long freed = 0;
    for (NSDictionary *entry in files) {
        if (totalBytes <= maxBytes || DKCoolerCleanShouldAbort()) break;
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

static unsigned long long DKCoolerTrimMMKVFileIfOversized(NSFileManager *fm,
                                                          NSString *mmkvDir,
                                                          NSString *fileName,
                                                          unsigned long long thresholdBytes) {
    if (DKCoolerCleanShouldAbort()) return 0;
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

// 精准清理 Library/Preferences/BDXBridgeStorage.plist 中无 TTL 膨胀的营销/下单快照 Key（约 2.55 MB / 97.6%），
// 经由 NSUserDefaults suite（cfprefsd）原子删除，绝不删除整个 plist，完整保留 AWE_LAST_VIDEO_* 等核心状态。
static unsigned long long DKCoolerPruneBDXBridgeStorage(NSFileManager *fm, NSString *home) {
    if (DKCoolerCleanShouldAbort()) return 0;
    NSString *plistPath = [home stringByAppendingPathComponent:@"Library/Preferences/BDXBridgeStorage.plist"];
    if (DKCoolerIsProtectedPath(plistPath) || ![fm fileExistsAtPath:plistPath]) return 0;

    unsigned long long beforeSize = DKCoolerFileSizeAtPath(fm, plistPath);
    if (beforeSize < 128ULL * 1024ULL) return 0; // 小于 128 KB 无需处理

    NSUserDefaults *suite = [[NSUserDefaults alloc] initWithSuiteName:@"BDXBridgeStorage"];
    if (!suite) return 0;

    // P1-2：仅删除已实证无 TTL 且占 95.8%（2.51 MB）的 confirm_order_direct_show_data*，
    // 绝不删 poi_content_preload_resource_*、订单首页配置或搜索缓存，保留 AWE_LAST_VIDEO_*。
    NSUInteger removedCount = 0;
    if (suite) {
        NSDictionary<NSString *, id> *allKeys = [suite dictionaryRepresentation];
        for (NSString *key in allKeys) {
            if (DKCoolerCleanShouldAbort()) break;
            if ([key hasPrefix:@"confirm_order_direct_show_data"]) {
                [suite removeObjectForKey:key];
                removedCount++;
            }
        }
        if (removedCount > 0) {
            [suite synchronize];
        }
    }

    // 兜底：若 BDXBridgeStorage.plist 由宿主直接写盘而非 cfprefsd 托管（suite 未命中或磁盘未缩小），
    // 直接原子读取并仅移除 confirm_order_direct_show_data* 前缀键后以二进制 plist 原子写回。
    unsigned long long afterSuiteSize = DKCoolerFileSizeAtPath(fm, plistPath);
    if (!DKCoolerCleanShouldAbort() && (removedCount == 0 || afterSuiteSize >= beforeSize)) {
        NSData *raw = [NSData dataWithContentsOfFile:plistPath];
        if (raw.length > 0) {
            id obj = [NSPropertyListSerialization propertyListWithData:raw
                                                               options:NSPropertyListMutableContainersAndLeaves
                                                                format:NULL
                                                                 error:nil];
            if ([obj isKindOfClass:NSMutableDictionary.class]) {
                NSMutableDictionary *dict = (NSMutableDictionary *)obj;
                NSMutableArray<NSString *> *toRemove = [NSMutableArray array];
                for (id k in dict) {
                    if ([k isKindOfClass:NSString.class] && [(NSString *)k hasPrefix:@"confirm_order_direct_show_data"]) {
                        [toRemove addObject:(NSString *)k];
                    }
                }
                if (toRemove.count > 0) {
                    [dict removeObjectsForKeys:toRemove];
                    NSData *outData = [NSPropertyListSerialization dataWithPropertyList:dict
                                                                                 format:NSPropertyListBinaryFormat_v1_0
                                                                                options:0
                                                                                  error:nil];
                    if (outData.length > 0) {
                        [outData writeToFile:plistPath options:NSDataWritingAtomic error:nil];
                    }
                }
            }
        }
    }

    unsigned long long afterSize = DKCoolerFileSizeAtPath(fm, plistPath);
    return (beforeSize > afterSize) ? (beforeSize - afterSize) : 0;
}

static unsigned long long DKCoolerPerformCleanSync(NSString **summaryOut) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *home = NSHomeDirectory();
    if (!home.length) return 0;

    // 1. 直接清空目录（严格排除活 SQLite 库、SplashBoard、Heimdallr、alog/prepare）
    NSArray<NSString *> *directClearRelPaths = @[
        @"Library/Pitaya",
        @"Documents/com.bytedance.ies-effects",
        @"Documents/generic_template",
        @"Library/tma",
        @"Documents/applog.tttracker",
        @"Documents/BDUGLuckyCatPathName",
        @"Documents/shortvideouser/studio_log",
        @"tmp/CommentLivePhotoConsumeCache",
    ];
    unsigned long long directFreed = 0;
    for (NSString *rel in directClearRelPaths) {
        if (DKCoolerCleanShouldAbort()) break;
        directFreed += DKCoolerClearDirectoryContents(fm, [home stringByAppendingPathComponent:rel]);
    }

    // 1b. 仅清理 Library/alog/*/ready/ 归档日志（保留正在 mmap 的 prepare/*.mmap2）
    if (!DKCoolerCleanShouldAbort()) {
        directFreed += DKCoolerCleanALogReadyArchives(fm, [home stringByAppendingPathComponent:@"Library/alog"]);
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
        if (DKCoolerCleanShouldAbort()) break;
        unsigned long long cap = lruCaps[rel].unsignedLongLongValue;
        lruFreed += DKCoolerTrimDirectoryLRU(fm, [home stringByAppendingPathComponent:rel], cap);
    }

    // 3. MMKV 精准治理（仅超过 5 MB 时清理 annie_redirect / BDXPrefetchStorageDomain）
    NSString *mmkvDir = [home stringByAppendingPathComponent:@"Documents/mmkv"];
    unsigned long long mmkvFreed = 0;
    if (!DKCoolerCleanShouldAbort()) {
        mmkvFreed += DKCoolerTrimMMKVFileIfOversized(fm, mmkvDir, @"annie_redirect", 5ULL * kDKCoolerMB);
        mmkvFreed += DKCoolerTrimMMKVFileIfOversized(fm, mmkvDir, @"BDXPrefetchStorageDomain", 5ULL * kDKCoolerMB);
        mmkvFreed += DKCoolerPruneBDXBridgeStorage(fm, home);
    }

    // P1-2：冻结 M6 对 gurd_cache 频道目录的自动删除，避免绕过 M4 开关误伤团购/前台 Lynx 模板。

    unsigned long long totalFreed = directFreed + lruFreed + mmkvFreed;
    BOOL aborted = DKCoolerCleanShouldAbort();
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"MM-dd HH:mm";
    NSString *timeStr = [fmt stringFromDate:[NSDate date]];
    NSString *summary = [NSString stringWithFormat:@"%@ 释放 %.2f MB（直清 %.2f / LRU %.2f / MMKV %.2f）%@",
                         timeStr,
                         (double)totalFreed / (double)kDKCoolerMB,
                         (double)directFreed / (double)kDKCoolerMB,
                         (double)lruFreed / (double)kDKCoolerMB,
                         (double)mmkvFreed / (double)kDKCoolerMB,
                         aborted ? @" [已切回前台提前中止]" : @""];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (!aborted) {
        [ud setDouble:[[NSDate date] timeIntervalSince1970] forKey:kDKCoolerLastCleanTimestampKey];
    }
    [ud setObject:summary forKey:kDKCoolerLastCleanSummaryKey];

    DKCoolerRecordNote(@"M6-StorageCleaner", summary);
    DKLogHookEvent(@"Cooler", @"StorageCleaner", summary);
    if (summaryOut) *summaryOut = summary;
    return totalFreed;
}

void DKCoolerRunStorageCleanNow(void (^completion)(unsigned long long freedBytes, NSString *summary)) {
    // 单飞保护：已有保洁任务运行中则直接跳过
    bool expected = false;
    if (!atomic_compare_exchange_strong(&gDKCleanInFlight, &expected, true)) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(0, @"安全保洁正在后台运行中，请稍候。");
            });
        }
        return;
    }

    atomic_store_explicit(&gDKCleanCancelled, false, memory_order_relaxed);
    UIApplication *app = [UIApplication sharedApplication];
    __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
    bgTask = [app beginBackgroundTaskWithName:@"DKCoolerStorageClean" expirationHandler:^{
        // 后台任务即将到期：立即协作取消磁盘循环，避免触发系统 watchdog
        atomic_store_explicit(&gDKCleanCancelled, true, memory_order_relaxed);
        if (bgTask != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:bgTask];
            bgTask = UIBackgroundTaskInvalid;
        }
    }];

    dispatch_async(DKCoolerCleanQueue(), ^{
        NSString *summary = nil;
        unsigned long long freed = DKCoolerPerformCleanSync(&summary);
        atomic_store_explicit(&gDKCleanInFlight, false, memory_order_release);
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
    DKCoolerRecordNote(@"M6-StorageCleaner", @"已注册退后台安全保洁（24h 冷却，切回前台自动中止，永久保护草稿/登录态/IM/风控）");
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    // 切回前台立刻中止后台保洁，杜绝磁盘 I/O 拖慢热启动
                    atomic_store_explicit(&gDKCleanCancelled, true, memory_order_relaxed);
                }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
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
