// DKVideoFullscreen.h — 视频全屏与评论态冻结的共享接口。

#ifndef DKVideoFullscreen_h
#define DKVideoFullscreen_h

#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 视频全屏模式：0 关闭 / 1 满屏填充 (画面无黑边) / 2 原比例无损 (画面零裁切)
NSInteger DKVideoFullscreenModeValue(void);

/// 视频全屏总开关。首页、朋友页、好友聊天页、搜索页、其他用户作品页共用。
BOOL DKVideoFullscreenOn(void);

/// DYYY 已加载且其全屏开关开启时返回 YES；视频 frame/HUD 几何由 DYYY 单独负责。
BOOL DKVideoGeometryOwnedByDYYY(void);
/// 视频全屏几何由 DYKiller 负责；DYYY 已接管时为 NO。
BOOL DKVideoGeometryOn(void);
/// 搜索结果详情页不由 DYKiller 视频全屏接管，避免与宿主/DYYY布局互相争抢。
BOOL DKIsSearchDetailView(UIView *view);

/// 评论区几何冻结开关（评论区液态玻璃开启时生效）。
BOOL DKCommentFreezeOn(void);

/// 视频容器当前应有的目标 frame；未生效或条件不足时返回 CGRectNull。
CGRect DKVideoContainerTargetFrame(UIView *view);

/// 按 @3x 容差比较两个矩形是否一致。
BOOL DKRectsClose(CGRect lhs, CGRect rhs);

/// 视频容器重钉命中统计（willDisplay / 布局兜底）。
NSString *DKVideoContainerPinStats(void);

/// 非原点位移写入拦截计数（评论区缩放平移）。
NSString *DKVideoContainerMoveStats(void);

/// 评论内嵌画中画闸门拦截计数（实现在 Comment/DKCommentFullBackdrop.xm）。
NSString *DKCommentPiPGateStats(void);

/// 全屏评论容器是否在屏（实现在 Comment/DKCommentFullBackdrop.xm）。
BOOL DKCommentFullPanelOnScreen(void);

/// 全屏评论区播完补播统计（实现在 Comment/DKCommentFullBackdrop.xm）。
NSString *DKCommentLoopResumeStats(void);

/// 全屏评论进出时同步已接管弹幕层可见性（实现在 Comment/DKCommentDanmaku.xm）。
void DKCommentDanmakuSyncForFullPanel(void);

/// 弹幕接管命中数与当前可见性统计。
NSString *DKCommentDanmakuStats(void);

/// 图文背景渐变末色（传入 RichContentContainerViewController），取不到返回 nil。
UIColor *DKRichBackdropColor(UIViewController *container);

/// 图文可见 Cell 贴底压暗层状态统计。
NSString *DKRichBottomGradientStats(UIView *collectionView);

/// 同步可见图文居中位置，返回需向外层 Cell 溢出的内容视图。
NSArray<UIView *> *DKRichContentCenterCollection(UICollectionView *collection);

/// 图文居中写入转换与接管计数。
NSString *DKRichContentCenterStats(void);

/// 直播预览 4 层容器 HUD 抬升状态统计。
NSString *DKLiveChromeStats(UIView *container);

/// 直播预览 HUD 抬升运行与接管计数。
NSString *DKLiveChromeLiftStats(void);

/// 已撑高视频表内的 HUD 钉位（限高为表原高）；不在作用域内返回 CGRectNull。
CGRect DKFeedHUDAdjustFrame(UIView *view, CGRect frame);

/// 同步评论态 HUD 顶部黑遮罩显隐。
void DKHUDStatusBarCoverSync(UIViewController *interaction);

/// 评论态顶部黑遮罩目标高度（窗口安全区高）。
CGFloat DKHUDStatusBarCoverHeight(UIView *hudView);

/// 视频全屏开关切换时刷新进度条底边背景。
void DKProgressUnderlineRefresh(void);

/// 清屏进度容器布局后同步原生底衬的背景颜色。
void DKProgressUnderlineLayoutPureContainer(UIView *container);

/// 注册全屏开关关闭时的立即还原回调。
void DKVideoFullscreenRegisterRestore(void (*restore)(void));

#ifdef __cplusplus
}
#endif

#endif /* DKVideoFullscreen_h */
