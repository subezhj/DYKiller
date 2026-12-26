// DKCoolerSettings.xm — 降温与减容模块设置项登记（每个子模块独立开关 + 手动保洁 + 运行时诊断）。

#import "DKCoolerRuntime.h"
#import "DKCoolerStorageCleaner.h"
#import "DKCoolerGeckoManager.h"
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
            @"仅过滤已识别的非核心后台频道数组，不处理小程序、团购、医疗与前台请求。"
        );
        return DKSettingsOnChange(item, ^{
            DKCoolerRefreshGeckoFlags();
        });
    });

    // M4-2：团购/收银台后台预载独立拦截开关
    DKSettingsRegister(DKKeyCoolerFilterGrouponPreload, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeSwitch(
            DKKeyCoolerFilterGrouponPreload,
            @"团购/收银台后台预载拦截（暂停）",
            @"为排查转圈，本版保留设置值，始终放行团购、订单和支付。"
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

    // M6-1：分类开关 — 过期日志与临时缓存
    DKSettingsRegister(DKKeyCoolerCleanLogsTemp, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerCleanLogsTemp,
            @"清理过期日志与临时文件",
            @"仅清理超过 10 分钟的非活跃历史归档日志（Library/alog/*/ready/）、临时实况缓存与旧埋点；保留活跃 mmap、近期性能诊断与所有业务数据。"
        );
    });

    // M6-2：分类开关 — 视频与图片缓存限容
    DKSettingsRegister(DKKeyCoolerCleanMediaCap, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerCleanMediaCap,
            @"视频与图片缓存 LRU 限容",
            @"按最后修改时间限容 TTPlayerCache（50 MB）、图片缓存（20 MB）与 cronet（10 MB）；绝不触碰 Gecko、TTNet、MMKV 与 BDX 订单快照。"
        );
    });

    DKSettingsRegister(DKKeyCoolerMiniPreload, ^AWESettingItemModel *{
        return DKSettingsOnChange(DKMakeSwitch(DKKeyCoolerMiniPreload, @"限制小程序后台预加载",
            @"默认关闭。仅过滤已识别的后台批量预取，不影响推荐卡、主动打开和缓存清理。未匹配兼容方法时放行。"), ^{
            DKCoolerGeckoRefreshPreloadFlag();
        });
    });
    DKSettingsRegister(DKKeyCoolerMiniCache, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyCoolerMiniCache, @"清理小程序过期缓存",
            @"默认关闭。仅处理 Library/tma/cache/tmp 下超过 7 天的临时文件，不清应用包、登录数据或设置。");
    });
    DKSettingsRegister(DKKeyCoolerCleanDeepAssets, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerCleanDeepAssets,
            @"深度清理特效/模型（默认关）",
            @"谨慎开启：清理 Pitaya 模型、AR 特效包、模板；永久跳过未发布草稿、登录态、IM、Gecko 与订单数据。"
        );
    });

    // M6-4：可选定期退后台自动保洁（24h 冷却，仅清已选分类）
    DKSettingsRegister(DKKeyCoolerAutoCleanStorage, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerAutoCleanStorage,
            @"退后台定期自动清理（24h）",
            @"每 24 小时最多自动执行一次，且仅清理上方已勾选的分类；切回前台立刻中止清理循环，绝不拖慢热启动。"
        );
    });

    // M6-5：扫描缓存预览
    DKSettingsRegister(DKKeyCoolerScanCache, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeAction(
            DKKeyCoolerScanCache,
            @"扫描缓存预览",
            @"只读",
            ^(__unused AWESettingItemModel *row, UIViewController *presenter) {
                __weak UIViewController *weakPresenter = presenter;
                DKCoolerScanStoragePreview(^(unsigned long long selectedBytes, NSString *previewText) {
                    UIViewController *vc = weakPresenter;
                    if (!vc) return;
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"沙盒缓存扫描预览"
                                                                                   message:previewText
                                                                            preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
                    if (selectedBytes > 0) {
                        [alert addAction:[UIAlertAction actionWithTitle:@"按已选分类清理"
                                                                  style:UIAlertActionStyleDestructive
                                                                handler:^(__unused UIAlertAction *action) {
                            DKCoolerRunStorageClean(YES, ^(__unused unsigned long long freedBytes, NSString *summary) {
                                DKSettingsReloadCurrentPage();
                                DKCoolerPresentAlert(vc, @"手动清理完成", summary);
                            });
                        }]];
                    }
                    [vc presentViewController:alert animated:YES completion:nil];
                });
            }
        );
        return DKSettingsWithoutBackup(item);
    });

    // M6-6：立即手动清理（按已选分类）
    DKSettingsRegister(DKKeyCoolerCleanNow, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeAction(
            DKKeyCoolerCleanNow,
            @"立即手动清理（按已选分类）",
            DKCoolerLastCleanSummary(),
            ^(AWESettingItemModel *row, UIViewController *presenter) {
                __weak AWESettingItemModel *weakRow = row;
                __weak UIViewController *weakPresenter = presenter;
                DKCoolerRunStorageClean(YES, ^(__unused unsigned long long freedBytes, NSString *summary) {
                    weakRow.detail = summary;
                    DKSettingsReloadCurrentPage();
                    DKCoolerPresentAlert(weakPresenter, @"安全保洁结果", summary);
                });
            }
        );
        return DKSettingsWithoutBackup(item);
    });

    // M6-7：查看清理记录
    DKSettingsRegister(DKKeyCoolerCleanHistory, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeAction(
            DKKeyCoolerCleanHistory,
            @"查看清理记录",
            @"最近 10 次",
            ^(__unused AWESettingItemModel *row, UIViewController *presenter) {
                DKCoolerPresentAlert(presenter, @"沙盒清理历史记录", DKCoolerCleanHistoryText());
            }
        );
        return DKSettingsWithoutBackup(item);
    });

    // M6-Gecko：独立 Gecko 动态资源管理（默认关闭、持久化）
    DKSettingsRegister(DKKeyCoolerGeckoMgrEnabled, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeSwitch(
            DKKeyCoolerGeckoMgrEnabled,
            @"启用 Gecko 动态资源管理",
            @"独立总开关（默认关闭）：关闭时零扫描、零定时器、零拦截、零清理 Gecko。永久跳过 .inactive、gurd_internal_packages、TTNetDownloaderTopDir 与团购/POI/订单/支付/混合频道。"
        );
        return DKSettingsOnChange(item, ^{
            DKCoolerGeckoRefreshPreloadFlag();
        });
    });
    DKSettingsRegister(DKKeyCoolerGeckoCleanLive, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerGeckoCleanLive,
            @"清理非核心直播动态资源",
            @"仅清理已验证的 live_douyin_*、formatlive_* 与 z_live_lynx_template，优先走官方 IESGurd 接口，无法确认索引一致性时自动跳过。"
        );
    });
    DKSettingsRegister(DKKeyCoolerGeckoCleanMall, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerGeckoCleanMall,
            @"清理非核心商城营销资源",
            @"仅清理 ecom_mall_*、mall_channel_*、morphling_ecom_* 等商城营销频道，严格保留订单详情、团购与收银台频道。"
        );
    });
    DKSettingsRegister(DKKeyCoolerGeckoCleanExpired, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerGeckoCleanExpired,
            @"清理过期旧版本目录（>24h）",
            @"仅在同一非核心频道存在多个数字版本号且旧版本超过 24 小时未修改时清理旧版本，始终保留最新版本，绝不碰 .inactive。"
        );
    });
    DKSettingsRegister(DKKeyCoolerGeckoLimitPreload, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeSwitch(
            DKKeyCoolerGeckoLimitPreload,
            @"限制非必要后台预下载",
            @"受 Gecko 总开关控制，仅限无回调后台频道数组。未覆盖时放行，可在扫描预览或性能报告查看状态。"
        );
        return DKSettingsOnChange(item, ^{
            DKCoolerGeckoRefreshPreloadFlag();
        });
    });
    DKSettingsRegister(DKKeyCoolerGeckoAutoManage, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyCoolerGeckoAutoManage,
            @"退后台自动管理 Gecko（24h）",
            @"仅当 gurd_cache 超过设定阈值且距上次满 24 小时时在后台按已选子项执行，切回前台立刻中止。"
        );
    });
    DKSettingsRegister(DKKeyCoolerGeckoThresholdMB, ^AWESettingItemModel *{
        return DKMakeChoiceWithDefault(
            DKKeyCoolerGeckoThresholdMB,
            @"自动管理触发阈值",
            @[ @"200 MB（推荐）", @"150 MB", @"300 MB", @"400 MB" ],
            0
        );
    });
    DKSettingsRegister(DKKeyCoolerGeckoScan, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeAction(
            DKKeyCoolerGeckoScan,
            @"扫描 Gecko 占用与预览",
            @"只读",
            ^(__unused AWESettingItemModel *row, UIViewController *presenter) {
                __weak UIViewController *weakPresenter = presenter;
                DKCoolerGeckoScanPreview(^(unsigned long long reclaimableBytes, NSString *reportText) {
                    UIViewController *vc = weakPresenter;
                    if (!vc) return;
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Gecko 频道占用与清理预览"
                                                                                   message:reportText
                                                                            preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
                    if (reclaimableBytes > 0) {
                        [alert addAction:[UIAlertAction actionWithTitle:@"按已选分类安全清理"
                                                                  style:UIAlertActionStyleDestructive
                                                                handler:^(__unused UIAlertAction *action) {
                            DKCoolerGeckoRunClean(YES, ^(__unused unsigned long long freed, NSString *summary) {
                                DKSettingsReloadCurrentPage();
                                DKCoolerPresentAlert(vc, @"Gecko 清理完成", summary);
                            });
                        }]];
                    }
                    [vc presentViewController:alert animated:YES completion:nil];
                });
            }
        );
        return DKSettingsWithoutBackup(item);
    });
    DKSettingsRegister(DKKeyCoolerGeckoCleanNow, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeAction(
            DKKeyCoolerGeckoCleanNow,
            @"立即执行 Gecko 分类清理",
            DKCoolerGeckoLastSummary(),
            ^(AWESettingItemModel *row, UIViewController *presenter) {
                __weak AWESettingItemModel *weakRow = row;
                __weak UIViewController *weakPresenter = presenter;
                DKCoolerGeckoRunClean(YES, ^(__unused unsigned long long freed, NSString *summary) {
                    weakRow.detail = summary;
                    DKSettingsReloadCurrentPage();
                    DKCoolerPresentAlert(weakPresenter, @"Gecko 清理结果", summary);
                });
            }
        );
        return DKSettingsWithoutBackup(item);
    });
    DKSettingsRegister(DKKeyCoolerGeckoHistory, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeAction(
            DKKeyCoolerGeckoHistory,
            @"查看 Gecko 清理与重建记录",
            @"最近 10 次",
            ^(__unused AWESettingItemModel *row, UIViewController *presenter) {
                DKCoolerPresentAlert(presenter, @"Gecko 清理与重建记录", DKCoolerGeckoHistoryText());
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
                DKCoolerGeckoRefreshPreloadFlag();
                NSString *(^state)(BOOL,uint32_t) = ^NSString *(BOOL on,uint32_t count){
                    if (!on) return @"关闭";
                    return count ? [NSString stringWithFormat:@"已挂载 %u 个方法",count] : @"开启但未覆盖，透传";
                };
                NSString *summary = [NSString stringWithFormat:
                    @"版本：%@\n小程序：%@\nGecko：%@\nForest：%@\nM3 硬解过滤/单流兜底：%llu / %llu\nM3 预载裁剪/跳过：%llu / %llu\n最近保洁：%@\nALog /dev/null 拦截：%llu 次\nForest 预载拦截：%llu 次\n\n%@",
                    DK_VERSION,
                    state(DKPrefBool(DKKeyCoolerMiniPreload),DKMiniHookCount()),
                    state(DKPrefBool(DKKeyCoolerGeckoMgrEnabled) && DKPrefBool(DKKeyCoolerGeckoLimitPreload),DKCoolerGeckoPreloadHookedMethodCount()),
                    state(DKPrefBool(DKKeyCoolerFilterGeckoChannels),DKCoolerForestHookedMethodCount()),
                    (unsigned long long)DKCoolerM3BitrateFilteredCount(),
                    (unsigned long long)DKCoolerM3SingleStreamFallbackCount(),
                    (unsigned long long)DKCoolerM3PreloadTrimmedCount(),
                    (unsigned long long)DKCoolerM3PreloadSkippedCount(),
                    DKCoolerLastCleanSummary(),
                    (unsigned long long)DKCoolerALogSinkHitCount(),
                    (unsigned long long)DKCoolerForestBlockedHitCount(),
                    DKCoolerDiagnosticSummary()];
                UIViewController *vc = presenter;
                if (!vc) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"降温与减容 · 运行时命中"
                                                                                   message:summary
                                                                            preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"导出预载类探测"
                                                              style:UIAlertActionStyleDefault
                                                            handler:^(__unused UIAlertAction *act) {
                        __weak UIViewController *weakVC = vc;
                        DKCoolerExportPreloadProbeAsync(^(NSString *probeSummary) {
                            DKCoolerPresentAlert(weakVC, @"只读预载类探测", probeSummary);
                        });
                    }]];
                    [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                              style:UIAlertActionStyleCancel
                                                            handler:nil]];
                    [vc presentViewController:alert animated:YES completion:nil];
                });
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
