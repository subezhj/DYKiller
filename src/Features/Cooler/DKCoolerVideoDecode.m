// DKCoolerVideoDecode.m — M3：视频解码硬解优选（避开高发热 ByteVC2 软解）与预加载队列限流降温。
//
// 独立开关：
// - DKKeyCoolerPreferHardwareDecode：过滤 ByteVC2 软解档位，优先走 H.264 / ByteVC1(HEVC) 硬件解码；
//   若某视频仅有 ByteVC2 流则自动兜底放行，绝不黑屏。
// - DKKeyCoolerLimitPreload + DKKeyCoolerPreloadDepth：限制滑动时的并发预加载队列深度。

#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import "DKHookLogger.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#include <stdatomic.h>

#pragma mark - 纪元缓存的 M3 开关与诊断计数

static atomic_uint_fast64_t gDKM3BitrateFilteredCount = 0;
static atomic_uint_fast64_t gDKM3SingleStreamFallbackCount = 0;
static atomic_uint_fast64_t gDKM3PreloadTrimmedCount = 0;
static atomic_uint_fast64_t gDKM3PreloadSkippedCount = 0;

uint64_t DKCoolerM3BitrateFilteredCount(void) {
    return atomic_load_explicit(&gDKM3BitrateFilteredCount, memory_order_relaxed);
}
uint64_t DKCoolerM3SingleStreamFallbackCount(void) {
    return atomic_load_explicit(&gDKM3SingleStreamFallbackCount, memory_order_relaxed);
}
uint64_t DKCoolerM3PreloadTrimmedCount(void) {
    return atomic_load_explicit(&gDKM3PreloadTrimmedCount, memory_order_relaxed);
}
uint64_t DKCoolerM3PreloadSkippedCount(void) {
    return atomic_load_explicit(&gDKM3PreloadSkippedCount, memory_order_relaxed);
}

static BOOL DKCoolerPreferHardwareDecodeCached(void) {
    static uint32_t sEpoch = UINT32_MAX;
    static BOOL sVal = NO;
    uint32_t epoch = DKDefaultsEpoch();
    if (epoch != sEpoch) {
        sVal = DKPrefBool(DKKeyCoolerPreferHardwareDecode);
        sEpoch = epoch;
    }
    return sVal;
}

static BOOL DKCoolerLimitPreloadCached(void) {
    static uint32_t sEpoch = UINT32_MAX;
    static BOOL sVal = NO;
    uint32_t epoch = DKDefaultsEpoch();
    if (epoch != sEpoch) {
        sVal = DKPrefBool(DKKeyCoolerLimitPreload);
        sEpoch = epoch;
    }
    return sVal;
}

static NSUInteger DKCoolerMaxPreloadDepthCached(void) {
    // DKKeyCoolerPreloadDepth: 0 = 仅 1 条（最省电降温）/ 1 = 最多 2 条（均衡）/ 2 = 0 条（暂停后台预载）
    static uint32_t sEpoch = UINT32_MAX;
    static NSUInteger sDepth = 1;
    uint32_t epoch = DKDefaultsEpoch();
    if (epoch != sEpoch) {
        NSInteger mode = DKPrefInteger(DKKeyCoolerPreloadDepth);
        sDepth = (mode == 1) ? 2 : (mode == 2 ? 0 : 1);
        sEpoch = epoch;
    }
    return sDepth;
}

#pragma mark - 安全 KVC 与 ByteVC2 识别（与 MediaSave 口径一致）

static id DKCoolerSafeKVC(id obj, NSString *key) {
    if (!obj || !key.length) return nil;
    @try {
        id val = [obj valueForKey:key];
        return (val == NSNull.null) ? nil : val;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static BOOL DKCoolerURLKeyIsByteVC2(NSString *urlKey) {
    if (![urlKey isKindOfClass:NSString.class] || !urlKey.length) return NO;
    NSString *lower = urlKey.lowercaseString;
    return [lower containsString:@"_bytevc2_"] || [lower containsString:@"bytevc2"];
}

static BOOL DKCoolerURLModelIsByteVC2(id urlModel) {
    if (!urlModel) return NO;
    NSString *urlKey = DKCoolerSafeKVC(urlModel, @"URLKey");
    if (DKCoolerURLKeyIsByteVC2(urlKey)) return YES;
    NSArray *urls = DKCoolerSafeKVC(urlModel, @"originURLList");
    if ([urls isKindOfClass:NSArray.class]) {
        for (id item in urls) {
            if ([item isKindOfClass:NSString.class] && DKCoolerURLKeyIsByteVC2(item)) {
                return YES;
            }
        }
    }
    return NO;
}

static BOOL DKCoolerURLModelHasValidURLs(id urlModel) {
    if (!urlModel) return NO;
    NSArray *urls = DKCoolerSafeKVC(urlModel, @"originURLList");
    return [urls isKindOfClass:NSArray.class] && urls.count > 0;
}

static BOOL DKCoolerBitrateModelIsByteVC2(id bsModel) {
    if (!bsModel) return NO;
    // 与 DKMediaSelect.m 实测口径一致：isH265 == 0 为 H.264，1 为 bytevc1(HEVC)，2 为 bytevc2(H.266 软解)。
    id codec = DKCoolerSafeKVC(bsModel, @"isH265");
    if ([codec respondsToSelector:@selector(integerValue)] && [codec integerValue] == 2) {
        return YES;
    }
    id playAddr = DKCoolerSafeKVC(bsModel, @"playAddr");
    return DKCoolerURLModelIsByteVC2(playAddr);
}

#pragma mark - 1. 模型层选流：优先 H.264 / HEVC 硬解，无备用流自动兜底放行

static void DKInstallVideoModelHooks(void) {
    NSString *mod = @"M3-HardwareDecode";

    // Hook -[AWEVideoModel bitrateModels]：过滤 ByteVC2 档位，仅当存在非 ByteVC2 备用档位时才替换。
    SEL bitrateSel = NSSelectorFromString(@"bitrateModels");
    __block IMP origBitrateIMP = NULL;
    DKCoolerReplaceInstanceMethod(mod, @"AWEVideoModel", bitrateSel, ^id(id self) {
        id result = origBitrateIMP ? ((id (*)(id, SEL))origBitrateIMP)(self, bitrateSel) : nil;
        if (!DKCoolerPreferHardwareDecodeCached() || ![result isKindOfClass:NSArray.class]) {
            return result;
        }
        NSArray *models = (NSArray *)result;
        if (models.count <= 1) {
            if (models.count == 1 && DKCoolerBitrateModelIsByteVC2(models.firstObject)) {
                atomic_fetch_add_explicit(&gDKM3SingleStreamFallbackCount, 1, memory_order_relaxed);
            }
            // 仅有一条档位时直接放行，确保兜底不黑屏。
            return models;
        }
        NSMutableArray *filtered = [NSMutableArray arrayWithCapacity:models.count];
        BOOL droppedByteVC2 = NO;
        for (id item in models) {
            if (DKCoolerBitrateModelIsByteVC2(item)) {
                droppedByteVC2 = YES;
                continue;
            }
            [filtered addObject:item];
        }
        // 兜底保护：过滤后为空则原样放行。
        if (droppedByteVC2 && filtered.count > 0) {
            atomic_fetch_add_explicit(&gDKM3BitrateFilteredCount, 1, memory_order_relaxed);
            return [filtered copy];
        }
        if (droppedByteVC2 && filtered.count == 0) {
            atomic_fetch_add_explicit(&gDKM3SingleStreamFallbackCount, 1, memory_order_relaxed);
        }
        return models;
    }, &origBitrateIMP);

    // Hook -[AWEVideoModel playURL]：若默认 playURL 指向 ByteVC2，回退到 h264URL 或非 ByteVC2 档位。
    SEL playURLSel = NSSelectorFromString(@"playURL");
    __block IMP origPlayURLIMP = NULL;
    DKCoolerReplaceInstanceMethod(mod, @"AWEVideoModel", playURLSel, ^id(id self) {
        id playURL = origPlayURLIMP ? ((id (*)(id, SEL))origPlayURLIMP)(self, playURLSel) : nil;
        if (!DKCoolerPreferHardwareDecodeCached() || !playURL) {
            return playURL;
        }
        if (!DKCoolerURLModelIsByteVC2(playURL)) {
            return playURL;
        }
        // 1) 优先回退到 h264URL（硬件解码最稳、发热量最低）
        id h264URL = DKCoolerSafeKVC(self, @"h264URL");
        if (DKCoolerURLModelHasValidURLs(h264URL) && !DKCoolerURLModelIsByteVC2(h264URL)) {
            atomic_fetch_add_explicit(&gDKM3BitrateFilteredCount, 1, memory_order_relaxed);
            return h264URL;
        }
        // 2) 其次回退到 bitrateModels 中的首个非 ByteVC2（HEVC/H.264）档位
        id models = DKCoolerSafeKVC(self, @"bitrateModels");
        if ([models isKindOfClass:NSArray.class]) {
            for (id item in (NSArray *)models) {
                if (DKCoolerBitrateModelIsByteVC2(item)) continue;
                id addr = DKCoolerSafeKVC(item, @"playAddr");
                if (DKCoolerURLModelHasValidURLs(addr)) {
                    atomic_fetch_add_explicit(&gDKM3BitrateFilteredCount, 1, memory_order_relaxed);
                    return addr;
                }
            }
        }
        // 3) 全部均为 ByteVC2：无备用流，自动放行原流绝不黑屏
        atomic_fetch_add_explicit(&gDKM3SingleStreamFallbackCount, 1, memory_order_relaxed);
        return playURL;
    }, &origPlayURLIMP);
}

#pragma mark - 2. 播放引擎层：仅声明优先硬解，不强关 ByteVC2 引擎兜底

static BOOL DKCoolerMethodArgIsBoolLike(id obj, SEL sel) {
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m || method_getNumberOfArguments(m) != 3) return NO;
    char retType[16] = {0};
    char argType[16] = {0};
    method_getReturnType(m, retType, sizeof(retType));
    method_getArgumentType(m, 2, argType, sizeof(argType));
    if (retType[0] != 'v') return NO;
    char t = argType[0];
    return t == 'B' || t == 'c' || t == 'C' || t == 'i' || t == 'I' || t == 'q' || t == 'Q';
}

static void DKApplyEngineHardwareDecodePreference(id engine) {
    if (!engine || !DKCoolerPreferHardwareDecodeCached()) return;

    // 仅开启硬解偏好（严格校验返回 void 且参数为布尔/整型）。
    // 不在引擎层无条件关闭 ByteVC2 能力：多流视频已由模型层剥离 ByteVC2，
    // 仅有 ByteVC2 单流时必须保留引擎软解兜底以防黑屏或首帧卡死。
    static NSArray<NSString *> *hwEnableSels;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        hwEnableSels = @[
            @"setHardwareDecode:",
            @"setHardwareDecodeEnable:",
            @"setOpenHardwareDecode:",
            @"setVideoHardwareDecode:",
        ];
    });
    for (NSString *selName in hwEnableSels) {
        SEL sel = NSSelectorFromString(selName);
        if ([engine respondsToSelector:sel] && DKCoolerMethodArgIsBoolLike(engine, sel)) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(engine, sel, YES);
        }
    }
}

static void DKInstallVideoEngineHooks(void) {
    NSString *mod = @"M3-HardwareDecode";
    NSArray<NSString *> *engineClasses = @[
        @"TTVideoEngine",
        @"IESVideoEngine",
        @"IESVideoBSController",
        @"AWEVideoPlayerController",
    ];
    NSArray<NSString *> *triggerSels = @[ @"prepareToPlay", @"play" ];

    for (NSString *clsName in engineClasses) {
        for (NSString *selName in triggerSels) {
            SEL sel = NSSelectorFromString(selName);
            __block IMP origIMP = NULL;
            DKCoolerReplaceInstanceMethod(mod, clsName, sel, ^(id self) {
                DKApplyEngineHardwareDecodePreference(self);
                if (origIMP) ((void (*)(id, SEL))origIMP)(self, sel);
            }, &origIMP);
        }
    }
}

#pragma mark - 3. 预加载队列深度限流

static NSArray *DKCoolerTrimPreloadArray(id input, BOOL *didTrimOut) {
    if (didTrimOut) *didTrimOut = NO;
    if (![input isKindOfClass:NSArray.class]) return input;
    NSArray *arr = (NSArray *)input;
    NSUInteger maxDepth = DKCoolerMaxPreloadDepthCached();
    if (maxDepth == 0) {
        if (arr.count > 0 && didTrimOut) *didTrimOut = YES;
        return @[];
    }
    if (arr.count <= maxDepth) return arr;
    if (didTrimOut) *didTrimOut = YES;
    return [arr subarrayWithRange:NSMakeRange(0, maxDepth)];
}

static BOOL DKCoolerMethodArgIsObject(Class cls, SEL sel, BOOL isClassMethod, unsigned int argIndex) {
    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m || method_getNumberOfArguments(m) <= argIndex) return NO;
    char argType[16] = {0};
    method_getArgumentType(m, argIndex, argType, sizeof(argType));
    return argType[0] == '@';
}

static void DKCoolerHookArrayPreload1Arg(NSString *mod, NSString *clsName, NSString *selName, BOOL isClassMethod) {
    Class cls = NSClassFromString(clsName);
    if (!cls) return;
    SEL sel = NSSelectorFromString(selName);
    if (!DKCoolerMethodArgIsObject(cls, sel, isClassMethod, 2)) return;

    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    char retType[16] = {0};
    method_getReturnType(m, retType, sizeof(retType));
    if (retType[0] != 'v') return;

    __block IMP origIMP = NULL;
    id block = ^(id self, id items) {
        id target = items;
        if (DKCoolerLimitPreloadCached() && [items isKindOfClass:NSArray.class]) {
            BOOL trimmedFlag = NO;
            NSArray *trimmed = DKCoolerTrimPreloadArray(items, &trimmedFlag);
            if (trimmed.count == 0) {
                if (trimmedFlag) atomic_fetch_add_explicit(&gDKM3PreloadSkippedCount, 1, memory_order_relaxed);
                return;
            }
            if (trimmedFlag) atomic_fetch_add_explicit(&gDKM3PreloadTrimmedCount, 1, memory_order_relaxed);
            target = trimmed;
        }
        if (origIMP) ((void (*)(id, SEL, id))origIMP)(self, sel, target);
    };
    if (isClassMethod) {
        DKCoolerReplaceClassMethod(mod, clsName, sel, block, &origIMP);
    } else {
        DKCoolerReplaceInstanceMethod(mod, clsName, sel, block, &origIMP);
    }
}

static void DKCoolerHookArrayPreload2Args(NSString *mod, NSString *clsName, NSString *selName, BOOL isClassMethod) {
    Class cls = NSClassFromString(clsName);
    if (!cls) return;
    SEL sel = NSSelectorFromString(selName);
    if (!DKCoolerMethodArgIsObject(cls, sel, isClassMethod, 2)) return;

    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    char retType[16] = {0};
    method_getReturnType(m, retType, sizeof(retType));
    if (retType[0] != 'v') return;

    // 仅允许无下标语义的二参入口（priority/group），严禁盲截带 fromIndex 的数组参数。
    __block IMP origIMP = NULL;
    id block = ^(id self, id items, intptr_t secondArg) {
        id target = items;
        if (DKCoolerLimitPreloadCached() && [items isKindOfClass:NSArray.class]) {
            BOOL trimmedFlag = NO;
            NSArray *trimmed = DKCoolerTrimPreloadArray(items, &trimmedFlag);
            if (trimmed.count == 0) {
                if (trimmedFlag) atomic_fetch_add_explicit(&gDKM3PreloadSkippedCount, 1, memory_order_relaxed);
                return;
            }
            if (trimmedFlag) atomic_fetch_add_explicit(&gDKM3PreloadTrimmedCount, 1, memory_order_relaxed);
            target = trimmed;
        }
        if (origIMP) ((void (*)(id, SEL, id, intptr_t))origIMP)(self, sel, target, secondArg);
    };
    if (isClassMethod) {
        DKCoolerReplaceClassMethod(mod, clsName, sel, block, &origIMP);
    } else {
        DKCoolerReplaceInstanceMethod(mod, clsName, sel, block, &origIMP);
    }
}

static void DKCoolerHookIntegerGetterCap(NSString *mod, NSString *clsName, NSString *selName, BOOL isClassMethod, BOOL zeroWhenLimited) {
    Class cls = NSClassFromString(clsName);
    if (!cls) return;
    SEL sel = NSSelectorFromString(selName);
    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m || method_getNumberOfArguments(m) != 2) return;
    char retType[16] = {0};
    method_getReturnType(m, retType, sizeof(retType));
    if (retType[0] != 'q' && retType[0] != 'Q' && retType[0] != 'i' && retType[0] != 'I') return;

    __block IMP origIMP = NULL;
    id block = ^NSInteger(id self) {
        NSInteger orig = origIMP ? ((NSInteger (*)(id, SEL))origIMP)(self, sel) : 0;
        if (!DKCoolerLimitPreloadCached()) return orig;
        NSInteger cap = zeroWhenLimited ? 0 : (NSInteger)DKCoolerMaxPreloadDepthCached();
        if (orig > cap) {
            atomic_fetch_add_explicit(cap == 0 ? &gDKM3PreloadSkippedCount : &gDKM3PreloadTrimmedCount, 1, memory_order_relaxed);
            return cap;
        }
        return orig;
    };
    if (isClassMethod) {
        DKCoolerReplaceClassMethod(mod, clsName, sel, block, &origIMP);
    } else {
        DKCoolerReplaceInstanceMethod(mod, clsName, sel, block, &origIMP);
    }
}

static void DKCoolerHookIntegerSetterCap(NSString *mod, NSString *clsName, NSString *selName) {
    Class cls = NSClassFromString(clsName);
    if (!cls) return;
    SEL sel = NSSelectorFromString(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m || method_getNumberOfArguments(m) != 3) return;
    char retType[16] = {0};
    char argType[16] = {0};
    method_getReturnType(m, retType, sizeof(retType));
    method_getArgumentType(m, 2, argType, sizeof(argType));
    if (retType[0] != 'v') return;
    if (argType[0] != 'q' && argType[0] != 'Q' && argType[0] != 'i' && argType[0] != 'I') return;

    __block IMP origIMP = NULL;
    DKCoolerReplaceInstanceMethod(mod, clsName, sel, ^(id self, NSInteger val) {
        NSInteger target = val;
        if (DKCoolerLimitPreloadCached()) {
            NSInteger cap = (NSInteger)DKCoolerMaxPreloadDepthCached();
            if (target > cap) {
                atomic_fetch_add_explicit(cap == 0 ? &gDKM3PreloadSkippedCount : &gDKM3PreloadTrimmedCount, 1, memory_order_relaxed);
                target = cap;
            }
        }
        if (origIMP) ((void (*)(id, SEL, NSInteger))origIMP)(self, sel, target);
    }, &origIMP);
}

static void DKInstallPreloadHooks(void) {
    NSString *mod = @"M3-PreloadLimit";

    // 41.6.0 实测确认的原生并发上限与队列入口（零日志、零 fromIndex 越界风险）
    DKCoolerHookIntegerGetterCap(mod, @"AFDFeedPreloader", @"maximumPreloadCount", NO, NO);
    DKCoolerHookIntegerSetterCap(mod, @"AFDFeedPreloader", @"setMaximumPreloadCount:");
    DKCoolerHookIntegerGetterCap(mod, @"AFDFeedPreloader", @"maximumPostPreloadCount", NO, NO);
    DKCoolerHookIntegerSetterCap(mod, @"AFDFeedPreloader", @"setMaximumPostPreloadCount:");
    DKCoolerHookArrayPreload1Arg(mod, @"AFDFeedPreloader", @"enqueuePreloadItems:", NO);
    DKCoolerHookArrayPreload1Arg(mod, @"AFDFeedPreloader", @"prepareToPreloadWithPreloadItems:", NO);

    DKCoolerHookIntegerGetterCap(mod, @"AWEInteractionPreloadManager", @"maxPreloadCount", NO, NO);
    DKCoolerHookIntegerSetterCap(mod, @"AWEInteractionPreloadManager", @"setMaxPreloadCount:");

    DKCoolerHookArrayPreload1Arg(mod, @"AWEMediumVideoPreloadManager", @"startPreloadVideos:", NO);
    DKCoolerHookArrayPreload1Arg(mod, @"AWESearchVideoPreloadManager", @"preloadDoubleColumnVideosWithModels:", NO);

    // 搜索广告视频预载：开启预载限流时直接归零跳过
    DKCoolerHookIntegerGetterCap(mod, @"AWEGeneralSearchAdVideoPreloadMonadComp", @"maxPreloadCount", YES, YES);
    DKCoolerHookVoidNoOp(mod, @"AWEGeneralSearchAdVideoPreloadMonadComp", @[ @"p_preloadVisibleAdVideos" ], NO, ^BOOL {
        BOOL skip = DKCoolerLimitPreloadCached();
        if (skip) atomic_fetch_add_explicit(&gDKM3PreloadSkippedCount, 1, memory_order_relaxed);
        return skip;
    });

    // 保留通用候选以兼容其他版本（严格排除 preloadAwemeModels:fromIndex:）
    NSArray<NSString *> *preloadClasses = @[
        @"AWEVideoPreloadManager",
        @"AWEFeedPreloadManager",
        @"AWEListVideoPreloadManager",
        @"IESVideoPreloader",
        @"IESVideoBSPreloadManager",
        @"TTVideoEnginePreloader",
        @"AWEFeedVideoPreloadManager",
    ];
    NSArray<NSString *> *oneArgSels = @[
        @"preloadVideos:",
        @"preloadAwemeModels:",
        @"preloadVideoModels:",
        @"addPreloadTasks:",
        @"preloadWithModels:",
        @"startPreloadWithModels:",
    ];
    NSArray<NSString *> *twoArgSels = @[
        @"preloadVideos:withPriority:",
        @"preloadVideos:forGroup:",
        @"preloadVideoModels:withPriority:",
    ];

    for (NSString *cls in preloadClasses) {
        for (NSString *sel in oneArgSels) {
            DKCoolerHookArrayPreload1Arg(mod, cls, sel, NO);
            DKCoolerHookArrayPreload1Arg(mod, cls, sel, YES);
        }
        for (NSString *sel in twoArgSels) {
            DKCoolerHookArrayPreload2Args(mod, cls, sel, NO);
            DKCoolerHookArrayPreload2Args(mod, cls, sel, YES);
        }

        DKCoolerHookVoidNoOp(mod, cls, @[
            @"preloadVideoID:andVideoURL:preloadSize:group:",
            @"addTaskWithURL:key:preloadSize:",
            @"preloadModel:size:",
        ], NO, ^BOOL {
            BOOL skip = DKCoolerLimitPreloadCached() && DKCoolerMaxPreloadDepthCached() == 0;
            if (skip) atomic_fetch_add_explicit(&gDKM3PreloadSkippedCount, 1, memory_order_relaxed);
            return skip;
        });
        DKCoolerHookVoidNoOp(mod, cls, @[
            @"preloadVideoID:andVideoURL:preloadSize:group:",
            @"addTaskWithURL:key:preloadSize:",
        ], YES, ^BOOL {
            BOOL skip = DKCoolerLimitPreloadCached() && DKCoolerMaxPreloadDepthCached() == 0;
            if (skip) atomic_fetch_add_explicit(&gDKM3PreloadSkippedCount, 1, memory_order_relaxed);
            return skip;
        });
    }
    DKCoolerRecordNote(@"M3-Safety", @"41.6.0 原生并发上限已接管；放行 fromIndex 并保留单流 ByteVC2 引擎兜底");
}

__attribute__((constructor))
static void DKCoolerVideoDecodeInit(void) {
    DKInstallVideoModelHooks();
    DKInstallVideoEngineHooks();
    DKInstallPreloadHooks();
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    DKInstallVideoModelHooks();
                    DKInstallVideoEngineHooks();
                    DKInstallPreloadHooks();
                }];
}
