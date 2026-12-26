#import "DouyinHeaders.h"
#import "DKCoolerPerfProfiler.h"
#import "DKInteractionAppearance.h"
#import "DKInteractionIconRules.h"
#import "DKKeys.h"
#import "DKVisibility.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import <objc/message.h>
#import <objc/runtime.h>

@class AWELeftSideBarModel;
@protocol DKExtSidebarModule
- (NSString *)moduleID;
@end

#pragma mark - 左侧边栏过滤

%group DKExtSidebar
%hook AWELeftSideBarModel
- (NSArray *)moduleModels {
    NSArray *models = %orig;
    DKPerfRecordDiagMetric(DKPerfDiagSidebarModels, 0);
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
            if (!out) out = [[models subarrayWithRange:NSMakeRange(0, i)] mutableCopy];
        } else {
            [out addObject:model];
        }
        i++;
    }
    if (!out) return models;
    return [models isKindOfClass:NSMutableArray.class] ? out : [out copy];
}
%end
%end

#pragma mark - 互动按钮与数字显隐（单属主 + 零高度约束收拢，绝不改写 AWEBaseElementView.hidden）

typedef NS_ENUM(NSInteger, DKExtButtonSlot) {
    DKExtSlotNone = -1,
    DKExtSlotLike = 0,
    DKExtSlotComment = 1,
    DKExtSlotFavorite = 2,
    DKExtSlotShare = 3,
};

typedef struct {
    BOOL hideBtn[4];
    BOOL hideCount[4];
    BOOL anyBtn;
    BOOL anyCount;
    BOOL any;
} DKExtVisConfig;

static DKExtVisConfig DKExtCurrentConfig(void) {
    static uint32_t sEpoch = UINT32_MAX;
    static DKExtVisConfig sCfg;
    uint32_t epoch = DKDefaultsEpoch();
    if (epoch != sEpoch) {
        sCfg.hideBtn[DKExtSlotLike] = DKPrefBool(DKKeyExtHideLikeButton);
        sCfg.hideBtn[DKExtSlotComment] = DKPrefBool(DKKeyExtHideCommentButton);
        sCfg.hideBtn[DKExtSlotFavorite] = DKPrefBool(DKKeyExtHideFavoriteButton);
        sCfg.hideBtn[DKExtSlotShare] = DKPrefBool(DKKeyExtHideShareButton);

        sCfg.hideCount[DKExtSlotLike] = DKPrefBool(DKKeyExtHideLikeCount);
        sCfg.hideCount[DKExtSlotComment] = DKPrefBool(DKKeyExtHideCommentCount);
        sCfg.hideCount[DKExtSlotFavorite] = DKPrefBool(DKKeyExtHideFavoriteCount);
        sCfg.hideCount[DKExtSlotShare] = DKPrefBool(DKKeyExtHideShareCount);

        sCfg.anyBtn = sCfg.hideBtn[0] || sCfg.hideBtn[1] || sCfg.hideBtn[2] || sCfg.hideBtn[3];
        sCfg.anyCount = sCfg.hideCount[0] || sCfg.hideCount[1] || sCfg.hideCount[2] || sCfg.hideCount[3];
        sCfg.any = sCfg.anyBtn || sCfg.anyCount;
        sEpoch = epoch;
    }
    return sCfg;
}

static BOOL gDKExtHasActiveState = NO;
static NSHashTable<AWEFeedVideoButton *> *gDKExtManagedButtons;
static NSHashTable<UIView *> *gDKExtCollapsedRows;

static Class DKExtStackClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"AWEElementStackView"); });
    return cls;
}

static Class DKExtBaseRowClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"AWEBaseElementView"); });
    return cls;
}

static Class DKExtButtonClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"AWEFeedVideoButton"); });
    return cls;
}

static Class DKExtAvatarClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"AWEPlayInteractionUserProfileContainerView"); });
    return cls;
}

static Class DKExtMusicCoverClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"AWEMusicCoverButton"); });
    return cls;
}

static Class DKExtMuteClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"AFDCancelMuteAwemeView"); });
    return cls;
}

#pragma mark - 按钮与行状态对象

@interface DKExtButtonState : NSObject
@property (nonatomic) BOOL hidingButton;
@property (nonatomic) BOOL hidingDigits;
@property (nonatomic) BOOL hostHidden;
@property (nonatomic) BOOL hostUserInteractionEnabled;
@property (nonatomic) BOOL hostA11yHidden;
@property (nonatomic) BOOL internalWrite;
@property (nonatomic, weak) UIView *collapsedRow;
@end

@implementation DKExtButtonState
@end

@interface DKExtRowCollapseState : NSObject
@property (nonatomic) BOOL collapsed;
@property (nonatomic) BOOL savedClipsToBounds;
@property (nonatomic) BOOL savedUserInteractionEnabled;
@property (nonatomic, strong) NSLayoutConstraint *zeroHeightConstraint;
@property (nonatomic, strong) NSMutableArray<NSLayoutConstraint *> *deactivatedConstraints;
@end

@implementation DKExtRowCollapseState
@end

static char kDKExtButtonStateKey;
static char kDKExtRowCollapseKey;
static char kDKExtOwnedHiddenKey;
static NSString *const kDKExtCollapseConstraintID = @"DKExtCollapseHeight";

static void DKHideOwnedSubview(UIView *view, BOOL hide) {
    if (!view) return;
    NSNumber *orig = objc_getAssociatedObject(view, &kDKExtOwnedHiddenKey);
    if (hide) {
        if (!orig) {
            objc_setAssociatedObject(view, &kDKExtOwnedHiddenKey, @(view.hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (!view.hidden) view.hidden = YES;
    } else if (orig) {
        view.hidden = orig.boolValue;
        objc_setAssociatedObject(view, &kDKExtOwnedHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

#pragma mark - 槽位识别（图标名 -> 元素类名 -> 无障碍文案）

static BOOL DKFavoriteMarker(NSString *value) {
    if (![value isKindOfClass:NSString.class] || value.length == 0) return NO;
    NSString *s = value.lowercaseString;
    return [s containsString:@"收藏"] || [s containsString:@"favorite"] ||
           ([s containsString:@"collect"] && ![s containsString:@"collectionview"] &&
            ![s containsString:@"collection_view"]);
}

static NSString *DKExtRowElementClassName(UIView *row) {
    if (!row) return nil;
    static SEL sel;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sel = NSSelectorFromString(@"elementClassName"); });
    if (![row respondsToSelector:sel]) return nil;
    id val = ((id (*)(id, SEL))objc_msgSend)(row, sel);
    return [val isKindOfClass:NSString.class] ? (NSString *)val : nil;
}

static DKExtButtonSlot DKExtSlotFromElementClassName(NSString *clsName) {
    if (clsName.length == 0) return DKExtSlotNone;
    NSString *lower = clsName.lowercaseString;
    if ([lower containsString:@"comment"]) return DKExtSlotComment;
    if ([lower containsString:@"collection"] || [lower containsString:@"favorite"] || [lower containsString:@"collect"]) {
        return DKExtSlotFavorite;
    }
    if ([lower containsString:@"share"]) return DKExtSlotShare;
    if ([lower containsString:@"digg"] || ([lower containsString:@"like"] && ![lower containsString:@"dislike"])) {
        return DKExtSlotLike;
    }
    return DKExtSlotNone;
}

static DKExtButtonSlot DKExtIdentifyButton(AWEFeedVideoButton *button, UIView *row) {
    switch (DKInteractionIconSlotForName(button.imageNameString)) {
        case DKInteractionIconLikeBefore:
        case DKInteractionIconLikeAfter:
            return DKExtSlotLike;
        case DKInteractionIconComment:
            return DKExtSlotComment;
        case DKInteractionIconFavoriteBefore:
        case DKInteractionIconFavoriteAfter:
            return DKExtSlotFavorite;
        case DKInteractionIconShare:
            return DKExtSlotShare;
        default:
            break;
    }

    DKExtButtonSlot byRow = DKExtSlotFromElementClassName(DKExtRowElementClassName(row));
    if (byRow != DKExtSlotNone) return byRow;

    NSString *title = button.accessibilityLabel;
    if ([title isKindOfClass:NSString.class] && title.length > 0) {
        if ([title containsString:@"点赞"] || [title isEqualToString:@"赞"] || [title containsString:@"取消赞"]) {
            return DKExtSlotLike;
        }
        if ([title containsString:@"评论"]) return DKExtSlotComment;
        if (DKFavoriteMarker(title)) return DKExtSlotFavorite;
        if ([title containsString:@"分享"]) return DKExtSlotShare;
    }
    if (DKFavoriteMarker(button.accessibilityIdentifier) || DKFavoriteMarker(button.imageNameString)) {
        return DKExtSlotFavorite;
    }
    return DKExtSlotNone;
}

#pragma mark - 独立行判定与零高度约束收拢

static BOOL DKExtSubtreeHasOnlyButton(UIView *view, AWEFeedVideoButton *target, Class btnCls, Class avatarCls, Class musicCls, Class muteCls) {
    if (view == target) return YES;
    if ((btnCls && [view isKindOfClass:btnCls]) ||
        (avatarCls && [view isKindOfClass:avatarCls]) ||
        (musicCls && [view isKindOfClass:musicCls]) ||
        (muteCls && [view isKindOfClass:muteCls])) {
        return NO;
    }
    for (UIView *child in view.subviews) {
        if (!DKExtSubtreeHasOnlyButton(child, target, btnCls, avatarCls, musicCls, muteCls)) return NO;
    }
    return YES;
}

static UIView *DKExtFindRowAndStack(UIView *button, UIStackView *__strong *outStack) {
    Class stackCls = DKExtStackClass();
    Class rowCls = DKExtBaseRowClass();
    UIView *row = nil;
    UIView *cursor = button.superview;
    while (cursor) {
        if (rowCls && [cursor isKindOfClass:rowCls]) row = cursor;
        if (stackCls && [cursor isKindOfClass:stackCls]) {
            if (outStack) *outStack = (UIStackView *)cursor;
            return (row && row.superview == cursor) ? row : nil;
        }
        cursor = cursor.superview;
    }
    if (outStack) *outStack = nil;
    return nil;
}

static BOOL DKExtIsVerticalAttr(NSLayoutAttribute attr) {
    return attr == NSLayoutAttributeTop
        || attr == NSLayoutAttributeBottom
        || attr == NSLayoutAttributeHeight
        || attr == NSLayoutAttributeCenterY
        || attr == NSLayoutAttributeFirstBaseline
        || attr == NSLayoutAttributeLastBaseline
        || attr == NSLayoutAttributeTopMargin
        || attr == NSLayoutAttributeBottomMargin
        || attr == NSLayoutAttributeCenterYWithinMargins;
}

static BOOL DKExtItemStillInRow(id item, UIView *row) {
    if (!item) return YES;
    if ([item isKindOfClass:UIView.class]) return item == row || [(UIView *)item isDescendantOfView:row];
    if ([item isKindOfClass:UILayoutGuide.class]) {
        UIView *owner = ((UILayoutGuide *)item).owningView;
        return owner && (owner == row || [owner isDescendantOfView:row]);
    }
    return NO;
}

static void DKExtSetRowCollapsed(UIView *row, BOOL collapse, UIStackView *stack) {
    if (!row) return;
    DKExtRowCollapseState *state = objc_getAssociatedObject(row, &kDKExtRowCollapseKey);

    if (!collapse) {
        if (!state || !state.collapsed) return;
        state.zeroHeightConstraint.active = NO;
        for (NSLayoutConstraint *c in state.deactivatedConstraints) {
            if (DKExtItemStillInRow(c.firstItem, row) && DKExtItemStillInRow(c.secondItem, row)) {
                c.active = YES;
            }
        }
        [state.deactivatedConstraints removeAllObjects];
        row.clipsToBounds = state.savedClipsToBounds;
        row.userInteractionEnabled = state.savedUserInteractionEnabled;
        state.collapsed = NO;
        objc_setAssociatedObject(row, &kDKExtRowCollapseKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [gDKExtCollapsedRows removeObject:row];
        [row setNeedsUpdateConstraints];
        [stack setNeedsLayout];
        return;
    }

    if (!state) {
        state = [DKExtRowCollapseState new];
        state.deactivatedConstraints = [NSMutableArray array];
        objc_setAssociatedObject(row, &kDKExtRowCollapseKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    BOOL changed = NO;
    // 停用行内与子按钮之间的纵向约束（不碰 UIStackView 的 UISV-* 约束，不修改 row.hidden）。
    NSArray<NSLayoutConstraint *> *constraints = [row.constraints copy];
    for (NSLayoutConstraint *c in constraints) {
        if (!c.active || c == state.zeroHeightConstraint) continue;
        if ([c.identifier isEqualToString:kDKExtCollapseConstraintID] ||
            [c.identifier hasPrefix:@"UISV-"]) continue;
        if ([NSStringFromClass(c.class) isEqualToString:@"NSContentSizeLayoutConstraint"]) continue;
        if (DKExtIsVerticalAttr(c.firstAttribute) || DKExtIsVerticalAttr(c.secondAttribute)) {
            c.active = NO;
            if (![state.deactivatedConstraints containsObject:c]) {
                [state.deactivatedConstraints addObject:c];
            }
            changed = YES;
        }
    }

    if (!state.collapsed) {
        state.savedClipsToBounds = row.clipsToBounds;
        state.savedUserInteractionEnabled = row.userInteractionEnabled;
        state.collapsed = YES;
        if (!state.zeroHeightConstraint) {
            NSLayoutConstraint *zero = [row.heightAnchor constraintEqualToConstant:0.0];
            zero.priority = UILayoutPriorityRequired - 1;
            zero.identifier = kDKExtCollapseConstraintID;
            state.zeroHeightConstraint = zero;
        }
        state.zeroHeightConstraint.active = YES;
        if (!gDKExtCollapsedRows) gDKExtCollapsedRows = [NSHashTable weakObjectsHashTable];
        [gDKExtCollapsedRows addObject:row];
        gDKExtHasActiveState = YES;
        changed = YES;
    } else if (!state.zeroHeightConstraint.active) {
        state.zeroHeightConstraint.active = YES;
        changed = YES;
    }

    if (!row.clipsToBounds) row.clipsToBounds = YES;
    if (row.userInteractionEnabled) row.userInteractionEnabled = NO;

    if (changed) {
        [row setNeedsUpdateConstraints];
        [stack setNeedsLayout];
    }
}

#pragma mark - 按钮与数字同步

static void DKExtSyncDigits(AWEFeedVideoButton *button, BOOL hideDigits) {
    UILabel *label = [button respondsToSelector:@selector(label)] ? button.label : nil;
    if (![label isKindOfClass:UILabel.class] && [button respondsToSelector:@selector(buttonLabel)]) {
        label = button.buttonLabel;
    }
    if ([label isKindOfClass:UILabel.class]) {
        DKHideOwnedSubview(label, hideDigits);
    } else {
        for (UIView *v in button.subviews) {
            if ([v isKindOfClass:UILabel.class]) DKHideOwnedSubview(v, hideDigits);
        }
    }
    static SEL scrollLabelSel;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ scrollLabelSel = NSSelectorFromString(@"scrollLabelView"); });
    if ([button respondsToSelector:scrollLabelSel]) {
        UIView *scrollLabel = ((id (*)(id, SEL))objc_msgSend)(button, scrollLabelSel);
        if ([scrollLabel isKindOfClass:UIView.class]) DKHideOwnedSubview(scrollLabel, hideDigits);
    }
}

static void DKExtSyncLottie(AWEFeedVideoButton *button, BOOL hide) {
    static SEL lottieSel;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lottieSel = NSSelectorFromString(@"lottieView"); });
    if (![button respondsToSelector:lottieSel]) return;
    UIView *lottie = ((id (*)(id, SEL))objc_msgSend)(button, lottieSel);
    if ([lottie isKindOfClass:UIView.class]) DKHideOwnedSubview(lottie, hide);
}

static void DKExtApplyButton(AWEFeedVideoButton *button, UIStackView *knownStack, DKExtVisConfig cfg) {
    if (!button) return;
    DKExtButtonState *state = objc_getAssociatedObject(button, &kDKExtButtonStateKey);
    if (!cfg.any && !state) return;

    UIStackView *stack = knownStack;
    UIView *row = DKExtFindRowAndStack(button, knownStack ? NULL : &stack);
    BOOL inInteraction = stack != nil && DKPlayInteractionControllerForView(stack) != nil;

    DKExtButtonSlot slot = inInteraction ? DKExtIdentifyButton(button, row) : DKExtSlotNone;
    BOOL hideButton = (slot != DKExtSlotNone) && cfg.hideBtn[slot];
    BOOL hideDigits = (slot != DKExtSlotNone) && cfg.hideCount[slot] && !hideButton;

    // 行变更时先恢复旧行的收拢状态。
    if (state.collapsedRow && state.collapsedRow != row) {
        UIView *oldRow = state.collapsedRow;
        UIStackView *oldStack = [oldRow.superview isKindOfClass:DKExtStackClass()] ? (UIStackView *)oldRow.superview : nil;
        DKExtSetRowCollapsed(oldRow, NO, oldStack);
        state.collapsedRow = nil;
    }

    if (hideButton) {
        if (!state) {
            state = [DKExtButtonState new];
            objc_setAssociatedObject(button, &kDKExtButtonStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (!state.hidingButton) {
            state.hostHidden = button.hidden;
            state.hostUserInteractionEnabled = button.userInteractionEnabled;
            state.hostA11yHidden = button.accessibilityElementsHidden;
            state.hidingButton = YES;
        }
        if (!button.hidden) {
            state.internalWrite = YES;
            button.hidden = YES;
            state.internalWrite = NO;
        }
        if (button.userInteractionEnabled) button.userInteractionEnabled = NO;
        if (!button.accessibilityElementsHidden) button.accessibilityElementsHidden = YES;
        DKExtSyncLottie(button, YES);

        // 仅收拢独占一行的 AWEBaseElementView，混合行保留其他控件不收拢；宿主/上游已隐藏的行跳过。
        BOOL dedicated = row != nil && !row.hidden &&
            DKExtSubtreeHasOnlyButton(row, button, DKExtButtonClass(), DKExtAvatarClass(), DKExtMusicCoverClass(), DKExtMuteClass());
        if (dedicated) {
            DKExtSetRowCollapsed(row, YES, stack);
            state.collapsedRow = row;
        } else if (state.collapsedRow) {
            DKExtSetRowCollapsed(state.collapsedRow, NO, stack);
            state.collapsedRow = nil;
        }

        if (!gDKExtManagedButtons) gDKExtManagedButtons = [NSHashTable weakObjectsHashTable];
        [gDKExtManagedButtons addObject:button];
        gDKExtHasActiveState = YES;
    } else {
        if (state.collapsedRow) {
            DKExtSetRowCollapsed(state.collapsedRow, NO, stack);
            state.collapsedRow = nil;
        } else if (row) {
            DKExtSetRowCollapsed(row, NO, stack);
        }
        if (state.hidingButton) {
            state.hidingButton = NO;
            state.internalWrite = YES;
            button.hidden = state.hostHidden;
            state.internalWrite = NO;
            button.userInteractionEnabled = state.hostUserInteractionEnabled;
            button.accessibilityElementsHidden = state.hostA11yHidden;
            DKExtSyncLottie(button, NO);
        }
    }

    if (hideDigits || state.hidingDigits) {
        if (hideDigits && !state) {
            state = [DKExtButtonState new];
            objc_setAssociatedObject(button, &kDKExtButtonStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        DKExtSyncDigits(button, hideDigits);
        if (state) state.hidingDigits = hideDigits;
        if (hideDigits) {
            if (!gDKExtManagedButtons) gDKExtManagedButtons = [NSHashTable weakObjectsHashTable];
            [gDKExtManagedButtons addObject:button];
            gDKExtHasActiveState = YES;
        }
    }

    if (state && !state.hidingButton && !state.hidingDigits) {
        objc_setAssociatedObject(button, &kDKExtButtonStateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [gDKExtManagedButtons removeObject:button];
    }
}

void DKExtApplyRightStack(UIStackView *stack, NSArray<UIView *> *buttons) {
    DKExtVisConfig cfg = DKExtCurrentConfig();
    if (!cfg.any && !gDKExtHasActiveState) return;

    for (UIView *button in buttons) {
        DKExtApplyButton((AWEFeedVideoButton *)button, stack, cfg);
    }

    if (!cfg.any) {
        // 清理任何无按钮残留的收拢行。
        for (UIView *row in stack.arrangedSubviews) {
            if (objc_getAssociatedObject(row, &kDKExtRowCollapseKey)) {
                DKExtSetRowCollapsed(row, NO, stack);
            }
        }
        if (gDKExtManagedButtons.count == 0 && gDKExtCollapsedRows.count == 0) {
            gDKExtHasActiveState = NO;
        }
    }
}

static void DKExtRefreshAll(void) {
    DKExtVisConfig cfg = DKExtCurrentConfig();
    for (AWEFeedVideoButton *button in gDKExtManagedButtons.allObjects) {
        DKExtApplyButton(button, nil, cfg);
    }
    if (!cfg.anyBtn) {
        for (UIView *row in gDKExtCollapsedRows.allObjects) {
            UIStackView *stack = [row.superview isKindOfClass:DKExtStackClass()] ? (UIStackView *)row.superview : nil;
            DKExtSetRowCollapsed(row, NO, stack);
        }
    }
    DKInteractionAppearanceRefresh();
    if (!cfg.any && gDKExtManagedButtons.count == 0 && gDKExtCollapsedRows.count == 0) {
        gDKExtHasActiveState = NO;
    }
}

#pragma mark - Hook（全关时仅一次整数纪元比较即快速退出）

%hook AWEFeedVideoButton

- (void)setHidden:(BOOL)hidden {
    if (!gDKExtHasActiveState) {
        %orig(hidden);
        return;
    }
    DKExtButtonState *state = objc_getAssociatedObject(self, &kDKExtButtonStateKey);
    if (!state || state.internalWrite || !state.hidingButton) {
        %orig(hidden);
        return;
    }
    // 宿主在按钮被我们隐藏期间更新了意图，记下最新宿主值并维持隐藏。
    state.hostHidden = hidden;
    %orig(YES);
}

- (void)layoutSubviews {
    %orig;
    DKExtVisConfig cfg = DKExtCurrentConfig();
    if (!cfg.any && !gDKExtHasActiveState) return;
    DKExtApplyButton(self, nil, cfg);
}

- (void)didMoveToWindow {
    %orig;
    DKExtVisConfig cfg = DKExtCurrentConfig();
    if (!cfg.any && !gDKExtHasActiveState) return;
    if (self.window) DKExtApplyButton(self, nil, cfg);
}

- (void)setImageNameString:(NSString *)name {
    %orig;
    DKExtVisConfig cfg = DKExtCurrentConfig();
    if (!cfg.any && !gDKExtHasActiveState) return;
    DKExtApplyButton(self, nil, cfg);
}

%end

#pragma mark - 设置注册

static AWESettingItemModel *DKVisibilitySwitch(NSString *key, NSString *title, NSString *detail) {
    return DKSettingsOnChange(DKMakeSwitch(key, title, detail), ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            DKExtRefreshAll();
        });
    });
}

%ctor {
    %init;
    if ([NSClassFromString(@"AWELeftSideBarModel") instancesRespondToSelector:@selector(moduleModels)]) {
        %init(DKExtSidebar);
    }
    DKSettingsRegister(DKKeyExtHideLikeButton, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideLikeButton, @"隐藏点赞按钮", @"隐藏右侧按钮并收拢空位，保留双击点赞等手势。");
    });
    DKSettingsRegister(DKKeyExtHideLikeCount, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideLikeCount, @"隐藏点赞数", @"保留图标、位置与点击操作。");
    });
    DKSettingsRegister(DKKeyExtHideCommentButton, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideCommentButton, @"隐藏评论按钮", @"隐藏右侧按钮并收拢空位，不影响其他手势。");
    });
    DKSettingsRegister(DKKeyExtHideCommentCount, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideCommentCount, @"隐藏评论数", @"保留图标、位置与点击操作。");
    });
    DKSettingsRegister(DKKeyExtHideFavoriteButton, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideFavoriteButton, @"隐藏收藏按钮", @"隐藏右侧按钮并收拢空位。");
    });
    DKSettingsRegister(DKKeyExtHideFavoriteCount, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideFavoriteCount, @"隐藏收藏数", @"保留图标、位置与点击操作。");
    });
    DKSettingsRegister(DKKeyExtHideShareButton, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideShareButton, @"隐藏分享按钮", @"隐藏右侧按钮并收拢空位。");
    });
    DKSettingsRegister(DKKeyExtHideShareCount, ^AWESettingItemModel *{
        return DKVisibilitySwitch(DKKeyExtHideShareCount, @"隐藏分享数", @"保留图标、位置与点击操作。");
    });
    DKSettingsRegister(DKKeyExtHideSidebarApps, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideSidebarApps, @"隐藏常用小程序", @"重新打开侧边栏生效，不删除使用记录。");
    });
    DKSettingsRegister(DKKeyExtHideSidebarUsers, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyExtHideSidebarUsers, @"隐藏常访问的人", @"重新打开侧边栏生效，不删除使用记录。");
    });
}
