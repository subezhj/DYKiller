//
//  DKJunkResourceBlocker.xm
//  精确广告与营销元素拦截（严格拆分各开关、零跨开关 OR、完整保护团购/POI/订单/收银台与网络回调）。
//

#import "DouyinHeaders.h"
#import "DKCoolerPerfProfiler.h"
#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface TTNetworkManager : NSObject
+ (instancetype)shareEngine;
+ (instancetype)sharedInstance;
@end

#pragma mark - 业务保护白名单（团购 / POI / 订单 / 收银台 / 风控 / 评论 / 搜索）

static BOOL DKIsProtectedBusinessURL(NSString *urlString) {
    if (!urlString.length) return YES;
    NSString *lower = urlString.lowercaseString;
    static NSArray<NSString *> *protectedPatterns;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        protectedPatterns = @[
            @"xiaohe.cn", @"lotus_ai_doctor", @"morphling_medical",
            @"/api/apps/", @"tma_", @"bdp_", @"unisus",
            // 团购 / 本地生活 / POI / 订单 / 收银台 / 支付
            @"poi",
            @"life",
            @"groupon",
            @"dito",
            @"order",
            @"cashdesk",
            @"cjpay",
            @"checkout",
            @"trade",
            @"merchant",
            @"coupon",
            @"webcast_lynxview",
            // 风控 / 登录 / 鉴权 / 核心资源 / 评论 / 搜索
            @"bdturing",
            @"passport",
            @"auth",
            @"gecko",
            @"bytegecko",
            @"forest",
            @"comment",
            @"search",
            @"/aweme/v1/aweme/detail",
        ];
    });
    for (NSString *pat in protectedPatterns) {
        if ([lower containsString:pat]) return YES;
    }
    return NO;
}

static BOOL DKIsPureAdOrTelemetryURL(NSString *urlString) {
    if (!urlString.length || DKIsProtectedBusinessURL(urlString)) return NO;
    NSString *lower = urlString.lowercaseString;
    static NSArray<NSString *> *adPatterns;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        adPatterns = @[
            @"ad.douyin.com",
            @"analytics.snssdk.com",
            @"log.snssdk.com",
            @"mon.snssdk.com",
            @"toblog.ctobsnssdk.com",
            @"applog.douyin.com",
            @"/service/2/app_log/",
            @"/event/upload",
            @"/slardar/",
            @"/api/ad/v1/",
            @"/splash/ad/",
            @"pangolin",
        ];
    });
    for (NSString *pattern in adPatterns) {
        if ([lower containsString:pattern]) return YES;
    }
    return NO;
}

static NSError *DKCancelledAdRequestError(void) {
    return [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
}

/// 检查视图是否处于主动进入的团购/POI/订单/收银台/详情/搜索/评论/个人页/设置等受保护业务容器内。
static BOOL DKViewIsInProtectedBusinessFlow(UIView *view) {
    static NSArray<NSString *> *protectedClassTokens;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        protectedClassTokens = @[
            @"POI", @"Life", @"Groupon", @"Dito", @"Xiaohe", @"Doctor", @"BDP", @"TMA",
            @"Order", @"Cashdesk", @"CJPay", @"Pay",
            @"Trade", @"GoodsDetail", @"Shop", @"Mall", @"Cart",
            @"Search", @"Comment", @"Profile", @"Setting",
            @"WebView", @"Detail", @"MixVideo",
        ];
    });

    UIResponder *cur = view;
    for (int depth = 0; depth < 14 && cur != nil; depth++) {
        NSString *clsName = NSStringFromClass(cur.class);
        if (clsName.length) {
            for (NSString *tok in protectedClassTokens) {
                if ([clsName rangeOfString:tok options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    return YES;
                }
            }
        }
        cur = [cur nextResponder];
    }
    return NO;
}

/// 严格匹配纯广告 Lynx 容器（绝不匹配泛词 Ad / Life / LynxContent / Commerce / Banner / Sticker）。
static BOOL DKIsStrictAdLynxParent(UIView *parent) {
    if (!parent) return NO;
    NSString *clsName = NSStringFromClass(parent.class);
    if (!clsName.length) return NO;
    static NSArray<NSString *> *strictAdContainers;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        strictAdContainers = @[
            @"AWEAdLynx",
            @"AWEFeedAd",
            @"AWEAdCard",
            @"AWEAdBanner",
            @"AWESplashAd",
            @"BDAdLynx",
            @"AdLynxCard",
        ];
    });
    for (NSString *prefix in strictAdContainers) {
        if ([clsName containsString:prefix]) return YES;
    }
    return NO;
}

static BOOL DKControllerIsMainFeed(UIViewController *vc) {
    if (!vc) return NO;
    UIViewController *cur = vc;
    for (int depth = 0; depth < 6 && cur != nil; depth++) {
        NSString *clsName = NSStringFromClass(cur.class);
        if ([clsName containsString:@"Detail"] ||
            [clsName containsString:@"POI"] ||
            [clsName containsString:@"Life"] ||
            [clsName containsString:@"Groupon"] ||
            [clsName containsString:@"Order"] ||
            [clsName containsString:@"Shop"] ||
            [clsName containsString:@"Search"]) {
            return NO;
        }
        cur = cur.parentViewController;
    }
    return YES;
}

%group DKJunkResourceBlockerGroup

#pragma mark - 1. 精确网络广告与埋点拦截（仅 DKKeyBlockJunkResources，保护业务 URL 与回调）

%hook TTNetworkManager

- (id)requestForJSONWithURL:(NSString *)urlPath
                     params:(id)params
                     method:(id)method
           needCommonParams:(BOOL)needCommonParams
                headerField:(id)headerField
          requestSerializer:(id)requestSerializer
         responseSerializer:(id)responseSerializer
                 autoResume:(BOOL)autoResume
                   callback:(id)callback {
    if (DKPrefBool(DKKeyBlockJunkResources) && DKIsPureAdOrTelemetryURL(urlPath)) {
        if (callback) {
            void (^cb)(id, NSError *) = callback;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                cb(nil, DKCancelledAdRequestError());
            });
        }
        return nil;
    }
    return %orig;
}

- (id)requestForJSONWithResponse:(NSString *)urlPath
                          params:(id)params
                          method:(id)method
                needCommonParams:(BOOL)needCommonParams
                     headerField:(id)headerField
               requestSerializer:(id)requestSerializer
              responseSerializer:(id)responseSerializer
                      autoResume:(BOOL)autoResume
                        callback:(id)callback {
    if (DKPrefBool(DKKeyBlockJunkResources) && DKIsPureAdOrTelemetryURL(urlPath)) {
        if (callback) {
            void (^cb)(id, id, NSError *) = callback;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                cb(nil, nil, DKCancelledAdRequestError());
            });
        }
        return nil;
    }
    return %orig;
}

- (id)requestForBinaryWithResponse:(NSString *)urlPath
                            params:(id)params
                            method:(id)method
                  needCommonParams:(BOOL)needCommonParams
                       headerField:(id)headerField
                          callback:(id)callback {
    if (DKPrefBool(DKKeyBlockJunkResources) && DKIsPureAdOrTelemetryURL(urlPath)) {
        if (callback) {
            void (^cb)(id, id, NSError *) = callback;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                cb(nil, nil, DKCancelledAdRequestError());
            });
        }
        return nil;
    }
    return %orig;
}

%end

// 2. 活动营销挂件（严格单开关 DKKeyBlockHomePagePendants）

%hook AWELuckyCatBannerView

- (void)layoutSubviews {
    %orig;
    if (DKPrefBool(DKKeyBlockHomePagePendants)) {
        if (!self.hidden) self.hidden = YES;
        if (self.alpha != 0.0) self.alpha = 0.0;
    }
}

%end

%hook _TtC21AWEIncentiveSwiftImpl29IncentivePendantContainerView

- (void)layoutSubviews {
    %orig;
    if (DKPrefBool(DKKeyBlockHomePagePendants)) {
        if (!self.hidden) self.hidden = YES;
        if (self.alpha != 0.0) self.alpha = 0.0;
    }
}

%end

%hook AWECommercePendantView

- (void)layoutSubviews {
    %orig;
    if (DKPrefBool(DKKeyBlockHomePagePendants) && !DKViewIsInProtectedBusinessFlow(self)) {
        self.hidden = YES;
        self.frame = CGRectZero;
    }
}

%end

// 3. 短剧引流与水印图层（严格单开关 DKKeyBlockMarketingLayers）

%hook AWEAwemePlayletWaterMarkView

- (void)layoutSubviews {
    %orig;
    if (DKPrefBool(DKKeyBlockMarketingLayers)) {
        self.hidden = YES;
        self.frame = CGRectZero;
    }
}

%end

// 4. 首页信息流电商带货锚点与广告（严格单开关 DKKeyBlockEcommerceMarketing，保护主动进入的团购/POI/订单/详情页）

%hook AWECommerceAnchorView

- (void)layoutSubviews {
    %orig;
    if (DKPrefBool(DKKeyBlockEcommerceMarketing) && !DKViewIsInProtectedBusinessFlow(self)) {
        self.hidden = YES;
    }
}

%end

%hook AWEPOITradeEntryAnchorView

- (void)layoutSubviews {
    %orig;
    if (DKPrefBool(DKKeyBlockEcommerceMarketing) && !DKViewIsInProtectedBusinessFlow(self)) {
        self.hidden = YES;
    }
}

%end

%hook AWERichAwemeLifeCardImageDescView

- (void)layoutSubviews {
    %orig;
    if (DKPrefBool(DKKeyBlockEcommerceMarketing) && !DKViewIsInProtectedBusinessFlow(self)) {
        self.hidden = YES;
        self.frame = CGRectZero;
    }
}

%end

// 5. 冗余 Lynx 广告卡片（严格单开关 DKKeyBlockLynxComponents；
//    移除三开关 OR 与泛词 Life/LynxContent/Commerce/Banner/Sticker，仅匹配明确广告容器且保护所有业务页）

%hook UILynxView

- (void)layoutSubviews {
    uint64_t t0 = DKPerfIsEnabled() ? DKPerfNowNs() : 0;
    %orig;
    if (DKPrefBool(DKKeyBlockLynxComponents) &&
        !DKViewIsInProtectedBusinessFlow(self) &&
        DKIsStrictAdLynxParent(self.superview)) {
        if (!self.hidden) self.hidden = YES;
    }
    if (t0) DKPerfRecordDiagMetric(DKPerfDiagLynxLayout, DKPerfNowNs() - t0);
}

%end

// 6. 主信息流纯广告 Cell（严格单开关 DKKeyBlockEcommerceMarketing；
//    仅藏主信息流 isAd，绝不隐藏 isCommerce 或详情/团购/POI 页内视频）

%hook AWEFeedCellViewController

- (void)setModel:(id)model {
    %orig;
    if (!DKPrefBool(DKKeyBlockEcommerceMarketing)) return;
    if (!DKControllerIsMainFeed(self)) return;
    if ([model respondsToSelector:@selector(isAd)] && [(id)model isAd]) {
        self.view.hidden = YES;
    }
}

%end

%end

%ctor {
    %init(DKJunkResourceBlockerGroup);
    DKSettingsRegister(DKKeyBlockJunkResources, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyBlockJunkResources,
            @"网络垃圾与埋点拦截",
            @"仅精确拦截纯广告与遥测埋点请求并异步返回取消回调；完整放行团购、POI、订单、收银台与风控请求"
        );
    });
    DKSettingsRegister(DKKeyBlockHomePagePendants, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyBlockHomePagePendants,
            @"屏蔽活动营销挂件",
            @"独立屏蔽主页与视频画面上的节日活动悬浮球、红包任务挂件与集卡浮窗"
        );
    });
    DKSettingsRegister(DKKeyBlockEcommerceMarketing, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyBlockEcommerceMarketing,
            @"屏蔽首页带货锚点与广告",
            @"仅隐藏主信息流内的带货小黄车、推荐锚点与纯广告视频，不影响主动进入的团购、POI、订单与详情页"
        );
    });
    DKSettingsRegister(DKKeyBlockLynxComponents, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyBlockLynxComponents,
            @"拦截纯广告 Lynx 卡片",
            @"仅隐藏明确广告容器内的 Lynx 卡片，彻底排除团购、POI、订单、收银台、搜索与评论 Lynx 页面"
        );
    });
    DKSettingsRegister(DKKeyBlockMarketingLayers, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyBlockMarketingLayers,
            @"拦截短剧水印图层",
            @"独立屏蔽短剧水印图层（不影响其他页面或视频预加载）"
        );
    });
}
