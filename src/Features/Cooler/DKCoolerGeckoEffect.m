// DKCoolerGeckoEffect.m — M4（Gecko / IESGurd 非核心频道精准拦截）与 M5（EffectSDK 特效/算法模型下载拦截）。
//
// 独立开关：
// - DKKeyCoolerFilterGeckoChannels：按频道名剔除直播/电商/团购/小说/问卷/小程序频道，完整放行核心 UI/评论/搜索/个人页频道。
// - DKKeyCoolerBlockEffectSDK：在特效与算法模型下载入口直接 no-op 返回，不触发重试风暴。

#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <UIKit/UIKit.h>

#pragma mark - M4：Gecko (IESGurd) 频道黑白名单判定

static BOOL DKCoolerIsCoreGeckoChannel(NSString *lowerChannel) {
    // 核心 UI、播放器、评论、搜索、个人页频道一律显式放行，防止误伤 Lynx 页面。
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
        ];
    });
    for (NSString *kw in coreKeywords) {
        if ([lowerChannel containsString:kw]) return YES;
    }
    return NO;
}

static BOOL DKCoolerIsBlockedGeckoChannel(NSString *channel) {
    if (![channel isKindOfClass:NSString.class] || !channel.length) return NO;
    NSString *lower = channel.lowercaseString;
    if (DKCoolerIsCoreGeckoChannel(lower)) return NO;

    static NSArray<NSString *> *blockedPrefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        blockedPrefixes = @[
            // 直播
            @"live_",
            @"webcast_",
            // 电商 / 商城
            @"ecom",
            @"ecommerce_",
            @"mall",
            @"morphling_ecom",
            // 本地生活 / 团购 / POI
            @"life_",
            @"poi_",
            @"nearby_",
            @"groupon",
            // 小说 / 医疗 / 热点问卷 / 测试 / 小程序
            @"novel_",
            @"morphling_medical",
            @"morphling_hotspot",
            @"comment_survey",
            @"gecko_bytecycle_test",
            @"tma",
        ];
    });
    for (NSString *prefix in blockedPrefixes) {
        if ([lower hasPrefix:prefix] || [lower containsString:prefix]) {
            return YES;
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
        if ([item isKindOfClass:NSString.class] && DKCoolerIsBlockedGeckoChannel((NSString *)item)) {
            changed = YES;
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

static void DKCoolerHookGeckoChannelsArg1(NSString *mod, NSString *clsName, NSString *selName, BOOL isClassMethod) {
    Class cls = NSClassFromString(clsName);
    if (!cls) return;
    SEL sel = NSSelectorFromString(selName);
    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m) return;
    char retType[16] = {0};
    method_getReturnType(m, retType, sizeof(retType));
    if (retType[0] != 'v') return;

    unsigned int argCount = method_getNumberOfArguments(m);
    // 校验所有参数均为 ObjC 对象（@），防止非对象标量触发 ARC objc_retain 闪退。
    for (unsigned int i = 2; i < argCount; i++) {
        char argType[16] = {0};
        method_getArgumentType(m, i, argType, sizeof(argType));
        if (argType[0] != '@') return;
    }
    __block IMP origIMP = NULL;
    id block = nil;

    if (argCount == 3) {
        block = ^(id self, id a1) {
            id filtered = a1;
            if (DKPrefBool(DKKeyCoolerFilterGeckoChannels)) {
                if ([a1 isKindOfClass:NSArray.class]) {
                    filtered = DKCoolerFilterChannelArray(a1, NULL);
                    if ([(NSArray *)filtered count] == 0) return;
                } else if ([a1 isKindOfClass:NSDictionary.class]) {
                    filtered = DKCoolerFilterChannelDictionary(a1, NULL);
                    if ([(NSDictionary *)filtered count] == 0) return;
                } else if ([a1 isKindOfClass:NSString.class] && DKCoolerIsBlockedGeckoChannel(a1)) {
                    return;
                }
            }
            if (origIMP) ((void (*)(id, SEL, id))origIMP)(self, sel, filtered);
        };
    } else if (argCount == 4) {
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
                } else if ([a2 isKindOfClass:NSString.class] && DKCoolerIsBlockedGeckoChannel(a2)) {
                    return;
                }
            }
            if (origIMP) ((void (*)(id, SEL, id, id))origIMP)(self, sel, f1, f2);
        };
    } else if (argCount == 5) {
        block = ^(id self, id a1, id a2, id a3) {
            id f1 = a1, f2 = a2, f3 = a3;
            if (DKPrefBool(DKKeyCoolerFilterGeckoChannels)) {
                if ([a2 isKindOfClass:NSArray.class]) {
                    f2 = DKCoolerFilterChannelArray(a2, NULL);
                    if ([(NSArray *)f2 count] == 0) return;
                } else if ([a1 isKindOfClass:NSDictionary.class]) {
                    f1 = DKCoolerFilterChannelDictionary(a1, NULL);
                    if ([(NSDictionary *)f1 count] == 0) return;
                } else if ([a2 isKindOfClass:NSString.class] && DKCoolerIsBlockedGeckoChannel(a2)) {
                    return;
                }
            }
            if (origIMP) ((void (*)(id, SEL, id, id, id))origIMP)(self, sel, f1, f2, f3);
        };
    } else {
        return;
    }

    if (isClassMethod) {
        DKCoolerReplaceClassMethod(mod, clsName, sel, block, &origIMP);
    } else {
        DKCoolerReplaceInstanceMethod(mod, clsName, sel, block, &origIMP);
    }
}

static void DKInstallGeckoHooks(void) {
    NSString *mod = @"M4-GeckoFilter";
    NSArray<NSString *> *gurdClasses = @[
        @"IESGurdKit",
        @"IESGurdSyncResourcesTask",
        @"IESGurdPollingManager",
        @"IESGurdResourceManager",
        @"IESGurdLazyResourcesManager",
    ];
    NSArray<NSString *> *gurdSels = @[
        @"syncResourcesWithAccessKey:channels:completion:",
        @"syncResourcesWithAccessKey:channels:",
        @"syncResourcesIfNeededWithChannels:completion:",
        @"syncResourcesIfNeededWithChannels:",
        @"syncResourcesWithChannels:completion:",
        @"syncResourcesWithChannels:",
        @"syncResourcesWithAccessKeysAndChannels:completion:",
        @"pollWithChannels:",
        @"pollWithAccessKeysAndChannels:",
        @"setChannels:",
    ];
    for (NSString *cls in gurdClasses) {
        for (NSString *sel in gurdSels) {
            DKCoolerHookGeckoChannelsArg1(mod, cls, sel, YES);
            DKCoolerHookGeckoChannelsArg1(mod, cls, sel, NO);
        }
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
    DKInstallGeckoHooks();
    DKInstallEffectSDKHooks();
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    DKInstallGeckoHooks();
                    DKInstallEffectSDKHooks();
                }];
}
