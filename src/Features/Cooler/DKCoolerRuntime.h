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

#ifdef __cplusplus
}
#endif

#endif /* DKCoolerRuntime_h */
