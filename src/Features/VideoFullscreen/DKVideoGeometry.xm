// DKVideoGeometry.xm — 全局唯一的 UIView setFrame: 拦截点与「视频全屏」开关注册处。

#import "DouyinHeaders.h"
#import "DKVideoFullscreen.h"
#import "DKDoubleColumnFeed.h"
#import "DKPlaybackOverlay.h"
#import "DKTabBarBackdrop.h"
#import "DKTabBarPageImmersion.h"
#import "DKGlassGuard.h"
#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import <math.h>
#import <mach-o/dyld.h>
#import <string.h>

// 达到该高宽比的竖屏视频才拉满整屏，避免横屏与低比例竖屏过裁。
static const CGFloat kDKFullscreenMinAspect = 1.70;
static const long long kDKAwemeTypeImage = 68;
// @3x 像素对齐容差。
static const CGFloat kDKGeometryTolerance = 0.5;
static void (*gRestoreHooks[4])(void);
static NSUInteger gRestoreCount = 0;

NSInteger DKVideoFullscreenModeValue(void) {
    static uint32_t sEpoch = UINT32_MAX;
    static NSInteger sMode = 0;
    uint32_t epoch = DKDefaultsEpoch();
    if (epoch != sEpoch) {
        NSNumber *stored = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyVideoFullscreenMode];
        if (stored) {
            sMode = MAX(0, MIN(stored.integerValue, 2));
        } else {
            sMode = DKPrefBool(DKKeyVideoFullscreen) ? 1 : 0;
        }
        sEpoch = epoch;
    }
    return sMode;
}

BOOL DKVideoFullscreenOn(void) {
    return DKVideoFullscreenModeValue() > 0;
}

static BOOL DKDYYYImageLoaded(void) {
    static int state = -1;
    if (state >= 0) return state == 1;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i);
        const char *leaf = name ? strrchr(name, '/') : NULL;
        leaf = leaf ? leaf + 1 : name;
        if (leaf && strcasestr(leaf, "DYYY")) {
            state = 1;
            return YES;
        }
    }
    state = 0;
    return NO;
}

BOOL DKVideoGeometryOwnedByDYYY(void) {
    if (!DKDYYYImageLoaded()) return NO;
    static uint32_t sEpoch = UINT32_MAX;
    static BOOL sOwned = NO;
    uint32_t epoch = DKDefaultsEpoch();
    if (epoch != sEpoch) {
        sOwned = [[NSUserDefaults standardUserDefaults] boolForKey:@"DYYYEnableFullScreen"];
        sEpoch = epoch;
    }
    return sOwned;
}


BOOL DKIsSearchDetailView(UIView *view) {
    if (!view) return NO;
    static Class detailCls;
    static Class searchCls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        detailCls = NSClassFromString(@"AWEAwemeDetailTableViewController");
        searchCls = NSClassFromString(@"AWESearchViewController");
    });
    if (!detailCls || !searchCls) return NO;
    BOOL inDetail = NO;
    for (UIView *ancestor = view; ancestor; ancestor = ancestor.superview) {
        if ([ancestor.nextResponder isKindOfClass:detailCls]) {
            inDetail = YES;
            break;
        }
    }
    if (!inDetail) return NO;
    for (UIResponder *responder = view.nextResponder; responder; responder = responder.nextResponder) {
        if (![responder isKindOfClass:UIViewController.class]) continue;
        UIViewController *controller = (UIViewController *)responder;
        for (UIViewController *entry in controller.navigationController.viewControllers) {
            if ([entry isKindOfClass:searchCls]) return YES;
        }
    }
    return NO;
}

BOOL DKVideoGeometryOn(void) {
    if (DKVideoGeometryOwnedByDYYY()) {
        return NO;
    }
    return DKVideoFullscreenOn();
}

BOOL DKCommentFreezeOn(void) {
    return DKGlassOSAvailable() && DKPrefBool(DKKeyCommentGlass);
}

void DKVideoFullscreenRegisterRestore(void (*restore)(void)) {
    if (!restore || gRestoreCount >= sizeof(gRestoreHooks) / sizeof(gRestoreHooks[0])) return;
    gRestoreHooks[gRestoreCount++] = restore;
}

#pragma mark - 类缓存

static Class DKMergeClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"AWEDPlayerViewController_Merge"); });
    return cls;
}

static Class DKPlayInteractionClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"AWEPlayInteractionViewController"); });
    return cls;
}

#pragma mark - 视频容器的钉位目标

// 仅对比例达标的竖屏视频拉满；其余保持容器自然满幅。
static BOOL DKMergeCanCoverScreen(AWEDPlayerViewController_Merge *merge) {
    if (![merge isKindOfClass:DKMergeClass()]) return NO;

    AWEAwemeModel *model = merge.model;
    if (model.awemeType == kDKAwemeTypeImage) return NO;
    if (merge.hasInlandscape) return NO;
    if ([merge respondsToSelector:@selector(isInLandscapeFeedStatus)]
        && [merge isInLandscapeFeedStatus]) {
        return NO;
    }

    AWEVideoModel *video = model.video;
    double width = video.width.doubleValue;
    double height = video.height.doubleValue;
    return width <= 0.0
        || height <= 0.0
        || (height / width) >= kDKFullscreenMinAspect;
}

// 视频容器目标 frame：全屏且比例达标时拉满 Cell 满高，其余情况钉在父视图自然满幅以抑制评论区缩窗。
// model 晚于 frame 绑定时由 DKVideoPageChrome.xm 的 willDisplay 补正。
CGRect DKVideoContainerTargetFrame(UIView *view) {
    if (!DKVideoGeometryOn() && !DKCommentFreezeOn()) return CGRectNull;

    // 仅作用于主窗口，排除画中画与横屏浮层窗口（入窗前 window 为 nil 的评论画中画另由
    // DKCommentFullBackdrop.xm 拦截）。
    UIWindow *window = view.window;
    if (window && window.windowLevel != UIWindowLevelNormal) return CGRectNull;

    UIView *parent = view.superview;
    CGFloat width = CGRectGetWidth(parent.bounds);
    CGFloat height = CGRectGetHeight(parent.bounds);
    if (width <= 0.0 || height <= 0.0) return CGRectNull;

    if (DKVideoFullscreenOn() && DKIsSearchDetailView(view)) {
        CGFloat screenHeight = [UIScreen mainScreen].bounds.size.height;
        if (screenHeight > height) height = screenHeight;
        return CGRectMake(0.0, 0.0, width, height);
    }

    NSInteger customBackdrop = [[NSUserDefaults standardUserDefaults] integerForKey:DKKeyCustomBackdropColorStyle];
    if ((DKVideoGeometryOn() || customBackdrop > 0)
        && DKMergeCanCoverScreen((AWEDPlayerViewController_Merge *)view.nextResponder)) {
        CGFloat full = DKFullCellHeight(view);
        if (full > height) height = full;
    }

    return CGRectMake(0.0, 0.0, width, height);
}

BOOL DKRectsClose(CGRect lhs, CGRect rhs) {
    return fabs(CGRectGetMinX(lhs) - CGRectGetMinX(rhs)) <= kDKGeometryTolerance
        && fabs(CGRectGetMinY(lhs) - CGRectGetMinY(rhs)) <= kDKGeometryTolerance
        && fabs(CGRectGetWidth(lhs) - CGRectGetWidth(rhs)) <= kDKGeometryTolerance
        && fabs(CGRectGetHeight(lhs) - CGRectGetHeight(rhs)) <= kDKGeometryTolerance;
}

// 统计拦下的非原点位移写入（评论区缩放平移）。
static NSUInteger gMoveWrites = 0;

NSString *DKVideoContainerMoveStats(void) {
    return [NSString stringWithFormat:@"挪动写入被拦=%lu", (unsigned long)gMoveWrites];
}

// 全局 setFrame: 热路径：仅做一次 nextResponder 与最多两次类型判断。
// 按写入方归属控制器分派：Merge 视频容器走钉位目标，PlayInteraction HUD 走 HUD 钉位。
// 在写入阶段直接修正而非布局后补正，避免出现可见跳动。
static CGRect DKAdjustFrame(UIView *view, CGRect frame) {
    UIResponder *owner = view.nextResponder;
    if (!owner) return CGRectNull;

    if ([owner isKindOfClass:DKMergeClass()]) {
        CGRect target = DKVideoContainerTargetFrame(view);
        if (CGRectIsNull(target) || DKRectsClose(frame, target)) return CGRectNull;
        if (fabs(CGRectGetMinX(frame)) > kDKGeometryTolerance
            || fabs(CGRectGetMinY(frame)) > kDKGeometryTolerance) {
            gMoveWrites++;
        }
        return target;
    }
    if ([owner isKindOfClass:DKPlayInteractionClass()]) {
        return DKFeedHUDAdjustFrame(view, frame);
    }
    return CGRectNull;
}

#pragma mark - 全局 UIView 钩子

%hook UIView

- (void)setFrame:(CGRect)frame {
    // 全局热路径：三开关的合成结果按 NSUserDefaults 变更纪元缓存（见 DKUtils）。
    // 未启用时每次调用只花一次整数比较，不再逐帧读 defaults。
    if (!DKHotVideoGeometryActive()) {
        %orig;
        return;
    }
    CGRect adjusted = DKAdjustFrame(self, frame);
    if (CGRectIsNull(adjusted)) {
        %orig;
        return;
    }
    %orig(adjusted);
}

%end

#pragma mark - 设置项注册

%ctor {
    DKSettingsRegister(DKKeyVideoFullscreenMode, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeChoice(
            DKKeyVideoFullscreenMode,
            @"视频全屏模式",
            @[ @"关闭全屏 (原版默认)", @"全屏模式 1：满屏填充 (画面无黑边)", @"全屏模式 2：原比例无损 (画面零裁切)" ]
        );
        return DKSettingsOnChange(item, ^{
            DKTabBarBackdropSetNeedsUpdate();
            DKTabBarPageImmersionSetNeedsUpdate();
            DKDoubleColumnImmersionSetNeedsUpdate();
            DKPlaybackOverlayRefresh();
            DKProgressUnderlineRefresh();
            if (DKVideoFullscreenOn()) return;
            for (NSUInteger i = 0; i < gRestoreCount; i++) gRestoreHooks[i]();
        });
    });
    DKSettingsRegister(DKKeyReadabilityTarget, ^AWESettingItemModel *{
        return DKMakeChoice(
            DKKeyReadabilityTarget,
            @"可读性增强对象",
            @[ @"仅视频描述文案", @"仅作者用户名(@)", @"全量增强(文案+用户名)" ]
        );
    });
    DKSettingsRegister(DKKeyVideoCaptionContrast, ^AWESettingItemModel *{
        return DKMakeChoice(
            DKKeyVideoCaptionContrast,
            @"文字对比度强度",
            @[ @"关闭", @"轻", @"标准", @"强" ]
        );
    });
    DKSettingsRegister(DKKeyMetalSharpeningEnabled, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyMetalSharpeningEnabled, @"Metal 画面边缘锐化", @"开启 GPU 边缘动态锐化，显著提升低清/压缩视频清晰度");
    });
    DKSettingsRegister(DKKeyMetalVibrantColorEnabled, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyMetalVibrantColorEnabled, @"Metal 画面色彩增强", @"开启智能画质对比度与饱和度调谐，让视频呈现 HDR 通透感");
    });
    DKSettingsRegister(DKKeyZenFeedUIEnabled, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyZenFeedUIEnabled, @"极简控件模式 (极简清爽 UI)", @"隐去视频播放界面冗余挂件与无用浮层，仅保留核心要素，大幅提升画质清爽度");
    });
    DKSettingsRegister(DKKeyKeepProgressInCleanMode, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyKeepProgressInCleanMode, @"清屏模式保留视频进度条", @"两指捏合切清屏或全屏放大时，保留底栏完整/可拖拽视频进度条，清爽看剧两不误");
    });
    DKSettingsRegister(DKKeyForceNativeAVPlayer, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyForceNativeAVPlayer, @"iOS 原生 AVPlayer 引擎", @"(实验性) 强切 Apple 原生 AVPlayer 解码，极低功耗，原生锁屏/画中画咬合");
    });
    DKSettingsRegister(DKKeyOptimizeRenderPipeline, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyOptimizeRenderPipeline, @"Metal 渲染管道极简优化", @"剥离 Metal 视口重叠的 22 层冗余渐变遮罩，大幅降低 GPU 混合渲染开销");
    });
}
