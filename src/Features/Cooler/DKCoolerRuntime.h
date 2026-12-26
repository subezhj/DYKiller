// DKCoolerRuntime.h — 降温与减容模块公共运行时工具：安全动态 Swizzle、防重复安装与命中状态诊断。

#ifndef DKCoolerRuntime_h
#define DKCoolerRuntime_h

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 运行时安全替换实例方法（仅在类与方法同时存在时生效，自动防重复安装并记录命中状态）。
/// block 签名必须以 (id self, ...) 开头，与原方法参数与返回类型严格匹配。
/// 返回原 IMP 指针（写入 *origIMPOut）；未找到类/方法或已安装时返回 NO。
BOOL DKCoolerReplaceInstanceMethod(NSString *module,
                                   NSString *className,
                                   SEL selector,
                                   id block,
                                   IMP *origIMPOut);

/// 运行时安全替换类方法（仅在类与方法同时存在时生效，自动防重复安装并记录命中状态）。
BOOL DKCoolerReplaceClassMethod(NSString *module,
                                NSString *className,
                                SEL selector,
                                id block,
                                IMP *origIMPOut);

/// 批量将目标类上存在的无返回值方法替换为「开着开关时直接 no-op 返回」的安全包装。
/// 支持实例方法（isClassMethod = NO）与类方法（isClassMethod = YES），仅用于返回 void 的方法。
NSUInteger DKCoolerHookVoidNoOp(NSString *module,
                                NSString *className,
                                NSArray<NSString *> *selectorNames,
                                BOOL isClassMethod,
                                BOOL (^shouldBlock)(void));

/// 批量将目标类上存在的返回 id 的方法替换为「开着开关时直接返回 nil」的安全包装。
NSUInteger DKCoolerHookNilNoOp(NSString *module,
                               NSString *className,
                               NSArray<NSString *> *selectorNames,
                               BOOL isClassMethod,
                               BOOL (^shouldBlock)(void));

/// 批量将目标类上存在的返回 BOOL 的方法替换为「开着开关时直接返回 fallback」的安全包装。
NSUInteger DKCoolerHookBoolReturn(NSString *module,
                                  NSString *className,
                                  NSArray<NSString *> *selectorNames,
                                  BOOL isClassMethod,
                                  BOOL fallbackValue,
                                  BOOL (^shouldBlock)(void));

/// 记录一次自定义模块状态摘要行（供「运行时 Hook 命中状态」弹窗展示）。
void DKCoolerRecordNote(NSString *module, NSString *note);

/// 获取所有降温与减容模块的运行时命中诊断报告。
NSString *DKCoolerDiagnosticSummary(void);

/// 同步本地日志静默原子标志（并在首次开启时懒挂载 Hook）。
void DKCoolerRefreshLocalLogsFlag(void);

/// 同步 Forest/Gecko 拦截原子标志（并在首次开启时懒挂载 Hook）。
void DKCoolerRefreshGeckoFlags(void);
id DKForestOptionalBatch(id batch);
void DKForestRegistered(NSString *name);

/// 检查方法参数中是否包含 Block 回调（类型编码为 "@?"）。
BOOL DKCoolerMethodHasBlockArg(Method method);

/// 获取 POSIX open/openat/fopen 拦截并重定向至 /dev/null 的 BDALog 写盘次数。
uint64_t DKCoolerALogSinkHitCount(void);

/// 获取 Forest / Gecko 拦截的非核心资源请求/频道次数。
uint64_t DKCoolerForestBlockedHitCount(void);

/// 获取 M4 实际 Hook 到的 Forest/BDXRL 类数与方法数（供 M7 coverage 诊断）。
uint32_t DKCoolerForestHookedClassCount(void);
uint32_t DKCoolerForestHookedMethodCount(void);

/// 获取 M3 解码优选与预加载限流的运行时只读计数（供 M7 coverage 诊断）。
uint64_t DKCoolerM3BitrateFilteredCount(void);
uint64_t DKCoolerM3SingleStreamFallbackCount(void);
uint64_t DKCoolerM3PreloadTrimmedCount(void);
uint64_t DKCoolerM3PreloadSkippedCount(void);

/// 仅在用户主动点击诊断导出时执行只读 ObjC 运行时扫描（零 Hook），
/// 将当前抖音版本的视频预加载 / Forest / Gecko / 小程序预载真实类名与方法签名写入 Documents/DYKillerPerf/preload_probe_4160.txt。
void DKCoolerExportPreloadProbeAsync(void (^completion)(NSString *summary));

/// 判断目标字符串是否命中纯非核心杂项黑名单（不含团购/收银台，供 M4 与 M6 共用）。
BOOL DKCoolerIsNonCoreJunkTarget(NSString *target);

#ifdef __cplusplus
}
#endif

#endif /* DKCoolerRuntime_h */
