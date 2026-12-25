// DKCoolerPerfProfiler.m — M7：轻量级性能分析器实现（schema v1，严格遵守零开销 OFF 与安全红线）。

#import "DKCoolerPerfProfiler.h"
#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <UIKit/UIKit.h>
#import <dirent.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <pthread.h>
#import <stdatomic.h>
#import <string.h>
#import <sys/resource.h>
#import <sys/stat.h>
#import <unistd.h>

#pragma mark - 常量与进程内状态（无 __attribute__((constructor))，冷启动恒 OFF）

static const NSUInteger kDKPerfMaxThreadsPerTick   = 512;
static const NSUInteger kDKPerfMaxWindows          = 60;
static const NSUInteger kDKPerfMaxMinutes          = 60;
static const NSUInteger kDKPerfMaxEvents           = 64;
static const NSUInteger kDKPerfMaxDirEntries       = 64;
static const uint64_t   kDKPerfDirBudgetNs         = 3000000ULL;    // 3 ms
static const uint64_t   kDKPerfTickBudgetUs        = 10000ULL;      // 10 ms
static const NSUInteger kDKPerfMaxReportBytes      = 250U * 1024U;  // 250 KiB (< 256 KiB)
static const uint64_t   kDKPerfBaseIntervalSec     = 10ULL;
static const uint64_t   kDKPerfSlowIntervalSec     = 20ULL;
static const uint64_t   kDKPerfBaselineDelaySec    = 5ULL;

typedef int (*DKProcPidRusageFn)(int pid, int flavor, rusage_info_t *buffer);

static atomic_bool gDKPerfEnabled        = false;
static atomic_bool gDKPerfStopping       = false;
static atomic_bool gDKPerfResigned       = false;
static atomic_uint_fast64_t gDKPerfGen   = 0;

// 主线程心跳（最多 1 个未完成，仅写原子单调时间戳，禁止 dispatch_sync）
static atomic_bool gDKMainHBInFlight     = false;
static atomic_uint_fast64_t gDKMainHBSentNs = 0;

static uint64_t DKMachNowNs(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    uint64_t t = mach_absolute_time();
    if (tb.denom == 0) return t;
    return (uint64_t)(((__uint128_t)t * (__uint128_t)tb.numer) / (__uint128_t)tb.denom);
}

#pragma mark - 线程采样数据结构（仅存 C 数值，清理 Mach 资源后再转 ObjC/JSON）

typedef struct {
    uint64_t tid;
    uint64_t cpu_us;
    uint64_t sample_ns;
    int32_t  run_state;
    int32_t  suspend_count;
    int32_t  cpu_usage_scaled; // 0..TH_USAGE_SCALE
    BOOL     is_self_worker;
    char     raw_name[64];
} DKThreadRawSample;

typedef struct {
    BOOL     valid;
    BOOL     partial;
    uint64_t bytes;
    uint32_t files;
    uint32_t subdirs;
} DKDirStat;

#pragma mark - 会话对象（独占于串行 utility 队列）

@interface DKPerfSession : NSObject
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSString *startUTC;
@property (nonatomic, assign) uint64_t startNs;
@property (nonatomic, assign) uint64_t intervalSec;
@property (nonatomic, assign) NSUInteger overBudgetStreak;
@property (nonatomic, assign) NSUInteger threadCursor;

// 上一窗基线
@property (nonatomic, assign) BOOL hasBaseline;
@property (nonatomic, assign) uint64_t lastTickNs;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *prevThreadMap; // tid -> @[cpu_us, sample_ns]
@property (nonatomic, assign) BOOL hasPrevRusage;
@property (nonatomic, assign) uint64_t prevDiskWritten;
@property (nonatomic, assign) uint64_t prevIdleWkups;
@property (nonatomic, assign) uint64_t prevIntrWkups;
@property (nonatomic, assign) uint64_t prevUserNs;
@property (nonatomic, assign) uint64_t prevSysNs;
@property (nonatomic, assign) uint64_t prevALogHits;
@property (nonatomic, assign) uint64_t prevForestHits;

// 60s 目录采样与分钟聚合
@property (nonatomic, assign) uint64_t lastDirTickNs;
@property (nonatomic, assign) DKDirStat prevReadyStat;
@property (nonatomic, assign) DKDirStat prevHmdStat;
@property (nonatomic, assign) uint64_t minuteStartNs;
@property (nonatomic, assign) double minCpuSum;
@property (nonatomic, assign) double minCpuPeak;
@property (nonatomic, assign) NSUInteger minCpuCount;
@property (nonatomic, assign) uint64_t minFootprintLast;
@property (nonatomic, assign) uint64_t minFootprintPeak;
@property (nonatomic, assign) uint64_t minDiskDelta;
@property (nonatomic, assign) uint64_t minWkupDelta;
@property (nonatomic, assign) uint64_t minALogDelta;
@property (nonatomic, assign) uint64_t minForestDelta;

// 报警状态机
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *hotStreak;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *spinStreak;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *coolStreak;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *activeHotTids;
@property (nonatomic, assign) NSUInteger diskBurstStreak;
@property (nonatomic, assign) NSUInteger openStormStreak;
@property (nonatomic, strong) NSMutableArray<NSArray<NSNumber *> *> *rollingForest60s; // @[ts_sec, delta]
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *lastEventMinute;

// 脱敏映射表
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *anonNames;

// 输出环形缓冲
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *windows;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *minutes;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *events;
@property (nonatomic, assign) uint64_t errorCount;
@property (nonatomic, assign) uint64_t droppedCount;
@property (nonatomic, assign) uint64_t exportBytes;
@property (nonatomic, assign) uint64_t lastTickCostUs;
@property (nonatomic, copy) NSString *lastExportPath;
@end

@implementation DKPerfSession
- (instancetype)initWithGeneration:(uint64_t)gen {
    if ((self = [super init])) {
        _generation = gen;
        _sessionID = [[NSUUID UUID].UUIDString substringToIndex:8];
        NSDateFormatter *iso = [[NSDateFormatter alloc] init];
        iso.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        iso.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
        iso.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
        _startUTC = [iso stringFromDate:[NSDate date]] ?: @"";
        _startNs = DKMachNowNs();
        _intervalSec = kDKPerfBaseIntervalSec;
        _minuteStartNs = _startNs;
        _prevThreadMap = [NSMutableDictionary dictionary];
        _hotStreak = [NSMutableDictionary dictionary];
        _spinStreak = [NSMutableDictionary dictionary];
        _coolStreak = [NSMutableDictionary dictionary];
        _activeHotTids = [NSMutableSet set];
        _rollingForest60s = [NSMutableArray array];
        _lastEventMinute = [NSMutableDictionary dictionary];
        _anonNames = [NSMutableDictionary dictionary];
        _windows = [NSMutableArray array];
        _minutes = [NSMutableArray array];
        _events = [NSMutableArray array];
    }
    return self;
}
@end

// 全局控制器状态（受主线程开关序列与串行队列保护）
static dispatch_queue_t  gDKPerfQueue = nil;
static dispatch_source_t gDKPerfTimer = nil;
static DKPerfSession    *gDKPerfSession = nil;
static id                gDKObsActive = nil;
static id                gDKObsResign = nil;

#pragma mark - 脱敏名称允许列表（不写 URL、参数、路径或用户标识）

static NSString *DKSanitizeThreadName(DKPerfSession *session, const char *raw) {
    if (!raw || raw[0] == '\0') return @"unknown";
    size_t len = strnlen(raw, 48);
    NSString *name = [[NSString alloc] initWithBytes:raw length:len encoding:NSUTF8StringEncoding];
    if (!name.length) return @"unknown";

    static NSArray<NSString *> *allowPrefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowPrefixes = @[
            @"com.apple.", @"com.bytedance.", @"com.dykiller.",
            @"BDALog", @"TT", @"AWE", @"IES", @"Pitaya", @"PTY",
            @"Lynx", @"HMD", @"Chromium", @"Cronet", @"AV", @"Audio",
            @"Media", @"Metal", @"CVDisplayLink", @"GCD", @"JavaScript",
            @"Forest", @"BDX", @"BDP", @"main",
        ];
    });
    for (NSString *prefix in allowPrefixes) {
        if ([name hasPrefix:prefix]) {
            return name;
        }
    }
    NSString *mapped = session.anonNames[name];
    if (!mapped) {
        mapped = [NSString stringWithFormat:@"thread_%lu", (unsigned long)(session.anonNames.count + 1)];
        if (session.anonNames.count < 256) {
            session.anonNames[name] = mapped;
        }
    }
    return mapped;
}

#pragma mark - 逐级 O_NOFOLLOW 目录只读快照（仅 Library/alog/default/ready 与 Library/Heimdallr）

static int DKOpenDirNoFollowChain(NSString *rootPath, NSArray<NSString *> *components) {
    int cur = open(rootPath.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    if (cur < 0) return -1;
    for (NSString *comp in components) {
        int next = openat(cur, comp.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        close(cur);
        if (next < 0) return -1;
        cur = next;
    }
    return cur;
}

static DKDirStat DKInspectDirBounded(NSString *home, NSArray<NSString *> *components) {
    DKDirStat st = {0};
    uint64_t startNs = DKMachNowNs();
    int dirfd = DKOpenDirNoFollowChain(home, components);
    if (dirfd < 0) {
        st.partial = YES;
        return st;
    }
    DIR *dir = fdopendir(dirfd);
    if (!dir) {
        close(dirfd);
        st.partial = YES;
        return st;
    }
    st.valid = YES;
    NSUInteger seen = 0;
    struct dirent *ent = NULL;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (seen >= kDKPerfMaxDirEntries || (DKMachNowNs() - startNs) >= kDKPerfDirBudgetNs) {
            st.partial = YES;
            break;
        }
        seen++;
        struct stat sb;
        if (fstatat(dirfd, ent->d_name, &sb, AT_SYMLINK_NOFOLLOW) != 0) {
            st.partial = YES;
            continue;
        }
        if (S_ISREG(sb.st_mode)) {
            st.files++;
            if (sb.st_size > 0) st.bytes += (uint64_t)sb.st_size;
        } else if (S_ISDIR(sb.st_mode)) {
            st.subdirs++;
        }
    }
    closedir(dir); // 同时关闭 dirfd
    return st;
}

#pragma mark - 原子安全导出 Documents/DYKillerPerf/perf_report.json（逐级拒绝 symlink + <= 250 KiB）

static BOOL DKWriteAllFD(int fd, const uint8_t *buf, size_t len) {
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, buf + written, len - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (n == 0) return NO;
        written += (size_t)n;
    }
    return YES;
}

static BOOL DKExportReportJSON(DKPerfSession *session, NSString **pathOut) {
    NSString *home = NSHomeDirectory();
    if (!home.length) return NO;

    // 仅允许 Documents/DYKillerPerf/perf_report.json，逐级拒绝符号链接
    int homeFD = open(home.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    if (homeFD < 0) return NO;

    int docsFD = openat(homeFD, "Documents", O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    close(homeFD);
    if (docsFD < 0) return NO;

    if (mkdirat(docsFD, "DYKillerPerf", 0700) != 0 && errno != EEXIST) {
        close(docsFD);
        return NO;
    }
    int perfFD = openat(docsFD, "DYKillerPerf", O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    close(docsFD);
    if (perfFD < 0) return NO;

    // 构建 schema v1 字典，若超过 250 KiB 依次淘汰最旧细窗 -> 事件 -> 分钟记录并重编码
    NSDictionary * (^buildPayload)(NSArray *, NSArray *, NSArray *) = ^NSDictionary *(NSArray *wins, NSArray *evts, NSArray *mins) {
        return @{
            @"schema": @1,
            @"build": DK_VERSION,
            @"session": session.sessionID ?: @"",
            @"startUTC": session.startUTC ?: @"",
            @"units": @{ @"cpu": @"pct_single_core", @"mem": @"bytes", @"disk": @"bytes", @"time": @"us" },
            @"switches": @{
                @"pitaya": @(DKPrefBool(DKKeyCoolerDisablePitaya)),
                @"local_logs": @(DKPrefBool(DKKeyCoolerSilenceLocalLogs)),
                @"hw_decode": @(DKPrefBool(DKKeyCoolerPreferHardwareDecode)),
                @"preload_limit": @(DKPrefBool(DKKeyCoolerLimitPreload)),
                @"forest_junk": @(DKPrefBool(DKKeyCoolerFilterGeckoChannels)),
                @"forest_groupon": @(DKPrefBool(DKKeyCoolerFilterGrouponPreload)),
                @"effect_sdk": @(DKPrefBool(DKKeyCoolerBlockEffectSDK)),
                @"auto_clean": @(DKPrefBool(DKKeyCoolerAutoCleanStorage)),
            },
            @"coverage": @{
                @"alog_sink": DKPrefBool(DKKeyCoolerSilenceLocalLogs) ? @"active" : @"unknown",
                @"forest_filter": (DKPrefBool(DKKeyCoolerFilterGeckoChannels) || DKPrefBool(DKKeyCoolerFilterGrouponPreload)) ? @"active" : @"unknown",
                @"heimdallr_subdirs": @"uncovered",
            },
            @"errors": @(session.errorCount),
            @"dropped": @(session.droppedCount),
            @"export_bytes": @(session.exportBytes),
            @"tick_cost_us": @(session.lastTickCostUs),
            @"minutes": mins,
            @"windows": wins,
            @"events": evts,
        };
    };

    NSMutableArray *wins = [session.windows mutableCopy];
    NSMutableArray *evts = [session.events mutableCopy];
    NSMutableArray *mins = [session.minutes mutableCopy];
    NSData *jsonData = nil;

    for (int attempt = 0; attempt < 16; attempt++) {
        NSDictionary *payload = buildPayload(wins, evts, mins);
        jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
        if (jsonData && jsonData.length <= kDKPerfMaxReportBytes) break;
        if (wins.count > 0) {
            NSUInteger drop = MAX((NSUInteger)1, wins.count / 2);
            [wins removeObjectsInRange:NSMakeRange(0, drop)];
            session.droppedCount += drop;
        } else if (evts.count > 0) {
            NSUInteger drop = MAX((NSUInteger)1, evts.count / 2);
            [evts removeObjectsInRange:NSMakeRange(0, drop)];
            session.droppedCount += drop;
        } else if (mins.count > 0) {
            NSUInteger drop = MAX((NSUInteger)1, mins.count / 2);
            [mins removeObjectsInRange:NSMakeRange(0, drop)];
            session.droppedCount += drop;
        } else {
            break;
        }
    }

    if (!jsonData || jsonData.length > kDKPerfMaxReportBytes) {
        NSDictionary *fallback = @{
            @"schema": @1,
            @"session": session.sessionID ?: @"",
            @"error": @"report_budget_exceeded",
            @"errors": @(session.errorCount),
        };
        jsonData = [NSJSONSerialization dataWithJSONObject:fallback options:0 error:nil];
    }
    if (!jsonData) {
        close(perfFD);
        return NO;
    }

    char tmpName[64];
    snprintf(tmpName, sizeof(tmpName), ".perf_%llu_%u.tmp",
             (unsigned long long)session.generation, (unsigned int)arc4random());
    int tmpFD = openat(perfFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (tmpFD < 0) {
        close(perfFD);
        return NO;
    }

    BOOL ok = DKWriteAllFD(tmpFD, (const uint8_t *)jsonData.bytes, jsonData.length);
    if (close(tmpFD) != 0) ok = NO;

    if (ok) {
        if (renameat(perfFD, tmpName, perfFD, "perf_report.json") != 0) {
            ok = NO;
            unlinkat(perfFD, tmpName, 0);
        }
    } else {
        unlinkat(perfFD, tmpName, 0);
    }
    close(perfFD);

    if (ok) {
        session.exportBytes += (uint64_t)jsonData.length;
        NSString *fullPath = [home stringByAppendingPathComponent:@"Documents/DYKillerPerf/perf_report.json"];
        session.lastExportPath = fullPath;
        if (pathOut) *pathOut = fullPath;
    }
    return ok;
}

#pragma mark - 报警事件记录（同类每分钟合并，保留峰值/首次/末次）

static void DKRecordEvent(DKPerfSession *session, NSString *kind, double peakVal, NSDictionary *extra) {
    uint64_t relSec = (DKMachNowNs() - session.startNs) / 1000000000ULL;
    uint64_t minBucket = relSec / 60ULL;
    NSNumber *prevMin = session.lastEventMinute[kind];

    if (prevMin && prevMin.unsignedLongLongValue == minBucket && session.events.count > 0) {
        for (NSInteger i = (NSInteger)session.events.count - 1; i >= 0; i--) {
            NSDictionary *existing = session.events[i];
            if ([existing[@"kind"] isEqualToString:kind]) {
                NSMutableDictionary *mut = [existing mutableCopy];
                double oldPeak = [mut[@"peak"] doubleValue];
                mut[@"peak"] = @(MAX(oldPeak, peakVal));
                mut[@"last_s"] = @(relSec);
                mut[@"count"] = @([mut[@"count"] unsignedIntegerValue] + 1);
                session.events[i] = [mut copy];
                return;
            }
        }
    }

    session.lastEventMinute[kind] = @(minBucket);
    NSMutableDictionary *evt = [@{
        @"kind": kind,
        @"first_s": @(relSec),
        @"last_s": @(relSec),
        @"peak": @(round(peakVal * 10.0) / 10.0),
        @"count": @1,
    } mutableCopy];
    if (extra) [evt addEntriesFromDictionary:extra];
    [session.events addObject:[evt copy]];
    if (session.events.count > kDKPerfMaxEvents) {
        [session.events removeObjectAtIndex:0];
        session.droppedCount++;
    }
}

#pragma mark - 单次低频采样 Tick（仅在串行 utility 队列执行，严禁挂起主线程）

static void DKRescheduleTimerLocked(DKPerfSession *session, uint64_t delaySec);

static void DKPerformSampleTick(DKPerfSession *session) {
    @autoreleasepool {
        if (!session || session.generation != atomic_load_explicit(&gDKPerfGen, memory_order_acquire)) return;
        if (atomic_load_explicit(&gDKPerfResigned, memory_order_acquire)) return;

        uint64_t tickStartNs = DKMachNowNs();
        double dtSec = session.hasBaseline ? ((double)(tickStartNs - session.lastTickNs) / 1e9) : 0.0;
        double maxValidInterval = (double)session.intervalSec * 2.5;
        BOOL continuous = session.hasBaseline && (dtSec >= 1.0) && (dtSec <= maxValidInterval);

        // 1. 线程采样：先纯 C 采集，再统一释放全部 Mach port 与 VM，最后才做 ObjC 编码
        thread_act_array_t threadList = NULL;
        mach_msg_type_number_t threadCount = 0;
        kern_return_t kr = task_threads(mach_task_self(), &threadList, &threadCount);

        DKThreadRawSample *rawSamples = NULL;
        NSUInteger sampledCount = 0;
        BOOL threadPartial = NO;

        if (kr == KERN_SUCCESS && threadList != NULL && threadCount > 0) {
            mach_port_t selfPort = pthread_mach_thread_np(pthread_self()); // 借用端口，不释放
            NSUInteger toScan = (threadCount > kDKPerfMaxThreadsPerTick) ? kDKPerfMaxThreadsPerTick : (NSUInteger)threadCount;
            if (threadCount > kDKPerfMaxThreadsPerTick) threadPartial = YES;

            rawSamples = (DKThreadRawSample *)calloc(toScan, sizeof(DKThreadRawSample));
            NSUInteger startIdx = (threadCount > 0) ? (session.threadCursor % threadCount) : 0;

            if (rawSamples) {
                for (NSUInteger k = 0; k < toScan; k++) {
                    if (atomic_load_explicit(&gDKPerfResigned, memory_order_relaxed)) {
                        threadPartial = YES;
                        break;
                    }
                    NSUInteger idx = (startIdx + k) % threadCount;
                    thread_act_t th = threadList[idx];
                    if (th == MACH_PORT_NULL) continue;

                    thread_basic_info_data_t bi;
                    mach_msg_type_number_t biCount = THREAD_BASIC_INFO_COUNT;
                    if (thread_info(th, THREAD_BASIC_INFO, (thread_info_t)&bi, &biCount) != KERN_SUCCESS ||
                        biCount < THREAD_BASIC_INFO_COUNT) {
                        continue;
                    }
                    if (bi.flags & TH_FLAGS_IDLE) continue;

                    thread_identifier_info_data_t idInfo;
                    mach_msg_type_number_t idCount = THREAD_IDENTIFIER_INFO_COUNT;
                    if (thread_info(th, THREAD_IDENTIFIER_INFO, (thread_info_t)&idInfo, &idCount) != KERN_SUCCESS ||
                        idCount < THREAD_IDENTIFIER_INFO_COUNT) {
                        continue;
                    }

                    uint64_t nowNs = DKMachNowNs();
                    DKThreadRawSample *s = &rawSamples[sampledCount++];
                    s->tid = idInfo.thread_id;
                    s->cpu_us = 1000000ULL * ((uint64_t)bi.user_time.seconds + (uint64_t)bi.system_time.seconds)
                              + (uint64_t)bi.user_time.microseconds + (uint64_t)bi.system_time.microseconds;
                    s->sample_ns = nowNs;
                    s->run_state = bi.run_state;
                    s->suspend_count = bi.suspend_count;
                    s->cpu_usage_scaled = bi.cpu_usage;
                    s->is_self_worker = (th == selfPort);

                    // 跨线程名称仅读 THREAD_EXTENDED_INFO.pth_name，绝不调用 pthread_from_mach_thread_np
                    thread_extended_info_data_t extInfo;
                    mach_msg_type_number_t extCount = THREAD_EXTENDED_INFO_COUNT;
                    if (thread_info(th, THREAD_EXTENDED_INFO, (thread_info_t)&extInfo, &extCount) == KERN_SUCCESS &&
                        extCount >= THREAD_EXTENDED_INFO_COUNT) {
                        strlcpy(s->raw_name, extInfo.pth_name, sizeof(s->raw_name));
                    }
                }
            }
            if (threadPartial) {
                session.threadCursor = (startIdx + toScan) % threadCount;
            } else {
                session.threadCursor = 0;
            }

            // 统一释放原始 n 个线程端口与 vm 数组（无论取消/失败/截断均必执行）
            for (mach_msg_type_number_t i = 0; i < threadCount; i++) {
                if (threadList[i] != MACH_PORT_NULL) {
                    (void)mach_port_deallocate(mach_task_self(), threadList[i]);
                }
            }
            (void)vm_deallocate(mach_task_self(), (vm_address_t)threadList, (vm_size_t)threadCount * sizeof(thread_act_t));
        } else {
            session.errorCount++;
            continuous = NO;
            if (threadList != NULL) {
                (void)vm_deallocate(mach_task_self(), (vm_address_t)threadList, (vm_size_t)threadCount * sizeof(thread_act_t));
            }
        }

        // 2. 计算逐线程 ΔCPU 并筛选 Top 5（仅保留本轮存活 tid）
        NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *nextThreadMap = [NSMutableDictionary dictionaryWithCapacity:sampledCount];
        NSMutableArray<NSDictionary *> *topCandidates = [NSMutableArray array];
        double sumThreadCpuPct = 0.0;

        for (NSUInteger i = 0; i < sampledCount; i++) {
            DKThreadRawSample *s = &rawSamples[i];
            NSNumber *tidKey = @(s->tid);
            nextThreadMap[tidKey] = @[ @(s->cpu_us), @(s->sample_ns) ];

            double deltaPct = -1.0;
            if (continuous) {
                NSArray<NSNumber *> *prev = session.prevThreadMap[tidKey];
                if (prev.count == 2) {
                    uint64_t prevCpu = prev[0].unsignedLongLongValue;
                    uint64_t prevNs  = prev[1].unsignedLongLongValue;
                    if (s->cpu_us >= prevCpu && s->sample_ns > prevNs) {
                        double dWallUs = (double)(s->sample_ns - prevNs) / 1000.0;
                        if (dWallUs > 1000.0) {
                            deltaPct = 100.0 * (double)(s->cpu_us - prevCpu) / dWallUs;
                            sumThreadCpuPct += deltaPct;
                        }
                    }
                }
            }
            double kernPct = 100.0 * (double)s->cpu_usage_scaled / (double)TH_USAGE_SCALE;

            // 持续热点 / 自旋报警状态机
            if (deltaPct >= 0.0 && !s->is_self_worker) {
                if (deltaPct >= 70.0) {
                    NSUInteger hs = [session.hotStreak[tidKey] unsignedIntegerValue] + 1;
                    session.hotStreak[tidKey] = @(hs);
                    session.coolStreak[tidKey] = @0;
                    if (hs >= 3) {
                        [session.activeHotTids addObject:tidKey];
                        DKRecordEvent(session, @"hot_thread", deltaPct, @{ @"tid": [NSString stringWithFormat:@"%llu", s->tid] });
                    }
                } else if (deltaPct < 40.0) {
                    session.hotStreak[tidKey] = @0;
                    NSUInteger cs = [session.coolStreak[tidKey] unsignedIntegerValue] + 1;
                    session.coolStreak[tidKey] = @(cs);
                    if (cs >= 2) [session.activeHotTids removeObject:tidKey];
                }
                if (deltaPct >= 90.0 && s->run_state == TH_STATE_RUNNING) {
                    NSUInteger ss = [session.spinStreak[tidKey] unsignedIntegerValue] + 1;
                    session.spinStreak[tidKey] = @(ss);
                    if (ss >= 3) {
                        DKRecordEvent(session, @"spin_candidate", deltaPct, @{ @"tid": [NSString stringWithFormat:@"%llu", s->tid] });
                    }
                } else {
                    session.spinStreak[tidKey] = @0;
                }
            }

            double sortKey = (deltaPct >= 0.0) ? deltaPct : kernPct;
            if (sortKey >= 1.0 || topCandidates.count < 5) {
                [topCandidates addObject:@{
                    @"tid": [NSString stringWithFormat:@"%llu", s->tid],
                    @"name": DKSanitizeThreadName(session, s->raw_name),
                    @"queue": [NSNull null],
                    @"cpu_pct": (deltaPct >= 0.0) ? @(round(deltaPct * 10.0) / 10.0) : [NSNull null],
                    @"kern_pct": @(round(kernPct * 10.0) / 10.0),
                    @"state": @(s->run_state),
                    @"self": @(s->is_self_worker),
                    @"_k": @(sortKey),
                }];
            }
        }
        if (rawSamples) free(rawSamples);
        session.prevThreadMap = nextThreadMap;

        [topCandidates sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            double ka = [a[@"_k"] doubleValue], kb = [b[@"_k"] doubleValue];
            if (ka != kb) return (ka > kb) ? NSOrderedAscending : NSOrderedDescending;
            return NSOrderedSame;
        }];
        NSMutableArray<NSDictionary *> *top5 = [NSMutableArray arrayWithCapacity:5];
        for (NSUInteger i = 0; i < MIN((NSUInteger)5, topCandidates.count); i++) {
            NSMutableDictionary *d = [topCandidates[i] mutableCopy];
            [d removeObjectForKey:@"_k"];
            [top5 addObject:[d copy]];
        }

        // 3. 进程内存（TASK_VM_INFO）
        task_vm_info_data_t vmInfo;
        mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
        NSNumber *footprintNum = nil, *compressedNum = nil, *internalNum = nil;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &vmCount) == KERN_SUCCESS) {
            if (vmCount >= TASK_VM_INFO_REV1_COUNT) {
                footprintNum = @(vmInfo.phys_footprint);
                compressedNum = @(vmInfo.compressed);
                internalNum = @(vmInfo.internal);
            }
        }

        // 4. 进程磁盘写/唤醒/CPU（proc_pid_rusage V4 优先，回退 V2）
        static DKProcPidRusageFn rusageFn = NULL;
        static dispatch_once_t rOnce;
        dispatch_once(&rOnce, ^{ rusageFn = (DKProcPidRusageFn)dlsym(RTLD_DEFAULT, "proc_pid_rusage"); });

        BOOL rusageOK = NO;
        uint64_t curDisk = 0, curIdle = 0, curIntr = 0, curUserNs = 0, curSysNs = 0;
        if (rusageFn) {
            struct rusage_info_v4 ri4;
            memset(&ri4, 0, sizeof(ri4));
            if (rusageFn(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&ri4) == 0) {
                rusageOK = YES;
                curDisk   = ri4.ri_diskio_byteswritten;
                curIdle   = ri4.ri_pkg_idle_wkups;
                curIntr   = ri4.ri_interrupt_wkups;
                curUserNs = ri4.ri_user_time;
                curSysNs  = ri4.ri_system_time;
            } else {
                struct rusage_info_v2 ri2;
                memset(&ri2, 0, sizeof(ri2));
                if (rusageFn(getpid(), RUSAGE_INFO_V2, (rusage_info_t *)&ri2) == 0) {
                    rusageOK = YES;
                    curDisk   = ri2.ri_diskio_byteswritten;
                    curIdle   = ri2.ri_pkg_idle_wkups;
                    curIntr   = ri2.ri_interrupt_wkups;
                    curUserNs = ri2.ri_user_time;
                    curSysNs  = ri2.ri_system_time;
                }
            }
        }

        NSNumber *procCpuPct = nil, *diskDeltaNum = nil, *wkupDeltaNum = nil;
        if (rusageOK) {
            if (continuous && session.hasPrevRusage &&
                curDisk >= session.prevDiskWritten &&
                curUserNs >= session.prevUserNs &&
                curSysNs >= session.prevSysNs) {
                uint64_t dDisk = curDisk - session.prevDiskWritten;
                uint64_t dWkup = (curIdle >= session.prevIdleWkups ? curIdle - session.prevIdleWkups : 0)
                               + (curIntr >= session.prevIntrWkups ? curIntr - session.prevIntrWkups : 0);
                double pCpu = 100.0 * (double)((curUserNs - session.prevUserNs) + (curSysNs - session.prevSysNs)) / (dtSec * 1e9);
                procCpuPct = @(round(pCpu * 10.0) / 10.0);
                diskDeltaNum = @(dDisk);
                wkupDeltaNum = @(dWkup);

                session.minDiskDelta += dDisk;
                session.minWkupDelta += dWkup;

                if ((double)dDisk / dtSec >= (double)(1024ULL * 1024ULL)) {
                    session.diskBurstStreak++;
                    if (session.diskBurstStreak >= 2) {
                        DKRecordEvent(session, @"disk_write_burst", (double)dDisk / dtSec, nil);
                    }
                } else {
                    session.diskBurstStreak = 0;
                }
            }
            session.hasPrevRusage = YES;
            session.prevDiskWritten = curDisk;
            session.prevIdleWkups = curIdle;
            session.prevIntrWkups = curIntr;
            session.prevUserNs = curUserNs;
            session.prevSysNs = curSysNs;
        }

        // 5. Hook 计数器差分（只读，不重置）
        uint64_t curALog = DKCoolerALogSinkHitCount();
        uint64_t curForest = DKCoolerForestBlockedHitCount();
        uint64_t dALog = (continuous && curALog >= session.prevALogHits) ? (curALog - session.prevALogHits) : 0;
        uint64_t dForest = (continuous && curForest >= session.prevForestHits) ? (curForest - session.prevForestHits) : 0;
        session.prevALogHits = curALog;
        session.prevForestHits = curForest;
        session.minALogDelta += dALog;
        session.minForestDelta += dForest;

        if (continuous && dtSec > 0.0) {
            if ((double)dALog / dtSec >= 100.0) {
                session.openStormStreak++;
                if (session.openStormStreak >= 2) {
                    DKRecordEvent(session, @"open_storm", (double)dALog / dtSec, nil);
                }
            } else {
                session.openStormStreak = 0;
            }
            uint64_t nowSec = tickStartNs / 1000000000ULL;
            if (dForest > 0) {
                [session.rollingForest60s addObject:@[ @(nowSec), @(dForest) ]];
            }
            uint64_t f60 = 0;
            NSMutableArray *kept = [NSMutableArray array];
            for (NSArray<NSNumber *> *pair in session.rollingForest60s) {
                if (nowSec >= pair[0].unsignedLongLongValue && (nowSec - pair[0].unsignedLongLongValue) <= 60ULL) {
                    [kept addObject:pair];
                    f60 += pair[1].unsignedLongLongValue;
                }
            }
            session.rollingForest60s = kept;
            if (f60 > 10) {
                DKRecordEvent(session, @"filter_high_rate", (double)f60, @{ @"hint": @"consider_disabling_m4" });
            }
        }

        // 6. 可选主线程异步心跳（最多 1 个未完成，绝不阻塞）
        NSNumber *mainPendingMs = nil;
        if (atomic_load_explicit(&gDKMainHBInFlight, memory_order_acquire)) {
            uint64_t sent = atomic_load_explicit(&gDKMainHBSentNs, memory_order_relaxed);
            if (tickStartNs > sent) {
                mainPendingMs = @((tickStartNs - sent) / 1000000ULL);
            }
        } else {
            atomic_store_explicit(&gDKMainHBSentNs, tickStartNs, memory_order_relaxed);
            atomic_store_explicit(&gDKMainHBInFlight, true, memory_order_release);
            dispatch_async(dispatch_get_main_queue(), ^{
                atomic_store_explicit(&gDKMainHBInFlight, false, memory_order_release);
            });
        }

        // 7. 写入细窗环（最近 60 条）
        double effCpu = procCpuPct ? procCpuPct.doubleValue : sumThreadCpuPct;
        session.minCpuSum += effCpu;
        if (effCpu > session.minCpuPeak) session.minCpuPeak = effCpu;
        session.minCpuCount++;
        if (footprintNum) {
            uint64_t fp = footprintNum.unsignedLongLongValue;
            session.minFootprintLast = fp;
            if (fp > session.minFootprintPeak) session.minFootprintPeak = fp;
        }

        NSDictionary *win = @{
            @"rel_s": @((tickStartNs - session.startNs) / 1000000000ULL),
            @"dt_ms": @(continuous ? (uint64_t)(dtSec * 1000.0) : 0ULL),
            @"partial": @(threadPartial),
            @"proc_cpu": procCpuPct ?: [NSNull null],
            @"footprint": footprintNum ?: [NSNull null],
            @"disk_d": diskDeltaNum ?: [NSNull null],
            @"wkup_d": wkupDeltaNum ?: [NSNull null],
            @"main_pending_ms": mainPendingMs ?: [NSNull null],
            @"top": top5,
        };
        [session.windows addObject:win];
        if (session.windows.count > kDKPerfMaxWindows) {
            [session.windows removeObjectAtIndex:0];
            session.droppedCount++;
        }

        // 8. 每 60s 聚合分钟汇总 + 只读检查 ready/Heimdallr + 异步落盘报告
        if ((tickStartNs - session.minuteStartNs) >= 60ULL * 1000000000ULL) {
            NSString *home = NSHomeDirectory();
            DKDirStat readyStat = DKInspectDirBounded(home, @[ @"Library", @"alog", @"default", @"ready" ]);
            DKDirStat hmdStat   = DKInspectDirBounded(home, @[ @"Library", @"Heimdallr" ]);

            NSNumber *readyBytesD = nil, *readyFilesD = nil;
            if (readyStat.valid && !readyStat.partial && session.prevReadyStat.valid && !session.prevReadyStat.partial) {
                int64_t db = (int64_t)readyStat.bytes - (int64_t)session.prevReadyStat.bytes;
                int64_t df = (int64_t)readyStat.files - (int64_t)session.prevReadyStat.files;
                readyBytesD = @(db);
                readyFilesD = @(df);
                if (db >= (int64_t)(2ULL * 1024ULL * 1024ULL) || df >= 20) {
                    DKRecordEvent(session, @"archive_burst", (double)MAX(db, (int64_t)0), @{ @"files_d": @(df) });
                }
            }
            session.prevReadyStat = readyStat;
            session.prevHmdStat = hmdStat;

            double avgCpu = (session.minCpuCount > 0) ? (session.minCpuSum / (double)session.minCpuCount) : 0.0;
            NSDictionary *minEntry = @{
                @"rel_m": @((tickStartNs - session.startNs) / 60000000000ULL),
                @"cpu_avg": @(round(avgCpu * 10.0) / 10.0),
                @"cpu_peak": @(round(session.minCpuPeak * 10.0) / 10.0),
                @"mem_last": @(session.minFootprintLast),
                @"mem_peak": @(session.minFootprintPeak),
                @"disk_d": @(session.minDiskDelta),
                @"wkup_d": @(session.minWkupDelta),
                @"alog_d": @(session.minALogDelta),
                @"forest_d": @(session.minForestDelta),
                @"ready_b_d": readyBytesD ?: [NSNull null],
                @"ready_f_d": readyFilesD ?: [NSNull null],
                @"ready_partial": @(readyStat.partial),
                @"hmd_files": @(hmdStat.files),
                @"hmd_subdirs": @(hmdStat.subdirs),
            };
            [session.minutes addObject:minEntry];
            if (session.minutes.count > kDKPerfMaxMinutes) {
                [session.minutes removeObjectAtIndex:0];
                session.droppedCount++;
            }

            // 5 分钟内存增长报警：净增 >= 64 MiB 且至少 4 个分钟点上升
            if (session.minutes.count >= 5) {
                NSUInteger cnt = session.minutes.count;
                uint64_t m0 = [session.minutes[cnt - 5][@"mem_last"] unsignedLongLongValue];
                uint64_t m4 = [session.minutes[cnt - 1][@"mem_last"] unsignedLongLongValue];
                NSUInteger rising = 0;
                for (NSUInteger i = cnt - 4; i < cnt; i++) {
                    uint64_t prevM = [session.minutes[i - 1][@"mem_last"] unsignedLongLongValue];
                    uint64_t curM  = [session.minutes[i][@"mem_last"] unsignedLongLongValue];
                    if (curM > prevM) rising++;
                }
                if (m4 > m0 && (m4 - m0) >= 64ULL * 1024ULL * 1024ULL && rising >= 4) {
                    DKRecordEvent(session, @"memory_growth", (double)(m4 - m0), nil);
                }
            }

            session.minuteStartNs = tickStartNs;
            session.minCpuSum = 0.0;
            session.minCpuPeak = 0.0;
            session.minCpuCount = 0;
            session.minDiskDelta = 0;
            session.minWkupDelta = 0;
            session.minALogDelta = 0;
            session.minForestDelta = 0;

            DKExportReportJSON(session, NULL);
        }

        session.hasBaseline = YES;
        session.lastTickNs = tickStartNs;

        // 9. 自适应预算降频：连续 3 次采样超 10 ms 降至 20 s
        uint64_t costUs = (DKMachNowNs() - tickStartNs) / 1000ULL;
        session.lastTickCostUs = costUs;
        if (costUs > kDKPerfTickBudgetUs) {
            session.overBudgetStreak++;
            if (session.overBudgetStreak >= 3 && session.intervalSec < kDKPerfSlowIntervalSec) {
                session.intervalSec = kDKPerfSlowIntervalSec;
                DKRescheduleTimerLocked(session, session.intervalSec);
            }
        } else {
            session.overBudgetStreak = 0;
        }
    }
}

#pragma mark - 定时器与前后台生命周期管理（严格单会话、无跨后台假峰）

static void DKCancelTimerLocked(void) {
    if (gDKPerfTimer) {
        dispatch_source_cancel(gDKPerfTimer);
        gDKPerfTimer = nil;
    }
}

static void DKRescheduleTimerLocked(DKPerfSession *session, uint64_t delaySec) {
    DKCancelTimerLocked();
    if (!gDKPerfQueue || !session) return;
    if (session.generation != atomic_load_explicit(&gDKPerfGen, memory_order_acquire)) return;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gDKPerfQueue);
    if (!timer) return;
    uint64_t intervalNs = session.intervalSec * NSEC_PER_SEC;
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                              intervalNs,
                              2ULL * NSEC_PER_SEC);
    __weak DKPerfSession *weakSession = session;
    uint64_t expectedGen = session.generation;
    dispatch_source_set_event_handler(timer, ^{
        DKPerfSession *strong = weakSession;
        if (!strong || expectedGen != atomic_load_explicit(&gDKPerfGen, memory_order_acquire)) return;
        DKPerformSampleTick(strong);
    });
    gDKPerfTimer = timer;
    dispatch_resume(timer);
}

static void DKRemoveObserversOnMain(void) {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    if (gDKObsActive) { [nc removeObserver:gDKObsActive]; gDKObsActive = nil; }
    if (gDKObsResign) { [nc removeObserver:gDKObsResign]; gDKObsResign = nil; }
}

static void DKStartProfilerOnMain(void) {
    if (atomic_load_explicit(&gDKPerfStopping, memory_order_acquire)) return;
    if (atomic_load_explicit(&gDKPerfEnabled, memory_order_acquire)) return;

    uint64_t gen = atomic_fetch_add_explicit(&gDKPerfGen, 1, memory_order_acq_rel) + 1;
    atomic_store_explicit(&gDKPerfEnabled, true, memory_order_release);
    atomic_store_explicit(&gDKPerfResigned, false, memory_order_release);
    atomic_store_explicit(&gDKMainHBInFlight, false, memory_order_release);

    if (!gDKPerfQueue) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        gDKPerfQueue = dispatch_queue_create("com.dykiller.cooler.perf", attr);
    }

    DKPerfSession *session = [[DKPerfSession alloc] initWithGeneration:gen];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    gDKObsActive = [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                                   object:nil
                                    queue:nil
                               usingBlock:^(__unused NSNotification *note) {
        if (!atomic_load_explicit(&gDKPerfEnabled, memory_order_acquire)) return;
        if (gen != atomic_load_explicit(&gDKPerfGen, memory_order_acquire)) return;
        atomic_store_explicit(&gDKPerfResigned, false, memory_order_release);
        dispatch_async(gDKPerfQueue, ^{
            if (!gDKPerfSession || gDKPerfSession.generation != gen) return;
            gDKPerfSession.hasBaseline = NO;
            gDKPerfSession.hasPrevRusage = NO;
            DKRescheduleTimerLocked(gDKPerfSession, kDKPerfBaselineDelaySec);
        });
    }];
    gDKObsResign = [nc addObserverForName:UIApplicationWillResignActiveNotification
                                   object:nil
                                    queue:nil
                               usingBlock:^(__unused NSNotification *note) {
        // 失活立即置取消标志、作废主线程心跳、丢弃跨后台基线并取消 timer（无后台保活）
        atomic_store_explicit(&gDKPerfResigned, true, memory_order_release);
        atomic_store_explicit(&gDKMainHBInFlight, false, memory_order_release);
        if (!gDKPerfQueue) return;
        dispatch_async(gDKPerfQueue, ^{
            DKCancelTimerLocked();
            if (gDKPerfSession && gDKPerfSession.generation == gen) {
                gDKPerfSession.hasBaseline = NO;
                gDKPerfSession.hasPrevRusage = NO;
            }
        });
    }];

    BOOL isActive = ([UIApplication sharedApplication].applicationState == UIApplicationStateActive);
    dispatch_async(gDKPerfQueue, ^{
        if (gen != atomic_load_explicit(&gDKPerfGen, memory_order_acquire)) return;
        gDKPerfSession = session;
        if (isActive && !atomic_load_explicit(&gDKPerfResigned, memory_order_acquire)) {
            DKRescheduleTimerLocked(session, kDKPerfBaselineDelaySec);
        }
    });
}

static void DKStopProfilerOnMain(BOOL shouldExport, void (^completion)(NSString *reportPath, NSString *summary)) {
    if (atomic_exchange_explicit(&gDKPerfStopping, true, memory_order_acq_rel)) {
        if (completion) completion(nil, @"正在停止并导出中，请稍候。");
        return;
    }

    // 先失效旧代并移除观察者
    atomic_fetch_add_explicit(&gDKPerfGen, 1, memory_order_acq_rel);
    atomic_store_explicit(&gDKPerfEnabled, false, memory_order_release);
    atomic_store_explicit(&gDKPerfResigned, true, memory_order_release);
    atomic_store_explicit(&gDKMainHBInFlight, false, memory_order_release);
    DKRemoveObserversOnMain();

    dispatch_queue_t q = gDKPerfQueue;
    if (!q) {
        atomic_store_explicit(&gDKPerfStopping, false, memory_order_release);
        if (completion) completion(nil, @"本次运行尚未开启性能采样。");
        return;
    }

    dispatch_async(q, ^{
        DKCancelTimerLocked();
        DKPerfSession *session = gDKPerfSession;
        gDKPerfSession = nil;

        NSString *path = nil;
        NSString *summary = @"已停止采样。";
        if (shouldExport) {
            if (session) {
                BOOL ok = DKExportReportJSON(session, &path);
                if (ok) {
                    summary = [NSString stringWithFormat:@"已导出（%lu 窗 / %lu 分钟 / %lu 事件，%.1f KB）\n路径：Documents/DYKillerPerf/perf_report.json",
                               (unsigned long)session.windows.count,
                               (unsigned long)session.minutes.count,
                               (unsigned long)session.events.count,
                               (double)session.exportBytes / 1024.0];
                } else {
                    summary = @"导出失败（无法写入 Documents/DYKillerPerf/perf_report.json）。";
                }
            } else {
                summary = @"本次运行尚未开启性能采样，无报告可导出。";
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            gDKPerfQueue = nil; // OFF 稳态释放串行队列
            atomic_store_explicit(&gDKPerfStopping, false, memory_order_release);
            if (completion) completion(path, summary);
        });
    });
}

#pragma mark - 对外 C API

BOOL DKPerfIsEnabled(void) {
    return atomic_load_explicit(&gDKPerfEnabled, memory_order_acquire);
}

BOOL DKPerfIsStopping(void) {
    return atomic_load_explicit(&gDKPerfStopping, memory_order_acquire);
}

void DKPerfSetEnabled(BOOL enabled) {
    dispatch_block_t work = ^{
        if (enabled) {
            DKStartProfilerOnMain();
        } else {
            DKStopProfilerOnMain(NO, nil);
        }
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

void DKPerfStopAndExport(void (^completion)(NSString *reportPath, NSString *summary)) {
    dispatch_block_t work = ^{
        DKStopProfilerOnMain(YES, completion);
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

NSString *DKPerfReportRelativePath(void) {
    return @"Documents/DYKillerPerf/perf_report.json";
}
