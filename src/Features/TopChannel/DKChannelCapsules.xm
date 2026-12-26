#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import "DKViewAdjust.h"

// 两个频道的提示浮在视频上。整块遮掉可覆盖换文案、头像和计数动画，保留点击。
static NSHashTable<UIView *> *nearbyCapsules;
static NSHashTable<UIView *> *followingCapsules;

static void DKTrackChannelCapsule(UIView *view, NSHashTable<UIView *> *views, NSString *key) {
    if (view.window) {
        [views addObject:view];
        DKAdjustFade(view, DKPrefBool(key) ? 0 : 1, CGSizeZero);
    } else {
        [views removeObject:view];
        DKAdjustFade(view, 1, CGSizeZero);
    }
}

%hook AWENearbySkyLightCapsuleView

- (void)didMoveToWindow {
    %orig;
    DKTrackChannelCapsule((UIView *)self, nearbyCapsules, DKKeyHideNearbyCapsule);
}

%end

%hook AWEConcernSkylightCapsuleView

- (void)didMoveToWindow {
    %orig;
    DKTrackChannelCapsule((UIView *)self, followingCapsules, DKKeyHideFollowingCapsule);
}

%end

static AWESettingItemModel *DKChannelCapsuleSwitch(NSString *key, NSString *title, NSHashTable<UIView *> *views) {
    AWESettingItemModel *item = DKMakeSwitch(key, title, @"隐藏频道下方的提示胶囊，仍可点击原位置展开");
    return DKSettingsOnChange(item, ^{
        CGFloat factor = DKPrefBool(key) ? 0 : 1;
        for (UIView *view in views.allObjects) DKAdjustFade(view, factor, CGSizeZero);
    });
}

%ctor {
    nearbyCapsules = [NSHashTable weakObjectsHashTable];
    followingCapsules = [NSHashTable weakObjectsHashTable];
    DKSettingsRegister(DKKeyHideNearbyCapsule, ^AWESettingItemModel *{
        return DKChannelCapsuleSwitch(DKKeyHideNearbyCapsule, @"隐藏同城发现提示", nearbyCapsules);
    });
    DKSettingsRegister(DKKeyHideFollowingCapsule, ^AWESettingItemModel *{
        return DKChannelCapsuleSwitch(DKKeyHideFollowingCapsule, @"隐藏关注页直播数量提示", followingCapsules);
    });
}
