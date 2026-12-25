// DKCoolerLocalLogs.m — M2：本地日志（BDALog/AWEALog 原生 C/C++ + ObjC）、Heimdallr 高频性能采样与 TTTracker 埋点落盘静默。
//
// 实测升级（针对 1h 浸泡测试发现的 Library/alog/*/ready/*_BDALog_*.alog.iOS.1128 +11.46 MB/h 写盘）：
// 1. C/POSIX 层（fishhook open / fopen）：将写入 /Library/alog/ 下的 .alog 归档文件（排除 .mmap2 环形缓冲）
//    透明重定向至 /dev/null，返回合法 fd，零写盘、零重试、零崩溃。
// 2. ObjC 层（objc_copyClassList 动态发现）：自动扫描并 Hook 实际加载的 BDALog* / AWEALog* 日志写入与 flush 方法，
//    从源头省掉日志格式化 CPU 开销。
//
// 安全红线：
// - 严禁触碰 MSSDK / TTInstall 设备激活与风控初始化。
// - 严禁触碰 Heimdallr 崩溃修复子类（_hmd_subfix_ / HMDCrash*），仅静默高频性能采样与磁盘写盘。

#import "DKCoolerRuntime.h"
#import "fishhook.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <UIKit/UIKit.h>
#import <fcntl.h>
#import <stdarg.h>
#import <stdatomic.h>
#import <stdio.h>
#import <string.h>

#pragma mark - 1. 原生 C/C++ BDALog 写盘 /dev/null 重定向（零分配热路径）

static atomic_bool gDKCoolerSilenceLogsEnabled = false;
static atomic_uint_fast64_t gDKCoolerALogSinkCount = 0;

static int (*orig_open)(const char *path, int oflag, ...) = NULL;
static int (*orig_openat)(int fd, const char *path, int oflag, ...) = NULL;
static FILE *(*orig_fopen)(const char *filename, const char *mode) = NULL;

void DKCoolerRefreshLocalLogsFlag(void) {
    atomic_store_explicit(&gDKCoolerSilenceLogsEnabled,
                          DKPrefBool(DKKeyCoolerSilenceLocalLogs) ? true : false,
                          memory_order_relaxed);
}

uint64_t DKCoolerALogSinkHitCount(void) {
    return (uint64_t)atomic_load_explicit(&gDKCoolerALogSinkCount, memory_order_relaxed);
}

static inline BOOL DKCoolerIsALogArchivePath(const char *path) {
    if (!path || path[0] == '\0') return NO;
    // 快速排除绝大多数非日志路径（无堆分配）
    if (strstr(path, "/Library/alog/") == NULL) return NO;
    // 保留 prepare/*.mmap2.* 环形缓冲区，防止 mmap(/dev/null) 返回 ENODEV；
    // 仅拦截真正落盘的 *.alog* 归档文件（例如 ready/*_BDALog_*.alog.iOS.1128）。
    if (strstr(path, "mmap") != NULL) return NO;
    return (strstr(path, ".alog") != NULL || strstr(path, "/ready/") != NULL);
}

static int dk_hooked_open(const char *path, int oflag, ...) {
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }

    if (atomic_load_explicit(&gDKCoolerSilenceLogsEnabled, memory_order_relaxed) &&
        (oflag & (O_WRONLY | O_RDWR | O_CREAT | O_APPEND)) &&
        DKCoolerIsALogArchivePath(path)) {
        atomic_fetch_add_explicit(&gDKCoolerALogSinkCount, 1, memory_order_relaxed);
        return orig_open("/dev/null", O_RDWR);
    }

    if (oflag & O_CREAT) {
        return orig_open(path, oflag, mode);
    }
    return orig_open(path, oflag);
}

static int dk_hooked_openat(int fd, const char *path, int oflag, ...) {
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }

    if (atomic_load_explicit(&gDKCoolerSilenceLogsEnabled, memory_order_relaxed) &&
        (oflag & (O_WRONLY | O_RDWR | O_CREAT | O_APPEND)) &&
        DKCoolerIsALogArchivePath(path)) {
        atomic_fetch_add_explicit(&gDKCoolerALogSinkCount, 1, memory_order_relaxed);
        return orig_open("/dev/null", O_RDWR);
    }

    if (oflag & O_CREAT) {
        return orig_openat(fd, path, oflag, mode);
    }
    return orig_openat(fd, path, oflag);
}

static FILE *dk_hooked_fopen(const char *filename, const char *mode) {
    if (atomic_load_explicit(&gDKCoolerSilenceLogsEnabled, memory_order_relaxed) &&
        mode != NULL && strpbrk(mode, "wa+") != NULL &&
        DKCoolerIsALogArchivePath(filename)) {
        atomic_fetch_add_explicit(&gDKCoolerALogSinkCount, 1, memory_order_relaxed);
        return orig_fopen("/dev/null", mode);
    }
    return orig_fopen(filename, mode);
}

static void DKInstallALogFileSink(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        DKCoolerRefreshLocalLogsFlag();
        struct dk_rebinding rebs[3] = {
            { "open",   (void *)dk_hooked_open,   (void **)&orig_open },
            { "openat", (void *)dk_hooked_openat, (void **)&orig_openat },
            { "fopen",  (void *)dk_hooked_fopen,  (void **)&orig_fopen },
        };
        if (dk_rebind_symbols(rebs, 3) == 0) {
            DKCoolerRecordNote(@"M2-LocalLogs", @"已挂载 POSIX open/openat/fopen -> /dev/null 拦截 /Library/alog/*.alog 写盘");
        }
    });
}

#pragma mark - 2. ObjC 层动态类扫描（BDALog / AWEALog / Heimdallr / TTTracker）

static BOOL DKLocalLogsSilenced(void) {
    BOOL on = DKPrefBool(DKKeyCoolerSilenceLocalLogs);
    atomic_store_explicit(&gDKCoolerSilenceLogsEnabled, on ? true : false, memory_order_relaxed);
    return on;
}

static void DKScanAndHookALogObjCClasses(BOOL (^guard)(void)) {
    NSString *mod = @"M2-LocalLogs";
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return;

    NSUInteger hookedMethods = 0;
    for (unsigned int i = 0; i < classCount; i++) {
        const char *rawName = class_getName(classes[i]);
        if (!rawName) continue;
        // 仅扫描 BDALog / AWEALog / TTALog / BDSLog 相关类，跳过系统类与崩溃修复类
        if (strstr(rawName, "BDALog") == NULL &&
            strstr(rawName, "AWEALog") == NULL &&
            strstr(rawName, "TTALog") == NULL &&
            strstr(rawName, "BDSLog") == NULL) {
            continue;
        }
        if (strstr(rawName, "Crash") != NULL || strstr(rawName, "_hmd_subfix_") != NULL) {
            continue;
        }

        NSString *clsName = [NSString stringWithUTF8String:rawName];
        // 扫描实例方法与类方法中属于写入/刷盘的 void 方法
        for (int pass = 0; pass < 2; pass++) {
            BOOL isClassMethod = (pass == 1);
            Class targetCls = isClassMethod ? object_getClass(classes[i]) : classes[i];
            unsigned int mCount = 0;
            Method *methods = class_copyMethodList(targetCls, &mCount);
            if (!methods) continue;
            NSMutableArray<NSString *> *sels = [NSMutableArray array];
            for (unsigned int j = 0; j < mCount; j++) {
                SEL sel = method_getName(methods[j]);
                const char *selName = sel_getName(sel);
                if (!selName) continue;
                char retType[16] = {0};
                method_getReturnType(methods[j], retType, sizeof(retType));
                if (retType[0] != 'v') continue;

                // 仅匹配明确的写日志/刷盘/上传方法，避免误伤 init/dealloc/配置方法
                if (strncmp(selName, "log", 3) == 0 ||
                    strncmp(selName, "alog", 4) == 0 ||
                    strncmp(selName, "writeLog", 8) == 0 ||
                    strncmp(selName, "flush", 5) == 0 ||
                    strncmp(selName, "syncFlush", 9) == 0 ||
                    strncmp(selName, "upload", 6) == 0 ||
                    strstr(selName, "LogWithLevel:") != NULL ||
                    strstr(selName, "logWithLevel:") != NULL) {
                    [sels addObject:[NSString stringWithUTF8String:selName]];
                }
            }
            free(methods);
            if (sels.count > 0) {
                hookedMethods += DKCoolerHookVoidNoOp(mod, clsName, sels, isClassMethod, guard);
            }
        }
    }
    free(classes);

    if (hookedMethods > 0) {
        DKCoolerRecordNote(mod, [NSString stringWithFormat:@"动态扫描命中 %lu 个 BDALog/AWEALog ObjC 方法",
                                 (unsigned long)hookedMethods]);
    }
}

static void DKInstallLocalLogsHooks(void) {
    NSString *mod = @"M2-LocalLogs";
    BOOL (^guard)(void) = ^BOOL { return DKLocalLogsSilenced(); };

    // 1. POSIX 层 /dev/null 写盘拦截 + ObjC 动态类扫描
    DKInstallALogFileSink();
    DKScanAndHookALogObjCClasses(guard);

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
        @"HMDUIFrozenMonitor",
        @"HMDBatteryMonitor",
        @"HMDPageLoadMonitor",
        @"HMDNetworkMonitor",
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
