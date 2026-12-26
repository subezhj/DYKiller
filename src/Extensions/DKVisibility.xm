#import "DouyinHeaders.h"
#import "DKInteractionIconRules.h"
#import "DKKeys.h"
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

static void DKApplyVisibility(AWEFeedVideoButton *button) {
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
            if ([title isEqualToString:@"收藏"]) { whole = DKKeyExtHideFavoriteButton; count = DKKeyExtHideFavoriteCount; }
            if ([title isEqualToString:@"分享"]) { whole = DKKeyExtHideShareButton; count = DKKeyExtHideShareCount; }
        }
    }
    BOOL hide = whole && DKPrefBool(whole), digits = count && DKPrefBool(count);
    if (hide || digits) {
        UIView *stack = button.superview;
        while (stack && ![stack isKindOfClass:%c(AWEElementStackView)]) stack = stack.superview;
        if (!stack || !DKPlayInteractionControllerForView(button)) hide = digits = NO;
    }
    DKHideOwned(button, hide);
    UILabel *label = [button respondsToSelector:@selector(label)] ? button.label : nil;
    if (![label isKindOfClass:UILabel.class] && [button respondsToSelector:@selector(buttonLabel)])
        label = button.buttonLabel;
    if ([label isKindOfClass:UILabel.class]) DKHideOwned(label, digits);
    else for (UIView *v in button.subviews)
        if ([v isKindOfClass:UILabel.class]) DKHideOwned(v, digits);
}

%hook AWEFeedVideoButton
- (void)layoutSubviews { %orig; DKApplyVisibility(self); }
- (void)didMoveToWindow { %orig; DKApplyVisibility(self); }
- (void)setImageNameString:(NSString *)name { %orig; DKApplyVisibility(self); }
%end

%ctor {
    %init;
    if ([NSClassFromString(@"AWELeftSideBarModel") instancesRespondToSelector:@selector(moduleModels)]) {
        %init(DKExtSidebar);
    }
    DKSettingsRegister(DKKeyExtHideLikeButton, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideLikeButton, @"隐藏点赞按钮", @"隐藏右侧按钮并禁用该点击入口，保留其他手势。");
    });
    DKSettingsRegister(DKKeyExtHideLikeCount, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideLikeCount, @"隐藏点赞数", @"保留图标与点击操作，切换视频后生效。");
    });
    DKSettingsRegister(DKKeyExtHideCommentButton, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideCommentButton, @"隐藏评论按钮", @"隐藏右侧按钮并禁用该点击入口，保留其他手势。");
    });
    DKSettingsRegister(DKKeyExtHideCommentCount, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideCommentCount, @"隐藏评论数", @"保留图标与点击操作，切换视频后生效。");
    });
    DKSettingsRegister(DKKeyExtHideFavoriteButton, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideFavoriteButton, @"隐藏收藏按钮", @"隐藏右侧按钮并禁用该点击入口，保留其他手势。");
    });
    DKSettingsRegister(DKKeyExtHideFavoriteCount, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideFavoriteCount, @"隐藏收藏数", @"保留图标与点击操作，切换视频后生效。");
    });
    DKSettingsRegister(DKKeyExtHideShareButton, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideShareButton, @"隐藏分享按钮", @"隐藏右侧按钮并禁用该点击入口，保留其他手势。");
    });
    DKSettingsRegister(DKKeyExtHideShareCount, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideShareCount, @"隐藏分享数", @"保留图标与点击操作，切换视频后生效。");
    });
    DKSettingsRegister(DKKeyExtHideSidebarApps, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideSidebarApps, @"隐藏常用小程序", @"重新打开侧边栏生效，不删除使用记录。");
    });
    DKSettingsRegister(DKKeyExtHideSidebarUsers, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideSidebarUsers, @"隐藏常访问的人", @"重新打开侧边栏生效，不删除使用记录。");
    });
}
