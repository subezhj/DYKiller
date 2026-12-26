#import "DouyinHeaders.h"
#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import "DKHookLogger.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

typedef struct {
    BOOL optimizeRender;
    BOOL proMotion;
    BOOL antiJetsam;
    BOOL hasDYYYBgColor;
    NSInteger customBackdrop;
    BOOL poiStyleUnified;
    CGFloat dyyyDescScale;
    BOOL hasDYYYDescScale;
    BOOL hasDYYYDescColor;
} DKExpPrefs;

static DKExpPrefs DKExpCurrentPrefs(void) {
    static uint32_t sEpoch = UINT32_MAX;
    static DKExpPrefs sPrefs;
    uint32_t epoch = DKDefaultsEpoch();
    if (epoch != sEpoch) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        sPrefs.optimizeRender = DKPrefBool(DKKeyOptimizeRenderPipeline);
        sPrefs.proMotion = DKPrefBool(DKKeyProMotionFluidScrollEnabled);
        sPrefs.antiJetsam = DKPrefBool(DKKeyBackgroundAntiJetsamEnabled);
        sPrefs.hasDYYYBgColor = [defaults objectForKey:@"DYYYVideoBGColor"] != nil;
        sPrefs.customBackdrop = [defaults integerForKey:DKKeyCustomBackdropColorStyle];
        sPrefs.poiStyleUnified = DKPrefBool(DKKeyPOICommentStyleUnified);
        NSString *scaleStr = [defaults stringForKey:@"DYYYDescriptionScale"];
        CGFloat scale = scaleStr.length > 0 ? [scaleStr floatValue] : 1.0;
        sPrefs.dyyyDescScale = scale;
        sPrefs.hasDYYYDescScale = scale > 0.0 && fabs(scale - 1.0) > 0.001;
        NSString *descColorHex = [defaults stringForKey:@"DYYYDescriptionColor"];
        sPrefs.hasDYYYDescColor = descColorHex.length > 0;
        sEpoch = epoch;
    }
    return sPrefs;
}

%group DKExperimentalFeaturesGroup

#pragma mark - 1. Metal 渲染管道极简优化与直通呈现 (Direct-to-Display & Offscreen Elimination)

%hook TTMetalViewVP

- (void)didMoveToWindow {
    %orig;
    if (self.window && DKExpCurrentPrefs().optimizeRender) {
        if ([self.layer isKindOfClass:[CAMetalLayer class]]) {
            CAMetalLayer *metalLayer = (CAMetalLayer *)self.layer;
            metalLayer.presentsWithTransaction = NO;
            metalLayer.allowsNextDrawableTimeout = YES;
            metalLayer.opaque = YES;
            DKLogHookEvent(@"Experimental", @"TTMetalViewVP", @"Direct Metal Layer Optimization Applied");
        }
    }
}

%end

#pragma mark - 2. ProMotion 120Hz 极速触控响应 (Zero-Latency Scrolling)

%hook AWEFeedDataSafeTableView

- (void)didMoveToWindow {
    %orig;
    if (self.window && DKExpCurrentPrefs().proMotion) {
        for (UIGestureRecognizer *gesture in self.gestureRecognizers) {
            if ([gesture isKindOfClass:[UIPanGestureRecognizer class]]) {
                // 提升触控优先级，消除手势仲裁延迟
                gesture.delaysTouchesBegan = NO;
                gesture.delaysTouchesEnded = NO;
            }
        }
        DKLogHookEvent(@"Experimental", @"AWEFeedDataSafeTableView", @"ProMotion 120Hz Zero-Latency Gestures Bound");
    }
}

%end

#pragma mark - 3. 智能后台冻结与内存防杀 (Anti-Jetsam)

// 挂 UIApplication 的生命周期回调而非 AWEShellViewController：UIViewController
// 不会自动收到 applicationDidEnterBackground:，除非抖音自行实现并转发；
// 挂在 UIApplication 上才保证必达（与 MediaIsland / PiP 同一挂法，多层 hook 正常串联）。
%hook UIApplication

- (void)applicationDidEnterBackground:(UIApplication *)application {
    %orig;
    if (DKPrefBool(DKKeyBackgroundAntiJetsamEnabled)) {
        DKLogHookEvent(@"Experimental", @"AntiJetsam", @"Background cache trim triggered");
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            // 深度释放网络请求与临时缓存，降低内存水位
            [[NSURLCache sharedURLCache] removeAllCachedResponses];
            // 内存警告广播必须主线程 post（观察者可能碰 UIKit 对象）。
            dispatch_async(dispatch_get_main_queue(), ^{
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:UIApplicationDidReceiveMemoryWarningNotification
                                  object:nil];
            });
        });
    }
}

%end

static UIColor *DKExtractDominantColorFromImage(UIImage *image) {
    if (!image || !image.CGImage) return [UIColor colorWithRed:25.0/255.0 green:25.0/255.0 blue:25.0/255.0 alpha:1.0];
    CGImageRef cgImage = image.CGImage;
    size_t width = CGImageGetWidth(cgImage);
    size_t height = CGImageGetHeight(cgImage);
    if (width == 0 || height == 0) return [UIColor colorWithRed:25.0/255.0 green:25.0/255.0 blue:25.0/255.0 alpha:1.0];

    // 优化性能：极轻量 8x8 快速采样，杜绝多图滑动卡顿
    uint32_t pixels[8 * 8] = {0};
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, 8, 8, 8, 8 * 4, colorSpace, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colorSpace);
    if (!context) return [UIColor colorWithRed:25.0/255.0 green:25.0/255.0 blue:25.0/255.0 alpha:1.0];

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
    if (count == 0) return [UIColor colorWithRed:25.0/255.0 green:25.0/255.0 blue:25.0/255.0 alpha:1.0];

    CGFloat r = (CGFloat)(sumR / count) / 255.0;
    CGFloat g = (CGFloat)(sumG / count) / 255.0;
    CGFloat b = (CGFloat)(sumB / count) / 255.0;

    // 抖音官方质感深色调自适应算法：
    // 1. 保留画面的主体色相 (Hue)
    // 2. 饱和度 (Saturation) 范围放宽至 0.28 ~ 0.45，让绿色、暖色等画面主色调更加鲜明清晰
    // 3. 亮度 (Brightness) 调整在 0.14 ~ 0.22 之间，呈现纯正深色氛围底色
    UIColor *rawColor = [UIColor colorWithRed:r green:g blue:b alpha:1.0];
    CGFloat hue = 0, sat = 0, bri = 0, alp = 0;
    if ([rawColor getHue:&hue saturation:&sat brightness:&bri alpha:&alp]) {
        CGFloat clampedSat = MAX(0.20, MIN(sat * 0.75, 0.45)); // 保持适中饱和度，让自适应色彩鲜活可辨
        CGFloat clampedBri = 0.14 + 0.08 * MIN(bri, 1.0);      // 亮度维持在 14%~22% 的高级深色调区间
        return [UIColor colorWithHue:hue saturation:clampedSat brightness:clampedBri alpha:1.0];
    }

    // 兜底微混
    CGFloat baseGrey = 35.0 / 255.0;
    return [UIColor colorWithRed:baseGrey green:baseGrey blue:baseGrey alpha:1.0];
}

static UIImage *DKFindImageRecursivelyInView(UIView *view, NSInteger depth) {
    if (!view || depth > 6) return nil;
    if ([view isKindOfClass:[UIImageView class]]) {
        UIImage *img = ((UIImageView *)view).image;
        if (img && img.size.width > 50 && img.size.height > 50) return img;
    }
    for (UIView *sub in view.subviews) {
        UIImage *cand = DKFindImageRecursivelyInView(sub, depth + 1);
        if (cand) return cand;
    }
    return nil;
}

static BOOL DKIsDouyinAlreadyCustomColored(UIColor *color) {
    if (!color) return NO;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) return NO;
    if (a < 0.1) return NO;
    // 如果非纯黑/非深黑底色（亮度或三色通道有显著氛围色彩，即抖音官方已经给出了定制氛围背景），则判定抖音已变色
    CGFloat luma = 0.299 * r + 0.587 * g + 0.114 * b;
    return (luma > 0.12 && (fabs(r - g) > 0.03 || fabs(g - b) > 0.03 || luma > 0.20));
}

static UIColor *DKKnowledgeGradientNativeColor(UIView *view) {
    if (!view) return nil;
    if ([view.layer isKindOfClass:[CAGradientLayer class]]) {
        CAGradientLayer *gl = (CAGradientLayer *)view.layer;
        NSArray *colors = gl.colors;
        if (colors.count > 0) {
            id lastColorRef = colors.lastObject;
            if (lastColorRef) {
                UIColor *c = [UIColor colorWithCGColor:(__bridge CGColorRef)lastColorRef];
                if (DKIsDouyinAlreadyCustomColored(c)) {
                    return c;
                }
            }
        }
    }
    return nil;
}

static BOOL DKKnowledgeGradientHasNativeColor(UIView *view) {
    return DKKnowledgeGradientNativeColor(view) != nil;
}

static void DKApplyBackdropColorRecursively(UIView *view, UIColor *color, NSInteger depth) {
    if (!view || !color || depth > 8) return;
    NSString *cls = NSStringFromClass(view.class);
    // 覆盖所有非全屏图文/实况容器与适配器层
    if ([cls containsString:@"LivePhoto"] ||
        [cls containsString:@"AdapterCellView"] ||
        [cls containsString:@"ImageContentBackgroundColorView"] ||
        [cls containsString:@"DefaultContentCellView"] ||
        [cls containsString:@"fullscreenBackgroundView"]) {
        view.backgroundColor = color;
        view.accessibilityLabel = @"DKBackdropView";
    }
    // 隐藏 Cell 内部贴底的 280pt 黑色压暗层（AWEGradientView），消除图片底部与上方的色差黑块
    if ([cls isEqualToString:@"AWEGradientView"] || [cls containsString:@"AWEGradientView"]) {
        if (CGRectGetMinY(view.frame) > 400.0 || CGRectGetHeight(view.bounds) > 200.0) {
            view.hidden = YES;
        }
    }
    for (UIView *sub in view.subviews) {
        DKApplyBackdropColorRecursively(sub, color, depth + 1);
    }
}

static void DKHideVideoGradientsRecursively(UIView *view, Class gradientCls, NSInteger depth) {
    if (!view || depth > 8) return;
    if (gradientCls && [view isKindOfClass:gradientCls]) {
        if (!view.hidden && (CGRectGetMinY(view.frame) > 400.0 || CGRectGetHeight(view.bounds) > 200.0)) {
            view.hidden = YES;
        }
    }
    for (UIView *sub in view.subviews) {
        DKHideVideoGradientsRecursively(sub, gradientCls, depth + 1);
    }
}

// 判断当前视频控制器是否为纯横屏/非竖屏视频（画面宽高比显著大于竖屏，留有上下黑边）
static BOOL DKIsHorizontalVideo(AWEPlayVideoViewController *controller) {
    if (!controller) return NO;
    // 检查视频播放画面的尺寸/比例
    UIView *playerView = [controller respondsToSelector:@selector(playerView)] ? (UIView *)[controller performSelector:@selector(playerView)] : nil;
    if (playerView) {
        CGRect f = playerView.frame;
        if (f.size.width > 0 && f.size.height > 0) {
            // 横屏视频的宽度 >= 高度，或者高度明显小于屏幕高度（留黑边）
            if (f.size.width >= f.size.height || f.size.height < 650.0) {
                return YES;
            }
        }
    }
    // 检查 TTMetalViewVP 内部图层
    UIView *rootView = controller.viewIfLoaded;
    if (rootView) {
        for (UIView *sub in rootView.subviews) {
            if ([sub isKindOfClass:NSClassFromString(@"TTPlayerView")]) {
                for (UIView *metal in sub.subviews) {
                    if ([metal isKindOfClass:NSClassFromString(@"TTMetalViewVP")]) {
                        CGRect mf = metal.frame;
                        if (mf.size.height > 0 && mf.size.height < 600.0) {
                            return YES;
                        }
                    }
                }
            }
        }
    }
    // 兜底检查 model 分辨率宽高
    id awemeModel = [controller respondsToSelector:@selector(model)] ? [controller performSelector:@selector(model)] : nil;
    if (awemeModel && [awemeModel respondsToSelector:@selector(video)]) {
        id video = [awemeModel performSelector:@selector(video)];
        if (video && [video respondsToSelector:@selector(width)] && [video respondsToSelector:@selector(height)]) {
            CGFloat w = [[video performSelector:@selector(width)] doubleValue];
            CGFloat h = [[video performSelector:@selector(height)] doubleValue];
            if (w > 0 && h > 0 && w >= h) {
                return YES;
            }
        }
    }
    return NO;
}


%hook AWEAwemeModel

- (NSUInteger)awe_playerBackgroundViewShowType {
    DKExpPrefs p = DKExpCurrentPrefs();
    // 1. 如果 DYYY 已经配置了背景色，DYKiller 主动让出控制权，直接走原逻辑/DYYY逻辑
    if (p.hasDYYYBgColor) return %orig;
    // 2. 如果 DYKiller 开启了自定义背景色，激活抖音官方内置的 playerBackgroundView 渲染管线
    if (p.customBackdrop > 0) return 1;
    return %orig;
}

- (UIColor *)awe_smartBackgroundColor {
    DKExpPrefs p = DKExpCurrentPrefs();
    // 1. 如果 DYYY 已经配置了背景色，DYKiller 主动让出控制权
    if (p.hasDYYYBgColor) return %orig;

    // 2. 如果 DYKiller 开启了自定义背景色，使用官方通道返回背景颜色
    NSInteger style = p.customBackdrop;
    if (style == 1) {
        // 选项 1：优雅石墨深灰 (#191919)
        return [UIColor colorWithRed:25.0/255.0 green:25.0/255.0 blue:25.0/255.0 alpha:1.0];
    } else if (style == 2) {
        // 选项 2：主色自适应
        // 优先检查原生是否已有色彩
        UIColor *origColor = %orig;
        if (origColor && DKIsDouyinAlreadyCustomColored(origColor)) {
            return origColor;
        }
        // 如果原生未取色，提取封面主色
        UIImage *cover = nil;
        id video = [self respondsToSelector:@selector(video)] ? [self performSelector:@selector(video)] : nil;
        if (video && [video respondsToSelector:@selector(coverModel)]) {
            id coverModel = [video performSelector:@selector(coverModel)];
            // 尝试通过已缓存的图片提取
            if (coverModel && [coverModel respondsToSelector:@selector(image)]) {
                cover = (UIImage *)[coverModel performSelector:@selector(image)];
            }
        }
        if (cover) {
            UIColor *extracted = DKExtractDominantColorFromImage(cover);
            if (extracted) return extracted;
        }
        // 兜底返回深灰
        return [UIColor colorWithRed:25.0/255.0 green:25.0/255.0 blue:25.0/255.0 alpha:1.0];
    }
    return %orig;
}

%end

%hook AWEPlayVideoViewController

- (void)viewDidLayoutSubviews {
    %orig;
    if (DKExpCurrentPrefs().customBackdrop > 0) {
        UIView *canvas = self.viewIfLoaded;
        if (canvas) {
            static Class gradientCls;
            static dispatch_once_t once;
            dispatch_once(&once, ^{ gradientCls = NSClassFromString(@"AWEGradientView"); });
            DKHideVideoGradientsRecursively(canvas, gradientCls, 0);
        }
    }
}

%end

#pragma mark - 5. 同步 DYYY 文案缩放与排版至图文标题与同城/团购推荐卡片 (Sync Description & Rich Aweme Text Style)

%hook AWEPlayInteractionDescriptionLabel

- (void)layoutSubviews {
    %orig;
    DKExpPrefs p = DKExpCurrentPrefs();
    if (!p.hasDYYYDescScale) return;
    CGFloat scale = p.dyyyDescScale;
    for (UIView *sub in self.subviews) {
        if ([sub isKindOfClass:[UIButton class]] || [NSStringFromClass(sub.class) containsString:@"Button"] || [NSStringFromClass(sub.class) containsString:@"Expand"]) {
            if (CGAffineTransformEqualToTransform(sub.transform, CGAffineTransformIdentity)) {
                sub.transform = CGAffineTransformMakeScale(scale, scale);
            }
        }
    }
}

%end

// 针对图文作品标题/文案及同城卡片做 DYYY 字体缩放与颜色统一
%hook UIView

- (void)layoutSubviews {
    %orig;
    DKExpPrefs p = DKExpCurrentPrefs();
    if (!p.poiStyleUnified || !p.hasDYYYDescScale) return;
    NSString *cls = NSStringFromClass(self.class);
    if ([cls containsString:@"AWERichAwemeLifeCard"] ||
        [cls containsString:@"POICommentCard"] ||
        [cls containsString:@"POIRatingList"] ||
        [cls containsString:@"POIAnchor"] ||
        [cls containsString:@"AWERichAwemeLifeCardImageDescView"]) {

        CGFloat scale = p.dyyyDescScale;
        if (CGAffineTransformEqualToTransform(self.transform, CGAffineTransformIdentity)) {
            self.transform = CGAffineTransformMakeScale(scale, scale);
        }

        if (p.hasDYYYDescColor) {
            for (UIView *sub in self.subviews) {
                if ([sub isKindOfClass:[UILabel class]]) {
                    ((UILabel *)sub).alpha = 0.95;
                }
            }
        }
    }
}

%end

%end

%ctor {
    %init(DKExperimentalFeaturesGroup);
    
    DKSettingsRegister(DKKeyCustomBackdropColorStyle, ^AWESettingItemModel *{
        NSString *tip = @"【提示】若您在 DYYY 中配置了视频背景颜色，DYKiller 将自动让出控制权并优先遵循 DYYY 的配置。本功能默认关闭（系统默认）。";
        return DKSettingsWithInfo(DKMakeChoice(
            DKKeyCustomBackdropColorStyle,
            @"[实验性] 非全屏自定义背景",
            @[ @"系统默认（推荐，优先走 DYYY）", @"优雅深灰 (#191919)", @"视频主色自适应" ]
        ), tip);
    });

    DKSettingsRegister(DKKeyPOICommentStyleUnified, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyPOICommentStyleUnified,
            @"[实验性] 团购/POI推荐文案与DYYY统一",
            @"需 DYYY 已配置文案缩放；将同城团购、大家都在说及店铺推荐卡片同步为 DYYY 文案样式"
        );
    });


    DKSettingsRegister(DKKeyProMotionFluidScrollEnabled, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyProMotionFluidScrollEnabled,
            @"[实验性] ProMotion 120Hz 极速触控",
            @"消除短视频与列表滑动手势的仲裁等待与锁帧延迟，实现 120Hz 零延迟极速跟手"
        );
    });
    
    DKSettingsRegister(DKKeyBackgroundAntiJetsamEnabled, ^AWESettingItemModel *{
        return DKMakeSwitch(
            DKKeyBackgroundAntiJetsamEnabled,
            @"[实验性] 智能后台冻结与防杀",
            @"退后台时清理网络缓存并提示各模块释放内存，降低后台内存占用，减少被系统回收的概率"
        );
    });
}
