# DYKiller

## 版本说明

- [reference/custom-beta153-20261019](https://github.com/subezhj/DYKiller/tree/reference/custom-beta153-20261019)：保留原版本 [`aff2417`](https://github.com/subezhj/DYKiller/commit/aff2417666c3f1e106f3c0eba2609bd688aa8771)，是**尚未合并上游更新的自定义版本**，用于参考和对照。
- [codex/integrate-upstream-0.6.3](https://github.com/subezhj/DYKiller/tree/codex/integrate-upstream-0.6.3)：整合上游 0.6.3 并保留自定义功能的历史分支，版本号为 `0.6.3-custom1`。
- [integrate-upstream-0.7.4](https://github.com/subezhj/DYKiller/tree/integrate-upstream-0.7.4)：基于 `codex/integrate-upstream-0.6.3` 继续整合上游 `0.7.4` 并保留自定义功能的分支，版本号为 `0.7.4-custom1`。
- 当前分支已合入上游 `0.7.7`（版本号 `0.7.7-custom4`），并新增「降温与减容」独立模块（含 `BDALog` `/dev/null` 写盘静默、`Heimdallr` 子 SDK `1792` 抑制、`Forest`/`BDXRL`/`IESGurd` 后台预载拦截、团购预载独立开关与 `BDXBridgeStorage.plist` 精准删 Key）。编译结果请查看 [GitHub Actions](https://github.com/subezhj/DYKiller/actions/workflows/build.yml)，运行效果仍需真机验证。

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
