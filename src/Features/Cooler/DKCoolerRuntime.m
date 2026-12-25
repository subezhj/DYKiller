// DKCoolerRuntime.m — 纯 ObjC Runtime 动态安全 Swizzle 与命中状态记录。

#import "DKCoolerRuntime.h"
#import "DKHookLogger.h"

static NSMutableSet<NSString *> *DKCoolerInstalledKeys(void) {
    static NSMutableSet<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ keys = [NSMutableSet set]; });
    return keys;
}

static NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *DKCoolerHitMap(void) {
    static NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

static dispatch_queue_t DKCoolerStateQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.dykiller.cooler.runtime", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static void DKCoolerRecordHit(NSString *module, NSString *entry) {
    if (!module.length || !entry.length) return;
    dispatch_sync(DKCoolerStateQueue(), ^{
        NSMutableArray<NSString *> *list = DKCoolerHitMap()[module];
        if (!list) {
            list = [NSMutableArray array];
            DKCoolerHitMap()[module] = list;
        }
        if (![list containsObject:entry]) {
            [list addObject:entry];
        }
    });
}

void DKCoolerRecordNote(NSString *module, NSString *note) {
    DKCoolerRecordHit(module, note);
}

static BOOL DKCoolerMarkInstalled(NSString *installKey) {
    __block BOOL fresh = NO;
    dispatch_sync(DKCoolerStateQueue(), ^{
        NSMutableSet<NSString *> *keys = DKCoolerInstalledKeys();
        if (![keys containsObject:installKey]) {
            [keys addObject:installKey];
            fresh = YES;
        }
    });
    return fresh;
}

static BOOL DKCoolerReplaceMethod(NSString *module,
                                  NSString *className,
                                  SEL selector,
                                  BOOL isClassMethod,
                                  id block,
                                  IMP *origIMPOut) {
    if (!className.length || !selector || !block) return NO;
    Class cls = NSClassFromString(className);
    if (!cls) return NO;

    Method method = isClassMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    if (!method) return NO;

    NSString *prefix = isClassMethod ? @"+" : @"-";
    NSString *signature = [NSString stringWithFormat:@"%@[%@ %@]", prefix, className, NSStringFromSelector(selector)];
    if (!DKCoolerMarkInstalled(signature)) return NO;

    IMP newIMP = imp_implementationWithBlock(block);
    if (!newIMP) return NO;

    Class targetCls = isClassMethod ? object_getClass(cls) : cls;
    const char *typeEncoding = method_getTypeEncoding(method);
    IMP origIMP = method_getImplementation(method);

    // 若方法继承自父类，优先在当前类添加独立副本，避免误伤无关父类实现。
    if (class_addMethod(targetCls, selector, newIMP, typeEncoding)) {
        if (origIMPOut) *origIMPOut = origIMP;
    } else {
        IMP prev = method_setImplementation(method, newIMP);
        if (origIMPOut) *origIMPOut = prev ?: origIMP;
    }

    DKCoolerRecordHit(module ?: @"Cooler", signature);
    DKLogHookEvent(@"Cooler", module ?: @"Runtime", [NSString stringWithFormat:@"Hooked %@", signature]);
    return YES;
}

BOOL DKCoolerReplaceInstanceMethod(NSString *module,
                                   NSString *className,
                                   SEL selector,
                                   id block,
                                   IMP *origIMPOut) {
    return DKCoolerReplaceMethod(module, className, selector, NO, block, origIMPOut);
}

BOOL DKCoolerReplaceClassMethod(NSString *module,
                                NSString *className,
                                SEL selector,
                                id block,
                                IMP *origIMPOut) {
    return DKCoolerReplaceMethod(module, className, selector, YES, block, origIMPOut);
}

// 按参数个数生成严格匹配的 void 转发包装，避免 arm64 ABI 寄存器错位。
static BOOL DKCoolerInstallVoidNoOp(NSString *module,
                                    NSString *className,
                                    SEL selector,
                                    BOOL isClassMethod,
                                    BOOL (^shouldBlock)(void)) {
    Class cls = NSClassFromString(className);
    if (!cls) return NO;
    Method method = isClassMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    if (!method) return NO;

    char retType[16] = {0};
    method_getReturnType(method, retType, sizeof(retType));
    if (retType[0] != 'v') return NO;

    unsigned int argCount = method_getNumberOfArguments(method); // 含 self 与 _cmd
    __block IMP origIMP = NULL;
    id block = nil;

    switch (argCount) {
        case 2:
            block = ^(id self) {
                if (shouldBlock && shouldBlock()) return;
                if (origIMP) ((void (*)(id, SEL))origIMP)(self, selector);
            };
            break;
        case 3:
            block = ^(id self, id a1) {
                if (shouldBlock && shouldBlock()) return;
                if (origIMP) ((void (*)(id, SEL, id))origIMP)(self, selector, a1);
            };
            break;
        case 4:
            block = ^(id self, id a1, id a2) {
                if (shouldBlock && shouldBlock()) return;
                if (origIMP) ((void (*)(id, SEL, id, id))origIMP)(self, selector, a1, a2);
            };
            break;
        case 5:
            block = ^(id self, id a1, id a2, id a3) {
                if (shouldBlock && shouldBlock()) return;
                if (origIMP) ((void (*)(id, SEL, id, id, id))origIMP)(self, selector, a1, a2, a3);
            };
            break;
        case 6:
            block = ^(id self, id a1, id a2, id a3, id a4) {
                if (shouldBlock && shouldBlock()) return;
                if (origIMP) ((void (*)(id, SEL, id, id, id, id))origIMP)(self, selector, a1, a2, a3, a4);
            };
            break;
        default:
            return NO;
    }

    return DKCoolerReplaceMethod(module, className, selector, isClassMethod, block, &origIMP);
}

NSUInteger DKCoolerHookVoidNoOp(NSString *module,
                                NSString *className,
                                NSArray<NSString *> *selectorNames,
                                BOOL isClassMethod,
                                BOOL (^shouldBlock)(void)) {
    NSUInteger count = 0;
    for (NSString *selName in selectorNames) {
        if (DKCoolerInstallVoidNoOp(module, className, NSSelectorFromString(selName), isClassMethod, shouldBlock)) {
            count++;
        }
    }
    return count;
}

static BOOL DKCoolerInstallNilNoOp(NSString *module,
                                   NSString *className,
                                   SEL selector,
                                   BOOL isClassMethod,
                                   BOOL (^shouldBlock)(void)) {
    Class cls = NSClassFromString(className);
    if (!cls) return NO;
    Method method = isClassMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    if (!method) return NO;

    char retType[16] = {0};
    method_getReturnType(method, retType, sizeof(retType));
    if (retType[0] != '@') return NO;

    unsigned int argCount = method_getNumberOfArguments(method);
    __block IMP origIMP = NULL;
    id block = nil;

    switch (argCount) {
        case 2:
            block = ^id(id self) {
                if (shouldBlock && shouldBlock()) return nil;
                return origIMP ? ((id (*)(id, SEL))origIMP)(self, selector) : nil;
            };
            break;
        case 3:
            block = ^id(id self, id a1) {
                if (shouldBlock && shouldBlock()) return nil;
                return origIMP ? ((id (*)(id, SEL, id))origIMP)(self, selector, a1) : nil;
            };
            break;
        case 4:
            block = ^id(id self, id a1, id a2) {
                if (shouldBlock && shouldBlock()) return nil;
                return origIMP ? ((id (*)(id, SEL, id, id))origIMP)(self, selector, a1, a2) : nil;
            };
            break;
        case 5:
            block = ^id(id self, id a1, id a2, id a3) {
                if (shouldBlock && shouldBlock()) return nil;
                return origIMP ? ((id (*)(id, SEL, id, id, id))origIMP)(self, selector, a1, a2, a3) : nil;
            };
            break;
        default:
            return NO;
    }

    return DKCoolerReplaceMethod(module, className, selector, isClassMethod, block, &origIMP);
}

NSUInteger DKCoolerHookNilNoOp(NSString *module,
                               NSString *className,
                               NSArray<NSString *> *selectorNames,
                               BOOL isClassMethod,
                               BOOL (^shouldBlock)(void)) {
    NSUInteger count = 0;
    for (NSString *selName in selectorNames) {
        if (DKCoolerInstallNilNoOp(module, className, NSSelectorFromString(selName), isClassMethod, shouldBlock)) {
            count++;
        }
    }
    return count;
}

static BOOL DKCoolerInstallBoolReturn(NSString *module,
                                      NSString *className,
                                      SEL selector,
                                      BOOL isClassMethod,
                                      BOOL fallbackValue,
                                      BOOL (^shouldBlock)(void)) {
    Class cls = NSClassFromString(className);
    if (!cls) return NO;
    Method method = isClassMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    if (!method) return NO;

    char retType[16] = {0};
    method_getReturnType(method, retType, sizeof(retType));
    if (retType[0] != 'B' && retType[0] != 'c') return NO;

    unsigned int argCount = method_getNumberOfArguments(method);
    __block IMP origIMP = NULL;
    id block = nil;

    switch (argCount) {
        case 2:
            block = ^BOOL(id self) {
                if (shouldBlock && shouldBlock()) return fallbackValue;
                return origIMP ? ((BOOL (*)(id, SEL))origIMP)(self, selector) : fallbackValue;
            };
            break;
        case 3:
            block = ^BOOL(id self, id a1) {
                if (shouldBlock && shouldBlock()) return fallbackValue;
                return origIMP ? ((BOOL (*)(id, SEL, id))origIMP)(self, selector, a1) : fallbackValue;
            };
            break;
        case 4:
            block = ^BOOL(id self, id a1, id a2) {
                if (shouldBlock && shouldBlock()) return fallbackValue;
                return origIMP ? ((BOOL (*)(id, SEL, id, id))origIMP)(self, selector, a1, a2) : fallbackValue;
            };
            break;
        default:
            return NO;
    }

    return DKCoolerReplaceMethod(module, className, selector, isClassMethod, block, &origIMP);
}

NSUInteger DKCoolerHookBoolReturn(NSString *module,
                                  NSString *className,
                                  NSArray<NSString *> *selectorNames,
                                  BOOL isClassMethod,
                                  BOOL fallbackValue,
                                  BOOL (^shouldBlock)(void)) {
    NSUInteger count = 0;
    for (NSString *selName in selectorNames) {
        if (DKCoolerInstallBoolReturn(module, className, NSSelectorFromString(selName), isClassMethod, fallbackValue, shouldBlock)) {
            count++;
        }
    }
    return count;
}

NSString *DKCoolerDiagnosticSummary(void) {
    __block NSMutableString *report = [NSMutableString string];
    dispatch_sync(DKCoolerStateQueue(), ^{
        NSDictionary<NSString *, NSMutableArray<NSString *> *> *map = DKCoolerHitMap();
        if (map.count == 0) {
            [report appendString:@"尚未命中任何运行时目标类（可能尚未触发懒加载或类名已变化）。"];
            return;
        }
        NSArray<NSString *> *modules = [map.allKeys sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *mod in modules) {
            NSArray<NSString *> *entries = map[mod];
            [report appendFormat:@"[%@] (%lu 项)\n", mod, (unsigned long)entries.count];
            for (NSString *entry in entries) {
                [report appendFormat:@"  • %@\n", entry];
            }
        }
    });
    return [report copy];
}
