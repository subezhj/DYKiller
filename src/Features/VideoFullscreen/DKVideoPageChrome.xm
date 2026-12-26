// DKVideoPageChrome.xm — 视频页、图文页与直播预览的页面修饰：背景延伸、遮罩、压暗拉伸、缩放抑制与 HUD 抬升。

#import "DouyinHeaders.h"
#import "DKVideoFullscreen.h"
#import "DKVideoFeedTable.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>

// 覆盖 @3x 像素对齐与亚像素漂移的容差。
static const CGFloat kDKSignatureTolerance = 0.5;

typedef struct {
    NSInteger customBackdrop;
    NSInteger readabilityTarget;
    NSInteger captionContrast;
    CGFloat bottomLiftOffset;
    BOOL forceNativeAVPlayer;
    BOOL optimizeRenderPipeline;
    BOOL zenFeedUI;
    BOOL metalSharpening;
    BOOL metalVibrant;
} DKChromePrefs;

static DKChromePrefs DKChromeCurrentPrefs(void) {
    static uint32_t sEpoch = UINT32_MAX;
    static DKChromePrefs sPrefs;
    uint32_t epoch = DKDefaultsEpoch();
    if (epoch != sEpoch) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        sPrefs.customBackdrop = [defaults integerForKey:DKKeyCustomBackdropColorStyle];
        NSNumber *targetNum = [defaults objectForKey:DKKeyReadabilityTarget];
        sPrefs.readabilityTarget = MAX(0, MIN(targetNum ? targetNum.integerValue : 2, 2));
        NSNumber *contrastNum = [defaults objectForKey:DKKeyVideoCaptionContrast];
        sPrefs.captionContrast = MAX(0, MIN(contrastNum ? contrastNum.integerValue : 2, 3));
        NSNumber *liftNum = [defaults objectForKey:DKKeyInteractionBottomLiftOffset];
        NSInteger liftIdx = liftNum ? liftNum.integerValue : 2;
        sPrefs.bottomLiftOffset = (liftIdx >= 1 && liftIdx <= 4) ? (CGFloat)(liftIdx * 4) : 0.0;
        sPrefs.forceNativeAVPlayer = DKPrefBool(DKKeyForceNativeAVPlayer);
        sPrefs.optimizeRenderPipeline = DKPrefBool(DKKeyOptimizeRenderPipeline);
        sPrefs.zenFeedUI = DKPrefBool(DKKeyZenFeedUIEnabled);
        sPrefs.metalSharpening = DKPrefBool(DKKeyMetalSharpeningEnabled);
        sPrefs.metalVibrant = DKPrefBool(DKKeyMetalVibrantColorEnabled);
        sEpoch = epoch;
    }
    return sPrefs;
}

static Class DKChromeGradientClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"AWEGradientView"); });
    return cls;
}

static Class DKChromePauseIconClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"AWEAwemePlayVideoPauseIcon"); });
    return cls;
}

static Class DKChromeWatermarkClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"AWEAwemePlayletWaterMarkView"); });
    return cls;
}

static Class DKMergeClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = NSClassFromString(@"AWEDPlayerViewController_Merge");
    });
    return cls;
}

#pragma mark - 全屏目标判定

static AWEDPlayerViewController_Merge *DKMergeForView(UIView *view) {
    Class mergeCls = DKMergeClass();
    if (!mergeCls) return nil;

    UIResponder *responder = view.nextResponder;
    for (NSUInteger i = 0; responder && i < 40; i++) {
        if ([responder isKindOfClass:mergeCls]) {
            return (AWEDPlayerViewController_Merge *)responder;
        }
        responder = responder.nextResponder;
    }
    return nil;
}

// 仅容器目标高度超出父视图时拉伸底部渐变（已撑高视频表的页面原生即满高）。
static BOOL DKMergeIsStretchedTarget(AWEDPlayerViewController_Merge *merge) {
    if (!merge || !merge.isViewLoaded) return NO;

    UIView *view = merge.view;
    CGRect target = DKVideoContainerTargetFrame(view);
    if (CGRectIsNull(target) || !view.superview) return NO;
    return CGRectGetHeight(target)
        > CGRectGetHeight(view.superview.bounds) + kDKSignatureTolerance;
}

#pragma mark - 视频容器重钉

// willDisplay 补正先写 frame 后绑 model 的复用滞后；viewDidLayoutSubviews 补正入 Cell 前
// 被放行的写入。补正后 frame 与目标一致，下一轮不再写回，不成布局环。
static NSUInteger gPinWillDisplay = 0;
static NSUInteger gPinLayout = 0;

NSString *DKVideoContainerPinStats(void) {
    return [NSString stringWithFormat:@"willDisplay 重钉=%lu  布局后兜底=%lu",
            (unsigned long)gPinWillDisplay, (unsigned long)gPinLayout];
}

static BOOL DKPinMergeToTarget(UIViewController *merge) {
    UIView *view = merge.viewIfLoaded;
    if (!view) return NO;

    CGRect target = DKVideoContainerTargetFrame(view);
    if (CGRectIsNull(target) || DKRectsClose(view.frame, target)) return NO;

    view.frame = target;
    return YES;
}

%hook AWEDPlayerViewController_Merge

- (void)willDisplay {
    %orig;
    if (DKPinMergeToTarget(self)) gPinWillDisplay++;
}

- (void)viewDidLayoutSubviews {
    %orig;
    if (DKPinMergeToTarget(self)) gPinLayout++;
    if (DKVideoFullscreenOn()) {
        UIView *contentView = [self respondsToSelector:@selector(contentView)] ? (UIView *)[self performSelector:@selector(contentView)] : self.viewIfLoaded;
        if (contentView && contentView.superview) {
            CGFloat parentHeight = contentView.superview.frame.size.height;
            if (parentHeight > 0 && fabs(contentView.frame.size.height - parentHeight) > 0.5) {
                CGRect frame = contentView.frame;
                frame.size.height = parentHeight;
                contentView.frame = frame;
            }
        }
    }
}

// 视频全屏或评论冻结开启时拦截评论区缩窗。
- (void)videoDidShrink {
    if (!DKVideoFullscreenOn() && !DKCommentFreezeOn()) {
        %orig;
        return;
    }

    UIView *gradient = self.gradientBackgroundView;
    if (gradient && gradient.alpha < 1.0) {
        gradient.alpha = 1.0;
    }
}

%end

#pragma mark - 背景延伸至底栏

static char kDKBackdropAppliedKey;    // 挂内容控制器：是否接管过
static char kDKCellBackdropKey;       // 挂承载视图：原背景色

// 从内容根向上取首个高度超出其底边的祖先作为背景延伸承载层。
static UIView *DKBackdropCanvas(UIView *anchor) {
    UIView *contentView = DKCellContentView(anchor);
    if (!contentView) return nil;

    for (UIView *ancestor = anchor.superview; ancestor; ancestor = ancestor.superview) {
        CGRect rect = [anchor convertRect:anchor.bounds toView:ancestor];
        if (CGRectGetHeight(ancestor.bounds)
            > CGRectGetMaxY(rect) + kDKSignatureTolerance) {
            return ancestor;
        }
        if (ancestor == contentView) break;
    }
    return nil;
}

// 按关联标记沿祖先链回收背景色，不假设固定承载层。
static void DKRestoreBackdrop(UIView *anchor, UIView *except) {
    UIView *ancestor = anchor.superview;
    for (NSUInteger i = 0; ancestor && i < 12; i++, ancestor = ancestor.superview) {
        if (ancestor == except) continue;

        id baseline = objc_getAssociatedObject(ancestor, &kDKCellBackdropKey);
        if (!baseline) continue;

        ancestor.backgroundColor =
            baseline == [NSNull null] ? nil : (UIColor *)baseline;
        objc_setAssociatedObject(
            ancestor,
            &kDKCellBackdropKey,
            nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC
        );
    }
}

// 将 playerBackgroundView 背景色延伸至下方外露祖先；color 为 nil 时还原。
static void DKSyncBackdrop(id owner, UIView *anchor, UIColor *color) {
    BOOL applied = objc_getAssociatedObject(owner, &kDKBackdropAppliedKey) != nil;
    NSInteger customStyle = DKChromeCurrentPrefs().customBackdrop;
    if (!anchor || (!color && !applied && customStyle <= 0)) return;

    UIView *canvas = ((color && (DKVideoFullscreenOn() || customStyle > 0))) ? DKBackdropCanvas(anchor) : nil;

    DKRestoreBackdrop(anchor, canvas);
    if (!canvas) {
        objc_setAssociatedObject(owner, &kDKBackdropAppliedKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }

    if (!objc_getAssociatedObject(canvas, &kDKCellBackdropKey)) {
        objc_setAssociatedObject(canvas, &kDKCellBackdropKey,
                                 canvas.backgroundColor ?: (id)[NSNull null],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (![canvas.backgroundColor isEqual:color]) {
        canvas.backgroundColor = color;
    }
    objc_setAssociatedObject(owner, &kDKBackdropAppliedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static BOOL DKIsDarkOrBlackColor(UIColor *color) {
    if (!color) return YES;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) return YES;
    if (a < 0.1) return YES;
    CGFloat luma = 0.299 * r + 0.587 * g + 0.114 * b;
    return luma < 0.18;
}

static UIColor *DKExtractDominantColorFromImage(UIImage *image) {
    if (!image || !image.CGImage) return nil;
    CGImageRef cgImage = image.CGImage;
    size_t width = CGImageGetWidth(cgImage);
    size_t height = CGImageGetHeight(cgImage);
    if (width == 0 || height == 0) return nil;

    uint32_t pixels[8 * 8] = {0};
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, 8, 8, 8, 8 * 4, colorSpace, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colorSpace);
    if (!context) return nil;

    CGContextDrawImage(context, CGRectMake(0, 0, 8, 8), cgImage);
    CGContextRelease(context);

    uint64_t sumR = 0, sumG = 0, sumB = 0, count = 0;
    for (int i = 0; i < 64; i++) {
        uint32_t p = pixels[i];
        uint8_t r = (p >> 24) & 0xFF;
        uint8_t g = (p >> 16) & 0xFF;
        uint8_t b = (p >> 8) & 0xFF;
        uint8_t a = p & 0xFF;
        if (a > 30) {
            sumR += r;
            sumG += g;
            sumB += b;
            count++;
        }
    }
    if (count == 0) return nil;

    CGFloat r = (CGFloat)(sumR / count) / 255.0;
    CGFloat g = (CGFloat)(sumG / count) / 255.0;
    CGFloat b = (CGFloat)(sumB / count) / 255.0;

    // 抖音官方质感深色调自适应算法：
    UIColor *rawColor = [UIColor colorWithRed:r green:g blue:b alpha:1.0];
    CGFloat hue = 0, sat = 0, bri = 0, alp = 0;
    if ([rawColor getHue:&hue saturation:&sat brightness:&bri alpha:&alp]) {
        CGFloat clampedSat = MAX(0.20, MIN(sat * 0.75, 0.45)); // 保持适中饱和度，让自适应色彩鲜活可辨
        CGFloat clampedBri = 0.14 + 0.08 * MIN(bri, 1.0);      // 亮度维持在 14%~22% 的高级深色调区间
        return [UIColor colorWithHue:hue saturation:clampedSat brightness:clampedBri alpha:1.0];
    }

    CGFloat baseGrey = 35.0 / 255.0;
    return [UIColor colorWithRed:baseGrey green:baseGrey blue:baseGrey alpha:1.0];
}

static UIColor *DKExtractFallbackColorFromController(AWEPlayVideoViewController *controller) {
    if (!controller) return nil;
    UIImage *image = nil;
    if ([controller respondsToSelector:@selector(coverImageView)]) {
        UIImageView *iv = (UIImageView *)[controller performSelector:@selector(coverImageView)];
        if (iv && [iv isKindOfClass:[UIImageView class]] && iv.image) image = iv.image;
    }
    if (!image && [controller respondsToSelector:@selector(firstFrameImageView)]) {
        UIImageView *iv = (UIImageView *)[controller performSelector:@selector(firstFrameImageView)];
        if (iv && [iv isKindOfClass:[UIImageView class]] && iv.image) image = iv.image;
    }
    if (!image) {
        UIView *view = controller.viewIfLoaded;
        if (view) {
            for (UIView *sub in view.subviews) {
                if ([sub isKindOfClass:[UIImageView class]]) {
                    UIImage *img = ((UIImageView *)sub).image;
                    if (img && img.size.width > 50 && img.size.height > 50) {
                        image = img;
                        break;
                    }
                }
            }
        }
    }

    UIColor *extracted = DKExtractDominantColorFromImage(image);
    if (extracted && !DKIsDarkOrBlackColor(extracted)) {
        return extracted;
    }
    return [UIColor colorWithRed:25.0/255.0 green:25.0/255.0 blue:25.0/255.0 alpha:1.0];
}

// 优先取显示容器持有的背景层，仅跟随已挂载且可见的背景；自定义深灰/主色自适应时按档位补齐。
static UIColor *DKPlayerBackdropColor(AWEPlayVideoViewController *controller) {
    NSInteger customStyle = DKChromeCurrentPrefs().customBackdrop;
    if (customStyle == 1) {
        return [UIColor colorWithRed:25.0/255.0 green:25.0/255.0 blue:25.0/255.0 alpha:1.0];
    }

    UIView *backdrop = [controller respondsToSelector:@selector(getPlayerBackgroundView)]
        ? [controller getPlayerBackgroundView] : controller.playerBackgroundView;
    UIColor *color = (backdrop.superview && !backdrop.hidden) ? backdrop.backgroundColor : nil;

    // 如果开启了「主色自适应」或全屏模式 2
    if (customStyle == 2 || DKVideoFullscreenModeValue() == 2) {
        if (!color || DKIsDarkOrBlackColor(color)) {
            UIColor *fallback = DKExtractFallbackColorFromController(controller);
            if (fallback) {
                color = fallback;
                if (backdrop) backdrop.backgroundColor = fallback;
            }
        }
    }
    return color;
}

static Class DKRichContentContainerClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = NSClassFromString(@"RichContentContainerViewController");
    });
    return cls;
}

// 图文 cell 嵌套的隐藏播放器与图文共用祖先链，跳过以防覆写图文背景。
static BOOL DKIsUnderRichContent(UIViewController *controller) {
    Class richCls = DKRichContentContainerClass();
    if (!richCls) return NO;
    for (NSUInteger i = 0; controller && i < 12; i++) {
        if ([controller isKindOfClass:richCls]) return YES;
        controller = controller.parentViewController;
    }
    return NO;
}

static void DKApplyMode2AspectFit(UIView *playerView) {
    if (!playerView) return;
    if (playerView.contentMode != UIViewContentModeScaleAspectFit) {
        playerView.contentMode = UIViewContentModeScaleAspectFit;
    }
    CALayer *layer = playerView.layer;
    if ([layer respondsToSelector:@selector(setVideoGravity:)]) {
        NSString *gravity = (NSString *)[layer performSelector:@selector(videoGravity)];
        if (![gravity isEqualToString:AVLayerVideoGravityResizeAspect]) {
            [(id)layer setVideoGravity:AVLayerVideoGravityResizeAspect];
        }
    }
    for (CALayer *sub in layer.sublayers) {
        if ([sub respondsToSelector:@selector(videoGravity)]) {
            NSString *gravity = (NSString *)[sub performSelector:@selector(videoGravity)];
            if (![gravity isEqualToString:AVLayerVideoGravityResizeAspect]) {
                [(id)sub setVideoGravity:AVLayerVideoGravityResizeAspect];
            }
        }
    }
}

static void DKSyncPlayerBackdrop(AWEPlayVideoViewController *controller) {
    if (DKIsUnderRichContent(controller)) return;
    NSInteger customStyle = DKChromeCurrentPrefs().customBackdrop;
    DKSyncBackdrop(controller, controller.viewIfLoaded,
                   (DKVideoFullscreenOn() || customStyle > 0) ? DKPlayerBackdropColor(controller) : nil);
}

%hook AWEPlayVideoViewController

- (NSUInteger)playerType {
    if (DKChromeCurrentPrefs().forceNativeAVPlayer) {
        return 1;
    }
    return %orig;
}

- (BOOL)useAVPlayer {
    if (DKChromeCurrentPrefs().forceNativeAVPlayer) {
        return YES;
    }
    return %orig;
}

- (void)setUseAVPlayer:(BOOL)use {
    if (DKChromeCurrentPrefs().forceNativeAVPlayer) {
        use = YES;
    }
    %orig(use);
}

- (void)setPlayerBackgroundView:(UIView *)backgroundView {
    %orig;
    DKSyncPlayerBackdrop(self);
}

- (void)updatePlayerBackgroundViewIfNeededWhenLandscape:(BOOL)landscape fromHomepageHot:(BOOL)fromHomepageHot {
    %orig;
    DKSyncPlayerBackdrop(self);
}

- (void)viewDidLayoutSubviews {
    %orig;
    DKSyncPlayerBackdrop(self);
    if (DKIsUnderRichContent(self)) return;

    DKChromePrefs p = DKChromeCurrentPrefs();
    BOOL fullscreenOn = DKVideoFullscreenOn();
    if (p.optimizeRenderPipeline || p.zenFeedUI || fullscreenOn) {
        UIView *view = self.viewIfLoaded;
        if (view) {
            Class gradCls = DKChromeGradientClass();
            Class pauseCls = p.zenFeedUI ? DKChromePauseIconClass() : Nil;
            Class wmCls = p.zenFeedUI ? DKChromeWatermarkClass() : Nil;
            for (UIView *sub in view.subviews) {
                if (sub.hidden) continue;
                if ((gradCls && [sub isKindOfClass:gradCls]) ||
                    ([sub isKindOfClass:[UIImageView class]] && CGRectGetHeight(sub.bounds) < 250.0 && CGRectGetMinY(sub.frame) > 500.0) ||
                    (pauseCls && [sub isKindOfClass:pauseCls]) ||
                    (wmCls && [sub isKindOfClass:wmCls])) {
                    sub.hidden = YES;
                }
            }
        }
    }

    if (DKVideoFullscreenModeValue() == 2) {
        UIView *playerView = [self respondsToSelector:@selector(playerView)] ? (UIView *)[self performSelector:@selector(playerView)] : nil;
        DKApplyMode2AspectFit(playerView);
    }
}

%end

%hook TTMetalViewVP

- (void)didMoveToWindow {
    %orig;
    DKChromePrefs p = DKChromeCurrentPrefs();
    BOOL sharpen = p.metalSharpening;
    BOOL vibrant = p.metalVibrant;

    if (sharpen || vibrant) {
        NSMutableArray *filters = [NSMutableArray array];
        if (sharpen) {
            CIFilter *f = [CIFilter filterWithName:@"CISharpenLuminance"];
            if (f) {
                [f setValue:@(0.65) forKey:@"inputSharpness"];
                [filters addObject:f];
            }
        }
        if (vibrant) {
            CIFilter *f = [CIFilter filterWithName:@"CIColorControls"];
            if (f) {
                [f setValue:@(1.12) forKey:@"inputSaturation"];
                [f setValue:@(1.06) forKey:@"inputContrast"];
                [filters addObject:f];
            }
        }
        if (filters.count > 0) {
            self.layer.filters = filters;
        }
    }
}

- (void)setFrame:(CGRect)frame {
    if (DKVideoFullscreenModeValue() == 2) {
        UIView *superview = self.superview;
        if (superview) {
            CGFloat parentW = CGRectGetWidth(superview.bounds);
            CGFloat parentH = CGRectGetHeight(superview.bounds);
            if (parentW > 0.0 && parentH > 0.0 && frame.size.width > parentW && frame.size.height > 0.0) {
                CGFloat aspect = frame.size.width / frame.size.height;
                CGFloat newW = parentW;
                CGFloat newH = newW / aspect;
                CGFloat newX = 0.0;
                CGFloat newY = (parentH - newH) / 2.0;
                if (newY < 0.0) newY = 0.0;
                frame = CGRectMake(newX, newY, newW, newH);
            }
        }
    }
    %orig(frame);
}

%end

static BOOL DKViewIsInsideClass(UIView *view, NSString *className) {
    Class cls = NSClassFromString(className);
    if (!cls) return NO;
    for (UIView *ancestor = view; ancestor; ancestor = ancestor.superview) {
        if ([ancestor isKindOfClass:cls]) return YES;
    }
    return NO;
}

static BOOL DKIsRichContentCell(UIView *view) {
    if (!view) return NO;
    return DKViewIsInsideClass(view, @"RichContentContainerViewController")
        || DKViewIsInsideClass(view, @"AWEStoryContainerCollectionView")
        || DKViewIsInsideClass(view, @"ImageContentView");
}

#pragma mark - 图文

static NSHashTable<UIView *> *gDKManagedVisualViews;
static char kDKRichClipKey;
static char kDKKnowledgeTransformKey;
static char kDKRichGradientTransformKey;
static char kDKVideoGradientTransformKey;
static char kDKCaptionGradientColorsKey;
static char kDKCaptionGradientLocationsKey;
static char kDKCaptionGradientLevelKey;
static char kDKCaptionShadowOpacityKey;
static char kDKCaptionShadowRadiusKey;
static char kDKCaptionShadowOffsetKey;
static char kDKCaptionShadowColorKey;
static char kDKCaptionShadowLevelKey;
static char kDKSearchChromeFrameKey;
static char kDKSearchChromeAppliedFrameKey;
static char kDKLiveChromeTransformKey;

// center/bounds/anchorPoint 不受 transform 影响，可据此还原应用 transform 前的几何。
static CGRect DKIdentityFrameInSuperview(UIView *view) {
    CGFloat width = CGRectGetWidth(view.bounds);
    CGFloat height = CGRectGetHeight(view.bounds);
    CGFloat minX = view.center.x - width * view.layer.anchorPoint.x;
    CGFloat minY = view.center.y - height * view.layer.anchorPoint.y;
    return CGRectMake(minX, minY, width, height);
}

// 仅接管单位矩阵 transform 的目标，首次接管保存原值以便还原。
static BOOL DKApplyVerticalStretch(
    UIView *view,
    const void *baselineKey,
    CGFloat top,
    CGFloat targetBottom
) {
    if (!view) return NO;

    CGFloat height = CGRectGetHeight(view.bounds);
    if (height <= 0.0 || targetBottom <= top + height + kDKSignatureTolerance) {
        return NO;
    }

    CGFloat scaleY = (targetBottom - top) / height;
    if (scaleY <= 1.0 + 1e-4) return NO;

    NSValue *baseline = objc_getAssociatedObject(view, baselineKey);
    if (!baseline) {
        if (!CGAffineTransformIsIdentity(view.transform)) return NO;
        baseline = [NSValue valueWithCGAffineTransform:view.transform];
        objc_setAssociatedObject(view, baselineKey, baseline,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    CGAffineTransform transform = CGAffineTransformMake(
        1.0, 0.0, 0.0, scaleY, 0.0, (height / 2.0) * (scaleY - 1.0));
    if (!CGAffineTransformEqualToTransform(view.transform, transform)) {
        view.transform = transform;
    }
    return YES;
}

// 纵向平移抬升（与拉伸同规则：不覆盖原生非单位 transform）。
static BOOL DKApplyVerticalLift(UIView *view, const void *baselineKey, CGFloat lift) {
    if (!view || lift <= kDKSignatureTolerance) return NO;

    NSValue *baseline = objc_getAssociatedObject(view, baselineKey);
    if (!baseline) {
        if (!CGAffineTransformIsIdentity(view.transform)) return NO;
        baseline = [NSValue valueWithCGAffineTransform:view.transform];
        objc_setAssociatedObject(view, baselineKey, baseline,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    CGAffineTransform transform = CGAffineTransformMakeTranslation(0.0, -lift);
    if (!CGAffineTransformEqualToTransform(view.transform, transform)) {
        view.transform = transform;
    }
    return YES;
}

static void DKRestoreTransformBaseline(UIView *view, const void *baselineKey) {
    NSValue *baseline = objc_getAssociatedObject(view, baselineKey);
    if (!baseline) return;

    view.transform = baseline.CGAffineTransformValue;
    objc_setAssociatedObject(view, baselineKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// 仅解除阻挡图文溢出的裁剪层，未开启裁剪的不接管。
static void DKAllowRichOverflow(UIView *view) {
    if (!view) return;

    if (!objc_getAssociatedObject(view, &kDKRichClipKey)) {
        if (!view.clipsToBounds) return;
        objc_setAssociatedObject(view, &kDKRichClipKey, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [gDKManagedVisualViews addObject:view];
    }
    if (view.clipsToBounds) view.clipsToBounds = NO;
}

static void DKRestoreRichOverflow(UIView *view) {
    if (!objc_getAssociatedObject(view, &kDKRichClipKey)) return;

    view.clipsToBounds = YES;
    objc_setAssociatedObject(view, &kDKRichClipKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static Class DKKnowledgeGradientClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = NSClassFromString(@"AWEKnowledgeGradientView");
    });
    return cls;
}

// 取图文列表可见渐变层的末色（richBackgroundColor 为底层黑底，不回退）；供探针读取。
UIColor *DKRichBackdropColor(UIViewController *container) {
    Class gradientCls = DKKnowledgeGradientClass();
    UIView *listView =
        ((RichContentContainerViewController *)container).contentListViewController.viewIfLoaded;
    if (!gradientCls || !listView) return nil;

    for (UIView *subview in listView.subviews) {
        if (subview.hidden || ![subview isKindOfClass:gradientCls]) continue;

        CALayer *layer = subview.layer;
        if (![layer isKindOfClass:CAGradientLayer.class]) return nil;

        id last = ((CAGradientLayer *)layer).colors.lastObject;
        return last ? [UIColor colorWithCGColor:(__bridge CGColorRef)last] : nil;
    }
    return nil;
}

// 图文背景渐变仅叠 transform 视觉延伸，不改 frame 以防父布局写回触发布局环；
// 同步放开容器 clipsToBounds 使渐变铺满 Cell。
static void DKSyncRichClips(UIView *view) {
    if (!view) return;

    CGFloat full = DKVideoFullscreenOn() ? DKFullCellHeight(view) : 0.0;
    if (full <= 0.0) {
        CGFloat screenHeight = [UIScreen mainScreen].bounds.size.height;
        if (screenHeight > 0.0) full = screenHeight;
    }

    if (full > CGRectGetHeight(view.bounds) + kDKSignatureTolerance) {
        DKAllowRichOverflow(view);
        // 沿父链解除 clipsToBounds，使图片与底部渐变自然铺满至 874pt，消除底部黑条
        for (UIView *p = view.superview; p; p = p.superview) {
            if ([p isKindOfClass:NSClassFromString(@"UITableViewCellContentView")]) break;
            DKAllowRichOverflow(p);
        }
        return;
    }

    DKRestoreRichOverflow(view);
}

static void DKSyncKnowledgeGradientStretch(UIView *gradient) {
    if (!gradient) return;

    CGFloat height = CGRectGetHeight(gradient.bounds);
    CGFloat full = DKVideoFullscreenOn() ? DKFullCellHeight(gradient) : 0.0;
    if (full <= 0.0) {
        CGFloat screenHeight = [UIScreen mainScreen].bounds.size.height;
        if (screenHeight > 0.0) full = screenHeight;
    }

    if (height > 0.0 && full > height + kDKSignatureTolerance
        && DKApplyVerticalStretch(
            gradient,
            &kDKKnowledgeTransformKey,
            0.0,
            full
        )) {
        [gDKManagedVisualViews addObject:gradient];
        return;
    }

    DKRestoreTransformBaseline(gradient, &kDKKnowledgeTransformKey);
}

// 请求图文集合视图重新布局，由其布局回调同步居中、裁剪与贴底压暗。
static void DKInvalidateRichCollections(UIView *root) {
    static Class collectionCls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ collectionCls = NSClassFromString(@"AWEStoryContainerCollectionView"); });
    for (UIView *child in root.subviews) {
        if (collectionCls && [child isKindOfClass:collectionCls]) {
            [child setNeedsLayout];
        } else {
            DKInvalidateRichCollections(child);
        }
    }
}

// 图文顶层容器：抑制评论区缩窗，并放开裁剪配合背景渐变延伸。
%hook RichContentContainerViewController

- (void)updateShrinkState:(BOOL)shrink insets:(UIEdgeInsets)insets animated:(BOOL)animated {
    // 抑制时直接返回不重传 insets，放行时走裸 %orig 原样透传。
    if (shrink && (DKVideoFullscreenOn() || DKCommentFreezeOn())
        && !DKIsSearchDetailView(self.viewIfLoaded)) return;
    %orig;
}

- (void)updateShrinkState:(BOOL)shrink
                   insets:(UIEdgeInsets)insets
                 animated:(BOOL)animated
        animationDuration:(double)duration {
    if (shrink && (DKVideoFullscreenOn() || DKCommentFreezeOn())
        && !DKIsSearchDetailView(self.viewIfLoaded)) return;
    %orig;
}

- (void)viewDidLayoutSubviews {
    %orig;
    // 不改 RichContent 根视图 frame：搜索详情滑动复用时宿主会持续写回 799pt，
    // 与强制 874pt 形成布局风暴。底部黑条仅由渐变 overflow 延伸覆盖。
    DKSyncRichClips(self.viewIfLoaded);
}

// 转场期间集合视图的布局会撤掉贴底压暗的拉伸，转场结束后不一定再布局，这里补一轮。
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (DKVideoFullscreenOn()) DKInvalidateRichCollections(self.contentListViewController.viewIfLoaded);
}

%end

%hook AWEKnowledgeGradientView

- (void)layoutSubviews {
    %orig;
    DKSyncKnowledgeGradientStretch(self);
}

%end

#pragma mark - 评论态 HUD 顶部遮罩

// 评论展开时 HUD 顶部会插入安全区高的纯黑遮罩，视频未缩窗时需隐藏。
static char kDKStatusBarCoverHiddenKey;

// 取窗口安全区高度：cell 内视图自身 safeAreaInsets 会随滚动位置变 0。
CGFloat DKHUDStatusBarCoverHeight(UIView *hudView) {
    UIWindow *window = hudView.window;
    return window ? window.safeAreaInsets.top : hudView.safeAreaInsets.top;
}

static UIView *DKFindHUDStatusBarCover(UIView *hudView) {
    CGFloat safeTop = DKHUDStatusBarCoverHeight(hudView);
    CGFloat width = CGRectGetWidth(hudView.bounds);
    if (safeTop <= 1.0 || width <= 0.0) return nil;

    for (UIView *view in hudView.subviews) {
        if (object_getClass(view) != [UIView class]) continue;
        if (!view.opaque || view.hidden) continue;

        CGRect frame = view.frame;
        if (fabs(CGRectGetMinX(frame)) > 1.0
            || fabs(CGRectGetMinY(frame)) > 1.0
            || fabs(CGRectGetWidth(frame) - width) > 1.0
            || fabs(CGRectGetHeight(frame) - safeTop) > 2.0) {
            continue;
        }
        if (DKColorIsOpaqueBlack(view.backgroundColor)) return view;
    }
    return nil;
}

// 视频全屏或评论冻结任一开启即隐藏评论态顶部黑遮罩（含横屏）。
void DKHUDStatusBarCoverSync(UIViewController *interaction) {
    UIView *hudView = interaction.viewIfLoaded;
    if (!hudView) return;

    if (DKVideoFullscreenOn() || DKCommentFreezeOn()) {
        UIView *cover = DKFindHUDStatusBarCover(hudView);
        if (cover) {
            cover.hidden = YES;
            objc_setAssociatedObject(
                cover,
                &kDKStatusBarCoverHiddenKey,
                @YES,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC
            );
        }
        return;
    }

    for (UIView *view in hudView.subviews) {
        if (!objc_getAssociatedObject(view, &kDKStatusBarCoverHiddenKey)) continue;
        view.hidden = NO;
        objc_setAssociatedObject(
            view,
            &kDKStatusBarCoverHiddenKey,
            nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC
        );
    }
}

#pragma mark - 全场景精准分类识别与排版控制系统

// 场景分类 1: 是否存在活跃的主底栏 TabBar (首页推荐、个人作品列表、精选精华频道)
static BOOL DKHasActiveTabBar(UIView *view) {
    if (!view) return NO;
    UIWindow *window = view.window ?: UIApplication.sharedApplication.keyWindow;
    if (!window) return NO;

    Class tabBarClass = NSClassFromString(@"AWENormalModeTabBar");
    if (!tabBarClass) return NO;

    for (UIView *sub in window.subviews) {
        if ([sub isKindOfClass:tabBarClass] && !sub.hidden && sub.alpha > 0.1) {
            return YES;
        }
        for (UIView *sub2 in sub.subviews) {
            if ([sub2 isKindOfClass:tabBarClass] && !sub2.hidden && sub2.alpha > 0.1) {
                return YES;
            }
        }
    }
    return NO;
}

// 场景分类 2: 判定是否处于作品页/主页频道
static BOOL DKIsProfileOrChannelFeed(UIViewController *interaction) {
    NSString *refer = nil;
    if ([interaction respondsToSelector:@selector(referString)]) {
        refer = [interaction performSelector:@selector(referString)];
    }
    if (refer && (
        [refer isEqualToString:@"personal_homepage"] ||
        [refer isEqualToString:@"others_homepage"] ||
        [refer isEqualToString:@"user_post"] ||
        [refer isEqualToString:@"homepage_fresh"] ||
        [refer isEqualToString:@"homepage_popular"] ||
        [refer isEqualToString:@"homepage_hot"]
    )) {
        return YES;
    }
    return NO;
}

// 场景分类 3: 判定是否来自搜索结果 (视频 / 图文详情)
static BOOL DKNavigationCameFromSearch(UIViewController *controller) {
    Class searchClass = NSClassFromString(@"AWESearchViewController");
    Class searchResultClass = NSClassFromString(@"AWESearchResultViewController");
    for (UIViewController *entry in controller.navigationController.viewControllers) {
        if ([entry isKindOfClass:searchClass] || [entry isKindOfClass:searchResultClass]) return YES;
    }
    return NO;
}

static BOOL DKIsAuthorDescriptionStack(UIView *view) {
    if (![view isKindOfClass:NSClassFromString(@"AWEElementStackView")]) return NO;
    for (UIView *sub in view.subviews) {
        NSString *clsName = NSStringFromClass([sub class]);
        if ([clsName containsString:@"Notice"] || [clsName containsString:@"Mix"] || [clsName containsString:@"Banner"]) {
            return NO;
        }
    }
    return YES;
}

// 【场景分类 2 处理】：搜索视频页文案安全下沉 (消除偏高 100pt，且避开 frame 循环)
static void DKSyncSearchDetailChrome(UIViewController *interaction) {
    UIView *hud = interaction.viewIfLoaded;
    Class stackClass = NSClassFromString(@"AWEElementStackView");
    if (!hud || !stackClass) return;

    // 仅在明确来自搜索详情的视频 Cell 中激活下移，其它有底栏的场景绝不下移
    BOOL active = DKVideoFullscreenOn()
        && DKViewIsInsideClass(hud, @"AWEAwemeDetailTableViewCell")
        && DKNavigationCameFromSearch(interaction)
        && !DKIsRichContentCell(hud);

    CGFloat targetBottom = CGRectGetHeight(hud.bounds) - 75.0;

    for (UIView *view in hud.subviews) {
        if (!DKIsAuthorDescriptionStack(view)) continue;
        CGFloat width = CGRectGetWidth(view.bounds);
        CGFloat height = CGRectGetHeight(view.bounds);
        if (height < 40.0 || (width < 200.0 && width > 100.0)) continue;

        NSValue *stored = objc_getAssociatedObject(view, &kDKSearchChromeFrameKey);
        NSValue *lastApplied = objc_getAssociatedObject(view, &kDKSearchChromeAppliedFrameKey);
        if (!active) {
            if (stored) {
                view.frame = stored.CGRectValue;
                objc_setAssociatedObject(view, &kDKSearchChromeFrameKey, nil,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                objc_setAssociatedObject(view, &kDKSearchChromeAppliedFrameKey, nil,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            continue;
        }
        CGRect nativeFrame = stored ? stored.CGRectValue : view.frame;
        if (!stored || (lastApplied && !CGRectEqualToRect(view.frame, lastApplied.CGRectValue))) {
            nativeFrame = view.frame;
            objc_setAssociatedObject(view, &kDKSearchChromeFrameKey,
                                     [NSValue valueWithCGRect:nativeFrame],
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        CGFloat delta = targetBottom - CGRectGetMaxY(nativeFrame);
        if (delta <= kDKSignatureTolerance) continue;
        CGRect adjusted = nativeFrame;
        adjusted.origin.y += delta;
        objc_setAssociatedObject(view, &kDKSearchChromeAppliedFrameKey,
                                 [NSValue valueWithCGRect:adjusted],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!CGRectEqualToRect(view.frame, adjusted)) view.frame = adjusted;
    }
}

%hook AWEDPlayerFeedPlayerViewController

- (void)viewDidLayoutSubviews {
    %orig;
    if (DKVideoFullscreenOn()) {
        UIView *contentView = [self respondsToSelector:@selector(contentView)] ? (UIView *)[self performSelector:@selector(contentView)] : self.viewIfLoaded;

        if (contentView && contentView.superview) {
            CGFloat parentHeight = contentView.superview.frame.size.height;
            if (parentHeight > 0 && fabs(contentView.frame.size.height - parentHeight) > 0.5) {
                CGRect frame = contentView.frame;
                frame.size.height = parentHeight;
                contentView.frame = frame;
            }
        }
    }
}

%end

%hook AFDViewedBottomView

- (void)layoutSubviews {
    %orig;
    if (DKVideoFullscreenOn()) {
        self.backgroundColor = [UIColor clearColor];
        if ([self respondsToSelector:@selector(effectView)]) {
            UIView *ev = [self performSelector:@selector(effectView)];
            if (ev) ev.hidden = YES;
        }
    }
}

%end

%hook AWEIMFeedBottomQuickEmojiInputBar

- (void)layoutSubviews {
    %orig;
    if (DKVideoFullscreenOn()) {
        UIView *parentView = self.superview;
        while (parentView) {
            if ([NSStringFromClass([parentView class]) isEqualToString:@"UIView"]) {
                parentView.backgroundColor = [UIColor clearColor];
                parentView.layer.backgroundColor = [UIColor clearColor].CGColor;
                parentView.opaque = NO;
                break;
            }
            parentView = parentView.superview;
        }
    }
}

%end

// 消除合集详情页 (AWEMixVideoPanelDetailTableViewController) 底部 75pt 黑色遮挡块 (bottomBackgroundView)
%hook AWEMixVideoPanelDetailTableViewController

- (void)viewDidLayoutSubviews {
    %orig;
    if (DKVideoFullscreenOn()) {
        UIView *bg = self.bottomBackgroundView;
        if (bg) {
            if (bg.backgroundColor != [UIColor clearColor]) {
                bg.backgroundColor = [UIColor clearColor];
                bg.layer.backgroundColor = [UIColor clearColor].CGColor;
                bg.opaque = NO;
            }
            if (!bg.hidden) bg.hidden = YES;
        }
    }
}

%end

// 全场景 Interaction 交互容器高度精确派发
%hook AWEPlayInteractionViewController

- (void)viewDidLayoutSubviews {
    %orig;
    DKChromePrefs p = DKChromeCurrentPrefs();
    if (p.zenFeedUI) {
        UIView *view = self.viewIfLoaded;
        Class wmCls = DKChromeWatermarkClass();
        if (view && wmCls) {
            for (UIView *sub in view.subviews) {
                if (!sub.hidden && [sub isKindOfClass:wmCls]) {
                    sub.hidden = YES;
                }
            }
        }
    }

    if (!DKIsSearchDetailView(self.viewIfLoaded)) {
        DKHUDStatusBarCoverSync(self);
    }
    if (DKVideoGeometryOn()) {
        UIView *view = self.viewIfLoaded;
        if (view && view.superview) {
            CGRect frame = view.frame;
            CGFloat screenWidth = [UIScreen mainScreen].bounds.size.width;
            CGFloat superviewHeight = view.superview.frame.size.height;

            if (frame.size.width == screenWidth || frame.size.height >= superviewHeight) {
                NSString *currentReferString = [self respondsToSelector:@selector(referString)] ? (NSString *)[self performSelector:@selector(referString)] : nil;

                BOOL isShowingRelatedMixViewController = NO;
                UIViewController *sceneParentVC = self.parentViewController;
                int sceneDepth = 0;
                while (sceneParentVC && sceneDepth < 8) {
                    if ([sceneParentVC isKindOfClass:%c(AWEMixVideoPanelDetailTableViewController)]) {
                        AWEMixVideoPanelDetailTableViewController *mixDetailVC = (AWEMixVideoPanelDetailTableViewController *)sceneParentVC;
                        isShowingRelatedMixViewController = mixDetailVC.isShowingRelatedMixViewController;
                        break;
                    }
                    sceneParentVC = sceneParentVC.parentViewController;
                    sceneDepth++;
                }

                // DYYY 原版核心场景分流白名单：
                // 搜索、私聊(chat)、挑战、离线、密友、合集等无底栏页面必须使用 fullHeight (满高 874pt)！
                // 推荐、个人主页、朋友等有底栏页面使用 superviewHeight - 75.0 (799pt)
                BOOL useFullHeight = [currentReferString isEqualToString:@"general_search"] ||
                                     [currentReferString isEqualToString:@"search_result"] ||
                                     [currentReferString isEqualToString:@"search_ecommerce"] ||
                                     [currentReferString isEqualToString:@"close_friends_moment"] ||
                                     [currentReferString isEqualToString:@"offline_mode"] ||
                                     [currentReferString isEqualToString:@"challenge"] ||
                                     [currentReferString isEqualToString:@"general_search_scan"] ||
                                     currentReferString == nil ||
                                     isShowingRelatedMixViewController;

                if (!useFullHeight && [currentReferString isEqualToString:@"chat"]) {
                    id currentModel = [self respondsToSelector:@selector(model)] ? [self performSelector:@selector(model)] : nil;
                    BOOL isLiveModel = NO;
                    if (currentModel) {
                        if ([currentModel respondsToSelector:@selector(isLive)] && [currentModel performSelector:@selector(isLive)]) {
                            isLiveModel = YES;
                        } else if ([currentModel respondsToSelector:@selector(cellRoom)] && [currentModel performSelector:@selector(cellRoom)] != nil) {
                            isLiveModel = YES;
                        } else if ([currentModel respondsToSelector:@selector(videoFeedTag)]) {
                            NSString *tag = (NSString *)[currentModel performSelector:@selector(videoFeedTag)];
                            if ([tag isEqualToString:@"直播中"]) isLiveModel = YES;
                        }
                    }
                    if (!isLiveModel) {
                        useFullHeight = YES;
                    }
                }

                if (useFullHeight) {
                    frame.size.height = superviewHeight;
                } else {
                    frame.size.height = superviewHeight - 75.0 - p.bottomLiftOffset;
                }

                if (fabs(frame.size.height - view.frame.size.height) > 0.5) {
                    view.frame = frame;
                }
            }
        }
    }
}

%end


static NSInteger DKReadabilityTarget(void) {
    return DKChromeCurrentPrefs().readabilityTarget;
}

static NSInteger DKCaptionContrastLevel(void) {
    return DKChromeCurrentPrefs().captionContrast;
}

static void DKSyncCaptionShadow(UIView *caption) {
    NSInteger level = DKCaptionContrastLevel();
    NSNumber *applied = objc_getAssociatedObject(caption, &kDKCaptionShadowLevelKey);
    if (applied && applied.integerValue == level) return;
    if (!applied && level == 0) return;

    CALayer *layer = caption.layer;
    if (!objc_getAssociatedObject(caption, &kDKCaptionShadowOpacityKey)) {
        objc_setAssociatedObject(caption, &kDKCaptionShadowOpacityKey, @(layer.shadowOpacity), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(caption, &kDKCaptionShadowRadiusKey, @(layer.shadowRadius), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(caption, &kDKCaptionShadowOffsetKey, [NSValue valueWithCGSize:layer.shadowOffset], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        id color = layer.shadowColor ? (__bridge id)layer.shadowColor : NSNull.null;
        objc_setAssociatedObject(caption, &kDKCaptionShadowColorKey, color, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (level == 0) {
        layer.shadowOpacity = [objc_getAssociatedObject(caption, &kDKCaptionShadowOpacityKey) floatValue];
        layer.shadowRadius = [objc_getAssociatedObject(caption, &kDKCaptionShadowRadiusKey) doubleValue];
        layer.shadowOffset = [objc_getAssociatedObject(caption, &kDKCaptionShadowOffsetKey) CGSizeValue];
        id color = objc_getAssociatedObject(caption, &kDKCaptionShadowColorKey);
        layer.shadowColor = color == NSNull.null ? nil : (__bridge CGColorRef)color;
        objc_setAssociatedObject(caption, &kDKCaptionShadowLevelKey, @(0), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    CGFloat opacity = 0.35 + 0.15 * level;
    CGFloat radius = 1.0 + 0.5 * level;
    if (layer.shadowColor != UIColor.blackColor.CGColor) layer.shadowColor = UIColor.blackColor.CGColor;
    if (fabs(layer.shadowOpacity - opacity) > 0.01) layer.shadowOpacity = opacity;
    if (fabs(layer.shadowRadius - radius) > 0.01) layer.shadowRadius = radius;
    if (!CGSizeEqualToSize(layer.shadowOffset, CGSizeMake(0.0, 1.0))) {
        layer.shadowOffset = CGSizeMake(0.0, 1.0);
    }
    objc_setAssociatedObject(caption, &kDKCaptionShadowLevelKey, @(level), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%hook AWEPlayInteractionDescriptionLabel

- (void)layoutSubviews {
    %orig;
    NSInteger target = DKReadabilityTarget();
    if (target == 0 || target == 2) {
        DKSyncCaptionShadow((UIView *)self);
    }
}

%end

%hook AWEPlayInteractionUserNameLabel

- (void)layoutSubviews {
    %orig;
    NSInteger target = DKReadabilityTarget();
    if (target == 1 || target == 2) {
        DKSyncCaptionShadow((UIView *)self);
    }
}

%end

%hook AWEAwemeAuthorContainerView

- (void)layoutSubviews {
    %orig;
    NSInteger target = DKReadabilityTarget();
    if (target == 1 || target == 2) {
        DKSyncCaptionShadow((UIView *)self);
    }
}

%end

static void DKEnhanceVideoBottomGradient(UIView *view) {
    if (![view.layer isKindOfClass:CAGradientLayer.class]) return;
    if (CGRectGetMinY(view.frame) <= 1.0 || CGRectGetHeight(view.bounds) < 150.0) return;
    CAGradientLayer *gradient = (CAGradientLayer *)view.layer;
    if (!objc_getAssociatedObject(view, &kDKCaptionGradientColorsKey)) {
        objc_setAssociatedObject(view, &kDKCaptionGradientColorsKey, gradient.colors ?: @[], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(view, &kDKCaptionGradientLocationsKey, gradient.locations ?: @[], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSInteger level = DKCaptionContrastLevel();
    NSNumber *applied = objc_getAssociatedObject(view, &kDKCaptionGradientLevelKey);
    if (applied && applied.integerValue == level) return;
    objc_setAssociatedObject(view, &kDKCaptionGradientLevelKey, @(level), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (level == 0) {
        gradient.colors = objc_getAssociatedObject(view, &kDKCaptionGradientColorsKey);
        gradient.locations = objc_getAssociatedObject(view, &kDKCaptionGradientLocationsKey);
        return;
    }
    CGFloat middle = 0.16 + 0.06 * level;
    CGFloat bottom = 0.48 + 0.10 * level;
    gradient.colors = @[
        (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:0.0 alpha:middle].CGColor,
        (id)[UIColor colorWithWhite:0.0 alpha:bottom].CGColor
    ];
    gradient.locations = @[ @0.0, @0.52, @1.0 ];
}

#pragma mark - 底部压暗渐变

%hook AWEDPlayerComponentInteraction

- (void)addGradientViews {
    %orig;
    if (!DKVideoFullscreenOn()) return;

    AWEAwemeModel *model = self.model;
    AWEVideoModel *video = model.video;
    double width = video.width.doubleValue;
    double height = video.height.doubleValue;
    if (model.awemeType == 68 || width <= 0.0 || height <= 0.0 || width <= height) return;

    // 渐变创建后同步宿主显隐判定，覆盖播放器已提前就绪的首次展示。
    [self hideGradientViewIfNeeded:self.playerController];
}

%end

// 底部压暗仅叠 transform 防布局环：视频在自身 layoutSubviews 同步，
// 图文在集合视图排完可见 Cell 后同步，各自持独立标记。

%hook AWEGradientView

- (void)layoutSubviews {
    %orig;

    // 必须用未受 transform 影响的几何（DKIdentityFrameInSuperview），
    // 否则拉伸后 self.frame 变高 → 下一轮判定不满足 → 还原 transform → 再次满足，形成主线程死循环。
    CGRect identityFrame = DKIdentityFrameInSuperview(self);

    // 如果开启了「非全屏自定义背景」，且当前渐变属于贴底压暗层（minY > 400 或 height > 200），强制隐藏防暗块断层
    NSInteger customStyle = DKChromeCurrentPrefs().customBackdrop;
    if (customStyle > 0) {
        if (CGRectGetMinY(identityFrame) > 400.0 || CGRectGetHeight(self.bounds) > 200.0) {
            self.hidden = YES;
            return;
        }
    }

    // 视频：容器高度超出父视图时，将未贴底的压暗拉伸至底边。
    AWEDPlayerViewController_Merge *merge = DKMergeForView(self);
    if (merge) DKEnhanceVideoBottomGradient(self);

    // ① 视频：Merge 被钉得比父视图高时，容器内非贴底的压暗跟着撑满（旧逻辑，保留）。
    if (DKMergeIsStretchedTarget(merge)) {
        UIView *container = self.superview;
        CGFloat height = CGRectGetHeight(self.bounds);
        if (container && height > 0.0) {
            CGFloat top = self.center.y - height / 2.0;
            CGFloat containerHeight = CGRectGetHeight(container.bounds);
            if (top > 1.0 && top + height < containerHeight - 1.0) {
                if (DKApplyVerticalStretch(
                    self,
                    &kDKVideoGradientTransformKey,
                    top,
                    containerHeight
                )) {
                    [gDKManagedVisualViews addObject:self];
                    return;
                }
            }
        }
    }

    // ② 图文/实况新列表控制器下的 AWEGradientView（贴底压暗层），仅在确认属于 Feed 全屏 Cell 时延展，
    // 绝不对团购/商城等非 Feed 页面（DKFullCellHeight <= 0）按屏幕高度兜底拉伸。
    if (DKVideoFullscreenOn() && !merge) {
        UIView *parent = self.superview;
        CGFloat top = CGRectGetMinY(identityFrame);
        CGFloat bottom = CGRectGetMaxY(identityFrame);
        if (parent && top > 100.0) {
            CGFloat full = DKFullCellHeight(self);
            if (full > bottom + kDKSignatureTolerance) {
                if (DKApplyVerticalStretch(self, &kDKVideoGradientTransformKey, top, full)) {
                    [gDKManagedVisualViews addObject:self];
                    return;
                }
            }
        }
    }

    DKRestoreTransformBaseline(self, &kDKVideoGradientTransformKey);
}

%end

static Class DKGradientClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = NSClassFromString(@"AWEGradientView");
    });
    return cls;
}

// 图文贴底压暗的结构签名：全宽、贴父底、顶边不在父顶。尺寸随设备和内容布局动态变化。
static BOOL DKIsRichBottomGradient(UIView *view) {
    Class gradientCls = DKGradientClass();
    UIView *parent = view.superview;
    if (!gradientCls || !parent || view.hidden || view.alpha <= 0.01
        || ![view isKindOfClass:gradientCls]) {
        return NO;
    }

    CGFloat parentWidth = CGRectGetWidth(parent.bounds);
    CGFloat parentHeight = CGRectGetHeight(parent.bounds);
    if (parentWidth <= 0.0 || parentHeight <= 0.0) return NO;

    CGRect frame = DKIdentityFrameInSuperview(view);
    CGFloat tolerance = MAX(kDKSignatureTolerance, 1.0);
    return fabs(CGRectGetMinX(frame)) <= tolerance
        && fabs(CGRectGetWidth(frame) - parentWidth) <= tolerance
        && fabs(CGRectGetMaxY(frame) - parentHeight) <= tolerance
        && CGRectGetMinY(frame) > tolerance;
}

static void DKCollectRichBottomGradients(UIView *root, NSMutableArray<UIView *> *output) {
    for (UIView *subview in root.subviews) {
        if (subview.hidden || subview.alpha <= 0.01) continue;
        if (DKIsRichBottomGradient(subview)) {
            [output addObject:subview];
            continue;
        }
        DKCollectRichBottomGradients(subview, output);
    }
}

static NSArray<UIView *> *DKRichBottomGradients(
    AWEStoryContainerCollectionView *collection
) {
    NSMutableArray<UIView *> *gradients = [NSMutableArray array];
    for (UICollectionViewCell *cell in collection.visibleCells) {
        DKCollectRichBottomGradients(cell, gradients);
    }
    return gradients;
}

static BOOL DKViewIsInCollection(UIView *view, UIView *collection) {
    return view == collection || [view isDescendantOfView:collection];
}

static void DKRestoreUnusedRichCollectionState(
    AWEStoryContainerCollectionView *collection,
    NSSet<UIView *> *activeGradients,
    NSSet<UIView *> *activeClipViews
) {
    for (UIView *view in gDKManagedVisualViews.allObjects) {
        if (!DKViewIsInCollection(view, collection)) continue;

        if (objc_getAssociatedObject(view, &kDKRichGradientTransformKey)
            && ![activeGradients containsObject:view]) {
            DKRestoreTransformBaseline(view, &kDKRichGradientTransformKey);
        }
        if (objc_getAssociatedObject(view, &kDKRichClipKey)
            && ![activeClipViews containsObject:view]) {
            DKRestoreRichOverflow(view);
        }
    }
}

static void DKSyncRichCollection(AWEStoryContainerCollectionView *collection) {
    NSArray<UIView *> *media = DKRichContentCenterCollection(collection);
    CGFloat contentHeight = CGRectGetHeight(collection.bounds);
    CGFloat fullHeight = DKVideoFullscreenOn() ? DKFullCellHeight(collection) : 0.0;
    if (contentHeight <= 0.0
        || fullHeight <= contentHeight + kDKSignatureTolerance) {
        DKRestoreUnusedRichCollectionState(collection, [NSSet set], [NSSet set]);
        return;
    }

    NSMutableSet<UIView *> *activeGradients = [NSMutableSet set];
    NSMutableSet<UIView *> *activeClipViews = [NSMutableSet set];
    for (UIView *content in media) {
        UIView *canvas = DKCellContentView(content);
        for (UIView *ancestor = content.superview; ancestor && ancestor != canvas; ancestor = ancestor.superview) {
            DKAllowRichOverflow(ancestor);
            if (objc_getAssociatedObject(ancestor, &kDKRichClipKey)) [activeClipViews addObject:ancestor];
        }
    }
    // 集合视图布局回调里 Cell 还没排版，贴底压暗仍是上一轮按满高摆的位置，先排完再判定。
    for (UICollectionViewCell *cell in collection.visibleCells) [cell layoutIfNeeded];
    for (UIView *gradient in DKRichBottomGradients(collection)) {
        UIView *contentView = DKCellContentView(gradient);
        UIView *parent = gradient.superview;
        if (!contentView || !parent || ![gradient isDescendantOfView:collection]) continue;

        CGRect identityFrame = DKIdentityFrameInSuperview(gradient);
        CGFloat top = [parent convertPoint:identityFrame.origin toView:contentView].y;
        if (!DKApplyVerticalStretch(
            gradient,
            &kDKRichGradientTransformKey,
            top,
            fullHeight
        )) {
            continue;
        }

        [gDKManagedVisualViews addObject:gradient];
        [activeGradients addObject:gradient];

        for (UIView *ancestor = parent; ancestor; ancestor = ancestor.superview) {
            if (ancestor.clipsToBounds
                || objc_getAssociatedObject(ancestor, &kDKRichClipKey)) {
                DKAllowRichOverflow(ancestor);
                [activeClipViews addObject:ancestor];
            }
            if (ancestor == collection) break;
        }
    }

    DKRestoreUnusedRichCollectionState(collection, activeGradients, activeClipViews);
}

NSString *DKRichBottomGradientStats(UIView *collectionView) {
    Class collectionClass = NSClassFromString(@"AWEStoryContainerCollectionView");
    if (!collectionClass || ![collectionView isKindOfClass:collectionClass]) {
        return @"贴底压暗 = (集合视图无效)";
    }

    AWEStoryContainerCollectionView *collection =
        (AWEStoryContainerCollectionView *)collectionView;
    NSArray<UIView *> *gradients = DKRichBottomGradients(collection);
    if (gradients.count == 0) return @"贴底压暗 = (未命中)";

    UIView *gradient = gradients.firstObject;
    UIView *contentView = DKCellContentView(gradient);
    UIView *parent = gradient.superview;
    CGFloat bottom = 0.0;
    if (contentView && parent) {
        bottom = [parent convertPoint:
            CGPointMake(0.0, CGRectGetMaxY(gradient.frame))
            toView:contentView
        ].y;
    }

    NSUInteger clipping = 0;
    for (UIView *ancestor = parent; ancestor; ancestor = ancestor.superview) {
        if (ancestor.clipsToBounds) clipping++;
        if (ancestor == collection) break;
    }

    return [NSString stringWithFormat:
        @"贴底压暗 × %lu  frame=%@  bounds=%@  transform=%@  "
         "底边=%.1f/%.1f  裁剪阻断=%lu",
        (unsigned long)gradients.count,
        NSStringFromCGRect(gradient.frame),
        NSStringFromCGRect(gradient.bounds),
        NSStringFromCGAffineTransform(gradient.transform),
        bottom,
        contentView ? CGRectGetHeight(contentView.bounds) : 0.0,
        (unsigned long)clipping
    ];
}

%hook AWEStoryContainerCollectionView

- (void)layoutSubviews {
    %orig;
    DKSyncRichCollection(self);
}

%end

#pragma mark - 直播预览 HUD

// 直播预览 HUD 抬升：视频表撑高后，4 层容器的具名槽位 controlContainer 与 bottomDarkWatermark
// 随容器底边下移进入悬浮底栏区域。仅叠 transform 抬回原位——改根视图 frame 会与 IESLive 布局
// 互相写回导致主线程卡死；抬升量只取决于「Cell 满高 − 表原高」，不依赖子节点插入时机。

static Class DKLivePreStreamContainerClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = NSClassFromString(@"AWELivePreStream4LayerContainerView");
    });
    return cls;
}

static NSUInteger gLiftRuns = 0;
static NSUInteger gLiftTakeovers = 0;

NSString *DKLiveChromeLiftStats(void) {
    return [NSString stringWithFormat:@"容器布局 跑=%lu 接管=%lu",
            (unsigned long)gLiftRuns, (unsigned long)gLiftTakeovers];
}

// 抬升量 = Cell 满高 − 表原高；表未撑高或容器尚未长高至满高时返回 0。
static CGFloat DKLiveChromeLift(UIView *container) {
    NSNumber *original = DKVideoFeedTableOriginalHeight(DKFeedTableForView(container));
    UIView *contentView = DKCellContentView(container);
    if (!original || !contentView) return 0.0;

    CGFloat full = CGRectGetHeight(contentView.bounds);
    if (CGRectGetHeight(container.bounds) < full - kDKSignatureTolerance) return 0.0;
    return full - original.doubleValue;
}

// 取容器坐标系下的 identity 底边，避免自身 transform 污染判定。
static CGFloat DKLiveChromeBottom(UIView *view, UIView *container) {
    CGRect frame = DKIdentityFrameInSuperview(view);
    return [view.superview convertPoint:CGPointMake(0.0, CGRectGetMaxY(frame))
                                 toView:container].y;
}

// 暗水印独立排版，仅在落入表撑高区段时抬升。
static BOOL DKLiveWatermarkNeedsLift(UIImageView *watermark, UIView *container, CGFloat lift) {
    if (!watermark || watermark.hidden || lift <= kDKSignatureTolerance) return NO;
    return DKLiveChromeBottom(watermark, container)
        > CGRectGetHeight(container.bounds) - lift + kDKSignatureTolerance;
}

static void DKApplyLiveLift(UIView *target, CGFloat lift, BOOL wanted) {
    if (!target) return;

    BOOL managed = objc_getAssociatedObject(target, &kDKLiveChromeTransformKey) != nil;
    if (wanted && DKApplyVerticalLift(target, &kDKLiveChromeTransformKey, lift)) {
        [gDKManagedVisualViews addObject:target];
        if (!managed) gLiftTakeovers++;
        return;
    }
    DKRestoreTransformBaseline(target, &kDKLiveChromeTransformKey);
}

static void DKSyncLiveChrome(AWELivePreStream4LayerContainerView *container) {
    gLiftRuns++;

    CGFloat lift = DKVideoFullscreenOn() ? DKLiveChromeLift(container) : 0.0;
    UIImageView *watermark = container.bottomDarkWatermark;

    DKApplyLiveLift(container.controlContainer, lift, lift > kDKSignatureTolerance);
    DKApplyLiveLift(watermark, lift, DKLiveWatermarkNeedsLift(watermark, container, lift));
}

static NSString *DKLiveSlotDesc(UIView *slot) {
    if (!slot) return @"(nil)";
    return [NSString stringWithFormat:@"%@ %p %@",
            NSStringFromClass(slot.class), slot, NSStringFromCGRect(slot.frame)];
}

static NSString *DKLiveLiftDesc(UIView *target, UIView *contentView) {
    if (!target) return @"(nil)\n";

    CGFloat bottom = contentView
        ? [target.superview convertPoint:CGPointMake(0.0, CGRectGetMaxY(target.frame))
                                  toView:contentView].y
        : 0.0;
    return [NSString stringWithFormat:@"%@ %p  identity=%@  ty=%.1f  实际底边=%.1f\n",
            NSStringFromClass(target.class), target,
            NSStringFromCGRect(DKIdentityFrameInSuperview(target)),
            target.transform.ty, bottom];
}

NSString *DKLiveChromeStats(UIView *view) {
    Class containerCls = DKLivePreStreamContainerClass();
    if (!containerCls || ![view isKindOfClass:containerCls]) return @"  (不是 4 层容器)\n";

    AWELivePreStream4LayerContainerView *container =
        (AWELivePreStream4LayerContainerView *)view;
    UIView *contentView = DKCellContentView(container);
    NSNumber *original = DKVideoFeedTableOriginalHeight(DKFeedTableForView(container));

    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"  容器高=%.1f  Cell 满高=%.1f  表原高=%@  位移=%.1f\n",
     CGRectGetHeight(container.bounds),
     contentView ? CGRectGetHeight(contentView.bounds) : 0.0,
     original ? [NSString stringWithFormat:@"%.1f", original.doubleValue] : @"(未撑高)",
     DKLiveChromeLift(container)];
    [out appendFormat:@"  left    = %@\n", DKLiveSlotDesc(container.leftContainer)];
    [out appendFormat:@"  center  = %@\n", DKLiveSlotDesc(container.centerContainer)];
    [out appendFormat:@"  bottom  = %@\n", DKLiveSlotDesc(container.bottomContainer)];
    [out appendFormat:@"  渐变层  = %@\n", DKLiveSlotDesc(container.gradientContainerView)];
    [out appendFormat:@"  控制层  = %@", DKLiveLiftDesc(container.controlContainer, contentView)];
    [out appendFormat:@"  暗水印  = %@", DKLiveLiftDesc(container.bottomDarkWatermark, contentView)];
    return out;
}

%hook AWELivePreStream4LayerContainerView

- (void)layoutSubviews {
    %orig;
    DKSyncLiveChrome(self);
}

%end

static void DKPageChromeVisualRestore(void) {
    for (UIView *view in gDKManagedVisualViews.allObjects) {
        DKRestoreTransformBaseline(view, &kDKKnowledgeTransformKey);
        DKRestoreTransformBaseline(view, &kDKRichGradientTransformKey);
        DKRestoreTransformBaseline(view, &kDKVideoGradientTransformKey);
        DKRestoreTransformBaseline(view, &kDKLiveChromeTransformKey);
        DKRestoreRichOverflow(view);
    }
    [gDKManagedVisualViews removeAllObjects];
}

%ctor {
    gDKManagedVisualViews = [NSHashTable weakObjectsHashTable];
    DKVideoFullscreenRegisterRestore(DKPageChromeVisualRestore);
}
