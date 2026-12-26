// DKCoolerGeckoManager.m — M6 独立 Gecko 动态资源管理（尝试/成功双冷却 + 纯 C 低分配遍历 + 非必要后台预下载限流）。

#import "DKCoolerGeckoManager.h"
#import "DKCoolerStorageCleaner.h"
#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import "DKHookLogger.h"
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <dirent.h>
#import <fcntl.h>
#import <objc/message.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

static NSString *const kDKGeckoLastSuccessTsKey     = @"DYKillerCoolerGeckoLastSuccessTs";
static NSString *const kDKGeckoLastAttemptTsKey     = @"DYKillerCoolerGeckoLastAttemptTs";
static NSString *const kDKGeckoLastOutcomeKey       = @"DYKillerCoolerGeckoLastOutcome";
static NSString *const kDKGeckoLastMeasuredBytesKey = @"DYKillerCoolerGeckoLastMeasuredBytes";
static NSString *const kDKGeckoLastSummaryKey       = @"DYKillerCoolerGeckoLastSummary";
static NSString *const kDKGeckoHistoryKey           = @"DYKillerCoolerGeckoHistoryV1";
static NSString *const kDKGeckoCleanedMapKey        = @"DYKillerCoolerGeckoCleanedSnapshotV1";

static const NSTimeInterval kDKGeckoSuccessCooldown = 24.0 * 3600.0; // 成功清理后 24h 冷却
static const NSTimeInterval kDKGeckoAbortedCooldown = 30.0 * 60.0;   // 部分清理切前台中止后 30min 冷却，防止反复全扫
static const NSTimeInterval kDKGeckoBelowThCooldown = 2.0 * 3600.0;  // 低于阈值时 2h 冷却，防止每次退后台重扫
static const NSTimeInterval kDKGeckoOldVerAgeSec    = 24.0 * 3600.0;
static const unsigned long long kDKGeckoMB          = 1024ULL * 1024ULL;
static const NSUInteger kDKGeckoMaxHistory          = 10;

static atomic_bool gDKGeckoInFlight  = false;
static atomic_bool gDKGeckoCancelled = false;

static atomic_bool gDKGeckoPreloadLimitActive = false;
static atomic_uint_fast64_t gDKGeckoPreloadBlockedCount = 0;
static atomic_uint_fast32_t gDKGeckoPreloadHookedMethods = 0;
static atomic_uint_fast64_t gDKGeckoLastBytesAtomic = 0;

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
    NSInteger idx = DKPrefInteger(DKKeyCoolerGeckoThresholdMB);
    if (idx == 1) return 150ULL * kDKGeckoMB;
    if (idx == 2) return 300ULL * kDKGeckoMB;
    if (idx == 3) return 400ULL * kDKGeckoMB;
    return 200ULL * kDKGeckoMB;
}

uint64_t DKCoolerGeckoLastMeasuredBytes(void) {
    return (uint64_t)atomic_load_explicit(&gDKGeckoLastBytesAtomic, memory_order_relaxed);
}

uint64_t DKCoolerGeckoPreloadBlockedHitCount(void) {
    return (uint64_t)atomic_load_explicit(&gDKGeckoPreloadBlockedCount, memory_order_relaxed);
}

uint32_t DKCoolerGeckoPreloadHookedMethodCount(void) {
    return (uint32_t)atomic_load_explicit(&gDKGeckoPreloadHookedMethods, memory_order_relaxed);
}

#pragma mark - 纯 C 低分配目录大小计算（零 ObjC 临时对象，每 32 项检查取消标志）

static uint64_t DKGeckoDirSizeCInternal(int parentFD, const char *relName, int depth, uint32_t *counter) {
    if (depth > 8 || DKGeckoShouldAbort()) return 0;
    int fd = openat(parentFD, relName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (fd < 0) return 0;
    DIR *dir = fdopendir(fd);
    if (!dir) {
        close(fd);
        return 0;
    }
    uint64_t total = 0;
    struct dirent *ent = NULL;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (((++(*counter)) & 0x1F) == 0 && DKGeckoShouldAbort()) break;
        struct stat sb;
        if (fstatat(fd, ent->d_name, &sb, AT_SYMLINK_NOFOLLOW) != 0) continue;
        if (S_ISREG(sb.st_mode)) {
            if (sb.st_size > 0) total += (uint64_t)sb.st_size;
        } else if (S_ISDIR(sb.st_mode)) {
            total += DKGeckoDirSizeCInternal(fd, ent->d_name, depth + 1, counter);
        }
    }
    closedir(dir); // 同时关闭 fd
    return total;
}

static unsigned long long DKGeckoDirSizeFast(NSString *dirPath) {
    if (!dirPath.length || DKGeckoShouldAbort()) return 0;
    int fd = open(dirPath.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (fd < 0) return 0;
    DIR *dir = fdopendir(fd);
    if (!dir) {
        close(fd);
        return 0;
    }
    uint64_t total = 0;
    uint32_t counter = 0;
    struct dirent *ent = NULL;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (((++counter) & 0x1F) == 0 && DKGeckoShouldAbort()) break;
        struct stat sb;
        if (fstatat(fd, ent->d_name, &sb, AT_SYMLINK_NOFOLLOW) != 0) continue;
        if (S_ISREG(sb.st_mode)) {
            if (sb.st_size > 0) total += (uint64_t)sb.st_size;
        } else if (S_ISDIR(sb.st_mode)) {
            total += DKGeckoDirSizeCInternal(fd, ent->d_name, 1, &counter);
        }
    }
    closedir(dir);
    return (unsigned long long)total;
}

#pragma mark - 严格频道分类与保护白名单（基于 custom8 / custom9_diff.csv 实证）

/// 永久受保护的团购 / POI / 订单 / 支付 / 核心 UI / 混合频道（含 morphling_high/normal/life）：绝不清理、绝不限流。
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
            // 核心 UI / 评论 / 搜索 / 个人页 / IM / 播放器 / 运行时 / 混合 Morphling 频道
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

static BOOL DKGeckoIsCleanableLiveChannel(NSString *channel) {
    if (DKGeckoIsProtectedChannel(channel)) return NO;
    NSString *lower = channel.lowercaseString;
    return ([lower hasPrefix:@"live_douyin_"] ||
            [lower hasPrefix:@"formatlive_"] ||
            [lower isEqualToString:@"z_live_lynx_template"]);
}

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

/// 确认纯非必要后台预下载的直播与非核心 Morphling 频道（严格排除 morphling_high/normal/life 等混合频道）。
static BOOL DKGeckoIsNonEssentialPreloadTarget(NSString *target) {
    if (![target isKindOfClass:NSString.class] || !target.length) return NO;
    if (DKGeckoIsProtectedChannel(target)) return NO;
    NSString *lower = target.lowercaseString;
    static NSArray<NSString *> *exactTokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exactTokens = @[
            // 确认非核心直播预下载（custom9_diff.csv 实测 +26.65 MB）
            @"live_douyin_3x",
            @"live_douyin_webp",
            @"formatlive_3x_image",
            @"z_live_lynx_template",
            // 确认非核心 Morphling 活动/热点/医疗/电商营销（严格排除 morphling_high/normal/life）
            @"morphling_activity",
            @"morphling_hotspot",
            @"morphling_medical",
            @"morphling_ecom_",
        ];
    });
    for (NSString *tok in exactTokens) {
        if ([lower containsString:tok]) return YES;
    }
    return NO;
}

#pragma mark - 独立后台预下载限流（DKKeyCoolerGeckoMgrEnabled && DKKeyCoolerGeckoLimitPreload）

static os_unfair_lock gDKGeckoPreloadLock = OS_UNFAIR_LOCK_INIT;
static const CFTimeInterval kDKGeckoCircuitWindow = 15.0;
static const NSUInteger kDKGeckoCircuitMaxHits = 3;

static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *DKGeckoCircuitTable(void) {
    static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [NSMutableDictionary dictionary]; });
    return t;
}

static BOOL DKGeckoCircuitAllowBlock(NSString *rawKey) {
    if (!rawKey.length) return NO;
    NSRange cut = [rawKey rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"?#"]];
    NSString *key = (cut.location != NSNotFound) ? [rawKey substringToIndex:cut.location] : rawKey;
    if (key.length > 160) key = [key substringToIndex:160];
    key = key.lowercaseString;

    NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *table = DKGeckoCircuitTable();
    CFTimeInterval now = CACurrentMediaTime();
    BOOL allow = YES;

    os_unfair_lock_lock(&gDKGeckoPreloadLock);
    if (table.count > 128) {
        NSMutableArray<NSString *> *expired = [NSMutableArray array];
        for (NSString *k in table) {
            NSArray<NSNumber *> *r = table[k];
            if (r.count < 2 || (now - r[0].doubleValue) > kDKGeckoCircuitWindow) [expired addObject:k];
        }
        [table removeObjectsForKeys:expired];
    }
    NSArray<NSNumber *> *rec = table[key];
    NSUInteger cnt = 0;
    CFTimeInterval start = now;
    if (rec.count == 2 && (now - rec[0].doubleValue) <= kDKGeckoCircuitWindow) {
        start = rec[0].doubleValue;
        cnt = rec[1].unsignedIntegerValue;
    }
    if (cnt >= kDKGeckoCircuitMaxHits) {
        allow = NO;
    } else {
        table[key] = @[ @(start), @(cnt + 1) ];
        allow = YES;
    }
    os_unfair_lock_unlock(&gDKGeckoPreloadLock);
    return allow;
}

static NSString *DKGeckoExtractPreloadTarget(id obj) {
    if (!obj) return nil;
    if ([obj isKindOfClass:NSString.class]) {
        return DKGeckoIsNonEssentialPreloadTarget((NSString *)obj) ? (NSString *)obj : nil;
    }
    if ([obj isKindOfClass:NSURL.class]) {
        NSString *s = [(NSURL *)obj absoluteString];
        return DKGeckoIsNonEssentialPreloadTarget(s) ? s : nil;
    }
    static SEL sels[5];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sels[0] = NSSelectorFromString(@"channel");
        sels[1] = NSSelectorFromString(@"geckoChannel");
        sels[2] = NSSelectorFromString(@"urlString");
        sels[3] = NSSelectorFromString(@"URLString");
        sels[4] = NSSelectorFromString(@"url");
    });
    for (int i = 0; i < 5; i++) {
        SEL s = sels[i];
        if (!s || ![obj respondsToSelector:s]) continue;
        Method m = class_getInstanceMethod(object_getClass(obj), s);
        if (!m) continue;
        char ret[8] = {0};
        method_getReturnType(m, ret, sizeof(ret));
        if (ret[0] != '@') continue;
        id val = ((id (*)(id, SEL))objc_msgSend)(obj, s);
        if ([val isKindOfClass:NSString.class] && DKGeckoIsNonEssentialPreloadTarget((NSString *)val)) return (NSString *)val;
        if ([val isKindOfClass:NSURL.class]) {
            NSString *str = [(NSURL *)val absoluteString];
            if (DKGeckoIsNonEssentialPreloadTarget(str)) return str;
        }
    }
    return nil;
}

static id DKGeckoFilterPreloadArray(id input, BOOL *changedOut) {
    if (![input isKindOfClass:NSArray.class]) return input;
    NSArray *arr = (NSArray *)input;
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:arr.count];
    BOOL changed = NO;
    for (id item in arr) {
        if ([item isKindOfClass:NSString.class] &&
            DKGeckoIsNonEssentialPreloadTarget((NSString *)item) &&
            DKGeckoCircuitAllowBlock((NSString *)item)) {
            changed = YES;
            atomic_fetch_add_explicit(&gDKGeckoPreloadBlockedCount, 1, memory_order_relaxed);
            continue;
        }
        [kept addObject:item];
    }
    if (changedOut) *changedOut = changed;
    if (!changed) return arr;
    return [arr isKindOfClass:NSMutableArray.class] ? kept : [kept copy];
}

static BOOL DKGeckoAllArgsAreObjects(Method m) {
    unsigned int n = method_getNumberOfArguments(m);
    for (unsigned int i = 2; i < n; i++) {
        char t[16] = {0};
        method_getArgumentType(m, i, t, sizeof(t));
        if (t[0] != '@') return NO;
    }
    return YES;
}

static BOOL DKGeckoIsReadOnlyGetter(const char *selName) {
    if (!selName) return YES;
    return (strstr(selName, "preloaded") != NULL ||
            strstr(selName, "Preloaded") != NULL ||
            strstr(selName, "ForKey") != NULL ||
            strstr(selName, "ForURL") != NULL ||
            strstr(selName, "Status") != NULL ||
            strstr(selName, "State") != NULL ||
            strstr(selName, "Count") != NULL ||
            strstr(selName, "Cache") != NULL);
}

static BOOL DKGeckoHookVoidPreload(NSString *mod, NSString *clsName, SEL sel, BOOL isClassMethod) {
    Class cls = NSClassFromString(clsName);
    if (!cls) return NO;
    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m || !DKGeckoAllArgsAreObjects(m) || DKCoolerMethodHasBlockArg(m)) return NO;

    char ret[16] = {0};
    method_getReturnType(m, ret, sizeof(ret));
    if (ret[0] != 'v') return NO;

    unsigned int argc = method_getNumberOfArguments(m);
    __block IMP origIMP = NULL;
    id block = nil;

    if (argc == 3) {
        block = ^(id self, id a1) {
            id f1 = a1;
            if (atomic_load_explicit(&gDKGeckoPreloadLimitActive, memory_order_relaxed)) {
                if ([a1 isKindOfClass:NSArray.class] && [(NSArray *)a1 count] > 0) {
                    BOOL changed = NO;
                    id cand = DKGeckoFilterPreloadArray(a1, &changed);
                    if (changed) {
                        if ([(NSArray *)cand count] == 0) return;
                        f1 = cand;
                    }
                } else {
                    NSString *hit = DKGeckoExtractPreloadTarget(a1);
                    if (hit && DKGeckoCircuitAllowBlock(hit)) {
                        atomic_fetch_add_explicit(&gDKGeckoPreloadBlockedCount, 1, memory_order_relaxed);
                        return;
                    }
                }
            }
            if (origIMP) ((void (*)(id, SEL, id))origIMP)(self, sel, f1);
        };
    } else if (argc == 4) {
        block = ^(id self, id a1, id a2) {
            id f1 = a1, f2 = a2;
            if (atomic_load_explicit(&gDKGeckoPreloadLimitActive, memory_order_relaxed)) {
                if ([a1 isKindOfClass:NSArray.class] && [(NSArray *)a1 count] > 0) {
                    BOOL changed = NO;
                    id cand = DKGeckoFilterPreloadArray(a1, &changed);
                    if (changed) {
                        if ([(NSArray *)cand count] == 0) return;
                        f1 = cand;
                    }
                } else if ([a2 isKindOfClass:NSArray.class] && [(NSArray *)a2 count] > 0) {
                    BOOL changed = NO;
                    id cand = DKGeckoFilterPreloadArray(a2, &changed);
                    if (changed) {
                        if ([(NSArray *)cand count] == 0) return;
                        f2 = cand;
                    }
                } else {
                    NSString *hit = DKGeckoExtractPreloadTarget(a1) ?: DKGeckoExtractPreloadTarget(a2);
                    if (hit && DKGeckoCircuitAllowBlock(hit)) {
                        atomic_fetch_add_explicit(&gDKGeckoPreloadBlockedCount, 1, memory_order_relaxed);
                        return;
                    }
                }
            }
            if (origIMP) ((void (*)(id, SEL, id, id))origIMP)(self, sel, f1, f2);
        };
    } else {
        return NO;
    }

    return isClassMethod
        ? DKCoolerReplaceClassMethod(mod, clsName, sel, block, &origIMP)
        : DKCoolerReplaceInstanceMethod(mod, clsName, sel, block, &origIMP);
}

static void DKInstallGeckoPreloadHooksOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *mod = @"M6-GeckoPreloadLimit";
        // 仅扫描已知后台轮询/预载类，不碰前台按需 IESGurdKit syncResources / fetchResource
        NSArray<NSString *> *exactPollClasses = @[
            @"IESGurdPollingManager",
            @"IESGurdLazyResourcesManager",
            @"IESForestKit",
            @"BDXForestKit",
            @"BDXResourceLoader",
        ];
        NSUInteger hooked = 0;
        for (NSString *clsName in exactPollClasses) {
            Class cls = NSClassFromString(clsName);
            if (!cls) continue;
            for (int pass = 0; pass < 2; pass++) {
                BOOL isClass = (pass == 1);
                Class target = isClass ? object_getClass(cls) : cls;
                unsigned int mCount = 0;
                Method *methods = class_copyMethodList(target, &mCount);
                if (!methods) continue;
                for (unsigned int j = 0; j < mCount; j++) {
                    SEL sel = method_getName(methods[j]);
                    const char *sn = sel_getName(sel);
                    if (!sn || DKGeckoIsReadOnlyGetter(sn)) continue;
                    if (strncmp(sn, "preload", 7) == 0 ||
                        strncmp(sn, "prefetch", 8) == 0 ||
                        strncmp(sn, "pollWith", 8) == 0) {
                        if (DKGeckoHookVoidPreload(mod, clsName, sel, isClass)) {
                            hooked++;
                        }
                    }
                }
                free(methods);
            }
        }
        atomic_store_explicit(&gDKGeckoPreloadHookedMethods, (uint32_t)hooked, memory_order_relaxed);
        DKCoolerRecordNote(mod, [NSString stringWithFormat:@"后台非必要预下载限流命中 %lu 个无回调 void 方法", (unsigned long)hooked]);
    });
}

void DKCoolerGeckoRefreshPreloadFlag(void) {
    BOOL active = DKPrefBool(DKKeyCoolerGeckoMgrEnabled) && DKPrefBool(DKKeyCoolerGeckoLimitPreload);
    atomic_store_explicit(&gDKGeckoPreloadLimitActive, active ? true : false, memory_order_relaxed);
    if (active) {
        DKInstallGeckoPreloadHooksOnce();
    }
}

#pragma mark - 路径安全与官方接口清理

static BOOL DKGeckoPathIsSafeCacheChild(NSString *path, NSString *gurdRoot) {
    if (!path.length || !gurdRoot.length) return NO;
    NSString *normPath = [[path stringByResolvingSymlinksInPath] stringByStandardizingPath];
    NSString *normRoot = [[gurdRoot stringByResolvingSymlinksInPath] stringByStandardizingPath];
    if (![normPath hasPrefix:[normRoot stringByAppendingString:@"/"]]) return NO;
    if ([normPath containsString:@"/.inactive"] ||
        [normPath containsString:@"gurd_internal_packages"] ||
        [normPath containsString:@"TTNetDownloaderTopDir"] ||
        [normPath containsString:@"kAWEPublishLocalVideoStorageFolder"]) {
        return NO;
    }
    return YES;
}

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
        [verDirs addObject:@{
            @"ver": @([name longLongValue]),
            @"path": full,
            @"mtime": attrs.fileModificationDate ?: [NSDate date],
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
    for (NSUInteger i = 1; i < verDirs.count; i++) {
        if ([(NSDate *)verDirs[i][@"mtime"] compare:cutoff] == NSOrderedAscending) {
            [expired addObject:verDirs[i][@"path"]];
        }
    }
    return [expired copy];
}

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
        @autoreleasepool {
            atomic_store_explicit(&gDKGeckoCancelled, false, memory_order_relaxed);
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
                @autoreleasepool {
                    NSString *akPath = [gurdRoot stringByAppendingPathComponent:ak];
                    BOOL akDir = NO;
                    if (![fm fileExistsAtPath:akPath isDirectory:&akDir]) continue;
                    if (!akDir) {
                        NSDictionary *a = [fm attributesOfItemAtPath:akPath error:nil];
                        totalBytes += [a fileSize];
                        continue;
                    }
                    if ([ak isEqualToString:@".inactive"]) {
                        unsigned long long sz = DKGeckoDirSizeFast(akPath);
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
                        unsigned long long sz = DKGeckoDirSizeFast(chPath);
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
                                expBytes += DKGeckoDirSizeFast(od);
                                expCnt++;
                            }
                        }
                    }
                }
            }

            atomic_store_explicit(&gDKGeckoLastBytesAtomic, (uint64_t)totalBytes, memory_order_relaxed);
            [[NSUserDefaults standardUserDefaults] setDouble:(double)totalBytes forKey:kDKGeckoLastMeasuredBytesKey];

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
                @"总开关：%@ | 后台预载限流：%@（拦截 %llu 次）\n"
                @"自动阈值：%llu MB\n\n"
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
                (mgrOn && DKPrefBool(DKKeyCoolerGeckoLimitPreload)) ? @"已开启" : @"已关闭",
                (unsigned long long)DKCoolerGeckoPreloadBlockedHitCount(),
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
        }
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

    NSTimeInterval nowTs = [[NSDate date] timeIntervalSince1970];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];

    // 退后台自动模式先以纯 C 低分配扫描总占用，未达阈值时写入尝试冷却（2h），防止反复全扫
    unsigned long long beforeTotal = DKGeckoDirSizeFast(gurdRoot);
    if (DKGeckoShouldAbort()) {
        [ud setDouble:nowTs forKey:kDKGeckoLastAttemptTsKey];
        [ud setObject:@"aborted" forKey:kDKGeckoLastOutcomeKey];
        return 0;
    }
    atomic_store_explicit(&gDKGeckoLastBytesAtomic, (uint64_t)beforeTotal, memory_order_relaxed);
    [ud setDouble:(double)beforeTotal forKey:kDKGeckoLastMeasuredBytesKey];

    if (!manual && beforeTotal < DKGeckoAutoThresholdBytes()) {
        [ud setDouble:nowTs forKey:kDKGeckoLastAttemptTsKey];
        [ud setObject:@"below_threshold" forKey:kDKGeckoLastOutcomeKey];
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
        if ([ak hasPrefix:@"."]) continue;
        @autoreleasepool {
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
                    unsigned long long chBefore = DKGeckoDirSizeFast(chPath);
                    if (DKGeckoShouldAbort()) break;
                    if (DKGeckoTryOfficialCleanChannel(ak, ch, &officialApiName)) {
                        unsigned long long chAfter = [fm fileExistsAtPath:chPath] ? DKGeckoDirSizeFast(chPath) : 0;
                        if (chBefore > chAfter) freed += (chBefore - chAfter);
                        officialCount++;
                        cleanedSnapshot[[NSString stringWithFormat:@"%@/%@", ak, ch]] = @(chBefore);
                    } else {
                        skippedUnsafe++;
                    }
                }

                if (wantExp && !DKGeckoShouldAbort()) {
                    NSArray<NSString *> *oldDirs = DKGeckoExpiredVersionDirs(fm, chPath);
                    for (NSString *od in oldDirs) {
                        if (DKGeckoShouldAbort()) break;
                        if (!DKGeckoPathIsSafeCacheChild(od, gurdRoot)) continue;
                        unsigned long long sz = DKGeckoDirSizeFast(od);
                        if ([fm removeItemAtPath:od error:nil]) {
                            freed += sz;
                            expRemoved++;
                        }
                    }
                }
            }
        }
    }

    BOOL aborted = DKGeckoShouldAbort();
    unsigned long long afterEst = (beforeTotal > freed) ? (beforeTotal - freed) : 0;
    atomic_store_explicit(&gDKGeckoLastBytesAtomic, (uint64_t)afterEst, memory_order_relaxed);
    [ud setDouble:(double)afterEst forKey:kDKGeckoLastMeasuredBytesKey];

    // 区分尝试冷却与成功冷却：中止写 30min 尝试冷却，完成写 24h 成功冷却
    [ud setDouble:nowTs forKey:kDKGeckoLastAttemptTsKey];
    if (aborted) {
        [ud setObject:@"aborted" forKey:kDKGeckoLastOutcomeKey];
    } else {
        [ud setDouble:nowTs forKey:kDKGeckoLastSuccessTsKey];
        [ud setObject:@"success" forKey:kDKGeckoLastOutcomeKey];
    }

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
        aborted ? @" [切前台中止，30min 冷却]" : @""];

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
        @autoreleasepool {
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
        }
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

static BOOL DKGeckoAutoCooldownReady(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    // 1. 成功冷却：24h
    NSTimeInterval lastSuccess = [ud doubleForKey:kDKGeckoLastSuccessTsKey];
    if (lastSuccess > 0 && (now - lastSuccess) < kDKGeckoSuccessCooldown) {
        return NO;
    }
    // 2. 尝试冷却：中止 30min / 低于阈值 2h，防止反复全扫
    NSTimeInterval lastAttempt = [ud doubleForKey:kDKGeckoLastAttemptTsKey];
    if (lastAttempt > 0) {
        NSString *outcome = [ud stringForKey:kDKGeckoLastOutcomeKey];
        NSTimeInterval required = [outcome isEqualToString:@"below_threshold"] ? kDKGeckoBelowThCooldown : kDKGeckoAbortedCooldown;
        if ((now - lastAttempt) < required) {
            return NO;
        }
    }
    return YES;
}

__attribute__((constructor))
static void DKCoolerGeckoManagerInit(void) {
    double cachedBytes = [[NSUserDefaults standardUserDefaults] doubleForKey:kDKGeckoLastMeasuredBytesKey];
    if (cachedBytes > 0) {
        atomic_store_explicit(&gDKGeckoLastBytesAtomic, (uint64_t)cachedBytes, memory_order_relaxed);
    }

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
                    if (!DKGeckoAutoCooldownReady()) return;
                    DKCoolerGeckoRunClean(NO, nil);
                }];

    // 仅当总开关与「限制非必要后台预下载」同时开启时才在启动完成后懒挂载预载限流 Hook
    if (DKPrefBool(DKKeyCoolerGeckoMgrEnabled) && DKPrefBool(DKKeyCoolerGeckoLimitPreload)) {
        atomic_store_explicit(&gDKGeckoPreloadLimitActive, true, memory_order_relaxed);
        [nc addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
                        DKCoolerGeckoRefreshPreloadFlag();
                    }];
    }
}
