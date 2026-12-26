#import "DouyinHeaders.h"
#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import <objc/runtime.h>

static char kPanelRadiusKey;            // 面板：抖音原始 cornerRadius
static char kPanelMasksKey;             // 面板：抖音原始 masksToBounds
static char kPanelCornersKey;           // 面板：抖音原始 maskedCorners
static char kPanelCurveKey;             // 面板：抖音原始 cornerCurve
static CGFloat DKConfiguredPanelRadius(void) {
    static const CGFloat values[] = { 0.0, 12.0, 20.0, 28.0, 36.0 };
    NSInteger choice = DKPrefInteger(DKKeyCommentTopRadius);
    if (choice < 0 || choice >= (NSInteger)(sizeof(values) / sizeof(values[0]))) choice = 0;
    return values[choice];
}

static void DKSyncPanelRadius(UIView *panel, CGFloat radius) {
    if (!panel) return;
    NSNumber *originalRadius = objc_getAssociatedObject(panel, &kPanelRadiusKey);

    if (radius <= 0.0) {
        if (!originalRadius) return;
        panel.layer.cornerRadius = originalRadius.doubleValue;
        panel.layer.masksToBounds = [objc_getAssociatedObject(panel, &kPanelMasksKey) boolValue];
        panel.layer.maskedCorners = [objc_getAssociatedObject(panel, &kPanelCornersKey) unsignedIntegerValue];
        panel.layer.cornerCurve = objc_getAssociatedObject(panel, &kPanelCurveKey);
        objc_setAssociatedObject(panel, &kPanelRadiusKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kPanelMasksKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kPanelCornersKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kPanelCurveKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }

    if (!originalRadius) {
        objc_setAssociatedObject(panel, &kPanelRadiusKey, @(panel.layer.cornerRadius),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kPanelMasksKey, @(panel.layer.masksToBounds),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kPanelCornersKey, @(panel.layer.maskedCorners),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kPanelCurveKey, panel.layer.cornerCurve,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    panel.layer.cornerRadius = radius;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    panel.layer.masksToBounds = YES;
}

// Restrict fallback to a comment panel. Never clip a fullscreen backdrop.
static void DKUpdateCommentRadius(UIViewController *controller) {
    CGFloat radius = DKConfiguredPanelRadius();
    UIView *old = objc_getAssociatedObject(controller, &kPanelRadiusKey);
    if (!old && !radius) return;
    UIView *panel = nil;
    for (UIViewController *child in controller.childViewControllers) {
        if ([NSStringFromClass(child.class) hasSuffix:@"CommentContainerInnerViewController"]) {
            panel = child.viewIfLoaded;
            break;
        }
    }
    UIView *root = controller.viewIfLoaded;
    if (!panel) panel = DKChildControllerNamed(controller,
        @"AWECommentPanelContainerSwiftImpl.CommentContainerInnerViewController").viewIfLoaded;
    // Some versions clip on a wrapper outside the Swift child.
    for (UIView *v = panel.superview; v && v != root; v = v.superview) {
        if (v.layer.cornerRadius > 0 && fabs(CGRectGetWidth(v.bounds)-CGRectGetWidth(panel.bounds)) < 2 &&
            fabs([panel convertPoint:CGPointZero toView:v].y) < 2) { panel = v; break; }
    }
    if (!panel && root.window && CGRectGetHeight(root.bounds) < CGRectGetHeight(root.window.bounds) - 1)
        panel = root;
    if (old && old != panel) DKSyncPanelRadius(old, 0);
    DKSyncPanelRadius(panel, radius);
    objc_setAssociatedObject(controller, &kPanelRadiusKey, radius ? panel : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%hook AWECommentContainerViewController
- (void)viewDidLayoutSubviews { %orig; DKUpdateCommentRadius(self); }
- (void)viewDidAppear:(BOOL)animated { %orig; DKUpdateCommentRadius(self); }
%end

%ctor {
    %init;
    DKSettingsRegister(DKKeyCommentTopRadius, ^AWESettingItemModel *{
        return DKMakeChoice(DKKeyCommentTopRadius, @"评论区顶部圆角", @[ @"抖音默认", @"12 pt", @"20 pt", @"28 pt", @"36 pt" ]);
    });
}
