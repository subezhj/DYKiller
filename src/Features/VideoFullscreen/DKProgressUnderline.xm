// DKProgressUnderline.xm — 视频全屏开启时遮掉原生进度条底边背景，关闭时恢复原生绘制与显隐；同时提供隐藏视频进度条画面开关。

#import "DKVideoFullscreen.h"
#import "DouyinHeaders.h"
#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import "DKPlaybackOverlay.h"
#import "DKViewAdjust.h"
#import <objc/runtime.h>

static NSHashTable<AWEDProgressStateChangeContainer *> *gDKUnderlineStates;
static NSHashTable<AWEDProgressFeedContainer *> *gDKUnderlineFeeds;
static NSHashTable<UIView *> *gDKUnderlineViews;
static NSMapTable<UIView *, UIView *> *gDKPureUnderlines;

static UIView *DKPureProgressUnderline(UIView *container) {
    Class sliderClass = NSClassFromString(@"AWEFeedProgressSlider");
    Class coreClass = NSClassFromString(@"AWEDProgressCoreContainer");
    for (UIView *view in container.subviews) {
        if (![view isKindOfClass:sliderClass]) continue;
        AWEDProgressCoreContainer *core = (id)[(AWEFeedProgressSlider *)view progressSliderDelegate];
        if (![core isKindOfClass:coreClass] || ![core respondsToSelector:@selector(stateChangeContainer)]) continue;
        AWEDProgressStateChangeContainer *state = [core stateChangeContainer];
        if (![state respondsToSelector:@selector(progressSliderUnderView)]) continue;
        UIView *underline = [state progressSliderUnderView];
        if (underline.superview == container) return underline;
    }
    return nil;
}

void DKProgressUnderlineLayoutPureContainer(UIView *container) {
    UIView *previous = [gDKPureUnderlines objectForKey:container];
    UIView *underline = DKPlaybackOverlayIsPureControl(container) ? DKPureProgressUnderline(container) : nil;
    if (previous != underline) {
        DKAdjustClearBackground(previous, NO);
        if (underline) [gDKPureUnderlines setObject:underline forKey:container];
        else [gDKPureUnderlines removeObjectForKey:container];
    }
    DKAdjustClearBackground(underline, DKVideoFullscreenOn());
}

static char kDKProgressOpacityKey;

static BOOL DKHideVideoProgressOn(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    return [defaults objectForKey:DKKeyHideVideoProgress]
        ? [defaults boolForKey:DKKeyHideVideoProgress]
        : YES;
}

// 39.8 video 页新增的 200pt 播放进度层。只匹配该层内的滑块，避免误伤故事分段条。
static BOOL DKIsVideoProgressSlider(UIView *view) {
    for (UIView *ancestor = view.superview; ancestor; ancestor = ancestor.superview) {
        if ([ancestor isKindOfClass:NSClassFromString(@"AWEDPlayerProgressContainerView")]) {
            return YES;
        }
        if (ancestor == view.window) break;
    }
    return NO;
}

static void DKHideVideoProgressSlider(UIView *view) {
    if (!objc_getAssociatedObject(view, &kDKProgressOpacityKey)) {
        objc_setAssociatedObject(view, &kDKProgressOpacityKey, @(view.layer.opacity),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    view.layer.opacity = 0.0f;
}

static void DKRestoreVideoProgressSlider(UIView *view) {
    NSNumber *original = objc_getAssociatedObject(view, &kDKProgressOpacityKey);
    if (!original) return;
    view.layer.opacity = original.floatValue;
    objc_setAssociatedObject(view, &kDKProgressOpacityKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void DKProgressUnderlineRefresh(void) {
    for (AWEDProgressFeedContainer *feed in gDKUnderlineFeeds.allObjects) {
        [feed progressSliderUnderView];
    }
    for (UIView *view in gDKUnderlineViews.allObjects) {
        DKAdjustFade(view, DKVideoFullscreenOn() ? 0 : 1, CGSizeZero);
    }
    for (AWEDProgressStateChangeContainer *state in gDKUnderlineStates.allObjects) {
        [state updateProgressSliderUnderView];
    }
    for (UIView *container in gDKPureUnderlines.keyEnumerator.allObjects) {
        DKProgressUnderlineLayoutPureContainer(container);
    }
}

%group DKProgressUnderlineStateHooks
%hook AWEDProgressStateChangeContainer

- (void)updateProgressSliderUnderView {
    [gDKUnderlineStates addObject:self];
    %orig;
    if (DKVideoFullscreenOn()) [self progressSliderUnderView].hidden = YES;
}

%end
%end

%group DKProgressUnderlineFeedHooks
%hook AWEDProgressFeedContainer

- (UIView *)progressSliderUnderView {
    UIView *view = %orig;
    [gDKUnderlineFeeds addObject:self];
    if (view) {
        [gDKUnderlineViews addObject:view];
        // 背景创建后即遮掉绘制，原生后续改色和显隐仍可照常执行。
        DKAdjustFade(view, DKVideoFullscreenOn() ? 0 : 1, CGSizeZero);
    }
    return view;
}

%end
%end

%group DKHideVideoProgressHooks
%hook AWEFeedProgressSlider

- (void)layoutSubviews {
    %orig;
    if (DKHideVideoProgressOn() && DKIsVideoProgressSlider(self)) {
        DKHideVideoProgressSlider(self);
    } else {
        DKRestoreVideoProgressSlider(self);
    }
}

%end
%end

#pragma mark - 设置项注册

%ctor {
    gDKPureUnderlines = [NSMapTable weakToWeakObjectsMapTable];
    Class feed = NSClassFromString(@"AWEDProgressFeedContainer");
    if ([feed instancesRespondToSelector:@selector(progressSliderUnderView)]) {
        gDKUnderlineFeeds = [NSHashTable weakObjectsHashTable];
        gDKUnderlineViews = [NSHashTable weakObjectsHashTable];
        %init(DKProgressUnderlineFeedHooks);
    }
    Class state = NSClassFromString(@"AWEDProgressStateChangeContainer");
    if ([state instancesRespondToSelector:@selector(updateProgressSliderUnderView)]
        && [state instancesRespondToSelector:@selector(progressSliderUnderView)]) {
        gDKUnderlineStates = [NSHashTable weakObjectsHashTable];
        %init(DKProgressUnderlineStateHooks);
    }
    %init(DKHideVideoProgressHooks);

    DKSettingsRegister(DKKeyHideVideoProgress, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeSwitch(
            DKKeyHideVideoProgress,
            @"隐藏视频进度条",
            @"隐藏进度条画面但保留原触摸热区，可继续拖动调节视频进度"
        );
        if (![NSUserDefaults.standardUserDefaults objectForKey:DKKeyHideVideoProgress]) {
            item.isSwitchOn = YES;
        }
        return item;
    });
}
