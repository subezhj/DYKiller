# DYKiller

## 版本说明

- [reference/custom-beta153-20261019](https://github.com/subezhj/DYKiller/tree/reference/custom-beta153-20261019)：保留原版本 [`aff2417`](https://github.com/subezhj/DYKiller/commit/aff2417666c3f1e106f3c0eba2609bd688aa8771)，是**尚未合并上游更新的自定义版本**，用于参考和对照。
- [codex/integrate-upstream-0.6.3](https://github.com/subezhj/DYKiller/tree/codex/integrate-upstream-0.6.3)：整合上游 0.6.3 并保留自定义功能的历史分支，版本号为 `0.6.3-custom1`。
- [integrate-upstream-0.7.4](https://github.com/subezhj/DYKiller/tree/integrate-upstream-0.7.4)：基于 `codex/integrate-upstream-0.6.3` 继续整合上游 `0.7.4` 并保留自定义功能的分支，版本号为 `0.7.4-custom1`。
- `0.7.7-custom18` 基于抖音 41.6.0 只读探测实证补齐 M3（`AFDFeedPreloader`/`AWEInteractionPreloadManager`/`AWEMediumVideoPreloadManager`/`AWESearchVideoPreloadManager`/搜索广告预载）、M4（`BDXForestKitManager` 端侧 AI 与纯广告 Lynx/Gecko/开屏预载）、M6（商城 Gecko 频道过滤与 `IESLiveMultiRoomPreloadManager` 原生降级）与小程序静默预载（`BDPIdlePreloadManager`/`BDPPreloadAfterLaunchService`/`BDPPreloadUtils`/小游戏 WebView）真实入口；全部热路径零日志、零回调吞噬，严格放行团购/POI/订单/支付/IM/主动打开小程序。
- `0.7.7-custom17` 优化评论区与搜索页热路径（`DKCommentBottomBar`/`DKCommentGlass`/`DKCommentHeaderClean`/`DKSearchTrendingBlocker`/`DKSearchFooterHooks`/`DKSearchCleanHooks` 全量接入 `DKDefaultsEpoch` 纪元缓存与未修改态快退，彻底消除 `CachalotCommonCollectionViewCell` 全关态 BFS 扫树以及全 App `LynxUI`/`AWEBaseSettings`/`IESSegmentedControl` 额外开销）；M7 剔除前后台切换恢复帧；降温诊断页新增手动按需「导出预载类探测」（只读零 Hook，输出 `Documents/DYKillerPerf/preload_probe_4160.txt`）。
- `0.7.7-custom16` 完成播放页专项优化（视频全屏/页面修饰/实验功能/自定义图标/长按复制/相关栏背景全量接入 `DKDefaultsEpoch` 纪元缓存与类指针缓存，消除关闭态与布局期重复遍历及 `NSUserDefaults`/`NSStringFromClass` 热开销）；M7 升级至 `1.3`，新增仅开启态生效的 `CADisplayLink` 短卡顿（>20ms/>50ms）与 `AWEElementStackView` 布局耗时统计及 M3 命中计数，关闭态保持零开销。
- `0.7.7-custom15` 彻底解耦单个互动按钮隐藏与 `AWEBaseElementView.hidden`，改为单属主零高度 Auto Layout 约束收拢（保留 `elementClassName` 识别与宿主显隐意图，根治连刷图标重叠）；修复 M3 `preloadAwemeModels:fromIndex:` 盲截与单流 ByteVC2 引擎兜底冲突；播放页右侧/左侧栈合并单轮遍历并接入 `DKDefaultsEpoch` 纪元缓存与零分配图标规则。
- `0.7.7-custom14` 复核视频切换后的按钮显隐。出现跨行重叠时该栈回退到原生间距。
- `0.7.7-custom13` 补充收藏按钮识别，隐藏单个互动按钮时收起对应独立行。
- `0.7.7-custom12` 新增独立小程序后台预载和缓存选项，收窄预下载范围，校准 M7。`0.7.7-custom11` 基于上游 `0.7.7`。评论区顶部圆角可独立使用。自定义功能新增左侧栏两项、视频互动按钮四项及计数四项，均默认关闭。扩展设置集中在 `src/Extensions`。

> DY测试版本 41.6.0


## 现有功能

- 悬浮玻璃底栏-BETA（仅 iOS 26+）
- 评论区液态玻璃-BETA（仅 iOS 26+）
- 分享面板液态玻璃-BETA（仅 iOS 26+）
- 应用内通知液态玻璃-BETA（仅 iOS 26+）
- 悬浮底栏新增音频可视化效果（仅 iOS 26+，依赖悬浮玻璃底栏）
- 视频全屏
- 移除评论区底栏
- 评论区图片清理底栏
- 作品详情页底栏移除
- 移除关注按钮
- 移除音乐信息栏
- 个人主页清理
- 调试工具

## 项目架构

> 详细的技术设计与 Douyin 页面分区分析文档，请参阅 [DOCS/FULLSCREEN_LAYOUT.md](DOCS/FULLSCREEN_LAYOUT.md)。

```text
DYKiller/             
├── DYKiller.plist             
├── Makefile                   
├── control                    
└── src/
    ├── Debug/                 # 调试入口、运行时信息采集与导出
    ├── FLEX/                  # 调试导出所需的压缩与类信息辅助工具
    ├── Features/              # 独立功能实现
    │   ├── ChatVideo/         # 作品详情页底栏功能
    │   ├── Comment/           # 评论面板相关功能
    │   ├── Feed/              # 视频流
    │   ├── Interaction/       # 页面交互相关功能
    │   ├── Profile/           # 个人主页相关功能
    │   ├── Notification/      # 应用内通知
    │   ├── Share/             # 分享面板
    │   ├── TabBar/            # 底栏功能
    │   └── VideoFullscreen/   # 视频几何拦截、视频表撑高与视频页修饰
    ├── Headers/               # 抖音私有类前向声明与必要接口声明
    ├── Settings/              # 抖音设置入口注入与功能开关注册框架
    └── Shared/                # 共享开关、版本宏与无状态工具函数
```


## 致谢

### 作者

- @huami1314
- @pxx917144686
- @Wtrwx
- @嘉嘉
- @VexCove

### 参考项目

- [github.com/Wtrwx/DYYY](https://github.com/Wtrwx/DYYY)
- [github.com/huami1314/DYYY](https://github.com/huami1314/DYYY)
- [github.com/VexCove/DYYY](https://github.com/VexCove/DYYY)
- pxx917144686 的 DYYY++ 项目
- pxx917144686 的 FLEX++ 项目
- DY图层
- DY优化

## 免责声明

本项目仅供学习、研究与测试使用，严禁用于任何商业用途或违法活动。使用者应自行遵守所在地法律法规及相关平台规则，并自行承担因使用、修改或分发本项目所产生的一切风险与责任，包括但不限于账户异常、数据丢失、设备损坏及其他直接或间接损失。项目作者及贡献者不对上述后果承担任何责任。下载或使用本项目即表示您已阅读并同意本声明。

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。

Copyright (c) 2026 Hierarch


> 发布频道 https://t.me/DYKiller


感谢赞助：[赞助入口](https://github.com/HierarchThurs/DYKiller/wiki/donate)
