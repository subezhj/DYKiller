// DKSearchFooterHooks.xm — 榜单末尾的完整榜单入口：限定搜索中间页卡片，同时阻断 Lynx 命中。
#import "DKSearchClean.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <objc/runtime.h>

@interface DKSearchLynxParams : NSObject
@property (nonatomic, readonly) NSDictionary *globalProps;
@end

@interface DKSearchLynxView : UIView
@property (nonatomic, readonly) NSString *url;
@property (nonatomic, readonly) DKSearchLynxParams *bdx_params;
@end

@interface DKSearchLynxContext : NSObject
@property (nonatomic, readonly) DKSearchLynxView *rootView;
@end

@interface LynxUI : NSObject
@property (nonatomic, readonly) UIView *view;
@property (nonatomic, readonly) DKSearchLynxContext *context;
@end

static char kDKSearchFooterTarget;
static char kDKSearchFooterOriginalHidden;
static BOOL gDKSearchFooterEverManaged = NO;

static BOOL DKSearchRemoveFooter(void) {
    static uint32_t sEpoch = UINT32_MAX;
    static BOOL sRemove = NO;
    uint32_t epoch = DKDefaultsEpoch();
    if (epoch != sEpoch) {
        sRemove = DKPrefBool(DKKeySearchRemoveAllRanks) || DKPrefBool(DKKeySearchRemoveRankFooter);
        sEpoch = epoch;
    }
    return sRemove;
}

// 按卡片配置内容识别中间页；榜单模板路径判据并存。
static BOOL DKSearchFooterScope(DKSearchLynxView *root) {
    if (DKSearchTemplateMatches(root.url, @"search_transfer_rank")) return YES;
    return [root respondsToSelector:@selector(bdx_params)] && DKSearchIsMiddlePageProps(root.bdx_params.globalProps);
}

static void DKSearchApplyFooter(LynxUI *ui) {
    UIView *view = ui.view;
    BOOL remove = [objc_getAssociatedObject(ui, &kDKSearchFooterTarget) boolValue] &&
                  DKSearchRemoveFooter();
    NSNumber *original = objc_getAssociatedObject(view, &kDKSearchFooterOriginalHidden);
    if (remove) {
        if (!original) objc_setAssociatedObject(view, &kDKSearchFooterOriginalHidden, @(view.hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gDKSearchFooterEverManaged = YES;
        view.hidden = YES;
    } else if (original) {
        if (view.hidden) view.hidden = original.boolValue;
        objc_setAssociatedObject(view, &kDKSearchFooterOriginalHidden, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

%hook LynxUI
- (void)setAccessibilityLabel:(NSString *)label requestReset:(BOOL)reset {
    %orig;
    if (!DKSearchRemoveFooter() && !gDKSearchFooterEverManaged) return;
    BOOL target = [label isKindOfClass:NSString.class] && [label hasPrefix:@"查看完整"] &&
                  DKSearchFooterScope(self.context.rootView);
    if (target) gDKSearchFooterEverManaged = YES;
    objc_setAssociatedObject(self, &kDKSearchFooterTarget, target ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (target || objc_getAssociatedObject(self.view, &kDKSearchFooterOriginalHidden)) DKSearchApplyFooter(self);
}
- (void)propsDidUpdate {
    %orig;
    if (!gDKSearchFooterEverManaged) return;
    if (objc_getAssociatedObject(self, &kDKSearchFooterTarget)) DKSearchApplyFooter(self);
}
- (BOOL)shouldHitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (gDKSearchFooterEverManaged && DKSearchRemoveFooter() &&
        objc_getAssociatedObject(self, &kDKSearchFooterTarget)) return NO;
    return %orig;
}
%end
