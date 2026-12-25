// DKCoolerSettings.xm — 降温与减容模块设置项登记（每个子模块独立开关 + 手动保洁 + 运行时诊断）。

#import "DKCoolerRuntime.h"
#import "DKCoolerStorageCleaner.h"
#import "DKCoolerPerfProfiler.h"
#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import <UIKit/UIKit.h>

static void DKCoolerPresentAlert(UIViewController *presenter, NSString *title, NSString *message) {
    if (!presenter) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

%ctor {
    // M1：Pitaya 端侧 AI 熔断
    DKSettingsRegister(DKKeyCoolerDisablePitaya, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeSwitch(
            DKKeyCoolerDisablePitaya,
            @"Pitaya 端侧 AI 熔断",
            @"空实现 Pitaya 初始化、端侧推理、特征工程（feature_engineering.db）与模型包下载，显著降低连续刷视频 CPU 发热与写盘。"
        );
        return DKSettingsNeedsRestart(item);
    });

    // M2：本地日志、性能采样与埋点静默
    DKSettingsRegister(DKKeyCoolerSilenceLocalLogs, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeSwitch(
            DKKeyCoolerSilenceLocalLogs,
            @"静默本地日志与埋点写盘",
            @"POSIX 层将 /Library/alog/*.alog 归档写盘透明重定向至 /dev/null，并动态静默 BDALog/AWEALog、Heimdallr 高频采样与 TTTracker；保留防崩与 MSSDK 风控激活。"
        );
        return DKSettingsOnChange(item, ^{
            DKCoolerRefreshLocalLogsFlag();
        });
    });

    // M4-1：Forest / BDXRL / Gecko 非核心资源后台预载拦截
    DKSettingsRegister(DKKeyCoolerFilterGeckoChannels, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeSwitch(
            DKKeyCoolerFilterGeckoChannels,
            @"非核心资源后台预载拦截",
            @"仅在 Forest/BDXRL/IESGurd 后台预载与频道同步入口前置剔除投屏、直播、电商、广告弹窗、问卷、剪映锚点与小程序；不拦截用户主动点击的前台按需加载，内置连续 3 次自动熔断放行。"
        );
        return DKSettingsOnChange(item, ^{
            DKCoolerRefreshGeckoFlags();
        });
    });

    // M4-2：团购/收银台后台预载独立拦截开关
    DKSettingsRegister(DKKeyCoolerFilterGrouponPreload, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeSwitch(
            DKKeyCoolerFilterGrouponPreload,
            @"团购/收银台后台预载拦截",
            @"独立拦截 poi_ng_order_center、life_mc_lynx_* 与 fe_lynx_cashdesk* 的后台静默预载（节省 ~14 MB）；不拦截用户主动点开团购/收银台的前台加载。"
        );
        return DKSettingsOnChange(item, ^{
            DKCoolerRefreshGeckoFlags();
        });
    });

    // M5：EffectSDK 特效与算法模型下载拦截
    DKSettingsRegister(DKKeyCoolerBlockEffectSDK, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerBlockEffectSDK,
            @"EffectSDK 特效下载拦截",
            @"在特效与端侧算法模型下载入口直接跳过，避免后台静默拉取与解包，与网络层规则形成双保险。"
        );
    });

    // M3-1：视频解码硬解优选（避开 ByteVC2 软解）
    DKSettingsRegister(DKKeyCoolerPreferHardwareDecode, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerPreferHardwareDecode,
            @"优先硬解（避开 ByteVC2 软解）",
            @"选流阶段优先 H.264 / HEVC(ByteVC1) 硬件解码，避开高发热的 ByteVC2 软解；若视频无备用流则自动兜底放行，不黑屏。"
        );
    });

    // M3-2：限制视频预加载队列深度
    DKSettingsRegister(DKKeyCoolerLimitPreload, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerLimitPreload,
            @"限制视频预加载队列",
            @"收窄滑动时的并发视频预加载队列深度，降低后台解码与磁盘读写发热。"
        );
    });

    // M3-3：预加载队列深度档位（依赖 DKKeyCoolerLimitPreload）
    DKSettingsRegister(DKKeyCoolerPreloadDepth, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeChoiceWithDefault(
            DKKeyCoolerPreloadDepth,
            @"预加载队列深度",
            @[ @"仅预载 1 条（推荐）", @"最多预载 2 条（均衡）", @"暂停后台预载（0 条）" ],
            0
        );
        return DKSettingsWithInfo(item, @"「仅预载 1 条」在省电降温与切视频流畅度之间最均衡；网络较慢时可选 2 条。");
    });

    // M6-1：退后台安全保洁（24h 冷却，永久跳过草稿/登录态/IM）
    DKSettingsRegister(DKKeyCoolerAutoCleanStorage, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerAutoCleanStorage,
            @"退后台自动安全保洁",
            @"每 24 小时最多自动执行一次：清空 Pitaya/日志/特效缓存、按 LRU 限容播放与图片缓存、裁剪膨胀 MMKV；永久跳过未发布草稿（kAWEPublishLocalVideoStorageFolder）、登录态与 IM。"
        );
    });

    // M6-2：立即执行安全保洁
    DKSettingsRegister(DKKeyCoolerCleanNow, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeAction(
            DKKeyCoolerCleanNow,
            @"立即执行安全保洁",
            DKCoolerLastCleanSummary(),
            ^(AWESettingItemModel *row, UIViewController *presenter) {
                __weak AWESettingItemModel *weakRow = row;
                __weak UIViewController *weakPresenter = presenter;
                DKCoolerRunStorageCleanNow(^(__unused unsigned long long freedBytes, NSString *summary) {
                    weakRow.detail = summary;
                    DKSettingsReloadCurrentPage();
                    DKCoolerPresentAlert(weakPresenter, @"安全保洁完成",
                        [NSString stringWithFormat:@"%@\n\n已永久跳过未发布草稿、登录鉴权态与 IM 数据。", summary]);
                });
            }
        );
        return DKSettingsWithoutBackup(item);
    });

    // 诊断：查看运行时 Hook 命中状态
    DKSettingsRegister(DKKeyCoolerRuntimeStatus, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeAction(
            DKKeyCoolerRuntimeStatus,
            @"查看降温模块命中状态",
            @"诊断",
            ^(__unused AWESettingItemModel *row, UIViewController *presenter) {
                NSString *summary = [NSString stringWithFormat:
                    @"最近保洁：%@\nALog /dev/null 拦截：%llu 次\nForest 预载拦截：%llu 次\n\n%@",
                    DKCoolerLastCleanSummary(),
                    (unsigned long long)DKCoolerALogSinkHitCount(),
                    (unsigned long long)DKCoolerForestBlockedHitCount(),
                    DKCoolerDiagnosticSummary()];
                DKCoolerPresentAlert(presenter, @"降温与减容 · 运行时命中", summary);
            }
        );
        return DKSettingsWithoutBackup(item);
    });

    // M7-1：本次运行性能采样（纯进程内状态，默认关闭、不持久化、退出进程自动关闭，OFF 时严格 0 开销）
    DKSettingsRegister(DKKeyCoolerPerfProfiler, ^AWESettingItemModel *{
        NSString *status = DKPerfIsStopping() ? @"正在停止..." : (DKPerfIsEnabled() ? @"已开启（10s 采样）" : @"已关闭");
        AWESettingItemModel *item = DKMakeAction(
            DKKeyCoolerPerfProfiler,
            @"本次运行性能采样",
            status,
            ^(AWESettingItemModel *row, UIViewController *presenter) {
                if (DKPerfIsStopping()) {
                    DKCoolerPresentAlert(presenter, @"性能采样", @"正在停止并导出上一轮采样，请稍候。");
                    return;
                }
                BOOL next = !DKPerfIsEnabled();
                DKPerfSetEnabled(next);
                row.detail = next ? @"已开启（10s 采样）" : @"已关闭";
                DKSettingsReloadCurrentPage();
            }
        );
        DKSettingsWithInfo(item, @"默认关闭且不持久化，退出抖音自动关闭（关闭时 0 定时器、0 Mach 调用、0 写盘）。开启后每 10 秒低频采样线程 CPU/内存/磁盘写/唤醒，每分钟写入 Documents/DYKillerPerf/perf_report.json（<= 250 KiB）。");
        return DKSettingsWithoutBackup(item);
    });

    // M7-2：导出并停止性能采样报告
    DKSettingsRegister(DKKeyCoolerPerfExport, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeAction(
            DKKeyCoolerPerfExport,
            @"导出并停止性能报告",
            @"JSON",
            ^(__unused AWESettingItemModel *row, UIViewController *presenter) {
                __weak UIViewController *weakPresenter = presenter;
                DKPerfStopAndExport(^(__unused NSString *reportPath, NSString *summary) {
                    DKSettingsReloadCurrentPage();
                    DKCoolerPresentAlert(weakPresenter, @"性能采样报告", summary);
                });
            }
        );
        return DKSettingsWithoutBackup(item);
    });
}
