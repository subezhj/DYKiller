// DKCoolerLocalLogs.m — M2：本地日志（BDALog/AWEALog）、Heimdallr 高频性能采样与 TTTracker 埋点落盘静默。
//
// 安全红线：
// - 严禁触碰 MSSDK / TTInstall 设备激活与风控初始化。
// - 严禁触碰 Heimdallr 崩溃修复子类（_hmd_subfix_ / HMDCrash*），仅静默高频性能采样与磁盘写盘。

#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <UIKit/UIKit.h>

static BOOL DKLocalLogsSilenced(void) {
    return DKPrefBool(DKKeyCoolerSilenceLocalLogs);
}

static void DKInstallLocalLogsHooks(void) {
    NSString *mod = @"M2-LocalLogs";
    BOOL (^guard)(void) = ^BOOL { return DKLocalLogsSilenced(); };

    // 1. BDALog / AWEALog / ALog 本地顺序写盘静默
    NSArray<NSString *> *alogClasses = @[
        @"BDALog",
        @"AWEALog",
        @"BDASDKLog",
        @"TTALog",
        @"ALog",
        @"BDALogger",
    ];
    NSArray<NSString *> *alogVoidSels = @[
        @"writeLog:",
        @"log:",
        @"logMessage:",
        @"logWithLevel:tag:message:",
        @"flush",
        @"flushAsync",
        @"syncFlush",
        @"uploadLog:",
        @"uploadALog:",
    ];
    for (NSString *cls in alogClasses) {
        DKCoolerHookVoidNoOp(mod, cls, alogVoidSels, YES, guard);
        DKCoolerHookVoidNoOp(mod, cls, alogVoidSels, NO, guard);
    }

    // 2. Heimdallr 高频性能/卡顿采样与磁盘归档（保留基础崩溃保护）
    NSArray<NSString *> *hmdClasses = @[
        @"HMDTTMonitor",
        @"HMDWatchDog",
        @"HMDPerformanceReporter",
        @"HMDMemoryMonitor",
        @"HMDCPUMonitor",
        @"HMDMainThreadMonitor",
        @"HMDFPSMonitor",
        @"HMDFluencyMonitor",
        @"HMDMetricKitMonitor",
    ];
    NSArray<NSString *> *hmdVoidSels = @[
        @"start",
        @"startMonitor",
        @"startWithConfig:",
        @"recordData:",
        @"trackData:logTypeStr:",
        @"trackService:metric:category:extra:",
        @"trackService:status:extra:",
        @"writeRecordToDisk:",
        @"reportPerformanceData:",
    ];
    for (NSString *cls in hmdClasses) {
        DKCoolerHookVoidNoOp(mod, cls, hmdVoidSels, NO, guard);
        DKCoolerHookVoidNoOp(mod, cls, @[ @"start", @"startMonitor" ], YES, guard);
    }

    // 3. TTTracker / BDAutoTrack 本地 SQLite 事件入库静默（不碰 MSSDK / TTInstall）
    NSArray<NSString *> *trackerClasses = @[
        @"BDAutoTrack",
        @"TTTracker",
        @"TTTrackerStorageManager",
        @"TTTrackerProxy",
        @"BDAutoTrackLocalStorage",
        @"AWETracker",
    ];
    NSArray<NSString *> *trackerVoidSels = @[
        @"eventV3:params:",
        @"eventData:",
        @"eventData:isV3Format:",
        @"trackEvent:params:",
        @"insertEvent:",
        @"saveEvent:",
        @"saveEventData:",
        @"flush",
        @"startFetchHeader",
    ];
    for (NSString *cls in trackerClasses) {
        DKCoolerHookVoidNoOp(mod, cls, trackerVoidSels, YES, guard);
        DKCoolerHookVoidNoOp(mod, cls, trackerVoidSels, NO, guard);
        DKCoolerHookBoolReturn(mod, cls, @[ @"eventV3:params:", @"eventData:" ], YES, YES, guard);
        DKCoolerHookBoolReturn(mod, cls, @[ @"eventV3:params:", @"eventData:" ], NO, YES, guard);
    }
}

__attribute__((constructor))
static void DKCoolerLocalLogsInit(void) {
    DKInstallLocalLogsHooks();
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    DKInstallLocalLogsHooks();
                }];
}
