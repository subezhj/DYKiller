// DKInteractionAppearance.xm — 视频右侧互动按钮、头像和听音乐组件的外观定制。

#import "DKInteractionAppearance.h"
#import "../../Extensions/DKVisibility.h"
#import "DouyinHeaders.h"
#import "DKAdjustRange.h"
#import "DKKeys.h"
#import "DKProgressTime.h"
#import "DKUtils.h"
#import "DKViewAdjust.h"

static NSHashTable<AWEElementStackView *> *gDKInteractionStacks;

#pragma mark - 类与偏好缓存

typedef struct {
    Class stackCls;
    Class buttonCls;
    Class avatarCls;
    Class musicCoverCls;
    Class listenFeedCls;
    Class muteCls;
    Class leftAnchorCls;
    Class imageViewCls;
} DKInteractionClasses;

static const DKInteractionClasses *DKInteractionCls(void) {
    static DKInteractionClasses c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        c.stackCls = NSClassFromString(@"AWEElementStackView");
        c.buttonCls = NSClassFromString(@"AWEFeedVideoButton");
        c.avatarCls = NSClassFromString(@"AWEPlayInteractionUserProfileContainerView");
        c.musicCoverCls = NSClassFromString(@"AWEMusicCoverButton");
        c.listenFeedCls = NSClassFromString(@"AWEPlayInteractionListenFeedView");
        c.muteCls = NSClassFromString(@"AFDCancelMuteAwemeView");
        c.leftAnchorCls = NSClassFromString(@"AWEFeedAnchorContainerView");
        c.imageViewCls = UIImageView.class;
    });
    return &c;
}

typedef struct {
    DKDisplayMode interactionDisplay;
    DKDisplayMode avatarDisplay;
    DKDisplayMode musicDisplay;
    CGFloat iconAlpha;
    CGFloat labelAlpha;
    CGFloat avatarAlpha;
    CGFloat musicAlpha;
    CGFloat interactionScale;
    CGFloat avatarScale;
    CGFloat musicScale;
    CGFloat offset;
} DKInteractionPrefs;

static DKInteractionPrefs DKInteractionCurrentPrefs(void) {
    static uint32_t sEpoch = UINT32_MAX;
    static DKInteractionPrefs sPrefs;
    uint32_t epoch = DKDefaultsEpoch();
    if (epoch != sEpoch) {
        sPrefs.interactionDisplay = DKPrefDisplayMode(DKKeyInteractionDisplay);
        sPrefs.avatarDisplay = DKPrefDisplayMode(DKKeyAvatarDisplay);
        sPrefs.musicDisplay = DKPrefDisplayMode(DKKeyMusicDisplay);
        sPrefs.iconAlpha = DKPrefFraction(DKKeyInteractionIconAlpha, 100);
        sPrefs.labelAlpha = DKPrefFraction(DKKeyInteractionLabelAlpha, 100);
        sPrefs.avatarAlpha = DKPrefFraction(DKKeyAvatarAlpha, 100);
        sPrefs.musicAlpha = DKPrefFraction(DKKeyMusicAlpha, 100);
        sPrefs.interactionScale = DKAdjustValue(DKKeyInteractionScale) / 100.0;
        sPrefs.avatarScale = DKAdjustValue(DKKeyAvatarScale) / 100.0;
        sPrefs.musicScale = DKAdjustValue(DKKeyMusicScale) / 100.0;
        sPrefs.offset = DKAdjustValue(DKKeyInteractionOffset);
        sEpoch = epoch;
    }
    return sPrefs;
}

#pragma mark - 取值

static id DKInteractionValue(id object, NSString *key) {
    if (!object || key.length == 0) return nil;
    @try {
        return [object valueForKey:key];
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static NSInteger DKInteractionStoredInteger(NSString *key, NSInteger defaultValue) {
    id raw = [NSUserDefaults.standardUserDefaults objectForKey:key];
    return raw ? [raw integerValue] : defaultValue;
}

// 视频时长显示在进度条上方时先让出它要的高度，设置的上移量（可为负）叠加在让位之上。view 为右侧栈或进度条容器。
static CGFloat DKInteractionOffset(UIView *view, const DKInteractionPrefs *prefs) {
    return prefs->offset + DKProgressTimeLift(view);
}

static BOOL DKInteractionGeometryActive(UIView *view) {
    DKInteractionPrefs p = DKInteractionCurrentPrefs();
    return DKInteractionOffset(view, &p) != 0
        || p.interactionScale != 1.0
        || p.avatarScale != 1.0
        || p.musicScale != 1.0;
}

#pragma mark - 视图识别（单轮收集）

typedef NS_ENUM(uint8_t, DKInteractionRowKind) {
    DKInteractionRowOther = 0,
    DKInteractionRowButton = 1,
    DKInteractionRowAvatar = 2,
    DKInteractionRowMusic = 3,
};

static BOOL DKInteractionContainsClass(UIView *view, Class cls) {
    if (!view || !cls) return NO;
    if ([view isKindOfClass:cls]) return YES;
    for (UIView *subview in view.subviews) {
        if (DKInteractionContainsClass(subview, cls)) return YES;
    }
    return NO;
}

static void DKInteractionCollectViews(UIView *root, Class cls, NSMutableArray<UIView *> *result) {
    if (!root || !cls) return;
    if ([root isKindOfClass:cls]) [result addObject:root];
    for (UIView *subview in root.subviews) DKInteractionCollectViews(subview, cls, result);
}

static void DKInteractionCollectMusic(UIView *stack, NSMutableArray<UIView *> *result) {
    const DKInteractionClasses *c = DKInteractionCls();
    if (!c->musicCoverCls) return;
    NSMutableArray<UIView *> *covers = [NSMutableArray array];
    DKInteractionCollectViews(stack, c->musicCoverCls, covers);
    for (UIView *cover in covers) {
        UIView *music = cover.superview;
        if (music && music != stack && ![result containsObject:music]) [result addObject:music];
    }
}

static void DKInteractionCollectMute(UIView *stack, NSMutableArray<UIView *> *result) {
    DKInteractionCollectViews(stack, DKInteractionCls()->muteCls, result);
}

static BOOL DKInteractionIsRightStackQuick(AWEElementStackView *stack) {
    if (!stack) return NO;
    NSString *a11y = stack.accessibilityLabel;
    if (a11y.length > 0) {
        if ([a11y isEqualToString:@"right"]) return DKPlayInteractionControllerForView(stack) != nil;
        if ([a11y isEqualToString:@"left"] || [a11y isEqualToString:@"bottom"]) return NO;
    }
    if (!DKPlayInteractionControllerForView(stack)) return NO;
    const DKInteractionClasses *c = DKInteractionCls();
    if (DKInteractionContainsClass(stack, c->avatarCls)) return YES;
    if (DKInteractionContainsClass(stack, c->listenFeedCls)) return YES;
    NSMutableArray<UIView *> *buttons = [NSMutableArray array];
    DKInteractionCollectViews(stack, c->buttonCls, buttons);
    return buttons.count >= 2 && !DKInteractionContainsClass(stack, c->leftAnchorCls);
}

// 单轮遍历整行：同时收集按钮、头像、音乐、静音视图并判定行类型（avatar > music > button）。
static void DKInteractionScanSubtree(UIView *view,
                                     UIView *stack,
                                     const DKInteractionClasses *c,
                                     NSMutableArray<UIView *> *buttons,
                                     NSMutableArray<UIView *> *avatars,
                                     NSMutableArray<UIView *> *music,
                                     NSMutableArray<UIView *> *mutes,
                                     DKInteractionRowKind *rowKind,
                                     BOOL *hasListenFeed,
                                     BOOL *hasLeftAnchor) {
    if (c->avatarCls && [view isKindOfClass:c->avatarCls]) {
        [avatars addObject:view];
        *rowKind = DKInteractionRowAvatar;
    } else if (c->musicCoverCls && [view isKindOfClass:c->musicCoverCls]) {
        UIView *owner = view.superview;
        if (owner && owner != stack && ![music containsObject:owner]) [music addObject:owner];
        if (*rowKind != DKInteractionRowAvatar) *rowKind = DKInteractionRowMusic;
    } else if (c->muteCls && [view isKindOfClass:c->muteCls]) {
        [mutes addObject:view];
        if (*rowKind != DKInteractionRowAvatar) *rowKind = DKInteractionRowMusic;
    } else if (c->buttonCls && [view isKindOfClass:c->buttonCls]) {
        [buttons addObject:view];
        if (*rowKind == DKInteractionRowOther) *rowKind = DKInteractionRowButton;
    }
    if (c->listenFeedCls && [view isKindOfClass:c->listenFeedCls]) *hasListenFeed = YES;
    if (c->leftAnchorCls && [view isKindOfClass:c->leftAnchorCls]) *hasLeftAnchor = YES;

    for (UIView *sub in view.subviews) {
        DKInteractionScanSubtree(sub, stack, c, buttons, avatars, music, mutes, rowKind, hasListenFeed, hasLeftAnchor);
    }
}

static void DKInteractionCollectClickTargets(UIView *stack, NSMutableArray<UIView *> *result) {
    const DKInteractionClasses *c = DKInteractionCls();
    DKInteractionPrefs p = DKInteractionCurrentPrefs();
    if (p.interactionDisplay != DKDisplayModeRemove) DKInteractionCollectViews(stack, c->buttonCls, result);
    if (p.avatarDisplay != DKDisplayModeRemove) DKInteractionCollectViews(stack, c->avatarCls, result);
    if (p.musicDisplay != DKDisplayModeRemove) DKInteractionCollectMusic(stack, result);
}

#pragma mark - 目标应用

static UIImageView *DKInteractionButtonImage(AWEFeedVideoButton *button) {
    if ([button respondsToSelector:@selector(buttonImageView)]) {
        UIImageView *img = button.buttonImageView;
        if ([img isKindOfClass:UIImageView.class]) return img;
    }
    if ([button respondsToSelector:@selector(aweImageView)]) {
        UIImageView *img = button.aweImageView;
        if ([img isKindOfClass:UIImageView.class]) return img;
    }
    id image = DKInteractionValue(button, @"buttonImageView") ?: DKInteractionValue(button, @"aweImageView");
    if ([image isKindOfClass:UIImageView.class]) return image;
    NSMutableArray<UIView *> *images = [NSMutableArray array];
    DKInteractionCollectViews(button, UIImageView.class, images);
    return (UIImageView *)images.firstObject;
}

static UILabel *DKInteractionButtonLabel(AWEFeedVideoButton *button) {
    if ([button respondsToSelector:@selector(label)]) {
        UILabel *lbl = button.label;
        if ([lbl isKindOfClass:UILabel.class]) return lbl;
    }
    if ([button respondsToSelector:@selector(buttonLabel)]) {
        UILabel *lbl = button.buttonLabel;
        if ([lbl isKindOfClass:UILabel.class]) return lbl;
    }
    for (UIView *subview in button.subviews) {
        if ([subview isKindOfClass:UILabel.class] && !subview.hidden) return (UILabel *)subview;
    }
    return nil;
}

static void DKInteractionApplyButton(AWEFeedVideoButton *button, const DKInteractionPrefs *p) {
    if (!button) return;
    CGFloat visibleFactor = p->interactionDisplay == DKDisplayModeShow ? p->iconAlpha : 0.0;
    CGFloat labelFactor = p->interactionDisplay == DKDisplayModeShow ? p->labelAlpha : 0.0;
    DKAdjustAlpha(DKInteractionButtonImage(button), visibleFactor);
    DKAdjustAlpha(DKInteractionButtonLabel(button), labelFactor);
}

static void DKInteractionApplyAvatar(AWEPlayInteractionUserProfileContainerView *avatar, CGSize outset, const DKInteractionPrefs *p) {
    if (!avatar) return;
    CGFloat factor = p->avatarDisplay == DKDisplayModeShow ? p->avatarAlpha : 0.0;
    DKAdjustFade(avatar, factor, outset);
}

static void DKInteractionApplyMusic(UIView *music, CGSize outset, const DKInteractionPrefs *p) {
    if (!music) return;
    CGFloat factor = p->musicDisplay == DKDisplayModeShow ? p->musicAlpha : 0.0;
    DKAdjustFade(music, factor, outset);
}

static void DKInteractionApplyMute(UIView *mute, CGSize outset, const DKInteractionPrefs *p) {
    DKAdjustFade(mute, p->musicAlpha, outset);
}

static CGFloat DKInteractionScaleForKind(DKInteractionRowKind kind, const DKInteractionPrefs *p) {
    switch (kind) {
        case DKInteractionRowAvatar: return p->avatarScale;
        case DKInteractionRowMusic:  return p->musicScale;
        case DKInteractionRowButton: return p->interactionScale;
        default: return 1.0;
    }
}

static CGFloat DKInteractionRowContentBottom(UIView *row) {
    CGFloat bottom = CGRectGetMinY(row.bounds);
    BOOL found = NO;
    for (UIView *subview in row.subviews) {
        if (subview.hidden || CGRectIsEmpty(subview.bounds)) continue;
        bottom = MAX(bottom, CGRectGetMaxY(subview.frame));
        found = YES;
    }
    return found ? MIN(bottom, CGRectGetMaxY(row.bounds)) : CGRectGetMaxY(row.bounds);
}

void DKInteractionAppearanceApplyStack(AWEElementStackView *stack) {
    if (!stack) return;
    NSString *a11y = stack.accessibilityLabel;
    if ([a11y isEqualToString:@"left"] || [a11y isEqualToString:@"bottom"]) return;
    if (!DKPlayInteractionControllerForView(stack)) return;

    const DKInteractionClasses *c = DKInteractionCls();
    NSArray<UIView *> *rows = stack.arrangedSubviews;
    NSUInteger rowCount = rows.count;

    // 栈上分配行类型表（右栏通常 5-8 行），避免堆分配。
    DKInteractionRowKind stackKinds[32];
    DKInteractionRowKind *kinds = rowCount <= 32 ? stackKinds : (DKInteractionRowKind *)calloc(rowCount, sizeof(DKInteractionRowKind));
    NSMutableArray<UIView *> *buttons = [NSMutableArray arrayWithCapacity:6];
    NSMutableArray<UIView *> *avatars = [NSMutableArray arrayWithCapacity:2];
    NSMutableArray<UIView *> *music = [NSMutableArray arrayWithCapacity:2];
    NSMutableArray<UIView *> *mutes = [NSMutableArray arrayWithCapacity:1];
    BOOL hasListenFeed = NO;
    BOOL hasLeftAnchor = NO;

    for (NSUInteger i = 0; i < rowCount; i++) {
        DKInteractionRowKind kind = DKInteractionRowOther;
        DKInteractionScanSubtree(rows[i], stack, c, buttons, avatars, music, mutes, &kind, &hasListenFeed, &hasLeftAnchor);
        kinds[i] = kind;
    }

    BOOL isRight = [a11y isEqualToString:@"right"]
        || avatars.count > 0
        || hasListenFeed
        || (buttons.count >= 2 && !hasLeftAnchor);

    if (!isRight) {
        if (kinds != stackKinds) free(kinds);
        return;
    }

    if (!gDKInteractionStacks) gDKInteractionStacks = [NSHashTable weakObjectsHashTable];
    [gDKInteractionStacks addObject:stack];

    DKInteractionPrefs p = DKInteractionCurrentPrefs();
    CGSize outset = stack.bounds.size;

    for (UIView *button in buttons) DKInteractionApplyButton((AWEFeedVideoButton *)button, &p);
    for (UIView *avatar in avatars) DKInteractionApplyAvatar((AWEPlayInteractionUserProfileContainerView *)avatar, outset, &p);
    for (UIView *view in music) DKInteractionApplyMusic(view, outset, &p);
    for (UIView *view in mutes) DKInteractionApplyMute(view, outset, &p);

    // 单属主扩展显隐与零高度收拢（先落定行高，再做缩放位移）。
    DKExtApplyRightStack(stack, buttons);

    // 每行按所含元素的比例贴右缘缩放，最底行以内容底边为锚，内容底边与进度条的间距保持 100% 时的值。
    DKAdjustStackRows(stack, DKStackEdgeRight,
                      ^CGFloat(UIView *row) {
                          NSUInteger idx = [rows indexOfObjectIdenticalTo:row];
                          return idx < rowCount ? DKInteractionScaleForKind(kinds[idx], &p) : 1.0;
                      },
                      ^CGFloat(UIView *row) { return DKInteractionRowContentBottom(row); });
    // 上移整栈：栈的 bounds 随之上移，命中范围与显示一致；父视图不裁剪且高度覆盖上移范围。
    DKAdjustTransform(stack, CGAffineTransformMakeTranslation(0, -DKInteractionOffset(stack, &p)));

    if (kinds != stackKinds) free(kinds);
}

#pragma mark - 移除

// 整组「移除」由 DKElementRowHiding 置 hidden 实现；单个互动按钮隐藏已独立于 DKVisibility 零高度收拢。
BOOL DKInteractionRowRemoved(UIView *row) {
    DKInteractionPrefs p = DKInteractionCurrentPrefs();
    BOOL buttons = p.interactionDisplay == DKDisplayModeRemove;
    BOOL avatar = p.avatarDisplay == DKDisplayModeRemove;
    BOOL music = p.musicDisplay == DKDisplayModeRemove;
    if (!buttons && !avatar && !music) return NO;

    const DKInteractionClasses *c = DKInteractionCls();
    UIView *stack = row.superview;
    if (!c->stackCls || ![stack isKindOfClass:c->stackCls] || !DKInteractionIsRightStackQuick((AWEElementStackView *)stack)) return NO;
    if (buttons && DKInteractionContainsClass(row, c->buttonCls)) return YES;
    if (avatar && DKInteractionContainsClass(row, c->avatarCls)) return YES;
    return music && DKInteractionContainsClass(row, c->musicCoverCls);
}

#pragma mark - 命中让位

// 进度条容器层级高于同父级的右侧栈，其扩展触控区会覆盖栈底部。
// 几何偏移生效时按 UIKit 兄弟顺序探测：仅当首个接收方为右侧栈且点落在可点目标自身 bounds 内时放手。
static BOOL DKInteractionStackClaimsPoint(UIView *container, CGPoint point, UIEvent *event) {
    if (!DKInteractionGeometryActive(container)) return NO;
    NSArray<UIView *> *siblings = container.superview.subviews;
    NSUInteger index = [siblings indexOfObjectIdenticalTo:container];
    if (!siblings || index == NSNotFound) return NO;

    Class stackClass = DKInteractionCls()->stackCls;
    while (index > 0) {
        UIView *sibling = siblings[--index];
        UIView *hit = [sibling hitTest:[sibling convertPoint:point fromView:container] withEvent:event];
        if (!hit) continue;
        if (!stackClass || ![sibling isKindOfClass:stackClass] || !DKInteractionIsRightStackQuick((AWEElementStackView *)sibling)) return NO;
        NSMutableArray<UIView *> *targets = [NSMutableArray array];
        DKInteractionCollectClickTargets(sibling, targets);
        DKInteractionCollectMute(sibling, targets);
        for (UIView *target in targets) {
            if (![hit isDescendantOfView:target]) continue;
            return CGRectContainsPoint(target.bounds, [target convertPoint:point fromView:container]);
        }
        return NO;
    }
    return NO;
}

#pragma mark - 刷新与诊断

void DKInteractionAppearanceRefresh(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ DKInteractionAppearanceRefresh(); });
        return;
    }
    for (AWEElementStackView *stack in gDKInteractionStacks.allObjects) {
        [stack setNeedsLayout];
        [stack layoutIfNeeded];
    }
}

static NSString *DKInteractionDisplayText(DKDisplayMode value) {
    switch (value) {
        case DKDisplayModeHide: return @"隐藏";
        case DKDisplayModeRemove: return @"移除";
        default: return @"显示";
    }
}

NSString *DKInteractionAppearanceStatus(void) {
    const DKInteractionClasses *c = DKInteractionCls();
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"互动按钮图标=%ld%% 数字=%ld%% 缩放=%ld%% 显示=%@\n",
        (long)DKInteractionStoredInteger(DKKeyInteractionIconAlpha, 100),
        (long)DKInteractionStoredInteger(DKKeyInteractionLabelAlpha, 100),
        (long)DKAdjustValue(DKKeyInteractionScale),
        DKInteractionDisplayText(DKPrefDisplayMode(DKKeyInteractionDisplay))];
    [out appendFormat:@"头像透明度=%ld%% 缩放=%ld%% 显示=%@ · 听音乐透明度=%ld%% 缩放=%ld%% 显示=%@\n",
        (long)DKInteractionStoredInteger(DKKeyAvatarAlpha, 100),
        (long)DKAdjustValue(DKKeyAvatarScale),
        DKInteractionDisplayText(DKPrefDisplayMode(DKKeyAvatarDisplay)),
        (long)DKInteractionStoredInteger(DKKeyMusicAlpha, 100),
        (long)DKAdjustValue(DKKeyMusicScale),
        DKInteractionDisplayText(DKPrefDisplayMode(DKKeyMusicDisplay))];
    [out appendFormat:@"上移=%ldpt\n", (long)DKAdjustValue(DKKeyInteractionOffset)];
    [out appendFormat:@"可见交互栈=%lu\n", (unsigned long)gDKInteractionStacks.allObjects.count];
    for (AWEElementStackView *stack in gDKInteractionStacks.allObjects) {
        NSMutableArray<UIView *> *btns = [NSMutableArray array];
        DKInteractionCollectViews(stack, c->buttonCls, btns);
        NSMutableArray<UIView *> *music = [NSMutableArray array];
        DKInteractionCollectMusic(stack, music);
        [out appendFormat:@"  %@ frame=%@ 按钮=%lu 头像=%@ 音乐=%@\n",
            NSStringFromClass(stack.class), NSStringFromCGRect(stack.frame),
            (unsigned long)btns.count,
            DKInteractionContainsClass(stack, c->avatarCls) ? @"有" : @"无",
            music.count ? NSStringFromClass(music.firstObject.class) : @"无"];
    }
    return out;
}

#pragma mark - Hook

%hook AWEDPlayerProgressContainerView

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = %orig(point, event);
    if (hit && DKInteractionStackClaimsPoint(self, point, event)) return nil;
    return hit;
}

%end

%ctor {
    %init;
}
