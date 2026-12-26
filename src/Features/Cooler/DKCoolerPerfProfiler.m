// DKCoolerPerfProfiler.m — M7 v1.2：轻量级性能分析器（schema v1.2，内存 VM user_tag 拆解 + is_main/安全队列名 + 低耗时两阶段采样）。
//
// 硬约束：
// - 无 __attribute__((constructor))，不持久化开启态，OFF 态严格 0 开销；
// - 绝不挂起任何线程（尤其主线程），绝不直接解引用陌生指针（dispatch_qaddr 仅通过 vm_read_overwrite 安全读取）；
// - 严格释放全部 Mach port 与 VM 内存，绝不触碰草稿/登录/IM/dyld 路径。

#import "DKCoolerPerfProfiler.h"
#import "DKCoolerGeckoManager.h"
#import "DKCoolerRuntime.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <dirent.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <mach/vm_map.h>
#import <mach/vm_statistics.h>
#import <pthread.h>
#import <stdatomic.h>
#import <string.h>
#import <sys/resource.h>
#import <sys/stat.h>
#import <unistd.h>

#pragma mark - 常量与进程内状态（冷启动恒 OFF）

static const NSUInteger kDKPerfMaxThreadsPerTick   = 512;
static const NSUInteger kDKPerfMaxWindows          = 60;
static const NSUInteger kDKPerfMaxMinutes          = 60;
static const NSUInteger kDKPerfMaxEvents           = 64;
static const NSUInteger kDKPerfMaxReentryTrace     = 96;
static const NSUInteger kDKPerfMaxDirEntries       = 64;
static const NSUInteger kDKPerfMaxVMRegions        = 4096;
static const uint64_t   kDKPerfDirBudgetNs         = 3000000ULL;    // 3 ms
static const uint64_t   kDKPerfVMBudgetNs          = 4000000ULL;    // 每次 tick 4 ms 跨窗续扫预算
static const uint64_t   kDKPerfTickBudgetUs        = 10000ULL;      // 10 ms
static const NSUInteger kDKPerfMaxReportBytes      = 250U * 1024U;  // 250 KiB (< 256 KiB)
static const uint64_t   kDKPerfBaseIntervalSec     = 10ULL;
static const uint64_t   kDKPerfSlowIntervalSec     = 20ULL;
static const uint64_t   kDKPerfBaselineDelaySec    = 5ULL;

typedef int (*DKProcPidRusageFn)(int pid, int flavor, rusage_info_t *buffer);
typedef size_t (*DKOsProcAvailMemFn)(void);

static atomic_bool gDKPerfEnabled        = false;
static atomic_bool gDKPerfStopping       = false;
static atomic_bool gDKPerfResigned       = false;
static atomic_uint_fast64_t gDKPerfGen   = 0;
static atomic_uint_fast64_t gDKPerfBgEpoch = 0;

// 主线程心跳（最多 1 个未完成，仅写原子单调时间戳，禁止 dispatch_sync）
static atomic_bool gDKMainHBInFlight     = false;
static atomic_uint_fast64_t gDKMainHBSentNs = 0;
static atomic_uint_fast64_t gDKMainHBLatMaxMs = 0;

// M7 v1.3/v1.4：帧时短卡顿、前景 >2s 长卡顿、前后台间隔分离与主线程 Hook 诊断无锁累加器（M7 关闭时不建 CADisplayLink，零开销）
static atomic_uint_fast64_t gDKFrameCount          = 0;
static atomic_uint_fast64_t gDKHitch20Count        = 0;
static atomic_uint_fast64_t gDKHitch50Count        = 0;
static atomic_uint_fast64_t gDKHitchTotalUs        = 0;
static atomic_uint_fast64_t gDKMaxFrameUs          = 0;
static atomic_uint_fast64_t gDKFgStall2sCount      = 0;
static atomic_uint_fast64_t gDKFgStallTotalUs      = 0;
static atomic_uint_fast64_t gDKFgStallMaxUs        = 0;
static atomic_uint_fast64_t gDKBgGap2sCount        = 0;
static atomic_uint_fast64_t gDKStackLayoutCount    = 0;
static atomic_uint_fast64_t gDKStackLayoutTotalUs  = 0;
static atomic_uint_fast64_t gDKStackLayoutMaxUs    = 0;

static atomic_uint_fast64_t gDKDiagGrouponC2Layouts = 0;
static atomic_uint_fast64_t gDKDiagGrouponC2Writes  = 0;
static atomic_uint_fast64_t gDKDiagGrouponC2Us      = 0;
static atomic_uint_fast64_t gDKDiagTabBarLayouts    = 0;
static atomic_uint_fast64_t gDKDiagTabBarUs         = 0;
static atomic_uint_fast64_t gDKDiagTopBarLayouts    = 0;
static atomic_uint_fast64_t gDKDiagTopBarUs         = 0;
static atomic_uint_fast64_t gDKDiagLynxLayouts      = 0;
static atomic_uint_fast64_t gDKDiagLynxUs           = 0;
static atomic_uint_fast64_t gDKDiagBadgeApplies     = 0;
static atomic_uint_fast64_t gDKDiagChannelReloads   = 0;
static atomic_uint_fast64_t gDKDiagSidebarModels    = 0;
static atomic_uint_fast32_t gDKReentryCbHookCount   = 0;
static atomic_uint_fast64_t gDKReentryTraceDropped  = 0;

static inline void DKAtomicMaxU64(atomic_uint_fast64_t *slot, uint64_t val) {
    uint64_t cur = atomic_load_explicit(slot, memory_order_relaxed);
    while (val > cur && !atomic_compare_exchange_weak_explicit(slot, &cur, val, memory_order_relaxed, memory_order_relaxed)) {}
}

static void DKResetFrameAndLayoutCounters(void) {
    atomic_store_explicit(&gDKFrameCount, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKHitch20Count, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKHitch50Count, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKHitchTotalUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKMaxFrameUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKFgStall2sCount, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKFgStallTotalUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKFgStallMaxUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKBgGap2sCount, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKMainHBLatMaxMs, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKStackLayoutCount, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKStackLayoutTotalUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKStackLayoutMaxUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagGrouponC2Layouts, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagGrouponC2Writes, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagGrouponC2Us, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagTabBarLayouts, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagTabBarUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagTopBarLayouts, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagTopBarUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagLynxLayouts, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagLynxUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagBadgeApplies, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagChannelReloads, 0, memory_order_relaxed);
    atomic_store_explicit(&gDKDiagSidebarModels, 0, memory_order_relaxed);
}

void DKPerfRecordStackLayoutNs(uint64_t durationNs) {
    if (!atomic_load_explicit(&gDKPerfEnabled, memory_order_relaxed) ||
        atomic_load_explicit(&gDKPerfResigned, memory_order_relaxed)) return;
    uint64_t us = durationNs / 1000ULL;
    atomic_fetch_add_explicit(&gDKStackLayoutCount, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&gDKStackLayoutTotalUs, us, memory_order_relaxed);
    DKAtomicMaxU64(&gDKStackLayoutMaxUs, us);
}

void DKPerfRecordDiagMetric(DKPerfDiagMetric metric, uint64_t durationNs) {
    if (!atomic_load_explicit(&gDKPerfEnabled, memory_order_relaxed)) return;
    uint64_t us = durationNs / 1000ULL;
    switch (metric) {
        case DKPerfDiagGrouponC2Layout:
            atomic_fetch_add_explicit(&gDKDiagGrouponC2Layouts, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&gDKDiagGrouponC2Us, us, memory_order_relaxed);
            break;
        case DKPerfDiagGrouponC2Write:
            atomic_fetch_add_explicit(&gDKDiagGrouponC2Writes, 1, memory_order_relaxed);
            break;
        case DKPerfDiagTabBarLayout:
            atomic_fetch_add_explicit(&gDKDiagTabBarLayouts, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&gDKDiagTabBarUs, us, memory_order_relaxed);
            break;
        case DKPerfDiagTopBarLayout:
            atomic_fetch_add_explicit(&gDKDiagTopBarLayouts, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&gDKDiagTopBarUs, us, memory_order_relaxed);
            break;
        case DKPerfDiagLynxLayout:
            atomic_fetch_add_explicit(&gDKDiagLynxLayouts, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&gDKDiagLynxUs, us, memory_order_relaxed);
            break;
        case DKPerfDiagBadgeApply:
            atomic_fetch_add_explicit(&gDKDiagBadgeApplies, 1, memory_order_relaxed);
            break;
        case DKPerfDiagChannelReload:
            atomic_fetch_add_explicit(&gDKDiagChannelReloads, 1, memory_order_relaxed);
            break;
        case DKPerfDiagSidebarModels:
            atomic_fetch_add_explicit(&gDKDiagSidebarModels, 1, memory_order_relaxed);
            break;
    }
}

void DKPerfNoteReentryDiagHookInstalled(uint32_t count) {
    atomic_store_explicit(&gDKReentryCbHookCount, count, memory_order_relaxed);
}

@interface DKPerfFrameMonitor : NSObject
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, assign) CFTimeInterval prevTimestamp;
@property (nonatomic, assign) NSUInteger warmupFrames;
@property (nonatomic, assign) uint64_t lastBgEpoch;
- (void)start;
- (void)pause;
- (void)resume;
- (void)stop;
@end

@implementation DKPerfFrameMonitor
- (void)start {
    if (self.displayLink) return;
    self.prevTimestamp = 0.0;
    self.warmupFrames = 3;
    self.lastBgEpoch = atomic_load_explicit(&gDKPerfBgEpoch, memory_order_acquire);
    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(onTick:)];
    [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    self.displayLink = link;
}
- (void)pause {
    self.prevTimestamp = 0.0;
    self.warmupFrames = 3;
    self.lastBgEpoch = atomic_load_explicit(&gDKPerfBgEpoch, memory_order_acquire);
    self.displayLink.paused = YES;
}
- (void)resume {
    self.prevTimestamp = 0.0;
    self.warmupFrames = 3;
    self.lastBgEpoch = atomic_load_explicit(&gDKPerfBgEpoch, memory_order_acquire);
    self.displayLink.paused = NO;
}
- (void)stop {
    self.prevTimestamp = 0.0;
    self.warmupFrames = 0;
    [self.displayLink invalidate];
    self.displayLink = nil;
}
- (void)onTick:(CADisplayLink *)link {
    CFTimeInterval ts = link.timestamp;
    CFTimeInterval prev = self.prevTimestamp;
    uint64_t curEpoch = atomic_load_explicit(&gDKPerfBgEpoch, memory_order_acquire);
    uint64_t prevEpoch = self.lastBgEpoch;
    self.prevTimestamp = ts;
    self.lastBgEpoch = curEpoch;
    if (self.warmupFrames > 0) {
        self.warmupFrames--;
        return;
    }
    if (prev <= 0.0 || ts <= prev) return;
    CFTimeInterval dt = ts - prev;
    if (dt > 2.0) {
        BOOL resigned = atomic_load_explicit(&gDKPerfResigned, memory_order_acquire);
        if (!resigned && curEpoch == prevEpoch) {
            // 前台活跃态真实主线程冻结 >2s：独立计数，不与前后台切换混淆
            uint64_t stallUs = (uint64_t)(dt * 1000000.0);
            atomic_fetch_add_explicit(&gDKFgStall2sCount, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&gDKFgStallTotalUs, stallUs, memory_order_relaxed);
            DKAtomicMaxU64(&gDKFgStallMaxUs, stallUs);
            DKPerfRecordReentryEvent(@"fg_stall", @{
                @"dur_ms": @(round(dt * 1000.0)),
                @"gt2s": @YES,
                @"ch": DKPerfCurrentChannel() ?: @"",
            });
        } else {
            atomic_fetch_add_explicit(&gDKBgGap2sCount, 1, memory_order_relaxed);
        }
        return;
    }
    uint64_t dtUs = (uint64_t)(dt * 1000000.0);
    atomic_fetch_add_explicit(&gDKFrameCount, 1, memory_order_relaxed);
    DKAtomicMaxU64(&gDKMaxFrameUs, dtUs);
    if (dtUs > 20000ULL) {
        atomic_fetch_add_explicit(&gDKHitch20Count, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&gDKHitchTotalUs, dtUs - 16667ULL, memory_order_relaxed);
        if (dtUs > 50000ULL) {
            atomic_fetch_add_explicit(&gDKHitch50Count, 1, memory_order_relaxed);
            if (dtUs >= 500000ULL && !atomic_load_explicit(&gDKPerfResigned, memory_order_relaxed) && curEpoch == prevEpoch) {
                DKPerfRecordReentryEvent(@"fg_stall", @{
                    @"dur_ms": @(round(dt * 1000.0)),
                    @"gt2s": @NO,
                    @"ch": DKPerfCurrentChannel() ?: @"",
                });
            }
        }
    }
}
@end

static DKPerfFrameMonitor *gDKFrameMonitor = nil;

static uint64_t DKTicksToNs(uint64_t t) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });

    if (tb.denom == 0) return t;
    return (uint64_t)(((__uint128_t)t * (__uint128_t)tb.numer) / (__uint128_t)tb.denom);
}
static uint64_t DKMachNowNs(void) { return DKTicksToNs(mach_absolute_time()); }
uint64_t DKPerfNowNs(void) { return DKMachNowNs(); }
#import <os/lock.h>
static os_unfair_lock gTraceLock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray *gTrace;
static NSMutableArray *gReentryTrace;
static NSString *gCurrentChannelID;
static uint64_t gTraceStart;

void DKPerfSetCurrentChannel(NSString *channelID) {
    if (!atomic_load_explicit(&gDKPerfEnabled, memory_order_relaxed)) return;
    if (![channelID isKindOfClass:NSString.class] || !channelID.length) return;
    NSString *clipped = channelID.length > 48 ? [channelID substringToIndex:48] : [channelID copy];
    if (!os_unfair_lock_trylock(&gTraceLock)) return;
    gCurrentChannelID = clipped;
    os_unfair_lock_unlock(&gTraceLock);
}

NSString *DKPerfCurrentChannel(void) {
    if (!atomic_load_explicit(&gDKPerfEnabled, memory_order_relaxed)) return nil;
    if (!os_unfair_lock_trylock(&gTraceLock)) return nil;
    NSString *ch = gCurrentChannelID;
    os_unfair_lock_unlock(&gTraceLock);
    return ch;
}

void DKPerfRecordReentryEvent(NSString *kind, NSDictionary *fields) {
    if (!atomic_load_explicit(&gDKPerfEnabled, memory_order_relaxed) || !kind.length) return;
    uint64_t gen = atomic_load_explicit(&gDKPerfGen, memory_order_relaxed);
    uint64_t nowNs = DKMachNowNs();
    if (!os_unfair_lock_trylock(&gTraceLock)) {
        atomic_fetch_add_explicit(&gDKReentryTraceDropped, 1, memory_order_relaxed);
        return;
    }
    if (atomic_load_explicit(&gDKPerfEnabled, memory_order_relaxed) &&
        gen == atomic_load_explicit(&gDKPerfGen, memory_order_relaxed) &&
        gReentryTrace) {
        if (gReentryTrace.count >= kDKPerfMaxReentryTrace) {
            [gReentryTrace removeObjectAtIndex:0];
            atomic_fetch_add_explicit(&gDKReentryTraceDropped, 1, memory_order_relaxed);
        }
        uint64_t relMs = (nowNs >= gTraceStart) ? ((nowNs - gTraceStart) / 1000000ULL) : 0ULL;
        NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithCapacity:(fields.count + 2)];
        entry[@"rel_ms"] = @(relMs);
        entry[@"kind"] = kind;
        if (fields.count) [entry addEntriesFromDictionary:fields];
        [gReentryTrace addObject:[entry copy]];
    }
    os_unfair_lock_unlock(&gTraceLock);
}

static NSArray *DKReentryTraceSnapshot(void) {
    os_unfair_lock_lock(&gTraceLock);
    NSArray *copy = [gReentryTrace copy];
    os_unfair_lock_unlock(&gTraceLock);
    return copy ?: @[];
}
void DKPerfBlockEvent(unsigned source, NSString *channel) {
    if (!atomic_load(&gDKPerfEnabled) || atomic_load(&gDKPerfResigned) || source>2) return;
    uint64_t gen = atomic_load(&gDKPerfGen);
    // Map to literals only. Never retain a host string, URL or arbitrary argument.
    static NSArray *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @[@"screen_cast",@"fe_lynx_survey_feed",@"jiangying-anchor-v2",@"ad_lynx",
            @"ad_unity",@"aweme_ug_popups",@"gecko_bytecycle_test",@"live_douyin_3x",
            @"live_douyin_webp",@"formatlive_3x_image",@"z_live_lynx_template",@"morphling_activity",
            @"morphling_hotspot",@"bdp_startpage_prefetch",@"tma_background_preload",@"tma_silent_predownload"];
    });
    NSUInteger idx = [names indexOfObject:channel];
    if (idx==NSNotFound || !os_unfair_lock_trylock(&gTraceLock)) return;
    if (atomic_load(&gDKPerfEnabled) && gen==atomic_load(&gDKPerfGen)) {
        if (gTrace.count>=32) [gTrace removeObjectAtIndex:0];
        [gTrace addObject:@{@"rel_ms":@((DKMachNowNs()-gTraceStart)/1000000),
            @"module":@[@"M4",@"M6",@"Mini"][source], @"rule":@"optional_background_batch",
            @"channel":names[idx]}];
    }
    os_unfair_lock_unlock(&gTraceLock);
}
static NSArray *DKTraceSnapshot(void) {
    os_unfair_lock_lock(&gTraceLock);
    NSArray *copy = [gTrace copy];
    os_unfair_lock_unlock(&gTraceLock);
    return copy ?: @[];
}

#pragma mark - 线程采样数据结构（仅存 C 数值，清理 Mach 资源后再转 ObjC/JSON）

typedef struct {
    uint64_t tid;
    uint64_t cpu_us;
    double   delta_pct;
    double   kern_pct;
    double   sort_key;
    int32_t  run_state;
    int32_t  suspend_count;
    mach_msg_type_number_t list_idx;
    BOOL     is_self_worker;
    BOOL     is_main;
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
@property (nonatomic, assign) uint64_t mainThreadTid;
@property (nonatomic, assign) thread_t mainPort;
@property (nonatomic, assign) uint64_t lastStallNs;
@property (nonatomic, assign) BOOL samplingStall;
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
@property (nonatomic, assign) uint64_t prevUserTicks;
@property (nonatomic, assign) uint64_t prevSysTicks;
@property (nonatomic, assign) uint64_t prevALogHits;
@property (nonatomic, assign) uint64_t prevForestHits;
@property (nonatomic, assign) uint64_t prevGeckoPreloadHits;

// 跨 tick 续扫 VM user_tag 游标与累加器（仅在 KERN_INVALID_ADDRESS 完整扫完时发布）
@property (nonatomic, assign) vm_address_t vmScanAddr;
@property (nonatomic, assign) natural_t vmScanDepth;
@property (nonatomic, strong) NSMutableData *vmDirtyBuf;
@property (nonatomic, strong) NSMutableData *vmResidentBuf;
@property (nonatomic, strong) NSMutableData *vmRegionsBuf;
@property (nonatomic, copy) NSArray<NSDictionary *> *vmLastCompleteTags;
@property (nonatomic, assign) uint32_t vmCompletedScans;
@property (nonatomic, copy) NSDictionary *trackedVM;
@property (nonatomic) uint32_t lastReportedScan;

// 60s 目录采样 + 分钟聚合
@property (nonatomic, assign) DKDirStat prevReadyStat;
@property (nonatomic, assign) DKDirStat prevHmdStat;
@property (nonatomic, assign) uint64_t minuteStartNs;
@property (nonatomic, assign) double minCpuSum;
@property (nonatomic, assign) double minCpuPeak;
@property (nonatomic, assign) NSUInteger minCpuCount;
@property (nonatomic, assign) uint64_t minFootprintLast;
@property (nonatomic, assign) uint64_t minFootprintPeak;
@property (nonatomic, assign) uint64_t minInternalLast;
@property (nonatomic, assign) uint64_t minCompressedLast;
@property (nonatomic, assign) uint64_t minExternalLast;
@property (nonatomic, assign) uint64_t minReusableLast;
@property (nonatomic, assign) uint64_t minPurgeableLast;
@property (nonatomic, assign) uint64_t minAvailLast;
@property (nonatomic, assign) uint64_t minDiskDelta;
@property (nonatomic, assign) uint64_t minWkupDelta;
@property (nonatomic, assign) uint64_t minALogDelta;
@property (nonatomic, assign) uint64_t minForestDelta;
@property (nonatomic, assign) uint64_t minGeckoPreloadDelta;
@property (nonatomic, assign) uint64_t minFrames;
@property (nonatomic, assign) uint64_t minHitch20;
@property (nonatomic, assign) uint64_t minHitch50;
@property (nonatomic, assign) uint64_t minHitchUs;
@property (nonatomic, assign) uint64_t minMaxFrameUs;
@property (nonatomic, assign) uint64_t minFgStall2s;
@property (nonatomic, assign) uint64_t minFgStallUs;
@property (nonatomic, assign) uint64_t minFgStallMaxUs;
@property (nonatomic, assign) uint64_t minBgGap2s;
@property (nonatomic, assign) uint64_t minStackLayouts;
@property (nonatomic, assign) uint64_t minStackLayoutUs;
@property (nonatomic, assign) uint64_t minStackLayoutMaxUs;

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
- (instancetype)initWithGeneration:(uint64_t)gen mainTid:(uint64_t)mainTid {
    if ((self = [super init])) {
        _generation = gen;
        _mainThreadTid = mainTid;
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
        _vmDirtyBuf = [NSMutableData dataWithLength:256 * sizeof(uint64_t)];
        _vmResidentBuf = [NSMutableData dataWithLength:256 * sizeof(uint64_t)];
        _vmRegionsBuf = [NSMutableData dataWithLength:256 * sizeof(uint32_t)];
        _vmLastCompleteTags = @[];
        _windows = [NSMutableArray array];
        _minutes = [NSMutableArray array];
        _events = [NSMutableArray array];
    }
    return self;
}
@end

static dispatch_queue_t  gDKPerfQueue = nil;
static dispatch_source_t gDKPerfTimer = nil;
static DKPerfSession    *gDKPerfSession = nil;
static id                gDKObsActive = nil;
static id                gDKObsResign = nil;
static id                gDKObsDidEnterBg = nil;

#pragma mark - 脱敏名称允许列表（不写 URL、参数、路径或用户标识）

static NSString *DKSanitizeLabel(DKPerfSession *session, const char *raw, NSString *fallbackPrefix) {
    if (!raw || raw[0] == '\0') return nil;
    size_t len = strnlen(raw, 48);
    NSString *name = [[NSString alloc] initWithBytes:raw length:len encoding:NSUTF8StringEncoding];
    if (!name.length) return nil;

    static NSArray<NSString *> *allowPrefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowPrefixes = @[
            @"com.apple.", @"com.bytedance.", @"com.dykiller.", @"org.",
            @"BDALog", @"TT", @"AWE", @"IES", @"Pitaya", @"PTY",
            @"Lynx", @"HMD", @"Chromium", @"Cronet", @"AV", @"Audio",
            @"Media", @"Metal", @"CVDisplayLink", @"GCD", @"JavaScript",
            @"Forest", @"BDX", @"BDP", @"main", @"NSOperation", @"CFNetwork",
            @"Live", @"Web", @"SQLite", @"WCDB", @"MMKV", @"Heimdallr",
        ];
    });
    for (NSString *prefix in allowPrefixes) {
        if ([name hasPrefix:prefix]) {
            return name;
        }
    }
    NSString *mapped = session.anonNames[name];
    if (!mapped) {
        mapped = [NSString stringWithFormat:@"%@_%lu", fallbackPrefix, (unsigned long)(session.anonNames.count + 1)];
        if (session.anonNames.count < 256) {
            session.anonNames[name] = mapped;
        }
    }
    return mapped;
}

#pragma mark - 跨 tick 续扫 VM user_tag 内存归因拆解（vm_region_recurse_64，每 8 次检查预算与取消）

static NSString *DKVMUserTagName(unsigned int tag) {
    switch (tag) {
        case VM_MEMORY_MALLOC:              return @"MALLOC";
        case VM_MEMORY_MALLOC_SMALL:        return @"MALLOC_SMALL";
        case VM_MEMORY_MALLOC_LARGE:        return @"MALLOC_LARGE";
        case VM_MEMORY_MALLOC_HUGE:         return @"MALLOC_HUGE";
        case VM_MEMORY_MALLOC_TINY:         return @"MALLOC_TINY";
        case VM_MEMORY_MALLOC_NANO:         return @"MALLOC_NANO";
        case VM_MEMORY_MALLOC_MEDIUM:       return @"MALLOC_MEDIUM";
        case VM_MEMORY_MALLOC_LARGE_REUSABLE: return @"MALLOC_LARGE_REUSABLE";
        case VM_MEMORY_IOKIT:               return @"IOKIT";
        case VM_MEMORY_IOSURFACE:           return @"IOSURFACE";
        case VM_MEMORY_IOACCELERATOR:       return @"IOACCELERATOR";
        case VM_MEMORY_IMAGEIO:             return @"IMAGEIO";
        case VM_MEMORY_CGIMAGE:             return @"CGIMAGE";
        case VM_MEMORY_COREGRAPHICS_DATA:   return @"CG_DATA";
        case VM_MEMORY_COREGRAPHICS_BACKINGSTORES: return @"CG_BACKING";
        case VM_MEMORY_COREGRAPHICS_MISC:   return @"CG_MISC";
        case VM_MEMORY_JAVASCRIPT_CORE:     return @"JSC";
        case VM_MEMORY_JAVASCRIPT_JIT_EXECUTABLE_ALLOCATOR: return @"JSC_JIT";
        case VM_MEMORY_SQLITE:              return @"SQLITE";
        case VM_MEMORY_STACK:               return @"STACK";
        case VM_MEMORY_DYLIB:               return @"DYLIB";
        case VM_MEMORY_FOUNDATION:          return @"FOUNDATION";
        case VM_MEMORY_OBJC_DISPATCHERS:    return @"OBJC";
        case VM_MEMORY_LAYERKIT:            return @"LAYERKIT";
        case VM_MEMORY_SHARED_PMAP:         return @"SHARED_PMAP";
        case VM_MEMORY_UNSHARED_PMAP:       return @"UNSHARED_PMAP";
        default:
            if (tag == 76) return @"COREAUDIO";
            if (tag == 79) return @"COREMEDIA";
            if (tag == 77) return @"COREUI_IMG";
            if (tag >= 240 && tag <= 255) return [NSString stringWithFormat:@"APP_TAG_%u", tag];
            return [NSString stringWithFormat:@"TAG_%u", tag];
    }
}

static void DKResetVMScanCursor(DKPerfSession *session) {
    session.vmScanAddr = 0;
    session.vmScanDepth = 0;
    memset(session.vmDirtyBuf.mutableBytes, 0, session.vmDirtyBuf.length);
    memset(session.vmResidentBuf.mutableBytes, 0, session.vmResidentBuf.length);
    memset(session.vmRegionsBuf.mutableBytes, 0, session.vmRegionsBuf.length);
}

static void DKAdvanceVMUserTagScan(DKPerfSession *session) {
    if (!session || atomic_load_explicit(&gDKPerfResigned, memory_order_acquire)) return;

    uint64_t *dirtyByTag    = (uint64_t *)session.vmDirtyBuf.mutableBytes;
    uint64_t *residentByTag = (uint64_t *)session.vmResidentBuf.mutableBytes;
    uint32_t *regionsByTag  = (uint32_t *)session.vmRegionsBuf.mutableBytes;

    uint64_t startNs = DKMachNowNs();
    vm_address_t addr = session.vmScanAddr;
    natural_t depth = session.vmScanDepth;
    vm_size_t size = 0;
    NSUInteger step = 0;
    uint64_t pageSize = (uint64_t)vm_page_size;
    BOOL completed = NO;

    while (step < kDKPerfMaxVMRegions) {
        if ((step & 0x7) == 0) {
            if (atomic_load_explicit(&gDKPerfResigned, memory_order_relaxed) ||
                session.generation != atomic_load_explicit(&gDKPerfGen, memory_order_relaxed)) {
                DKResetVMScanCursor(session);
                return;
            }
            if ((DKMachNowNs() - startNs) >= kDKPerfVMBudgetNs) {
                break;
            }
        }

        vm_region_submap_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        kern_return_t kr = vm_region_recurse_64(mach_task_self(), &addr, &size, &depth,
                                                (vm_region_recurse_info_t)&info, &count);
        if (kr == KERN_INVALID_ADDRESS) {
            completed = YES;
            break;
        }
        if (kr != KERN_SUCCESS) {
            DKResetVMScanCursor(session);
            return;
        }
        step++;

        if (info.is_submap) {
            depth++;
            continue;
        }
        unsigned int tag = info.user_tag & 0xFF;
        dirtyByTag[tag]    += (uint64_t)(info.pages_dirtied + info.pages_swapped_out) * pageSize;
        residentByTag[tag] += (uint64_t)info.pages_resident * pageSize;
        regionsByTag[tag]  += 1;

        if (size == 0 || addr > UINTPTR_MAX - size) {
            completed = YES;
            break;
        }
        addr += size;
    }

    if (!completed) {
        session.vmScanAddr = addr;
        session.vmScanDepth = depth;
        return;
    }

    // 仅在完整扫完整个地址空间（KERN_INVALID_ADDRESS）时发布完整 Top 8 mem_tags 并重置游标
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (unsigned int t = 0; t < 256; t++) {
        if (dirtyByTag[t] == 0 && residentByTag[t] == 0) continue;
        [items addObject:@{
            @"tag": DKVMUserTagName(t),
            @"dirty_mb": @(round(((double)dirtyByTag[t] / (1024.0 * 1024.0)) * 10.0) / 10.0),
            @"res_mb": @(round(((double)residentByTag[t] / (1024.0 * 1024.0)) * 10.0) / 10.0),
            @"regions": @(regionsByTag[t]),
            @"_sort": @(dirtyByTag[t] > 0 ? dirtyByTag[t] : residentByTag[t]),
        }];
    }
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        uint64_t sa = [a[@"_sort"] unsignedLongLongValue], sb = [b[@"_sort"] unsignedLongLongValue];
        if (sa != sb) return (sa > sb) ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];

    NSMutableArray<NSDictionary *> *top8 = [NSMutableArray arrayWithCapacity:8];
    for (NSUInteger i = 0; i < MIN((NSUInteger)8, items.count); i++) {
        NSMutableDictionary *d = [items[i] mutableCopy];
        [d removeObjectForKey:@"_sort"];
        [top8 addObject:[d copy]];
    }
    session.vmLastCompleteTags = [top8 copy];
    session.trackedVM = @{@"cg_data_dirty_b":@(dirtyByTag[VM_MEMORY_COREGRAPHICS_DATA]),
        @"cg_data_res_b":@(residentByTag[VM_MEMORY_COREGRAPHICS_DATA]),
        @"malloc_small_dirty_b":@(dirtyByTag[VM_MEMORY_MALLOC_SMALL]),
        @"malloc_small_res_b":@(residentByTag[VM_MEMORY_MALLOC_SMALL])};
    session.vmCompletedScans += 1;
    DKResetVMScanCursor(session);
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
    closedir(dir);
    return st;
}

#pragma mark - 原子安全导出 Documents/DYKillerPerf/perf_report.json（<= 250 KiB）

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

static BOOL DKWritePerfJSON(DKPerfSession *session, NSData *jsonData, const char *name) {
    if (!jsonData.length) return NO;
    NSString *home = NSHomeDirectory();
    if (!home.length) return NO;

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
        if (renameat(perfFD, tmpName, perfFD, name) != 0) {
            ok = NO;
            unlinkat(perfFD, tmpName, 0);
        }
    } else {
        unlinkat(perfFD, tmpName, 0);
    }
    close(perfFD);
    return ok;
}

static BOOL DKExportReportJSON(DKPerfSession *session, NSString **pathOut) {
    NSDictionary * (^buildPayload)(NSArray *, NSArray *, NSArray *, NSArray *) = ^NSDictionary *(NSArray *wins, NSArray *evts, NSArray *mins, NSArray *reentry) {
        return @{
            @"schema": @"1.4",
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
                @"forest_groupon": @NO, @"mini_preload":@(DKPrefBool(DKKeyCoolerMiniPreload)),
                @"mini_cache":@(DKPrefBool(DKKeyCoolerMiniCache)),
                @"effect_sdk": @(DKPrefBool(DKKeyCoolerBlockEffectSDK)),
                @"auto_clean": @(DKPrefBool(DKKeyCoolerAutoCleanStorage)),
            },
            @"coverage": @{
                @"alog_sink": DKPrefBool(DKKeyCoolerSilenceLocalLogs) ? @"active" : @"unknown",
                @"forest_filter": !DKPrefBool(DKKeyCoolerFilterGeckoChannels) ? @"off" : DKCoolerForestHookedMethodCount() ? @"active" : @"uncovered",
                @"mini_preload": !DKPrefBool(DKKeyCoolerMiniPreload) ? @"off" : DKMiniHookCount() ? @"active" : @"uncovered",
                @"mini_hooked_methods":@(DKMiniHookCount()),
                @"forest_hooked_classes": @(DKCoolerForestHookedClassCount()),
                @"forest_hooked_methods": @(DKCoolerForestHookedMethodCount()),
                @"gecko_preload_limit": (DKPrefBool(DKKeyCoolerGeckoMgrEnabled) && DKPrefBool(DKKeyCoolerGeckoLimitPreload)) ? (DKCoolerGeckoPreloadHookedMethodCount() ? @"active" : @"uncovered") : @"off",
                @"gecko_preload_hooked_methods": @(DKCoolerGeckoPreloadHookedMethodCount()),
                @"gecko_last_cache_mb": @(round(((double)DKCoolerGeckoLastMeasuredBytes() / (1024.0 * 1024.0)) * 10.0) / 10.0),
                @"m3_bitrate_filtered": @(DKCoolerM3BitrateFilteredCount()),
                @"m3_single_stream_fallback": @(DKCoolerM3SingleStreamFallbackCount()),
                @"m3_preload_trimmed": @(DKCoolerM3PreloadTrimmedCount()),
                @"m3_preload_skipped": @(DKCoolerM3PreloadSkippedCount()),
                @"frame_hitch_monitor": @"active",
                @"reentry_diag": @"active",
                @"reentry_cb_hooks": @(atomic_load_explicit(&gDKReentryCbHookCount, memory_order_relaxed)),
                @"reentry_trace_dropped": @(atomic_load_explicit(&gDKReentryTraceDropped, memory_order_relaxed)),
                @"heimdallr_subdirs": @"uncovered",
            },
            @"errors": @(session.errorCount),
            @"dropped": @(session.droppedCount),
            @"export_bytes": @(session.exportBytes),
            @"tick_cost_us": @(session.lastTickCostUs),
            @"minutes": mins, @"blocks":DKTraceSnapshot(), @"cpu_clock":@"mach_ticks_to_ns",
            @"windows": wins,
            @"events": evts,
            @"reentry_trace": reentry,
        };
    };

    NSMutableArray *wins = [session.windows mutableCopy];
    NSMutableArray *evts = [session.events mutableCopy];
    NSMutableArray *mins = [session.minutes mutableCopy];
    NSMutableArray *reentry = [DKReentryTraceSnapshot() mutableCopy];
    NSData *jsonData = nil;

    for (int attempt = 0; attempt < 20; attempt++) {
        NSDictionary *payload = buildPayload(wins, evts, mins, reentry);
        jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
        if (jsonData && jsonData.length <= kDKPerfMaxReportBytes) break;
        if (wins.count > 0) {
            NSUInteger drop = MAX((NSUInteger)1, wins.count / 2);
            [wins removeObjectsInRange:NSMakeRange(0, drop)];
            session.droppedCount += drop;
        } else if (reentry.count > 0) {
            NSUInteger drop = MAX((NSUInteger)1, reentry.count / 2);
            [reentry removeObjectsInRange:NSMakeRange(0, drop)];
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
            @"schema": @"1.4",
            @"session": session.sessionID ?: @"",
            @"error": @"report_budget_exceeded",
            @"errors": @(session.errorCount),
        };
        jsonData = [NSJSONSerialization dataWithJSONObject:fallback options:0 error:nil];
    }
    BOOL ok = DKWritePerfJSON(session, jsonData, "perf_report.json");
    if (ok) {
        session.exportBytes += (uint64_t)jsonData.length;
        NSString *fullPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/DYKillerPerf/perf_report.json"];
        session.lastExportPath = fullPath;
        if (pathOut) *pathOut = fullPath;
    }
    return ok;
}

#pragma mark - 报警事件记录（同类每分钟合并）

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

#pragma mark - 两阶段低耗时 Tick（仅 Top 5 查 pth_name 与安全 dispatch_qaddr）

static void DKRescheduleTimerLocked(DKPerfSession *session, uint64_t delaySec);

static uint64_t DKReadDiag(atomic_uint_fast64_t *slot, BOOL reset) {
    return reset ? atomic_exchange_explicit(slot, 0, memory_order_relaxed)
                 : atomic_load_explicit(slot, memory_order_relaxed);
}

static NSDictionary *DKWindowDiag(BOOL reset) {
    return @{
        @"groupon_c2_layouts": @(DKReadDiag(&gDKDiagGrouponC2Layouts, reset)),
        @"groupon_c2_writes": @(DKReadDiag(&gDKDiagGrouponC2Writes, reset)),
        @"groupon_c2_us": @(DKReadDiag(&gDKDiagGrouponC2Us, reset)),
        @"tabbar_layouts": @(DKReadDiag(&gDKDiagTabBarLayouts, reset)),
        @"tabbar_us": @(DKReadDiag(&gDKDiagTabBarUs, reset)),
        @"topbar_layouts": @(DKReadDiag(&gDKDiagTopBarLayouts, reset)),
        @"topbar_us": @(DKReadDiag(&gDKDiagTopBarUs, reset)),
        @"lynx_layouts": @(DKReadDiag(&gDKDiagLynxLayouts, reset)),
        @"lynx_us": @(DKReadDiag(&gDKDiagLynxUs, reset)),
        @"badge_applies": @(DKReadDiag(&gDKDiagBadgeApplies, reset)),
        @"channel_reloads": @(DKReadDiag(&gDKDiagChannelReloads, reset)),
        @"sidebar_models": @(DKReadDiag(&gDKDiagSidebarModels, reset)),
        @"selected_channel": DKPerfCurrentChannel() ?: [NSNull null],
    };
}

static void DKPerformSampleTick(DKPerfSession *session) {
    @autoreleasepool {
        if (!session || session.generation != atomic_load_explicit(&gDKPerfGen, memory_order_acquire)) return;
        if (atomic_load_explicit(&gDKPerfResigned, memory_order_acquire)) return;

        uint64_t tickStartNs = DKMachNowNs();
        double dtSec = session.hasBaseline ? ((double)(tickStartNs - session.lastTickNs) / 1e9) : 0.0;
        double maxValidInterval = (double)session.intervalSec * 2.5;
        BOOL continuous = session.hasBaseline && (dtSec >= 1.0) && (dtSec <= maxValidInterval);

        // 1. 线程两阶段采样：Pass 1 仅读 BASIC + IDENTIFIER，Pass 2 仅对 Top 5 读 EXTENDED + 安全队列名
        thread_act_array_t threadList = NULL;
        mach_msg_type_number_t threadCount = 0;
        kern_return_t kr = task_threads(mach_task_self(), &threadList, &threadCount);

        DKThreadRawSample *rawSamples = NULL;
        NSUInteger sampledCount = 0;
        BOOL threadPartial = NO;
        NSUInteger topIdx[5] = {0};
        NSUInteger topCount = 0;
        double sumThreadCpuPct = 0.0;

        NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *nextThreadMap = [NSMutableDictionary dictionary];

        if (kr == KERN_SUCCESS && threadList != NULL && threadCount > 0) {
            mach_port_t selfPort = pthread_mach_thread_np(pthread_self());
            NSUInteger toScan = (threadCount > kDKPerfMaxThreadsPerTick) ? kDKPerfMaxThreadsPerTick : (NSUInteger)threadCount;
            if (threadCount > kDKPerfMaxThreadsPerTick) threadPartial = YES;

            rawSamples = (DKThreadRawSample *)calloc(toScan, sizeof(DKThreadRawSample));
            NSUInteger startIdx = (session.threadCursor % threadCount);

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

                    NSUInteger sIdx = sampledCount++;
                    DKThreadRawSample *s = &rawSamples[sIdx];
                    s->tid = idInfo.thread_id;
                    s->cpu_us = 1000000ULL * ((uint64_t)bi.user_time.seconds + (uint64_t)bi.system_time.seconds)
                              + (uint64_t)bi.user_time.microseconds + (uint64_t)bi.system_time.microseconds;
                    s->run_state = bi.run_state;
                    s->suspend_count = bi.suspend_count;
                    s->list_idx = (mach_msg_type_number_t)idx;
                    s->is_self_worker = (th == selfPort);
                    s->is_main = (session.mainThreadTid != 0 && s->tid == session.mainThreadTid);
                    s->kern_pct = 100.0 * (double)bi.cpu_usage / (double)TH_USAGE_SCALE;
                    s->delta_pct = -1.0;

                    NSNumber *tidKey = @(s->tid);
                    nextThreadMap[tidKey] = @[ @(s->cpu_us), @(tickStartNs) ];
                    if (continuous) {
                        NSArray<NSNumber *> *prev = session.prevThreadMap[tidKey];
                        if (prev.count == 2) {
                            uint64_t prevCpu = prev[0].unsignedLongLongValue;
                            uint64_t prevNs  = prev[1].unsignedLongLongValue;
                            if (s->cpu_us >= prevCpu && tickStartNs > prevNs) {
                                double dWallUs = (double)(tickStartNs - prevNs) / 1000.0;
                                if (dWallUs > 1000.0) {
                                    s->delta_pct = 100.0 * (double)(s->cpu_us - prevCpu) / dWallUs;
                                    sumThreadCpuPct += s->delta_pct;
                                }
                            }
                        }
                    }
                    s->sort_key = (s->delta_pct >= 0.0) ? s->delta_pct : s->kern_pct;

                    // 在线维护 Top 5 索引（O(5) 无全表排序分配）
                    if (topCount < 5) {
                        topIdx[topCount++] = sIdx;
                    } else {
                        NSUInteger minPos = 0;
                        for (NSUInteger m = 1; m < 5; m++) {
                            if (rawSamples[topIdx[m]].sort_key < rawSamples[topIdx[minPos]].sort_key) minPos = m;
                        }
                        if (s->sort_key > rawSamples[topIdx[minPos]].sort_key) {
                            topIdx[minPos] = sIdx;
                        }
                    }
                }

                // Pass 2：仅对 Top 5 热点线程查 THREAD_EXTENDED_INFO.pth_name（iOS 27 arm64e 下不探测 libdispatch 私有布局）
                for (NSUInteger t = 0; t < topCount; t++) {
                    DKThreadRawSample *s = &rawSamples[topIdx[t]];
                    thread_act_t th = threadList[s->list_idx];
                    if (th != MACH_PORT_NULL) {
                        thread_extended_info_data_t extInfo;
                        mach_msg_type_number_t extCount = THREAD_EXTENDED_INFO_COUNT;
                        if (thread_info(th, THREAD_EXTENDED_INFO, (thread_info_t)&extInfo, &extCount) == KERN_SUCCESS &&
                            extCount >= THREAD_EXTENDED_INFO_COUNT) {
                            strlcpy(s->raw_name, extInfo.pth_name, sizeof(s->raw_name));
                        }
                    }
                }
            }

            session.threadCursor = threadPartial ? ((startIdx + toScan) % threadCount) : 0;

            // 统一释放原始 n 个线程端口与 vm 数组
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

        // 2. 更新热点/自旋状态机并组装 Top 5 JSON
        for (NSUInteger i = 0; i < sampledCount; i++) {
            DKThreadRawSample *s = &rawSamples[i];
            if (s->delta_pct < 0.0 || s->is_self_worker) continue;
            NSNumber *tidKey = @(s->tid);
            if (s->delta_pct >= 70.0) {
                NSUInteger hs = [session.hotStreak[tidKey] unsignedIntegerValue] + 1;
                session.hotStreak[tidKey] = @(hs);
                session.coolStreak[tidKey] = @0;
                if (hs >= 3) {
                    [session.activeHotTids addObject:tidKey];
                    DKRecordEvent(session, @"hot_thread", s->delta_pct, @{ @"tid": [NSString stringWithFormat:@"%llu", s->tid] });
                }
            } else if (s->delta_pct < 40.0) {
                session.hotStreak[tidKey] = @0;
                NSUInteger cs = [session.coolStreak[tidKey] unsignedIntegerValue] + 1;
                session.coolStreak[tidKey] = @(cs);
                if (cs >= 2) [session.activeHotTids removeObject:tidKey];
            }
            if (s->delta_pct >= 90.0 && s->run_state == TH_STATE_RUNNING) {
                NSUInteger ss = [session.spinStreak[tidKey] unsignedIntegerValue] + 1;
                session.spinStreak[tidKey] = @(ss);
                if (ss >= 3) {
                    DKRecordEvent(session, @"spin_candidate", s->delta_pct, @{ @"tid": [NSString stringWithFormat:@"%llu", s->tid] });
                }
            } else {
                session.spinStreak[tidKey] = @0;
            }
        }

        // 排序 Top 5 索引（降序）
        for (NSUInteger a = 0; a < topCount; a++) {
            for (NSUInteger b = a + 1; b < topCount; b++) {
                if (rawSamples[topIdx[b]].sort_key > rawSamples[topIdx[a]].sort_key) {
                    NSUInteger tmp = topIdx[a]; topIdx[a] = topIdx[b]; topIdx[b] = tmp;
                }
            }
        }
        NSMutableArray<NSDictionary *> *top5 = [NSMutableArray arrayWithCapacity:topCount];
        for (NSUInteger t = 0; t < topCount; t++) {
            DKThreadRawSample *s = &rawSamples[topIdx[t]];
            NSString *tName = DKSanitizeLabel(session, s->raw_name, @"thread") ?: (s->is_main ? @"main" : @"unknown");
            id qVal = s->is_main ? @"com.apple.main-thread" : [NSNull null];
            [top5 addObject:@{
                @"tid": [NSString stringWithFormat:@"%llu", s->tid],
                @"is_main": @(s->is_main),
                @"name": tName,
                @"queue": qVal,
                @"cpu_pct": (s->delta_pct >= 0.0) ? @(round(s->delta_pct * 10.0) / 10.0) : [NSNull null],
                @"kern_pct": @(round(s->kern_pct * 10.0) / 10.0),
                @"state": @(s->run_state),
                @"self": @(s->is_self_worker),
            }];
        }
        if (rawSamples) free(rawSamples);
        session.prevThreadMap = nextThreadMap;

        // 3. 进程内存全量拆解（TASK_VM_INFO + os_proc_available_memory）
        static DKOsProcAvailMemFn availMemFn = NULL;
        static dispatch_once_t aOnce;
        dispatch_once(&aOnce, ^{ availMemFn = (DKOsProcAvailMemFn)dlsym(RTLD_DEFAULT, "os_proc_available_memory"); });

        task_vm_info_data_t vmInfo;
        mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
        NSNumber *footprintNum = nil, *internalNum = nil, *compressedNum = nil;
        NSNumber *externalNum = nil, *reusableNum = nil, *purgeableNum = nil;
        NSNumber *availNum = availMemFn ? @((uint64_t)availMemFn()) : nil;

        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &vmCount) == KERN_SUCCESS) {
            if (vmCount >= TASK_VM_INFO_REV1_COUNT) {
                footprintNum  = @(vmInfo.phys_footprint);
                internalNum   = @(vmInfo.internal);
                compressedNum = @(vmInfo.compressed);
                externalNum   = @(vmInfo.external);
                reusableNum   = @(vmInfo.reusable);
                purgeableNum  = @(vmInfo.purgeable_volatile_pmap);
            }
        }

        // 4. 进程磁盘写/唤醒/CPU（proc_pid_rusage V4 优先，回退 V2）
        static DKProcPidRusageFn rusageFn = NULL;
        static dispatch_once_t rOnce;
        dispatch_once(&rOnce, ^{ rusageFn = (DKProcPidRusageFn)dlsym(RTLD_DEFAULT, "proc_pid_rusage"); });

        BOOL rusageOK = NO;
        uint64_t curDisk = 0, curIdle = 0, curIntr = 0, curUserTicks = 0, curSysTicks = 0;
        if (rusageFn) {
            struct rusage_info_v4 ri4;
            memset(&ri4, 0, sizeof(ri4));
            if (rusageFn(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&ri4) == 0) {
                rusageOK = YES;
                curDisk   = ri4.ri_diskio_byteswritten;
                curIdle   = ri4.ri_pkg_idle_wkups;
                curIntr   = ri4.ri_interrupt_wkups;
                curUserTicks = ri4.ri_user_time;
                curSysTicks  = ri4.ri_system_time;
            } else {
                struct rusage_info_v2 ri2;
                memset(&ri2, 0, sizeof(ri2));
                if (rusageFn(getpid(), RUSAGE_INFO_V2, (rusage_info_t *)&ri2) == 0) {
                    rusageOK = YES;
                    curDisk   = ri2.ri_diskio_byteswritten;
                    curIdle   = ri2.ri_pkg_idle_wkups;
                    curIntr   = ri2.ri_interrupt_wkups;
                    curUserTicks = ri2.ri_user_time;
                    curSysTicks  = ri2.ri_system_time;
                }
            }
        }

        NSNumber *procCpuPct = nil, *diskDeltaNum = nil, *wkupDeltaNum = nil;
        if (rusageOK) {
            if (continuous && session.hasPrevRusage &&
                curDisk >= session.prevDiskWritten &&
                curUserTicks >= session.prevUserTicks &&
                curSysTicks >= session.prevSysTicks) {
                uint64_t dDisk = curDisk - session.prevDiskWritten;
                uint64_t dWkup = (curIdle >= session.prevIdleWkups ? curIdle - session.prevIdleWkups : 0)
                               + (curIntr >= session.prevIntrWkups ? curIntr - session.prevIntrWkups : 0);
                uint64_t ticks = (curUserTicks - session.prevUserTicks) + (curSysTicks - session.prevSysTicks);
                double pCpu = 100.0 * (double)DKTicksToNs(ticks) / (dtSec * 1e9);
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
            session.prevUserTicks = curUserTicks;
            session.prevSysTicks = curSysTicks;
        } else session.hasPrevRusage = NO;

        // 5. Hook 计数器差分
        uint64_t curALog = DKCoolerALogSinkHitCount();
        uint64_t curForest = DKCoolerForestBlockedHitCount();
        uint64_t curGeckoPre = DKCoolerGeckoPreloadBlockedHitCount();
        uint64_t dALog = (continuous && curALog >= session.prevALogHits) ? (curALog - session.prevALogHits) : 0;
        uint64_t dForest = (continuous && curForest >= session.prevForestHits) ? (curForest - session.prevForestHits) : 0;
        uint64_t dGeckoPre = (continuous && curGeckoPre >= session.prevGeckoPreloadHits) ? (curGeckoPre - session.prevGeckoPreloadHits) : 0;
        session.prevALogHits = curALog;
        session.prevForestHits = curForest;
        session.prevGeckoPreloadHits = curGeckoPre;
        session.minALogDelta += dALog;
        session.minForestDelta += dForest;
        session.minGeckoPreloadDelta += dGeckoPre;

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
            NSMutableArray<NSArray<NSNumber *> *> *kept = [NSMutableArray array];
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

        // 心跳由独立的 M7 前台定时器派发，常规窗口只读取等待时长。
        NSNumber *mainPendingMs = nil;
        if (atomic_load_explicit(&gDKMainHBInFlight, memory_order_acquire)) {
            uint64_t sent = atomic_load_explicit(&gDKMainHBSentNs, memory_order_relaxed);
            if (tickStartNs > sent) {
                mainPendingMs = @((tickStartNs - sent) / 1000000ULL);
            }
        }

        // 7. 细窗环写入（附带内存细分 + 帧时短卡顿 + 前台 >2s 长卡顿 + Hook 诊断计数）
        uint64_t wFrames = atomic_exchange_explicit(&gDKFrameCount, 0, memory_order_relaxed);
        uint64_t wHitch20 = atomic_exchange_explicit(&gDKHitch20Count, 0, memory_order_relaxed);
        uint64_t wHitch50 = atomic_exchange_explicit(&gDKHitch50Count, 0, memory_order_relaxed);
        uint64_t wHitchUs = atomic_exchange_explicit(&gDKHitchTotalUs, 0, memory_order_relaxed);
        uint64_t wMaxFrameUs = atomic_exchange_explicit(&gDKMaxFrameUs, 0, memory_order_relaxed);
        uint64_t wFgStall2s = atomic_exchange_explicit(&gDKFgStall2sCount, 0, memory_order_relaxed);
        uint64_t wFgStallUs = atomic_exchange_explicit(&gDKFgStallTotalUs, 0, memory_order_relaxed);
        uint64_t wFgStallMaxUs = atomic_exchange_explicit(&gDKFgStallMaxUs, 0, memory_order_relaxed);
        uint64_t wBgGap2s = atomic_exchange_explicit(&gDKBgGap2sCount, 0, memory_order_relaxed);
        uint64_t wMainHBLatMs = atomic_exchange_explicit(&gDKMainHBLatMaxMs, 0, memory_order_relaxed);
        uint64_t wLayouts = atomic_exchange_explicit(&gDKStackLayoutCount, 0, memory_order_relaxed);
        uint64_t wLayoutUs = atomic_exchange_explicit(&gDKStackLayoutTotalUs, 0, memory_order_relaxed);
        uint64_t wLayoutMaxUs = atomic_exchange_explicit(&gDKStackLayoutMaxUs, 0, memory_order_relaxed);



        session.minFrames += wFrames;
        session.minHitch20 += wHitch20;
        session.minHitch50 += wHitch50;
        session.minHitchUs += wHitchUs;
        if (wMaxFrameUs > session.minMaxFrameUs) session.minMaxFrameUs = wMaxFrameUs;
        session.minFgStall2s += wFgStall2s;
        session.minFgStallUs += wFgStallUs;
        if (wFgStallMaxUs > session.minFgStallMaxUs) session.minFgStallMaxUs = wFgStallMaxUs;
        session.minBgGap2s += wBgGap2s;
        session.minStackLayouts += wLayouts;
        session.minStackLayoutUs += wLayoutUs;
        if (wLayoutMaxUs > session.minStackLayoutMaxUs) session.minStackLayoutMaxUs = wLayoutMaxUs;

        if (continuous && procCpuPct) {
            session.minCpuSum += procCpuPct.doubleValue;
            session.minCpuPeak = MAX(session.minCpuPeak,procCpuPct.doubleValue);
            session.minCpuCount++;
        }
        if (footprintNum) {
            uint64_t fp = footprintNum.unsignedLongLongValue;
            session.minFootprintLast = fp;
            if (fp > session.minFootprintPeak) session.minFootprintPeak = fp;
        }
        if (internalNum)   session.minInternalLast   = internalNum.unsignedLongLongValue;
        if (compressedNum) session.minCompressedLast = compressedNum.unsignedLongLongValue;
        if (externalNum)   session.minExternalLast   = externalNum.unsignedLongLongValue;
        if (reusableNum)   session.minReusableLast   = reusableNum.unsignedLongLongValue;
        if (purgeableNum)  session.minPurgeableLast  = purgeableNum.unsignedLongLongValue;
        if (availNum)      session.minAvailLast      = availNum.unsignedLongLongValue;

        NSDictionary *win = @{
            @"rel_s": @((tickStartNs - session.startNs) / 1000000000ULL),
            @"dt_ms": @(continuous ? (uint64_t)(dtSec * 1000.0) : 0ULL),
            @"partial": @(threadPartial),
            @"proc_cpu": procCpuPct ?: [NSNull null],
            @"thread_sum_pct":continuous ? @(round(sumThreadCpuPct*10)/10) : NSNull.null,
            @"cpu_inconsistent":@(procCpuPct && procCpuPct.doubleValue+2 < sumThreadCpuPct),
            @"footprint": footprintNum ?: [NSNull null],
            @"internal": internalNum ?: [NSNull null],
            @"compressed": compressedNum ?: [NSNull null],
            @"external": externalNum ?: [NSNull null],
            @"reusable": reusableNum ?: [NSNull null],
            @"purgeable": purgeableNum ?: [NSNull null],
            @"avail_mem": availNum ?: [NSNull null],
            @"disk_d": diskDeltaNum ?: [NSNull null],
            @"wkup_d": wkupDeltaNum ?: [NSNull null],
            @"main_pending_ms": mainPendingMs ?: [NSNull null],
            @"main_hb_lat_ms": @(wMainHBLatMs),
            @"frames": @(wFrames),
            @"hitches_20ms": @(wHitch20),
            @"hitches_50ms": @(wHitch50),
            @"hitch_ms": @(round(((double)wHitchUs / 1000.0) * 10.0) / 10.0),
            @"max_frame_ms": @(round(((double)wMaxFrameUs / 1000.0) * 10.0) / 10.0),
            @"fg_stalls_2s": @(wFgStall2s),
            @"fg_stall_ms": @(round(((double)wFgStallUs / 1000.0) * 10.0) / 10.0),
            @"fg_stall_max_ms": @(round(((double)wFgStallMaxUs / 1000.0) * 10.0) / 10.0),
            @"bg_gaps_2s": @(wBgGap2s),
            @"stack_layouts": @(wLayouts),
            @"stack_layout_us": @(wLayoutUs),
            @"stack_layout_max_us": @(wLayoutMaxUs),
            @"diag": DKWindowDiag(YES),
            @"top": top5,
        };
        [session.windows addObject:win];
        if (session.windows.count > kDKPerfMaxWindows) {
            [session.windows removeObjectAtIndex:0];
            session.droppedCount++;
        }

        // 7b. 每次 tick 推进跨窗 VM user_tag 续扫（4 ms 预算，扫完整个地址空间才发布完整 mem_tags）
        DKAdvanceVMUserTagScan(session);

        // 8. 每 60s 聚合分钟汇总 + 目录快照 + 发布最新完整 VM user_tag Top 8 + 落盘
        if ((tickStartNs - session.minuteStartNs) >= 60ULL * 1000000000ULL) {
            NSString *home = NSHomeDirectory();
            DKDirStat readyStat = DKInspectDirBounded(home, @[ @"Library", @"alog", @"default", @"ready" ]);
            DKDirStat hmdStat   = DKInspectDirBounded(home, @[ @"Library", @"Heimdallr" ]);

            NSArray<NSDictionary *> *vmTop8 = session.vmLastCompleteTags ?: @[];
            BOOL vmPartial = (session.vmCompletedScans == 0);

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
            NSNumber *hmdDelta = nil;
            if (hmdStat.valid && !hmdStat.partial && session.prevHmdStat.valid && !session.prevHmdStat.partial)
                hmdDelta = @((int64_t)hmdStat.bytes-(int64_t)session.prevHmdStat.bytes);
            session.prevHmdStat = hmdStat;
            BOOL fresh = session.vmCompletedScans != session.lastReportedScan;
            session.lastReportedScan = session.vmCompletedScans;

            double avgCpu = (session.minCpuCount > 0) ? (session.minCpuSum / (double)session.minCpuCount) : 0.0;
            NSDictionary *minEntry = @{
                @"rel_m": @((tickStartNs - session.startNs) / 60000000000ULL),
                @"cpu_avg": session.minCpuCount ? @(round(avgCpu * 10.0) / 10.0) : NSNull.null,
                @"cpu_peak": session.minCpuCount ? @(round(session.minCpuPeak * 10.0) / 10.0) : NSNull.null,
                @"mem_last": @(session.minFootprintLast),
                @"mem_peak": @(session.minFootprintPeak),
                @"mem_internal": @(session.minInternalLast),
                @"mem_compressed": @(session.minCompressedLast),
                @"mem_external": @(session.minExternalLast),
                @"mem_reusable": @(session.minReusableLast),
                @"mem_purgeable": @(session.minPurgeableLast),
                @"mem_avail": @(session.minAvailLast),
                @"mem_tags": vmTop8,
                @"mem_tags_partial": @(vmPartial),
                @"mem_tags_scans": @(session.vmCompletedScans),
                @"vm_trend":fresh ? session.trackedVM : NSNull.null,
                @"hmd_direct_b_d":hmdDelta ?: NSNull.null,
                @"disk_d": @(session.minDiskDelta),
                @"wkup_d": @(session.minWkupDelta),
                @"alog_d": @(session.minALogDelta),
                @"forest_d": @(session.minForestDelta),
                @"gecko_pre_d": @(session.minGeckoPreloadDelta),
                @"gecko_mb": @(round(((double)DKCoolerGeckoLastMeasuredBytes() / (1024.0 * 1024.0)) * 10.0) / 10.0),
                @"ready_b_d": readyBytesD ?: [NSNull null],
                @"ready_f_d": readyFilesD ?: [NSNull null],
                @"ready_partial": @(readyStat.partial),
                @"hmd_files": @(hmdStat.files),
                @"hmd_subdirs": @(hmdStat.subdirs),
                @"frames": @(session.minFrames),
                @"hitches_20ms": @(session.minHitch20),
                @"hitches_50ms": @(session.minHitch50),
                @"hitch_ms": @(round(((double)session.minHitchUs / 1000.0) * 10.0) / 10.0),
                @"max_frame_ms": @(round(((double)session.minMaxFrameUs / 1000.0) * 10.0) / 10.0),
                @"fg_stalls_2s": @(session.minFgStall2s),
                @"fg_stall_ms": @(round(((double)session.minFgStallUs / 1000.0) * 10.0) / 10.0),
                @"fg_stall_max_ms": @(round(((double)session.minFgStallMaxUs / 1000.0) * 10.0) / 10.0),
                @"bg_gaps_2s": @(session.minBgGap2s),
                @"stack_layouts": @(session.minStackLayouts),
                @"stack_layout_us": @(session.minStackLayoutUs),
                @"stack_layout_max_us": @(session.minStackLayoutMaxUs),
            };
            [session.minutes addObject:minEntry];
            if (session.minutes.count > kDKPerfMaxMinutes) {
                [session.minutes removeObjectAtIndex:0];
                session.droppedCount++;
            }

            // 5 分钟内存增长报警（附带当刻 VM user_tag Top 8）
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
                    DKRecordEvent(session, @"memory_growth", (double)(m4 - m0), @{ @"mem_tags": vmTop8 ?: @[] });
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
            session.minGeckoPreloadDelta = 0;
            session.minFrames = 0;
            session.minHitch20 = 0;
            session.minHitch50 = 0;
            session.minHitchUs = 0;
            session.minMaxFrameUs = 0;
            session.minFgStall2s = 0;
            session.minFgStallUs = 0;
            session.minFgStallMaxUs = 0;
            session.minBgGap2s = 0;
            session.minStackLayouts = 0;
            session.minStackLayoutUs = 0;
            session.minStackLayoutMaxUs = 0;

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

#pragma mark - 定时器与前后台生命周期管理

#pragma mark - 前台主线程冻结采样（仅 M7 串行队列）

typedef struct {
    uintptr_t addresses[32];
    unsigned count;
    kern_return_t status;
    uint64_t suspendUs;
} DKMainStack;

static DKMainStack DKCaptureMainStack(thread_t thread) {
    DKMainStack stack = {0};
#if defined(__arm64__)
    const uintptr_t mask = 0x0000000fffffffffULL;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    const uint64_t budget = 750000ULL * tb.denom / tb.numer;
    arm_thread_state64_t state = {0};
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    mach_port_t task = mach_task_self();
    uint64_t start = mach_absolute_time();
    stack.status = thread_suspend(thread);
    if (stack.status != KERN_SUCCESS) return stack;

    // 挂起区只读寄存器和固定大小的栈帧，所有路径统一恢复主线程。
    stack.status = thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &count);
    if (stack.status == KERN_SUCCESS && count == ARM_THREAD_STATE64_COUNT) {
        stack.addresses[stack.count++] = arm_thread_state64_get_pc(state) & mask;
        uintptr_t lr = arm_thread_state64_get_lr(state) & mask;
        if (lr) stack.addresses[stack.count++] = lr;
        uintptr_t fp = arm_thread_state64_get_fp(state) & mask;
        uintptr_t sp = arm_thread_state64_get_sp(state) & mask;
        while (stack.count < 32 && fp >= sp && fp - sp < 8 * 1024 * 1024 &&
               fp && !(fp & 15) && mach_absolute_time() - start < budget) {
            struct { uintptr_t previous, caller; } frame;
            vm_size_t copied = 0;
            if (vm_read_overwrite(task, fp, sizeof(frame), (vm_address_t)&frame, &copied)
                != KERN_SUCCESS || copied != sizeof(frame)) break;
            uintptr_t caller = frame.caller & mask;
            if (!caller) break;
            stack.addresses[stack.count++] = caller;
            uintptr_t next = frame.previous & mask;
            if (next <= fp) break;
            fp = next;
        }
    }
    kern_return_t resumed = thread_resume(thread);
    if (resumed != KERN_SUCCESS) stack.status = resumed;
    stack.suspendUs = DKTicksToNs(mach_absolute_time() - start) / 1000;
#else
    stack.status = KERN_NOT_SUPPORTED;
#endif
    return stack;
}

static NSArray *DKResolveMainStack(const DKMainStack *stack) {
    NSMutableArray *frames = [NSMutableArray arrayWithCapacity:stack->count];
    for (unsigned i = 0; i < stack->count; ++i) {
        uintptr_t addr = stack->addresses[i];
        Dl_info info = {0};
        dladdr((const void *)addr, &info);
        NSString *image = info.dli_fname ? [NSString stringWithUTF8String:info.dli_fname] : nil;
        NSString *symbol = info.dli_sname ? [NSString stringWithUTF8String:info.dli_sname] : nil;
        uintptr_t base = (uintptr_t)(info.dli_saddr ?: info.dli_fbase);
        [frames addObject:@{
            @"addr": [NSString stringWithFormat:@"0x%llx", (unsigned long long)addr],
            @"image": image.lastPathComponent ?: @"",
            @"symbol": symbol ?: @"",
            @"offset": base ? @(addr - base) : [NSNull null],
            @"image_offset": info.dli_fbase ? @(addr - (uintptr_t)info.dli_fbase) : [NSNull null],
        }];
    }
    return frames;
}

static void DKSampleStall(DKPerfSession *session, uint64_t sent, uint64_t epoch,
                          NSDictionary *diag, NSMutableArray *samples) {
    if (!atomic_load(&gDKPerfEnabled) || atomic_load(&gDKPerfResigned) ||
        session.generation != atomic_load(&gDKPerfGen) || epoch != atomic_load(&gDKPerfBgEpoch)) {
        session.samplingStall = NO;
        return;
    }

    BOOL pending = atomic_load(&gDKMainHBInFlight) && atomic_load(&gDKMainHBSentNs) == sent;
    uint64_t pendingMs = pending ? (DKMachNowNs() - sent) / NSEC_PER_MSEC : 0;
    DKMainStack stack = DKCaptureMainStack(session.mainPort);
    [samples addObject:@{
        @"main_pending_ms": @(pendingMs),
        @"suspend_us": @(stack.suspendUs),
        @"mach_status": @(stack.status),
        @"frames": DKResolveMainStack(&stack),
    }];
    if (samples.count < 3) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), gDKPerfQueue, ^{
            DKSampleStall(session, sent, epoch, diag, samples);
        });
        return;
    }

    session.samplingStall = NO;
    NSArray *trace = DKReentryTraceSnapshot();
    if (trace.count > 40) trace = [trace subarrayWithRange:NSMakeRange(trace.count - 40, 40)];
    NSDictionary *payload = @{
        @"build": DK_VERSION,
        @"session": session.sessionID ?: @"",
        @"timestamp": @([NSDate date].timeIntervalSince1970),
        @"selected_channel": diag[@"selected_channel"],
        @"reentry_trace": trace,
        @"diag": diag,
        @"samples": samples,
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
    if (!DKWritePerfJSON(session, data, "stall_stack.json")) session.errorCount++;
    DKExportReportJSON(session, NULL);
}

static void DKCheckMainHeartbeat(DKPerfSession *session) {
    uint64_t now = DKMachNowNs();
    if (!atomic_load(&gDKMainHBInFlight)) {
        uint64_t gen = session.generation;
        uint64_t epoch = atomic_load(&gDKPerfBgEpoch);
        atomic_store(&gDKMainHBSentNs, now);
        atomic_store(&gDKMainHBInFlight, true);
        if (epoch != atomic_load(&gDKPerfBgEpoch)) {
            atomic_store(&gDKMainHBInFlight, false);
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gen != atomic_load(&gDKPerfGen) || epoch != atomic_load(&gDKPerfBgEpoch)) return;
            DKAtomicMaxU64(&gDKMainHBLatMaxMs, (DKMachNowNs() - now) / NSEC_PER_MSEC);
            atomic_store(&gDKMainHBInFlight, false);
        });
        return;
    }

    uint64_t sent = atomic_load(&gDKMainHBSentNs);
    uint64_t mainPendingMs = (now - sent) / NSEC_PER_MSEC;
    if (session.samplingStall || mainPendingMs < 2000 || !session.mainPort ||
        (session.lastStallNs && now - session.lastStallNs < 10ULL * NSEC_PER_SEC)) return;
    if (!atomic_load(&gDKMainHBInFlight) || atomic_load(&gDKPerfResigned)) return;
    session.samplingStall = YES;
    session.lastStallNs = now;
    DKSampleStall(session, sent, atomic_load(&gDKPerfBgEpoch), DKWindowDiag(NO),
                  [NSMutableArray arrayWithCapacity:3]);
}

static dispatch_source_t gDKHeartbeatTimer;

static void DKCancelTimerLocked(void) {
    if (gDKHeartbeatTimer) {
        dispatch_source_cancel(gDKHeartbeatTimer);
        gDKHeartbeatTimer = nil;
    }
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
    // 常规采样间隔为 10–20 秒，无法在用户强杀前捕获冻结现场。
    gDKHeartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gDKPerfQueue);
    if (gDKHeartbeatTimer) {
        dispatch_source_set_timer(gDKHeartbeatTimer, DISPATCH_TIME_NOW,
                                  200 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(gDKHeartbeatTimer, ^{
            DKPerfSession *strong = weakSession;
            if (!strong || expectedGen != atomic_load(&gDKPerfGen) ||
                !atomic_load(&gDKPerfEnabled) || atomic_load(&gDKPerfResigned)) return;
            DKCheckMainHeartbeat(strong);
        });
        dispatch_resume(gDKHeartbeatTimer);
    }
    gDKPerfTimer = timer;
    dispatch_resume(timer);
}

static void DKRemoveObserversOnMain(void) {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    if (gDKObsActive) { [nc removeObserver:gDKObsActive]; gDKObsActive = nil; }
    if (gDKObsResign) { [nc removeObserver:gDKObsResign]; gDKObsResign = nil; }
    if (gDKObsDidEnterBg) { [nc removeObserver:gDKObsDidEnterBg]; gDKObsDidEnterBg = nil; }
}

static void DKStartProfilerOnMain(void) {
    if (atomic_load_explicit(&gDKPerfStopping, memory_order_acquire)) return;
    if (atomic_load_explicit(&gDKPerfEnabled, memory_order_acquire)) return;

    // 在主线程一次性获取主线程 tid（供 is_main 精确标记）
    uint64_t mainTid = 0;
    (void)pthread_threadid_np(NULL, &mainTid);
    thread_t mainPort = pthread_mach_thread_np(pthread_self());

    uint64_t gen = atomic_fetch_add_explicit(&gDKPerfGen, 1, memory_order_acq_rel) + 1;
    os_unfair_lock_lock(&gTraceLock);
    gTrace = [NSMutableArray arrayWithCapacity:32];
    gReentryTrace = [NSMutableArray arrayWithCapacity:kDKPerfMaxReentryTrace];
    gTraceStart = DKMachNowNs();
    os_unfair_lock_unlock(&gTraceLock);
    atomic_store_explicit(&gDKReentryTraceDropped, 0, memory_order_relaxed);
    atomic_fetch_add_explicit(&gDKPerfBgEpoch, 1, memory_order_acq_rel);
    atomic_store_explicit(&gDKPerfEnabled, true, memory_order_release);
    atomic_store_explicit(&gDKPerfResigned, false, memory_order_release);
    atomic_store_explicit(&gDKMainHBInFlight, false, memory_order_release);
    DKResetFrameAndLayoutCounters();
    DKReentryDiagInstallLazyHooksIfNeeded();
    if (!gDKFrameMonitor) gDKFrameMonitor = [DKPerfFrameMonitor new];
    [gDKFrameMonitor start];

    if (!gDKPerfQueue) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        gDKPerfQueue = dispatch_queue_create("com.dykiller.cooler.perf", attr);
    }

    DKPerfSession *session = [[DKPerfSession alloc] initWithGeneration:gen mainTid:mainTid];
    session.mainPort = mainPort;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    gDKObsActive = [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                                   object:nil
                                    queue:nil
                               usingBlock:^(__unused NSNotification *note) {
        if (!atomic_load_explicit(&gDKPerfEnabled, memory_order_acquire)) return;
        if (gen != atomic_load_explicit(&gDKPerfGen, memory_order_acquire)) return;
        atomic_fetch_add_explicit(&gDKPerfBgEpoch, 1, memory_order_acq_rel);
        atomic_store_explicit(&gDKPerfResigned, false, memory_order_release);
        atomic_store(&gDKMainHBInFlight, false);
        DKPerfRecordReentryEvent(@"app_active", @{ @"ch": DKPerfCurrentChannel() ?: @"" });
        [gDKFrameMonitor resume];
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
        atomic_fetch_add_explicit(&gDKPerfBgEpoch, 1, memory_order_acq_rel);
        atomic_store_explicit(&gDKPerfResigned, true, memory_order_release);
        atomic_store_explicit(&gDKMainHBInFlight, false, memory_order_release);
        DKPerfRecordReentryEvent(@"app_resign", @{
            @"fg_stalls_2s": @(atomic_load_explicit(&gDKFgStall2sCount, memory_order_relaxed)),
            @"fg_stall_max_ms": @(round((double)atomic_load_explicit(&gDKFgStallMaxUs, memory_order_relaxed) / 1000.0)),
            @"frames": @(atomic_load_explicit(&gDKFrameCount, memory_order_relaxed)),
            @"gc2_l": @(atomic_load_explicit(&gDKDiagGrouponC2Layouts, memory_order_relaxed)),
            @"gc2_w": @(atomic_load_explicit(&gDKDiagGrouponC2Writes, memory_order_relaxed)),
            @"lynx_l": @(atomic_load_explicit(&gDKDiagLynxLayouts, memory_order_relaxed)),
            @"tb_l": @(atomic_load_explicit(&gDKDiagTabBarLayouts, memory_order_relaxed)),
            @"ch": DKPerfCurrentChannel() ?: @"",
        });
        [gDKFrameMonitor pause];
        DKResetFrameAndLayoutCounters();
        if (!gDKPerfQueue) return;
        dispatch_async(gDKPerfQueue, ^{
            DKCancelTimerLocked();
            if (gDKPerfSession && gDKPerfSession.generation == gen) {
                gDKPerfSession.hasBaseline = NO;
                gDKPerfSession.hasPrevRusage = NO;
                gDKPerfSession.prevReadyStat = (DKDirStat){0};
                gDKPerfSession.prevHmdStat = (DKDirStat){0};
                DKResetVMScanCursor(gDKPerfSession);
            }
        });
    }];
    gDKObsDidEnterBg = [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                                       object:nil
                                        queue:nil
                                   usingBlock:^(__unused NSNotification *note) {
        if (!atomic_load_explicit(&gDKPerfEnabled, memory_order_acquire)) return;
        if (gen != atomic_load_explicit(&gDKPerfGen, memory_order_acquire)) return;
        DKPerfRecordReentryEvent(@"app_bg", @{ @"ch": DKPerfCurrentChannel() ?: @"" });
        if (!gDKPerfQueue) return;
        dispatch_async(gDKPerfQueue, ^{
            if (gDKPerfSession && gDKPerfSession.generation == gen) {
                DKExportReportJSON(gDKPerfSession, NULL);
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

    atomic_fetch_add_explicit(&gDKPerfGen, 1, memory_order_acq_rel);
    atomic_store_explicit(&gDKPerfEnabled, false, memory_order_release);
    atomic_store_explicit(&gDKPerfResigned, true, memory_order_release);
    atomic_store_explicit(&gDKMainHBInFlight, false, memory_order_release);
    [gDKFrameMonitor stop];
    gDKFrameMonitor = nil;
    DKResetFrameAndLayoutCounters();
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
            gDKPerfQueue = nil;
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
