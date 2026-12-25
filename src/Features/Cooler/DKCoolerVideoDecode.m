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
        if (!DKPrefBool(DKKeyCoolerPreferHardwareDecode) || ![result isKindOfClass:NSArray.class]) {
            return result;
        }
        NSArray *models = (NSArray *)result;
        if (models.count <= 1) {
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
            return [filtered copy];
        }
        return models;
    }, &origBitrateIMP);

    // Hook -[AWEVideoModel playURL]：若默认 playURL 指向 ByteVC2，回退到 h264URL 或非 ByteVC2 档位。
    SEL playURLSel = NSSelectorFromString(@"playURL");
    __block IMP origPlayURLIMP = NULL;
    DKCoolerReplaceInstanceMethod(mod, @"AWEVideoModel", playURLSel, ^id(id self) {
        id playURL = origPlayURLIMP ? ((id (*)(id, SEL))origPlayURLIMP)(self, playURLSel) : nil;
        if (!DKPrefBool(DKKeyCoolerPreferHardwareDecode) || !playURL) {
            return playURL;
        }
        if (!DKCoolerURLModelIsByteVC2(playURL)) {
            return playURL;
        }
        // 1) 优先回退到 h264URL（硬件解码最稳、发热量最低）
        id h264URL = DKCoolerSafeKVC(self, @"h264URL");
        if (DKCoolerURLModelHasValidURLs(h264URL) && !DKCoolerURLModelIsByteVC2(h264URL)) {
            return h264URL;
        }
        // 2) 其次回退到 bitrateModels 中的首个非 ByteVC2（HEVC/H.264）档位
        id models = DKCoolerSafeKVC(self, @"bitrateModels");
        if ([models isKindOfClass:NSArray.class]) {
            for (id item in (NSArray *)models) {
                if (DKCoolerBitrateModelIsByteVC2(item)) continue;
                id addr = DKCoolerSafeKVC(item, @"playAddr");
                if (DKCoolerURLModelHasValidURLs(addr)) {
                    return addr;
                }
            }
        }
        // 3) 全部均为 ByteVC2：无备用流，自动放行原流绝不黑屏
        return playURL;
    }, &origPlayURLIMP);
}

#pragma mark - 2. 播放引擎层：强制优先硬件解码、关闭 ByteVC2 软解标志

static void DKApplyEngineHardwareDecodePreference(id engine) {
    if (!engine || !DKPrefBool(DKKeyCoolerPreferHardwareDecode)) return;

    // 优先开启硬解（按运行时实际存在的 selector 安全调用）
    NSArray<NSString *> *hwEnableSels = @[
        @"setHardwareDecode:",
        @"setHardwareDecodeEnable:",
        @"setOpenHardwareDecode:",
        @"setVideoHardwareDecode:",
    ];
    for (NSString *selName in hwEnableSels) {
        SEL sel = NSSelectorFromString(selName);
        if ([engine respondsToSelector:sel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(engine, sel, YES);
        }
    }

    // 关闭 ByteVC2 软解能力开关（仅在对应 setter 存在时调用）
    NSArray<NSString *> *bytevc2DisableSels = @[
        @"setBytevc2Enable:",
        @"setEnableBytevc2:",
        @"setSupportBytevc2:",
    ];
    for (NSString *selName in bytevc2DisableSels) {
        SEL sel = NSSelectorFromString(selName);
        if ([engine respondsToSelector:sel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(engine, sel, NO);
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

static NSUInteger DKCoolerMaxPreloadDepth(void) {
    // DKKeyCoolerPreloadDepth: 0 = 仅 1 条（最省电降温）/ 1 = 最多 2 条（均衡）/ 2 = 0 条（暂停后台预载）
    NSInteger mode = DKPrefInteger(DKKeyCoolerPreloadDepth);
    if (mode == 1) return 2;
    if (mode == 2) return 0;
    return 1;
}

static NSArray *DKCoolerTrimPreloadArray(id input) {
    if (![input isKindOfClass:NSArray.class]) return input;
    NSArray *arr = (NSArray *)input;
    NSUInteger maxDepth = DKCoolerMaxPreloadDepth();
    if (maxDepth == 0) return @[];
    if (arr.count <= maxDepth) return arr;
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
        if (DKPrefBool(DKKeyCoolerLimitPreload) && [items isKindOfClass:NSArray.class]) {
            NSArray *trimmed = DKCoolerTrimPreloadArray(items);
            if (trimmed.count == 0) return;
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

    // 第二个参数可能是整数（index/priority）或对象，统一按 intptr_t 透传以兼容 arm64 通用寄存器 x3。
    __block IMP origIMP = NULL;
    id block = ^(id self, id items, intptr_t secondArg) {
        id target = items;
        if (DKPrefBool(DKKeyCoolerLimitPreload) && [items isKindOfClass:NSArray.class]) {
            NSArray *trimmed = DKCoolerTrimPreloadArray(items);
            if (trimmed.count == 0) return;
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

static void DKInstallPreloadHooks(void) {
    NSString *mod = @"M3-PreloadLimit";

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
        @"preloadAwemeModels:fromIndex:",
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

        // 单条预载入口：当设为「暂停后台预载（0 条）」时直接跳过，避免后台抢占网络与磁盘。
        DKCoolerHookVoidNoOp(mod, cls, @[
            @"preloadVideoID:andVideoURL:preloadSize:group:",
            @"addTaskWithURL:key:preloadSize:",
            @"preloadModel:size:",
        ], NO, ^BOOL {
            return DKPrefBool(DKKeyCoolerLimitPreload) && DKCoolerMaxPreloadDepth() == 0;
        });
        DKCoolerHookVoidNoOp(mod, cls, @[
            @"preloadVideoID:andVideoURL:preloadSize:group:",
            @"addTaskWithURL:key:preloadSize:",
        ], YES, ^BOOL {
            return DKPrefBool(DKKeyCoolerLimitPreload) && DKCoolerMaxPreloadDepth() == 0;
        });
    }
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
