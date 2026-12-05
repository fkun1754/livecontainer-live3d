#import "ProtoSettingsVC.h"
#import "ProtoS3DCore.h"
#import "ProtoV3DMTKView.h"

@interface ProtoSettingsVC ()
@property (nonatomic, strong) UIView *backdropView;
@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *contentStack;

@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *landscapeConstraints;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *portraitConstraints;

// Source format buttons (all 7 official S3dapi formats)
@property (nonatomic, strong) NSMutableArray<UIButton *> *sourceButtons;
@property (nonatomic, strong) UISegmentedControl *displaySeg;
@property (nonatomic, strong) UISegmentedControl *scaleSeg;
@property (nonatomic, strong) UISegmentedControl *playCtrlSeg;
@property (nonatomic, strong) UISwitch *autoDetectSwitch;
@property (nonatomic, strong) UISwitch *eyeTrackSwitch;
@property (nonatomic, strong) UISwitch *eyeDistSwitch;
@property (nonatomic, strong) UISwitch *eyeAlertSwitch;
@property (nonatomic, strong) UISwitch *plusModeSwitch;
@property (nonatomic, strong) UISwitch *rotateSwitch;
@property (nonatomic, strong) UISlider *offsetXSlider;
@property (nonatomic, strong) UILabel *offsetXValueLabel;
@property (nonatomic, strong) UISegmentedControl *depthSeg;
@end

@implementation ProtoSettingsVC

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

    // Dimmed backdrop (tap outside to close)
    self.backdropView = [[UIView alloc] init];
    self.backdropView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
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

    // Main panel container (explicit concrete bounds in BOTH portrait & landscape!)
    self.panelView = [[UIView alloc] init];
    self.panelView.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.10 alpha:0.95];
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
        [self.panelView.heightAnchor constraintEqualToAnchor:self.view.heightAnchor multiplier:0.78],
    ];

    // Header bar
    UIView *header = [[UIView alloc] init];
    header.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [self.panelView addSubview:header];

    UILabel *titleLbl = [[UILabel alloc] init];
    titleLbl.text = @"3D 设置与光学实验室";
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

    // ScrollView filling panel below header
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
        [header.heightAnchor constraintEqualToConstant:46],

        [titleLbl.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [titleLbl.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-14],
        [closeBtn.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],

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
    [self syncFromState];
    [self updateOrientationLayout];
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

// MARK: - UI Helpers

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
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.78 alpha:1.0]} forState:UIControlStateNormal];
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
        sl.textColor = [UIColor colorWithWhite:0.60 alpha:1.0];
        sl.font = [UIFont systemFontOfSize:11];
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
    b.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    b.backgroundColor = color;
    b.layer.cornerRadius = 8;
    b.tag = tag;
    b.contentEdgeInsets = UIEdgeInsetsMake(8, 6, 8, 6);
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

// MARK: - Build Official 3D Settings Sections

- (void)buildControls {
    // 1. Display & Format (Official TDSettingView: k_display_format, k_source_format, k_display_ratio)
    [self addSectionHeader:@"显示与片源格式（官方全模式）"];
    UIStackView *s1 = nil;
    [self makeCardWithStack:&s1];

    self.displaySeg = [self addSegmentedTo:s1 title:@"显示模式" items:@[@"3D 合成", @"2D 原画"] action:@selector(onDisplayChanged:)];

    UILabel *srcLbl = [[UILabel alloc] init];
    srcLbl.text = @"片源格式（常规 / VR 180° / VR 360°）";
    srcLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    srcLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [s1 addArrangedSubview:srcLbl];

    NSArray<NSArray<NSDictionary *> *> *rows = @[
        @[
            @{@"t": @"2D (AI转3D)", @"v": @0},
            @{@"t": @"3D 左右", @"v": @1},
            @{@"t": @"3D 上下", @"v": @2},
        ],
        @[
            @{@"t": @"VR 180° 上下", @"v": @4},
            @{@"t": @"VR 180° 左右", @"v": @5},
        ],
        @[
            @{@"t": @"VR 360° 上下", @"v": @6},
            @{@"t": @"VR 360° 左右", @"v": @7},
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

    self.autoDetectSwitch = [self addSwitchTo:s1 title:@"自动识别 2D/3D 片源" subtitle:@"调用官方 S3DUtil 图像/视频帧自动判定" action:@selector(onAutoDetectChanged:)];

    self.scaleSeg = [self addSegmentedTo:s1 title:@"画面比例" items:@[@"满屏", @"标准", @"3D 全宽"] action:@selector(onScaleChanged:)];
    self.playCtrlSeg = [self addSegmentedTo:s1 title:@"播放控制" items:@[@"单片循环", @"单片播放", @"列表循环"] action:@selector(onPlayCtrlChanged:)];

    // 2. Eye Tracking & Distance Protection (Official TDSettingView: k_eye_track, k_show_eye_distance, k_warning_distance)
    [self addSectionHeader:@"人眼追踪与用眼保护"];
    UIStackView *s2 = nil;
    [self makeCardWithStack:&s2];
    self.eyeTrackSwitch = [self addSwitchTo:s2 title:@"人眼跟踪" subtitle:@"前置摄像头实时追踪双眼位置与距离" action:@selector(onEyeTrackChanged:)];
    self.eyeDistSwitch  = [self addSwitchTo:s2 title:@"显示人眼距离" subtitle:@"在画面右上角显示实时观看距离 (mm)" action:@selector(onEyeDistChanged:)];
    self.eyeAlertSwitch = [self addSwitchTo:s2 title:@"距离过近提醒" subtitle:@"距离小于 300mm 时弹出护眼提示条" action:@selector(onEyeAlertChanged:)];

    // 3. Advanced 3D Tuning (Official MS3DApi: setPlusMode, setImageRotate, setOffsetXValue, setDepthDisCount, VR/Zoom reset)
    [self addSectionHeader:@"3D 进阶与视角微调"];
    UIStackView *s3 = nil;
    [self makeCardWithStack:&s3];
    self.plusModeSwitch = [self addSwitchTo:s3 title:@"3D 效果增强模式" subtitle:@"MS3DApi setPlusMode:" action:@selector(onPlusModeChanged:)];
    self.rotateSwitch   = [self addSwitchTo:s3 title:@"画面旋转 90°" subtitle:@"MS3DApi setImageRotate: (适配竖拍视频)" action:@selector(onRotateChanged:)];

    // OffsetX parallax slider
    UIStackView *offRow = [[UIStackView alloc] init];
    offRow.axis = UILayoutConstraintAxisHorizontal;
    offRow.distribution = UIStackViewDistributionEqualSpacing;
    UILabel *offLbl = [[UILabel alloc] init];
    offLbl.text = @"3D 视差偏移 (OffsetX)";
    offLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    offLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.offsetXValueLabel = [[UILabel alloc] init];
    self.offsetXValueLabel.text = @"0.000";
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

    self.depthSeg = [self addSegmentedTo:s3 title:@"2D→3D AI 景深计算间隔 (省电/流畅)" items:@[@"1帧", @"2帧", @"3帧", @"4帧", @"5帧"] action:@selector(onDepthChanged:)];

    UIStackView *resetRow = [[UIStackView alloc] init];
    resetRow.axis = UILayoutConstraintAxisHorizontal;
    resetRow.spacing = 8;
    resetRow.distribution = UIStackViewDistributionFillEqually;
    [resetRow addArrangedSubview:[self makePillButton:@"偏移归零" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onResetOffsetX)]];
    [resetRow addArrangedSubview:[self makePillButton:@"重置缩放 / VR视角" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onResetTransform)]];
    [s3 addArrangedSubview:resetRow];

    // 4. Calibration & Config Management
    [self addSectionHeader:@"光栅校准与参数同步"];
    UIStackView *s4 = nil;
    [self makeCardWithStack:&s4];

    UIStackView *calRow = [[UIStackView alloc] init];
    calRow.axis = UILayoutConstraintAxisHorizontal;
    calRow.spacing = 6;
    calRow.distribution = UIStackViewDistributionFillEqually;
    [calRow addArrangedSubview:[self makePillButton:@"自动校准(镜子)" color:[UIColor systemIndigoColor] tag:0 action:@selector(onAutoCalib)]];
    [calRow addArrangedSubview:[self makePillButton:@"手动校准 V2" color:[UIColor systemBlueColor] tag:0 action:@selector(onManualCalib)]];
    [calRow addArrangedSubview:[self makePillButton:@"3D饭 同步" color:[UIColor systemTealColor] tag:0 action:@selector(onSync3DFan)]];
    [s4 addArrangedSubview:calRow];

    UIStackView *ioRow = [[UIStackView alloc] init];
    ioRow.axis = UILayoutConstraintAxisHorizontal;
    ioRow.spacing = 6;
    ioRow.distribution = UIStackViewDistributionFillEqually;
    [ioRow addArrangedSubview:[self makePillButton:@"复制校准参数" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onExportParams)]];
    [ioRow addArrangedSubview:[self makePillButton:@"粘贴导入参数" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onImportParams)]];
    [s4 addArrangedSubview:ioRow];

    UIStackView *labRow = [[UIStackView alloc] init];
    labRow.axis = UILayoutConstraintAxisHorizontal;
    labRow.spacing = 6;
    labRow.distribution = UIStackViewDistributionFillEqually;
    [labRow addArrangedSubview:[self makePillButton:@"查看底层光学参数" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onShowOpticalReport)]];
    [labRow addArrangedSubview:[self makePillButton:@"重置校准参数" color:[UIColor colorWithRed:0.65 green:0.18 blue:0.20 alpha:0.9] tag:0 action:@selector(onResetCalib)]];
    [s4 addArrangedSubview:labRow];
}

- (void)syncFromState {
    ProtoV3DMTKView *v = self.v3dView;
    if (!v) return;
    self.displaySeg.selectedSegmentIndex = (v.outTextureType == 0) ? 0 : 1;
    self.scaleSeg.selectedSegmentIndex = MAX(0, MIN(2, v.outscaleType));
    self.playCtrlSeg.selectedSegmentIndex = MAX(0, MIN(2, (NSInteger)self.playControlMode));
    self.autoDetectSwitch.on = self.autoDetect3D;
    self.eyeTrackSwitch.on = v.eyeTrackingEnabled;
    self.eyeDistSwitch.on = self.showEyeDistance;
    self.eyeAlertSwitch.on = self.showEyeDistanceAlert;
    self.plusModeSwitch.on = v.plusModeEnabled;
    self.rotateSwitch.on = (v.imageRotate != 0);
    self.offsetXSlider.value = v.offsetXValue;
    self.offsetXValueLabel.text = [NSString stringWithFormat:@"%+.3f", v.offsetXValue];
    self.depthSeg.selectedSegmentIndex = MAX(0, MIN(4, v.depthDiscount - 1));
    [self refreshSourceButtonHighlights];
}

- (void)refreshSourceButtonHighlights {
    int cur = self.v3dView ? self.v3dView.inTextureType : 1;
    UIColor *activeColor = [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:1.0];
    UIColor *idleColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    for (UIButton *b in self.sourceButtons) {
        BOOL sel = (b.tag == cur);
        b.backgroundColor = sel ? activeColor : idleColor;
        b.layer.borderWidth = sel ? 1.2 : 0.0;
        b.layer.borderColor = sel ? [UIColor whiteColor].CGColor : nil;
    }
}

// MARK: - Actions

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onDisplayChanged:(UISegmentedControl *)seg {
    self.v3dView.outTextureType = (int)seg.selectedSegmentIndex;
}

- (void)onSourceBtnTap:(UIButton *)btn {
    self.v3dView.inTextureType = (int)btn.tag;
    if (self.v3dView.outTextureType != 0) {
        self.v3dView.outTextureType = 0;
        self.displaySeg.selectedSegmentIndex = 0;
    }
    [self refreshSourceButtonHighlights];
    if ([self.v3dView isPanoramaFormat]) {
        [self.delegate settingsDidRequestToast:[NSString stringWithFormat:@"已切换 %@（单指拖视角，双指调视野）", [ProtoV3DMTKView nameForInTextureType:(int)btn.tag]]];
    }
}

- (void)onAutoDetectChanged:(UISwitch *)sw {
    self.autoDetect3D = sw.on;
    [self.delegate settingsDidChangeAutoDetect3D:sw.on];
}

- (void)onScaleChanged:(UISegmentedControl *)seg {
    self.v3dView.outscaleType = (int)seg.selectedSegmentIndex;
}

- (void)onPlayCtrlChanged:(UISegmentedControl *)seg {
    self.playControlMode = (ProtoPlayControlMode)seg.selectedSegmentIndex;
    [self.delegate settingsDidChangePlayControl:self.playControlMode];
}

- (void)onEyeTrackChanged:(UISwitch *)sw {
    self.v3dView.eyeTrackingEnabled = sw.on;
}

- (void)onEyeDistChanged:(UISwitch *)sw {
    self.showEyeDistance = sw.on;
    [self.delegate settingsDidChangeShowEyeDistance:sw.on];
}

- (void)onEyeAlertChanged:(UISwitch *)sw {
    self.showEyeDistanceAlert = sw.on;
    [self.delegate settingsDidChangeShowEyeDistanceAlert:sw.on];
}

- (void)onPlusModeChanged:(UISwitch *)sw {
    self.v3dView.plusModeEnabled = sw.on;
}

- (void)onRotateChanged:(UISwitch *)sw {
    self.v3dView.imageRotate = sw.on ? 1 : 0;
}

- (void)onOffsetXChanged:(UISlider *)slider {
    self.v3dView.offsetXValue = slider.value;
    self.offsetXValueLabel.text = [NSString stringWithFormat:@"%+.3f", slider.value];
}

- (void)onResetOffsetX {
    self.offsetXSlider.value = 0.0f;
    self.v3dView.offsetXValue = 0.0f;
    self.offsetXValueLabel.text = @"+0.000";
}

- (void)onDepthChanged:(UISegmentedControl *)seg {
    self.v3dView.depthDiscount = (int)seg.selectedSegmentIndex + 1;
}

- (void)onResetTransform {
    [self.v3dView resetViewTransform];
    [self.delegate settingsDidRequestResetTransform];
}

- (void)onAutoCalib {
    id<ProtoSettingsDelegate> d = self.delegate;
    [self dismissViewControllerAnimated:YES completion:^{
        [d settingsDidRequestAutoCalib];
    }];
}

- (void)onManualCalib {
    id<ProtoSettingsDelegate> d = self.delegate;
    [self dismissViewControllerAnimated:YES completion:^{
        [d settingsDidRequestManualCalib];
    }];
}

- (void)onSync3DFan {
    id<ProtoSettingsDelegate> d = self.delegate;
    [self dismissViewControllerAnimated:YES completion:^{
        [d settingsDidRequestSync3DFan];
    }];
}

- (void)onExportParams {
    NSString *p = ProtoExportCalibrationParams();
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
    int r = ProtoImportCalibrationParams(clip);
    if (r > 0) {
        [self.v3dView reloadCalibrationParams];
        [self showAlert:@"导入成功" message:@"已通过官方 MS3DApi flushParams: 写入并重载校准参数！"];
    } else {
        [self showAlert:@"导入失败" message:[NSString stringWithFormat:@"flushParams 返回 %d，请确认剪贴板内容是有效的官方参数串。", r]];
    }
}

- (void)onShowOpticalReport {
    NSString *report = self.v3dView ? [self.v3dView opticalParamsReport] : @"未初始化";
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
                                                                message:@"将调用官方 MS3DApi setReset + setSave 恢复默认微调偏置。"
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确认重置" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [self.v3dView resetCalibrationToDefaults];
        [self showAlert:@"已重置" message:@"用户校准偏置已恢复默认值。"];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)showAlert:(NSString *)title message:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end
