// DKCoolerGeckoManager.m — M6 独立 Gecko 动态资源管理（尝试/成功双冷却 + 纯 C 低分配遍历 + 非必要后台预下载限流）。

#import "DKCoolerGeckoManager.h"
#import "DKCoolerPerfProfiler.h"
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
            @"lotus_ai_doctor", @"xiaohe", @"medical", @"tma_", @"bdp_", @"poi_", @"groupon", @"life_", @"nearby_", @"cashdesk",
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
            @"morphling_activity", @"morphling_hotspot",
        ];
    });
    return [exactTokens containsObject:lower];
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

static atomic_bool gMiniEnabled;
static atomic_uint gMiniMethods;
uint32_t DKMiniHookCount(void) { return atomic_load(&gMiniMethods); }

static BOOL DKMiniChannel(NSString *name) {
    return [name isEqualToString:@"bdp_startpage_prefetch"] ||
           [name isEqualToString:@"tma_background_preload"] ||
           [name isEqualToString:@"tma_silent_predownload"];
}

// Only a batch whose every member is known and optional is eligible.
static id DKOptionalBatch(id input, BOOL mini) {
    if (!(mini ? atomic_load(&gMiniEnabled) : atomic_load(&gDKGeckoPreloadLimitActive))) return input;
    if (![input isKindOfClass:NSArray.class] || ![input count] || [input count] > 64) return input;
    for (id item in input) {
        if (![item isKindOfClass:NSString.class] ||
            !(mini ? DKMiniChannel(item) : DKGeckoIsNonEssentialPreloadTarget(item))) return input;
    }
    NSMutableArray *kept = [NSMutableArray array];
    for (NSString *item in input) {
        if (!DKGeckoCircuitAllowBlock(item)) { [kept addObject:item]; continue; }
        if (!mini) atomic_fetch_add(&gDKGeckoPreloadBlockedCount, 1);
        DKPerfBlockEvent(mini ? 2 : 1, item);
    }
    if (kept.count == [input count]) return input;
    if (!kept.count) return nil;
    return [input isKindOfClass:NSMutableArray.class] ? kept : [kept copy];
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

static BOOL DKInstallOptionalBatch(NSString *name, SEL sel, BOOL meta, BOOL mini) {
    Class cls = NSClassFromString(name);
    if (!cls) return NO;
    Method m = class_getInstanceMethod(meta ? object_getClass(cls) : cls, sel);
    if (!m || method_getNumberOfArguments(m)!=3 || !DKGeckoAllArgsAreObjects(m) ||
        DKCoolerMethodHasBlockArg(m)) return NO;
    char ret[8] = {0};
    method_getReturnType(m,ret,sizeof(ret));
    if (ret[0]!='v') return NO;
    __block IMP original = NULL;
    BOOL forest = !mini && ![name hasPrefix:@"IESGurd"];
    id wrapper = ^(id receiver, id batch) {
        if (forest) {
            id result = DKForestOptionalBatch(batch);
            if (batch && !result) return;
            batch = result;
        }
        id filtered = DKOptionalBatch(batch,mini);
        if (batch && !filtered) return;
        ((void(*)(id,SEL,id))original)(receiver,sel,filtered);
    };
    NSString *module = mini ? @"MiniBackground" : @"M6-GeckoPreloadLimit";
    return meta ? DKCoolerReplaceClassMethod(module,name,sel,wrapper,&original)
                : DKCoolerReplaceInstanceMethod(module,name,sel,wrapper,&original);
}

// 41.6.0 实证确认的 M6 商城/直播后台预载与小程序静默预载挂钩（零热日志、严守团购/POI/订单/支付/主动打开红线）
static void DKInstallVerified4160GeckoPreloadHooks(void) {
    if (!atomic_load_explicit(&gDKGeckoPreloadLimitActive, memory_order_relaxed)) return;
    NSString *mod = @"M6-GeckoPreloadLimit";

    // 1. 商城 Gecko 后台预下载（自带 channelName 参数，严格放行订单/团购/POI/支付保护频道）
    SEL mallPrefetchSel = NSSelectorFromString(@"triggerPrefetchWith:triggerSource:eventKey:channelName:accessKey:");
    __block IMP origMallPrefetch = NULL;
    if (DKCoolerReplaceInstanceMethod(mod, @"IESECMallGeckoPreloadManager", mallPrefetchSel,
        ^(id self, id a1, id a2, id a3, id channelName, id accessKey) {
            if (atomic_load_explicit(&gDKGeckoPreloadLimitActive, memory_order_relaxed)) {
                BOOL protectedCh = [channelName isKindOfClass:NSString.class] && DKGeckoIsProtectedChannel((NSString *)channelName);
                if (!protectedCh) {
                    atomic_fetch_add_explicit(&gDKGeckoPreloadBlockedCount, 1, memory_order_relaxed);
                    return;
                }
            }
            if (origMallPrefetch) ((void (*)(id, SEL, id, id, id, id, id))origMallPrefetch)(self, mallPrefetchSel, a1, a2, a3, channelName, accessKey);
        }, &origMallPrefetch)) {
        atomic_fetch_add_explicit(&gDKGeckoPreloadHookedMethods, 1, memory_order_relaxed);
    }

    // 2. 商城后台资源预载与预解码（非保护场景跳过）
    SEL mallSceneSel = NSSelectorFromString(@"triggerPreloadWithSceneName:");
    __block IMP origMallScene = NULL;
    if (DKCoolerReplaceInstanceMethod(mod, @"AWEECMallResourcePreloadManager", mallSceneSel,
        ^(id self, id sceneName) {
            if (atomic_load_explicit(&gDKGeckoPreloadLimitActive, memory_order_relaxed)) {
                BOOL protectedScene = [sceneName isKindOfClass:NSString.class] && DKGeckoIsProtectedChannel((NSString *)sceneName);
                if (!protectedScene) {
                    atomic_fetch_add_explicit(&gDKGeckoPreloadBlockedCount, 1, memory_order_relaxed);
                    return;
                }
            }
            if (origMallScene) ((void (*)(id, SEL, id))origMallScene)(self, mallSceneSel, sceneName);
        }, &origMallScene)) {
        atomic_fetch_add_explicit(&gDKGeckoPreloadHookedMethods, 1, memory_order_relaxed);
    }

    SEL mallDecodeSel = NSSelectorFromString(@"preloadAndPreDecode:");
    __block IMP origMallDecode = NULL;
    if (DKCoolerReplaceInstanceMethod(mod, @"AWEECMallResourcePreloadManager", mallDecodeSel,
        ^(id self, id arg) {
            if (atomic_load_explicit(&gDKGeckoPreloadLimitActive, memory_order_relaxed)) {
                BOOL protectedArg = [arg isKindOfClass:NSString.class] && DKGeckoIsProtectedChannel((NSString *)arg);
                if (!protectedArg) {
                    atomic_fetch_add_explicit(&gDKGeckoPreloadBlockedCount, 1, memory_order_relaxed);
                    return;
                }
            }
            if (origMallDecode) ((void (*)(id, SEL, id))origMallDecode)(self, mallDecodeSel, arg);
        }, &origMallDecode)) {
        atomic_fetch_add_explicit(&gDKGeckoPreloadHookedMethods, 1, memory_order_relaxed);
    }

    // 3. 直播多房间后台预载：走抖音原生内存压力降级口（返回 YES 即由宿主自行跳过后台预载）
    NSUInteger liveHooks = DKCoolerHookBoolReturn(mod, @"IESLiveMultiRoomPreloadManager",
        @[ @"forbidPreloadWithPressureMemory" ], NO, YES, ^BOOL {
            if (!atomic_load_explicit(&gDKGeckoPreloadLimitActive, memory_order_relaxed)) return NO;
            atomic_fetch_add_explicit(&gDKGeckoPreloadBlockedCount, 1, memory_order_relaxed);
            return YES;
        });
    if (liveHooks > 0) atomic_fetch_add_explicit(&gDKGeckoPreloadHookedMethods, (uint32_t)liveHooks, memory_order_relaxed);
}

static void DKInstallVerified4160MiniPreloadHooks(void) {
    if (!atomic_load_explicit(&gMiniEnabled, memory_order_relaxed)) return;
    NSString *mod = @"MiniBackground";
    BOOL (^guard)(void) = ^BOOL {
        return atomic_load_explicit(&gMiniEnabled, memory_order_relaxed);
    };

    uint32_t added = 0;
    // 仅拦截空闲定时、冷启后静默、小游戏后台 WebView 预载；绝不碰 Unisus 配置与用户主动点击打开（保护小荷医生等）
    added += (uint32_t)DKCoolerHookVoidNoOp(mod, @"BDPIdlePreloadManager", @[ @"setupPreloadTimer" ], NO, guard);
    added += (uint32_t)DKCoolerHookVoidNoOp(mod, @"BDPPreloadAfterLaunchService", @[
        @"preparePreloadAfterLaunchForTimor",
        @"realPreloadAfterLaunchForTimorWithDelayMpids:type:",
        @"realPreloadAfterLaunchForTimorWithImmediateMpids:type:",
    ], NO, guard);
    added += (uint32_t)DKCoolerHookBoolReturn(mod, @"BDPPreloadUtils", @[ @"checkNeedForbidLowPreformancePreload" ], YES, YES, guard);
    added += (uint32_t)DKCoolerHookBoolReturn(mod, @"BDPPreloadUtils", @[
        @"shouldPreloadMixRuntimeOnDouyinStart",
        @"shouldPreloadMixRuntimeOnNormalPreload",
    ], YES, NO, guard);
    added += (uint32_t)DKCoolerHookBoolReturn(mod, @"BDPStarkWebviewPreloadManager", @[ @"isGamePreloadAllowedByPerformanceDegrade" ], NO, NO, guard);
    added += (uint32_t)DKCoolerHookVoidNoOp(mod, @"BDPStarkWebviewPreloadManager", @[ @"tryPreloadGamePage:type:" ], NO, guard);
    added += (uint32_t)DKCoolerHookBoolReturn(mod, @"BDPWKGameWebviewPreloadManager", @[ @"isGamePreloadAllowedByPerformanceDegrade" ], NO, NO, guard);
    added += (uint32_t)DKCoolerHookVoidNoOp(mod, @"BDPWKGameWebviewPreloadManager", @[ @"tryPreloadGamePage:type:" ], NO, guard);
    if (added > 0) atomic_fetch_add_explicit(&gMiniMethods, added, memory_order_relaxed);
}

// Main-thread installation, bounded late-class retries, no global class scans.
static void DKProbeOptionalBatches(BOOL mini, BOOL force) {
    static NSMutableSet *installed;
    static unsigned attempts[2];
    static BOOL probedGurd;
    if (!mini && !probedGurd && atomic_load(&gDKGeckoPreloadLimitActive)) {
        attempts[0] = 0;
        probedGurd = YES;
    }
    if (!force && attempts[mini] >= 4) return;
    attempts[mini]++;
    if (!installed) installed = [NSMutableSet set];

    if (mini) {
        DKInstallVerified4160MiniPreloadHooks();
    } else {
        DKInstallVerified4160GeckoPreloadHooks();
    }

    NSArray *classes = mini ? @[@"BDPPreloadManager",@"BDPPreDownloadManager",@"TMAPreloadManager",@"UnisusPreloadManager"]
        : @[@"IESGurdPollingManager",@"IESGurdLazyResourcesManager",@"IESForestKit",@"BDXForestKit",@"BDXResourceLoader"];
    NSArray *selectors = @[@"preloadBackgroundChannels:",@"prefetchBackgroundChannels:",@"preloadSilentChannels:"];
    for (NSString *name in classes) {
        if (!mini && [name hasPrefix:@"IESGurd"] && !atomic_load(&gDKGeckoPreloadLimitActive)) continue;
        if (!NSClassFromString(name)) continue;
        for (NSString *selector in selectors) for (int meta=0; meta<2; meta++) {
            NSString *key = [NSString stringWithFormat:@"%@/%@/%d",name,selector,meta];
            if ([installed containsObject:key]) continue;
            if (DKInstallOptionalBatch(name,NSSelectorFromString(selector),meta,mini)) {
                [installed addObject:key];
                if (!mini && ![name hasPrefix:@"IESGurd"]) DKForestRegistered(name);
                if (mini) atomic_fetch_add(&gMiniMethods,1);
                else atomic_fetch_add(&gDKGeckoPreloadHookedMethods,1);
            }
        }
    }
    uint32_t count = mini ? DKMiniHookCount() : DKCoolerGeckoPreloadHookedMethodCount();
    if (!mini && !atomic_load(&gDKGeckoPreloadLimitActive)) return;
    DKCoolerRecordNote(mini ? @"MiniBackground" : @"M6-GeckoPreloadLimit",
        count ? [NSString stringWithFormat:@"已挂载 %u 个后台预载方法",count] : @"已开启，未覆盖兼容方法，透传");
}

static void DKRefreshBatches(BOOL force) {
    BOOL gecko = DKPrefBool(DKKeyCoolerGeckoMgrEnabled) && DKPrefBool(DKKeyCoolerGeckoLimitPreload);
    BOOL mini = DKPrefBool(DKKeyCoolerMiniPreload);
    atomic_store(&gDKGeckoPreloadLimitActive,gecko);
    atomic_store(&gMiniEnabled,mini);
    if (gecko || DKPrefBool(DKKeyCoolerFilterGeckoChannels)) DKProbeOptionalBatches(NO,force);
    if (mini) DKProbeOptionalBatches(YES,force);
}
void DKCoolerGeckoRefreshPreloadFlag(void) {
    if (NSThread.isMainThread) DKRefreshBatches(YES);
    else dispatch_async(dispatch_get_main_queue(), ^{ DKRefreshBatches(YES); });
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
                (mgrOn && DKPrefBool(DKKeyCoolerGeckoLimitPreload)) ? (DKCoolerGeckoPreloadHookedMethodCount() ? @"已挂载" : @"已开启，未覆盖") : @"已关闭",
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

    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(__unused NSNotification *note) {
            if (DKPrefBool(DKKeyCoolerFilterGeckoChannels) || atomic_load(&gMiniEnabled) || atomic_load(&gDKGeckoPreloadLimitActive)) DKRefreshBatches(NO);
        }];
    if (DKPrefBool(DKKeyCoolerFilterGeckoChannels) || DKPrefBool(DKKeyCoolerMiniPreload) ||
        (DKPrefBool(DKKeyCoolerGeckoMgrEnabled) && DKPrefBool(DKKeyCoolerGeckoLimitPreload))) {
        dispatch_async(dispatch_get_main_queue(), ^{ DKRefreshBatches(NO); });
    }
}
