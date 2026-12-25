// DKCoolerPitaya.m — M1：Pitaya 端侧 AI 推理与特征库写入熔断（独立开关 DKKeyCoolerDisablePitaya）。
//
// 设计原则：
// 1. 全量运行时动态查找类与方法（零私有符号硬依赖），找不到类自动跳过。
// 2. 在初始化、任务执行、特征采集与包下载入口直接 no-op 返回，不抛可重试错误，杜绝重试风暴。

#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <UIKit/UIKit.h>

static BOOL DKPitayaBlocked(void) {
    return DKPrefBool(DKKeyCoolerDisablePitaya);
}

static void DKInstallPitayaHooks(void) {
    NSString *mod = @"M1-Pitaya";
    BOOL (^guard)(void) = ^BOOL { return DKPitayaBlocked(); };

    // 1. Pitaya 核心引擎初始化与任务调度
    NSArray<NSString *> *coreClasses = @[
        @"Pitaya",
        @"PTYSetup",
        @"PTYCore",
        @"PTYTaskManager",
        @"AWEPitayaManager",
        @"AWEClientAIUIBlockHelper",
    ];
    NSArray<NSString *> *coreClassVoidSels = @[
        @"setup:",
        @"setup:callback:",
        @"start",
        @"startWithConfig:",
        @"setupPitaya",
        @"setupPitayaWithConfig:",
    ];
    NSArray<NSString *> *coreInstVoidSels = @[
        @"setup:",
        @"setup:callback:",
        @"start",
        @"startWork",
        @"runTask:inputParams:runCallback:",
        @"runTask:inputParams:async:runCallback:",
        @"registerMessageHandler:callback:",
        @"registerAppLogRunEventCallback:callback:",
        @"removeMessageHandler:",
        @"removeAppLogRunEventCallback:",
        @"requestUpdateAll",
        @"requestUpdate:config:callback:",
    ];
    for (NSString *cls in coreClasses) {
        DKCoolerHookVoidNoOp(mod, cls, coreClassVoidSels, YES, guard);
        DKCoolerHookVoidNoOp(mod, cls, coreInstVoidSels, NO, guard);
        DKCoolerHookBoolReturn(mod, cls, @[ @"isReady", @"isPitayaReady" ], YES, NO, guard);
        DKCoolerHookBoolReturn(mod, cls, @[ @"isReady", @"isPitayaReady" ], NO, NO, guard);
    }

    // 2. 端侧特征工程（feature_engineering.db）与 CEP 事件引擎
    NSArray<NSString *> *featureClasses = @[
        @"PTYFeatureCenter",
        @"PTYFeatureProducer",
        @"PTYFeatureCore",
        @"PTYCEPManager",
        @"PTYApplogEventManager",
        @"AWEFeatureCenter",
        @"AWESmartFeatureCenter",
    ];
    NSArray<NSString *> *featureVoidSels = @[
        @"start",
        @"setup",
        @"setup:",
        @"onEvent:params:",
        @"onAppLogEvent:params:",
        @"registerFeatureProducer:",
        @"unregisterFeatureProducer:",
        @"collectFeature:",
        @"collectFeatureWithName:params:",
        @"runCEP:",
        @"runCEP:params:",
        @"saveFeature:value:",
        @"flush",
    ];
    for (NSString *cls in featureClasses) {
        DKCoolerHookVoidNoOp(mod, cls, featureVoidSels, NO, guard);
        DKCoolerHookVoidNoOp(mod, cls, @[ @"start", @"setup", @"setup:" ], YES, guard);
    }

    // 3. Pitaya 模型包查询与下载（直接静默跳过，避免后台拉模型与写盘）
    NSArray<NSString *> *pkgClasses = @[
        @"PTYPackageManager",
        @"PTYDownloadManager",
    ];
    NSArray<NSString *> *pkgVoidSels = @[
        @"queryPackage:callback:",
        @"downloadPackage:",
        @"downloadPackage:callback:",
        @"requestUpdate:callback:",
        @"requestUpdateAll",
    ];
    for (NSString *cls in pkgClasses) {
        DKCoolerHookVoidNoOp(mod, cls, pkgVoidSels, NO, guard);
        DKCoolerHookVoidNoOp(mod, cls, pkgVoidSels, YES, guard);
    }
}

__attribute__((constructor))
static void DKCoolerPitayaInit(void) {
    DKInstallPitayaHooks();
    // 部分 Pitaya 动态框架可能延迟加载，应用完成启动后再补扫一次（防重机制保证幂等）。
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    DKInstallPitayaHooks();
                }];
}
