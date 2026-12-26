#import "DouyinHeaders.h"
#import "DKInteractionIconRules.h"
#import "DKKeys.h"
#import "DKVisibility.h"
#import "DKElementRowHiding.h"
#import "DKPlaybackClean.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import <objc/runtime.h>

@class AWELeftSideBarModel;
@protocol DKExtSidebarModule
- (NSString *)moduleID;
@end

%group DKExtSidebar
%hook AWELeftSideBarModel
- (NSArray *)moduleModels {
    NSArray *models = %orig;
    BOOL apps = DKPrefBool(DKKeyExtHideSidebarApps);
    BOOL users = DKPrefBool(DKKeyExtHideSidebarUsers);
    if ((!apps && !users) || ![models isKindOfClass:NSArray.class]) return models;
    NSMutableArray *out = nil;
    NSUInteger i = 0;
    for (id model in models) {
        NSString *name = [model respondsToSelector:@selector(moduleID)] ? [(id<DKExtSidebarModule>)model moduleID] : nil;
        if ([name isKindOfClass:NSString.class] &&
            ((apps && [name isEqualToString:@"recently_apps_module"]) ||
             (users && [name isEqualToString:@"recently_users_module"]))) {
            if (!out) out = [[models subarrayWithRange:NSMakeRange(0,i)] mutableCopy];
        } else [out addObject:model];
        i++;
    }
    if (!out) return models;
    return [models isKindOfClass:NSMutableArray.class] ? out : [out copy];
}
%end
%end

// Restore only views that this module actually hid.
static char kHiddenByExt;
static void DKHideOwned(UIView *view, BOOL hide) {
    if (!view) return;
    if (hide && !view.hidden) {
        objc_setAssociatedObject(view, &kHiddenByExt, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.hidden = YES;
    } else if (!hide && objc_getAssociatedObject(view, &kHiddenByExt)) {
        objc_setAssociatedObject(view, &kHiddenByExt, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.hidden = NO;
    }
}

static BOOL DKFavoriteMarker(NSString *value) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSString *s = value.lowercaseString;
    return [s containsString:@"收藏"] || [s containsString:@"favorite"] ||
           ([s containsString:@"collect"] && ![s containsString:@"collectionview"] &&
            ![s containsString:@"collection_view"]);
}

static NSString *DKButtonKey(AWEFeedVideoButton *button, NSString **countKey) {
    NSString *whole = nil, *count = nil;
    switch (DKInteractionIconSlotForName(button.imageNameString)) {
        case DKInteractionIconLikeBefore: case DKInteractionIconLikeAfter:
            whole = DKKeyExtHideLikeButton; count = DKKeyExtHideLikeCount; break;
        case DKInteractionIconComment:
            whole = DKKeyExtHideCommentButton; count = DKKeyExtHideCommentCount; break;
        case DKInteractionIconFavoriteBefore: case DKInteractionIconFavoriteAfter:
            whole = DKKeyExtHideFavoriteButton; count = DKKeyExtHideFavoriteCount; break;
        case DKInteractionIconShare:
            whole = DKKeyExtHideShareButton; count = DKKeyExtHideShareCount; break;
        default: {
            NSString *title = button.accessibilityLabel;
            if ([title isEqualToString:@"点赞"]) { whole = DKKeyExtHideLikeButton; count = DKKeyExtHideLikeCount; }
            if ([title isEqualToString:@"评论"]) { whole = DKKeyExtHideCommentButton; count = DKKeyExtHideCommentCount; }
            if (!whole && (DKFavoriteMarker(title) || DKFavoriteMarker(button.accessibilityIdentifier) || DKFavoriteMarker(button.imageNameString))) { whole = DKKeyExtHideFavoriteButton; count = DKKeyExtHideFavoriteCount; }
            if ([title isEqualToString:@"分享"]) { whole = DKKeyExtHideShareButton; count = DKKeyExtHideShareCount; }
        }
    }
    if (countKey) *countKey = count;
    return whole;
}

BOOL DKExtButtonRemovalEnabled(void) {
    return DKPrefBool(DKKeyExtHideFavoriteButton) || DKPrefBool(DKKeyExtHideCommentButton) ||
           DKPrefBool(DKKeyExtHideLikeButton) || DKPrefBool(DKKeyExtHideShareButton);
}

// Only collapse a dedicated row. Mixed rows keep their other controls.
static BOOL DKFindSingleButton(UIView *view, AWEFeedVideoButton *__strong *found) {
    if ([view isKindOfClass:%c(AWEFeedVideoButton)]) {
        if (*found) return NO;
        *found = (AWEFeedVideoButton *)view;
        return YES;
    }
    if ([view isKindOfClass:%c(AWEPlayInteractionUserProfileContainerView)] ||
        [view isKindOfClass:%c(AWEMusicCoverButton)]) return NO;
    for (UIView *child in view.subviews)
        if (!DKFindSingleButton(child, found)) return NO;
    return YES;
}

static char kKeepNativeSpacing;
BOOL DKExtRemoveButtonRow(UIView *row) {
    if (objc_getAssociatedObject(row.superview, &kKeepNativeSpacing)) return NO;
    AWEFeedVideoButton *button = nil;
    if (![row isKindOfClass:%c(AWEBaseElementView)] || !DKFindSingleButton(row, &button) || !button) return NO;
    NSString *key = DKButtonKey(button, NULL);
    return key && DKPrefBool(key);
}

static NSHashTable<AWEFeedVideoButton *> *visibleButtons;
static void DKApplyVisibility(AWEFeedVideoButton *button) {
    NSString *count = nil;
    NSString *whole = DKButtonKey(button, &count);
    BOOL hide = whole && DKPrefBool(whole), digits = count && DKPrefBool(count);
    if (hide || digits) {
        UIView *stack = button.superview;
        while (stack && ![stack isKindOfClass:%c(AWEElementStackView)]) stack = stack.superview;
        if (!stack || !DKPlayInteractionControllerForView(button)) hide = digits = NO;
    }
    BOOL wasHidden = objc_getAssociatedObject(button, &kHiddenByExt) != nil;
    DKHideOwned(button, hide);
    if (wasHidden != (objc_getAssociatedObject(button, &kHiddenByExt) != nil)) {
        UIView *stack = button.superview;
        while (stack && ![stack isKindOfClass:%c(AWEElementStackView)]) stack = stack.superview;
        [stack setNeedsLayout];
    }
    UILabel *label = [button respondsToSelector:@selector(label)] ? button.label : nil;
    if (![label isKindOfClass:UILabel.class] && [button respondsToSelector:@selector(buttonLabel)])
        label = button.buttonLabel;
    if ([label isKindOfClass:UILabel.class]) DKHideOwned(label, digits);
    else for (UIView *v in button.subviews)
        if ([v isKindOfClass:UILabel.class]) DKHideOwned(v, digits);
}

// A reused row can change its button without a button layout pass. Reconcile
// the children even when their parent was collapsed on the previous video.
static UIView *DKVisibleButtonRow(UIView *button, UIView *stack) {
    for (UIView *v = button; v && v != stack; v = v.superview) {
        if (v.hidden || v.alpha <= 0.01) return nil;
        if (v.superview == stack) return v;
    }
    return nil;
}

void DKExtCheckButtonLayout(UIStackView *stack, NSArray<UIView *> *buttons) {
    if (!DKExtButtonRemovalEnabled()) return;
    for (UIView *button in buttons) DKApplyVisibility((AWEFeedVideoButton *)button);
    if (!stack.window || objc_getAssociatedObject(stack, &kKeepNativeSpacing)) return;
    for (NSUInteger i = 0; i < buttons.count; i++) {
        UIView *a = buttons[i], *row = DKVisibleButtonRow(a, stack);
        if (!row) continue;
        CGRect first = [a convertRect:a.bounds toView:stack];
        if (CGRectIsEmpty(first)) continue;
        for (NSUInteger j = 0; j < i; j++) {
            UIView *b = buttons[j], *other = DKVisibleButtonRow(b, stack);
            if (!other || other == row) continue;
            CGRect second = [b convertRect:b.bounds toView:stack];
            CGRect overlap = CGRectIntersection(first, second);
            if (CGRectIsEmpty(overlap) ||
                overlap.size.height <= MIN(first.size.height, second.size.height) * 0.5 ||
                overlap.size.width <= MIN(first.size.width, second.size.width) * 0.5) continue;

            // One-way fallback per stack. Never change constraints mid-layout
            // or retry compaction on every reuse of the same stack.
            objc_setAssociatedObject(stack, &kKeepNativeSpacing, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            __weak UIStackView *weakStack = stack;
            dispatch_async(dispatch_get_main_queue(), ^{
                UIStackView *current = weakStack;
                for (UIView *entry in current.arrangedSubviews) DKElementRowSync(entry);
                [current setNeedsLayout];
            });
            return;
        }
    }
}

%hook AWEFeedVideoButton
- (void)layoutSubviews { %orig; DKApplyVisibility(self); }
- (void)didMoveToWindow {
    %orig;
    if (self.window) {
        if (!visibleButtons) visibleButtons = [NSHashTable weakObjectsHashTable];
        [visibleButtons addObject:self];
    } else [visibleButtons removeObject:self];
    DKApplyVisibility(self);
}
- (void)setImageNameString:(NSString *)name { %orig; DKApplyVisibility(self); }
%end

static AWESettingItemModel *DKVisibilitySwitch(NSString *key, NSString *title, NSString *detail) {
    return DKSettingsOnChange(DKMakeSwitch(key, title, detail), ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            for (AWEFeedVideoButton *button in visibleButtons.allObjects) DKApplyVisibility(button);
            DKPlaybackCleanRefresh();
        });
    });
}

%ctor {
    %init;
    if ([NSClassFromString(@"AWELeftSideBarModel") instancesRespondToSelector:@selector(moduleModels)]) {
        %init(DKExtSidebar);
    }
    DKSettingsRegister(DKKeyExtHideLikeButton, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideLikeButton, @"隐藏点赞按钮", @"隐藏右侧按钮并禁用该点击入口，保留其他手势。");
    });
    DKSettingsRegister(DKKeyExtHideLikeCount, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideLikeCount, @"隐藏点赞数", @"保留图标与点击操作，切换视频后生效。");
    });
    DKSettingsRegister(DKKeyExtHideCommentButton, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideCommentButton, @"隐藏评论按钮", @"隐藏右侧按钮并禁用该点击入口，保留其他手势。");
    });
    DKSettingsRegister(DKKeyExtHideCommentCount, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideCommentCount, @"隐藏评论数", @"保留图标与点击操作，切换视频后生效。");
    });
    DKSettingsRegister(DKKeyExtHideFavoriteButton, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideFavoriteButton, @"隐藏收藏按钮", @"隐藏右侧按钮并禁用该点击入口，保留其他手势。");
    });
    DKSettingsRegister(DKKeyExtHideFavoriteCount, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideFavoriteCount, @"隐藏收藏数", @"保留图标与点击操作，切换视频后生效。");
    });
    DKSettingsRegister(DKKeyExtHideShareButton, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideShareButton, @"隐藏分享按钮", @"隐藏右侧按钮并禁用该点击入口，保留其他手势。");
    });
    DKSettingsRegister(DKKeyExtHideShareCount, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideShareCount, @"隐藏分享数", @"保留图标与点击操作，切换视频后生效。");
    });
    DKSettingsRegister(DKKeyExtHideSidebarApps, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideSidebarApps, @"隐藏常用小程序", @"重新打开侧边栏生效，不删除使用记录。");
    });
    DKSettingsRegister(DKKeyExtHideSidebarUsers, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideSidebarUsers, @"隐藏常访问的人", @"重新打开侧边栏生效，不删除使用记录。");
    });
}
