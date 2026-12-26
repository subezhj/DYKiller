// DKCoolerStorageCleaner.m — M6：分级沙盒缓存管理（仅清可验证过期日志/临时文件 + 视频图片 LRU 限容 + 可选深度清理）。
//
// 严格边界：
// 1. 停止自动裁剪 TTNetDownloaderTopDir、MMKV、BDXBridgeStorage.plist 与 Gecko（gurd_cache）。
// 2. 过期日志与临时文件仅清理 mtime 超过 10 分钟的历史文件，绝不触碰活跃文件、prepare/*.mmap2 与近期诊断（DYKillerPerf）。
// 3. 深度清理（特效/模板/端侧模型）默认关闭，仅用户显式开启时生效。
// 4. 单飞锁 + 切回前台/到期协作取消，彻底避免后台 I/O 拖慢热启动。

#import "DKCoolerStorageCleaner.h"
#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import "DKHookLogger.h"
#import <UIKit/UIKit.h>
#import <stdatomic.h>
#import <dirent.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>

static NSString *const kDKCoolerLastCleanTimestampKey = @"DYKillerCoolerLastCleanTimestamp";
static NSString *const kDKCoolerLastCleanSummaryKey   = @"DYKillerCoolerLastCleanSummary";
static NSString *const kDKCoolerCleanHistoryKey       = @"DYKillerCoolerCleanHistoryV1";
static const NSTimeInterval kDKCoolerCleanCooldown    = 24.0 * 3600.0;
static const NSTimeInterval kDKCoolerExpiredAgeSec    = 600.0; // 仅清 10 分钟前已非活跃的过期日志/临时文件
static const unsigned long long kDKCoolerMB           = 1024ULL * 1024ULL;
static const NSUInteger kDKCoolerMaxHistoryCount      = 10;

static atomic_bool gDKCleanInFlight  = false;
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
    NSString *norm = [[path stringByResolvingSymlinksInPath] stringByStandardizingPath];
    static NSArray<NSString *> *protectedTokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        protectedTokens = @[
            // 草稿 / 登录态 / IM / 风控 / 系统
            @"kAWEPublishLocalVideoStorageFolder",
            @"com.BDUGFlow.authentication.storage",
            @"passportStorage",
            @"TIMXSDKWorkplace",
            @"TIMXSDK",
            @"IMFTS",
            @"AWEFriends",
            @"com.apple.dyld",
            @"bd.turing",
            // 严禁触碰的 Gecko / 下载器 / MMKV / BDX 订单快照 / 近期性能诊断 / 活跃 ALog mmap
            @"gurd_cache",
            @"gurd_internal_packages",
            @"TTNetDownloaderTopDir",
            @"/Documents/mmkv",
            @"mmkv.default",
            @"BDXBridgeStorage",
            @"DYKillerPerf",
            @".mmap",
            @"/prepare/",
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

static BOOL DKCoolerFileIsExpired(NSDictionary *attrs, NSDate *cutoffDate) {
    if (!cutoffDate) return YES;
    NSDate *mtime = attrs.fileModificationDate;
    if (!mtime) return NO;
    return [mtime compare:cutoffDate] == NSOrderedAscending;
}

#pragma mark - 分类 1：过期日志与临时缓存（仅清 mtime 超过 10 分钟的非活跃文件）

static NSArray<NSString *> *DKCoolerLogsTempRelPaths(void) {
    return @[
        @"tmp/CommentLivePhotoConsumeCache",
        @"Documents/shortvideouser/studio_log",
        @"Documents/applog.tttracker",
        @"Documents/BDUGLuckyCatPathName",
    ];
}

static unsigned long long DKCoolerProcessExpiredFilesInDir(NSFileManager *fm,
                                                           NSString *dirPath,
                                                           NSDate *cutoffDate,
                                                           BOOL dryRun,
                                                           NSUInteger *fileCountOut) {
    if (DKCoolerCleanShouldAbort() || !dirPath.length || DKCoolerIsProtectedPath(dirPath)) return 0;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) return 0;

    unsigned long long bytes = 0;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:dirPath];
    NSString *rel = nil;
    while ((rel = [en nextObject])) {
        if (DKCoolerCleanShouldAbort()) break;
        NSString *fullPath = [dirPath stringByAppendingPathComponent:rel];
        if (DKCoolerIsProtectedPath(fullPath)) continue;
        NSDictionary *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
        if (!attrs || ![attrs.fileType isEqualToString:NSFileTypeRegular]) continue;
        if (!DKCoolerFileIsExpired(attrs, cutoffDate)) continue;
        unsigned long long sz = [attrs fileSize];
        if (dryRun) {
            bytes += sz;
            if (fileCountOut) (*fileCountOut)++;
        } else if ([fm removeItemAtPath:fullPath error:nil]) {
            bytes += sz;
            if (fileCountOut) (*fileCountOut)++;
        }
    }
    return bytes;
}

static unsigned long long DKCoolerProcessALogReadyArchives(NSFileManager *fm,
                                                           NSString *alogRoot,
                                                           NSDate *cutoffDate,
                                                           BOOL dryRun,
                                                           NSUInteger *fileCountOut) {
    if (DKCoolerCleanShouldAbort() || !alogRoot.length) return 0;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:alogRoot isDirectory:&isDir] || !isDir) return 0;

    unsigned long long bytes = 0;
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
            NSDictionary *attrs = [fm attributesOfItemAtPath:filePath error:nil];
            if (!attrs || ![attrs.fileType isEqualToString:NSFileTypeRegular]) continue;
            if (!DKCoolerFileIsExpired(attrs, cutoffDate)) continue;
            unsigned long long sz = [attrs fileSize];
            if (dryRun) {
                bytes += sz;
                if (fileCountOut) (*fileCountOut)++;
            } else if ([fm removeItemAtPath:filePath error:nil]) {
                bytes += sz;
                if (fileCountOut) (*fileCountOut)++;
            }
        }
    }
    return bytes;
}

#pragma mark - 分类 2：视频与图片缓存 LRU 限容

static NSDictionary<NSString *, NSNumber *> *DKCoolerMediaLRUCaps(void) {
    return @{
        @"Library/Caches/TTPlayerCache": @(50ULL * kDKCoolerMB),
        @"Library/Caches/com.bdimage.diskcache": @(20ULL * kDKCoolerMB),
        @"Library/Caches/cronet": @(10ULL * kDKCoolerMB),
    };
}

static unsigned long long DKCoolerProcessDirectoryLRU(NSFileManager *fm,
                                                      NSString *dirPath,
                                                      unsigned long long maxBytes,
                                                      BOOL dryRun,
                                                      NSUInteger *fileCountOut) {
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
        if (!attrs || ![attrs.fileType isEqualToString:NSFileTypeRegular]) continue;
        unsigned long long size = [attrs fileSize];
        NSDate *mtime = attrs.fileModificationDate ?: [NSDate distantPast];
        totalBytes += size;
        [files addObject:@{ @"path": fullPath, @"size": @(size), @"mtime": mtime }];
    }

    if (totalBytes <= maxBytes || DKCoolerCleanShouldAbort()) return 0;

    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSDate *)a[@"mtime"] compare:(NSDate *)b[@"mtime"]];
    }];

    unsigned long long reclaimed = 0;
    for (NSDictionary *entry in files) {
        if (totalBytes <= maxBytes || DKCoolerCleanShouldAbort()) break;
        NSString *path = entry[@"path"];
        unsigned long long size = [entry[@"size"] unsignedLongLongValue];
        if (DKCoolerIsProtectedPath(path)) continue;
        if (dryRun) {
            totalBytes = (totalBytes >= size) ? (totalBytes - size) : 0;
            reclaimed += size;
            if (fileCountOut) (*fileCountOut)++;
        } else if ([fm removeItemAtPath:path error:nil]) {
            totalBytes = (totalBytes >= size) ? (totalBytes - size) : 0;
            reclaimed += size;
            if (fileCountOut) (*fileCountOut)++;
        }
    }
    return reclaimed;
}

// Only standalone, stale temporary files. Never walk a mini-app package tree.
static uint64_t DKMiniExpired(BOOL preview) {
    if (!DKPrefBool(DKKeyCoolerMiniCache) || DKCoolerCleanShouldAbort()) return 0;
    NSString *path = NSHomeDirectory();
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    for (NSString *part in @[@"Library", @"tma", @"cache", @"tmp"]) {
        if (fd < 0) return 0;
        path = [path stringByAppendingPathComponent:part];
        int next = openat(fd, part.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        close(fd);
        fd = next;
    }
    if (fd < 0) return 0;
    DIR *dir = fdopendir(fd);
    if (!dir) { close(fd); return 0; }
    uint64_t bytes = 0;
    time_t cutoff = time(NULL) - 7*86400;
    struct dirent *e;
    for (int i=0; i<512 && !DKCoolerCleanShouldAbort() && (e=readdir(dir)); i++) {
        NSString *name = [NSString stringWithUTF8String:e->d_name];
        if (![name hasSuffix:@".tmp"] || DKCoolerIsProtectedPath([path stringByAppendingPathComponent:name])) continue;
        NSString *lower = name.lowercaseString;
        if ([lower containsString:@"order"] || [lower containsString:@"pay"] ||
            [lower containsString:@"login"] || [lower containsString:@"auth"] ||
            [lower containsString:@"doctor"] || [lower containsString:@"poi"]) continue;
        int f = openat(fd, e->d_name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_EXLOCK);
        if (f < 0) continue;
        struct stat st, current;
        if (!fstat(f,&st) && S_ISREG(st.st_mode) && st.st_nlink == 1 && st.st_mtime < cutoff &&
            !fstatat(fd,e->d_name,&current,AT_SYMLINK_NOFOLLOW) && current.st_ino == st.st_ino &&
            current.st_dev == st.st_dev && !DKCoolerCleanShouldAbort() &&
            (preview || (DKPrefBool(DKKeyCoolerMiniCache) && !unlinkat(fd,e->d_name,0)))) bytes += st.st_size;
        close(f);
    }
    closedir(dir);
    return bytes;
}

#pragma mark - 分类 3：特效、模板和模型

static NSArray<NSString *> *DKCoolerDeepAssetRelPaths(void) {
    return @[
        @"Library/Pitaya",
        @"Documents/com.bytedance.ies-effects",
        @"Documents/generic_template",
    ];
}

static unsigned long long DKCoolerProcessDeepDir(NSFileManager *fm,
                                                 NSString *dirPath,
                                                 BOOL dryRun,
                                                 NSUInteger *fileCountOut) {
    if (DKCoolerCleanShouldAbort() || !dirPath.length || DKCoolerIsProtectedPath(dirPath)) return 0;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) return 0;

    unsigned long long bytes = 0;
    NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    for (NSString *name in children) {
        if (DKCoolerCleanShouldAbort()) break;
        NSString *childPath = [dirPath stringByAppendingPathComponent:name];
        if (DKCoolerIsProtectedPath(childPath)) continue;

        BOOL childIsDir = NO;
        if (![fm fileExistsAtPath:childPath isDirectory:&childIsDir]) continue;

        unsigned long long itemBytes = 0;
        NSUInteger itemFiles = 0;
        if (childIsDir) {
            NSDirectoryEnumerator *en = [fm enumeratorAtPath:childPath];
            NSString *rel = nil;
            BOOL containsProtected = NO;
            while ((rel = [en nextObject])) {
                if (DKCoolerCleanShouldAbort()) return bytes;
                NSString *sub = [childPath stringByAppendingPathComponent:rel];
                if (DKCoolerIsProtectedPath(sub)) {
                    containsProtected = YES;
                    break;
                }
                NSDictionary *attrs = [fm attributesOfItemAtPath:sub error:nil];
                if (attrs && [attrs.fileType isEqualToString:NSFileTypeRegular]) {
                    itemBytes += [attrs fileSize];
                    itemFiles++;
                }
            }
            if (containsProtected) continue;
        } else {
            itemBytes = DKCoolerFileSizeAtPath(fm, childPath);
            itemFiles = 1;
        }

        if (dryRun) {
            bytes += itemBytes;
            if (fileCountOut) *fileCountOut += itemFiles;
        } else if ([fm removeItemAtPath:childPath error:nil]) {
            bytes += itemBytes;
            if (fileCountOut) *fileCountOut += itemFiles;
        }
    }
    return bytes;
}

#pragma mark - 扫描预览与执行清理

static void DKAppendCleanHistoryRecord(NSString *recordLine) {
    if (!recordLine.length) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSArray *prev = [ud arrayForKey:kDKCoolerCleanHistoryKey];
    NSMutableArray<NSString *> *list = [prev isKindOfClass:NSArray.class] ? [prev mutableCopy] : [NSMutableArray array];
    [list insertObject:recordLine atIndex:0];
    if (list.count > kDKCoolerMaxHistoryCount) {
        [list removeObjectsInRange:NSMakeRange(kDKCoolerMaxHistoryCount, list.count - kDKCoolerMaxHistoryCount)];
    }
    [ud setObject:[list copy] forKey:kDKCoolerCleanHistoryKey];
}

void DKCoolerScanStoragePreview(void (^completion)(unsigned long long selectedReclaimBytes, NSString *previewText)) {
    BOOL wantLogs  = DKPrefBool(DKKeyCoolerCleanLogsTemp);
    BOOL wantMedia = DKPrefBool(DKKeyCoolerCleanMediaCap);
    BOOL wantDeep  = DKPrefBool(DKKeyCoolerCleanDeepAssets);

    dispatch_async(DKCoolerCleanQueue(), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *home = NSHomeDirectory();
        NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-kDKCoolerExpiredAgeSec];

        NSUInteger logsFiles = 0, mediaFiles = 0, deepFiles = 0;
        unsigned long long logsBytes = 0, mediaBytes = 0, deepBytes = 0;

        for (NSString *rel in DKCoolerLogsTempRelPaths()) {
            logsBytes += DKCoolerProcessExpiredFilesInDir(fm, [home stringByAppendingPathComponent:rel], cutoff, YES, &logsFiles);
        }
        logsBytes += DKCoolerProcessALogReadyArchives(fm, [home stringByAppendingPathComponent:@"Library/alog"], cutoff, YES, &logsFiles);

        NSDictionary<NSString *, NSNumber *> *caps = DKCoolerMediaLRUCaps();
        for (NSString *rel in caps) {
            mediaBytes += DKCoolerProcessDirectoryLRU(fm, [home stringByAppendingPathComponent:rel], caps[rel].unsignedLongLongValue, YES, &mediaFiles);
        }

        for (NSString *rel in DKCoolerDeepAssetRelPaths()) {
            deepBytes += DKCoolerProcessDeepDir(fm, [home stringByAppendingPathComponent:rel], YES, &deepFiles);
        }

        uint64_t mini = DKMiniExpired(YES);
        unsigned long long selectedTotal = mini + (wantLogs ? logsBytes : 0) + (wantMedia ? mediaBytes : 0) + (wantDeep ? deepBytes : 0);
        NSString *preview = [NSString stringWithFormat:
            @"按当前开关可清理：%.2f MB，含小程序临时缓存 %.2f MB\n\n"
            @"• 过期日志/临时 [%@]：%.2f MB（%lu 文件）\n"
            @"• 视频/图片限容 [%@]：%.2f MB（%lu 文件）\n"
            @"• 深度资源/特效 [%@]：%.2f MB（%lu 文件）\n\n"
            @"永久跳过：草稿箱、登录态、IM、Gecko、TTNet、MMKV、BDX 订单快照与近期性能报告。",
            (double)selectedTotal / (double)kDKCoolerMB, (double)mini / kDKCoolerMB,
            wantLogs  ? @"已选" : @"未选", (double)logsBytes  / (double)kDKCoolerMB, (unsigned long)logsFiles,
            wantMedia ? @"已选" : @"未选", (double)mediaBytes / (double)kDKCoolerMB, (unsigned long)mediaFiles,
            wantDeep  ? @"已选" : @"未选", (double)deepBytes  / (double)kDKCoolerMB, (unsigned long)deepFiles];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(selectedTotal, preview);
        });
    });
}

static unsigned long long DKCoolerPerformCleanSync(BOOL manual, NSString **summaryOut) {
    BOOL wantLogs  = DKPrefBool(DKKeyCoolerCleanLogsTemp);
    BOOL wantMedia = DKPrefBool(DKKeyCoolerCleanMediaCap);
    BOOL wantDeep  = DKPrefBool(DKKeyCoolerCleanDeepAssets);

    if (!wantLogs && !wantMedia && !wantDeep && !DKPrefBool(DKKeyCoolerMiniCache)) {
        if (summaryOut) *summaryOut = @"未勾选任何清理分类，请先开启「过期日志/临时」或「视频/图片限容」。";
        return 0;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *home = NSHomeDirectory();
    if (!home.length) return 0;

    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-kDKCoolerExpiredAgeSec];
    unsigned long long logsFreed = 0, mediaFreed = 0, deepFreed = 0;

    if (wantLogs && !DKCoolerCleanShouldAbort()) {
        for (NSString *rel in DKCoolerLogsTempRelPaths()) {
            if (DKCoolerCleanShouldAbort()) break;
            logsFreed += DKCoolerProcessExpiredFilesInDir(fm, [home stringByAppendingPathComponent:rel], cutoff, NO, NULL);
        }
        if (!DKCoolerCleanShouldAbort()) {
            logsFreed += DKCoolerProcessALogReadyArchives(fm, [home stringByAppendingPathComponent:@"Library/alog"], cutoff, NO, NULL);
        }
    }

    if (wantMedia && !DKCoolerCleanShouldAbort()) {
        NSDictionary<NSString *, NSNumber *> *caps = DKCoolerMediaLRUCaps();
        for (NSString *rel in caps) {
            if (DKCoolerCleanShouldAbort()) break;
            mediaFreed += DKCoolerProcessDirectoryLRU(fm, [home stringByAppendingPathComponent:rel], caps[rel].unsignedLongLongValue, NO, NULL);
        }
    }

    if (wantDeep && !DKCoolerCleanShouldAbort()) {
        for (NSString *rel in DKCoolerDeepAssetRelPaths()) {
            if (DKCoolerCleanShouldAbort()) break;
            deepFreed += DKCoolerProcessDeepDir(fm, [home stringByAppendingPathComponent:rel], NO, NULL);
        }
    }

    uint64_t mini = DKMiniExpired(NO);
    unsigned long long totalFreed = mini + logsFreed + mediaFreed + deepFreed;
    BOOL aborted = DKCoolerCleanShouldAbort();
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"MM-dd HH:mm";
    NSString *timeStr = [fmt stringFromDate:[NSDate date]];
    NSString *modeTag = manual ? @"手动" : @"定期";
    NSString *summary = [NSString stringWithFormat:@"%@ [%@] 释放 %.2f MB（日志 %.2f / 影音 %.2f / 深度 %.2f / 小程序 %.2f）%@",
                         timeStr,
                         modeTag,
                         (double)totalFreed / (double)kDKCoolerMB,
                         (double)logsFreed  / (double)kDKCoolerMB,
                         (double)mediaFreed / (double)kDKCoolerMB,
                         (double)deepFreed  / (double)kDKCoolerMB, (double)mini / kDKCoolerMB,
                         aborted ? @" [切回前台已中止]" : @""];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (!aborted) {
        [ud setDouble:[[NSDate date] timeIntervalSince1970] forKey:kDKCoolerLastCleanTimestampKey];
    }
    [ud setObject:summary forKey:kDKCoolerLastCleanSummaryKey];
    DKAppendCleanHistoryRecord(summary);

    DKCoolerRecordNote(@"M6-StorageCleaner", summary);
    DKLogHookEvent(@"Cooler", @"StorageCleaner", summary);
    if (summaryOut) *summaryOut = summary;
    return totalFreed;
}

void DKCoolerRunStorageClean(BOOL manual, void (^completion)(unsigned long long freedBytes, NSString *summary)) {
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
        atomic_store_explicit(&gDKCleanCancelled, true, memory_order_relaxed);
        if (bgTask != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:bgTask];
            bgTask = UIBackgroundTaskInvalid;
        }
    }];

    dispatch_async(DKCoolerCleanQueue(), ^{
        NSString *summary = nil;
        unsigned long long freed = DKCoolerPerformCleanSync(manual, &summary);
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

void DKCoolerRunStorageCleanNow(void (^completion)(unsigned long long freedBytes, NSString *summary)) {
    DKCoolerRunStorageClean(YES, completion);
}

NSString *DKCoolerLastCleanSummary(void) {
    NSString *s = [[NSUserDefaults standardUserDefaults] stringForKey:kDKCoolerLastCleanSummaryKey];
    return s.length ? s : @"尚未执行";
}

NSString *DKCoolerCleanHistoryText(void) {
    NSArray *list = [[NSUserDefaults standardUserDefaults] arrayForKey:kDKCoolerCleanHistoryKey];
    if (![list isKindOfClass:NSArray.class] || list.count == 0) {
        return @"暂无历史清理记录。";
    }
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < list.count; i++) {
        [out appendFormat:@"%lu. %@\n", (unsigned long)(i + 1), list[i]];
    }
    return [out copy];
}

__attribute__((constructor))
static void DKCoolerStorageCleanerInit(void) {
    DKCoolerRecordNote(@"M6-StorageCleaner", @"分级缓存管理已就绪（仅清已选分类，永久保护草稿/登录/IM/Gecko/MMKV/订单/近期诊断）");
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    atomic_store_explicit(&gDKCleanCancelled, true, memory_order_relaxed);
                }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    if (!DKPrefBool(DKKeyCoolerAutoCleanStorage)) return;
                    if (!DKPrefBool(DKKeyCoolerCleanLogsTemp) &&
                        !DKPrefBool(DKKeyCoolerCleanMediaCap) &&
                        !DKPrefBool(DKKeyCoolerCleanDeepAssets) && !DKPrefBool(DKKeyCoolerMiniCache)) {
                        return;
                    }
                    NSTimeInterval last = [[NSUserDefaults standardUserDefaults] doubleForKey:kDKCoolerLastCleanTimestampKey];
                    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
                    if (last > 0 && (now - last) < kDKCoolerCleanCooldown) return;
                    DKCoolerRunStorageClean(NO, nil);
                }];
}
