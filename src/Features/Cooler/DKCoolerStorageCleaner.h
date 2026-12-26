// DKCoolerStorageCleaner.h — M6：分级沙盒缓存管理（分类开关、扫描预览、手动/可选定期清理、视频图片限容、清理记录）。
//
// 永久保护（严禁触碰）：
// - 未发布草稿（kAWEPublishLocalVideoStorageFolder）、登录态、IM、订单/BDX 快照、MMKV、Gecko（gurd_cache）、
//   TTNetDownloaderTopDir、无感风控（bd.turing）、系统 dyld 与近期性能诊断（Documents/DYKillerPerf）。

#ifndef DKCoolerStorageCleaner_h
#define DKCoolerStorageCleaner_h

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 判断给定路径是否命中永久保护白名单（草稿、登录态、IM、Gecko、MMKV、BDX、订单、诊断、风控、dyld）。
BOOL DKCoolerIsProtectedPath(NSString *path);

/// 后台只读扫描预览各分类可安全释放空间（不删除任何文件），完成后在主线程回调预览报告与已选分类可释放总字节数。
void DKCoolerScanStoragePreview(void (^completion)(unsigned long long selectedReclaimBytes, NSString *previewText));

/// 按当前已开启的分类执行一次安全清理（manual = YES 表示手动触发，NO 表示退后台定时触发）。
void DKCoolerRunStorageClean(BOOL manual, void (^completion)(unsigned long long freedBytes, NSString *summary));

/// 兼容旧接口：等价于 DKCoolerRunStorageClean(YES, completion)。
void DKCoolerRunStorageCleanNow(void (^completion)(unsigned long long freedBytes, NSString *summary));

/// 最近一次清理结果摘要。
NSString *DKCoolerLastCleanSummary(void);

/// 格式化输出最近 10 条历史清理记录（供设置页「查看清理记录」弹窗展示）。
NSString *DKCoolerCleanHistoryText(void);

#ifdef __cplusplus
}
#endif

#endif /* DKCoolerStorageCleaner_h */
