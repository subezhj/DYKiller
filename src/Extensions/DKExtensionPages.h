// Included only inside DKBuildMain.
    DKSettingsPage *custom = DKPage(@"自定义功能", @"ic_module_outlined_20", @[
        DKSection(@"左侧边栏", @[
            DKRow(DKKeyExtHideSidebarApps, @"ic_module_outlined_20"),
            DKRow(DKKeyExtHideSidebarUsers, @"ic_module_outlined_20"),
        ]),
        DKSection(@"视频右侧互动按钮", @[
            DKRow(DKKeyExtHideLikeButton, @"ic_module_outlined_20"),
            DKRow(DKKeyExtHideCommentButton, @"ic_module_outlined_20"),
            DKRow(DKKeyExtHideFavoriteButton, @"ic_module_outlined_20"),
            DKRow(DKKeyExtHideShareButton, @"ic_module_outlined_20"),
        ]),
        DKSection(@"只隐藏数字，保留按钮", @[
            DKRow(DKKeyExtHideLikeCount, @"ic_module_outlined_20"),
            DKRow(DKKeyExtHideCommentCount, @"ic_module_outlined_20"),
            DKRow(DKKeyExtHideFavoriteCount, @"ic_module_outlined_20"),
            DKRow(DKKeyExtHideShareCount, @"ic_module_outlined_20"),
        ]),
        DKSection(@"调试与抓包", @[
            DKRow(DKKeyNetworkLoggerEnabled, @"ic_module_outlined_20"),
        ]),
        DKSection(@"播放体验", @[
            DKRow(DKKeyHideNearbyCapsule, @"ic_module_outlined_20"),
            DKRow(DKKeyHideFollowingCapsule, @"ic_module_outlined_20"),
            DKRow(DKKeyHideMusicButtonText, @"ic_module_outlined_20"),
            DKRow(DKKeyTransparentMixBar, @"ic_module_outlined_20"),
            DKRow(DKKeyProfileHideVisitorGuide, @"ic_module_outlined_20"),
        ]),
        DKSection(@"评论区", @[
            DKRow(DKKeyCommentTopRadius, @"ic_module_outlined_20"),
        ]),
        DKSection(@"搜索与净化", @[
            DKRow(DKKeyHideSearchTrendingBoard, @"ic_module_outlined_20"),
            DKRow(DKKeyHideSearchRecommend, @"ic_module_outlined_20"),
        ]),
        DKSection(@"广告与资源过滤", @[
            DKRow(DKKeyBlockJunkResources, @"ic_module_outlined_20"),
            DKRow(DKKeyBlockHomePagePendants, @"ic_module_outlined_20"),
            DKRow(DKKeyBlockEcommerceMarketing, @"ic_module_outlined_20"),
            DKRow(DKKeyBlockLynxComponents, @"ic_module_outlined_20"),
            DKRow(DKKeyBlockMarketingLayers, @"ic_module_outlined_20"),
            DKRow(DKKeyHideFeedStickersAndWidgets, @"ic_module_outlined_20"),
        ]),
        DKSection(@"底栏", @[
            DKRow(DKKeyGlassTabBarAutoTint, @"ic_module_outlined_20"),
            DKRow(DKKeyInteractionBottomLiftOffset, @"ic_module_outlined_20"),
            DKRow(DKKeyHideBottomBar, @"ic_module_outlined_20"),
        ]),
        DKSection(@"视频与播放器", @[
            DKRow(DKKeyReadabilityTarget, @"ic_module_outlined_20"),
            DKRow(DKKeyVideoCaptionContrast, @"ic_module_outlined_20"),
            DKRow(DKKeyMetalSharpeningEnabled, @"ic_module_outlined_20"),
            DKRow(DKKeyMetalVibrantColorEnabled, @"ic_module_outlined_20"),
            DKRow(DKKeyZenFeedUIEnabled, @"ic_module_outlined_20"),
            DKRow(DKKeyKeepProgressInCleanMode, @"ic_module_outlined_20"),
            DKRow(DKKeyFluidGesturesEnabled, @"ic_module_outlined_20"),
            DKRow(DKKeyHideVideoProgress, @"ic_module_outlined_20"),
            DKRow(DKKeyForceNativeAVPlayer, @"ic_module_outlined_20"),
            DKRow(DKKeyOptimizeRenderPipeline, @"ic_module_outlined_20"),
        ]),
        DKSection(@"自适应与实验功能", @[
            DKRow(DKKeyCustomBackdropColorStyle, @"ic_module_outlined_20"),
            DKRow(DKKeyPOICommentStyleUnified, @"ic_module_outlined_20"),
            DKRow(DKKeyProMotionFluidScrollEnabled, @"ic_module_outlined_20"),
            DKRow(DKKeyBackgroundAntiJetsamEnabled, @"ic_module_outlined_20"),
        ]),
        DKSection(@"后台与画中画", @[
            DKRow(DKKeyMediaIslandEnabled, @"ic_module_outlined_20"),
            DKRow(DKKeyPiPQuickLaunchEnabled, @"ic_module_outlined_20"),
        ]),
    ]);

    DKSettingsPage *cooler = DKNotedPage(@"降温与减容", @"ic_fire_outlined_20", @"DYKillerPageCooler",
        @"所有子模块均支持独立开关，采用运行时动态查找，找不到目标类时自动跳过。安全保洁永久跳过未发布草稿（kAWEPublishLocalVideoStorageFolder）、登录态与 IM 数据。", @[
        DKSection(@"端侧 AI 与高频写盘", @[
            DKRow(DKKeyCoolerDisablePitaya, @"ic_module_outlined_20"),
            DKRow(DKKeyCoolerSilenceLocalLogs, @"ic_text_outlined_20"),
            DKRow(DKKeyCoolerFilterGeckoChannels, @"ic_funnel_outlined_20"),
            DKRow(DKKeyCoolerMiniPreload, @"ic_funnel_outlined_20"),
            DKRow(DKKeyCoolerFilterGrouponPreload, @"ic_bag_outlined_20"),
            DKRow(DKKeyCoolerBlockEffectSDK, @"ic_magic_outlined_20"),
        ]),
        DKSection(@"解码与预加载降温", @[
            DKRow(DKKeyCoolerPreferHardwareDecode, @"ic_fire_outlined_20"),
            DKRow(DKKeyCoolerLimitPreload, @"ic_speed_outlined_20"),
            DKRow(DKKeyCoolerPreloadDepth, @"ic_squaresplit_outlined_20"),
        ]),
        DKSection(@"沙盒缓存管理与诊断", @[
            DKRow(DKKeyCoolerCleanLogsTemp, @"ic_text_outlined_20"),
            DKRow(DKKeyCoolerCleanMediaCap, @"ic_memorycard_outlined_20"),
            DKRow(DKKeyCoolerCleanDeepAssets, @"ic_magic_outlined_20"),
            DKRow(DKKeyCoolerMiniCache, @"ic_magic_outlined_20"),
            DKRow(DKKeyCoolerAutoCleanStorage, @"ic_trash_outlined_20"),
            DKRow(DKKeyCoolerScanCache, @"ic_videosearch_outlined_20"),
            DKRow(DKKeyCoolerCleanNow, @"ic_trash_outlined_20"),
            DKRow(DKKeyCoolerCleanHistory, @"ic_text_outlined_20"),
        ]),
        DKSection(@"Gecko 动态资源管理（默认关闭）", @[
            DKRow(DKKeyCoolerGeckoMgrEnabled, @"ic_module_outlined_20"),
            DKRow(DKKeyCoolerGeckoCleanLive, @"ic_tv_outlined_20"),
            DKRow(DKKeyCoolerGeckoCleanMall, @"ic_bag_outlined_20"),
            DKRow(DKKeyCoolerGeckoCleanExpired, @"ic_trash_outlined_20"),
            DKRow(DKKeyCoolerGeckoLimitPreload, @"ic_funnel_outlined_20"),
            DKRow(DKKeyCoolerGeckoAutoManage, @"ic_gearsimplify_outlined_20"),
            DKRow(DKKeyCoolerGeckoThresholdMB, @"ic_memorycard_outlined_20"),
            DKRow(DKKeyCoolerGeckoScan, @"ic_videosearch_outlined_20"),
            DKRow(DKKeyCoolerGeckoCleanNow, @"ic_trash_outlined_20"),
            DKRow(DKKeyCoolerGeckoHistory, @"ic_text_outlined_20"),
        ]),
        DKSection(@"运行时诊断与性能采样", @[
            DKRow(DKKeyCoolerRuntimeStatus, @"ic_videosearch_outlined_20"),
            DKRow(DKKeyCoolerPerfProfiler, @"ic_speed_outlined_20"),
            DKRow(DKKeyCoolerPerfExport, @"ic_phonearrowup_outlined_20"),
        ]),
    ]);
