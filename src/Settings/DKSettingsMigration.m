// DKSettingsMigration.m — 旧布尔开关向三档单选模式键的一次性存储迁移。

#import <Foundation/Foundation.h>
#import "DKKeys.h"

static const NSInteger kDKMigratedRemoveMode = 2;

static void DKMigrateSwitchesToModes(void) {
    NSDictionary<NSString *, NSString *> *map = @{
        @"DYKillerHideMusicInfo":         DKKeyPlaybackMusicInfoMode,
        @"DYKillerHideCommentBottomBar":  DKKeyCommentReplyBottomBarMode,
        @"DYKillerHideFollowButton":      DKKeyFollowButtonDisplay,
        DKKeyPlaybackRemoveAllAnchors:   DKKeyPlaybackAllAnchorsMode,
        DKKeyPlaybackRemoveAllBottomBars: DKKeyPlaybackAllBottomBarsMode,
    };
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    BOOL changed = NO;
    for (NSString *oldKey in map) {
        id oldValue = [defaults objectForKey:oldKey];
        if (!oldValue) continue;
        NSString *newKey = map[oldKey];
        if ([oldValue respondsToSelector:@selector(boolValue)] && [oldValue boolValue] && ![defaults objectForKey:newKey]) {
            [defaults setInteger:kDKMigratedRemoveMode forKey:newKey];
        }
        [defaults removeObjectForKey:oldKey];
        changed = YES;
    }
    if (changed) [defaults synchronize];
}

__attribute__((constructor))
static void DKSettingsMigrationCtor(void) {
    DKMigrateSwitchesToModes();
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    // Persist the legacy full-screen choice once; builders must remain read-only.
    if (![defaults objectForKey:DKKeyVideoFullscreenMode] && [defaults objectForKey:DKKeyVideoFullscreen]) {
        [defaults setInteger:([defaults boolForKey:DKKeyVideoFullscreen] ? 1 : 0)
                     forKey:DKKeyVideoFullscreenMode];
    }
    [defaults registerDefaults:@{
        DKKeyReadabilityTarget: @2,
        DKKeyVideoCaptionContrast: @2,
        DKKeyInteractionBottomLiftOffset: @2,
        DKKeyHideVideoProgress: @YES,
    }];
}
