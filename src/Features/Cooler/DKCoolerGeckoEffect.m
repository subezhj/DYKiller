// DKCoolerGeckoEffect.m — M4（Forest 资源框架 + Gecko/IESGurd 非核心频道精准拦截）与 M5（EffectSDK 特效/算法模型下载拦截）。
//
// 实测升级（针对 1h 浸泡测试发现的 gurd_cache +22.73 MB + TTNetDownloaderTopDir +9.71 MB = +32.44 MB/h）：
// - 抖音 41.5.0 大量 Gecko 资源通过 Forest（IESForest*）拉取，绕过了旧版静态 IESGurdKit Hook；
// - 现升级为 objc_copyClassList 动态发现全部 IESForest* 与 IESGurd* 类并按数据驱动黑白名单精准拦截，
//   同时显式放行核心 UI/评论/搜索/个人页与团购下单页（poi_ng_order_center / fe_lynx_cashdesk 等）。

#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <UIKit/UIKit.h>
#import <stdatomic.h>
#import <string.h>

static atomic_uint_fast64_t gDKCoolerForestBlockedCount = 0;

uint64_t DKCoolerForestBlockedHitCount(void) {
    return (uint64_t)atomic_load_explicit(&gDKCoolerForestBlockedCount, memory_order_relaxed);
}

#pragma mark - M4：Forest / Gecko (IESGurd) 数据驱动黑白名单判定

static BOOL DKCoolerIsCoreTarget(NSString *lower) {
    // 核心 UI、播放器、评论、搜索、个人页与团购/支付核心页面一律显式放行。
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
            // 团购 / 本地生活核心页面（保持可用，不卡死）
            @"poi_ng_order_center",
            @"aweme_poi_lynx",
            @"life_groupon",
            @"fe_lynx_cashdesk",
            @"cjzf",
            @"anchor_landing",
        ];
    });
    for (NSString *kw in coreKeywords) {
        if ([lower containsString:kw]) return YES;
    }
    return NO;
}

BOOL DKCoolerIsBlockedGeckoOrForestTarget(NSString *target) {
    if (![target isKindOfClass:NSString.class] || !target.length) return NO;
    NSString *lower = target.lowercaseString;
    if (DKCoolerIsCoreTarget(lower)) return NO;

    static NSArray<NSString *> *blockedKeywords;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        blockedKeywords = @[
            // 直播 / 秀场
            @"live_",
            @"webcast_",
            @"formatlive",
            @"z_live_lynx_template",
            // 投屏 / 剪映锚点 / 推广 / 附近钻石入口
            @"screen_cast",
            @"nearby_diamond_entrance",
            @"douyin_mp_publish_lynx_store_promotion",
            @"jiangying-anchor",
            @"search_web_optimization_novel",
            // 电商 / 商城 / 营销浮层
            @"ecom",
            @"ecommerce_",
            @"mall_",
            @"morphling_ecom",
            @"morphling_activity",
            @"morphling_hotspot",
            @"morphling_medical",
            // 广告 / 弹窗 / 拉活 / 问卷 / 短剧条 / 激励 / 小说 / 小程序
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
            @"life_mc_dy_lynx_marketing",
            @"life_mc_dy_rlynx_marketing",
            @"life_mc_lynx_free_samples",
            @"novel_",
            @"gecko_bytecycle_test",
            @"tma",
        ];
    });
    for (NSString *kw in blockedKeywords) {
        if ([lower containsString:kw]) {
            return YES;
        }
    }
    return NO;
}

static BOOL DKCoolerObjectMatchesBlockedForestTarget(id obj) {
    if (!obj) return NO;
    if ([obj isKindOfClass:NSString.class]) {
        return DKCoolerIsBlockedGeckoOrForestTarget((NSString *)obj);
    }
    if ([obj isKindOfClass:NSURL.class]) {
        return DKCoolerIsBlockedGeckoOrForestTarget([(NSURL *)obj absoluteString]);
    }
    // 检查 Forest Request / Parameters 对象上的常见属性（@try/@catch 兜底）
    static NSArray<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[ @"urlString", @"URLString", @"url", @"channel", @"geckoChannel", @"bundle" ];
    });
    for (NSString *k in keys) {
        @try {
            id val = [obj valueForKey:k];
            if ([val isKindOfClass:NSString.class] && DKCoolerIsBlockedGeckoOrForestTarget((NSString *)val)) {
                return YES;
            }
            if ([val isKindOfClass:NSURL.class] && DKCoolerIsBlockedGeckoOrForestTarget([(NSURL *)val absoluteString])) {
                return YES;
            }
        } @catch (__unused NSException *e) {
        }
    }
    return NO;
}

static NSArray *DKCoolerFilterChannelArray(id input, BOOL *didFilterOut) {
    if (![input isKindOfClass:NSArray.class]) return input;
    NSArray *channels = (NSArray *)input;
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:channels.count];
    BOOL changed = NO;
    for (id item in channels) {
        if ([item isKindOfClass:NSString.class] && DKCoolerIsBlockedGeckoOrForestTarget((NSString *)item)) {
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

// 校验方法所有参数均为 ObjC 对象（@），避免标量触发 ARC objc_retain 闪退。
static BOOL DKCoolerAllArgsAreObjects(Method m) {
    unsigned int argCount = method_getNumberOfArguments(m);
    for (unsigned int i = 2; i < argCount; i++) {
        char argType[16] = {0};
        method_getArgumentType(m, i, argType, sizeof(argType));
        if (argType[0] != '@') return NO;
    }
    return YES;
}

static BOOL DKCoolerHookGeckoMethod(NSString *mod, NSString *clsName, SEL sel, BOOL isClassMethod) {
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
                if (DKPrefBool(DKKeyCoolerFilterGeckoChannels)) {
                    if ([a1 isKindOfClass:NSArray.class]) {
                        f1 = DKCoolerFilterChannelArray(a1, NULL);
                        if ([(NSArray *)f1 count] == 0) return nil;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)f1 count] == 0) return nil;
                    } else if (DKCoolerObjectMatchesBlockedForestTarget(a1)) {
                        atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                        return nil;
                    }
                }
                return origIMP ? ((id (*)(id, SEL, id))origIMP)(self, sel, f1) : nil;
            };
        } else {
            block = ^(id self, id a1) {
                id f1 = a1;
                if (DKPrefBool(DKKeyCoolerFilterGeckoChannels)) {
                    if ([a1 isKindOfClass:NSArray.class]) {
                        f1 = DKCoolerFilterChannelArray(a1, NULL);
                        if ([(NSArray *)f1 count] == 0) return;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)f1 count] == 0) return;
                    } else if (DKCoolerObjectMatchesBlockedForestTarget(a1)) {
                        atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                        return;
                    }
                }
                if (origIMP) ((void (*)(id, SEL, id))origIMP)(self, sel, f1);
            };
        }
    } else if (argCount == 4) {
        if (returnsObj) {
            block = ^id(id self, id a1, id a2) {
                id f1 = a1, f2 = a2;
                if (DKPrefBool(DKKeyCoolerFilterGeckoChannels)) {
                    if ([a1 isKindOfClass:NSArray.class]) {
                        f1 = DKCoolerFilterChannelArray(a1, NULL);
                        if ([(NSArray *)f1 count] == 0) return nil;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)f1 count] == 0) return nil;
                    } else if ([a2 isKindOfClass:NSArray.class]) {
                        f2 = DKCoolerFilterChannelArray(a2, NULL);
                        if ([(NSArray *)f2 count] == 0) return nil;
                    } else if (DKCoolerObjectMatchesBlockedForestTarget(a1) || DKCoolerObjectMatchesBlockedForestTarget(a2)) {
                        atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                        return nil;
                    }
                }
                return origIMP ? ((id (*)(id, SEL, id, id))origIMP)(self, sel, f1, f2) : nil;
            };
        } else {
            block = ^(id self, id a1, id a2) {
                id f1 = a1, f2 = a2;
                if (DKPrefBool(DKKeyCoolerFilterGeckoChannels)) {
                    if ([a1 isKindOfClass:NSArray.class]) {
                        f1 = DKCoolerFilterChannelArray(a1, NULL);
                        if ([(NSArray *)f1 count] == 0) return;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)f1 count] == 0) return;
                    } else if ([a2 isKindOfClass:NSArray.class]) {
                        f2 = DKCoolerFilterChannelArray(a2, NULL);
                        if ([(NSArray *)f2 count] == 0) return;
                    } else if (DKCoolerObjectMatchesBlockedForestTarget(a1) || DKCoolerObjectMatchesBlockedForestTarget(a2)) {
                        atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                        return;
                    }
                }
                if (origIMP) ((void (*)(id, SEL, id, id))origIMP)(self, sel, f1, f2);
            };
        }
    } else if (argCount == 5) {
        if (returnsObj) {
            block = ^id(id self, id a1, id a2, id a3) {
                id f1 = a1, f2 = a2, f3 = a3;
                if (DKPrefBool(DKKeyCoolerFilterGeckoChannels)) {
                    if ([a2 isKindOfClass:NSArray.class]) {
                        f2 = DKCoolerFilterChannelArray(a2, NULL);
                        if ([(NSArray *)f2 count] == 0) return nil;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)f1 count] == 0) return nil;
                    } else if (DKCoolerObjectMatchesBlockedForestTarget(a1) || DKCoolerObjectMatchesBlockedForestTarget(a2)) {
                        atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                        return nil;
                    }
                }
                return origIMP ? ((id (*)(id, SEL, id, id, id))origIMP)(self, sel, f1, f2, f3) : nil;
            };
        } else {
            block = ^(id self, id a1, id a2, id a3) {
                id f1 = a1, f2 = a2, f3 = a3;
                if (DKPrefBool(DKKeyCoolerFilterGeckoChannels)) {
                    if ([a2 isKindOfClass:NSArray.class]) {
                        f2 = DKCoolerFilterChannelArray(a2, NULL);
                        if ([(NSArray *)f2 count] == 0) return;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)f1 count] == 0) return;
                    } else if (DKCoolerObjectMatchesBlockedForestTarget(a1) || DKCoolerObjectMatchesBlockedForestTarget(a2)) {
                        atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
                        return;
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

    // 通过 objc_copyClassList 动态发现抖音 41.5.0 中真实加载的 IESForest* 与 IESGurd* 类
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

                BOOL match = NO;
                if (isForest) {
                    // 仅拦截 Forest 的资源拉取/预加载入口，不动配置/模型/初始化方法
                    match = (strncmp(selName, "fetchResource", 13) == 0 ||
                             strncmp(selName, "preload", 7) == 0 ||
                             strncmp(selName, "prefetch", 8) == 0 ||
                             strncmp(selName, "loadResource", 12) == 0 ||
                             strncmp(selName, "downloadWith", 12) == 0);
                } else if (isGurd) {
                    // 拦截 IESGurd 的频道同步与轮询入口
                    match = (strncmp(selName, "syncResources", 13) == 0 ||
                             strncmp(selName, "pollWith", 8) == 0 ||
                             strncmp(selName, "enqueueSync", 11) == 0 ||
                             strcmp(selName, "setChannels:") == 0);
                }

                if (match && DKCoolerHookGeckoMethod(mod, clsName, sel, isClassMethod)) {
                    if (isForest) forestHooks++;
                    else gurdHooks++;
                }
            }
            free(methods);
        }
    }
    free(classes);

    if (forestHooks > 0 || gurdHooks > 0) {
        DKCoolerRecordNote(mod, [NSString stringWithFormat:@"动态命中 Forest %lu 个 / IESGurd %lu 个方法",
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
    NSArray<NSString *> *effectVoidSels = @[
        @"downloadEffect:completion:",
        @"downloadEffect:progress:completion:",
        @"downloadAlgorithmModel:completion:",
        @"downloadModelWithNames:completion:",
        @"fetchEffectList:completion:",
        @"fetchEffectListWithPanel:completion:",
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
