// DKCoolerRuntime.m — 纯 ObjC Runtime 动态安全 Swizzle 与命中状态记录。

#import "DKCoolerRuntime.h"
#import "DKHookLogger.h"
#import <errno.h>
#import <fcntl.h>
#import <objc/runtime.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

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

    // P0-4：必须在发布新 IMP 之前先把 origIMP 写入 *origIMPOut 并加内存屏障，
    // 防止并发线程在新 IMP 生效瞬间读到 NULL origIMP。
    if (origIMPOut) {
        *origIMPOut = origIMP;
        __sync_synchronize();
    }

    // 若方法继承自父类，优先在当前类添加独立副本，避免误伤无关父类实现。
    if (!class_addMethod(targetCls, selector, newIMP, typeEncoding)) {
        IMP prev = method_setImplementation(method, newIMP);
        if (origIMPOut && prev && prev != origIMP) {
            *origIMPOut = prev;
            __sync_synchronize();
        }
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

BOOL DKCoolerMethodHasBlockArg(Method method) {
    if (!method) return NO;
    unsigned int argCount = method_getNumberOfArguments(method);
    for (unsigned int i = 2; i < argCount; i++) {
        char argType[32] = {0};
        method_getArgumentType(method, i, argType, sizeof(argType));
        const char *t = argType;
        while (*t == 'r' || *t == 'n' || *t == 'N' || *t == 'o' || *t == 'O' || *t == 'R' || *t == 'V') {
            t++;
        }
        if (t[0] == '@' && t[1] == '?') {
            return YES;
        }
    }
    return NO;
}

// 校验方法所有参数是否均通过 arm64 通用整数寄存器（x2..x5）传递，
// 同时拒绝包含 "@?"（Block 回调）的方法，防止 no-op 吞掉回调引发挂死。
static BOOL DKCoolerMethodArgsAreGPRNoCallback(Method method) {
    if (DKCoolerMethodHasBlockArg(method)) return NO;
    unsigned int argCount = method_getNumberOfArguments(method);
    for (unsigned int i = 2; i < argCount; i++) {
        char argType[32] = {0};
        method_getArgumentType(method, i, argType, sizeof(argType));
        const char *t = argType;
        // 跳过类型限定符（r=const, n=in, N=inout, o=out, O=bycopy, R=byref, V=oneway）
        while (*t == 'r' || *t == 'n' || *t == 'N' || *t == 'o' || *t == 'O' || *t == 'R' || *t == 'V') {
            t++;
        }
        switch (*t) {
            case '@': case '#': case ':':
            case 'c': case 'C': case 's': case 'S':
            case 'i': case 'I': case 'l': case 'L':
            case 'q': case 'Q': case 'B':
            case '^': case '*':
                break;
            default:
                return NO;
        }
    }
    return YES;
}

// 按参数个数生成严格匹配的 void 转发包装：所有透传参数使用 uintptr_t（不触发 ARC retain/release，
// 同时兼容对象指针与 BOOL/NSInteger 等标量，彻底杜绝标量 0x1 传给 objc_retain 引发 SIGSEGV）。
static BOOL DKCoolerInstallVoidNoOp(NSString *module,
                                    NSString *className,
                                    SEL selector,
                                    BOOL isClassMethod,
                                    BOOL (^shouldBlock)(void)) {
    Class cls = NSClassFromString(className);
    if (!cls) return NO;
    Method method = isClassMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    if (!method || !DKCoolerMethodArgsAreGPRNoCallback(method)) return NO;

    char retType[16] = {0};
    method_getReturnType(method, retType, sizeof(retType));
    if (retType[0] != 'v') return NO;

    unsigned int argCount = method_getNumberOfArguments(method); // 含 self 与 _cmd
    __block IMP origIMP = NULL;
    id block = nil;

    if (argCount == 2) {
        block = ^(id self) {
            if (shouldBlock && shouldBlock()) return;
            if (origIMP) ((void (*)(id, SEL))origIMP)(self, selector);
        };
    } else if (argCount == 3) {
        block = ^(id self, uintptr_t a1) {
            if (shouldBlock && shouldBlock()) return;
            if (origIMP) ((void (*)(id, SEL, uintptr_t))origIMP)(self, selector, a1);
        };
    } else if (argCount == 4) {
        block = ^(id self, uintptr_t a1, uintptr_t a2) {
            if (shouldBlock && shouldBlock()) return;
            if (origIMP) ((void (*)(id, SEL, uintptr_t, uintptr_t))origIMP)(self, selector, a1, a2);
        };
    } else if (argCount == 5) {
        block = ^(id self, uintptr_t a1, uintptr_t a2, uintptr_t a3) {
            if (shouldBlock && shouldBlock()) return;
            if (origIMP) ((void (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t))origIMP)(self, selector, a1, a2, a3);
        };
    } else if (argCount == 6) {
        block = ^(id self, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t a4) {
            if (shouldBlock && shouldBlock()) return;
            if (origIMP) ((void (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t))origIMP)(self, selector, a1, a2, a3, a4);
        };
    } else {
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
    if (!method || !DKCoolerMethodArgsAreGPRNoCallback(method)) return NO;

    char retType[16] = {0};
    method_getReturnType(method, retType, sizeof(retType));
    if (retType[0] != '@') return NO;

    unsigned int argCount = method_getNumberOfArguments(method);
    __block IMP origIMP = NULL;
    id block = nil;

    if (argCount == 2) {
        block = ^id(id self) {
            if (shouldBlock && shouldBlock()) return nil;
            return origIMP ? ((id (*)(id, SEL))origIMP)(self, selector) : nil;
        };
    } else if (argCount == 3) {
        block = ^id(id self, uintptr_t a1) {
            if (shouldBlock && shouldBlock()) return nil;
            return origIMP ? ((id (*)(id, SEL, uintptr_t))origIMP)(self, selector, a1) : nil;
        };
    } else if (argCount == 4) {
        block = ^id(id self, uintptr_t a1, uintptr_t a2) {
            if (shouldBlock && shouldBlock()) return nil;
            return origIMP ? ((id (*)(id, SEL, uintptr_t, uintptr_t))origIMP)(self, selector, a1, a2) : nil;
        };
    } else if (argCount == 5) {
        block = ^id(id self, uintptr_t a1, uintptr_t a2, uintptr_t a3) {
            if (shouldBlock && shouldBlock()) return nil;
            return origIMP ? ((id (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t))origIMP)(self, selector, a1, a2, a3) : nil;
        };
    } else {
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
    if (!method || !DKCoolerMethodArgsAreGPRNoCallback(method)) return NO;

    char retType[16] = {0};
    method_getReturnType(method, retType, sizeof(retType));
    if (retType[0] != 'B' && retType[0] != 'c') return NO;

    unsigned int argCount = method_getNumberOfArguments(method);
    __block IMP origIMP = NULL;
    id block = nil;

    if (argCount == 2) {
        block = ^BOOL(id self) {
            if (shouldBlock && shouldBlock()) return fallbackValue;
            return origIMP ? ((BOOL (*)(id, SEL))origIMP)(self, selector) : fallbackValue;
        };
    } else if (argCount == 3) {
        block = ^BOOL(id self, uintptr_t a1) {
            if (shouldBlock && shouldBlock()) return fallbackValue;
            return origIMP ? ((BOOL (*)(id, SEL, uintptr_t))origIMP)(self, selector, a1) : fallbackValue;
        };
    } else if (argCount == 4) {
        block = ^BOOL(id self, uintptr_t a1, uintptr_t a2) {
            if (shouldBlock && shouldBlock()) return fallbackValue;
            return origIMP ? ((BOOL (*)(id, SEL, uintptr_t, uintptr_t))origIMP)(self, selector, a1, a2) : fallbackValue;
        };
    } else {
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

#pragma mark - 只读 41.6.0 预加载类与方法签名探测（按需手动触发，零 Hook）

static BOOL DKProbeNameMatchesAny(const char *name, const char *const *patterns, size_t count) {
    if (!name || !name[0]) return NO;
    for (size_t i = 0; i < count; i++) {
        if (strcasestr(name, patterns[i]) != NULL) return YES;
    }
    return NO;
}

static void DKProbeAppendMethods(Class cls, BOOL isClassMethod, NSMutableArray<NSString *> *outMethods) {
    static const char *const kSelPatterns[] = {
        "preload", "prefetch", "poll", "addtask", "syncresource", "predownload", "starttask"
    };
    unsigned int mCount = 0;
    Method *methods = class_copyMethodList(isClassMethod ? object_getClass(cls) : cls, &mCount);
    if (!methods) return;
    for (unsigned int i = 0; i < mCount && outMethods.count < 30; i++) {
        const char *selName = sel_getName(method_getName(methods[i]));
        if (!DKProbeNameMatchesAny(selName, kSelPatterns, sizeof(kSelPatterns) / sizeof(kSelPatterns[0]))) continue;
        const char *enc = method_getTypeEncoding(methods[i]) ?: "";
        [outMethods addObject:[NSString stringWithFormat:@"  %c %s   [%s]", isClassMethod ? '+' : '-', selName, enc]];
    }
    free(methods);
}

static BOOL DKProbeWriteAtomicText(NSString *content, NSString **relPathOut) {
    NSString *home = NSHomeDirectory();
    if (!home.length) return NO;
    NSData *data = [content dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return NO;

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
    snprintf(tmpName, sizeof(tmpName), ".probe_%u.tmp", (unsigned int)arc4random());
    int tmpFD = openat(perfFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (tmpFD < 0) {
        close(perfFD);
        return NO;
    }

    const uint8_t *bytes = (const uint8_t *)data.bytes;
    size_t len = data.length, written = 0;
    BOOL ok = YES;
    while (written < len) {
        ssize_t n = write(tmpFD, bytes + written, len - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = NO;
            break;
        }
        if (n == 0) { ok = NO; break; }
        written += (size_t)n;
    }
    if (close(tmpFD) != 0) ok = NO;
    if (ok) {
        if (renameat(perfFD, tmpName, perfFD, "preload_probe_4160.txt") != 0) {
            ok = NO;
            unlinkat(perfFD, tmpName, 0);
        }
    } else {
        unlinkat(perfFD, tmpName, 0);
    }
    close(perfFD);
    if (ok && relPathOut) *relPathOut = @"Documents/DYKillerPerf/preload_probe_4160.txt";
    return ok;
}

void DKCoolerExportPreloadProbeAsync(void (^completion)(NSString *summary)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            static const char *const kClassPatterns[] = {
                "VideoPreload", "FeedPreload", "BSPreload", "TTVideoEnginePreload",
                "PreloadManager", "AwemePreload",
                "IESForest", "BDXForest", "BDXResourceLoader", "IESGurd",
                "Morphling", "BDPPreload", "TMAPreload", "Unisus"
            };
            unsigned int classCount = 0;
            Class *classes = objc_copyClassList(&classCount);
            NSMutableArray<NSString *> *matchedBlocks = [NSMutableArray array];
            NSUInteger totalMethods = 0;
            NSUInteger scannedClasses = classCount;

            if (classes) {
                for (unsigned int i = 0; i < classCount && matchedBlocks.count < 140; i++) {
                    const char *name = class_getName(classes[i]);
                    if (!DKProbeNameMatchesAny(name, kClassPatterns, sizeof(kClassPatterns) / sizeof(kClassPatterns[0]))) continue;
                    NSMutableArray<NSString *> *mLines = [NSMutableArray array];
                    DKProbeAppendMethods(classes[i], NO, mLines);
                    DKProbeAppendMethods(classes[i], YES, mLines);
                    if (mLines.count == 0) continue;
                    totalMethods += mLines.count;
                    [mLines sortUsingSelector:@selector(compare:)];
                    [matchedBlocks addObject:[NSString stringWithFormat:@"@class %s (%lu)\n%@",
                                              name, (unsigned long)mLines.count,
                                              [mLines componentsJoinedByString:@"\n"]]];
                }
                free(classes);
            }

            [matchedBlocks sortUsingSelector:@selector(compare:)];
            NSString *appVer = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
            NSMutableString *doc = [NSMutableString stringWithFormat:
                @"# DYKiller Read-Only Preload Probe\n# App: %@ | Build: %@ | ScannedClasses: %lu | MatchedClasses: %lu | MatchedMethods: %lu\n\n",
                appVer, DK_VERSION, (unsigned long)scannedClasses,
                (unsigned long)matchedBlocks.count, (unsigned long)totalMethods];
            [doc appendString:[matchedBlocks componentsJoinedByString:@"\n\n"]];
            [doc appendString:@"\n"];

            NSString *relPath = nil;
            BOOL ok = DKProbeWriteAtomicText(doc, &relPath);
            NSString *summary = ok
                ? [NSString stringWithFormat:@"只读扫描完成（零 Hook）\n扫描类：%lu\n命中预载相关类：%lu\n命中候选方法：%lu\n大小：%.1f KB\n\n已导出至：\n%@",
                   (unsigned long)scannedClasses, (unsigned long)matchedBlocks.count,
                   (unsigned long)totalMethods, (double)doc.length / 1024.0, relPath]
                : @"只读探测导出失败（无法写入 Documents/DYKillerPerf/preload_probe_4160.txt）。";

            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(summary); });
            }
        }
    });
}
