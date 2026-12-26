# 自定义扩展维护

本轮对照本地 upstream/main（280e207）。原版 DKKeys.h 只增加一次导入。DKExtensionKeys.h 保存分支新增键，沿用原有持久化名称。DKExtensionPages.h 在 DKBuildMain 内生成两页，DKExtensionRequires.h 在 requires 字典内追加依赖。保留主页面的 cooler、custom 两个入口。降温实现继续放在 src/Features/Cooler，避免搬动历史路径。

合并后运行 python .github/scripts/check-integration.py，再全量编译。检查原有全屏模式行、玻璃热路径优化和旧功能对上游文件的修改，不能整文件覆盖。新增交互逻辑通过独立 Logos 文件接入，必须调用原实现，避免替换原图标功能。

## 真机回归

- 关闭液态玻璃，依次试 12、36 pt 和默认。重新打开评论并拖动面板，再开玻璃复测。确认只裁顶部，不影响键盘和底部输入栏。
- 左侧栏两项做全关、只关小程序、只关常访问、同时关闭四种组合。检查天气、扫一扫、设置以及关闭开关后的恢复。过滤只针对 recently_apps_module 与 recently_users_module，不修改记录。
- 推荐视频和图文分别验证四种按钮。先只关数字，再隐藏整个按钮，切换视频、点赞和收藏状态，再恢复。确认其他入口、双击手势和自定义图标不受影响。分别测试仅隐藏评论、仅隐藏收藏、两者同时隐藏和整组移除。独立按钮行通过零高度 Auto Layout 约束收拢（不修改 `AWEBaseElementView.hidden`），仅隐藏数字不移动，混合行保留其他控件。合并时保留 `DKInteractionAppearanceApplyStack` 对 `DKExtApplyRightStack` 的单点接入。
