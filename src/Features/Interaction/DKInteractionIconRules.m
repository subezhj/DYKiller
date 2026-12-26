// DKInteractionIconRules.m — 互动图标的槽位识别：把抖音的图标资源名映射到设置槽位。

#import "DKInteractionIconRules.h"
#import "DKKeys.h"

typedef struct {
    __unsafe_unretained NSString *exact;
    __unsafe_unretained NSString *prefix;
    DKInteractionIconSlot slot;
} DKIconRule;

static BOOL DKIconRuleMatches(NSString *name, const DKIconRule *rule) {
    return [name isEqualToString:rule->exact] || [name hasPrefix:rule->prefix];
}

DKInteractionIconSlot DKInteractionIconSlotForName(NSString *name) {
    if (![name isKindOfClass:NSString.class] || name.length == 0) return DKInteractionIconUnknown;
    static const DKIconRule kRules[] = {
        { @"icon_home_like_before",      @"icon_home_like_before_",      DKInteractionIconLikeBefore },
        { @"icon_home_like_after",       @"icon_home_like_after_",       DKInteractionIconLikeAfter },
        { @"icon_home_comment",          @"icon_home_comment_",          DKInteractionIconComment },
        { @"icon_home_unfavorite_v2",    @"icon_home_unfavorite_v2_",    DKInteractionIconFavoriteBefore },
        { @"icon_home_favorite_v2",      @"icon_home_favorite_v2_",      DKInteractionIconFavoriteAfter },
        { @"iconHomeShareRight",         @"iconHomeShareRight_",         DKInteractionIconShare },
        // 图文卡片的 mask 图标族分别映射到点赞、收藏和分享槽位。
        { @"img_like_mask",              @"img_like_mask_",              DKInteractionIconLikeBefore },
        { @"img_collect_mask",           @"img_collect_mask_",           DKInteractionIconFavoriteBefore },
        { @"img_share_mask",             @"img_share_mask_",             DKInteractionIconShare },
        { @"icon_home_favorite_active",  @"icon_home_favorite_active_",  DKInteractionIconFavoriteAfter },
        { @"icon_home_share_v2",         @"icon_home_share_v2_",         DKInteractionIconShare },
    };
    const size_t count = sizeof(kRules) / sizeof(kRules[0]);
    for (size_t i = 0; i < count; i++) {
        if (DKIconRuleMatches(name, &kRules[i])) return kRules[i].slot;
    }
    return DKInteractionIconUnknown;
}

NSString *DKInteractionIconStyleKey(DKInteractionIconSlot slot) {
    switch (slot) {
        case DKInteractionIconLikeBefore: case DKInteractionIconLikeAfter: return DKKeyInteractionLikeStyle;
        case DKInteractionIconComment: return DKKeyInteractionCommentStyle;
        case DKInteractionIconFavoriteBefore: case DKInteractionIconFavoriteAfter: return DKKeyInteractionFavoriteStyle;
        case DKInteractionIconShare: return DKKeyInteractionShareStyle;
        default: return nil;
    }
}

NSString *DKInteractionIconAssetKey(DKInteractionIconSlot slot) {
    NSArray *keys = @[ DKKeyInteractionLikeBeforeIcon, DKKeyInteractionLikeAfterIcon, DKKeyInteractionCommentIcon,
        DKKeyInteractionFavoriteBeforeIcon, DKKeyInteractionFavoriteAfterIcon, DKKeyInteractionShareIcon ];
    return slot >= 0 && slot < (NSInteger)keys.count ? keys[slot] : nil;
}

NSString *DKInteractionIconTitle(DKInteractionIconSlot slot) {
    NSArray *titles = @[ @"未点赞", @"已点赞", @"评论", @"未收藏", @"已收藏", @"分享" ];
    return slot >= 0 && slot < (NSInteger)titles.count ? titles[slot] : nil;
}

NSArray<NSString *> *DKInteractionIconOptions(DKInteractionIconSlot slot) {
    switch (slot) {
        case DKInteractionIconLikeBefore: case DKInteractionIconLikeAfter: return @[ @"默认", @"小爱心", @"大拇指", @"自定义" ];
        case DKInteractionIconComment: return @[ @"默认", @"文字气泡", @"消息气泡", @"自定义" ];
        case DKInteractionIconFavoriteBefore: case DKInteractionIconFavoriteAfter: return @[ @"默认", @"星星", @"书签", @"自定义" ];
        case DKInteractionIconShare: return @[ @"默认", @"小箭头", @"纸飞机", @"自定义" ];
        default: return @[];
    }
}

BOOL DKInteractionIconIsActive(DKInteractionIconSlot slot) {
    return slot == DKInteractionIconLikeAfter || slot == DKInteractionIconFavoriteAfter;
}
