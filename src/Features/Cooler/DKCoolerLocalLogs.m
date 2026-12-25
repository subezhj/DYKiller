// DKCoolerLocalLogs.m — M2：本地日志（BDALog 原生 C/C++ /dev/null 写盘静默）、Heimdallr 高频性能采样与 TTTracker 静默。
//
// 审核加固要点（P0/P1）：
// 1. fishhook 原始函数指针全部在挂载前经 dlsym(RTLD_DEFAULT, ...) 一次解析为不可变指针，
//    dk_rebind_symbols 的 replaced 全部传 NULL，杜绝 dyld 镜像加载时的无锁覆写竞态与 PAC 风险。
// 2. /dev/null 仅拦截纯写归档（O_WRONLY 且无 O_EXCL，保留 O_CLOEXEC；fopen 仅拦截 w/a 且无 +/x），
//    排除 O_RDWR / r+ 与 .mmap2 环形缓冲；openat 使用 orig_openat(AT_FDCWD, "/dev/null", ...)。
// 3. 移除危险的 objc_copyClassList 前缀通配日志扫描（杜绝误 Hook 变参 logWithFormat:、BDSLogin 或带回调方法），
//    改为显式验证的非变参白名单；且仅在开关开启时懒挂载，开关关闭时启动零开销。

#import "DKCoolerRuntime.h"
#import "fishhook.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <stdarg.h>
#import <stdatomic.h>
#import <stdio.h>
#import <string.h>

#pragma mark - 1. 原生 C/C++ BDALog 写盘 /dev/null 重定向（不可变 dlsym 指针 + 零分配热路径）

static atomic_bool gDKCoolerSilenceLogsEnabled = false;
static atomic_uint_fast64_t gDKCoolerALogSinkCount = 0;

static int (*gOrigOpen)(const char *path, int oflag, ...) = NULL;
static int (*gOrigOpenat)(int fd, const char *path, int oflag, ...) = NULL;
static FILE *(*gOrigFopen)(const char *filename, const char *mode) = NULL;

static void DKInstallLocalLogsHooksIfNeeded(void);

void DKCoolerRefreshLocalLogsFlag(void) {
    BOOL on = DKPrefBool(DKKeyCoolerSilenceLocalLogs);
    atomic_store_explicit(&gDKCoolerSilenceLogsEnabled, on ? true : false, memory_order_relaxed);
    if (on) {
        DKInstallLocalLogsHooksIfNeeded();
    }
}

uint64_t DKCoolerALogSinkHitCount(void) {
    return (uint64_t)atomic_load_explicit(&gDKCoolerALogSinkCount, memory_order_relaxed);
}

static inline BOOL DKCoolerIsALogArchivePath(const char *path) {
    if (!path || path[0] == '\0') return NO;
    if (strstr(path, "/Library/alog/") == NULL) return NO;
    // 保留 prepare/*.mmap2.* 环形缓冲区，仅拦截 ready/ 或 *.alog 归档文件。
    if (strstr(path, "mmap") != NULL) return NO;
    return (strstr(path, ".alog") != NULL || strstr(path, "/ready/") != NULL);
}

static inline BOOL DKCoolerIsWriteOnlyOpen(int oflag) {
    // 仅拦截纯写模式（O_WRONLY），排除 O_RDWR 与 O_EXCL，保留 O_CLOEXEC 语义。
    return ((oflag & O_ACCMODE) == O_WRONLY) && ((oflag & O_EXCL) == 0);
}

static inline BOOL DKCoolerIsWriteOnlyFopenMode(const char *mode) {
    if (!mode || (mode[0] != 'w' && mode[0] != 'a')) return NO;
    // 排除读写模式 '+' 与独占创建 'x'
    return (strchr(mode, '+') == NULL && strchr(mode, 'x') == NULL);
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
        DKCoolerIsWriteOnlyOpen(oflag) &&
        DKCoolerIsALogArchivePath(path)) {
        atomic_fetch_add_explicit(&gDKCoolerALogSinkCount, 1, memory_order_relaxed);
        return gOrigOpen("/dev/null", O_WRONLY | (oflag & O_CLOEXEC));
    }

    if (oflag & O_CREAT) {
        return gOrigOpen(path, oflag, mode);
    }
    return gOrigOpen(path, oflag);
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
        DKCoolerIsWriteOnlyOpen(oflag) &&
        DKCoolerIsALogArchivePath(path)) {
        atomic_fetch_add_explicit(&gDKCoolerALogSinkCount, 1, memory_order_relaxed);
        return gOrigOpenat(AT_FDCWD, "/dev/null", O_WRONLY | (oflag & O_CLOEXEC));
    }

    if (oflag & O_CREAT) {
        return gOrigOpenat(fd, path, oflag, mode);
    }
    return gOrigOpenat(fd, path, oflag);
}

static FILE *dk_hooked_fopen(const char *filename, const char *mode) {
    if (atomic_load_explicit(&gDKCoolerSilenceLogsEnabled, memory_order_relaxed) &&
        DKCoolerIsWriteOnlyFopenMode(mode) &&
        DKCoolerIsALogArchivePath(filename)) {
        atomic_fetch_add_explicit(&gDKCoolerALogSinkCount, 1, memory_order_relaxed);
        return gOrigFopen("/dev/null", mode);
    }
    return gOrigFopen(filename, mode);
}

static void DKInstallALogFileSink(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // P0-1：预先经 dlsym 解析不可变原始函数指针，replaced 全部传 NULL 杜绝竞态覆写。
        gOrigOpen   = (int (*)(const char *, int, ...))dlsym(RTLD_DEFAULT, "open");
        gOrigOpenat = (int (*)(int, const char *, int, ...))dlsym(RTLD_DEFAULT, "openat");
        gOrigFopen  = (FILE *(*)(const char *, const char *))dlsym(RTLD_DEFAULT, "fopen");

        struct dk_rebinding rebs[3];
        size_t count = 0;
        if (gOrigOpen) {
            rebs[count++] = (struct dk_rebinding){ "open", (void *)dk_hooked_open, NULL };
        }
        if (gOrigOpenat) {
            rebs[count++] = (struct dk_rebinding){ "openat", (void *)dk_hooked_openat, NULL };
        }
        if (gOrigFopen) {
            rebs[count++] = (struct dk_rebinding){ "fopen", (void *)dk_hooked_fopen, NULL };
        }
        if (count > 0 && dk_rebind_symbols(rebs, count) == 0) {
            DKCoolerRecordNote(@"M2-LocalLogs",
                [NSString stringWithFormat:@"已挂载 POSIX /dev/null 拦截 (%zu 符号，不可变 dlsym)", count]);
        }
    });
}

#pragma mark - 2. 显式非变参 ObjC 白名单（ALog / Heimdallr / TTTracker）

static BOOL DKLocalLogsSilenced(void) {
    return atomic_load_explicit(&gDKCoolerSilenceLogsEnabled, memory_order_relaxed);
}

static void DKInstallLocalLogsHooksIfNeeded(void) {
    if (!DKPrefBool(DKKeyCoolerSilenceLocalLogs)) return;
    atomic_store_explicit(&gDKCoolerSilenceLogsEnabled, true, memory_order_relaxed);

    NSString *mod = @"M2-LocalLogs";
    BOOL (^guard)(void) = ^BOOL { return DKLocalLogsSilenced(); };

    // 1. POSIX 层 /dev/null 写盘拦截（拦截全部 C/C++ BDALog v2 归档写入）
    DKInstallALogFileSink();

    // 2. 显式验证的非变参、无回调 ALog 刷盘方法（不再做前缀通配扫描）
    NSArray<NSString *> *alogClasses = @[
        @"BDALog",
        @"BDALogManager",
        @"AWEALog",
        @"TTALog",
    ];
    NSArray<NSString *> *alogSafeSels = @[
        @"flush",
        @"flushAsync",
        @"syncFlush",
        @"writeLog:",
    ];
    for (NSString *cls in alogClasses) {
        DKCoolerHookVoidNoOp(mod, cls, alogSafeSels, YES, guard);
        DKCoolerHookVoidNoOp(mod, cls, alogSafeSels, NO, guard);
    }

    // 3. Heimdallr 高频性能/卡顿采样与磁盘归档（严格排除 Crash / OOM / Protector / SafeMode）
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
        // 子 SDK (1792) 额外开启的重度监控模块（保留 Crash / OOM / Protector / SafeMode）
        @"HMDLeaksFinder",
        @"HMDMemoryLeakDetector",
        @"HMDMemoryGraphMonitor",
        @"HMDMemoryGraphGenerator",
        @"HMDZombieMonitor",
        @"HMDZombieTracker",
        @"HMDImageMonitor",
        @"HMDImageTracker",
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

    // 4. TTTracker / BDAutoTrack 本地 SQLite 事件入库静默（不碰 MSSDK / TTInstall）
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
    // 开关关闭时启动期完全零开销，不执行 fishhook 与任何类扫描。
    if (DKPrefBool(DKKeyCoolerSilenceLocalLogs)) {
        DKInstallLocalLogsHooksIfNeeded();
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
                        DKInstallLocalLogsHooksIfNeeded();
                    }];
    }
}
