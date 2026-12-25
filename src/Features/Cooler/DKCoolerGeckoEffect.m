// DKCoolerGeckoEffect.m — M4（Forest / BDXRL / Gecko 非核心资源后台预载前置剔除）与 M5（EffectSDK 特效下载拦截）。
//
// 防死循环与防崩溃硬约束（严格遵守）：
// 1. 仅在后台预载/预取/频道同步入口（preload / prefetch / syncResources / pollWith / enqueueSync / setChannels:）
//    做前置剔除（Pre-filter），绝不拦截用户主动点击触发的前台 fetchResource / loadResource 按需加载。
// 2. 严禁吞掉带 completion / callback / handler 回调的方法（防止 dispatch_group 挂死或触发 UIFrozen）：
//    - 带回调的批量频道方法，仅做数组/字典剔除后继续交由原实现执行（保证回调必达）；
//    - 不带回调的后台 preload/prefetch 方法才直接前置跳过。
// 3. 单 target 熔断冷却（os_unfair_lock 线程安全）：同一频道/URL 在 15 秒内连续命中 >= 3 次即自动放行，
//    彻底杜绝业务代码递归重试死循环。
// 4. 双独立开关：
//    - DKKeyCoolerFilterGeckoChannels：非核心资源后台预载拦截（投屏/直播/电商/问卷/广告/推广/小程序）
//    - DKKeyCoolerFilterGrouponPreload：团购/收银台后台预载拦截（poi_ng_order_center / life_mc_lynx_* / fe_lynx_cashdesk*）

#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <UIKit/UIKit.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <string.h>

static atomic_uint_fast64_t gDKCoolerForestBlockedCount = 0;

uint64_t DKCoolerForestBlockedHitCount(void) {
    return (uint64_t)atomic_load_explicit(&gDKCoolerForestBlockedCount, memory_order_relaxed);
}

#pragma mark - 单 target 熔断保护（15s 内连续命中 >= 3 次自动放行，防递归死循环）

static os_unfair_lock gDKCircuitLock = OS_UNFAIR_LOCK_INIT;
static const NSTimeInterval kDKCircuitWindowSec = 15.0;
static const NSUInteger kDKCircuitMaxHits = 3;

static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *DKCircuitTable(void) {
    static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSMutableDictionary dictionary]; });
    return table;
}

/// 返回 YES 表示允许本次拦截；若同一 key 在 15 秒内已拦截 >= 3 次，返回 NO（熔断放行）。
static BOOL DKCoolerCircuitShouldBlockTarget(NSString *targetKey) {
    if (!targetKey.length) return NO;
    // 截断超长 URL 作为稳定 key，限制内存占用
    NSString *key = (targetKey.length > 160) ? [targetKey substringToIndex:160] : targetKey;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL allowBlock = YES;

    os_unfair_lock_lock(&gDKCircuitLock);
    NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *table = DKCircuitTable();
    if (table.count > 256) {
        [table removeAllObjects];
    }
    NSArray<NSNumber *> *rec = table[key];
    NSUInteger count = 0;
    CFAbsoluteTime windowStart = now;
    if (rec.count == 2) {
        CFAbsoluteTime prevStart = rec[0].doubleValue;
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

#pragma mark - M4：数据驱动黑白名单判定（双独立开关）

static BOOL DKCoolerIsCoreTarget(NSString *lower) {
    // 核心 UI、播放器、评论、搜索、个人页频道一律显式放行。
    static NSArray<NSString *> *coreKeywords;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        coreKeywords = @[
            @"fe_lynx_main",
            @"aweme_comment",
            @"comment_main",
            @"search_",
            @"profile_",
            @"user_profile",
            @"player_",
            @"detail_",
            @"dux_common",
            @"pia_runtime",
            @"music_resource",
            @"mix_page",
        ];
    });
    for (NSString *kw in coreKeywords) {
        if ([lower containsString:kw]) return YES;
    }
    return NO;
}

static BOOL DKCoolerMatchesNonCoreJunk(NSString *lower) {
    static NSArray<NSString *> *junkKeywords;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        junkKeywords = @[
            // 直播 / 秀场
            @"live_",
            @"webcast_",
            @"formatlive",
            @"z_live_lynx_template",
            // 投屏 / 剪映锚点 / 推广 / 附近钻石入口 / 小说
            @"screen_cast",
            @"nearby_diamond_entrance",
            @"douyin_mp_publish_lynx_store_promotion",
            @"jiangying-anchor",
            @"search_web_optimization_novel",
            @"novel_",
            // 电商 / 商城 / 营销浮层
            @"ecom",
            @"ecommerce_",
            @"mall_",
            @"morphling_ecom",
            @"morphling_activity",
            @"morphling_hotspot",
            @"morphling_medical",
            // 广告 / 弹窗 / 拉活 / 问卷 / 短剧条 / 激励 / 小程序
            @"ad_lynx",
            @"ad_unity",
            @"ad-search-brand",
            @"fe_ad_",
            @"aweme_ug_popups",
            @"luckydog",
            @"luckycat",
            @"luna_ug_",
            @"duoshan_return",
            @"fe_lynx_survey",
            @"comment_survey",
            @"fe_lynx_playlet",
            @"fe_lynx_yellow_bar",
            @"im_incentive",
            @"gecko_bytecycle_test",
            @"tma",
        ];
    });
    for (NSString *kw in junkKeywords) {
        if ([lower containsString:kw]) return YES;
    }
    return NO;
}

static BOOL DKCoolerMatchesGrouponCashdesk(NSString *lower) {
    static NSArray<NSString *> *grouponKeywords;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        grouponKeywords = @[
            @"poi_ng_order_center",
            @"fe_lynx_cashdesk",
            @"life_mc_lynx_",
            @"life_mc_dy_",
            @"aweme_poi_lynx",
            @"life_groupon",
        ];
    });
    for (NSString *kw in grouponKeywords) {
        if ([lower containsString:kw]) return YES;
    }
    return NO;
}

BOOL DKCoolerIsBlockedGeckoOrForestTarget(NSString *target) {
    if (![target isKindOfClass:NSString.class] || !target.length) return NO;
    NSString *lower = target.lowercaseString;
    if (DKCoolerIsCoreTarget(lower)) return NO;

    if (DKPrefBool(DKKeyCoolerFilterGeckoChannels) && DKCoolerMatchesNonCoreJunk(lower)) {
        return YES;
    }
    if (DKPrefBool(DKKeyCoolerFilterGrouponPreload) && DKCoolerMatchesGrouponCashdesk(lower)) {
        return YES;
    }
    return NO;
}

static NSString *DKCoolerExtractBlockedKeyFromObject(id obj) {
    if (!obj) return nil;
    if ([obj isKindOfClass:NSString.class]) {
        return DKCoolerIsBlockedGeckoOrForestTarget((NSString *)obj) ? (NSString *)obj : nil;
    }
    if ([obj isKindOfClass:NSURL.class]) {
        NSString *s = [(NSURL *)obj absoluteString];
        return DKCoolerIsBlockedGeckoOrForestTarget(s) ? s : nil;
    }
    static NSArray<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[ @"urlString", @"URLString", @"url", @"channel", @"geckoChannel", @"bundle" ];
    });
    for (NSString *k in keys) {
        @try {
            id val = [obj valueForKey:k];
            if ([val isKindOfClass:NSString.class] && DKCoolerIsBlockedGeckoOrForestTarget((NSString *)val)) {
                return (NSString *)val;
            }
            if ([val isKindOfClass:NSURL.class]) {
                NSString *s = [(NSURL *)val absoluteString];
                if (DKCoolerIsBlockedGeckoOrForestTarget(s)) return s;
            }
        } @catch (__unused NSException *e) {
        }
    }
    return nil;
}

static NSArray *DKCoolerFilterChannelArray(id input, BOOL *didFilterOut) {
    if (![input isKindOfClass:NSArray.class]) return input;
    NSArray *channels = (NSArray *)input;
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:channels.count];
    BOOL changed = NO;
    for (id item in channels) {
        if ([item isKindOfClass:NSString.class] &&
            DKCoolerIsBlockedGeckoOrForestTarget((NSString *)item) &&
            DKCoolerCircuitShouldBlockTarget((NSString *)item)) {
            changed = YES;
            atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
            continue;
        }
        [kept addObject:item];
    }
    if (didFilterOut) *didFilterOut = changed;
    return changed ? [kept copy] : channels;
}

static NSDictionary *DKCoolerFilterChannelDictionary(id input, BOOL *didFilterOut) {
    if (![input isKindOfClass:NSDictionary.class]) return input;
    NSDictionary *dict = (NSDictionary *)input;
    NSMutableDictionary *kept = [NSMutableDictionary dictionaryWithCapacity:dict.count];
    BOOL changed = NO;
    for (id key in dict) {
        id val = dict[key];
        if ([val isKindOfClass:NSArray.class]) {
            BOOL subChanged = NO;
            NSArray *filtered = DKCoolerFilterChannelArray(val, &subChanged);
            if (subChanged) changed = YES;
            if (filtered.count > 0) kept[key] = filtered;
        } else {
            kept[key] = val;
        }
    }
    if (didFilterOut) *didFilterOut = changed;
    return changed ? [kept copy] : dict;
}

static BOOL DKCoolerFilterEnabled(void) {
    return DKPrefBool(DKKeyCoolerFilterGeckoChannels) || DKPrefBool(DKKeyCoolerFilterGrouponPreload);
}

static BOOL DKCoolerAllArgsAreObjects(Method m) {
    unsigned int argCount = method_getNumberOfArguments(m);
    for (unsigned int i = 2; i < argCount; i++) {
        char argType[16] = {0};
        method_getArgumentType(m, i, argType, sizeof(argType));
        if (argType[0] != '@') return NO;
    }
    return YES;
}

static BOOL DKCoolerSelectorHasCallback(const char *selName) {
    if (!selName) return NO;
    return (strstr(selName, "completion") != NULL ||
            strstr(selName, "Completion") != NULL ||
            strstr(selName, "callback") != NULL ||
            strstr(selName, "Callback") != NULL ||
            strstr(selName, "handler") != NULL ||
            strstr(selName, "Handler") != NULL ||
            strstr(selName, "block") != NULL ||
            strstr(selName, "Block") != NULL);
}

/// 仅对后台预载/频道同步方法做前置剔除：
/// - 若方法含 completion/callback（hasCallback == YES）：只做数组/字典剔除后继续调用原实现，绝不吞掉回调；
/// - 若方法不含回调（hasCallback == NO）：命中黑名单且未触发熔断时直接前置跳过。
static BOOL DKCoolerHookPreloadOrSyncMethod(NSString *mod,
                                            NSString *clsName,
                                            SEL sel,
                                            BOOL isClassMethod,
                                            BOOL hasCallback) {
    Class cls = NSClassFromString(clsName);
    if (!cls) return NO;
    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m || !DKCoolerAllArgsAreObjects(m)) return NO;

    char retType[16] = {0};
    method_getReturnType(m, retType, sizeof(retType));
    if (retType[0] != 'v' && retType[0] != '@') return NO;
    BOOL returnsObj = (retType[0] == '@');

    unsigned int argCount = method_getNumberOfArguments(m);
    __block IMP origIMP = NULL;
    id block = nil;

    if (argCount == 3) {
        if (returnsObj) {
            block = ^id(id self, id a1) {
                id f1 = a1;
                if (DKCoolerFilterEnabled()) {
                    if ([a1 isKindOfClass:NSArray.class]) {
                        f1 = DKCoolerFilterChannelArray(a1, NULL);
                        if (!hasCallback && [(NSArray *)f1 count] == 0) return nil;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if (!hasCallback && [(NSDictionary *)f1 count] == 0) return nil;
                    } else if (!hasCallback) {
                        NSString *hit = DKCoolerExtractBlockedKeyFromObject(a1);
                        if (hit && DKCoolerCircuitShouldBlockTarget(hit)) {
                            atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                            return nil;
                        }
                    }
                }
                return origIMP ? ((id (*)(id, SEL, id))origIMP)(self, sel, f1) : nil;
            };
        } else {
            block = ^(id self, id a1) {
                id f1 = a1;
                if (DKCoolerFilterEnabled()) {
                    if ([a1 isKindOfClass:NSArray.class]) {
                        f1 = DKCoolerFilterChannelArray(a1, NULL);
                        if (!hasCallback && [(NSArray *)f1 count] == 0) return;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if (!hasCallback && [(NSDictionary *)f1 count] == 0) return;
                    } else if (!hasCallback) {
                        NSString *hit = DKCoolerExtractBlockedKeyFromObject(a1);
                        if (hit && DKCoolerCircuitShouldBlockTarget(hit)) {
                            atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                            return;
                        }
                    }
                }
                if (origIMP) ((void (*)(id, SEL, id))origIMP)(self, sel, f1);
            };
        }
    } else if (argCount == 4) {
        if (returnsObj) {
            block = ^id(id self, id a1, id a2) {
                id f1 = a1, f2 = a2;
                if (DKCoolerFilterEnabled()) {
                    if ([a1 isKindOfClass:NSArray.class]) {
                        f1 = DKCoolerFilterChannelArray(a1, NULL);
                        if (!hasCallback && [(NSArray *)f1 count] == 0) return nil;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if (!hasCallback && [(NSDictionary *)f1 count] == 0) return nil;
                    } else if ([a2 isKindOfClass:NSArray.class]) {
                        f2 = DKCoolerFilterChannelArray(a2, NULL);
                        if (!hasCallback && [(NSArray *)f2 count] == 0) return nil;
                    } else if (!hasCallback) {
                        NSString *hit = DKCoolerExtractBlockedKeyFromObject(a1) ?: DKCoolerExtractBlockedKeyFromObject(a2);
                        if (hit && DKCoolerCircuitShouldBlockTarget(hit)) {
                            atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                            return nil;
                        }
                    }
                }
                return origIMP ? ((id (*)(id, SEL, id, id))origIMP)(self, sel, f1, f2) : nil;
            };
        } else {
            block = ^(id self, id a1, id a2) {
                id f1 = a1, f2 = a2;
                if (DKCoolerFilterEnabled()) {
                    if ([a1 isKindOfClass:NSArray.class]) {
                        f1 = DKCoolerFilterChannelArray(a1, NULL);
                        if (!hasCallback && [(NSArray *)f1 count] == 0) return;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if (!hasCallback && [(NSDictionary *)f1 count] == 0) return;
                    } else if ([a2 isKindOfClass:NSArray.class]) {
                        f2 = DKCoolerFilterChannelArray(a2, NULL);
                        if (!hasCallback && [(NSArray *)f2 count] == 0) return;
                    } else if (!hasCallback) {
                        NSString *hit = DKCoolerExtractBlockedKeyFromObject(a1) ?: DKCoolerExtractBlockedKeyFromObject(a2);
                        if (hit && DKCoolerCircuitShouldBlockTarget(hit)) {
                            atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                            return;
                        }
                    }
                }
                if (origIMP) ((void (*)(id, SEL, id, id))origIMP)(self, sel, f1, f2);
            };
        }
    } else if (argCount == 5) {
        if (returnsObj) {
            block = ^id(id self, id a1, id a2, id a3) {
                id f1 = a1, f2 = a2, f3 = a3;
                if (DKCoolerFilterEnabled()) {
                    if ([a2 isKindOfClass:NSArray.class]) {
                        f2 = DKCoolerFilterChannelArray(a2, NULL);
                        if (!hasCallback && [(NSArray *)f2 count] == 0) return nil;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if (!hasCallback && [(NSDictionary *)f1 count] == 0) return nil;
                    } else if (!hasCallback) {
                        NSString *hit = DKCoolerExtractBlockedKeyFromObject(a1) ?: DKCoolerExtractBlockedKeyFromObject(a2);
                        if (hit && DKCoolerCircuitShouldBlockTarget(hit)) {
                            atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                            return nil;
                        }
                    }
                }
                return origIMP ? ((id (*)(id, SEL, id, id, id))origIMP)(self, sel, f1, f2, f3) : nil;
            };
        } else {
            block = ^(id self, id a1, id a2, id a3) {
                id f1 = a1, f2 = a2, f3 = a3;
                if (DKCoolerFilterEnabled()) {
                    if ([a2 isKindOfClass:NSArray.class]) {
                        f2 = DKCoolerFilterChannelArray(a2, NULL);
                        if (!hasCallback && [(NSArray *)f2 count] == 0) return;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if (!hasCallback && [(NSDictionary *)f1 count] == 0) return;
                    } else if (!hasCallback) {
                        NSString *hit = DKCoolerExtractBlockedKeyFromObject(a1) ?: DKCoolerExtractBlockedKeyFromObject(a2);
                        if (hit && DKCoolerCircuitShouldBlockTarget(hit)) {
                            atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                            return;
                        }
                    }
                }
                if (origIMP) ((void (*)(id, SEL, id, id, id))origIMP)(self, sel, f1, f2, f3);
            };
        }
    } else {
        return NO;
    }

    return isClassMethod
        ? DKCoolerReplaceClassMethod(mod, clsName, sel, block, &origIMP)
        : DKCoolerReplaceInstanceMethod(mod, clsName, sel, block, &origIMP);
}

static void DKInstallForestAndGeckoHooks(void) {
    NSString *mod = @"M4-ForestGecko";

    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return;

    NSUInteger forestHooks = 0;
    NSUInteger gurdHooks = 0;

    for (unsigned int i = 0; i < classCount; i++) {
        const char *rawName = class_getName(classes[i]);
        if (!rawName) continue;

        BOOL isForest = (strncmp(rawName, "IESForest", 9) == 0 ||
                         strncmp(rawName, "BDXForest", 9) == 0 ||
                         strncmp(rawName, "BDXRL", 5) == 0 ||
                         strncmp(rawName, "BDXResourceLoader", 17) == 0);
        BOOL isGurd = (strncmp(rawName, "IESGurd", 7) == 0);
        if (!isForest && !isGurd) continue;

        NSString *clsName = [NSString stringWithUTF8String:rawName];
        for (int pass = 0; pass < 2; pass++) {
            BOOL isClassMethod = (pass == 1);
            Class targetCls = isClassMethod ? object_getClass(classes[i]) : classes[i];
            unsigned int mCount = 0;
            Method *methods = class_copyMethodList(targetCls, &mCount);
            if (!methods) continue;

            for (unsigned int j = 0; j < mCount; j++) {
                SEL sel = method_getName(methods[j]);
                const char *selName = sel_getName(sel);
                if (!selName) continue;

                BOOL hasCallback = DKCoolerSelectorHasCallback(selName);
                BOOL match = NO;
                if (isForest) {
                    // 严守底线：仅拦截后台 preload / prefetch 入口，绝不拦截前台按需 fetchResource / loadResource！
                    match = (strncmp(selName, "preload", 7) == 0 ||
                             strncmp(selName, "prefetch", 8) == 0);
                } else if (isGurd) {
                    // 拦截 IESGurd 批量频道同步/轮询组装入口（带回调的方法仅剔除黑名单后透传原实现）
                    match = (strncmp(selName, "syncResources", 13) == 0 ||
                             strncmp(selName, "pollWith", 8) == 0 ||
                             strncmp(selName, "enqueueSync", 11) == 0 ||
                             strcmp(selName, "setChannels:") == 0);
                }

                if (match && DKCoolerHookPreloadOrSyncMethod(mod, clsName, sel, isClassMethod, hasCallback)) {
                    if (isForest) forestHooks++;
                    else gurdHooks++;
                }
            }
            free(methods);
        }
    }
    free(classes);

    if (forestHooks > 0 || gurdHooks > 0) {
        DKCoolerRecordNote(mod, [NSString stringWithFormat:@"动态命中 Forest/BDXRL 预载 %lu 个 / IESGurd 同步 %lu 个方法",
                                 (unsigned long)forestHooks, (unsigned long)gurdHooks]);
    }
}

#pragma mark - M5：EffectSDK 特效与算法模型下载拦截

static void DKInstallEffectSDKHooks(void) {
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
    // 仅拦截无回调的后台预取入口，避免吞掉前台特效下载回调导致卡死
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
    DKInstallForestAndGeckoHooks();
    DKInstallEffectSDKHooks();
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    DKInstallForestAndGeckoHooks();
                    DKInstallEffectSDKHooks();
                }];
}
