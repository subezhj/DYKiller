// DKCoolerGeckoEffect.m — M4（Forest / BDXRL / Gecko 非核心资源后台预载前置剔除）与 M5（EffectSDK 特效预取拦截）。
//
// 双模型审核加固要点（P0 #3 + P1 #6/#7/#9）：
// 1. 回调判定严格以 method_getArgumentType == "@?" 为准（不再猜 selector 名称）。
// 2. 仅对返回 void 且不含 "@?" 参数且非 setChannels: 的后台预载方法允许短路返回；
//    返回 @（task/promise）的方法一律透传原实现，绝不返回 nil；
//    含 "@?" 回调的方法若过滤后集合变空，透传原始集合不拦截，保证回调 100% 必达。
// 3. 词边界精确匹配（开头或 / _ - . ? & = : 边界），彻底杜绝 recommend/small_/heatmap/live_photo/download_lynx 误杀；
//    修正 search_web_optimization_novel 判定顺序；保持 NSMutableArray/NSMutableDictionary 可变性。
// 4. 热路径用 atomic_bool 缓存开关 + respondsToSelector:/objc_msgSend（零 NSUserDefaults、零 @try 异常）；
//    开关全关时启动期不跑 objc_copyClassList；单次懒扫描避免重复全表遍历。
// 5. 熔断器 key 剥离 query/fragment 并使用单调时钟 CACurrentMediaTime()，锁外归一化、按过期淘汰。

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
static atomic_bool gDKFilterGrouponEnabled = false;
static atomic_uint_fast64_t gDKCoolerForestBlockedCount = 0;

static void DKInstallForestAndGeckoHooksOnce(void);

void DKCoolerRefreshGeckoFlags(void) {
    BOOL junk = DKPrefBool(DKKeyCoolerFilterGeckoChannels);
    BOOL groupon = DKPrefBool(DKKeyCoolerFilterGrouponPreload);
    atomic_store_explicit(&gDKFilterJunkEnabled, junk ? true : false, memory_order_relaxed);
    atomic_store_explicit(&gDKFilterGrouponEnabled, groupon ? true : false, memory_order_relaxed);
    if (junk || groupon) {
        DKInstallForestAndGeckoHooksOnce();
    }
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

#pragma mark - M4：词边界精确匹配（消除子串误杀）

static inline BOOL DKIsBoundaryChar(unichar ch) {
    return (ch == '/' || ch == '_' || ch == '-' || ch == '.' ||
            ch == '?' || ch == '&' || ch == '=' || ch == ':');
}

/// 词边界前缀匹配：token 必须出现在字符串开头或紧跟分隔符（/ _ - . ? & = :），
/// 杜绝 "mall_" 命中 "small_"、"live_" 命中 "keep_alive_"、"ad_lynx" 命中 "download_lynx"。
static BOOL DKHasBoundedToken(NSString *lower, NSString *token) {
    NSUInteger len = lower.length;
    NSUInteger tlen = token.length;
    if (tlen == 0 || len < tlen) return NO;
    NSRange search = NSMakeRange(0, len);
    while (search.length >= tlen) {
        NSRange hit = [lower rangeOfString:token options:0 range:search];
        if (hit.location == NSNotFound) return NO;
        BOOL leftOK = (hit.location == 0) || DKIsBoundaryChar([lower characterAtIndex:hit.location - 1]);
        if (leftOK) return YES;
        NSUInteger next = hit.location + 1;
        if (next >= len) break;
        search = NSMakeRange(next, len - next);
    }
    return NO;
}

/// 精确整段匹配（左右均为边界），用于 "tma" 等极短词，避免命中 heatmap / statmanager。
static BOOL DKHasExactSegment(NSString *lower, NSString *seg) {
    NSUInteger len = lower.length;
    NSUInteger slen = seg.length;
    if (slen == 0 || len < slen) return NO;
    NSRange search = NSMakeRange(0, len);
    while (search.length >= slen) {
        NSRange hit = [lower rangeOfString:seg options:0 range:search];
        if (hit.location == NSNotFound) return NO;
        BOOL leftOK = (hit.location == 0) || DKIsBoundaryChar([lower characterAtIndex:hit.location - 1]);
        NSUInteger end = hit.location + slen;
        BOOL rightOK = (end == len) || DKIsBoundaryChar([lower characterAtIndex:end]);
        if (leftOK && rightOK) return YES;
        NSUInteger next = hit.location + 1;
        if (next >= len) break;
        search = NSMakeRange(next, len - next);
    }
    return NO;
}

static BOOL DKCoolerIsExplicitJunkOverride(NSString *lower) {
    // 优先于 search_ / fe_lynx_ 等宽泛核心前缀判定，避免 search_web_optimization_novel 成死代码
    static NSArray<NSString *> *overrides;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        overrides = @[
            @"search_web_optimization_novel",
            @"fe_lynx_survey",
            @"fe_lynx_playlet",
            @"fe_lynx_yellow_bar",
            @"comment_survey",
            @"ad-search-brand",
            @"fe_ad_aweme_search",
        ];
    });
    for (NSString *tok in overrides) {
        if (DKHasBoundedToken(lower, tok)) return YES;
    }
    return NO;
}

static BOOL DKCoolerIsCoreTarget(NSString *lower) {
    // 显式保护：live_photo / keep_alive / recommend / 核心 UI 频道永不误杀
    static NSArray<NSString *> *coreTokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        coreTokens = @[
            @"live_photo",
            @"livephoto",
            @"keep_alive",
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
    for (NSString *tok in coreTokens) {
        if (DKHasBoundedToken(lower, tok)) return YES;
    }
    return NO;
}

static BOOL DKCoolerMatchesNonCoreJunkLower(NSString *lower) {
    if (DKCoolerIsExplicitJunkOverride(lower)) return YES;
    if (DKCoolerIsCoreTarget(lower)) return NO;

    static NSArray<NSString *> *junkTokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        junkTokens = @[
            // 直播 / 秀场（词边界匹配，绝不误杀 live_photo / keep_alive）
            @"live_",
            @"webcast_",
            @"formatlive",
            @"z_live_lynx_template",
            // 投屏 / 剪映锚点 / 推广 / 附近钻石入口 / 免费试用营销 / 小说
            @"screen_cast",
            @"nearby_diamond_entrance",
            @"nearby_dual",
            @"anchor_landing_lynx",
            @"life_mc_lynx_free_samples",
            @"douyin_mp_publish_lynx_store_promotion",
            @"jiangying-anchor",
            @"novel_",
            // 电商 / 商城 / 营销浮层（词边界匹配，绝不误杀 recommend / small_）
            @"ecom_",
            @"ecommerce",
            @"mall_",
            @"morphling_ecom",
            @"morphling_activity",
            @"morphling_hotspot",
            @"morphling_medical",
            // 广告 / 弹窗 / 拉活 / 激励 / 测试（词边界匹配，绝不误杀 download_lynx / preload_lynx）
            @"ad_lynx",
            @"ad_unity",
            @"fe_ad_",
            @"aweme_ug_popups",
            @"luckydog",
            @"luckycat",
            @"luna_ug_",
            @"duoshan_return",
            @"im_incentive",
            @"gecko_bytecycle_test",
            @"tma_",
        ];
    });
    for (NSString *tok in junkTokens) {
        if (DKHasBoundedToken(lower, tok)) return YES;
    }
    if (DKHasExactSegment(lower, @"tma")) return YES;
    return NO;
}

static BOOL DKCoolerMatchesGrouponCashdeskLower(NSString *lower) {
    static NSArray<NSString *> *grouponTokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        grouponTokens = @[
            @"poi_ng_order_center",
            @"fe_lynx_cashdesk",
            @"life_mc_lynx_",
            @"life_mc_dy_",
            @"aweme_poi_lynx",
            @"life_groupon",
        ];
    });
    for (NSString *tok in grouponTokens) {
        if (DKHasBoundedToken(lower, tok)) return YES;
    }
    return NO;
}

BOOL DKCoolerIsNonCoreJunkTarget(NSString *target) {
    if (![target isKindOfClass:NSString.class] || !target.length) return NO;
    return DKCoolerMatchesNonCoreJunkLower(target.lowercaseString);
}

static BOOL DKCoolerShouldBlockPreloadTarget(NSString *target) {
    if (![target isKindOfClass:NSString.class] || !target.length) return NO;
    BOOL junkOn = atomic_load_explicit(&gDKFilterJunkEnabled, memory_order_relaxed);
    BOOL grouponOn = atomic_load_explicit(&gDKFilterGrouponEnabled, memory_order_relaxed);
    if (!junkOn && !grouponOn) return NO;

    NSString *lower = target.lowercaseString;
    if (junkOn && DKCoolerMatchesNonCoreJunkLower(lower)) return YES;
    if (grouponOn && DKCoolerMatchesGrouponCashdeskLower(lower)) return YES;
    return NO;
}

/// 零异常属性提取（纯 respondsToSelector: + objc_msgSend，替代热路径 @try valueForKey:）。
static NSString *DKCoolerExtractBlockedKeyFromObject(id obj) {
    if (!obj) return nil;
    if ([obj isKindOfClass:NSString.class]) {
        return DKCoolerShouldBlockPreloadTarget((NSString *)obj) ? (NSString *)obj : nil;
    }
    if ([obj isKindOfClass:NSURL.class]) {
        NSString *s = [(NSURL *)obj absoluteString];
        return DKCoolerShouldBlockPreloadTarget(s) ? s : nil;
    }
    static SEL propSels[6];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        propSels[0] = NSSelectorFromString(@"urlString");
        propSels[1] = NSSelectorFromString(@"URLString");
        propSels[2] = NSSelectorFromString(@"url");
        propSels[3] = NSSelectorFromString(@"channel");
        propSels[4] = NSSelectorFromString(@"geckoChannel");
        propSels[5] = NSSelectorFromString(@"bundle");
    });
    for (int i = 0; i < 6; i++) {
        SEL s = propSels[i];
        if (!s || ![obj respondsToSelector:s]) continue;
        Method m = class_getInstanceMethod(object_getClass(obj), s);
        if (!m) continue;
        char ret[8] = {0};
        method_getReturnType(m, ret, sizeof(ret));
        if (ret[0] != '@') continue;
        id val = ((id (*)(id, SEL))objc_msgSend)(obj, s);
        if ([val isKindOfClass:NSString.class] && DKCoolerShouldBlockPreloadTarget((NSString *)val)) {
            return (NSString *)val;
        }
        if ([val isKindOfClass:NSURL.class]) {
            NSString *str = [(NSURL *)val absoluteString];
            if (DKCoolerShouldBlockPreloadTarget(str)) return str;
        }
    }
    return nil;
}

/// 保留输入集合的可变性（NSMutableArray -> NSMutableArray），避免调用方后续 mutate 崩溃。
static id DKCoolerFilterChannelArray(id input, BOOL *didFilterOut) {
    if (![input isKindOfClass:NSArray.class]) return input;
    NSArray *channels = (NSArray *)input;
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:channels.count];
    BOOL changed = NO;
    for (id item in channels) {
        if ([item isKindOfClass:NSString.class] &&
            DKCoolerShouldBlockPreloadTarget((NSString *)item) &&
            DKCoolerCircuitShouldBlockTarget((NSString *)item)) {
            changed = YES;
            atomic_fetch_add_explicit(&gDKCoolerForestBlockedCount, 1, memory_order_relaxed);
            continue;
        }
        [kept addObject:item];
    }
    if (didFilterOut) *didFilterOut = changed;
    if (!changed) return channels;
    return [channels isKindOfClass:NSMutableArray.class] ? kept : [kept copy];
}

static id DKCoolerFilterChannelDictionary(id input, BOOL *didFilterOut) {
    if (![input isKindOfClass:NSDictionary.class]) return input;
    NSDictionary *dict = (NSDictionary *)input;
    NSMutableDictionary *kept = [NSMutableDictionary dictionaryWithCapacity:dict.count];
    BOOL changed = NO;
    for (id key in dict) {
        id val = dict[key];
        if ([val isKindOfClass:NSArray.class]) {
            BOOL subChanged = NO;
            id filtered = DKCoolerFilterChannelArray(val, &subChanged);
            if (subChanged) changed = YES;
            if ([(NSArray *)filtered count] > 0) kept[key] = filtered;
        } else {
            kept[key] = val;
        }
    }
    if (didFilterOut) *didFilterOut = changed;
    if (!changed) return dict;
    return [dict isKindOfClass:NSMutableDictionary.class] ? kept : [kept copy];
}

static inline BOOL DKCoolerFilterEnabled(void) {
    return atomic_load_explicit(&gDKFilterJunkEnabled, memory_order_relaxed) ||
           atomic_load_explicit(&gDKFilterGrouponEnabled, memory_order_relaxed);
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

static BOOL DKCoolerIsReadOnlyPreloadGetter(const char *selName) {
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

/// 严格按 P0-3 / P1-7 语义挂载：
/// - canShortCircuit 仅当返回 void && 不含 @? 参数 && 非 setChannels: 时为 YES；
/// - 含 @? 回调或返回 @ 的方法，若过滤后集合变空，透传原始集合，绝不吞回调、绝不返回 nil。
static BOOL DKCoolerHookPreloadOrSyncMethod(NSString *mod,
                                            NSString *clsName,
                                            SEL sel,
                                            BOOL isClassMethod,
                                            BOOL isSetChannels) {
    Class cls = NSClassFromString(clsName);
    if (!cls) return NO;
    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m || !DKCoolerAllArgsAreObjects(m)) return NO;

    char retType[16] = {0};
    method_getReturnType(m, retType, sizeof(retType));
    if (retType[0] != 'v' && retType[0] != '@') return NO;
    BOOL returnsObj = (retType[0] == '@');
    BOOL hasCallback = DKCoolerMethodHasBlockArg(m);
    BOOL canShortCircuit = (!returnsObj && !hasCallback && !isSetChannels);

    unsigned int argCount = method_getNumberOfArguments(m);
    __block IMP origIMP = NULL;
    id block = nil;

    if (argCount == 3) {
        if (returnsObj) {
            block = ^id(id self, id a1) {
                id f1 = a1;
                if (DKCoolerFilterEnabled()) {
                    if ([a1 isKindOfClass:NSArray.class]) {
                        id cand = DKCoolerFilterChannelArray(a1, NULL);
                        if ([(NSArray *)cand count] > 0) f1 = cand;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        id cand = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)cand count] > 0) f1 = cand;
                    }
                }
                return origIMP ? ((id (*)(id, SEL, id))origIMP)(self, sel, f1) : nil;
            };
        } else {
            block = ^(id self, id a1) {
                id f1 = a1;
                if (DKCoolerFilterEnabled()) {
                    if ([a1 isKindOfClass:NSArray.class]) {
                        id cand = DKCoolerFilterChannelArray(a1, NULL);
                        if ([(NSArray *)cand count] == 0) {
                            if (canShortCircuit) return;
                            // setChannels: 允许透传过滤后的空数组；带回调方法透传原始数组保回调
                            f1 = isSetChannels ? cand : a1;
                        } else {
                            f1 = cand;
                        }
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        id cand = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)cand count] == 0) {
                            if (canShortCircuit) return;
                            f1 = isSetChannels ? cand : a1;
                        } else {
                            f1 = cand;
                        }
                    } else if (canShortCircuit) {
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
                        id cand = DKCoolerFilterChannelArray(a1, NULL);
                        if ([(NSArray *)cand count] > 0) f1 = cand;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        id cand = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)cand count] > 0) f1 = cand;
                    } else if ([a2 isKindOfClass:NSArray.class]) {
                        id cand = DKCoolerFilterChannelArray(a2, NULL);
                        if ([(NSArray *)cand count] > 0) f2 = cand;
                    }
                }
                return origIMP ? ((id (*)(id, SEL, id, id))origIMP)(self, sel, f1, f2) : nil;
            };
        } else {
            block = ^(id self, id a1, id a2) {
                id f1 = a1, f2 = a2;
                if (DKCoolerFilterEnabled()) {
                    if ([a1 isKindOfClass:NSArray.class]) {
                        id cand = DKCoolerFilterChannelArray(a1, NULL);
                        if ([(NSArray *)cand count] == 0) {
                            if (canShortCircuit) return;
                        } else {
                            f1 = cand;
                        }
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        id cand = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)cand count] == 0) {
                            if (canShortCircuit) return;
                        } else {
                            f1 = cand;
                        }
                    } else if ([a2 isKindOfClass:NSArray.class]) {
                        id cand = DKCoolerFilterChannelArray(a2, NULL);
                        if ([(NSArray *)cand count] == 0) {
                            if (canShortCircuit) return;
                        } else {
                            f2 = cand;
                        }
                    } else if (canShortCircuit) {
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
                        id cand = DKCoolerFilterChannelArray(a2, NULL);
                        if ([(NSArray *)cand count] > 0) f2 = cand;
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        id cand = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)cand count] > 0) f1 = cand;
                    }
                }
                return origIMP ? ((id (*)(id, SEL, id, id, id))origIMP)(self, sel, f1, f2, f3) : nil;
            };
        } else {
            block = ^(id self, id a1, id a2, id a3) {
                id f1 = a1, f2 = a2, f3 = a3;
                if (DKCoolerFilterEnabled()) {
                    if ([a2 isKindOfClass:NSArray.class]) {
                        id cand = DKCoolerFilterChannelArray(a2, NULL);
                        if ([(NSArray *)cand count] == 0) {
                            if (canShortCircuit) return;
                        } else {
                            f2 = cand;
                        }
                    } else if ([a1 isKindOfClass:NSDictionary.class]) {
                        id cand = DKCoolerFilterChannelDictionary(a1, NULL);
                        if ([(NSDictionary *)cand count] == 0) {
                            if (canShortCircuit) return;
                        } else {
                            f1 = cand;
                        }
                    } else if (canShortCircuit) {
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

static void DKInstallForestAndGeckoHooksOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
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

                    BOOL isSetChannels = NO;
                    BOOL match = NO;
                    if (isForest) {
                        // 仅匹配后台预载入口，排除 preloaded/ForKey/ForURL 等前台只读 getter
                        if ((strncmp(selName, "preload", 7) == 0 || strncmp(selName, "prefetch", 8) == 0) &&
                            !DKCoolerIsReadOnlyPreloadGetter(selName)) {
                            match = YES;
                        }
                    } else if (isGurd) {
                        isSetChannels = (strcmp(selName, "setChannels:") == 0);
                        match = (strncmp(selName, "syncResources", 13) == 0 ||
                                 strncmp(selName, "pollWith", 8) == 0 ||
                                 strncmp(selName, "enqueueSync", 11) == 0 ||
                                 isSetChannels);
                    }

                    if (match && DKCoolerHookPreloadOrSyncMethod(mod, clsName, sel, isClassMethod, isSetChannels)) {
                        if (isForest) forestHooks++;
                        else gurdHooks++;
                    }
                }
                free(methods);
            }
        }
        free(classes);

        if (forestHooks > 0 || gurdHooks > 0) {
            DKCoolerRecordNote(mod, [NSString stringWithFormat:@"单次扫描命中 Forest/BDXRL 预载 %lu 个 / IESGurd 同步 %lu 个方法",
                                     (unsigned long)forestHooks, (unsigned long)gurdHooks]);
        }
    });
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
    // 仅在对应开关开启时于启动完成后执行单次类扫描，开关关闭时启动零开销。
    BOOL junk = DKPrefBool(DKKeyCoolerFilterGeckoChannels);
    BOOL groupon = DKPrefBool(DKKeyCoolerFilterGrouponPreload);
    atomic_store_explicit(&gDKFilterJunkEnabled, junk ? true : false, memory_order_relaxed);
    atomic_store_explicit(&gDKFilterGrouponEnabled, groupon ? true : false, memory_order_relaxed);

    if (junk || groupon || DKPrefBool(DKKeyCoolerBlockEffectSDK)) {
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
                        if (DKCoolerFilterEnabled()) {
                            DKInstallForestAndGeckoHooksOnce();
                        }
                        DKInstallEffectSDKHooks();
                    }];
    }
}
