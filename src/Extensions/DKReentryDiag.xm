// DKReentryDiag.xm — M7 门控轻量诊断：仅观测左侧入口路由、页面实例复用、频道选中、Lynx 挂载与首屏回调耗时。
// M7 关闭时仅做单次原子布尔判断直接透传，零分配、零锁、零拦截、零行为修改。

#import "DKCoolerPerfProfiler.h"
#import "DouyinHeaders.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <string.h>

#pragma mark - 匿名实例编号与复用计数（固定有界表，不持有对象）

typedef struct {
    uintptr_t addr;
    uint32_t  instId;
    uint32_t  appearCount;
} DKDiagInstEntry;

static const NSUInteger kDKDiagInstCap = 256;
static os_unfair_lock gDKDiagInstLock = OS_UNFAIR_LOCK_INIT;
static DKDiagInstEntry gDKDiagInstTable[kDKDiagInstCap];
static NSUInteger gDKDiagInstUsed = 0;
static uint32_t gDKDiagNextInstId = 1;

static void DKDiagLookupInst(id obj, BOOL incrementAppear, uint32_t *outInst, uint32_t *outAppear) {
    uintptr_t addr = (uintptr_t)(__bridge void *)obj;
    uint32_t inst = 0;
    uint32_t appears = 0;
    if (addr != 0 && os_unfair_lock_trylock(&gDKDiagInstLock)) {
        NSUInteger found = NSNotFound;
        for (NSUInteger i = 0; i < gDKDiagInstUsed; i++) {
            if (gDKDiagInstTable[i].addr == addr) {
                found = i;
                break;
            }
        }
        if (found != NSNotFound) {
            if (incrementAppear) gDKDiagInstTable[found].appearCount++;
            inst = gDKDiagInstTable[found].instId;
            appears = gDKDiagInstTable[found].appearCount;
        } else {
            NSUInteger slot = (gDKDiagInstUsed < kDKDiagInstCap)
                ? gDKDiagInstUsed++
                : (NSUInteger)(gDKDiagNextInstId % kDKDiagInstCap);
            gDKDiagInstTable[slot].addr = addr;
            gDKDiagInstTable[slot].instId = gDKDiagNextInstId++;
            gDKDiagInstTable[slot].appearCount = incrementAppear ? 1 : 0;
            inst = gDKDiagInstTable[slot].instId;
            appears = gDKDiagInstTable[slot].appearCount;
        }
        os_unfair_lock_unlock(&gDKDiagInstLock);
    }
    if (outInst) *outInst = inst;
    if (outAppear) *outAppear = appears;
}

static BOOL DKDiagIsTrackedVCClassName(const char *name) {
    if (!name || name[0] == '\0') return NO;
    return strstr(name, "SideBar") != NULL
        || strstr(name, "Groupon") != NULL
        || strstr(name, "Nearby") != NULL
        || strstr(name, "Life") != NULL
        || strstr(name, "POI") != NULL
        || strstr(name, "Dito") != NULL
        || strstr(name, "BDX") != NULL
        || strstr(name, "Lynx") != NULL
        || strstr(name, "FeedContainer") != NULL
        || strstr(name, "MultiTab") != NULL;
}

static NSString *DKDiagClippedClassName(const char *name) {
    if (!name || name[0] == '\0') return @"unknown";
    size_t len = strnlen(name, 72);
    return [[NSString alloc] initWithBytes:name length:len encoding:NSUTF8StringEncoding] ?: @"unknown";
}

static NSString *DKDiagSafeChannelArg(id arg) {
    if (![arg isKindOfClass:NSString.class]) return nil;
    NSString *s = (NSString *)arg;
    if (!s.length || s.length > 48) return nil;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
               || c == '_' || c == '-' || c == '.';
        if (!ok) return nil;
    }
    return s;
}

static void DKDiagRecordVCEvent(UIViewController *vc, NSString *kind, BOOL incAppear, uint64_t durUs, BOOL tracked) {
    if (!tracked && durUs < 50000ULL) return;
    uint32_t inst = 0, appears = 0;
    DKDiagLookupInst(vc, incAppear, &inst, &appears);
    NSUInteger navDepth = vc.navigationController ? vc.navigationController.viewControllers.count : 0;
    DKPerfRecordReentryEvent(kind, @{
        @"cls": DKDiagClippedClassName(object_getClassName(vc)),
        @"inst": @(inst),
        @"appear_cnt": @(appears),
        @"reused": @(appears > 1),
        @"dur_us": @(durUs),
        @"nav_depth": @(navDepth),
        @"presented": @(vc.presentingViewController != nil),
        @"ch": DKPerfCurrentChannel() ?: @"",
    });
}

#pragma mark - 延迟只读回调观测（仅 M7 首次开启时校验精确类型编码后挂载，绝不改参数或返回值）

static BOOL DKDiagWrapVoid0(Class cls, NSString *clsLabel, const char *selName) {
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    const char *enc = method_getTypeEncoding(m);
    if (!enc || strcmp(enc, "v16@0:8") != 0) return NO;
    typedef void (*OrigFn)(id, SEL);
    __block OrigFn orig = NULL;
    NSString *selStr = [NSString stringWithUTF8String:selName];
    IMP blockImp = imp_implementationWithBlock(^void(id selfObj) {
        if (!DKPerfIsEnabled()) {
            orig(selfObj, sel);
            return;
        }
        uint64_t t0 = DKPerfNowNs();
        orig(selfObj, sel);
        uint64_t durUs = (DKPerfNowNs() - t0) / 1000ULL;
        uint32_t inst = 0;
        DKDiagLookupInst(selfObj, NO, &inst, NULL);
        DKPerfRecordReentryEvent(@"cb_hook", @{
            @"cls": clsLabel,
            @"sel": selStr,
            @"inst": @(inst),
            @"dur_us": @(durUs),
            @"ch": DKPerfCurrentChannel() ?: @"",
        });
    });
    orig = (OrigFn)method_setImplementation(m, blockImp);
    return orig != NULL;
}

static BOOL DKDiagWrapVoid1Obj(Class cls, NSString *clsLabel, const char *selName, BOOL isChannelSelect) {
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    const char *enc = method_getTypeEncoding(m);
    if (!enc || strcmp(enc, "v24@0:8@16") != 0) return NO;
    typedef void (*OrigFn)(id, SEL, id);
    __block OrigFn orig = NULL;
    NSString *selStr = [NSString stringWithUTF8String:selName];
    IMP blockImp = imp_implementationWithBlock(^void(id selfObj, id arg) {
        if (!DKPerfIsEnabled()) {
            orig(selfObj, sel, arg);
            return;
        }
        uint64_t t0 = DKPerfNowNs();
        orig(selfObj, sel, arg);
        uint64_t durUs = (DKPerfNowNs() - t0) / 1000ULL;
        uint32_t inst = 0;
        DKDiagLookupInst(selfObj, NO, &inst, NULL);
        if (isChannelSelect) {
            NSString *ch = DKDiagSafeChannelArg(arg);
            if (ch.length) DKPerfSetCurrentChannel(ch);
            DKPerfRecordReentryEvent(@"channel_select", @{
                @"cls": clsLabel,
                @"sel": selStr,
                @"ch": ch ?: (DKPerfCurrentChannel() ?: @""),
                @"dur_us": @(durUs),
            });
        } else {
            DKPerfRecordReentryEvent(@"cb_hook", @{
                @"cls": clsLabel,
                @"sel": selStr,
                @"inst": @(inst),
                @"dur_us": @(durUs),
                @"ch": DKPerfCurrentChannel() ?: @"",
            });
        }
    });
    orig = (OrigFn)method_setImplementation(m, blockImp);
    return orig != NULL;
}

void DKReentryDiagInstallLazyHooksIfNeeded(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        uint32_t hooked = 0;

        Class chMgr = NSClassFromString(@"AWEFeedChannelManager");
        if (chMgr) {
            const char *chSels[] = {
                "selectChannelWithID:",
                "switchToChannelWithID:",
                "didSelectChannel:",
                "selectChannel:",
                "setSelectedChannelID:",
            };
            for (size_t i = 0; i < sizeof(chSels) / sizeof(chSels[0]); i++) {
                if (DKDiagWrapVoid1Obj(chMgr, @"AWEFeedChannelManager", chSels[i], YES)) hooked++;
            }
        }

        NSArray<NSString *> *cbClasses = @[
            @"UILynxView",
            @"BDXLynxView",
            @"BDXContainerViewController",
            @"AWEGrouponC2ContainerViewController",
            @"AWELeftSideBarManager",
        ];
        const char *void0Sels[] = {
            "onFirstScreen",
            "didFirstScreen",
            "viewDidFirstScreen",
            "firstScreenDidFinish",
            "refreshData",
            "fetchData",
        };
        const char *void1Sels[] = {
            "lynxViewDidFirstScreen:",
            "viewDidFirstScreen:",
            "viewDidFinishLoadWithURL:",
            "didFinishLoadWithURL:",
            "containerDidFirstScreen:",
            "containerDidFinishLoad:",
            "openLeftSideBar:",
            "dismissLeftSideBar:",
            "showLeftSideBar:",
        };
        for (NSString *clsName in cbClasses) {
            Class c = NSClassFromString(clsName);
            if (!c) continue;
            for (size_t i = 0; i < sizeof(void0Sels) / sizeof(void0Sels[0]); i++) {
                if (DKDiagWrapVoid0(c, clsName, void0Sels[i])) hooked++;
            }
            for (size_t i = 0; i < sizeof(void1Sels) / sizeof(void1Sels[0]); i++) {
                if (DKDiagWrapVoid1Obj(c, clsName, void1Sels[i], NO)) hooked++;
            }
        }

        DKPerfNoteReentryDiagHookInstalled(hooked);
    });
}

#pragma mark - 轻量生命周期与导航观测钩子（M7 关闭时单次原子读即返回）

%group DKReentryDiagHooks

%hook UIViewController

- (void)viewWillAppear:(BOOL)animated {
    if (!DKPerfIsEnabled()) { %orig; return; }
    const char *name = object_getClassName(self);
    BOOL tracked = DKDiagIsTrackedVCClassName(name);
    uint64_t t0 = DKPerfNowNs();
    %orig;
    uint64_t durUs = (DKPerfNowNs() - t0) / 1000ULL;
    DKDiagRecordVCEvent(self, @"vc_will_appear", YES, durUs, tracked);
}

- (void)viewDidAppear:(BOOL)animated {
    if (!DKPerfIsEnabled()) { %orig; return; }
    const char *name = object_getClassName(self);
    BOOL tracked = DKDiagIsTrackedVCClassName(name);
    uint64_t t0 = DKPerfNowNs();
    %orig;
    uint64_t durUs = (DKPerfNowNs() - t0) / 1000ULL;
    DKDiagRecordVCEvent(self, @"vc_did_appear", NO, durUs, tracked);
}

- (void)viewWillDisappear:(BOOL)animated {
    if (!DKPerfIsEnabled()) { %orig; return; }
    const char *name = object_getClassName(self);
    BOOL tracked = DKDiagIsTrackedVCClassName(name);
    uint64_t t0 = DKPerfNowNs();
    %orig;
    uint64_t durUs = (DKPerfNowNs() - t0) / 1000ULL;
    DKDiagRecordVCEvent(self, @"vc_will_disappear", NO, durUs, tracked);
}

- (void)viewDidDisappear:(BOOL)animated {
    if (!DKPerfIsEnabled()) { %orig; return; }
    const char *name = object_getClassName(self);
    BOOL tracked = DKDiagIsTrackedVCClassName(name);
    uint64_t t0 = DKPerfNowNs();
    %orig;
    uint64_t durUs = (DKPerfNowNs() - t0) / 1000ULL;
    DKDiagRecordVCEvent(self, @"vc_did_disappear", NO, durUs, tracked);
}

%end

%hook UINavigationController

- (void)pushViewController:(UIViewController *)viewController animated:(BOOL)animated {
    if (!DKPerfIsEnabled()) { %orig; return; }
    uint64_t t0 = DKPerfNowNs();
    %orig;
    uint64_t durUs = (DKPerfNowNs() - t0) / 1000ULL;
    if (!viewController) return;
    uint32_t inst = 0, appears = 0;
    DKDiagLookupInst(viewController, NO, &inst, &appears);
    DKPerfRecordReentryEvent(@"nav_push", @{
        @"cls": DKDiagClippedClassName(object_getClassName(viewController)),
        @"inst": @(inst),
        @"appear_cnt": @(appears),
        @"dur_us": @(durUs),
        @"nav_depth": @(self.viewControllers.count),
        @"ch": DKPerfCurrentChannel() ?: @"",
    });
}

- (UIViewController *)popViewControllerAnimated:(BOOL)animated {
    if (!DKPerfIsEnabled()) return %orig;
    uint64_t t0 = DKPerfNowNs();
    UIViewController *popped = %orig;
    uint64_t durUs = (DKPerfNowNs() - t0) / 1000ULL;
    if (popped) {
        uint32_t inst = 0;
        DKDiagLookupInst(popped, NO, &inst, NULL);
        DKPerfRecordReentryEvent(@"nav_pop", @{
            @"cls": DKDiagClippedClassName(object_getClassName(popped)),
            @"inst": @(inst),
            @"dur_us": @(durUs),
            @"nav_depth": @(self.viewControllers.count),
            @"ch": DKPerfCurrentChannel() ?: @"",
        });
    }
    return popped;
}

%end

%end

%group DKReentryLynxWindowHooks
%hook UILynxView
- (void)didMoveToWindow {
    if (!DKPerfIsEnabled()) { %orig; return; }
    uint64_t t0 = DKPerfNowNs();
    %orig;
    uint64_t durUs = (DKPerfNowNs() - t0) / 1000ULL;
    uint32_t inst = 0;
    DKDiagLookupInst(self, NO, &inst, NULL);
    DKPerfRecordReentryEvent(@"lynx_window", @{
        @"cls": DKDiagClippedClassName(object_getClassName(self)),
        @"inst": @(inst),
        @"in_win": @(self.window != nil),
        @"dur_us": @(durUs),
        @"ch": DKPerfCurrentChannel() ?: @"",
    });
}
%end
%end

%group DKReentryBDXLynxWindowHooks
%hook BDXLynxView
- (void)didMoveToWindow {
    if (!DKPerfIsEnabled()) { %orig; return; }
    uint64_t t0 = DKPerfNowNs();
    %orig;
    uint64_t durUs = (DKPerfNowNs() - t0) / 1000ULL;
    uint32_t inst = 0;
    DKDiagLookupInst(self, NO, &inst, NULL);
    DKPerfRecordReentryEvent(@"lynx_window", @{
        @"cls": DKDiagClippedClassName(object_getClassName(self)),
        @"inst": @(inst),
        @"in_win": @(self.window != nil),
        @"dur_us": @(durUs),
        @"ch": DKPerfCurrentChannel() ?: @"",
    });
}
%end
%end

%ctor {
    %init(DKReentryDiagHooks);
    if (NSClassFromString(@"UILynxView")) {
        %init(DKReentryLynxWindowHooks);
    }
    if (NSClassFromString(@"BDXLynxView")) {
        %init(DKReentryBDXLynxWindowHooks);
    }
}
