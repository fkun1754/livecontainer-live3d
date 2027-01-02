#import "L3DFloatingUI.h"
#import "L3DEngine.h"
#import "L3DCalibrationVC.h"
#import "L3DShenAICalibrationVC.h"
#import "L3DConnectSync.h"
#import "L3DPathAndHooks.h"

// ============================================================================
// MARK: - Pass-through Overlay Window (Non-blocking for Moonlight / App Touch)
// ============================================================================

@interface L3DOverlayRootVC : UIViewController
@property (nonatomic, weak) UIView *pillView;
@property (nonatomic, copy, nullable) void (^onLayoutUpdatedBlock)(void);
@property (nonatomic, strong) UILabel *eyeDistPill;
@property (nonatomic, strong) UILabel *eyeAlertBanner;
@end

@implementation L3DOverlayRootVC

// Tell third-party analytics swizzlers (e.g. com.zj.live3d SA_AutoTrackSwizzle) to ignore our overlay VC!
- (BOOL)sa_autoTrackPageIgnored {
    return YES;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    // Non-interactive top-right eye distance indicator (official k_show_eye_distance)
    self.eyeDistPill = [[UILabel alloc] init];
    self.eyeDistPill.userInteractionEnabled = NO;
    self.eyeDistPill.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.11 alpha:0.72];
    self.eyeDistPill.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:1.0];
    self.eyeDistPill.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    self.eyeDistPill.textAlignment = NSTextAlignmentCenter;
    self.eyeDistPill.layer.cornerRadius = 11;
    self.eyeDistPill.layer.borderWidth = 0.8;
    self.eyeDistPill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    self.eyeDistPill.clipsToBounds = YES;
    self.eyeDistPill.hidden = YES;
    [self.view addSubview:self.eyeDistPill];

    // Non-interactive top-center close distance warning (<300mm, official k_warning_distance)
    self.eyeAlertBanner = [[UILabel alloc] init];
    self.eyeAlertBanner.userInteractionEnabled = NO;
    self.eyeAlertBanner.text = @"观看距离过近，请保持 300mm 以上";
    self.eyeAlertBanner.backgroundColor = [UIColor colorWithRed:0.78 green:0.18 blue:0.18 alpha:0.88];
    self.eyeAlertBanner.textColor = [UIColor whiteColor];
    self.eyeAlertBanner.font = [UIFont boldSystemFontOfSize:12];
    self.eyeAlertBanner.textAlignment = NSTextAlignmentCenter;
    self.eyeAlertBanner.layer.cornerRadius = 12;
    self.eyeAlertBanner.clipsToBounds = YES;
    self.eyeAlertBanner.hidden = YES;
    [self.view addSubview:self.eyeAlertBanner];
}

- (BOOL)prefersStatusBarHidden {
    return NO;
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    UIViewController *cur = self.presentedViewController;
    while (cur.presentedViewController) {
        cur = cur.presentedViewController;
    }
    if (cur) {
        return [cur supportedInterfaceOrientations];
    }
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    __weak L3DOverlayRootVC *weakSelf = self;
    [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext>  _Nonnull context) {
        L3DRefreshCachedScreenOrientation();
        if (weakSelf.onLayoutUpdatedBlock) {
            weakSelf.onLayoutUpdatedBlock();
        }
    }];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    L3DRefreshCachedScreenOrientation();
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;

    if (self.onLayoutUpdatedBlock) {
        self.onLayoutUpdatedBlock();
    }

    CGFloat topY = MAX(10.0, safe.top + 6.0);
    CGFloat leftInset = MAX(14.0, safe.left + 10.0);
    CGFloat rightInset = MAX(14.0, safe.right + 10.0);
    CGFloat pillW = 82.0;
    self.eyeDistPill.frame = CGRectMake(MAX(leftInset, b.size.width - rightInset - pillW), topY, pillW, 22.0);

    CGFloat maxBannerW = MAX(120.0, b.size.width - leftInset - rightInset);
    CGFloat bannerW = MIN(236.0, maxBannerW);
    CGFloat bannerY = (b.size.width < 520.0) ? (topY + 28.0) : topY;
    CGFloat bannerX = round(leftInset + (maxBannerW - bannerW) * 0.5);
    self.eyeAlertBanner.frame = CGRectMake(bannerX, bannerY, bannerW, 26.0);
}

@end

@interface L3DOverlayWindow : UIWindow
@property (nonatomic, weak) UIView *interactiveView;
@end

@implementation L3DOverlayWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.rootViewController.presentedViewController != nil) {
        return [super hitTest:point withEvent:event];
    }
    if (self.interactiveView && !self.interactiveView.hidden && self.interactiveView.alpha > 0.01) {
        CGPoint localPt = [self convertPoint:point toView:self.interactiveView];
        if ([self.interactiveView pointInside:localPt withEvent:event]) {
            UIView *hit = [self.interactiveView hitTest:localPt withEvent:event];
            return hit ?: self.interactiveView;
        }
    }
    return nil;
}

@end

// ============================================================================
// MARK: - Clean Official 3D Settings Drawer (Landscape Right-Drawer / Portrait Sheet)
// ============================================================================

static float sL3DVrRatioX = 0.0f;
static float sL3DVrRatioY = 0.0f;
static float sL3DVrFov = 80.0f;

@interface L3DControlSheetVC : UIViewController
@property (nonatomic, strong) UIView *backdropView;
@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *contentStack;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *landscapeConstraints;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *portraitConstraints;
@property (nonatomic, assign) NSInteger lastLayoutOrientationState;

@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *orientationWarnLabel;
@property (nonatomic, strong) UISegmentedControl *displaySeg;
@property (nonatomic, strong) NSMutableArray<UIButton *> *sourceButtons;
@property (nonatomic, strong) UIStackView *vrControlsStack;
@property (nonatomic, strong) UILabel *vrStateLabel;
@property (nonatomic, strong) UISlider *vrFovSlider;
@property (nonatomic, strong) UISegmentedControl *scaleSeg;
@property (nonatomic, strong) UIView *fullWidthZoom2xRow;
@property (nonatomic, strong) UISwitch *fullWidthZoom2xSwitch;
@property (nonatomic, strong) UISwitch *swapEyesSwitch;
@property (nonatomic, strong) UISwitch *plusModeSwitch;
@property (nonatomic, strong) UISwitch *autoStopSwitch;
@property (nonatomic, strong) UILabel *depthStrengthLabel;
@property (nonatomic, strong) UISlider *depthStrengthSlider;
@property (nonatomic, strong) UILabel *brightnessBoostLabel;
@property (nonatomic, strong) UISlider *brightnessBoostSlider;
@property (nonatomic, strong) UISwitch *autoBrightnessSwitch;
@property (nonatomic, strong) UISwitch *eyeTrackSwitch;
@property (nonatomic, strong) UISwitch *eyeDistSwitch;
@property (nonatomic, strong) UISwitch *eyeAlertSwitch;
@property (nonatomic, strong) UIButton *filmBrandMenuBtn;
@property (nonatomic, assign) BOOL didPromptInitialFilmBrand;
@property (nonatomic, strong) UILabel *filmBrandHintLabel;
@property (nonatomic, strong) UIButton *autoCalibBtn;
@property (nonatomic, strong) UIButton *manualCalibBtn;
@property (nonatomic, strong) UIButton *officialSyncBtn;
@property (nonatomic, strong, nullable) NSTimer *statusTimer;
@property (nonatomic, assign) BOOL isLaunchingCalib;
@property (nonatomic, assign) BOOL didFireDismissBlock;
@property (nonatomic, weak, nullable) UIWindow *prevHostKeyWindow;
@property (nonatomic, copy, nullable) void (^onHidePillBlock)(void);
@property (nonatomic, copy, nullable) void (^onDismissBlock)(void);
@end

@implementation L3DControlSheetVC

- (instancetype)init {
    self = [super init];
    if (self) {
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
        _sourceButtons = [NSMutableArray array];
        _lastLayoutOrientationState = -1;
    }
    return self;
}

- (void)dealloc {
    [_statusTimer invalidate];
    _statusTimer = nil;
}

- (BOOL)prefersStatusBarHidden { return YES; }

- (BOOL)sa_autoTrackPageIgnored { return YES; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    // Light tap-outside backdrop (keeps live video bright and visible on the left!)
    self.backdropView = [[UIView alloc] init];
    self.backdropView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.10];
    self.backdropView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.backdropView];
    [NSLayoutConstraint activateConstraints:@[
        [self.backdropView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.backdropView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.backdropView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.backdropView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];
    UITapGestureRecognizer *bgTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onClose)];
    [self.backdropView addGestureRecognizer:bgTap];

    // Drawer panel
    self.panelView = [[UIView alloc] init];
    self.panelView.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.10 alpha:0.96];
    self.panelView.layer.cornerRadius = 18;
    self.panelView.layer.borderWidth = 1.0;
    self.panelView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
    self.panelView.clipsToBounds = YES;
    self.panelView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.panelView];

    self.landscapeConstraints = @[
        [self.panelView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [self.panelView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8],
        [self.panelView.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-8],
        [self.panelView.widthAnchor constraintEqualToConstant:356],
    ];
    self.portraitConstraints = @[
        [self.panelView.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:10],
        [self.panelView.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-10],
        [self.panelView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-10],
        [self.panelView.heightAnchor constraintEqualToAnchor:self.view.heightAnchor multiplier:0.78],
    ];

    // Header
    UIView *header = [[UIView alloc] init];
    header.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [self.panelView addSubview:header];

    UILabel *titleLbl = [[UILabel alloc] init];
    titleLbl.text = [NSString stringWithFormat:@"Live3D 控制台 %@", L3D_MODULE_VERSION];
    titleLbl.textColor = [UIColor whiteColor];
    titleLbl.font = [UIFont boldSystemFontOfSize:16];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:titleLbl];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [closeBtn setTitle:@"完成" forState:UIControlStateNormal];
    [closeBtn setTitleColor:[UIColor colorWithRed:0.25 green:0.85 blue:0.98 alpha:1.0] forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:closeBtn];

    // ScrollView
    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.showsVerticalScrollIndicator = YES;
    self.scrollView.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.panelView addSubview:self.scrollView];

    self.contentStack = [[UIStackView alloc] init];
    self.contentStack.axis = UILayoutConstraintAxisVertical;
    self.contentStack.spacing = 12;
    self.contentStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:self.contentStack];

    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:self.panelView.topAnchor],
        [header.leadingAnchor constraintEqualToAnchor:self.panelView.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:self.panelView.trailingAnchor],
        [header.heightAnchor constraintEqualToConstant:48],

        [titleLbl.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [titleLbl.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-14],
        [closeBtn.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [closeBtn.heightAnchor constraintEqualToConstant:40],

        [self.scrollView.topAnchor constraintEqualToAnchor:header.bottomAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.panelView.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.panelView.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.panelView.bottomAnchor],

        [self.contentStack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:12],
        [self.contentStack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-20],
        [self.contentStack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:14],
        [self.contentStack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-14],
    ]];

    [self buildControls];
    [self syncFromEngine];
    [self updateOrientationLayout];
    [self refreshStatus];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self syncFromEngine];
    [self refreshStatus];
    if (!self.statusTimer) {
        __weak L3DControlSheetVC *weakSelf = self;
        self.statusTimer = [NSTimer scheduledTimerWithTimeInterval:0.6 repeats:YES block:^(NSTimer * _Nonnull timer) {
            L3DControlSheetVC *strongSelf = weakSelf;
            if (!strongSelf) {
                [timer invalidate];
                return;
            }
            [strongSelf refreshStatus];
        }];
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.presentedViewController == nil && self.prevHostKeyWindow != nil) {
        [self restorePrevHostKeyWindowIfNeeded];
    }
    if (![L3DEngine shared].filmBrandConfirmed && !self.didPromptInitialFilmBrand && self.presentedViewController == nil) {
        self.didPromptInitialFilmBrand = YES;
        [self presentFilmBrandMenuForFirstTime:YES];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.statusTimer invalidate];
    self.statusTimer = nil;
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || self.presentingViewController == nil) {
        [self restorePrevHostKeyWindowIfNeeded];
        if (!self.didFireDismissBlock && self.onDismissBlock) {
            self.didFireDismissBlock = YES;
            self.onDismissBlock();
        }
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateOrientationLayout];
}

- (void)updateOrientationLayout {
    if (self.view.bounds.size.width <= 0.0 || self.view.bounds.size.height <= 0.0) return;
    NSInteger state = (self.view.bounds.size.width > self.view.bounds.size.height) ? 1 : 0;
    if (state == self.lastLayoutOrientationState) return;
    self.lastLayoutOrientationState = state;
    if (state == 1) {
        [NSLayoutConstraint deactivateConstraints:self.portraitConstraints];
        [NSLayoutConstraint activateConstraints:self.landscapeConstraints];
    } else {
        [NSLayoutConstraint deactivateConstraints:self.landscapeConstraints];
        [NSLayoutConstraint activateConstraints:self.portraitConstraints];
    }
}

// MARK: - UI Builders

- (void)addSectionHeader:(NSString *)title {
    UILabel *l = [[UILabel alloc] init];
    l.text = title;
    l.textColor = [UIColor colorWithRed:0.38 green:0.85 blue:0.98 alpha:1.0];
    l.font = [UIFont boldSystemFontOfSize:12];
    [self.contentStack addArrangedSubview:l];
}

- (UIView *)makeCardWithStack:(UIStackView **)outStack {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    card.layer.cornerRadius = 12;
    UIStackView *st = [[UIStackView alloc] init];
    st.axis = UILayoutConstraintAxisVertical;
    st.spacing = 10;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:st];
    [NSLayoutConstraint activateConstraints:@[
        [st.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [st.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
        [st.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [st.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
    ]];
    [self.contentStack addArrangedSubview:card];
    if (outStack) *outStack = st;
    return card;
}

- (UISegmentedControl *)addSegmentedTo:(UIStackView *)stack title:(NSString *)title items:(NSArray<NSString *> *)items action:(SEL)sel {
    UILabel *l = [[UILabel alloc] init];
    l.text = title;
    l.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];

    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
    seg.selectedSegmentTintColor = [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:1.0];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor whiteColor]} forState:UIControlStateSelected];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.80 alpha:1.0]} forState:UIControlStateNormal];
    [seg addTarget:self action:sel forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:l];
    [stack addArrangedSubview:seg];
    return seg;
}

- (UISwitch *)addSwitchTo:(UIStackView *)stack title:(NSString *)title subtitle:(nullable NSString *)sub action:(SEL)sel {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 8;

    UIStackView *labels = [[UIStackView alloc] init];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 2;
    UILabel *l = [[UILabel alloc] init];
    l.text = title;
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [labels addArrangedSubview:l];
    if (sub.length) {
        UILabel *sl = [[UILabel alloc] init];
        sl.text = sub;
        sl.textColor = [UIColor colorWithWhite:0.64 alpha:1.0];
        sl.font = [UIFont systemFontOfSize:11];
        sl.numberOfLines = 0;
        [labels addArrangedSubview:sl];
    }

    UISwitch *sw = [[UISwitch alloc] init];
    sw.onTintColor = [UIColor colorWithRed:0.14 green:0.72 blue:0.86 alpha:1.0];
    [sw addTarget:self action:sel forControlEvents:UIControlEventValueChanged];

    [row addArrangedSubview:labels];
    [row addArrangedSubview:sw];
    [stack addArrangedSubview:row];
    return sw;
}

- (UIButton *)makePillButton:(NSString *)title color:(UIColor *)color tag:(NSInteger)tag action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    b.backgroundColor = color;
    b.layer.cornerRadius = 8;
    b.tag = tag;
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:40].active = YES;
    b.contentEdgeInsets = UIEdgeInsetsMake(8, 6, 8, 6);
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

// MARK: - Controls (Official User-Facing Controls + Left/Right Eye Swap)

- (void)buildControls {
    // 0. Live Status Card
    UIStackView *s0 = nil;
    [self makeCardWithStack:&s0];
    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.statusLabel.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    self.statusLabel.numberOfLines = 0;
    [s0 addArrangedSubview:self.statusLabel];

    self.orientationWarnLabel = [[UILabel alloc] init];
    self.orientationWarnLabel.text = @"反向横屏：已启用 180° 光学对称眼追与相位校正";
    self.orientationWarnLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    self.orientationWarnLabel.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:0.95];
    self.orientationWarnLabel.numberOfLines = 0;
    self.orientationWarnLabel.hidden = YES;
    [s0 addArrangedSubview:self.orientationWarnLabel];

    // 1. Display, Source Formats, Scale Mode, Left/Right Eye Swap
    [self addSectionHeader:@"显示与片源格式"];
    UIStackView *s1 = nil;
    [self makeCardWithStack:&s1];

    self.displaySeg = [self addSegmentedTo:s1 title:@"显示模式" items:@[@"2D 原画", @"3D 合成"] action:@selector(onDisplayChanged:)];

    UILabel *srcLbl = [[UILabel alloc] init];
    srcLbl.text = @"片源格式";
    srcLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    srcLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [s1 addArrangedSubview:srcLbl];

    NSArray<NSArray<NSDictionary *> *> *rows = @[
        @[
            @{@"t": @"2D 转 3D", @"v": @(L3DSourceFormat2D)},
            @{@"t": @"3D 左右", @"v": @(L3DSourceFormatLR)},
            @{@"t": @"3D 上下", @"v": @(L3DSourceFormatTB)},
        ],
        @[
            @{@"t": @"VR 180 上下", @"v": @(L3DSourceFormatVR180TB)},
            @{@"t": @"VR 180 左右", @"v": @(L3DSourceFormatVR180LR)},
        ],
        @[
            @{@"t": @"VR 360 上下", @"v": @(L3DSourceFormatVR360TB)},
            @{@"t": @"VR 360 左右", @"v": @(L3DSourceFormatVR360LR)},
        ],
    ];
    for (NSArray<NSDictionary *> *r in rows) {
        UIStackView *h = [[UIStackView alloc] init];
        h.axis = UILayoutConstraintAxisHorizontal;
        h.spacing = 6;
        h.distribution = UIStackViewDistributionFillEqually;
        for (NSDictionary *item in r) {
            UIButton *b = [self makePillButton:item[@"t"]
                                         color:[UIColor colorWithWhite:1.0 alpha:0.12]
                                           tag:[item[@"v"] integerValue]
                                        action:@selector(onSourceBtnTap:)];
            [self.sourceButtons addObject:b];
            [h addArrangedSubview:b];
        }
        [s1 addArrangedSubview:h];
    }

    // Compact VR 180/360 view controls (shown only when a panorama format is active)
    self.vrControlsStack = [[UIStackView alloc] init];
    self.vrControlsStack.axis = UILayoutConstraintAxisVertical;
    self.vrControlsStack.spacing = 8;
    self.vrControlsStack.hidden = YES;

    UIStackView *vrHeader = [[UIStackView alloc] init];
    vrHeader.axis = UILayoutConstraintAxisHorizontal;
    vrHeader.alignment = UIStackViewAlignmentCenter;
    UILabel *vrTitle = [[UILabel alloc] init];
    vrTitle.text = @"VR 视角控制";
    vrTitle.textColor = [UIColor whiteColor];
    vrTitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.vrStateLabel = [[UILabel alloc] init];
    self.vrStateLabel.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:1.0];
    self.vrStateLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.vrStateLabel.textAlignment = NSTextAlignmentRight;
    [vrHeader addArrangedSubview:vrTitle];
    [vrHeader addArrangedSubview:self.vrStateLabel];
    [self.vrControlsStack addArrangedSubview:vrHeader];

    UIStackView *vrStepRow = [[UIStackView alloc] init];
    vrStepRow.axis = UILayoutConstraintAxisHorizontal;
    vrStepRow.spacing = 6;
    vrStepRow.distribution = UIStackViewDistributionFillEqually;
    UIColor *vrBtnCol = [UIColor colorWithWhite:1.0 alpha:0.14];
    [vrStepRow addArrangedSubview:[self makePillButton:@"左转" color:vrBtnCol tag:1 action:@selector(onVRStepTap:)]];
    [vrStepRow addArrangedSubview:[self makePillButton:@"右转" color:vrBtnCol tag:2 action:@selector(onVRStepTap:)]];
    [vrStepRow addArrangedSubview:[self makePillButton:@"上仰" color:vrBtnCol tag:3 action:@selector(onVRStepTap:)]];
    [vrStepRow addArrangedSubview:[self makePillButton:@"下俯" color:vrBtnCol tag:4 action:@selector(onVRStepTap:)]];
    [self.vrControlsStack addArrangedSubview:vrStepRow];

    UIStackView *vrFovRow = [[UIStackView alloc] init];
    vrFovRow.axis = UILayoutConstraintAxisHorizontal;
    vrFovRow.spacing = 8;
    vrFovRow.alignment = UIStackViewAlignmentCenter;
    UILabel *fovLbl = [[UILabel alloc] init];
    fovLbl.text = @"FOV";
    fovLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    fovLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    [fovLbl setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    self.vrFovSlider = [[UISlider alloc] init];
    self.vrFovSlider.minimumValue = 40.0f;
    self.vrFovSlider.maximumValue = 115.0f;
    self.vrFovSlider.minimumTrackTintColor = [UIColor colorWithRed:0.14 green:0.72 blue:0.86 alpha:1.0];
    [self.vrFovSlider addTarget:self action:@selector(onVRFovChanged:) forControlEvents:UIControlEventValueChanged];
    UIButton *vrResetBtn = [self makePillButton:@"重置 VR 视角" color:[UIColor colorWithWhite:1.0 alpha:0.16] tag:0 action:@selector(onVRResetTap)];
    [vrResetBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    vrResetBtn.contentEdgeInsets = UIEdgeInsetsMake(6, 10, 6, 10);
    [vrFovRow addArrangedSubview:fovLbl];
    [vrFovRow addArrangedSubview:self.vrFovSlider];
    [vrFovRow addArrangedSubview:vrResetBtn];
    [self.vrControlsStack addArrangedSubview:vrFovRow];

    [s1 addArrangedSubview:self.vrControlsStack];

    // Exact official order: 0=满屏, 1=标准, 2=3D全宽
    self.scaleSeg = [self addSegmentedTo:s1 title:@"画面比例" items:@[@"满屏", @"标准", @"3D 全宽"] action:@selector(onScaleChanged:)];
    self.fullWidthZoom2xSwitch = [self addSwitchTo:s1
                                             title:@"画面放大两倍"
                                          subtitle:@"3D 全宽模式下按原比例居中放大 2 倍"
                                            action:@selector(onFullWidthZoom2xChanged:)];
    self.fullWidthZoom2xRow = self.fullWidthZoom2xSwitch.superview;
    self.swapEyesSwitch = [self addSwitchTo:s1 title:@"左右眼交换" subtitle:@"立体景深反转或交叉眼片源时开启" action:@selector(onSwapEyesChanged:)];
    self.plusModeSwitch = [self addSwitchTo:s1 title:@"抑制串扰" subtitle:@"抑制左右眼串扰重影（开启后亮度会略微降低）" action:@selector(onPlusModeChanged:)];
    self.autoStopSwitch = [self addSwitchTo:s1 title:@"无画面自动关闭 3D" subtitle:@"退出可合成画面后自动关闭合成（关闭则默认保持合成）" action:@selector(onAutoStopChanged:)];

    // AI 2D->3D Depth Strength slider (0.5 .. 5.0)
    UIStackView *dsHeader = [[UIStackView alloc] init];
    dsHeader.axis = UILayoutConstraintAxisHorizontal;
    dsHeader.alignment = UIStackViewAlignmentCenter;
    UILabel *dsTitle = [[UILabel alloc] init];
    dsTitle.text = @"AI 深度强度";
    dsTitle.textColor = [UIColor whiteColor];
    dsTitle.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    self.depthStrengthLabel = [[UILabel alloc] init];
    self.depthStrengthLabel.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:1.0];
    self.depthStrengthLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    self.depthStrengthLabel.textAlignment = NSTextAlignmentRight;
    [dsHeader addArrangedSubview:dsTitle];
    [dsHeader addArrangedSubview:self.depthStrengthLabel];
    [s1 addArrangedSubview:dsHeader];

    self.depthStrengthSlider = [[UISlider alloc] init];
    self.depthStrengthSlider.minimumValue = 0.5f;
    self.depthStrengthSlider.maximumValue = 10.0f;
    self.depthStrengthSlider.minimumTrackTintColor = [UIColor colorWithRed:0.14 green:0.72 blue:0.86 alpha:1.0];
    [self.depthStrengthSlider addTarget:self action:@selector(onDepthStrengthChanged:) forControlEvents:UIControlEventValueChanged];
    [self.depthStrengthSlider addTarget:self action:@selector(onDepthStrengthCommit:) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    [s1 addArrangedSubview:self.depthStrengthSlider];

    // 1.5. Brightness Optimization
    [self addSectionHeader:@"亮度优化"];
    UIStackView *sBright = nil;
    [self makeCardWithStack:&sBright];

    UIStackView *bbHeader = [[UIStackView alloc] init];
    bbHeader.axis = UILayoutConstraintAxisHorizontal;
    bbHeader.alignment = UIStackViewAlignmentCenter;
    UILabel *bbTitle = [[UILabel alloc] init];
    bbTitle.text = @"亮度补偿";
    bbTitle.textColor = [UIColor whiteColor];
    bbTitle.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    self.brightnessBoostLabel = [[UILabel alloc] init];
    self.brightnessBoostLabel.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:1.0];
    self.brightnessBoostLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    self.brightnessBoostLabel.textAlignment = NSTextAlignmentRight;
    [bbHeader addArrangedSubview:bbTitle];
    [bbHeader addArrangedSubview:self.brightnessBoostLabel];
    [sBright addArrangedSubview:bbHeader];

    self.brightnessBoostSlider = [[UISlider alloc] init];
    self.brightnessBoostSlider.minimumValue = 1.0f;
    self.brightnessBoostSlider.maximumValue = 1.25f;
    self.brightnessBoostSlider.minimumTrackTintColor = [UIColor colorWithRed:0.14 green:0.72 blue:0.86 alpha:1.0];
    [self.brightnessBoostSlider addTarget:self action:@selector(onBrightnessBoostChanged:) forControlEvents:UIControlEventValueChanged];
    [self.brightnessBoostSlider addTarget:self action:@selector(onBrightnessBoostCommit:) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    [sBright addArrangedSubview:self.brightnessBoostSlider];

    self.autoBrightnessSwitch = [self addSwitchTo:sBright
                                            title:@"自动提亮背光"
                                         subtitle:@"开启 3D 合成时自动提高屏幕亮度，关闭后恢复原亮度"
                                           action:@selector(onAutoBrightnessChanged:)];

    // 2. Eye Tracking Options
    [self addSectionHeader:@"人眼追踪"];
    UIStackView *s2 = nil;
    [self makeCardWithStack:&s2];
    self.eyeTrackSwitch = [self addSwitchTo:s2 title:@"人眼跟踪" subtitle:@"前置摄像头实时追踪双眼位置与距离" action:@selector(onEyeTrackChanged:)];
    self.eyeDistSwitch  = [self addSwitchTo:s2 title:@"显示人眼距离" subtitle:@"在屏幕右上角显示实时观看距离 (mm)" action:@selector(onEyeDistChanged:)];
    self.eyeAlertSwitch = [self addSwitchTo:s2 title:@"距离过近提醒" subtitle:@"观看距离小于 300mm 时显示提示条" action:@selector(onEyeAlertChanged:)];

    // 3. Calibration & Parameter Sync (Select Film Brand / App First)
    [self addSectionHeader:@"光栅校准与全局参数"];
    UIStackView *s4 = nil;
    [self makeCardWithStack:&s4];

    self.filmBrandMenuBtn = [self makePillButton:@"3D 膜厂家：3D饭 (立体通)  ›"
                                           color:[UIColor colorWithWhite:1.0 alpha:0.16]
                                             tag:0
                                          action:@selector(onOpenFilmBrandMenu)];
    self.filmBrandMenuBtn.titleLabel.adjustsFontSizeToFitWidth = YES;
    self.filmBrandMenuBtn.titleLabel.minimumScaleFactor = 0.85;
    [s4 addArrangedSubview:self.filmBrandMenuBtn];

    self.filmBrandHintLabel = [[UILabel alloc] init];
    self.filmBrandHintLabel.font = [UIFont systemFontOfSize:11];
    self.filmBrandHintLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    self.filmBrandHintLabel.numberOfLines = 0;
    [s4 addArrangedSubview:self.filmBrandHintLabel];

    UIStackView *calRow = [[UIStackView alloc] init];
    calRow.axis = UILayoutConstraintAxisHorizontal;
    calRow.spacing = 6;
    calRow.distribution = UIStackViewDistributionFillEqually;
    self.autoCalibBtn = [self makePillButton:@"自动校准" color:[UIColor systemIndigoColor] tag:0 action:@selector(onOpenAutoCalib)];
    self.manualCalibBtn = [self makePillButton:@"手动校准" color:[UIColor systemBlueColor] tag:0 action:@selector(onOpenManualCalib)];
    self.officialSyncBtn = [self makePillButton:@"官方同步" color:[UIColor systemTealColor] tag:0 action:@selector(onOfficialSync)];
    [calRow addArrangedSubview:self.autoCalibBtn];
    [calRow addArrangedSubview:self.manualCalibBtn];
    [calRow addArrangedSubview:self.officialSyncBtn];
    [s4 addArrangedSubview:calRow];

    UIStackView *ioRow = [[UIStackView alloc] init];
    ioRow.axis = UILayoutConstraintAxisHorizontal;
    ioRow.spacing = 6;
    ioRow.distribution = UIStackViewDistributionFillEqually;
    [ioRow addArrangedSubview:[self makePillButton:@"复制参数" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onExportParams)]];
    [ioRow addArrangedSubview:[self makePillButton:@"粘贴参数" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onImportParams)]];
    [ioRow addArrangedSubview:[self makePillButton:@"3D 截屏" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onScreenshot)]];
    [s4 addArrangedSubview:ioRow];

    UIStackView *labRow = [[UIStackView alloc] init];
    labRow.axis = UILayoutConstraintAxisHorizontal;
    labRow.spacing = 6;
    labRow.distribution = UIStackViewDistributionFillEqually;
    [labRow addArrangedSubview:[self makePillButton:@"光学参数报告" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onShowOpticalReport)]];
    [labRow addArrangedSubview:[self makePillButton:@"重置校准" color:[UIColor colorWithRed:0.65 green:0.18 blue:0.20 alpha:0.9] tag:0 action:@selector(onResetCalib)]];
    [s4 addArrangedSubview:labRow];

    // 4. Floating Pill Visibility
    UIButton *hidePillBtn = [self makePillButton:@"隐藏悬浮球（三指双击呼出）"
                                           color:[UIColor colorWithWhite:1.0 alpha:0.10]
                                             tag:0
                                          action:@selector(onHidePill)];
    [self.contentStack addArrangedSubview:hidePillBtn];
}

- (void)refreshFilmBrandUI {
    L3DEngine *e = [L3DEngine shared];
    BOOL isShenAI = (e.filmBrand == L3DFilmBrandShenAI);
    NSString *brandName = [L3DEngine nameForFilmBrand:e.filmBrand];
    NSString *btnTitle = e.filmBrandRestartPending
        ? [NSString stringWithFormat:@"3D 膜厂家：%@（需重启生效） ›", brandName]
        : [NSString stringWithFormat:@"3D 膜厂家：%@  ›", brandName];
    [self.filmBrandMenuBtn setTitle:btnTitle forState:UIControlStateNormal];

    [self.manualCalibBtn setTitle:@"手动校准" forState:UIControlStateNormal];
    self.autoCalibBtn.alpha = 1.0;

    if (e.filmBrandRestartPending) {
        self.filmBrandHintLabel.textColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.32 alpha:1.0];
        self.filmBrandHintLabel.text = [NSString stringWithFormat:@"已切换目标膜厂为 %@，当前进程仍运行 %@，请重启当前 App 使新膜厂生效。",
                                        brandName, [L3DEngine nameForFilmBrand:e.activeSessionFilmBrand]];
    } else {
        self.filmBrandHintLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
        if (isShenAI) {
            BOOL hasParams = [e isCalibratedForBrand:L3DFilmBrandShenAI];
            self.filmBrandHintLabel.text = hasParams
                ? @"当前已选深AI幻境 (ptcore)：已校准，支持内置自动/手动校准与官方 深AI幻境 同步。"
                : @"当前已选深AI幻境 (ptcore)：未校准，支持内置自动/手动校准，也可点「官方同步」读取官方参数。";
        } else {
            BOOL hasParams = [e isCalibratedForBrand:L3DFilmBrand3DFan];
            self.filmBrandHintLabel.text = hasParams
                ? @"当前已选 3D饭 (S3dapi)：已校准，支持内置自动/手动校准与官方 3D饭 同步。"
                : @"当前已选 3D饭 (S3dapi)：未校准，可点「官方同步」拉取 3D饭 参数或直接内置校准。";
        }
    }
}

- (void)syncFromEngine {
    L3DEngine *e = [L3DEngine shared];
    self.displaySeg.selectedSegmentIndex = (NSInteger)e.displayFormat;
    [self refreshFilmBrandUI];
    self.scaleSeg.selectedSegmentIndex = MAX(0, MIN(2, (NSInteger)e.scaleMode));
    self.fullWidthZoom2xSwitch.on = e.fullWidthZoom2x;
    self.fullWidthZoom2xRow.hidden = (e.scaleMode != L3DScaleModeFullWidth);
    self.swapEyesSwitch.on = e.swapEyes;
    self.plusModeSwitch.on = e.plusModeEnabled;
    self.autoStopSwitch.on = e.autoStopWhenNoSurface;
    self.depthStrengthSlider.value = MAX(0.5f, MIN(10.0f, e.aiDepthStrength));
    self.depthStrengthLabel.text = [NSString stringWithFormat:@"%.1fx / 10.0", self.depthStrengthSlider.value];
    float boost = fmaxf(1.0f, fminf(1.25f, e.brightnessBoost));
    self.brightnessBoostSlider.value = boost;
    self.brightnessBoostLabel.text = [self formattedBrightnessBoost:boost];
    self.autoBrightnessSwitch.on = e.autoBrightnessEnabled;
    self.eyeTrackSwitch.on = e.eyeTrackingEnabled;
    self.eyeDistSwitch.on = e.showEyeDistance;
    self.eyeAlertSwitch.on = e.showEyeDistanceAlert;
    self.vrControlsStack.hidden = !e.isPanoramaFormat;
    self.vrFovSlider.value = MAX(40.0f, MIN(115.0f, sL3DVrFov));
    [self refreshVRReadout];
    [self refreshSourceButtonHighlights];
}

- (void)refreshVRReadout {
    int yawDeg = (int)roundf(sL3DVrRatioY * (180.0f / (float)M_PI));
    int pitchDeg = (int)roundf(sL3DVrRatioX * (180.0f / (float)M_PI));
    int fovDeg = (int)roundf(sL3DVrFov);
    self.vrStateLabel.text = [NSString stringWithFormat:@"FOV %d°  偏航 %d°  俯仰 %d°", fovDeg, yawDeg, pitchDeg];
}

- (void)applyPanoramaView {
    sL3DVrRatioX = fmaxf(-(float)M_PI_2 * 0.95f, fminf((float)M_PI_2 * 0.95f, sL3DVrRatioX));
    while (sL3DVrRatioY > (float)M_PI) sL3DVrRatioY -= 2.0f * (float)M_PI;
    while (sL3DVrRatioY < -(float)M_PI) sL3DVrRatioY += 2.0f * (float)M_PI;
    sL3DVrFov = fmaxf(40.0f, fminf(115.0f, sL3DVrFov));
    [[L3DEngine shared] operatePanoramaRatioX:sL3DVrRatioX ratioY:sL3DVrRatioY fov:sL3DVrFov];
    [self refreshVRReadout];
}

- (void)refreshSourceButtonHighlights {
    NSInteger cur = (NSInteger)[L3DEngine shared].sourceFormat;
    UIColor *activeColor = [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:1.0];
    UIColor *idleColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    for (UIButton *b in self.sourceButtons) {
        BOOL sel = (b.tag == cur);
        b.backgroundColor = sel ? activeColor : idleColor;
        b.layer.borderWidth = sel ? 1.2 : 0.0;
        b.layer.borderColor = sel ? [UIColor whiteColor].CGColor : nil;
    }
}

- (void)refreshStatus {
    L3DEngine *e = [L3DEngine shared];
    if (self.displaySeg.selectedSegmentIndex != (NSInteger)e.displayFormat) {
        self.displaySeg.selectedSegmentIndex = (NSInteger)e.displayFormat;
    }
    NSInteger scaleIdx = MAX(0, MIN(2, (NSInteger)e.scaleMode));
    if (self.scaleSeg.selectedSegmentIndex != scaleIdx) {
        self.scaleSeg.selectedSegmentIndex = scaleIdx;
    }
    BOOL hideFullWidthZoom = (e.scaleMode != L3DScaleModeFullWidth);
    if (self.fullWidthZoom2xRow.hidden != hideFullWidthZoom) {
        self.fullWidthZoom2xRow.hidden = hideFullWidthZoom;
    }
    if (self.fullWidthZoom2xSwitch.on != e.fullWidthZoom2x) {
        self.fullWidthZoom2xSwitch.on = e.fullWidthZoom2x;
    }
    BOOL isPano = e.isPanoramaFormat;
    if (self.vrControlsStack.hidden == isPano) {
        self.vrControlsStack.hidden = !isPano;
    }
    [self refreshFilmBrandUI];
    NSString *brandStr = e.filmBrandRestartPending
        ? [NSString stringWithFormat:@"%@(待重启)", [L3DEngine nameForFilmBrand:e.filmBrand]]
        : [L3DEngine nameForFilmBrand:e.filmBrand];
    NSString *calibStr = e.isCalibrated ? @"已校准" : @"未校准";
    NSString *eyeStr = (e.activeSessionFilmBrand == L3DFilmBrandShenAI)
        ? @"ptcore"
        : (!e.eyeTrackingEnabled ? @"关" : (e.eyeTrackStatus > 0 ? [NSString stringWithFormat:@"%dmm", e.eyeTrackStatus] : @"搜索中"));
    NSString *resStr = (e.lastInputWidth > 0)
        ? [NSString stringWithFormat:@"%dx%d %.0ffps", e.lastInputWidth, e.lastInputHeight, e.renderFPS]
        : @"等待画面";
    NSString *aiSuffix = (e.sourceFormat == L3DSourceFormat2D)
        ? [NSString stringWithFormat:@"\n2D转3D引擎: %@", e.ai2D3DStatusString]
        : @"";
    self.statusLabel.text = [NSString stringWithFormat:@"膜品牌: %@  |  画面源: %@ (%@)\n校准: %@  |  人眼: %@  |  已合成: %lu 帧%@",
                             brandStr, e.lastRenderBackend, resStr, calibStr, eyeStr, (unsigned long)e.renderedFrameCount, aiSuffix];

    UIInterfaceOrientation ori = UIInterfaceOrientationUnknown;
    if (@available(iOS 13.0, *)) {
        ori = self.view.window.windowScene.interfaceOrientation;
    }
    self.orientationWarnLabel.hidden = (ori != UIInterfaceOrientationLandscapeLeft);
}

// MARK: - Actions

- (void)onDisplayChanged:(UISegmentedControl *)seg {
    L3DEngine *e = [L3DEngine shared];
    if (seg.selectedSegmentIndex == L3DDisplayFormat3D) {
        if (![e tryEnable3DSynthesis]) {
            seg.selectedSegmentIndex = L3DDisplayFormat2D;
            [self showAlert:@"未检测到可合成界面" message:@"请先进入视频播放、串流或 3D 渲染界面后再开启合成，以免退出后屏幕一直保持常亮。"];
            [self refreshStatus];
            return;
        }
    } else {
        e.displayFormat = L3DDisplayFormat2D;
    }
    [self refreshStatus];
}

- (void)onSourceBtnTap:(UIButton *)btn {
    L3DEngine *e = [L3DEngine shared];
    e.sourceFormat = (L3DSourceFormat)btn.tag;
    if (e.displayFormat == L3DDisplayFormat2D) {
        if ([e tryEnable3DSynthesis]) {
            self.displaySeg.selectedSegmentIndex = L3DDisplayFormat3D;
        } else {
            self.displaySeg.selectedSegmentIndex = L3DDisplayFormat2D;
            [self showAlert:@"未检测到可合成界面" message:@"已切换片源格式；请先进入视频或渲染画面后再开启 3D 合成。"];
        }
    }
    self.vrControlsStack.hidden = !e.isPanoramaFormat;
    [self refreshSourceButtonHighlights];
    [self refreshStatus];
}

- (void)onVRStepTap:(UIButton *)btn {
    switch (btn.tag) {
        case 1: sL3DVrRatioY += 0.25f; break;
        case 2: sL3DVrRatioY -= 0.25f; break;
        case 3: sL3DVrRatioX -= 0.20f; break;
        case 4: sL3DVrRatioX += 0.20f; break;
        default: break;
    }
    [self applyPanoramaView];
}

- (void)onVRFovChanged:(UISlider *)slider {
    sL3DVrFov = roundf(slider.value);
    [self applyPanoramaView];
}

- (void)onVRResetTap {
    sL3DVrRatioX = 0.0f;
    sL3DVrRatioY = 0.0f;
    sL3DVrFov = 80.0f;
    self.vrFovSlider.value = sL3DVrFov;
    [self applyPanoramaView];
}

- (void)onScaleChanged:(UISegmentedControl *)seg {
    [L3DEngine shared].scaleMode = (L3DScaleMode)seg.selectedSegmentIndex;
    self.fullWidthZoom2xRow.hidden = (seg.selectedSegmentIndex != L3DScaleModeFullWidth);
}

- (void)onFullWidthZoom2xChanged:(UISwitch *)sw {
    [L3DEngine shared].fullWidthZoom2x = sw.on;
}

- (void)onSwapEyesChanged:(UISwitch *)sw {
    [L3DEngine shared].swapEyes = sw.on;
}

- (void)onPlusModeChanged:(UISwitch *)sw {
    [L3DEngine shared].plusModeEnabled = sw.on;
    [self refreshStatus];
}

- (void)onAutoStopChanged:(UISwitch *)sw {
    [L3DEngine shared].autoStopWhenNoSurface = sw.on;
}

- (void)onDepthStrengthChanged:(UISlider *)slider {
    float snapped = roundf(slider.value * 10.0f) / 10.0f;
    [[L3DEngine shared] setAiDepthStrength:snapped persist:NO];
    self.depthStrengthLabel.text = [NSString stringWithFormat:@"%.1fx / 10.0", snapped];
}

- (void)onDepthStrengthCommit:(UISlider *)slider {
    float snapped = roundf(slider.value * 10.0f) / 10.0f;
    [[L3DEngine shared] setAiDepthStrength:snapped persist:YES];
    self.depthStrengthLabel.text = [NSString stringWithFormat:@"%.1fx / 10.0", snapped];
}

- (NSString *)formattedBrightnessBoost:(float)val {
    if (val <= 1.005f) {
        return @"关闭";
    }
    return [NSString stringWithFormat:@"%.2fx", val];
}

- (void)onBrightnessBoostChanged:(UISlider *)slider {
    float snapped = roundf(slider.value * 100.0f) / 100.0f;
    snapped = fmaxf(1.0f, fminf(1.25f, snapped));
    [[L3DEngine shared] setBrightnessBoost:snapped persist:NO];
    self.brightnessBoostLabel.text = [self formattedBrightnessBoost:snapped];
}

- (void)onBrightnessBoostCommit:(UISlider *)slider {
    float snapped = roundf(slider.value * 100.0f) / 100.0f;
    snapped = fmaxf(1.0f, fminf(1.25f, snapped));
    slider.value = snapped;
    [L3DEngine shared].brightnessBoost = snapped;
    self.brightnessBoostLabel.text = [self formattedBrightnessBoost:snapped];
    [[L3DEngine shared] saveSharedPreferences];
}

- (void)onAutoBrightnessChanged:(UISwitch *)sw {
    [L3DEngine shared].autoBrightnessEnabled = sw.on;
}

- (void)onEyeTrackChanged:(UISwitch *)sw {
    [L3DEngine shared].eyeTrackingEnabled = sw.on;
    [self refreshStatus];
}

- (void)onEyeDistChanged:(UISwitch *)sw {
    [L3DEngine shared].showEyeDistance = sw.on;
}

- (void)onEyeAlertChanged:(UISwitch *)sw {
    [L3DEngine shared].showEyeDistanceAlert = sw.on;
}

- (void)onScreenshot {
    UIImage *img = [[L3DEngine shared] capture3DScreenshot];
    if (!img) {
        [self showAlert:@"截屏失败" message:@"请先开启 3D 合成并等待视频画面渲染后再试。"];
        return;
    }
    NSBundle *bundle = [NSBundle mainBundle];
    id addDesc = [bundle objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"];
    id libDesc = [bundle objectForInfoDictionaryKey:@"NSPhotoLibraryUsageDescription"];
    BOOL hasPhotoPrivacyKey = ([addDesc isKindOfClass:[NSString class]] && ((NSString *)addDesc).length > 0) ||
                              ([libDesc isKindOfClass:[NSString class]] && ((NSString *)libDesc).length > 0);
    if (hasPhotoPrivacyKey) {
        UIImageWriteToSavedPhotosAlbum(img, self, @selector(l3d_image:didFinishSavingWithError:contextInfo:), NULL);
    } else {
        UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[img]
                                                                          applicationActivities:nil];
        UIPopoverPresentationController *pop = avc.popoverPresentationController;
        if (pop) {
            pop.sourceView = self.panelView ?: self.view;
            pop.sourceRect = CGRectMake(CGRectGetMidX(pop.sourceView.bounds), CGRectGetMidY(pop.sourceView.bounds), 1.0, 1.0);
            pop.permittedArrowDirections = 0;
        }
        [self presentViewController:avc animated:YES completion:nil];
    }
}

- (void)l3d_image:(UIImage *)image didFinishSavingWithError:(nullable NSError *)error contextInfo:(nullable void *)contextInfo {
    if (error) {
        [self showAlert:@"截屏保存失败" message:error.localizedDescription ?: @"无法保存到系统相册，请检查相册权限设置。"];
    } else {
        [self showAlert:@"截屏已保存" message:[NSString stringWithFormat:@"已保存 3D 截图 (%dx%d) 到系统相册。", (int)image.size.width, (int)image.size.height]];
    }
}

- (void)onOpenFilmBrandMenu {
    [self presentFilmBrandMenuForFirstTime:NO];
}

- (void)presentFilmBrandMenuForFirstTime:(BOOL)isFirstTime {
    if (!self.view.window || self.isBeingDismissed || self.presentedViewController != nil) return;
    L3DEngine *e = [L3DEngine shared];
    NSString *title = isFirstTime ? @"首次使用：选择 3D 膜厂家" : @"切换 3D 膜厂家";
    NSString *message = isFirstTime
        ? @"不同 3D 膜厂家使用独立的底层光栅与眼追 SDK，确定后将全局记住，后续可在校准区二级菜单切换。"
        : @"不同 3D 膜厂家的底层 SDK 无法在同一进程内热切换；切换后需重启当前 App 生效。";
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                message:message
                                                         preferredStyle:UIAlertControllerStyleAlert];

    __weak L3DControlSheetVC *weakSelf = self;
    void (^handlePick)(L3DFilmBrand) = ^(L3DFilmBrand chosen) {
        BOOL needsRestart = NO;
        [[L3DEngine shared] selectFilmBrand:chosen needsRestart:&needsRestart];
        L3DControlSheetVC *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf syncFromEngine];
        [strongSelf refreshStatus];
        if (needsRestart) {
            [strongSelf showAlert:@"已保存新 3D 膜配置"
                          message:[NSString stringWithFormat:@"已切换为 %@。\n因不同膜厂底层 SDK 不能热切换，请重启当前 App 后生效。",
                                   [L3DEngine nameForFilmBrand:chosen]]];
        }
    };

    NSString *title3DFan = (!isFirstTime && e.filmBrand == L3DFilmBrand3DFan)
        ? @"3D饭 / 立体通 (S3dapi) ✓"
        : @"3D饭 / 立体通 (S3dapi)";
    NSString *titleShenAI = (!isFirstTime && e.filmBrand == L3DFilmBrandShenAI)
        ? @"深AI幻境 (ptcore) ✓"
        : @"深AI幻境 (ptcore)";

    [ac addAction:[UIAlertAction actionWithTitle:title3DFan style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        handlePick(L3DFilmBrand3DFan);
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:titleShenAI style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        handlePick(L3DFilmBrandShenAI);
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:(isFirstTime ? @"稍后再选" : @"取消")
                                           style:UIAlertActionStyleCancel
                                         handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onOfficialSync {
    L3DEngine *e = [L3DEngine shared];
    if (e.filmBrand == L3DFilmBrandShenAI) {
        __weak L3DControlSheetVC *weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *status = nil;
            BOOL ok = [[L3DEngine shared] syncShenAIParamsWithStatus:&status];
            dispatch_async(dispatch_get_main_queue(), ^{
                L3DControlSheetVC *strongSelf = weakSelf;
                if (!strongSelf || !strongSelf.view.window || strongSelf.isBeingDismissed) return;
                [strongSelf refreshStatus];
                if (ok) {
                    [strongSelf showAlert:@"深AI幻境 同步成功"
                                  message:[NSString stringWithFormat:@"已从 %@ 读取校准参数并全局保存到 Live3DConfig/ptcore_params.json。", status ?: @"com.zj.live3d.plist"]];
                } else {
                    [strongSelf showAlert:@"未找到深AI幻境参数"
                                  message:@"请先在 LiveContainer 内打开官方「深AI幻境」App 完成一次膜校准，再回来点「官方同步」；也可复制 ptcore JSON 后点「粘贴参数」。"];
                }
            });
        });
        return;
    }
    L3DRequest3DFanSync(self);
}

- (void)onExportParams {
    L3DEngine *e = [L3DEngine shared];
    NSString *p = [e exportCurrentParamsString];
    NSString *brand = [L3DEngine nameForFilmBrand:e.filmBrand];
    if (p.length) {
        [UIPasteboard generalPasteboard].string = p;
        [self showAlert:@"已复制校准参数" message:[NSString stringWithFormat:@"已将 %@ 校准参数 (%lu 字符) 复制到剪贴板。", brand, (unsigned long)p.length]];
    } else {
        [self showAlert:@"导出失败" message:[NSString stringWithFormat:@"当前未读取到有效的 %@ 校准参数。", brand]];
    }
}

- (void)onImportParams {
    NSString *clip = [UIPasteboard generalPasteboard].string;
    if (!clip.length) {
        [self showAlert:@"剪贴板为空" message:@"请先复制官方校准参数字符串后再试。"];
        return;
    }
    L3DEngine *e = [L3DEngine shared];
    BOOL ok = (e.filmBrand == L3DFilmBrandShenAI)
        ? [e applyShenAIParamsString:clip]
        : [e apply3DFanParamsString:clip];
    NSString *brand = [L3DEngine nameForFilmBrand:e.filmBrand];
    [self showAlert:(ok ? @"导入成功" : @"导入失败")
            message:(ok ? [NSString stringWithFormat:@"已全局保存并应用 %@ 校准参数。", brand]
                        : [NSString stringWithFormat:@"剪贴板中未找到有效的 %@ 参数数据。", brand])];
    [self refreshStatus];
}

- (void)onShowOpticalReport {
    if (!self.view.window || self.isBeingDismissed || self.presentedViewController != nil) return;
    // opticalParamsReport is 100% pure local JSON/property read (<2ms, zero locks, zero S3dapi calls)
    NSString *report = [[L3DEngine shared] opticalParamsReport] ?: @"无法读取光学参数";
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"底层光栅光学参数"
                                                                message:report
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"复制报告" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [UIPasteboard generalPasteboard].string = report;
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onResetCalib {
    L3DEngine *e = [L3DEngine shared];
    NSString *brand = [L3DEngine nameForFilmBrand:e.filmBrand];
    NSString *msg = (e.filmBrand == L3DFilmBrandShenAI)
        ? @"将把深AI幻境的手动微调偏置 (xoffAdd / pitchAdd / decross) 归零并保留官方基础校准参数。"
        : @"将恢复 3D饭 默认微调偏置并全局保存。";
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"重置 %@ 校准微调？", brand]
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak L3DControlSheetVC *weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"确认重置" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [[L3DEngine shared] resetCalibration];
        L3DControlSheetVC *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf syncFromEngine];
        [strongSelf refreshStatus];
        [strongSelf showAlert:@"已重置" message:[NSString stringWithFormat:@"%@ 校准微调已恢复默认值并保存。", brand]];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (nullable UIWindow *)findActiveHostKeyWindow {
    UIWindow *myWin = self.view.window;
    UIWindowScene *scene = myWin.windowScene;
    if (scene) {
        for (UIWindow *w in scene.windows) {
            if (w != myWin && !w.hidden && w.isKeyWindow) {
                return w;
            }
        }
        for (UIWindow *w in scene.windows) {
            if (w != myWin && !w.hidden && w.rootViewController != nil) {
                return w;
            }
        }
    }
    return nil;
}

- (void)restorePrevHostKeyWindowIfNeeded {
    UIWindow *prev = self.prevHostKeyWindow;
    if (prev && !prev.hidden && prev != self.view.window) {
        [prev makeKeyWindow];
    }
    self.prevHostKeyWindow = nil;
}

- (void)launchCalibrationSafelyWithBuilder:(UIViewController *(^)(void))builder {
    if (self.isLaunchingCalib || !builder) return;
    self.isLaunchingCalib = YES;
    self.view.userInteractionEnabled = NO;
    self.displaySeg.selectedSegmentIndex = L3DDisplayFormat2D;

    // Safely turn OFF 3D synthesis and drain all render/decode/ANE/camera queues BEFORE opening calibration!
    __weak L3DControlSheetVC *weakSelf = self;
    [[L3DEngine shared] stopSynthesisAndDrainWithCompletion:^{
        L3DControlSheetVC *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.view.window || strongSelf.isBeingDismissed) {
            if (strongSelf) {
                strongSelf.isLaunchingCalib = NO;
                strongSelf.view.userInteractionEnabled = YES;
            }
            [L3DEngine shared].isCalibrating = NO;
            return;
        }
        strongSelf.isLaunchingCalib = NO;
        strongSelf.view.userInteractionEnabled = YES;
        if (!strongSelf.prevHostKeyWindow) {
            strongSelf.prevHostKeyWindow = [strongSelf findActiveHostKeyWindow];
        }
        [strongSelf.view.window makeKeyAndVisible];
        UIViewController *vc = builder();
        if (!vc) {
            [strongSelf restorePrevHostKeyWindowIfNeeded];
            [L3DEngine shared].isCalibrating = NO;
            return;
        }
        vc.modalPresentationStyle = UIModalPresentationFullScreen;
        [strongSelf presentViewController:vc animated:YES completion:nil];
    }];
}

- (void)onOpenAutoCalib {
    if ([L3DEngine shared].filmBrandRestartPending) {
        [self showAlert:@"请先重启当前 App"
                message:@"您刚刚切换了 3D 膜厂家，请先完全关闭并重新打开当前 App 后再进入新膜厂校准，以避免底层库冲突。"];
        return;
    }
    if ([L3DEngine shared].filmBrand == L3DFilmBrandShenAI) {
        __weak L3DControlSheetVC *weakSelf = self;
        [self launchCalibrationSafelyWithBuilder:^UIViewController *{
            L3DShenAIAutoCalibVC *vc = [[L3DShenAIAutoCalibVC alloc] init];
            vc.onFinished = ^(BOOL saved) {
                L3DControlSheetVC *strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf restorePrevHostKeyWindowIfNeeded];
                [strongSelf refreshStatus];
            };
            return vc;
        }];
        return;
    }
    [self launchCalibrationSafelyWithBuilder:^UIViewController *{
        return L3DCreateAutoCalibrationVC();
    }];
}

- (void)onOpenManualCalib {
    if ([L3DEngine shared].filmBrandRestartPending) {
        [self showAlert:@"请先重启当前 App"
                message:@"您刚刚切换了 3D 膜厂家，请先完全关闭并重新打开当前 App 后再进入新膜厂校准，以避免底层库冲突。"];
        return;
    }
    if ([L3DEngine shared].filmBrand == L3DFilmBrandShenAI) {
        __weak L3DControlSheetVC *weakSelf = self;
        [self launchCalibrationSafelyWithBuilder:^UIViewController *{
            L3DShenAIManualCalibVC *vc = [[L3DShenAIManualCalibVC alloc] init];
            vc.onFinished = ^(BOOL saved) {
                L3DControlSheetVC *strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf restorePrevHostKeyWindowIfNeeded];
                [strongSelf refreshStatus];
            };
            return vc;
        }];
        return;
    }
    [self launchCalibrationSafelyWithBuilder:^UIViewController *{
        return L3DCreateManualCalibrationVC();
    }];
}

- (void)onHidePill {
    if (self.onHidePillBlock) self.onHidePillBlock();
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)showAlert:(NSString *)title message:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end

// ============================================================================
// MARK: - L3DFloatingUI (Edge-Docked Auto-Hide White Bar + Swipe Reveal)
// ============================================================================

@interface L3DFloatingUI ()
@property (nonatomic, strong, nullable) L3DOverlayWindow *overlayWindow;
@property (nonatomic, strong, nullable) L3DOverlayRootVC *overlayRootVC;
@property (nonatomic, strong, nullable) UIView *handleContainer;
@property (nonatomic, strong, nullable) UIButton *pillButton;
@property (nonatomic, strong, nullable) UIView *edgeBarView;
@property (nonatomic, strong, nullable) UITapGestureRecognizer *dockTapGesture;
@property (nonatomic, strong, nullable) NSTimer *retryTimer;
@property (nonatomic, strong, nullable) NSTimer *autoHideTimer;
@property (nonatomic, assign) BOOL pillHiddenByUser;
@property (nonatomic, assign) BOOL deferredInstallScheduled;
@property (nonatomic, assign) BOOL isDockedToEdge;
@property (nonatomic, assign) BOOL dockedRight;
@property (nonatomic, assign) BOOL expandedDuringThisPan;
@property (nonatomic, assign) BOOL isDraggingHandle;
@property (nonatomic, assign) CGFloat handleCenterY;
@property (nonatomic, assign) CGFloat savedCenterYRatio;
@property (nonatomic, assign) CGFloat lastLayoutHeight;
@end

@implementation L3DFloatingUI

+ (instancetype)shared {
    static L3DFloatingUI *ui = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ui = [[L3DFloatingUI alloc] init];
        ui.dockedRight = YES;
        ui.isDockedToEdge = NO;
        ui.savedCenterYRatio = 0.35;
        ui.handleCenterY = 160.0;
        ui.lastLayoutHeight = 0.0;
        [ui loadSavedHandlePosition];
    });
    return ui;
}

- (NSString *)uiPrefsFilePath {
    return [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"live3d_ui_prefs.plist"];
}

- (void)loadSavedHandlePosition {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:[self uiPrefsFilePath]];
    if (![dict isKindOfClass:[NSDictionary class]]) return;
    if (dict[@"dockedRight"] != nil) {
        self.dockedRight = [dict[@"dockedRight"] boolValue];
    }
    if (dict[@"centerYRatio"] != nil) {
        CGFloat ratio = (CGFloat)[dict[@"centerYRatio"] doubleValue];
        if (ratio >= 0.02 && ratio <= 0.98) {
            self.savedCenterYRatio = ratio;
        }
    }
}

- (void)saveHandlePosition {
    NSDictionary *dict = @{
        @"dockedRight": @(self.dockedRight),
        @"centerYRatio": @(self.savedCenterYRatio),
    };
    [dict writeToFile:[self uiPrefsFilePath] atomically:YES];
}

- (UIWindowScene *)activeWindowScene {
    if (@available(iOS 13.0, *)) {
        UIWindowScene *fallback = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                if (ws.activationState == UISceneActivationStateForegroundActive) {
                    return ws;
                }
                if (!fallback) fallback = ws;
            }
        }
        return fallback;
    }
    return nil;
}

- (void)install {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(scheduleEnsureOverlayWindow) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(scheduleEnsureOverlayWindow) name:UIWindowDidBecomeKeyNotification object:nil];
    if (@available(iOS 13.0, *)) {
        [nc addObserver:self selector:@selector(scheduleEnsureOverlayWindow) name:UISceneDidActivateNotification object:nil];
    }
    [nc addObserver:self selector:@selector(updatePillAndEyeHUD) name:L3DEngineStateDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(updatePillAndEyeHUD) name:L3DEngineEyeStatusDidChangeNotification object:nil];

    // Delay initial overlay creation so host apps (e.g. com.zj.live3d SA_AutoTrackSwizzle)
    // finish AppDelegate/SceneDelegate initialization before our UIWindow triggers viewWillAppear:!
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self ensureOverlayWindow];
        if (!self.retryTimer) {
            self.retryTimer = [NSTimer scheduledTimerWithTimeInterval:1.5
                                                               target:self
                                                             selector:@selector(ensureOverlayWindow)
                                                             userInfo:nil
                                                              repeats:YES];
        }
    });
}

- (void)scheduleEnsureOverlayWindow {
    if (self.overlayWindow) {
        [self ensureOverlayWindow];
        return;
    }
    if (self.deferredInstallScheduled) return;
    self.deferredInstallScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.deferredInstallScheduled = NO;
        [self ensureOverlayWindow];
    });
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (void)attachShortcutToAppWindows:(UIWindowScene *)scene {
    if (!scene) return;
    for (UIWindow *w in scene.windows) {
        if (w == self.overlayWindow) continue;
        NSString *clsName = NSStringFromClass([w class]);
        if ([clsName containsString:@"RemoteKeyboard"] ||
            [clsName containsString:@"TextEffects"] ||
            [clsName containsString:@"Keyboard"]) {
            continue;
        }
        BOOL hasGesture = NO;
        for (UIGestureRecognizer *gr in w.gestureRecognizers) {
            if ([gr.name isEqualToString:@"Live3DShortcut"]) {
                hasGesture = YES;
                break;
            }
        }
        if (!hasGesture) {
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onThreeFingerDoubleTap)];
            tap.numberOfTouchesRequired = 3;
            tap.numberOfTapsRequired = 2;
            tap.cancelsTouchesInView = NO;
            tap.delegate = self;
            tap.name = @"Live3DShortcut";
            [w addGestureRecognizer:tap];
        }
    }
}

- (void)ensureOverlayWindow {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self ensureOverlayWindow];
        });
        return;
    }

    UIWindowScene *scene = [self activeWindowScene];
    if (!scene) return;

    // Wait until the host app has at least one visible window with a rootViewController!
    // Creating our overlay window earlier crashes host apps whose UIViewController swizzles
    // assume AppDelegate/rootWindow is already alive (e.g. com.zj.live3d SA_AutoTrackSwizzle).
    BOOL hostWindowReady = NO;
    for (UIWindow *w in scene.windows) {
        if (w != self.overlayWindow && !w.hidden && w.rootViewController != nil) {
            hostWindowReady = YES;
            break;
        }
    }
    if (!self.overlayWindow && !hostWindowReady) {
        return;
    }

    [self attachShortcutToAppWindows:scene];

    if (!self.overlayWindow) {
        L3DOverlayWindow *win = [[L3DOverlayWindow alloc] initWithWindowScene:scene];
        win.frame = scene.coordinateSpace.bounds;
        win.windowLevel = UIWindowLevelAlert + 100.0;
        win.backgroundColor = [UIColor clearColor];
        win.opaque = NO;

        L3DOverlayRootVC *rootVC = [[L3DOverlayRootVC alloc] init];
        __weak L3DFloatingUI *weakSelf = self;
        rootVC.onLayoutUpdatedBlock = ^{
            [weakSelf relayoutFloatingHandleAnimated:NO];
        };
        win.rootViewController = rootVC;

        // Floating container hosting both expanded 3D pill and docked semi-transparent white edge bar
        UIView *container = [[UIView alloc] initWithFrame:CGRectMake(MAX(16, win.bounds.size.width - 58), 140, 46, 46)];
        container.backgroundColor = [UIColor clearColor];

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.frame = container.bounds;
        btn.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        btn.layer.cornerRadius = 23;
        btn.layer.borderWidth = 1.6;
        btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.78].CGColor;
        btn.layer.shadowColor = [UIColor blackColor].CGColor;
        btn.layer.shadowOpacity = 0.45;
        btn.layer.shadowRadius = 4;
        btn.layer.shadowOffset = CGSizeMake(0, 2);
        btn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        [btn setTitle:@"3D" forState:UIControlStateNormal];
        [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [btn addTarget:self action:@selector(onPillTap) forControlEvents:UIControlEventTouchUpInside];
        [container addSubview:btn];

        // Semi-transparent white edge bar (半透明小白条) shown when auto-hidden on left/right edge
        UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(25, 10, 5, 48)];
        bar.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.62];
        bar.layer.cornerRadius = 2.5;
        bar.layer.borderWidth = 0.5;
        bar.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.25].CGColor;
        bar.layer.shadowColor = [UIColor blackColor].CGColor;
        bar.layer.shadowOpacity = 0.35;
        bar.layer.shadowRadius = 2.5;
        bar.layer.shadowOffset = CGSizeMake(0, 1);
        bar.userInteractionEnabled = NO;
        bar.alpha = 0.0;
        [container addSubview:bar];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onHandlePan:)];
        [container addGestureRecognizer:pan];

        UITapGestureRecognizer *dockTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onDockedBarTap)];
        dockTap.enabled = self.isDockedToEdge;
        [container addGestureRecognizer:dockTap];
        self.dockTapGesture = dockTap;

        [rootVC.view addSubview:container];
        rootVC.pillView = container;
        win.interactiveView = container;
        win.hidden = NO;

        self.overlayRootVC = rootVC;
        self.handleContainer = container;
        self.pillButton = btn;
        self.edgeBarView = bar;
        self.overlayWindow = win;
        [self loadSavedHandlePosition];
        self.lastLayoutHeight = win.bounds.size.height;
        self.handleCenterY = win.bounds.size.height * self.savedCenterYRatio;

        // Thermal optimization: stop polling retryTimer once overlayWindow is successfully installed!
        [self.retryTimer invalidate];
        self.retryTimer = nil;

        [self updatePillAndEyeHUD];
        [self relayoutFloatingHandleAnimated:NO];
        [self scheduleAutoHideTimer];
    } else if (self.overlayWindow.windowScene != scene) {
        self.overlayWindow.windowScene = scene;
        self.overlayWindow.frame = scene.coordinateSpace.bounds;
        self.overlayWindow.hidden = NO;
    }

    self.handleContainer.hidden = self.pillHiddenByUser;
}

- (void)cancelAutoHideTimer {
    [self.autoHideTimer invalidate];
    self.autoHideTimer = nil;
}

- (void)scheduleAutoHideTimer {
    [self cancelAutoHideTimer];
    if (self.pillHiddenByUser || self.isDockedToEdge) return;
    if (self.overlayWindow.rootViewController.presentedViewController != nil) return;
    self.autoHideTimer = [NSTimer scheduledTimerWithTimeInterval:2.5
                                                          target:self
                                                        selector:@selector(dockToNearestEdgeAnimated)
                                                        userInfo:nil
                                                         repeats:NO];
}

- (CGFloat)clampedHandleCenterYInBounds:(CGRect)b {
    UIEdgeInsets safe = self.overlayRootVC.view.safeAreaInsets;
    CGFloat minY = MAX(52.0, safe.top + 36.0);
    CGFloat maxY = MAX(minY, b.size.height - MAX(52.0, safe.bottom + 36.0));
    return MAX(minY, MIN(maxY, self.handleCenterY));
}

- (void)relayoutFloatingHandleAnimated:(BOOL)animated {
    if (self.isDraggingHandle) return;
    UIView *parent = self.overlayRootVC.view;
    if (!parent || !self.handleContainer) return;
    CGRect b = parent.bounds;
    if (b.size.width < 60 || b.size.height < 60) return;

    if (self.lastLayoutHeight > 1.0 && fabs(b.size.height - self.lastLayoutHeight) > 1.0) {
        self.handleCenterY = b.size.height * self.savedCenterYRatio;
    }
    self.lastLayoutHeight = b.size.height;

    CGFloat cy = [self clampedHandleCenterYInBounds:b];
    self.handleCenterY = cy;

    UIEdgeInsets safe = parent.safeAreaInsets;
    CGRect targetFrame;
    CGRect barFrame;
    if (self.isDockedToEdge) {
        CGFloat touchW = 34.0;
        CGFloat touchH = 68.0;
        CGFloat x = self.dockedRight ? (b.size.width - touchW) : 0.0;
        targetFrame = CGRectMake(x, round(cy - touchH * 0.5), touchW, touchH);
        CGFloat barX = self.dockedRight ? (touchW - 5.0 - 4.0) : 4.0;
        barFrame = CGRectMake(barX, round((touchH - 48.0) * 0.5), 5.0, 48.0);
    } else {
        CGFloat pillSz = 46.0;
        CGFloat leftMargin = MAX(12.0, safe.left + 8.0);
        CGFloat rightMargin = MAX(12.0, safe.right + 8.0);
        CGFloat x = self.dockedRight ? (b.size.width - pillSz - rightMargin) : leftMargin;
        targetFrame = CGRectMake(x, round(cy - pillSz * 0.5), pillSz, pillSz);
        barFrame = CGRectMake(self.dockedRight ? (pillSz - 6.0) : 1.0, 0.0, 5.0, pillSz);
    }

    void (^apply)(void) = ^{
        self.handleContainer.frame = targetFrame;
        self.pillButton.frame = self.handleContainer.bounds;
        self.edgeBarView.frame = barFrame;
        self.pillButton.alpha = self.isDockedToEdge ? 0.0 : 1.0;
        self.pillButton.userInteractionEnabled = !self.isDockedToEdge;
        self.edgeBarView.alpha = self.isDockedToEdge ? 1.0 : 0.0;
        self.dockTapGesture.enabled = self.isDockedToEdge;
    };

    if (animated) {
        [UIView animateWithDuration:0.26
                              delay:0.0
             usingSpringWithDamping:0.86
              initialSpringVelocity:0.3
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:apply
                         completion:nil];
    } else {
        apply();
    }
}

- (void)dockToNearestEdgeAnimated {
    [self cancelAutoHideTimer];
    if (self.pillHiddenByUser || self.overlayWindow.rootViewController.presentedViewController != nil) return;
    self.isDockedToEdge = YES;
    [self relayoutFloatingHandleAnimated:YES];
}

- (void)expandFromEdgeAnimated:(BOOL)animated {
    self.isDockedToEdge = NO;
    [self relayoutFloatingHandleAnimated:animated];
    [self scheduleAutoHideTimer];
}

- (void)onDockedBarTap {
    if (self.isDockedToEdge) {
        [self expandFromEdgeAnimated:YES];
    }
}

- (void)onPillTap {
    if (self.isDockedToEdge) {
        [self expandFromEdgeAnimated:YES];
        return;
    }
    [self cancelAutoHideTimer];
    [self showControlPanel];
}

- (void)updatePillAndEyeHUD {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updatePillAndEyeHUD]; });
        return;
    }
    L3DEngine *e = [L3DEngine shared];
    BOOL active = e.isActive;
    if (self.pillButton) {
        self.pillButton.backgroundColor = active
            ? [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:0.92]
            : [UIColor colorWithWhite:0.08 alpha:0.68];
    }
    if (self.edgeBarView) {
        // Subtle cyan tint on the white edge bar when 3D synthesis is active
        self.edgeBarView.backgroundColor = active
            ? [UIColor colorWithRed:0.55 green:0.90 blue:1.0 alpha:0.68]
            : [UIColor colorWithWhite:1.0 alpha:0.58];
    }
    if (self.overlayRootVC) {
        int dist = e.eyeTrackStatus;
        BOOL showDist = active && e.eyeTrackingEnabled && e.showEyeDistance;
        self.overlayRootVC.eyeDistPill.hidden = !showDist;
        if (showDist) {
            self.overlayRootVC.eyeDistPill.text = (dist > 0) ? [NSString stringWithFormat:@"%d mm", dist] : @"搜索人眼";
            self.overlayRootVC.eyeDistPill.textColor = (dist > 0 && dist < 300)
                ? [UIColor colorWithRed:1.0 green:0.35 blue:0.35 alpha:1.0]
                : [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:1.0];
        }
        BOOL showAlert = active && e.eyeTrackingEnabled && e.showEyeDistanceAlert && (dist > 0 && dist < 300);
        self.overlayRootVC.eyeAlertBanner.hidden = !showAlert;
    }
}

- (void)onHandlePan:(UIPanGestureRecognizer *)pan {
    UIView *v = self.handleContainer;
    UIView *parent = v.superview;
    if (!v || !parent) return;

    CGPoint t = [pan translationInView:parent];

    if (pan.state == UIGestureRecognizerStateBegan) {
        self.isDraggingHandle = YES;
        self.expandedDuringThisPan = NO;
        [self cancelAutoHideTimer];
    }

    if (self.expandedDuringThisPan) {
        // Ignore remaining Changed events once an inward edge swipe expanded the pill
        if (pan.state == UIGestureRecognizerStateEnded ||
            pan.state == UIGestureRecognizerStateCancelled ||
            pan.state == UIGestureRecognizerStateFailed) {
            self.isDraggingHandle = NO;
            self.expandedDuringThisPan = NO;
            [self scheduleAutoHideTimer];
        }
        return;
    }

    if (self.isDockedToEdge) {
        if (pan.state == UIGestureRecognizerStateChanged) {
            // Inward horizontal swipe from edge white bar reveals the 3D floating button
            BOOL inwardSwipe = (self.dockedRight && t.x <= -10.0) || (!self.dockedRight && t.x >= 10.0);
            if (inwardSwipe) {
                self.expandedDuringThisPan = YES;
                self.isDraggingHandle = NO;
                [self expandFromEdgeAnimated:YES];
                [self cancelAutoHideTimer];
                [pan setTranslation:CGPointZero inView:parent];
                return;
            } else if (fabs(t.y) >= 2.0) {
                // Allow vertical sliding of the edge white bar along the screen edge
                self.handleCenterY += t.y;
                CGFloat cy = [self clampedHandleCenterYInBounds:parent.bounds];
                self.handleCenterY = cy;
                CGRect f = v.frame;
                f.origin.y = round(cy - f.size.height * 0.5);
                v.frame = f;
                [pan setTranslation:CGPointZero inView:parent];
            }
        }
        if (pan.state == UIGestureRecognizerStateEnded ||
            pan.state == UIGestureRecognizerStateCancelled ||
            pan.state == UIGestureRecognizerStateFailed) {
            self.isDraggingHandle = NO;
            self.savedCenterYRatio = MAX(0.05, MIN(0.95, self.handleCenterY / MAX(1.0, parent.bounds.size.height)));
            [self saveHandlePosition];
        }
        return;
    }

    if (pan.state == UIGestureRecognizerStateChanged) {
        UIEdgeInsets safe = parent.safeAreaInsets;
        CGFloat minX = MAX(26.0, safe.left + 26.0);
        CGFloat maxX = MAX(minX, parent.bounds.size.width - MAX(26.0, safe.right + 26.0));
        CGFloat minY = MAX(52.0, safe.top + 36.0);
        CGFloat maxY = MAX(minY, parent.bounds.size.height - MAX(52.0, safe.bottom + 36.0));
        CGPoint c = CGPointMake(v.center.x + t.x, v.center.y + t.y);
        c.x = MAX(minX, MIN(maxX, c.x));
        c.y = MAX(minY, MIN(maxY, c.y));
        v.center = c;
        self.handleCenterY = c.y;
        [pan setTranslation:CGPointZero inView:parent];
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled ||
               pan.state == UIGestureRecognizerStateFailed) {
        self.isDraggingHandle = NO;
        self.dockedRight = (v.center.x >= parent.bounds.size.width * 0.5);
        self.handleCenterY = v.center.y;
        self.savedCenterYRatio = MAX(0.05, MIN(0.95, self.handleCenterY / MAX(1.0, parent.bounds.size.height)));
        [self saveHandlePosition];
        [self relayoutFloatingHandleAnimated:YES];
        [self scheduleAutoHideTimer];
    }
}

- (void)onThreeFingerDoubleTap {
    self.pillHiddenByUser = NO;
    [self ensureOverlayWindow];
    if (self.handleContainer) {
        self.handleContainer.hidden = NO;
        [self expandFromEdgeAnimated:YES];
    }
    [self showControlPanel];
}

- (nullable UIView *)keepAwakeHostView {
    if (![NSThread isMainThread]) return nil;
    return self.overlayRootVC.view;
}

- (void)showControlPanel {
    [self ensureOverlayWindow];
    UIViewController *root = self.overlayWindow.rootViewController;
    if (!root || root.presentedViewController != nil) return;

    [self cancelAutoHideTimer];
    L3DControlSheetVC *sheet = [[L3DControlSheetVC alloc] init];
    __weak L3DFloatingUI *weakSelf = self;
    sheet.onHidePillBlock = ^{
        weakSelf.pillHiddenByUser = YES;
        weakSelf.handleContainer.hidden = YES;
        [weakSelf cancelAutoHideTimer];
    };
    sheet.onDismissBlock = ^{
        [weakSelf scheduleAutoHideTimer];
    };
    [root presentViewController:sheet animated:YES completion:nil];
}

@end
