// DKCoolerGeckoManager.m — M6 独立 Gecko 动态资源管理实现（扫描/频道占用/预览/官方接口优先清理/重建记录/退后台取消）。

#import "DKCoolerGeckoManager.h"
#import "DKCoolerStorageCleaner.h"
#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import "DKHookLogger.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <stdatomic.h>

static NSString *const kDKGeckoLastRunTsKey      = @"DYKillerCoolerGeckoLastRunTs";
static NSString *const kDKGeckoLastSummaryKey    = @"DYKillerCoolerGeckoLastSummary";
static NSString *const kDKGeckoHistoryKey        = @"DYKillerCoolerGeckoHistoryV1";
static NSString *const kDKGeckoCleanedMapKey     = @"DYKillerCoolerGeckoCleanedSnapshotV1";
static const NSTimeInterval kDKGeckoAutoCooldown = 24.0 * 3600.0;
static const NSTimeInterval kDKGeckoOldVerAgeSec = 24.0 * 3600.0; // 旧版本至少 24h 未修改才视为过期
static const unsigned long long kDKGeckoMB       = 1024ULL * 1024ULL;
static const NSUInteger kDKGeckoMaxHistory       = 10;

static atomic_bool gDKGeckoInFlight  = false;
static atomic_bool gDKGeckoCancelled = false;

static dispatch_queue_t DKGeckoQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0);
        q = dispatch_queue_create("com.dykiller.cooler.gecko", attr);
    });
    return q;
}

static inline BOOL DKGeckoShouldAbort(void) {
    return atomic_load_explicit(&gDKGeckoCancelled, memory_order_relaxed);
}

static unsigned long long DKGeckoAutoThresholdBytes(void) {
    // 0: 200 MB（默认）/ 1: 150 MB / 2: 300 MB / 3: 400 MB
    NSInteger idx = DKPrefInteger(DKKeyCoolerGeckoThresholdMB);
    if (idx == 1) return 150ULL * kDKGeckoMB;
    if (idx == 2) return 300ULL * kDKGeckoMB;
    if (idx == 3) return 400ULL * kDKGeckoMB;
    return 200ULL * kDKGeckoMB;
}

#pragma mark - 严格频道分类与保护白名单（基于 custom8 / gecko_diff.csv 实证）

/// 永久受保护的团购 / POI / 订单 / 支付 / 核心 UI / 混合频道：绝不清理。
static BOOL DKGeckoIsProtectedChannel(NSString *channel) {
    if (!channel.length || [channel hasPrefix:@"."]) return YES;
    NSString *lower = channel.lowercaseString;
    static NSArray<NSString *> *protectedSubstrings;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        protectedSubstrings = @[
            // 团购 / POI / 本地生活 / 订单 / 支付 / 收银台
            @"poi_", @"groupon", @"life_", @"nearby_", @"cashdesk",
            @"cjpay", @"cjzf", @"pay_", @"order", @"canal_", @"local_service",
            // 核心 UI / 评论 / 搜索 / 个人页 / IM / 播放器 / 运行时 / 混合通用频道
            @"fe_lynx_main", @"dux_", @"comment_", @"search_", @"profile_",
            @"im_resource", @"im_js_runtime", @"im_x_", @"friends_",
            @"mix_page", @"pia_runtime", @"music_resource", @"tabbar_",
            @"jssdk", @"public_lynx", @"roma_schema", @"pns_ruler",
            @"morphling_high", @"morphling_normal", @"morphling_life",
            @"gecko_hybrid_prefetch_config", @"container_config", @"bcm_", @"btm_",
            @"video_abstract", @"webcast_lynxview",
        ];
    });
    for (NSString *tok in protectedSubstrings) {
        if ([lower containsString:tok]) return YES;
    }
    return NO;
}

/// 严格验证可回收的直播频道（仅精确匹配实证非核心直播资源）。
static BOOL DKGeckoIsCleanableLiveChannel(NSString *channel) {
    if (DKGeckoIsProtectedChannel(channel)) return NO;
    NSString *lower = channel.lowercaseString;
    return ([lower hasPrefix:@"live_douyin_"] ||
            [lower hasPrefix:@"formatlive_"] ||
            [lower isEqualToString:@"z_live_lynx_template"]);
}

/// 严格验证可回收的商城/电商营销频道（绝不含 ecommerce_order_detail_aweme 等订单频道）。
static BOOL DKGeckoIsCleanableMallChannel(NSString *channel) {
    if (DKGeckoIsProtectedChannel(channel)) return NO;
    NSString *lower = channel.lowercaseString;
    return ([lower hasPrefix:@"ecom_mall_"] ||
            [lower hasPrefix:@"mall_channel_"] ||
            [lower hasPrefix:@"ecommerce_market_ug"] ||
            [lower hasPrefix:@"morphling_ecom_"] ||
            [lower isEqualToString:@"ecom_daily_good_coupon"] ||
            [lower isEqualToString:@"ecom_pdp_card_template"] ||
            [lower isEqualToString:@"ecom_mix_h5"]);
}

/// 检查给定路径是否在合法的 gurd_cache 目录下且不触碰 .inactive / gurd_internal_packages / TTNetDownloaderTopDir。
static BOOL DKGeckoPathIsSafeCacheChild(NSString *path, NSString *gurdRoot) {
    if (!path.length || !gurdRoot.length) return NO;
    NSString *normPath = [[path stringByResolvingSymlinksInPath] stringByStandardizingPath];
    NSString *normRoot = [[gurdRoot stringByResolvingSymlinksInPath] stringByStandardizingPath];
    if (![normPath hasPrefix:[normRoot stringByAppendingString:@"/"]]) return NO;
    // .inactive 不代表可删（实证包含刚解压的 poi_ng_order_center 与 live_douyin_3x），一律跳过
    if ([normPath containsString:@"/.inactive"] ||
        [normPath containsString:@"gurd_internal_packages"] ||
        [normPath containsString:@"TTNetDownloaderTopDir"] ||
        [normPath containsString:@"kAWEPublishLocalVideoStorageFolder"]) {
        return NO;
    }
    return YES;
}

static unsigned long long DKGeckoDirSize(NSFileManager *fm, NSString *dirPath) {
    if (DKGeckoShouldAbort()) return 0;
    unsigned long long total = 0;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:dirPath];
    NSString *rel = nil;
    while ((rel = [en nextObject])) {
        if (DKGeckoShouldAbort()) break;
        NSString *full = [dirPath stringByAppendingPathComponent:rel];
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
        if (attrs && [attrs.fileType isEqualToString:NSFileTypeRegular]) {
            total += [attrs fileSize];
        }
    }
    return total;
}

/// 找出频道目录下可安全清理的过期旧版本号子目录（仅当存在 >= 2 个纯数字版本目录且旧版本 mtime > 24h 时返回旧版本列表，始终保留最大版本号）。
static NSArray<NSString *> *DKGeckoExpiredVersionDirs(NSFileManager *fm, NSString *channelDir) {
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:channelDir error:nil];
    if (entries.count < 2) return @[];

    NSMutableArray<NSDictionary *> *verDirs = [NSMutableArray array];
    NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
    for (NSString *name in entries) {
        if (!name.length || [name rangeOfCharacterFromSet:nonDigits].location != NSNotFound) continue;
        NSString *full = [channelDir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || !isDir) continue;
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
        NSDate *mtime = attrs.fileModificationDate;
        [verDirs addObject:@{
            @"ver": @([name longLongValue]),
            @"path": full,
            @"mtime": mtime ?: [NSDate date],
        }];
    }
    if (verDirs.count < 2) return @[];

    [verDirs sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        long long va = [a[@"ver"] longLongValue], vb = [b[@"ver"] longLongValue];
        if (va != vb) return (va > vb) ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];

    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-kDKGeckoOldVerAgeSec];
    NSMutableArray<NSString *> *expired = [NSMutableArray array];
    // 索引 0 为最新版本号，永久保留；仅检查索引 >= 1 的旧版本
    for (NSUInteger i = 1; i < verDirs.count; i++) {
        NSDate *mtime = verDirs[i][@"mtime"];
        if ([mtime compare:cutoff] == NSOrderedAscending) {
            [expired addObject:verDirs[i][@"path"]];
        }
    }
    return [expired copy];
}

#pragma mark - 优先尝试官方 IESGurd 清理接口（无法验证一致性则跳过，绝不硬删正在用频道）

static BOOL DKGeckoTryOfficialCleanChannel(NSString *accessKey, NSString *channel, NSString **usedApiOut) {
    if (!accessKey.length || !channel.length) return NO;
    static NSArray<NSString *> *candidateClasses;
    static NSArray<NSString *> *candidateSels;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        candidateClasses = @[ @"IESGurdKit", @"IESGurdCacheCleaner", @"IESGurdResourceManager", @"IESGurdResourcesManager" ];
        candidateSels = @[
            @"cleanCacheForAccessKey:channel:",
            @"removeCacheForAccessKey:channel:",
            @"clearCacheForAccessKey:channel:",
            @"deleteResourcesForAccessKey:channel:",
        ];
    });

    for (NSString *clsName in candidateClasses) {
        Class cls = NSClassFromString(clsName);
        if (!cls) continue;
        for (NSString *selName in candidateSels) {
            SEL sel = NSSelectorFromString(selName);
            Method cm = class_getClassMethod(cls, sel);
            if (cm && method_getNumberOfArguments(cm) == 4) {
                char a2[8] = {0}, a3[8] = {0};
                method_getArgumentType(cm, 2, a2, sizeof(a2));
                method_getArgumentType(cm, 3, a3, sizeof(a3));
                if (a2[0] == '@' && a3[0] == '@') {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(cls, sel, accessKey, channel);
                    if (usedApiOut) *usedApiOut = [NSString stringWithFormat:@"+[%@ %@]", clsName, selName];
                    return YES;
                }
            }
        }
    }
    return NO;
}

#pragma mark - 历史记录与重建回流统计

static void DKGeckoAppendHistory(NSString *line) {
    if (!line.length) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSArray *prev = [ud arrayForKey:kDKGeckoHistoryKey];
    NSMutableArray<NSString *> *list = [prev isKindOfClass:NSArray.class] ? [prev mutableCopy] : [NSMutableArray array];
    [list insertObject:line atIndex:0];
    if (list.count > kDKGeckoMaxHistory) {
        [list removeObjectsInRange:NSMakeRange(kDKGeckoMaxHistory, list.count - kDKGeckoMaxHistory)];
    }
    [ud setObject:[list copy] forKey:kDKGeckoHistoryKey];
}

#pragma mark - 扫描预览与分类清理实现

void DKCoolerGeckoScanPreview(void (^completion)(unsigned long long reclaimableBytes, NSString *reportText)) {
    BOOL mgrOn     = DKPrefBool(DKKeyCoolerGeckoMgrEnabled);
    BOOL wantLive  = DKPrefBool(DKKeyCoolerGeckoCleanLive);
    BOOL wantMall  = DKPrefBool(DKKeyCoolerGeckoCleanMall);
    BOOL wantExp   = DKPrefBool(DKKeyCoolerGeckoCleanExpired);

    dispatch_async(DKGeckoQueue(), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *gurdRoot = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/gurd_cache"];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:gurdRoot isDirectory:&isDir] || !isDir) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(0, @"未找到 Library/Application Support/gurd_cache 目录。");
            });
            return;
        }

        unsigned long long totalBytes = 0;
        unsigned long long inactiveBytes = 0;
        unsigned long long liveBytes = 0, mallBytes = 0, expBytes = 0;
        NSUInteger liveCnt = 0, mallCnt = 0, expCnt = 0;
        NSMutableArray<NSDictionary *> *allChannels = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSNumber *> *currentSizes = [NSMutableDictionary dictionary];

        NSArray<NSString *> *topEntries = [fm contentsOfDirectoryAtPath:gurdRoot error:nil];
        for (NSString *ak in topEntries) {
            NSString *akPath = [gurdRoot stringByAppendingPathComponent:ak];
            BOOL akDir = NO;
            if (![fm fileExistsAtPath:akPath isDirectory:&akDir]) continue;
            if (!akDir) {
                NSDictionary *a = [fm attributesOfItemAtPath:akPath error:nil];
                totalBytes += [a fileSize];
                continue;
            }
            if ([ak isEqualToString:@".inactive"]) {
                unsigned long long sz = DKGeckoDirSize(fm, akPath);
                inactiveBytes += sz;
                totalBytes += sz;
                continue;
            }
            if ([ak hasPrefix:@"."]) continue;

            NSArray<NSString *> *channels = [fm contentsOfDirectoryAtPath:akPath error:nil];
            for (NSString *ch in channels) {
                if ([ch hasPrefix:@"."]) continue;
                NSString *chPath = [akPath stringByAppendingPathComponent:ch];
                BOOL chIsDir = NO;
                if (![fm fileExistsAtPath:chPath isDirectory:&chIsDir] || !chIsDir) continue;
                unsigned long long sz = DKGeckoDirSize(fm, chPath);
                totalBytes += sz;
                NSString *fullKey = [NSString stringWithFormat:@"%@/%@", ak, ch];
                currentSizes[fullKey] = @(sz);
                [allChannels addObject:@{ @"name": ch, @"bytes": @(sz) }];

                if (DKGeckoIsCleanableLiveChannel(ch)) {
                    liveBytes += sz;
                    liveCnt++;
                } else if (DKGeckoIsCleanableMallChannel(ch)) {
                    mallBytes += sz;
                    mallCnt++;
                }
                if (!DKGeckoIsProtectedChannel(ch)) {
                    NSArray<NSString *> *oldDirs = DKGeckoExpiredVersionDirs(fm, chPath);
                    for (NSString *od in oldDirs) {
                        expBytes += DKGeckoDirSize(fm, od);
                        expCnt++;
                    }
                }
            }
        }

        // 检查上次清理过的频道是否发生重建/回流
        NSDictionary *prevCleaned = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kDKGeckoCleanedMapKey];
        NSUInteger rebuiltCnt = 0;
        unsigned long long rebuiltBytes = 0;
        if ([prevCleaned isKindOfClass:NSDictionary.class]) {
            for (NSString *key in prevCleaned) {
                NSNumber *nowSz = currentSizes[key];
                if (nowSz && nowSz.unsignedLongLongValue > 0) {
                    rebuiltCnt++;
                    rebuiltBytes += nowSz.unsignedLongLongValue;
                }
            }
        }

        [allChannels sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            unsigned long long sa = [a[@"bytes"] unsignedLongLongValue], sb = [b[@"bytes"] unsignedLongLongValue];
            if (sa != sb) return (sa > sb) ? NSOrderedAscending : NSOrderedDescending;
            return NSOrderedSame;
        }];

        NSMutableString *topLines = [NSMutableString string];
        for (NSUInteger i = 0; i < MIN((NSUInteger)6, allChannels.count); i++) {
            [topLines appendFormat:@"  %lu. %@: %.1f MB\n",
             (unsigned long)(i + 1),
             allChannels[i][@"name"],
             (double)[allChannels[i][@"bytes"] unsignedLongLongValue] / (double)kDKGeckoMB];
        }

        unsigned long long selectedBytes = (wantLive ? liveBytes : 0) + (wantMall ? mallBytes : 0) + (wantExp ? expBytes : 0);
        NSString *report = [NSString stringWithFormat:
            @"gurd_cache 总占用：%.1f MB（含 .inactive %.1f MB，不清理）\n"
            @"总开关状态：%@ | 自动阈值：%llu MB\n\n"
            @"可安全回收预览（已选合计 %.1f MB）：\n"
            @"• 直播资源 [%@]：%.1f MB（%lu 频道）\n"
            @"• 商城营销 [%@]：%.1f MB（%lu 频道）\n"
            @"• 过期旧版本 [%@]：%.1f MB（%lu 旧目录）\n"
            @"• 上次清理后重建回流：%lu 频道（%.1f MB）\n\n"
            @"占用 Top 6 频道：\n%@\n"
            @"永久跳过：.inactive、gurd_internal_packages、TTNetDownloaderTopDir、团购/POI/订单/支付与混合频道。",
            (double)totalBytes / (double)kDKGeckoMB,
            (double)inactiveBytes / (double)kDKGeckoMB,
            mgrOn ? @"已开启" : @"已关闭",
            DKGeckoAutoThresholdBytes() / kDKGeckoMB,
            (double)selectedBytes / (double)kDKGeckoMB,
            wantLive ? @"已选" : @"未选", (double)liveBytes / (double)kDKGeckoMB, (unsigned long)liveCnt,
            wantMall ? @"已选" : @"未选", (double)mallBytes / (double)kDKGeckoMB, (unsigned long)mallCnt,
            wantExp  ? @"已选" : @"未选", (double)expBytes  / (double)kDKGeckoMB, (unsigned long)expCnt,
            (unsigned long)rebuiltCnt, (double)rebuiltBytes / (double)kDKGeckoMB,
            topLines.length ? topLines : @"  (无)\n"];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(mgrOn ? selectedBytes : 0, report);
        });
    });
}

static unsigned long long DKGeckoPerformCleanSync(BOOL manual, NSString **summaryOut) {
    if (!DKPrefBool(DKKeyCoolerGeckoMgrEnabled)) {
        if (summaryOut) *summaryOut = @"Gecko 动态资源管理总开关未开启。";
        return 0;
    }
    BOOL wantLive = DKPrefBool(DKKeyCoolerGeckoCleanLive);
    BOOL wantMall = DKPrefBool(DKKeyCoolerGeckoCleanMall);
    BOOL wantExp  = DKPrefBool(DKKeyCoolerGeckoCleanExpired);
    if (!wantLive && !wantMall && !wantExp) {
        if (summaryOut) *summaryOut = @"未开启任何 Gecko 清理子项（直播 / 商城 / 过期旧版本）。";
        return 0;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *gurdRoot = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/gurd_cache"];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:gurdRoot isDirectory:&isDir] || !isDir) {
        if (summaryOut) *summaryOut = @"未找到 gurd_cache 目录。";
        return 0;
    }

    // 退后台自动模式先检查总占用是否超过阈值（默认 200 MB）
    unsigned long long beforeTotal = DKGeckoDirSize(fm, gurdRoot);
    if (DKGeckoShouldAbort()) return 0;
    if (!manual && beforeTotal < DKGeckoAutoThresholdBytes()) {
        return 0;
    }

    unsigned long long freed = 0;
    NSUInteger officialCount = 0;
    NSUInteger expRemoved = 0;
    NSUInteger skippedUnsafe = 0;
    NSString *officialApiName = nil;
    NSMutableDictionary<NSString *, NSNumber *> *cleanedSnapshot = [NSMutableDictionary dictionary];

    NSArray<NSString *> *topEntries = [fm contentsOfDirectoryAtPath:gurdRoot error:nil];
    for (NSString *ak in topEntries) {
        if (DKGeckoShouldAbort()) break;
        if ([ak hasPrefix:@"."]) continue; // 严格跳过 .inactive 与根元数据文件
        NSString *akPath = [gurdRoot stringByAppendingPathComponent:ak];
        BOOL akDir = NO;
        if (![fm fileExistsAtPath:akPath isDirectory:&akDir] || !akDir) continue;

        NSArray<NSString *> *channels = [fm contentsOfDirectoryAtPath:akPath error:nil];
        for (NSString *ch in channels) {
            if (DKGeckoShouldAbort()) break;
            if ([ch hasPrefix:@"."] || DKGeckoIsProtectedChannel(ch)) continue;
            NSString *chPath = [akPath stringByAppendingPathComponent:ch];
            if (!DKGeckoPathIsSafeCacheChild(chPath, gurdRoot)) continue;

            BOOL isLive = wantLive && DKGeckoIsCleanableLiveChannel(ch);
            BOOL isMall = wantMall && DKGeckoIsCleanableMallChannel(ch);

            if (isLive || isMall) {
                unsigned long long chBefore = DKGeckoDirSize(fm, chPath);
                if (DKGeckoShouldAbort()) break;
                // 优先调用官方 IESGurd 接口保证内存索引与磁盘一致；若无官方接口则跳过整频道删除（仅清过期旧版本）
                if (DKGeckoTryOfficialCleanChannel(ak, ch, &officialApiName)) {
                    unsigned long long chAfter = [fm fileExistsAtPath:chPath] ? DKGeckoDirSize(fm, chPath) : 0;
                    if (chBefore > chAfter) freed += (chBefore - chAfter);
                    officialCount++;
                    cleanedSnapshot[[NSString stringWithFormat:@"%@/%@", ak, ch]] = @(chBefore);
                } else {
                    // 无法确认官方索引一致性时跳过直接删活跃频道，避免破坏 .active_metadata
                    skippedUnsafe++;
                }
            }

            // 过期旧版本清理：同一非核心频道存在 >= 2 个数字版本且旧版本超过 24h 未修改，保留最新版本
            if (wantExp && !DKGeckoShouldAbort()) {
                NSArray<NSString *> *oldDirs = DKGeckoExpiredVersionDirs(fm, chPath);
                for (NSString *od in oldDirs) {
                    if (DKGeckoShouldAbort()) break;
                    if (!DKGeckoPathIsSafeCacheChild(od, gurdRoot)) continue;
                    unsigned long long sz = DKGeckoDirSize(fm, od);
                    if ([fm removeItemAtPath:od error:nil]) {
                        freed += sz;
                        expRemoved++;
                    }
                }
            }
        }
    }

    BOOL aborted = DKGeckoShouldAbort();
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"MM-dd HH:mm";
    NSString *timeStr = [fmt stringFromDate:[NSDate date]];
    NSString *summary = [NSString stringWithFormat:
        @"%@ [%@] 释放 %.2f MB（官方接口 %lu 频道 / 旧版本 %lu 目录 / 索引安全跳过 %lu）%@",
        timeStr,
        manual ? @"手动" : @"自动",
        (double)freed / (double)kDKGeckoMB,
        (unsigned long)officialCount,
        (unsigned long)expRemoved,
        (unsigned long)skippedUnsafe,
        aborted ? @" [切回前台已中止]" : @""];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (!aborted) {
        [ud setDouble:[[NSDate date] timeIntervalSince1970] forKey:kDKGeckoLastRunTsKey];
    }
    if (cleanedSnapshot.count > 0) {
        [ud setObject:[cleanedSnapshot copy] forKey:kDKGeckoCleanedMapKey];
    }
    [ud setObject:summary forKey:kDKGeckoLastSummaryKey];
    DKGeckoAppendHistory(summary);

    if (officialApiName.length) {
        DKCoolerRecordNote(@"M6-GeckoManager", [NSString stringWithFormat:@"命中官方接口 %@", officialApiName]);
    }
    DKLogHookEvent(@"Cooler", @"GeckoManager", summary);
    if (summaryOut) *summaryOut = summary;
    return freed;
}

void DKCoolerGeckoRunClean(BOOL manual, void (^completion)(unsigned long long freedBytes, NSString *summary)) {
    bool expected = false;
    if (!atomic_compare_exchange_strong(&gDKGeckoInFlight, &expected, true)) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(0, @"Gecko 动态资源清理正在后台运行中，请稍候。");
            });
        }
        return;
    }

    atomic_store_explicit(&gDKGeckoCancelled, false, memory_order_relaxed);
    UIApplication *app = [UIApplication sharedApplication];
    __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
    bgTask = [app beginBackgroundTaskWithName:@"DKCoolerGeckoClean" expirationHandler:^{
        atomic_store_explicit(&gDKGeckoCancelled, true, memory_order_relaxed);
        if (bgTask != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:bgTask];
            bgTask = UIBackgroundTaskInvalid;
        }
    }];

    dispatch_async(DKGeckoQueue(), ^{
        NSString *summary = nil;
        unsigned long long freed = DKGeckoPerformCleanSync(manual, &summary);
        atomic_store_explicit(&gDKGeckoInFlight, false, memory_order_release);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(freed, summary ?: @"Gecko 清理完成");
            if (bgTask != UIBackgroundTaskInvalid) {
                [app endBackgroundTask:bgTask];
                bgTask = UIBackgroundTaskInvalid;
            }
        });
    });
}

NSString *DKCoolerGeckoLastSummary(void) {
    NSString *s = [[NSUserDefaults standardUserDefaults] stringForKey:kDKGeckoLastSummaryKey];
    return s.length ? s : @"尚未执行";
}

NSString *DKCoolerGeckoHistoryText(void) {
    NSArray *list = [[NSUserDefaults standardUserDefaults] arrayForKey:kDKGeckoHistoryKey];
    if (![list isKindOfClass:NSArray.class] || list.count == 0) {
        return @"暂无 Gecko 清理与重建记录。";
    }
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < list.count; i++) {
        [out appendFormat:@"%lu. %@\n", (unsigned long)(i + 1), list[i]];
    }
    return [out copy];
}

__attribute__((constructor))
static void DKCoolerGeckoManagerInit(void) {
    // 总开关默认关闭：仅在开关开启时才响应退后台自动管理，关闭时零扫描、零清理。
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    atomic_store_explicit(&gDKGeckoCancelled, true, memory_order_relaxed);
                }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    if (!DKPrefBool(DKKeyCoolerGeckoMgrEnabled)) return;
                    if (!DKPrefBool(DKKeyCoolerGeckoAutoManage)) return;
                    NSTimeInterval last = [[NSUserDefaults standardUserDefaults] doubleForKey:kDKGeckoLastRunTsKey];
                    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
                    if (last > 0 && (now - last) < kDKGeckoAutoCooldown) return;
                    DKCoolerGeckoRunClean(NO, nil);
                }];
}
