//
//  DKFavoriteGlassBackdrop.xm
//  收藏和逛逛每个视图只尝试延伸一次，宿主重排后直接沿用宿主尺寸。
//  精选内容本身已是 874pt，不改 frame，只由 DKGlassTabBar 隐藏外层 SkinView。
//

#import "DKGlassTabBar.h"
#import "DKCoolerPerfProfiler.h"
#import <objc/runtime.h>
#import <math.h>

static char kDKFavoriteFrameKey;

static void DKSetFavoriteExtendedFrame(UIView *view, CGRect frame) {
    if (objc_getAssociatedObject(view, &kDKFavoriteFrameKey)) return;
    objc_setAssociatedObject(view, &kDKFavoriteFrameKey,
                             [NSValue valueWithCGRect:view.frame],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    view.frame = frame;
}

static void DKRestoreFavoriteFrames(UIView *root) {
    NSMutableArray<UIView *> *pending = [NSMutableArray arrayWithObject:root];
    while (pending.count) {
        UIView *view = pending.lastObject;
        [pending removeLastObject];
        NSValue *stored = objc_getAssociatedObject(view, &kDKFavoriteFrameKey);
        if (stored) {
            objc_setAssociatedObject(view, &kDKFavoriteFrameKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (!CGRectEqualToRect(view.frame, stored.CGRectValue)) view.frame = stored.CGRectValue;
        }
        [pending addObjectsFromArray:view.subviews];
    }
}

static void DKExtendFavoriteContent(UIView *root) {
    if (!root) return;
    UITabBar *glass = DKGlassTabBarCurrent();
    if (!glass) {
        DKRestoreFavoriteFrames(root);
        return;
    }

    Class sectionClass = NSClassFromString(@"AWETabContainerSectionCell");
    if (!sectionClass) return;
    NSMutableArray<UIView *> *pending = [NSMutableArray arrayWithObject:root];
    while (pending.count) {
        UIView *view = pending.lastObject;
        [pending removeLastObject];
        if (![view isKindOfClass:sectionClass]) {
            [pending addObjectsFromArray:view.subviews];
            continue;
        }

        CGFloat extension = CGRectGetHeight(glass.bounds);
        if (extension <= 0.0) return;
        NSValue *sectionOriginal = objc_getAssociatedObject(view, &kDKFavoriteFrameKey);
        CGFloat baseHeight = sectionOriginal
            ? CGRectGetHeight(sectionOriginal.CGRectValue)
            : CGRectGetHeight(view.bounds);
        CGFloat targetHeight = baseHeight + extension;
        CGFloat baseWidth = CGRectGetWidth(view.bounds);
        NSMutableArray<UIView *> *nodes = [NSMutableArray arrayWithObject:view];
        while (nodes.count) {
            UIView *node = nodes.lastObject;
            [nodes removeLastObject];
            CGRect frame = node.frame;
            if (fabs(CGRectGetHeight(frame) - baseHeight) <= 1.0
                && CGRectGetWidth(frame) >= baseWidth - 1.0) {
                frame.size.height = targetHeight;
                DKSetFavoriteExtendedFrame(node, frame);
            }
            [nodes addObjectsFromArray:node.subviews];
        }
        break;
    }
}

%hook AWEFavoriteV2ViewController_New

- (void)viewWillLayoutSubviews {
    %orig;
    DKExtendFavoriteContent([(UIViewController *)self viewIfLoaded]);
}

%end

// 顶部团购只记录布局耗时。改写列表高度会与宿主布局反复互相触发。
%hook AWEGrouponC2ContainerViewController

- (void)viewWillLayoutSubviews {
    if (!DKPerfIsEnabled()) {
        %orig;
        return;
    }
    uint64_t t0 = DKPerfNowNs();
    %orig;
    DKPerfRecordDiagMetric(DKPerfDiagGrouponC2Layout, DKPerfNowNs() - t0);
}

%end

static char kDKHangoutFrameKey;

static void DKExtendHangoutContent(UIView *root) {
    UITabBar *glass = DKGlassTabBarCurrent();
    if (!root) return;

    Class collectionClass = [UICollectionView class];
    NSMutableArray<UIView *> *pending = [NSMutableArray arrayWithObject:root];
    while (pending.count) {
        UIView *view = pending.lastObject;
        [pending removeLastObject];
        if ([view isKindOfClass:collectionClass]) {
            NSValue *stored = objc_getAssociatedObject(view, &kDKHangoutFrameKey);
            if (stored) {
                if (glass) return;
                objc_setAssociatedObject(view, &kDKHangoutFrameKey, nil,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (!CGRectEqualToRect(view.frame, stored.CGRectValue)) view.frame = stored.CGRectValue;
                return;
            }
            if (!glass) return;
            CGRect frame = view.frame;
            CGFloat rootHeight = CGRectGetHeight(root.bounds);
            CGFloat barHeight = CGRectGetHeight(glass.bounds);
            if (barHeight > 0.0 && fabs(CGRectGetMaxY(frame) - (rootHeight - barHeight)) <= 1.0) {
                objc_setAssociatedObject(view, &kDKHangoutFrameKey, [NSValue valueWithCGRect:frame],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                frame.size.height += barHeight;
                view.frame = frame;
            }
            return;
        }
        [pending addObjectsFromArray:view.subviews];
    }
}

%hook AWEDCFeedListViewController

- (void)viewWillLayoutSubviews {
    %orig;
    DKExtendHangoutContent([(UIViewController *)self viewIfLoaded]);
}

%end
