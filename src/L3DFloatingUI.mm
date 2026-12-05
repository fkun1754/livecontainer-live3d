#import "L3DFloatingUI.h"
#import "L3DEngine.h"
#import "L3DCalibrationVC.h"
#import "L3DConnectSync.h"

// MARK: - Pass-through Overlay Window (stays above ALL app/game/video windows!)

@interface L3DOverlayRootVC : UIViewController
@property (nonatomic, weak) UIView *pillView;
@end

@implementation L3DOverlayRootVC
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
    UIView *v = self.pillView;
    if (v && self.view.bounds.size.width > 60 && self.view.bounds.size.height > 60) {
        CGPoint c = v.center;
        c.x = MAX(28, MIN(self.view.bounds.size.width - 28, c.x));
        c.y = MAX(52, MIN(self.view.bounds.size.height - 52, c.y));
        v.center = c;
    }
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

// MARK: - 1:1 Official 3DFan TDSettingView Control Panel

@interface L3DControlSheetVC : UIViewController
@property (nonatomic, strong) UISegmentedControl *displaySegment; // 显示模式: 2D / 3D
@property (nonatomic, strong) UISegmentedControl *sourceSegment;  // 片源格式: 2D / 3D左右 / 3D上下
@property (nonatomic, strong) UISegmentedControl *scaleSegment;   // 画面比例: 标准 / 满屏 / 全宽
@property (nonatomic, strong) UISwitch *eyeTrackSwitch;           // 人眼跟踪
@property (nonatomic, strong) UISwitch *plusModeSwitch;           // 3D效果增强模式
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong, nullable) NSTimer *statusTimer;
@property (nonatomic, copy, nullable) void (^onHidePillBlock)(void);
@end

@implementation L3DControlSheetVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.96];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor],
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:16],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-16],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:18],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-18],
    ]];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"3D 播放设置";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:18];
    [stack addArrangedSubview:title];

    L3DEngine *e = [L3DEngine shared];

    // 1. 显示模式 (Matches official TDSettingView k_display_format: 2D / 3D)
    self.displaySegment = [self addSegmentRowTo:stack
                                          title:@"显示模式"
                                          items:@[@"2D (原画)", @"3D"]
                                       selected:(NSInteger)e.displayFormat
                                         action:@selector(onDisplayFormatChanged:)];

    // 2. 片源格式 (Matches official TDSettingView k_source_format: 2D / 3D左右 / 3D上下)
    self.sourceSegment = [self addSegmentRowTo:stack
                                         title:@"片源格式"
                                         items:@[@"2D", @"3D 左右", @"3D 上下"]
                                      selected:(NSInteger)e.sourceFormat
                                        action:@selector(onSourceFormatChanged:)];

    // 3. 画面比例 (Matches official TDSettingView k_display_ratio: 标准 / 满屏 / 全宽)
    self.scaleSegment = [self addSegmentRowTo:stack
                                        title:@"画面比例"
                                        items:@[@"标准", @"满屏", @"3D 全宽"]
                                     selected:(NSInteger)e.scaleMode
                                       action:@selector(onScaleChanged:)];

    // 4. 官方开关 (人眼跟踪 + 3D效果增强模式)
    self.eyeTrackSwitch = [self addSwitchRowTo:stack title:@"人眼跟踪" on:e.eyeTrackingEnabled action:@selector(onEyeTrackChanged:)];
    self.plusModeSwitch = [self addSwitchRowTo:stack title:@"3D 效果增强模式" on:e.plusModeEnabled action:@selector(onPlusChanged:)];

    // 5. 官方校准与同步入口
    UIStackView *calibRow = [[UIStackView alloc] init];
    calibRow.axis = UILayoutConstraintAxisHorizontal;
    calibRow.spacing = 8;
    calibRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *autoBtn = [self makeBtn:@"自动校准" color:[UIColor systemIndigoColor] action:@selector(onOpenAutoCalib)];
    UIButton *manualBtn = [self makeBtn:@"手动校准" color:[UIColor systemBlueColor] action:@selector(onOpenManualCalib)];
    UIButton *syncBtn = [self makeBtn:@"3DFan 同步" color:[UIColor systemTealColor] action:@selector(onSync3DFan)];
    [calibRow addArrangedSubview:autoBtn];
    [calibRow addArrangedSubview:manualBtn];
    [calibRow addArrangedSubview:syncBtn];
    [stack addArrangedSubview:calibRow];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = [UIFont systemFontOfSize:12];
    self.statusLabel.textColor = [UIColor lightGrayColor];
    self.statusLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.statusLabel];

    UIStackView *bottom = [[UIStackView alloc] init];
    bottom.axis = UILayoutConstraintAxisHorizontal;
    bottom.spacing = 10;
    bottom.distribution = UIStackViewDistributionFillEqually;

    UIButton *hidePillBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [hidePillBtn setTitle:@"隐藏悬浮球 (三指双击呼出)" forState:UIControlStateNormal];
    [hidePillBtn setTitleColor:[UIColor lightGrayColor] forState:UIControlStateNormal];
    hidePillBtn.titleLabel.font = [UIFont systemFontOfSize:12];
    hidePillBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    hidePillBtn.layer.cornerRadius = 10;
    [hidePillBtn.heightAnchor constraintEqualToConstant:38].active = YES;
    [hidePillBtn addTarget:self action:@selector(onHidePill) forControlEvents:UIControlEventTouchUpInside];

    UIButton *doneBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [doneBtn setTitle:@"完成" forState:UIControlStateNormal];
    [doneBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    doneBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    doneBtn.backgroundColor = [UIColor colorWithWhite:0.28 alpha:1.0];
    doneBtn.layer.cornerRadius = 10;
    [doneBtn.heightAnchor constraintEqualToConstant:38].active = YES;
    [doneBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];

    [bottom addArrangedSubview:hidePillBtn];
    [bottom addArrangedSubview:doneBtn];
    [stack addArrangedSubview:bottom];

    [self refreshStatus];
    self.statusTimer = [NSTimer scheduledTimerWithTimeInterval:0.8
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

- (UISegmentedControl *)addSegmentRowTo:(UIStackView *)parent
                                  title:(NSString *)title
                                  items:(NSArray<NSString *> *)items
                               selected:(NSInteger)selected
                                 action:(SEL)action {
    UIStackView *box = [[UIStackView alloc] init];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 6;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title;
    lbl.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
    lbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];

    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
    seg.selectedSegmentIndex = selected;
    [seg addTarget:self action:action forControlEvents:UIControlEventValueChanged];

    [box addArrangedSubview:lbl];
    [box addArrangedSubview:seg];
    [parent addArrangedSubview:box];
    return seg;
}

- (UISwitch *)addSwitchRowTo:(UIStackView *)parent title:(NSString *)title on:(BOOL)on action:(SEL)action {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title;
    lbl.textColor = [UIColor whiteColor];
    lbl.font = [UIFont systemFontOfSize:14];

    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    [sw addTarget:self action:action forControlEvents:UIControlEventValueChanged];

    [row addArrangedSubview:lbl];
    [row addArrangedSubview:sw];
    [parent addArrangedSubview:row];
    return sw;
}

- (UIButton *)makeBtn:(NSString *)title color:(UIColor *)color action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    b.backgroundColor = color;
    b.layer.cornerRadius = 10;
    [b.heightAnchor constraintEqualToConstant:40].active = YES;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)refreshStatus {
    L3DEngine *e = [L3DEngine shared];
    NSString *calibStr = e.isCalibrated ? @"已校准" : @"未校准";
    NSString *eyeStr = !e.eyeTrackingEnabled ? @"关" : (e.eyeTrackStatus > 0 ? [NSString stringWithFormat:@"%dmm", e.eyeTrackStatus] : @"搜索中");
    self.statusLabel.text = [NSString stringWithFormat:@"校准: %@ | 人眼: %@ | 画面源: %@ (%lu帧)",
                             calibStr, eyeStr, e.lastRenderBackend, (unsigned long)e.renderedFrameCount];
}

- (void)onDisplayFormatChanged:(UISegmentedControl *)seg {
    [L3DEngine shared].displayFormat = (L3DDisplayFormat)seg.selectedSegmentIndex;
    [self refreshStatus];
}

- (void)onSourceFormatChanged:(UISegmentedControl *)seg {
    L3DEngine *e = [L3DEngine shared];
    e.sourceFormat = (L3DSourceFormat)seg.selectedSegmentIndex;
    // Official UX: picking a source format while in 2D automatically switches display to 3D!
    if (e.displayFormat == L3DDisplayFormat2D) {
        e.displayFormat = L3DDisplayFormat3D;
        self.displaySegment.selectedSegmentIndex = L3DDisplayFormat3D;
    }
    [self refreshStatus];
}

- (void)onScaleChanged:(UISegmentedControl *)seg {
    [L3DEngine shared].scaleMode = (L3DScaleMode)seg.selectedSegmentIndex;
}

- (void)onEyeTrackChanged:(UISwitch *)sw {
    [L3DEngine shared].eyeTrackingEnabled = sw.on;
    [self refreshStatus];
}

- (void)onPlusChanged:(UISwitch *)sw {
    [L3DEngine shared].plusModeEnabled = sw.on;
}

- (void)onSync3DFan {
    L3DRequest3DFanSync(self);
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

@end

// MARK: - L3DFloatingUI

@interface L3DFloatingUI ()
@property (nonatomic, strong, nullable) L3DOverlayWindow *overlayWindow;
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
    [nc addObserver:self selector:@selector(updatePillAppearance) name:L3DEngineStateDidChangeNotification object:nil];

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
        rootVC.view.backgroundColor = [UIColor clearColor];
        win.rootViewController = rootVC;

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        CGFloat screenW = win.bounds.size.width;
        btn.frame = CGRectMake(MAX(16, screenW - 58), 140, 46, 46);
        btn.layer.cornerRadius = 23;
        btn.layer.borderWidth = 1.8;
        btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.8].CGColor;
        btn.layer.shadowColor = [UIColor blackColor].CGColor;
        btn.layer.shadowOpacity = 0.45;
        btn.layer.shadowRadius = 4;
        btn.layer.shadowOffset = CGSizeMake(0, 2);
        btn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
        [btn setTitle:@"3D" forState:UIControlStateNormal];
        [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [btn addTarget:self action:@selector(showControlPanel) forControlEvents:UIControlEventTouchUpInside];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPillPan:)];
        [btn addGestureRecognizer:pan];

        [rootVC.view addSubview:btn];
        rootVC.pillView = btn;
        win.interactiveView = btn;
        win.hidden = NO;

        self.pillButton = btn;
        self.overlayWindow = win;
        [self updatePillAppearance];
    } else if (self.overlayWindow.windowScene != scene) {
        self.overlayWindow.windowScene = scene;
        self.overlayWindow.hidden = NO;
    }

    self.pillButton.hidden = self.pillHiddenByUser;
}

- (void)updatePillAppearance {
    if (!self.pillButton) return;
    BOOL active = ([L3DEngine shared].displayFormat == L3DDisplayFormat3D);
    self.pillButton.backgroundColor = active
        ? [[UIColor systemIndigoColor] colorWithAlphaComponent:0.92]
        : [UIColor colorWithWhite:0.08 alpha:0.68];
}

- (void)onPillPan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *parent = v.superview;
    if (!v || !parent) return;
    CGPoint t = [pan translationInView:parent];
    CGPoint c = CGPointMake(v.center.x + t.x, v.center.y + t.y);
    c.x = MAX(26, MIN(parent.bounds.size.width - 26, c.x));
    c.y = MAX(50, MIN(parent.bounds.size.height - 50, c.y));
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
    if (@available(iOS 15.0, *)) {
        sheet.modalPresentationStyle = UIModalPresentationPageSheet;
        UISheetPresentationController *spc = sheet.sheetPresentationController;
        if (spc) {
            spc.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
            spc.prefersGrabberVisible = YES;
        }
    }
    __weak L3DFloatingUI *weakSelf = self;
    sheet.onHidePillBlock = ^{
        weakSelf.pillHiddenByUser = YES;
        weakSelf.pillButton.hidden = YES;
    };
    [root presentViewController:sheet animated:YES completion:nil];
}

@end
