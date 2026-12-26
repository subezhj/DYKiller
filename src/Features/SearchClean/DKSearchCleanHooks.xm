// DKSearchCleanHooks.xm — 搜索中间页：区块配置来源、整块榜单与语音入口。
#import "DKSearchClean.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <objc/runtime.h>

@interface BDXLynxKitParams : NSObject
@property (nonatomic, copy) NSString *originURL;
@end

@interface AWEVoiceSearchManager : NSObject
- (BOOL)isVoiceSearchMiddlePagePosition:(long long)position;
- (BOOL)isVoiceSearchSugPagePosition:(long long)position;
@end

typedef struct {
    BOOL anySource;
    BOOL removeRanks;
    BOOL removeVoice;
} DKSearchHookPrefs;

static DKSearchHookPrefs DKSearchCurrentHookPrefs(void) {
    static uint32_t sEpoch = UINT32_MAX;
    static DKSearchHookPrefs sPrefs;
    uint32_t epoch = DKDefaultsEpoch();
    if (epoch != sEpoch) {
        BOOL history = DKPrefBool(DKKeySearchRemoveHistory);
        BOOL guess = DKPrefBool(DKKeySearchRemoveGuess);
        BOOL ranks = DKPrefBool(DKKeySearchRemoveAllRanks);
        sPrefs.anySource = history || guess || ranks;
        sPrefs.removeRanks = ranks;
        sPrefs.removeVoice = DKPrefBool(DKKeySearchRemoveVoice);
        sEpoch = epoch;
    }
    return sPrefs;
}

%group DKSearchRanks
%hook AWESearchMiddleNATabViewComponent
// 移除全部榜单时返回空模型，走原生零尺寸分支。
+ (id)filerTabDataModel:(id)viewModel {
    id model = %orig;
    return DKSearchCurrentHookPrefs().removeRanks ? nil : model;
}
%end
%end

%group DKSearchSources
// Lynx 卡片的 abParams 与 settings 最终都经此交给 LynxView。
%hook BDXLynxKitParams
- (NSDictionary *)globalProps {
    NSDictionary *props = %orig;
    if (!DKSearchCurrentHookPrefs().anySource) return props;
    return DKSearchCleanGlobalProps(props, self.originURL);
}
%end

// 原生中间页的各类型取值方法都汇到这里读取区块配置；全关态单次整数比较直接放行。
%hook AWEBaseSettings
- (id)objectForKeyPath:(NSString *)keyPath defaultValue:(id)defaultValue stable:(BOOL)stable {
    id value = %orig;
    if (!DKSearchCurrentHookPrefs().anySource) return value;
    return [keyPath isEqualToString:DKSearchPageConfigKey] ? DKSearchCleanPageConfig(value) : value;
}
%end

%hook AWESearchABTestServiceObjc
+ (BOOL)middlePageRankClose {
    return DKSearchCurrentHookPrefs().removeRanks || %orig;
}
%end
%end

%group DKSearchVoice
%hook AWEVoiceSearchManager
- (BOOL)shouldHiddenWithPagePositionType:(long long)position {
    if (DKSearchCurrentHookPrefs().removeVoice &&
        ([self isVoiceSearchMiddlePagePosition:position] || [self isVoiceSearchSugPagePosition:position])) return YES;
    return %orig;
}
%end
%end

void DKSearchInstallNativeHooks(void) {
    static BOOL ranksInstalled, voiceInstalled;
    Class ranks = NSClassFromString(@"AWESearchMiddleNATabViewComponent");
    if (!ranksInstalled && class_getClassMethod(ranks, @selector(filerTabDataModel:))) {
        %init(DKSearchRanks);
        ranksInstalled = YES;
    }
    Class voice = NSClassFromString(@"AWEVoiceSearchManager");
    if (!voiceInstalled && class_getInstanceMethod(voice, @selector(shouldHiddenWithPagePositionType:)) &&
        class_getInstanceMethod(voice, @selector(isVoiceSearchMiddlePagePosition:)) &&
        class_getInstanceMethod(voice, @selector(isVoiceSearchSugPagePosition:))) {
        %init(DKSearchVoice);
        voiceInstalled = YES;
    }
}

%ctor {
    %init(DKSearchSources);
}
