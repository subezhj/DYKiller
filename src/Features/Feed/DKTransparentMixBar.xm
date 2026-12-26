//
//  DKTransparentMixBar.xm
//  39.8 的合集入口复用 AWEAntiAddictedNoticeBarView，现场签名为 HUD 底部满宽 40pt。
//  只清背景，保留图标、标题、箭头、点击和布局；关闭开关恢复原色。
//

#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import "DKViewAdjust.h"
#import <objc/runtime.h>
#import <math.h>

static char kDKMixBarColorKey;
static char kDKMixBarOpaqueKey;

static BOOL DKIsMixBar(UIView *view) {
    UIView *parent = view.superview;
    UIView *stack = parent.superview;
    UILabel *title = nil;
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:UILabel.class]
            && [subview.accessibilityLabel hasSuffix:@"按钮"]
            && subview.accessibilityLabel.length > 2) {
            title = (UILabel *)subview;
            break;
        }
    }
    if (!parent || !stack || !title) return NO;
    return fabs(CGRectGetHeight(view.bounds) - 40.0) <= 0.5
        && fabs(CGRectGetWidth(view.bounds) - CGRectGetWidth(stack.bounds)) <= 0.5
        && [stack.accessibilityLabel isEqualToString:@"bottom"];
}

static void DKSyncMixBar(UIView *view) {
    BOOL active = DKPrefBool(DKKeyTransparentMixBar) && DKIsMixBar(view);
    UIColor *original = objc_getAssociatedObject(view, &kDKMixBarColorKey);
    if (active) {
        if (!original) {
            objc_setAssociatedObject(view, &kDKMixBarColorKey,
                                     view.backgroundColor ?: UIColor.clearColor,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(view, &kDKMixBarOpaqueKey, @(view.opaque),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (view.backgroundColor != UIColor.clearColor) view.backgroundColor = UIColor.clearColor;
        view.opaque = NO;
        return;
    }
    if (!original) return;
    view.backgroundColor = original;
    view.opaque = [objc_getAssociatedObject(view, &kDKMixBarOpaqueKey) boolValue];
    objc_setAssociatedObject(view, &kDKMixBarColorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(view, &kDKMixBarOpaqueKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// 合集页的 83pt 底板独立于视频表，44pt 选集按钮才是圆角的绘制层。
@interface AWEDiscoverDPlayletBottomView : UIView
@property(nonatomic, readonly) UIView *selectView;
@end

@interface DKMixCardStyle : NSObject
@property(nonatomic, weak) UIView *card;
@property(nonatomic, weak) UIView *fill;
@property(nonatomic) BOOL fillOpaque;
@property(nonatomic) CGFloat radius;
@property(nonatomic) CACornerMask corners;
@end

@implementation DKMixCardStyle
@end

static char kDKMixCardStyleKey;

static void DKSyncDetailMixCard(AWEDiscoverDPlayletBottomView *bar) {
    DKMixCardStyle *style = objc_getAssociatedObject(bar, &kDKMixCardStyleKey);
    BOOL enabled = DKPrefBool(DKKeyTransparentMixBar);
    if (!enabled && !style) return;
    UIView *card = enabled && [bar respondsToSelector:@selector(selectView)] ? bar.selectView : nil;
    if (![card isDescendantOfView:bar] || card.hidden ||
        ![card isKindOfClass:NSClassFromString(@"AWEDiscoverDPlayletBottomSelectView")]) {
        card = nil;
    }
    if (style && (!card || style.card != card)) {
        UIView *old = style.card;
        old.layer.cornerRadius = style.radius;
        old.layer.maskedCorners = style.corners;
        DKAdjustClearBackground(style.fill, NO);
        style.fill.opaque = style.fillOpaque;
        objc_setAssociatedObject(bar, &kDKMixCardStyleKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        style = nil;
    }
    if (!card) return;
    if (!style) {
        style = [DKMixCardStyle new];
        style.card = card;
        style.radius = card.layer.cornerRadius;
        style.corners = card.layer.maskedCorners;
        objc_setAssociatedObject(bar, &kDKMixCardStyleKey, style, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // 只清除排在内容栈后方的同尺寸底色，保留底部触摸代理及原生约束。
    UIView *fill = nil;
    for (UIView *child in bar.subviews) {
        if ([card isDescendantOfView:child]) break;
        if ([child isMemberOfClass:UIView.class] && CGRectEqualToRect(child.frame, bar.bounds)) {
            fill = child;
            break;
        }
    }
    if (style.fill != fill) {
        DKAdjustClearBackground(style.fill, NO);
        style.fill.opaque = style.fillOpaque;
        style.fill = fill;
        style.fillOpaque = fill.opaque;
    }
    DKAdjustClearBackground(fill, YES);
    if (fill.opaque) fill.opaque = NO;
    // 选集按钮自带 20% 白底，直接复用，避免在外层 UIStackView 再叠色。
    CACornerMask corners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner |
                           kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner;
    if (card.layer.maskedCorners != corners) card.layer.maskedCorners = corners;
    CGFloat radius = CGRectGetHeight(card.bounds) * 0.5;
    if (card.layer.cornerRadius != radius) card.layer.cornerRadius = radius;
}

%hook AWEDiscoverDPlayletBottomView

- (void)layoutSubviews {
    %orig;
    DKSyncDetailMixCard(self);
}

%end

%hook AWEAntiAddictedNoticeBarView

- (void)layoutSubviews {
    %orig;
    DKSyncMixBar((UIView *)self);
}

%end

%ctor {
    DKSettingsRegister(DKKeyTransparentMixBar, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyTransparentMixBar,
            @"合集条透明",
            @"清除合集底部黑底，选集按钮改为半透明胶囊，满宽合集条清除底色"
        );
    });
}
