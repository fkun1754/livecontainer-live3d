#import "L3DFloatingUI.h"
#import "L3DEngine.h"
#import "L3DCalibrationVC.h"
#import "L3DConnectSync.h"

// ============================================================================
// MARK: - Pass-through Overlay Window (Non-blocking for Moonlight Touch/Gamepad!)
// ============================================================================

@interface L3DOverlayRootVC : UIViewController
@property (nonatomic, weak) UIView *pillView;
@property (nonatomic, strong) UILabel *eyeDistPill;
@property (nonatomic, strong) UILabel *eyeAlertBanner;
@end

@implementation L3DOverlayRootVC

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
    return UIInterfaceOrientationMaskAll;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;

    UIView *v = self.pillView;
    if (v && b.size.width > 60 && b.size.height > 60) {
        CGPoint c = v.center;
        c.x = MAX(28, MIN(b.size.width - 28, c.x));
        c.y = MAX(MAX(48, safe.top + 26), MIN(b.size.height - MAX(48, safe.bottom + 26), c.y));
        v.center = c;
    }

    CGFloat topY = MAX(10.0, safe.top + 6.0);
    self.eyeDistPill.frame = CGRectMake(b.size.width - MAX(14.0, safe.right + 10.0) - 82.0, topY, 82.0, 22.0);
    self.eyeAlertBanner.frame = CGRectMake(round((b.size.width - 236.0) * 0.5), topY, 236.0, 26.0);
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
            return self.interactiveView;
        }
    }
    return nil;
}

@end

// ============================================================================
// MARK: - Full Official 3D Settings Drawer (Landscape Right-Drawer / Portrait Sheet)
// ============================================================================

@interface L3DControlSheetVC : UIViewController
@property (nonatomic, strong) UIView *backdropView;
@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *contentStack;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *landscapeConstraints;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *portraitConstraints;

@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *orientationWarnLabel;
@property (nonatomic, strong) UISegmentedControl *displaySeg;
@property (nonatomic, strong) NSMutableArray<UIButton *> *sourceButtons;
@property (nonatomic, strong) UISegmentedControl *scaleSeg;
@property (nonatomic, strong) UISwitch *eyeTrackSwitch;
@property (nonatomic, strong) UISwitch *eyeDistSwitch;
@property (nonatomic, strong) UISwitch *eyeAlertSwitch;
@property (nonatomic, strong) UISwitch *plusModeSwitch;
@property (nonatomic, strong) UISwitch *rotateSwitch;
@property (nonatomic, strong) UISlider *offsetXSlider;
@property (nonatomic, strong) UILabel *offsetXValueLabel;
@property (nonatomic, strong) UISegmentedControl *depthSeg;
@property (nonatomic, strong, nullable) NSTimer *statusTimer;
@property (nonatomic, copy, nullable) void (^onHidePillBlock)(void);
@end

@implementation L3DControlSheetVC

- (instancetype)init {
    self = [super init];
    if (self) {
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
        _sourceButtons = [NSMutableArray array];
    }
    return self;
}

- (BOOL)prefersStatusBarHidden { return YES; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    // Dimmed tap-outside backdrop (keeps live Moonlight video visible on the left!)
    self.backdropView = [[UIView alloc] init];
    self.backdropView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.38];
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
        [self.panelView.widthAnchor constraintEqualToConstant:360],
    ];
    self.portraitConstraints = @[
        [self.panelView.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:10],
        [self.panelView.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-10],
        [self.panelView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-10],
        [self.panelView.heightAnchor constraintEqualToAnchor:self.view.heightAnchor multiplier:0.80],
    ];

    // Header
    UIView *header = [[UIView alloc] init];
    header.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [self.panelView addSubview:header];

    UILabel *titleLbl = [[UILabel alloc] init];
    titleLbl.text = @"Live3D 控制台";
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

    self.statusTimer = [NSTimer scheduledTimerWithTimeInterval:0.6
                                                        target:self
                                                      selector:@selector(refreshStatus)
                                                      userInfo:nil
                                                       repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.statusTimer invalidate];
    self.statusTimer = nil;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateOrientationLayout];
}

- (void)updateOrientationLayout {
    BOOL isLandscape = (self.view.bounds.size.width > self.view.bounds.size.height);
    if (isLandscape) {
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

// MARK: - Controls

- (void)buildControls {
    // 0. Live Telemetry Status Card
    UIStackView *s0 = nil;
    [self makeCardWithStack:&s0];
    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.statusLabel.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    self.statusLabel.numberOfLines = 0;
    [s0 addArrangedSubview:self.statusLabel];

    self.orientationWarnLabel = [[UILabel alloc] init];
    self.orientationWarnLabel.text = @"提示：当前横屏方向与光栅膜相反，请将手机旋转 180 度使前置镜头位于左侧。";
    self.orientationWarnLabel.font = [UIFont boldSystemFontOfSize:12];
    self.orientationWarnLabel.textColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.35 alpha:1.0];
    self.orientationWarnLabel.numberOfLines = 0;
    self.orientationWarnLabel.hidden = YES;
    [s0 addArrangedSubview:self.orientationWarnLabel];

    // 1. Display & Official 7 Source Formats
    [self addSectionHeader:@"显示与片源格式"];
    UIStackView *s1 = nil;
    [self makeCardWithStack:&s1];

    self.displaySeg = [self addSegmentedTo:s1 title:@"显示模式" items:@[@"2D 原画", @"3D 合成"] action:@selector(onDisplayChanged:)];

    UILabel *srcLbl = [[UILabel alloc] init];
    srcLbl.text = @"片源格式（常规 / VR 全景）";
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

    // Exact official order: 0=满屏, 1=标准, 2=3D全宽
    self.scaleSeg = [self addSegmentedTo:s1 title:@"画面比例" items:@[@"满屏", @"标准", @"3D 全宽"] action:@selector(onScaleChanged:)];

    // 2. Eye Tracking & Distance Protection
    [self addSectionHeader:@"人眼追踪与护眼提醒"];
    UIStackView *s2 = nil;
    [self makeCardWithStack:&s2];
    self.eyeTrackSwitch = [self addSwitchTo:s2 title:@"人眼跟踪" subtitle:@"前置摄像头实时追踪双眼位置与距离" action:@selector(onEyeTrackChanged:)];
    self.eyeDistSwitch  = [self addSwitchTo:s2 title:@"显示人眼距离" subtitle:@"在屏幕右上角显示实时观看距离 (mm)" action:@selector(onEyeDistChanged:)];
    self.eyeAlertSwitch = [self addSwitchTo:s2 title:@"距离过近提醒" subtitle:@"观看距离小于 300mm 时显示提示条" action:@selector(onEyeAlertChanged:)];

    // 3. Advanced 3D Tuning
    [self addSectionHeader:@"3D 进阶与视角微调"];
    UIStackView *s3 = nil;
    [self makeCardWithStack:&s3];
    self.plusModeSwitch = [self addSwitchTo:s3 title:@"3D 效果增强模式" subtitle:@"开启官方增强立体渲染" action:@selector(onPlusModeChanged:)];
    self.rotateSwitch   = [self addSwitchTo:s3 title:@"画面旋转 90 度" subtitle:@"适配竖拍或旋转画面" action:@selector(onRotateChanged:)];

    UIStackView *offRow = [[UIStackView alloc] init];
    offRow.axis = UILayoutConstraintAxisHorizontal;
    offRow.distribution = UIStackViewDistributionEqualSpacing;
    UILabel *offLbl = [[UILabel alloc] init];
    offLbl.text = @"3D 视差偏移 (OffsetX)";
    offLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    offLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.offsetXValueLabel = [[UILabel alloc] init];
    self.offsetXValueLabel.text = @"+0.000";
    self.offsetXValueLabel.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:1.0];
    self.offsetXValueLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    [offRow addArrangedSubview:offLbl];
    [offRow addArrangedSubview:self.offsetXValueLabel];
    [s3 addArrangedSubview:offRow];

    self.offsetXSlider = [[UISlider alloc] init];
    self.offsetXSlider.minimumValue = -0.05f;
    self.offsetXSlider.maximumValue = 0.05f;
    self.offsetXSlider.minimumTrackTintColor = [UIColor colorWithRed:0.14 green:0.72 blue:0.86 alpha:1.0];
    [self.offsetXSlider addTarget:self action:@selector(onOffsetXChanged:) forControlEvents:UIControlEventValueChanged];
    [s3 addArrangedSubview:self.offsetXSlider];

    self.depthSeg = [self addSegmentedTo:s3 title:@"2D 转 3D 景深间隔（串流流畅度）" items:@[@"1帧", @"2帧", @"3帧", @"4帧", @"5帧"] action:@selector(onDepthChanged:)];

    UIStackView *toolRow = [[UIStackView alloc] init];
    toolRow.axis = UILayoutConstraintAxisHorizontal;
    toolRow.spacing = 6;
    toolRow.distribution = UIStackViewDistributionFillEqually;
    [toolRow addArrangedSubview:[self makePillButton:@"偏移归零" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onResetOffsetX)]];
    [toolRow addArrangedSubview:[self makePillButton:@"重置视角" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onResetTransform)]];
    [toolRow addArrangedSubview:[self makePillButton:@"3D 截屏" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onScreenshot)]];
    [s3 addArrangedSubview:toolRow];

    // 4. Calibration & Parameter Sync
    [self addSectionHeader:@"光栅校准与全局参数"];
    UIStackView *s4 = nil;
    [self makeCardWithStack:&s4];

    UIStackView *calRow = [[UIStackView alloc] init];
    calRow.axis = UILayoutConstraintAxisHorizontal;
    calRow.spacing = 6;
    calRow.distribution = UIStackViewDistributionFillEqually;
    [calRow addArrangedSubview:[self makePillButton:@"自动校准" color:[UIColor systemIndigoColor] tag:0 action:@selector(onOpenAutoCalib)]];
    [calRow addArrangedSubview:[self makePillButton:@"手动校准" color:[UIColor systemBlueColor] tag:0 action:@selector(onOpenManualCalib)]];
    [calRow addArrangedSubview:[self makePillButton:@"3D饭同步" color:[UIColor systemTealColor] tag:0 action:@selector(onSync3DFan)]];
    [s4 addArrangedSubview:calRow];

    UIStackView *ioRow = [[UIStackView alloc] init];
    ioRow.axis = UILayoutConstraintAxisHorizontal;
    ioRow.spacing = 6;
    ioRow.distribution = UIStackViewDistributionFillEqually;
    [ioRow addArrangedSubview:[self makePillButton:@"复制参数" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onExportParams)]];
    [ioRow addArrangedSubview:[self makePillButton:@"粘贴参数" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onImportParams)]];
    [s4 addArrangedSubview:ioRow];

    UIStackView *labRow = [[UIStackView alloc] init];
    labRow.axis = UILayoutConstraintAxisHorizontal;
    labRow.spacing = 6;
    labRow.distribution = UIStackViewDistributionFillEqually;
    [labRow addArrangedSubview:[self makePillButton:@"光学参数报告" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onShowOpticalReport)]];
    [labRow addArrangedSubview:[self makePillButton:@"重置校准" color:[UIColor colorWithRed:0.65 green:0.18 blue:0.20 alpha:0.9] tag:0 action:@selector(onResetCalib)]];
    [s4 addArrangedSubview:labRow];

    // 5. Floating Pill Visibility
    UIButton *hidePillBtn = [self makePillButton:@"隐藏悬浮球（三指双击呼出）"
                                           color:[UIColor colorWithWhite:1.0 alpha:0.10]
                                             tag:0
                                          action:@selector(onHidePill)];
    [self.contentStack addArrangedSubview:hidePillBtn];
}

- (void)syncFromEngine {
    L3DEngine *e = [L3DEngine shared];
    self.displaySeg.selectedSegmentIndex = (NSInteger)e.displayFormat;
    self.scaleSeg.selectedSegmentIndex = MAX(0, MIN(2, (NSInteger)e.scaleMode));
    self.eyeTrackSwitch.on = e.eyeTrackingEnabled;
    self.eyeDistSwitch.on = e.showEyeDistance;
    self.eyeAlertSwitch.on = e.showEyeDistanceAlert;
    self.plusModeSwitch.on = e.plusModeEnabled;
    self.rotateSwitch.on = (e.imageRotate != 0);
    self.offsetXSlider.value = e.offsetXValue;
    self.offsetXValueLabel.text = [NSString stringWithFormat:@"%+.3f", e.offsetXValue];
    self.depthSeg.selectedSegmentIndex = MAX(0, MIN(4, e.depthDiscount - 1));
    [self refreshSourceButtonHighlights];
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
    NSString *calibStr = e.isCalibrated ? @"已校准" : @"未校准";
    NSString *eyeStr = !e.eyeTrackingEnabled ? @"关" : (e.eyeTrackStatus > 0 ? [NSString stringWithFormat:@"%dmm", e.eyeTrackStatus] : @"搜索中");
    NSString *resStr = (e.lastInputWidth > 0)
        ? [NSString stringWithFormat:@"%dx%d %.0ffps", e.lastInputWidth, e.lastInputHeight, e.renderFPS]
        : @"等待画面";
    self.statusLabel.text = [NSString stringWithFormat:@"画面源: %@ (%@)\n校准: %@  |  人眼: %@  |  已合成: %lu 帧",
                             e.lastRenderBackend, resStr, calibStr, eyeStr, (unsigned long)e.renderedFrameCount];

    UIInterfaceOrientation ori = UIInterfaceOrientationUnknown;
    if (@available(iOS 13.0, *)) {
        ori = self.view.window.windowScene.interfaceOrientation;
    }
    self.orientationWarnLabel.hidden = (ori != UIInterfaceOrientationLandscapeLeft);
}

// MARK: - Actions

- (void)onDisplayChanged:(UISegmentedControl *)seg {
    [L3DEngine shared].displayFormat = (L3DDisplayFormat)seg.selectedSegmentIndex;
    [self refreshStatus];
}

- (void)onSourceBtnTap:(UIButton *)btn {
    L3DEngine *e = [L3DEngine shared];
    e.sourceFormat = (L3DSourceFormat)btn.tag;
    if (e.displayFormat == L3DDisplayFormat2D) {
        e.displayFormat = L3DDisplayFormat3D;
        self.displaySeg.selectedSegmentIndex = L3DDisplayFormat3D;
    }
    [self refreshSourceButtonHighlights];
    [self refreshStatus];
}

- (void)onScaleChanged:(UISegmentedControl *)seg {
    [L3DEngine shared].scaleMode = (L3DScaleMode)seg.selectedSegmentIndex;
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

- (void)onPlusModeChanged:(UISwitch *)sw {
    [L3DEngine shared].plusModeEnabled = sw.on;
}

- (void)onRotateChanged:(UISwitch *)sw {
    [L3DEngine shared].imageRotate = sw.on ? 1 : 0;
}

- (void)onOffsetXChanged:(UISlider *)slider {
    [L3DEngine shared].offsetXValue = slider.value;
    self.offsetXValueLabel.text = [NSString stringWithFormat:@"%+.3f", slider.value];
}

- (void)onResetOffsetX {
    self.offsetXSlider.value = 0.0f;
    [L3DEngine shared].offsetXValue = 0.0f;
    self.offsetXValueLabel.text = @"+0.000";
}

- (void)onDepthChanged:(UISegmentedControl *)seg {
    [L3DEngine shared].depthDiscount = (int)seg.selectedSegmentIndex + 1;
}

- (void)onResetTransform {
    [[L3DEngine shared] resetViewTransform];
}

- (void)onScreenshot {
    UIImage *img = [[L3DEngine shared] capture3DScreenshot];
    if (img) {
        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil);
        [self showAlert:@"截屏已保存" message:[NSString stringWithFormat:@"已保存 3D 截图 (%dx%d) 到系统相册。", (int)img.size.width, (int)img.size.height]];
    } else {
        [self showAlert:@"截屏失败" message:@"请先开启 3D 合成并等待视频画面渲染后再试。"];
    }
}

- (void)onSync3DFan {
    L3DRequest3DFanSync(self);
}

- (void)onExportParams {
    NSString *p = [[L3DEngine shared] exportCurrentParamsString];
    if (p.length) {
        [UIPasteboard generalPasteboard].string = p;
        [self showAlert:@"已复制校准参数" message:[NSString stringWithFormat:@"已将官方校准参数 (%lu 字符) 复制到剪贴板。", (unsigned long)p.length]];
    } else {
        [self showAlert:@"导出失败" message:@"当前未读取到有效校准参数。"];
    }
}

- (void)onImportParams {
    NSString *clip = [UIPasteboard generalPasteboard].string;
    if (!clip.length) {
        [self showAlert:@"剪贴板为空" message:@"请先复制官方校准参数字符串后再试。"];
        return;
    }
    BOOL ok = [[L3DEngine shared] apply3DFanParamsString:clip];
    [self showAlert:(ok ? @"导入成功" : @"导入失败")
            message:(ok ? @"已全局保存并重载校准参数。" : @"剪贴板中未找到有效的 3D饭 参数数据。")];
    [self refreshStatus];
}

- (void)onShowOpticalReport {
    NSString *report = [[L3DEngine shared] opticalParamsReport];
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
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"重置校准参数？"
                                                                message:@"将恢复默认微调偏置并全局保存。"
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确认重置" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [[L3DEngine shared] resetCalibration];
        [self showAlert:@"已重置" message:@"用户校准偏置已恢复默认值。"];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onOpenAutoCalib {
    [self.view.window makeKeyAndVisible];
    UIViewController *vc = L3DCreateAutoCalibrationVC();
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)onOpenManualCalib {
    [self.view.window makeKeyAndVisible];
    UIViewController *vc = L3DCreateManualCalibrationVC();
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:vc animated:YES completion:nil];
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
// MARK: - L3DFloatingUI
// ============================================================================

@interface L3DFloatingUI ()
@property (nonatomic, strong, nullable) L3DOverlayWindow *overlayWindow;
@property (nonatomic, strong, nullable) L3DOverlayRootVC *overlayRootVC;
@property (nonatomic, strong, nullable) UIButton *pillButton;
@property (nonatomic, strong, nullable) NSTimer *retryTimer;
@property (nonatomic, assign) BOOL pillHiddenByUser;
@end

@implementation L3DFloatingUI

+ (instancetype)shared {
    static L3DFloatingUI *ui = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ui = [[L3DFloatingUI alloc] init];
    });
    return ui;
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
    [nc addObserver:self selector:@selector(ensureOverlayWindow) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(ensureOverlayWindow) name:UIWindowDidBecomeKeyNotification object:nil];
    if (@available(iOS 13.0, *)) {
        [nc addObserver:self selector:@selector(ensureOverlayWindow) name:UISceneDidActivateNotification object:nil];
    }
    [nc addObserver:self selector:@selector(updatePillAndEyeHUD) name:L3DEngineStateDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(updatePillAndEyeHUD) name:L3DEngineEyeStatusDidChangeNotification object:nil];

    dispatch_async(dispatch_get_main_queue(), ^{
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

- (void)attachShortcutToAppWindows:(UIWindowScene *)scene {
    if (!scene) return;
    for (UIWindow *w in scene.windows) {
        if (w == self.overlayWindow) continue;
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

    [self attachShortcutToAppWindows:scene];

    if (!self.overlayWindow) {
        L3DOverlayWindow *win = [[L3DOverlayWindow alloc] initWithWindowScene:scene];
        win.frame = scene.coordinateSpace.bounds;
        win.windowLevel = UIWindowLevelAlert + 100.0;
        win.backgroundColor = [UIColor clearColor];
        win.opaque = NO;

        L3DOverlayRootVC *rootVC = [[L3DOverlayRootVC alloc] init];
        win.rootViewController = rootVC;

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        CGFloat screenW = win.bounds.size.width;
        btn.frame = CGRectMake(MAX(16, screenW - 60), 140, 46, 46);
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
        [btn addTarget:self action:@selector(showControlPanel) forControlEvents:UIControlEventTouchUpInside];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPillPan:)];
        [btn addGestureRecognizer:pan];

        [rootVC.view addSubview:btn];
        rootVC.pillView = btn;
        win.interactiveView = btn;
        win.hidden = NO;

        self.overlayRootVC = rootVC;
        self.pillButton = btn;
        self.overlayWindow = win;
        [self updatePillAndEyeHUD];
    } else if (self.overlayWindow.windowScene != scene) {
        self.overlayWindow.windowScene = scene;
        self.overlayWindow.hidden = NO;
    }

    self.pillButton.hidden = self.pillHiddenByUser;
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
    if (self.overlayRootVC) {
        int dist = e.eyeTrackStatus;
        BOOL showDist = active && e.eyeTrackingEnabled && e.showEyeDistance;
        self.overlayRootVC.eyeDistPill.hidden = !showDist;
        if (showDist) {
            self.overlayRootVC.eyeDistPill.text = (dist > 0) ? [NSString stringWithFormat:@"%d mm", dist] : @"搜索人眼";
        }
        BOOL showAlert = active && e.eyeTrackingEnabled && e.showEyeDistanceAlert && (dist > 0 && dist < 300);
        self.overlayRootVC.eyeAlertBanner.hidden = !showAlert;
    }
}

- (void)onPillPan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *parent = v.superview;
    if (!v || !parent) return;
    CGPoint t = [pan translationInView:parent];
    CGPoint c = CGPointMake(v.center.x + t.x, v.center.y + t.y);
    c.x = MAX(26, MIN(parent.bounds.size.width - 26, c.x));
    c.y = MAX(48, MIN(parent.bounds.size.height - 48, c.y));
    v.center = c;
    [pan setTranslation:CGPointZero inView:parent];
}

- (void)onThreeFingerDoubleTap {
    self.pillHiddenByUser = NO;
    [self ensureOverlayWindow];
    if (self.pillButton) {
        self.pillButton.hidden = NO;
    }
    [self showControlPanel];
}

- (void)showControlPanel {
    [self ensureOverlayWindow];
    UIViewController *root = self.overlayWindow.rootViewController;
    if (!root || root.presentedViewController != nil) return;

    L3DControlSheetVC *sheet = [[L3DControlSheetVC alloc] init];
    __weak L3DFloatingUI *weakSelf = self;
    sheet.onHidePillBlock = ^{
        weakSelf.pillHiddenByUser = YES;
        weakSelf.pillButton.hidden = YES;
    };
    [root presentViewController:sheet animated:YES completion:nil];
}

@end
