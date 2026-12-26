#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 在右侧互动栈布局时统一同步单个互动按钮与数字的显隐及零高度收拢（不修改 AWEBaseElementView.hidden）。
void DKExtApplyRightStack(UIStackView *stack, NSArray<UIView *> *buttons);

#ifdef __cplusplus
}
#endif
