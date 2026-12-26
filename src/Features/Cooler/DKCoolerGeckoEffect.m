// M4 background channel arrays only. M5 remains independent.
#import "DKCoolerPerfProfiler.h"
#import "DKCoolerGeckoManager.h"
#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <string.h>

static atomic_bool gDKFilterJunkEnabled = false;
static atomic_uint_fast64_t gDKCoolerForestBlockedCount = 0;
static atomic_uint_fast32_t gDKCoolerForestHookedClasses = 0;
static atomic_uint_fast32_t gDKCoolerForestHookedMethods = 0;

uint32_t DKCoolerForestHookedClassCount(void) {
    return (uint32_t)atomic_load_explicit(&gDKCoolerForestHookedClasses, memory_order_relaxed);
}

uint32_t DKCoolerForestHookedMethodCount(void) {
    return (uint32_t)atomic_load_explicit(&gDKCoolerForestHookedMethods, memory_order_relaxed);
}


static void DKInstallM4VerifiedPreloadHooks(void);

void DKCoolerRefreshGeckoFlags(void) {
    BOOL junk = DKPrefBool(DKKeyCoolerFilterGeckoChannels);
    atomic_store(&gDKFilterJunkEnabled,junk);
    if (junk) {
        dispatch_async(dispatch_get_main_queue(), ^{ DKInstallM4VerifiedPreloadHooks(); });
    }
    DKCoolerGeckoRefreshPreloadFlag();
}
uint64_t DKCoolerForestBlockedHitCount(void) {
    return (uint64_t)atomic_load_explicit(&gDKCoolerForestBlockedCount, memory_order_relaxed);
}

#pragma mark - 单 target 熔断保护（CACurrentMediaTime 单调时钟 + 锁外归一化 + 过期淘汰）

static os_unfair_lock gDKCircuitLock = OS_UNFAIR_LOCK_INIT;
static const CFTimeInterval kDKCircuitWindowSec = 15.0;
static const NSUInteger kDKCircuitMaxHits = 3;

static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *DKCircuitTable(void) {
    static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSMutableDictionary dictionary]; });
    return table;
}

static NSString *DKNormalizeCircuitKey(NSString *raw) {
    if (!raw.length) return nil;
    // 剥离 URL query (?...) 与 fragment (#...)，避免同频道带不同随机参数绕过熔断
    NSRange cut = [raw rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"?#"]];
    NSString *base = (cut.location != NSNotFound) ? [raw substringToIndex:cut.location] : raw;
    if (base.length > 160) {
        base = [base substringToIndex:160];
    }
    return base.lowercaseString;
}

static BOOL DKCoolerCircuitShouldBlockTarget(NSString *targetKey) {
    // 锁外完成 key 归一化与字典初始化
    NSString *key = DKNormalizeCircuitKey(targetKey);
    if (!key.length) return NO;
    NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *table = DKCircuitTable();
    CFTimeInterval now = CACurrentMediaTime();
    BOOL allowBlock = YES;

    os_unfair_lock_lock(&gDKCircuitLock);
    if (table.count > 256) {
        // 仅淘汰过期项，保留仍在窗口内的熔断记录
        NSMutableArray<NSString *> *expired = [NSMutableArray array];
        for (NSString *k in table) {
            NSArray<NSNumber *> *r = table[k];
            if (r.count < 2 || (now - r[0].doubleValue) > kDKCircuitWindowSec) {
                [expired addObject:k];
            }
        }
        [table removeObjectsForKeys:expired];
        if (table.count > 512) {
            [table removeAllObjects];
        }
    }

    NSArray<NSNumber *> *rec = table[key];
    NSUInteger count = 0;
    CFTimeInterval windowStart = now;
    if (rec.count == 2) {
        CFTimeInterval prevStart = rec[0].doubleValue;
        NSUInteger prevCount = rec[1].unsignedIntegerValue;
        if ((now - prevStart) <= kDKCircuitWindowSec) {
            windowStart = prevStart;
            count = prevCount;
        }
    }
    if (count >= kDKCircuitMaxHits) {
        allowBlock = NO;
    } else {
        table[key] = @[ @(windowStart), @(count + 1) ];
        allowBlock = YES;
    }
    os_unfair_lock_unlock(&gDKCircuitLock);
    return allowBlock;
}

BOOL DKCoolerIsNonCoreJunkTarget(NSString *target) {
    if (![target isKindOfClass:NSString.class]) return NO;
    static NSSet *targets;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        targets = [NSSet setWithArray:@[@"screen_cast",@"fe_lynx_survey_feed",@"jiangying-anchor-v2",
            @"ad_lynx",@"ad_unity",@"aweme_ug_popups",@"gecko_bytecycle_test"]];
    });
    return [targets containsObject:target];
}

static BOOL DKCoolerFilterEnabled(void) { return atomic_load(&gDKFilterJunkEnabled); }

static id DKCoolerFilterChannelArray(id input, BOOL *didFilterOut) {
    if (![input isKindOfClass:NSArray.class]) return input;
    NSArray *channels = (NSArray *)input;
    if (!channels.count || channels.count>64) return input;
    for (id item in channels) if (!DKCoolerIsNonCoreJunkTarget(item)) return input;
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:channels.count];
    BOOL changed = NO;
    for (id item in channels) {
        if ([item isKindOfClass:NSString.class] &&
            DKCoolerIsNonCoreJunkTarget((NSString *)item) &&
            DKCoolerCircuitShouldBlockTarget((NSString *)item)) {
            changed = YES;
            DKPerfBlockEvent(0,item);
            atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
            continue;
        }
        [kept addObject:item];
    }
    if (didFilterOut) *didFilterOut = changed;
    if (!changed) return channels;
    return [channels isKindOfClass:NSMutableArray.class] ? kept : [kept copy];
}
// Shared Forest selectors must have exactly one owner (the Gecko manager).
id DKForestOptionalBatch(id batch) {
    if (!DKCoolerFilterEnabled()) return batch;
    BOOL changed = NO;
    id result = DKCoolerFilterChannelArray(batch,&changed);
    return changed && ![result count] ? nil : result;
}

void DKForestRegistered(NSString *name) {
    static NSMutableSet *classes;
    if (!classes) classes = [NSMutableSet set];
    [classes addObject:name];
    atomic_store(&gDKCoolerForestHookedClasses,classes.count);
    atomic_fetch_add(&gDKCoolerForestHookedMethods,1);
}

#pragma mark - M4 41.6.0 实证纯广告与端侧 AI 后台预载拦截（零回调、零热日志、保护团购/POI/订单/支付/小荷）

static void DKInstallM4VerifiedPreloadHooks(void) {
    if (!DKCoolerFilterEnabled()) return;
    NSString *mod = @"M4-PreloadFilter";
    BOOL (^guard)(void) = ^BOOL {
        if (!DKCoolerFilterEnabled()) return NO;
        atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
        return YES;
    };

    NSUInteger n = 0;
    // 1. 端侧 AI 触发的 Forest 后台预载事件（不碰前台按需加载）
    if ((n = DKCoolerHookVoidNoOp(mod, @"BDXForestKitManager", @[ @"didClientAIForestPreloadEventReceived:" ], YES, guard)) > 0) {
        for (NSUInteger i = 0; i < n; i++) DKForestRegistered(@"BDXForestKitManager");
    }
    // 2. 纯广告 Lynx/Gecko/开屏后台预载（全部零回调 void / BOOL）
    if ((n = DKCoolerHookBoolReturn(mod, @"AWEAdLynxGurdPreloadManager", @[ @"enableLynxGurdPreloadWithModel:" ], NO, NO, guard)) > 0) {
        for (NSUInteger i = 0; i < n; i++) DKForestRegistered(@"AWEAdLynxGurdPreloadManager");
    }
    if ((n = DKCoolerHookVoidNoOp(mod, @"AWEAdLynxGurdPreloadManager", @[ @"syncResourcesWithModelListIfNeeded:" ], NO, guard)) > 0) {
        for (NSUInteger i = 0; i < n; i++) DKForestRegistered(@"AWEAdLynxGurdPreloadManager");
    }
    if ((n = DKCoolerHookVoidNoOp(mod, @"AWEAdCardPreloadManager", @[ @"preloadAdCardWithModelIfNeeded:" ], NO, guard)) > 0) {
        for (NSUInteger i = 0; i < n; i++) DKForestRegistered(@"AWEAdCardPreloadManager");
    }
    if ((n = DKCoolerHookVoidNoOp(mod, @"BDASplashPreloadManager", @[ @"preload", @"preloadWithData:", @"preloadWithModels:expireAds:" ], YES, guard)) > 0) {
        for (NSUInteger i = 0; i < n; i++) DKForestRegistered(@"BDASplashPreloadManager");
    }
    if ((n = DKCoolerHookVoidNoOp(mod, @"BDARVGeckoPreloadManager", @[ @"preloadGeckoWithAppID:" ], NO, guard)) > 0) {
        for (NSUInteger i = 0; i < n; i++) DKForestRegistered(@"BDARVGeckoPreloadManager");
    }
    if ((n = DKCoolerHookVoidNoOp(mod, @"BDASifPreloadManager", @[ @"initialGeckoPreloadInfo" ], YES, guard)) > 0) {
        for (NSUInteger i = 0; i < n; i++) DKForestRegistered(@"BDASifPreloadManager");
    }
}

#pragma mark - M5：EffectSDK 特效后台预取拦截

static void DKInstallEffectSDKHooks(void) {
    if (!DKPrefBool(DKKeyCoolerBlockEffectSDK)) return;
    NSString *mod = @"M5-EffectSDK";
    BOOL (^guard)(void) = ^BOOL { return DKPrefBool(DKKeyCoolerBlockEffectSDK); };

    NSArray<NSString *> *effectClasses = @[
        @"IESEffectDownloader",
        @"IESEffectPlatform",
        @"EffectPlatform",
        @"IESEffectAlgorithmManager",
        @"IESEffectModelDownloader",
        @"AWEStudioEffectDownloader",
    ];
    NSArray<NSString *> *effectVoidSels = @[
        @"prefetchEffects:",
        @"startDownload:",
    ];
    for (NSString *cls in effectClasses) {
        DKCoolerHookVoidNoOp(mod, cls, effectVoidSels, NO, guard);
        DKCoolerHookVoidNoOp(mod, cls, effectVoidSels, YES, guard);
    }
}

__attribute__((constructor))
static void DKCoolerGeckoEffectInit(void) {
    BOOL m4On = DKPrefBool(DKKeyCoolerFilterGeckoChannels);
    atomic_store(&gDKFilterJunkEnabled, m4On);
    if (m4On || DKPrefBool(DKKeyCoolerBlockEffectSDK)) {
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
            object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
                if (DKCoolerFilterEnabled()) DKInstallM4VerifiedPreloadHooks();
                DKInstallEffectSDKHooks();
            }];
    }
}
