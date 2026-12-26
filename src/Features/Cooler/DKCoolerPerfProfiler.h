// DKCoolerPerfProfiler.h — M7：轻量级进程内性能分析器（默认关闭、关闭时严格 0 开销、退出进程自动关闭）。
//
// 严格遵循 DYLIB_PERF_PROFILER_DESIGN.md：
// - 不注册 __attribute__((constructor))，不持久化开启状态；
// - OFF 态无队列、无定时器、无观察者、无 Mach API 调用、无文件 I/O；
// - 开启后每 10s 低频采样线程 CPU、phys_footprint、rusage 磁盘写/唤醒与目录增量，
//   导出 <= 250 KiB 紧凑滚动 JSON 至 Documents/DYKillerPerf/perf_report.json。

#ifndef DKCoolerPerfProfiler_h
#define DKCoolerPerfProfiler_h

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 当前本次运行是否正在采样（纯进程内状态，冷启动恒为 NO）。
BOOL DKPerfIsEnabled(void);

/// 是否正在执行停止并导出（排空期间禁止重入开启）。
BOOL DKPerfIsStopping(void);
void DKPerfBlockEvent(unsigned source, NSString *channel);
/// 仅在 M7 开启时记录一次播放页元素栈布局耗时（关闭态原子读直接返回，零分配无锁）。
void DKPerfRecordStackLayoutNs(uint64_t durationNs);

/// 开启或普通关闭本次运行性能采样（普通关闭不额外导出）。
void DKPerfSetEnabled(BOOL enabled);

/// 停止采样、排空队列并导出最终报告至 Documents/DYKillerPerf/perf_report.json，完成后在主线程回调。
void DKPerfStopAndExport(void (^completion)(NSString *reportPath, NSString *summary));

/// 固定导出路径相对说明（Documents/DYKillerPerf/perf_report.json）。
NSString *DKPerfReportRelativePath(void);

#ifdef __cplusplus
}
#endif

#endif /* DKCoolerPerfProfiler_h */
