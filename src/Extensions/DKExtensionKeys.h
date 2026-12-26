#pragma once
static NSString *const DKKeyCoolerMiniPreload = @"DYKillerCoolerMiniPreload";
static NSString *const DKKeyCoolerMiniCache = @"DYKillerCoolerMiniCache";
static NSString *const DKKeyCommentTopRadius     = @"DYKillerCommentTopRadius";
static NSString *const DKKeyExtHideLikeButton = @"DYKillerExtHideLikeButton";
static NSString *const DKKeyExtHideLikeCount = @"DYKillerExtHideLikeCount";
static NSString *const DKKeyExtHideCommentButton = @"DYKillerExtHideCommentButton";
static NSString *const DKKeyExtHideCommentCount = @"DYKillerExtHideCommentCount";
static NSString *const DKKeyExtHideFavoriteButton = @"DYKillerExtHideFavoriteButton";
static NSString *const DKKeyExtHideFavoriteCount = @"DYKillerExtHideFavoriteCount";
static NSString *const DKKeyExtHideShareButton = @"DYKillerExtHideShareButton";
static NSString *const DKKeyExtHideShareCount = @"DYKillerExtHideShareCount";
static NSString *const DKKeyExtHideSidebarApps = @"DYKillerExtHideSidebarApps";
static NSString *const DKKeyExtHideSidebarUsers = @"DYKillerExtHideSidebarUsers";
#pragma mark - 功能组：降温与减容 (Cooler)

// M1：Pitaya 端侧 AI 推理与特征库熔断
static NSString *const DKKeyCoolerDisablePitaya        = @"DYKillerCoolerDisablePitaya";
// M2：本地日志（BDALog/Heimdallr/TTTracker）写盘静默
static NSString *const DKKeyCoolerSilenceLocalLogs     = @"DYKillerCoolerSilenceLocalLogs";
// M3：视频解码优先硬解（避开高发热 ByteVC2 软解，无备用流自动兜底）
static NSString *const DKKeyCoolerPreferHardwareDecode = @"DYKillerCoolerPreferHardwareDecode";
// M3：限制视频预加载队列深度开关与档位（0=1条 / 1=2条 / 2=0条）
static NSString *const DKKeyCoolerLimitPreload         = @"DYKillerCoolerLimitPreload";
static NSString *const DKKeyCoolerPreloadDepth         = @"DYKillerCoolerPreloadDepth";
// M4：Forest / BDXRL / Gecko 非核心资源后台预载拦截 + 团购/收银台后台预载独立开关
static NSString *const DKKeyCoolerFilterGeckoChannels  = @"DYKillerCoolerFilterGeckoChannels";
static NSString *const DKKeyCoolerFilterGrouponPreload = @"DYKillerCoolerFilterGrouponPreload";
// M5：EffectSDK 特效与算法模型下载拦截
static NSString *const DKKeyCoolerBlockEffectSDK       = @"DYKillerCoolerBlockEffectSDK";
// M6：分级沙盒缓存管理（分类开关 + 扫描预览 + 手动/定期清理 + 清理记录；停止触碰 TTNet/MMKV/BDX/Gecko）
static NSString *const DKKeyCoolerCleanLogsTemp        = @"DYKillerCoolerCleanLogsTemp";
static NSString *const DKKeyCoolerCleanMediaCap        = @"DYKillerCoolerCleanMediaCap";
static NSString *const DKKeyCoolerCleanDeepAssets      = @"DYKillerCoolerCleanDeepAssets";
static NSString *const DKKeyCoolerAutoCleanStorage     = @"DYKillerCoolerAutoCleanStorage";
static NSString *const DKKeyCoolerScanCache            = @"DYKillerCoolerScanCache";
static NSString *const DKKeyCoolerCleanNow             = @"DYKillerCoolerCleanNow";
static NSString *const DKKeyCoolerCleanHistory         = @"DYKillerCoolerCleanHistory";
// M6-Gecko：独立 Gecko 动态资源管理（默认关闭、持久化，独立于常规 M6 保洁）
static NSString *const DKKeyCoolerGeckoMgrEnabled      = @"DYKillerCoolerGeckoMgrEnabled";
static NSString *const DKKeyCoolerGeckoCleanLive       = @"DYKillerCoolerGeckoCleanLive";
static NSString *const DKKeyCoolerGeckoCleanMall       = @"DYKillerCoolerGeckoCleanMall";
static NSString *const DKKeyCoolerGeckoCleanExpired    = @"DYKillerCoolerGeckoCleanExpired";
static NSString *const DKKeyCoolerGeckoLimitPreload    = @"DYKillerCoolerGeckoLimitPreload";
static NSString *const DKKeyCoolerGeckoAutoManage      = @"DYKillerCoolerGeckoAutoManage";
static NSString *const DKKeyCoolerGeckoThresholdMB     = @"DYKillerCoolerGeckoThresholdMB";
static NSString *const DKKeyCoolerGeckoScan            = @"DYKillerCoolerGeckoScan";
static NSString *const DKKeyCoolerGeckoCleanNow        = @"DYKillerCoolerGeckoCleanNow";
static NSString *const DKKeyCoolerGeckoHistory         = @"DYKillerCoolerGeckoHistory";
static NSString *const DKKeyCoolerRuntimeStatus        = @"DYKillerCoolerRuntimeStatus";
// M7：轻量级进程内性能采样（默认关闭、不持久化、退出进程自动关闭）与导出动作
static NSString *const DKKeyCoolerPerfProfiler         = @"DYKillerCoolerPerfProfiler";
static NSString *const DKKeyCoolerPerfExport           = @"DYKillerCoolerPerfExport";

// 全屏模式：0 关闭 / 1 满屏填充 (画面无黑边) / 2 原比例无损 (画面零裁切)
static NSString *const DKKeyVideoFullscreenMode = @"DYKillerVideoFullscreenMode";
// 隐藏视频播放进度条但保留拖动热区；未写入时默认开启。
static NSString *const DKKeyHideVideoProgress = @"DYKillerHideVideoProgress";
// 0 关闭 / 1 轻 / 2 标准 / 3 强。
static NSString *const DKKeyVideoCaptionContrast = @"DYKillerVideoCaptionContrast";
// 开启 Metal GPU 画面边缘锐化（提升低分辨率/压缩视频清晰度）
static NSString *const DKKeyMetalSharpeningEnabled = @"DYKillerMetalSharpeningEnabled";
// 开启 Metal Vibrant 画面色彩对比度与饱和度调谐
static NSString *const DKKeyMetalVibrantColorEnabled = @"DYKillerMetalVibrantColorEnabled";
// 开启非侵入式流体手势（双指捏合切清屏 / 双指轻击切倍速，0 悬浮图标）
static NSString *const DKKeyFluidGesturesEnabled = @"DYKillerFluidGesturesEnabled";
// 开启 iOS 原生 AVPlayer 硬件解码引擎（实验性：极低功耗与内存，原生锁屏/画中画融合）
static NSString *const DKKeyForceNativeAVPlayer = @"DYKillerForceNativeAVPlayer";
// 极简控件模式：隐去播放界面冗余挂件与无用浮层，提升视觉清爽度与渲染性能。
static NSString *const DKKeyZenFeedUIEnabled = @"DYKillerZenFeedUIEnabled";
// 清屏与放大模式保留视频进度条：捏合切清屏时保留底部完整/可拖拽进度条。
static NSString *const DKKeyKeepProgressInCleanMode = @"DYKillerKeepProgressInCleanMode";
// 0 默认 / 1 12pt / 2 20pt / 3 28pt / 4 36pt。

// 按底栏每个按钮下方内容的明暗分别切换模板标题颜色。
static NSString *const DKKeyGlassTabBarAutoTint = @"DYKillerGlassTabBarAutoTint";
// 底部交互与进度条抬升高度（0 关闭 / 1 抬升 4pt / 2 抬升 8pt / 3 抬升 12pt / 4 抬升 16pt）
static NSString *const DKKeyInteractionBottomLiftOffset = @"DYKillerInteractionBottomLiftOffset";
// 完全隐藏主底栏及其悬浮玻璃效果
static NSString *const DKKeyHideBottomBar    = @"DYKillerHideBottomBar";
static NSString *const DKKeyHideFollowButton     = @"DYKillerHideFollowButton";
static NSString *const DKKeyHideMusicInfo        = @"DYKillerHideMusicInfo";
// 只隐藏右下角音乐按钮上的“拍同款/听抖音”等引导文字，保留按钮本体。
static NSString *const DKKeyHideMusicButtonText  = @"DYKillerHideMusicButtonText";
static NSString *const DKKeyHideNearbyCapsule = @"DYKillerHideNearbyCapsule";
static NSString *const DKKeyHideFollowingCapsule = @"DYKillerHideFollowingCapsule";
// 清除视频底部 40pt 合集条背景，保留内容与点击。
static NSString *const DKKeyTransparentMixBar    = @"DYKillerTransparentMixBar";
// 隐藏个人主页顶部的“新访客”提示卡片与入口
static NSString *const DKKeyProfileHideVisitorGuide = @"DYKillerHideProfileVisitorGuide";

#pragma mark - 功能组：可读性

// 可读性增强目标：0 仅视频描述文案 / 1 仅作者用户名 / 2 全量增强（视频文案 + 作者用户名）
static NSString *const DKKeyReadabilityTarget = @"DYKillerReadabilityTarget";

#pragma mark - 功能组：搜索

// 在搜索中间页创建前移除猜你喜欢/热榜 Tab，阻止对应 Lynx 榜单资源加载。
static NSString *const DKKeyHideSearchTrendingBoard = @"DYKillerHideSearchTrendingBoard";
// 搜索中间页隐藏“猜你想搜”推荐词区域，保留历史搜索与热榜。
static NSString *const DKKeyHideSearchRecommend = @"DYKillerHideSearchRecommend";

#pragma mark - 功能组：净化与网络拦截

// 拦截广告推送、监控埋点、活动挂件及垃圾资源联网请求。
static NSString *const DKKeyBlockJunkResources = @"DYKillerBlockJunkResources";
// 屏蔽主页与全屏营销活动浮窗/悬浮球挂件（如春节/中秋/红包雨/任务挂件）。
static NSString *const DKKeyBlockHomePagePendants = @"DYKillerBlockHomePagePendants";
// 屏蔽电商带货与广告营销（带货黄色小黄车/商品卡片/广告落地页/Tetris组件）。
static NSString *const DKKeyBlockEcommerceMarketing = @"DYKillerBlockEcommerceMarketing";
// 拦截冗余 Lynx 动态前端卡片（阻止后台下发加载非核心 Lynx 浮层与模板）。
static NSString *const DKKeyBlockLynxComponents = @"DYKillerBlockLynxComponents";
// 屏蔽视频挂件与拍同款贴纸（隐藏 Feed 营销卡片、投票与互动贴纸，保留文案与操作栏）。
static NSString *const DKKeyHideFeedStickersAndWidgets = @"DYKillerHideFeedStickersAndWidgets";
// 拦截营销挂件、短剧水印、电商与活动浮层图层（不影响正常视频预加载）。
static NSString *const DKKeyBlockMarketingLayers = @"DYKillerBlockMarketingLayers";
// Metal 渲染管道极简优化：剥离渲染层冗余渐变遮罩，提升 GPU 帧合成效率与滑动流畅度。
static NSString *const DKKeyOptimizeRenderPipeline = @"DYKillerOptimizeRenderPipeline";

#pragma mark - 功能组：画中画与灵动岛

// 灵动岛媒体直达与后台唤醒：在后台或锁屏时激活系统灵动岛媒体波形，点击直达抖音前台
static NSString *const DKKeyMediaIslandEnabled = @"DYKillerMediaIslandEnabled";
// 画中画悬浮直达秒开：退后台时开启系统画中画小窗，点击画中画恢复按钮 100% 绝对无条件秒开切回抖音
static NSString *const DKKeyPiPQuickLaunchEnabled = @"DYKillerPiPQuickLaunchEnabled";

#pragma mark - 功能组：新特性与实验性功能 (Experimental)

// [实验性] ProMotion 120Hz 极速触控响应：优化手势时钟优先级，消除滑动短视频与列表的手势抖动与延迟
static NSString *const DKKeyProMotionFluidScrollEnabled = @"DYKillerProMotionFluidScrollEnabled";
// [实验性] 智能后台冻结与内存防杀 (Anti-Jetsam)：退后台深度压缩 Lynx 与网络缓存，杜绝系统杀后台，实现前台秒开
static NSString *const DKKeyBackgroundAntiJetsamEnabled = @"DYKillerBackgroundAntiJetsamEnabled";
// [实验性] 非全屏视频与图文自定义背景：0 默认 / 1 优雅深灰(#191919) / 2 视频主色自适应
static NSString *const DKKeyCustomBackdropColorStyle = @"DYKillerCustomBackdropColorStyle";
// [实验性] 同城/团购推荐文案与 DYYY 样式统一：自动统一 POI 推荐卡片及评价文案的排版与颜色
static NSString *const DKKeyPOICommentStyleUnified = @"DYKillerPOICommentStyleUnified";

static NSString *const DKKeyNetworkLoggerEnabled  = @"DYKillerNetworkLoggerEnabled";
