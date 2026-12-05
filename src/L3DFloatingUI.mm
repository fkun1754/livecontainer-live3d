#import "L3DFloatingUI.h"
#import "L3DEngine.h"
#import "L3DCalibrationVC.h"

// MARK: - Pass-through Overlay Window (stays above ALL app/game/video windows!)

@interface L3DOverlayRootVC : UIViewController
@end

@implementation L3DOverlayRootVC
- (BOOL)prefersStatusBarHidden {
    return NO;
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAll;
}
@end

@interface L3DOverlayWindow : UIWindow
@property (nonatomic, weak) UIView *interactiveView;
@end

@implementation L3DOverlayWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // When presenting a modal (Control Sheet or Calibration VC), accept all touches normally
    if (self.rootViewController.presentedViewController != nil) {
        return [super hitTest:point withEvent:event];
    }
    // Otherwise ONLY intercept touches on the floating pill button; pass everything else through!
    if (self.interactiveView && !self.interactiveView.hidden && self.interactiveView.alpha > 0.01) {
        CGPoint localPt = [self convertPoint:point toView:self.interactiveView];
        if ([self.interactiveView pointInside:localPt withEvent:event]) {
            return self.interactiveView;
        }
    }
    return nil;
}

@end

// MARK: - Control Sheet View Controller

@interface L3DControlSheetVC : UIViewController
@property (nonatomic, strong) UISegmentedControl *modeSegment;
@property (nonatomic, strong) UISegmentedControl *scaleSegment;
@property (nonatomic, strong) UISwitch *eyeTrackSwitch;
@property (nonatomic, strong) UISwitch *plusModeSwitch;
@property (nonatomic, strong) UISwitch *flipXSwitch;
@property (nonatomic, strong) UISlider *offsetSlider;
@property (nonatomic, strong) UISlider *depthSlider;
@property (nonatomic, strong) UILabel *eyeStatusLabel;
@property (nonatomic, copy, nullable) void (^onHidePillBlock)(void);
@end

@implementation L3DControlSheetVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.95];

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
    title.text = @"Live3D 裸眼 3D 控制台";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:18];
    [stack addArrangedSubview:title];

    L3DEngine *e = [L3DEngine shared];

    self.modeSegment = [[UISegmentedControl alloc] initWithItems:@[@"关闭 2D", @"AI 2D→3D", @"左右 3D", @"上下 3D"]];
    self.modeSegment.selectedSegmentIndex = (NSInteger)e.inputMode;
    [self.modeSegment addTarget:self action:@selector(onModeChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:self.modeSegment];

    self.scaleSegment = [[UISegmentedControl alloc] initWithItems:@[@"适应 Fit", @"铺满 Fill", @"全宽 Full"]];
    self.scaleSegment.selectedSegmentIndex = (NSInteger)e.scaleMode;
    [self.scaleSegment addTarget:self action:@selector(onScaleChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:self.scaleSegment];

    self.eyeTrackSwitch = [self addSwitchRowTo:stack title:@"前置人眼追踪 (EyeTrack)" on:e.eyeTrackingEnabled action:@selector(onEyeTrackChanged:)];
    self.plusModeSwitch = [self addSwitchRowTo:stack title:@"3D 效果增强模式 (Plus)" on:e.plusModeEnabled action:@selector(onPlusChanged:)];
    self.flipXSwitch = [self addSwitchRowTo:stack title:@"左右眼互换 (FlipX)" on:e.flipX action:@selector(onFlipXChanged:)];

    self.eyeStatusLabel = [[UILabel alloc] init];
    self.eyeStatusLabel.font = [UIFont systemFontOfSize:12];
    self.eyeStatusLabel.textColor = [UIColor systemTealColor];
    self.eyeStatusLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.eyeStatusLabel];

    self.offsetSlider = [self addSliderRowTo:stack title:@"相位微调 (Offset)" min:-1.0f max:1.0f value:e.offsetX action:@selector(onOffsetChanged:)];
    self.depthSlider = [self addSliderRowTo:stack title:@"景深强度 (Depth)" min:1.0f max:20.0f value:(float)e.depthStrength action:@selector(onDepthChanged:)];

    UIButton *calibBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [calibBtn setTitle:@"打开 3D 光学膜校准界面" forState:UIControlStateNormal];
    [calibBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    calibBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    calibBtn.backgroundColor = [UIColor systemIndigoColor];
    calibBtn.layer.cornerRadius = 12;
    [calibBtn.heightAnchor constraintEqualToConstant:44].active = YES;
    [calibBtn addTarget:self action:@selector(onOpenCalibration) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:calibBtn];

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
    [doneBtn setTitle:@"关闭面板" forState:UIControlStateNormal];
    [doneBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    doneBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    doneBtn.backgroundColor = [UIColor systemBlueColor];
    doneBtn.layer.cornerRadius = 10;
    [doneBtn.heightAnchor constraintEqualToConstant:38].active = YES;
    [doneBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];

    [bottom addArrangedSubview:hidePillBtn];
    [bottom addArrangedSubview:doneBtn];
    [stack addArrangedSubview:bottom];

    [self refreshEyeStatus];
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

- (UISlider *)addSliderRowTo:(UIStackView *)parent title:(NSString *)title min:(float)min max:(float)max value:(float)val action:(SEL)action {
    UIStackView *box = [[UIStackView alloc] init];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 4;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title;
    lbl.textColor = [UIColor lightGrayColor];
    lbl.font = [UIFont systemFontOfSize:12];

    UISlider *sl = [[UISlider alloc] init];
    sl.minimumValue = min;
    sl.maximumValue = max;
    sl.value = val;
    [sl addTarget:self action:action forControlEvents:UIControlEventValueChanged];

    [box addArrangedSubview:lbl];
    [box addArrangedSubview:sl];
    [parent addArrangedSubview:box];
    return sl;
}

- (void)refreshEyeStatus {
    L3DEngine *e = [L3DEngine shared];
    if (e.lastErrorMessage.length) {
        self.eyeStatusLabel.text = [NSString stringWithFormat:@"状态: %@", e.lastErrorMessage];
    } else if (!e.eyeTrackingEnabled) {
        self.eyeStatusLabel.text = @"人眼追踪: 已关闭";
    } else if (e.eyeTrackStatus > 0) {
        self.eyeStatusLabel.text = [NSString stringWithFormat:@"人眼追踪: 已锁定 (距离 %d)", e.eyeTrackStatus];
    } else {
        self.eyeStatusLabel.text = @"人眼追踪: 搜索中...";
    }
}

- (void)onModeChanged:(UISegmentedControl *)seg {
    [L3DEngine shared].inputMode = (L3DInputMode)seg.selectedSegmentIndex;
    [self refreshEyeStatus];
}

- (void)onScaleChanged:(UISegmentedControl *)seg {
    [L3DEngine shared].scaleMode = (L3DScaleMode)seg.selectedSegmentIndex;
}

- (void)onEyeTrackChanged:(UISwitch *)sw {
    [L3DEngine shared].eyeTrackingEnabled = sw.on;
    [self refreshEyeStatus];
}

- (void)onPlusChanged:(UISwitch *)sw {
    [L3DEngine shared].plusModeEnabled = sw.on;
}

- (void)onFlipXChanged:(UISwitch *)sw {
    [L3DEngine shared].flipX = sw.on;
}

- (void)onOffsetChanged:(UISlider *)sl {
    [L3DEngine shared].offsetX = sl.value;
}

- (void)onDepthChanged:(UISlider *)sl {
    [L3DEngine shared].depthStrength = (int)roundf(sl.value);
}

- (void)onOpenCalibration {
    L3DCalibrationVC *vc = [[L3DCalibrationVC alloc] init];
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
        win.interactiveView = btn;
        win.hidden = NO;

        self.pillButton = btn;
        self.overlayWindow = win;
        [self updatePillAppearance];
        NSLog(@"[Live3D] Overlay window attached to scene %@", scene);
    } else if (self.overlayWindow.windowScene != scene) {
        self.overlayWindow.windowScene = scene;
        self.overlayWindow.hidden = NO;
    }

    self.pillButton.hidden = self.pillHiddenByUser;
}

- (void)updatePillAppearance {
    if (!self.pillButton) return;
    BOOL active = [L3DEngine shared].isActive;
    self.pillButton.backgroundColor = active
        ? [[UIColor systemIndigoColor] colorWithAlphaComponent:0.92]
        : [[UIColor colorWithWhite:0.08 alpha:0.68] copy];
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
