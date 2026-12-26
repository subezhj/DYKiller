// DKCoolerGeckoManager.h — M6 独立子模块：Gecko (gurd_cache) 动态资源管理与非必要后台预下载限流（默认关闭、持久化）。
//
// 安全底线：
// 1. 总开关 DKKeyCoolerGeckoMgrEnabled 默认关闭；关闭时零自动扫描、零定时器、零拦截、零清理，
//    且原有 M6 缓存清理绝不绕过此开关触碰 gurd_cache。
// 2. 区分「尝试冷却」（中止 30min / 低于阈值 2h）与「成功冷却」（24h），杜绝部分清理中止或低于阈值时反复全扫。
// 3. 独立子开关 DKKeyCoolerGeckoLimitPreload 默认关闭；仅对确认纯后台、无回调（void && 无 @?）的
//    非必要直播/非核心 Morphling 预载做精确控制，严格放行混合频道（morphling_high/normal/life）、
//    前台按需加载、团购/POI/订单/支付、TTNet 与全部回调。

#ifndef DKCoolerGeckoManager_h
#define DKCoolerGeckoManager_h

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 同步 Gecko 后台预下载限流开关状态（仅当总开关与子开关同时开启时懒挂载 Hook）。
void DKCoolerGeckoRefreshPreloadFlag(void);

/// 后台只读扫描 gurd_cache：统计总占用、Top 频道占用、按当前分类开关可安全回收量与重建回流记录。
void DKCoolerGeckoScanPreview(void (^completion)(unsigned long long reclaimableBytes, NSString *reportText));

/// 按当前已启用的 Gecko 分类开关执行安全清理（manual = YES 手动，NO 退后台自动）。
void DKCoolerGeckoRunClean(BOOL manual, void (^completion)(unsigned long long freedBytes, NSString *summary));

/// 最近一次 Gecko 清理或尝试摘要。
NSString *DKCoolerGeckoLastSummary(void);

/// 格式化输出最近 10 条 Gecko 清理与重建回流记录。
NSString *DKCoolerGeckoHistoryText(void);

/// 供 M7 可选诊断只读读取（零磁盘 I/O）：最近一次扫描记录的 gurd_cache 字节数、预下载拦截次数与已挂载方法数。
uint64_t DKCoolerGeckoLastMeasuredBytes(void);
uint64_t DKCoolerGeckoPreloadBlockedHitCount(void);
uint32_t DKMiniHookCount(void);
uint32_t DKCoolerGeckoPreloadHookedMethodCount(void);

#ifdef __cplusplus
}
#endif

#endif /* DKCoolerGeckoManager_h */
