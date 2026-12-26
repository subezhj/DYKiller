// DKCoolerGeckoManager.h — M6 独立子模块：Gecko (gurd_cache) 动态资源管理（默认关闭、持久化）。
//
// 安全底线：
// 1. 总开关 DKKeyCoolerGeckoMgrEnabled 默认关闭；关闭时零自动扫描、零拦截、零清理，
//    且原有 M6 缓存清理绝不绕过此开关触碰 gurd_cache。
// 2. 永久保护 TTNetDownloaderTopDir、gurd_internal_packages、.inactive、根元数据文件、
//    以及团购/POI/订单/支付/混合与核心 UI 频道。
// 3. 优先探测官方 IESGurd 清理接口；无法确认在用状态或索引一致性时直接跳过；
//    不开放未验证索引安全的运行中整目录强删。

#ifndef DKCoolerGeckoManager_h
#define DKCoolerGeckoManager_h

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 后台只读扫描 gurd_cache：统计总占用、Top 频道占用、按当前分类开关可安全回收量与重建回流记录。
void DKCoolerGeckoScanPreview(void (^completion)(unsigned long long reclaimableBytes, NSString *reportText));

/// 按当前已启用的 Gecko 分类开关执行安全清理（manual = YES 手动，NO 退后台自动）。
void DKCoolerGeckoRunClean(BOOL manual, void (^completion)(unsigned long long freedBytes, NSString *summary));

/// 最近一次 Gecko 清理或重建摘要。
NSString *DKCoolerGeckoLastSummary(void);

/// 格式化输出最近 10 条 Gecko 清理与重建回流记录。
NSString *DKCoolerGeckoHistoryText(void);

#ifdef __cplusplus
}
#endif

#endif /* DKCoolerGeckoManager_h */
