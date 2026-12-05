#import "ProtoCalibrationVC.h"
#import "ProtoS3DCore.h"
#import "ProtoV3DMTKView.h"
#import <AVFoundation/AVFoundation.h>
#import <exception>

// ============================================================================
// MARK: - 1. 1:1 Official Manual Calibration V2 (Notice + 3 Steps, Landscape)
// ============================================================================

@interface ProtoManualCalibVC ()
@property (nonatomic, strong) ProtoV3DMTKView *renderView;
@property (nonatomic, assign) NSInteger step; // 1 = Rotate + Horizontal Line, 2 = CotFix + Vertical Lines, 3 = Move + Giraffe
@property (nonatomic, assign) double initLcdRotate;
@property (nonatomic, assign) double initLcdMove;

@property (nonatomic, strong) UIView *noticeOverlay;
@property (nonatomic, strong) UIButton *backBtn;
@property (nonatomic, strong) UILabel *eyeDistLabel;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) UILabel *paramLabel;
@property (nonatomic, strong) UISlider *verticalSlider;
@property (nonatomic, strong) UIButton *minusBtn;
@property (nonatomic, strong) UIButton *plusBtn;
@property (nonatomic, strong) UIButton *resetStepBtn;
@property (nonatomic, strong) UIButton *prevBtn;
@property (nonatomic, strong) UIButton *nextBtn;
@property (nonatomic, strong) UIButton *saveBtn;
@property (nonatomic, strong) UIView *guideLineV1;
@property (nonatomic, strong) UIView *guideLineV2;
@property (nonatomic, strong) UIView *guideLineH;
@end

@implementation ProtoManualCalibVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];

    // 1:1 official TDHandAdjust2ViewV2 uses V3DMTKView(isManualCalibration: YES)
    self.renderView = [[ProtoV3DMTKView alloc] initWithFrame:self.view.bounds isManualCalibration:YES];
    self.renderView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.renderView.s3dOrientation = 0; // Landscape
    self.renderView.inTextureType = 1;  // Official V3DMTKView default = 1
    [self.view addSubview:self.renderView];

    __weak ProtoManualCalibVC *weakSelf = self;
    self.renderView.onEyeStatusChanged = ^(int distMM) {
        weakSelf.eyeDistLabel.text = (distMM > 0)
            ? [NSString stringWithFormat:@"👁 %dmm", distMM]
            : @"👁 请正视屏幕";
    };

    id<ProtoMS3DApi> api = self.renderView.s3dapi;
    self.initLcdRotate = [api respondsToSelector:@selector(getUserRotate)] ? [api getUserRotate] : 0.0;
    self.initLcdMove   = [api respondsToSelector:@selector(getUserMove)] ? [api getUserMove] : 0.0;

    [self buildHUD];
    [self buildNoticeOverlay];
    [self enterStep:1];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self requestLandscape];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.renderView shutdown];
}

- (void)requestLandscape {
    if (@available(iOS 16.0, *)) {
        UIWindowScene *ws = self.view.window.windowScene;
        if (ws) {
            UIWindowSceneGeometryPreferencesIOS *prefs = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscapeRight];
            [ws requestGeometryUpdateWithPreferences:prefs errorHandler:nil];
        }
    }
}

- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscapeRight; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation { return UIInterfaceOrientationLandscapeRight; }
- (BOOL)prefersStatusBarHidden { return YES; }

- (UIButton *)makeCircleBtn:(NSString *)title action:(SEL)sel {
    UIColor *cyan = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:cyan forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    b.layer.cornerRadius = 18;
    b.layer.borderWidth = 1.5;
    b.layer.borderColor = cyan.CGColor;
    b.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.35];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton *)makeActionBtn:(NSString *)title action:(SEL)sel {
    UIColor *cyan = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:cyan forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    b.layer.cornerRadius = 8;
    b.layer.borderWidth = 1.2;
    b.layer.borderColor = cyan.CGColor;
    b.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildHUD {
    UIColor *green = [UIColor colorWithRed:0.15 green:1.0 blue:0.25 alpha:0.9];
    UIColor *cyan = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];

    self.guideLineV1 = [[UIView alloc] init];
    self.guideLineV1.backgroundColor = green;
    self.guideLineV1.userInteractionEnabled = NO;
    [self.view addSubview:self.guideLineV1];

    self.guideLineV2 = [[UIView alloc] init];
    self.guideLineV2.backgroundColor = green;
    self.guideLineV2.userInteractionEnabled = NO;
    [self.view addSubview:self.guideLineV2];

    self.guideLineH = [[UIView alloc] init];
    self.guideLineH.backgroundColor = green;
    self.guideLineH.userInteractionEnabled = NO;
    [self.view addSubview:self.guideLineH];

    self.backBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.backBtn setTitle:@"← 返回" forState:UIControlStateNormal];
    [self.backBtn setTitleColor:cyan forState:UIControlStateNormal];
    self.backBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [self.backBtn addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.backBtn];

    self.eyeDistLabel = [[UILabel alloc] init];
    self.eyeDistLabel.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    self.eyeDistLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightMedium];
    self.eyeDistLabel.text = @"👁 请正视屏幕";
    [self.view addSubview:self.eyeDistLabel];

    self.hintLabel = [[UILabel alloc] init];
    self.hintLabel.textColor = [UIColor whiteColor];
    self.hintLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    self.hintLabel.layer.cornerRadius = 8;
    self.hintLabel.clipsToBounds = YES;
    [self.view addSubview:self.hintLabel];

    self.paramLabel = [[UILabel alloc] init];
    self.paramLabel.textColor = [UIColor colorWithWhite:0.80 alpha:0.95];
    self.paramLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.paramLabel.textAlignment = NSTextAlignmentRight;
    self.paramLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.35];
    self.paramLabel.layer.cornerRadius = 6;
    self.paramLabel.clipsToBounds = YES;
    [self.view addSubview:self.paramLabel];

    self.minusBtn = [self makeCircleBtn:@"−" action:@selector(onDec)];
    self.plusBtn  = [self makeCircleBtn:@"+" action:@selector(onInc)];
    [self.view addSubview:self.minusBtn];
    [self.view addSubview:self.plusBtn];

    self.verticalSlider = [[UISlider alloc] init];
    self.verticalSlider.minimumValue = -150.0f;
    self.verticalSlider.maximumValue = 150.0f;
    self.verticalSlider.value = 0.0f;
    self.verticalSlider.minimumTrackTintColor = cyan;
    self.verticalSlider.maximumTrackTintColor = [UIColor whiteColor];
    self.verticalSlider.thumbTintColor = [UIColor whiteColor];
    self.verticalSlider.transform = CGAffineTransformMakeRotation(M_PI_2);
    [self.verticalSlider addTarget:self action:@selector(onSliderChanged) forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:self.verticalSlider];

    self.resetStepBtn = [self makeActionBtn:@"归零" action:@selector(onResetStep)];
    self.prevBtn = [self makeActionBtn:@"上一步" action:@selector(onPrev)];
    self.nextBtn = [self makeActionBtn:@"下一步" action:@selector(onNext)];
    self.saveBtn = [self makeActionBtn:@"保存" action:@selector(onSave)];
    [self.view addSubview:self.resetStepBtn];
    [self.view addSubview:self.prevBtn];
    [self.view addSubview:self.nextBtn];
    [self.view addSubview:self.saveBtn];
}

// Official TDHandAdjust1ViewV2 5-point notice card
- (void)buildNoticeOverlay {
    self.noticeOverlay = [[UIView alloc] initWithFrame:self.view.bounds];
    self.noticeOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.noticeOverlay.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.94];
    [self.view addSubview:self.noticeOverlay];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor colorWithWhite:0.12 alpha:1.0];
    card.layer.cornerRadius = 16;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.noticeOverlay addSubview:card];

    UIStackView *st = [[UIStackView alloc] init];
    st.axis = UILayoutConstraintAxisVertical;
    st.spacing = 10;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:st];

    UILabel *t = [[UILabel alloc] init];
    t.text = @"手动校准须知（官方 3 步流程）";
    t.textColor = [UIColor whiteColor];
    t.font = [UIFont boldSystemFontOfSize:17];
    t.textAlignment = NSTextAlignmentCenter;
    [st addArrangedSubview:t];

    UILabel *body = [[UILabel alloc] init];
    body.text =
        @"1. 保持光线充足，双眼水平正视屏幕中央，观看距离约 350–450mm。\n"
        @"2. 第 1 步（角度）：调节左侧滑杆使条纹与水平绿线平行对齐。\n"
        @"3. 第 2 步（节距）：调节左侧滑杆使竖向明暗条纹与垂直绿线平行。\n"
        @"4. 第 3 步（相位）：微调 3D 长颈鹿至立体清晰、无重影后点击「保存」。\n"
        @"5. 可点击「−」「+」做 ±1 精密微调。";
    body.textColor = [UIColor colorWithWhite:0.84 alpha:1.0];
    body.font = [UIFont systemFontOfSize:13];
    body.numberOfLines = 0;
    [st addArrangedSubview:body];

    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 14;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *cancelB = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancelB setTitle:@"返回" forState:UIControlStateNormal];
    [cancelB setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    cancelB.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.15];
    cancelB.layer.cornerRadius = 10;
    [cancelB.heightAnchor constraintEqualToConstant:40].active = YES;
    [cancelB addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];

    UIButton *startB = [UIButton buttonWithType:UIButtonTypeSystem];
    [startB setTitle:@"开始手动校准" forState:UIControlStateNormal];
    [startB setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    startB.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    startB.backgroundColor = [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:1.0];
    startB.layer.cornerRadius = 10;
    [startB.heightAnchor constraintEqualToConstant:40].active = YES;
    [startB addTarget:self action:@selector(onDismissNotice) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:cancelB];
    [btnRow addArrangedSubview:startB];
    [st addArrangedSubview:btnRow];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.noticeOverlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.noticeOverlay.centerYAnchor],
        [card.widthAnchor constraintLessThanOrEqualToConstant:520],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.noticeOverlay.safeAreaLayoutGuide.leadingAnchor constant:24],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.noticeOverlay.safeAreaLayoutGuide.trailingAnchor constant:-24],
        [st.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [st.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
        [st.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [st.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
    ]];
}

- (void)onDismissNotice {
    self.noticeOverlay.hidden = YES;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width;
    CGFloat H = self.view.bounds.size.height;

    self.guideLineV1.frame = CGRectMake(round(W * 0.32), 0, 1.5, H);
    self.guideLineV2.frame = CGRectMake(round(W * 0.68), 0, 1.5, H);
    self.guideLineH.frame  = CGRectMake(0, round(H * 0.50), W, 1.5);

    self.backBtn.frame = CGRectMake(28, 16, 76, 32);
    self.eyeDistLabel.frame = CGRectMake(112, 16, 126, 32);
    self.hintLabel.frame = CGRectMake(244, 16, MAX(200, W - 430), 32);
    self.paramLabel.frame = CGRectMake(W - 178, 16, 150, 32);

    CGFloat leftX = 48.0;
    self.minusBtn.frame = CGRectMake(leftX - 18, 66, 36, 36);
    self.plusBtn.frame  = CGRectMake(leftX - 18, H - 56, 36, 36);
    CGFloat sliderLen = MAX(120, H - 180);
    self.verticalSlider.bounds = CGRectMake(0, 0, sliderLen, 32);
    self.verticalSlider.center = CGPointMake(leftX, (66 + 36 + (H - 56)) * 0.5);

    CGFloat btnW = 72, btnH = 36, rightEdge = W - 28;
    self.nextBtn.frame = CGRectMake(rightEdge - btnW, H - 56, btnW, btnH);
    self.saveBtn.frame = CGRectMake(rightEdge - btnW, H - 56, btnW, btnH);
    self.prevBtn.frame = CGRectMake(rightEdge - btnW * 2 - 10, H - 56, btnW, btnH);
    self.resetStepBtn.frame = CGRectMake(rightEdge - btnW * 3 - 20, H - 56, 62, btnH);
}

- (void)enterStep:(NSInteger)step {
    self.step = step;
    self.verticalSlider.value = 0.0f;
    id<ProtoMS3DApi> api = self.renderView.s3dapi;
    NSString *adj08 = ProtoPathForBundleResource(@"adjust08.png");

    if (step == 1) {
        if ([api respondsToSelector:@selector(handAdjust:)]) [api handAdjust:1];
        if (adj08) [self.renderView setHandADImagePath:adj08];
        self.guideLineH.hidden = NO;
        self.guideLineV1.hidden = YES;
        self.guideLineV2.hidden = YES;
        self.prevBtn.hidden = YES;
        self.nextBtn.hidden = NO;
        self.saveBtn.hidden = YES;
        self.hintLabel.text = @"第 1/3 步：拖动左侧滑杆，使方块内条纹与水平绿线对齐";
    } else if (step == 2) {
        if ([api respondsToSelector:@selector(handAdjust:)]) [api handAdjust:2];
        if (adj08) [self.renderView setHandADImagePath:adj08];
        self.guideLineH.hidden = YES;
        self.guideLineV1.hidden = NO;
        self.guideLineV2.hidden = NO;
        self.prevBtn.hidden = NO;
        self.nextBtn.hidden = NO;
        self.saveBtn.hidden = YES;
        self.hintLabel.text = @"第 2/3 步：微调左侧滑杆，使方块内竖向明暗条纹与垂直绿线平行";
    } else {
        if ([api respondsToSelector:@selector(handAdjust:)]) [api handAdjust:0];
        NSString *p1 = ProtoPathForBundleResource(@"preview1.png");
        if (p1) {
            UIImage *img = [UIImage imageWithContentsOfFile:p1];
            if (img) [self.renderView showImage:img];
        }
        self.guideLineH.hidden = YES;
        self.guideLineV1.hidden = YES;
        self.guideLineV2.hidden = YES;
        self.prevBtn.hidden = NO;
        self.nextBtn.hidden = YES;
        self.saveBtn.hidden = NO;
        self.hintLabel.text = @"第 3/3 步：微调滑杆至 3D 长颈鹿清晰无重影，点「保存」";
    }
    [self updateParamLabel];
}

- (void)applySlider {
    id<ProtoMS3DApi> api = self.renderView.s3dapi;
    if (!api) return;
    double rate = (double)self.verticalSlider.value;
    if (self.step == 1) {
        double st = [api respondsToSelector:@selector(getUserRotateStep)] ? [api getUserRotateStep] : 0.01;
        [api setUserRotate:(self.initLcdRotate + rate * st * 3.0)];
    } else if (self.step == 2) {
        double cot = [api respondsToSelector:@selector(getHandADCotFix)] ? [api getHandADCotFix] : 0.001;
        [api setHandADCotFix:(rate * cot)];
    } else {
        [api setUserMove:(self.initLcdMove + rate * 0.03)];
    }
    [self updateParamLabel];
}

- (void)updateParamLabel {
    id<ProtoMS3DApi> api = self.renderView.s3dapi;
    double v = self.verticalSlider.value;
    if (self.step == 1) {
        double r = [api respondsToSelector:@selector(getUserRotate)] ? [api getUserRotate] : 0;
        self.paramLabel.text = [NSString stringWithFormat:@"滑:%+.0f Rot:%.4f ", v, r];
    } else if (self.step == 2) {
        self.paramLabel.text = [NSString stringWithFormat:@"滑:%+.0f CotFix ", v];
    } else {
        double m = [api respondsToSelector:@selector(getUserMove)] ? [api getUserMove] : 0;
        self.paramLabel.text = [NSString stringWithFormat:@"滑:%+.0f Mov:%.3f ", v, m];
    }
}

- (void)onSliderChanged { [self applySlider]; }
- (void)onResetStep { self.verticalSlider.value = 0.0f; [self applySlider]; }
- (void)onDec { self.verticalSlider.value = MAX(-150.0f, self.verticalSlider.value - 1.0f); [self applySlider]; }
- (void)onInc { self.verticalSlider.value = MIN(150.0f, self.verticalSlider.value + 1.0f); [self applySlider]; }
- (void)onPrev { if (self.step > 1) [self enterStep:self.step - 1]; }
- (void)onNext { if (self.step < 3) [self enterStep:self.step + 1]; }

- (void)onSave {
    id<ProtoMS3DApi> api = self.renderView.s3dapi;
    if ([api respondsToSelector:@selector(handADSave)]) [api handADSave];
    if ([api respondsToSelector:@selector(setSave)]) [api setSave];
    if ([api respondsToSelector:@selector(handAdjust:)]) [api handAdjust:0];
    void (^cb)(BOOL) = self.onCompleted;
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb(YES);
    }];
}

- (void)onCancel {
    void (^cb)(BOOL) = self.onCompleted;
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb(NO);
    }];
}

@end

// ============================================================================
// MARK: - 2. 1:1 Official Auto Calibration (AJAtViewController + Box Guide)
// ============================================================================

@interface ProtoAutoCalibVC () <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, strong) UIView *patternContainer;
@property (nonatomic, strong) UIView *guideOverlay;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong, nullable) id<ProtoMS3DApi> s3dapi;
@property (nonatomic, strong, nullable) AVCaptureSession *captureSession;
@property (nonatomic, strong) dispatch_queue_t cameraQueue;
@property (nonatomic, assign) BOOL isRunning;
@property (nonatomic, assign) BOOL isFinished;
@property (nonatomic, assign) BOOL switchedToVGA;
@property (nonatomic, assign) BOOL switchingPreset;
@property (nonatomic, assign) NSInteger frameCounter;
@property (nonatomic, assign) CGFloat savedBrightness;
@property (nonatomic, strong) NSMutableString *calibLog;
@end

@implementation ProtoAutoCalibVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.cameraQueue = dispatch_queue_create("com.live3d.proto.autocalib", DISPATCH_QUEUE_SERIAL);
    self.savedBrightness = [UIScreen mainScreen].brightness;

    self.patternContainer = [[UIView alloc] initWithFrame:self.view.bounds];
    self.patternContainer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.patternContainer.backgroundColor = [UIColor blackColor];
    [self.view addSubview:self.patternContainer];

    self.guideOverlay = [[UIView alloc] initWithFrame:self.view.bounds];
    self.guideOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.guideOverlay.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.95];
    [self.view addSubview:self.guideOverlay];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.guideOverlay addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:self.guideOverlay.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:self.guideOverlay.centerYAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:480],
    ]];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.text = @"自动校准（镜子校准盒）";
    self.titleLabel.textColor = [UIColor whiteColor];
    self.titleLabel.font = [UIFont boldSystemFontOfSize:19];
    [stack addArrangedSubview:self.titleLabel];

    // Official guide image from TDBundle.bundle
    NSString *boxPath = ProtoPathForBundleResource(@"autoadjust_box.png");
    if (boxPath) {
        UIImage *boxImg = [UIImage imageWithContentsOfFile:boxPath];
        if (boxImg) {
            UIImageView *iv = [[UIImageView alloc] initWithImage:boxImg];
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.translatesAutoresizingMaskIntoConstraints = NO;
            [iv.widthAnchor constraintEqualToConstant:220].active = YES;
            [iv.heightAnchor constraintEqualToConstant:110].active = YES;
            [stack addArrangedSubview:iv];
        }
    }

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = @"将手机横放于校准盒子镜子下方，屏幕亮度将自动调至最高。\n点击「开始校准」（三击屏幕可随时取消返回）";
    self.statusLabel.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:13];
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.statusLabel];

    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 14;

    self.closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.closeButton setTitle:@"返回" forState:UIControlStateNormal];
    [self.closeButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.closeButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    self.closeButton.layer.cornerRadius = 20;
    [self.closeButton.widthAnchor constraintEqualToConstant:110].active = YES;
    [self.closeButton.heightAnchor constraintEqualToConstant:40].active = YES;
    [self.closeButton addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];

    self.startButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.startButton setTitle:@"开始校准" forState:UIControlStateNormal];
    [self.startButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.startButton.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    self.startButton.backgroundColor = [UIColor systemTealColor];
    self.startButton.layer.cornerRadius = 20;
    [self.startButton.widthAnchor constraintEqualToConstant:140].active = YES;
    [self.startButton.heightAnchor constraintEqualToConstant:40].active = YES;
    [self.startButton addTarget:self action:@selector(onStart) forControlEvents:UIControlEventTouchUpInside];

    [row addArrangedSubview:self.closeButton];
    [row addArrangedSubview:self.startButton];
    [stack addArrangedSubview:row];

    UITapGestureRecognizer *abortTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onAbortTap)];
    abortTap.numberOfTapsRequired = 3;
    [self.view addGestureRecognizer:abortTap];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (@available(iOS 16.0, *)) {
        UIWindowScene *ws = self.view.window.windowScene;
        if (ws) {
            UIWindowSceneGeometryPreferencesIOS *prefs = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscapeRight];
            [ws requestGeometryUpdateWithPreferences:prefs errorHandler:nil];
        }
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopSession];
    [UIScreen mainScreen].brightness = self.savedBrightness;
    [UIApplication sharedApplication].idleTimerDisabled = NO;
    for (UIView *sub in self.patternContainer.subviews) {
        if ([sub isKindOfClass:[MTKView class]]) ((MTKView *)sub).paused = YES;
        [sub removeFromSuperview];
    }
    if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(shutDown)]) {
        [self.s3dapi shutDown];
    }
    self.s3dapi = nil;
}

- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscapeRight; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation { return UIInterfaceOrientationLandscapeRight; }
- (BOOL)prefersStatusBarHidden { return YES; }

- (void)onStart {
    AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (auth == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) [self beginAutoCalib];
                else self.statusLabel.text = @"未授权摄像头权限。";
            });
        }];
        return;
    }
    if (auth != AVAuthorizationStatusAuthorized) {
        self.statusLabel.text = @"请在系统设置中允许访问摄像头。";
        return;
    }
    [self beginAutoCalib];
}

- (void)beginAutoCalib {
    self.isFinished = NO;
    self.isRunning = YES;
    self.switchedToVGA = NO;
    self.switchingPreset = NO;
    self.frameCounter = 0;
    self.calibLog = [NSMutableString stringWithString:@"[AutoCalib] start\n"];

    [UIScreen mainScreen].brightness = 1.0;
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    if (!ProtoLoadS3DApi()) {
        self.statusLabel.text = @"S3dapi.framework 加载失败";
        self.isRunning = NO;
        return;
    }
    Class cls = ProtoGetMS3DApiClass();
    id<ProtoMS3DApi> api = [[cls alloc] init];
    self.s3dapi = api;

    ProtoSetSpoofBundleID(YES);
    int ret = [api AutoAdjustInit:self.patternContainer];
    ProtoSetSpoofBundleID(NO);
    [self.calibLog appendFormat:@"AutoAdjustInit ret=%d\n", ret];

    if (ret < 0) {
        self.statusLabel.text = [NSString stringWithFormat:@"AutoAdjustInit 失败 (码 %d)", ret];
        self.isRunning = NO;
        [self flushCalibLog];
        return;
    }

    // 1:1 with official AJAtViewController::viewDidAppear: (0x10004c6ac..0x10004c6d4):
    // Immediately configure SetTextureMixParam with nativeBounds MAX/MIN!
    CGRect nb = [UIScreen mainScreen].nativeBounds;
    int nw = (int)round(nb.size.width);
    int nh = (int)round(nb.size.height);
    int maxSide = MAX(nw, nh);
    int minSide = MIN(nw, nh);
    if ([api respondsToSelector:@selector(SetTextureMixParam:texturewidth:textureHeight:outTextureType:displaywidth:displayHeight:outscaleType:orientation:)]) {
        int mret = [api SetTextureMixParam:1
                              texturewidth:maxSide
                             textureHeight:minSide
                            outTextureType:0
                              displaywidth:maxSide
                             displayHeight:maxSide
                              outscaleType:1
                               orientation:0];
        [self.calibLog appendFormat:@"SetTextureMixParam(%d,%d) ret=%d\n", maxSide, minSide, mret];
    }

    self.guideOverlay.hidden = YES;
    [self startFrontCamera];
}

- (void)flushCalibLog {
    NSString *p = [ProtoDocumentsDir() stringByAppendingPathComponent:@"live3d_autocalib.log"];
    [self.calibLog writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)onAbortTap {
    if (self.isRunning && !self.isFinished) {
        [self stopSession];
        self.guideOverlay.hidden = NO;
        self.statusLabel.text = @"已取消本次自动校准。";
    }
}

- (void)startFrontCamera {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        AVCaptureSession *session = [[AVCaptureSession alloc] init];
        [session beginConfiguration];
        if ([session canSetSessionPreset:AVCaptureSessionPreset1280x720]) {
            session.sessionPreset = AVCaptureSessionPreset1280x720;
        } else {
            session.sessionPreset = AVCaptureSessionPresetHigh;
        }
        AVCaptureDevice *cam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                  mediaType:AVMediaTypeVideo
                                                                   position:AVCaptureDevicePositionFront];
        if (cam && [cam lockForConfiguration:nil]) {
            if ([cam isExposureModeSupported:AVCaptureExposureModeCustom]) {
                CMTime dur = CMTimeMake(30, 1000);
                CMTime minD = cam.activeFormat.minExposureDuration;
                CMTime maxD = cam.activeFormat.maxExposureDuration;
                if (CMTimeCompare(dur, minD) < 0) dur = minD;
                if (CMTimeCompare(dur, maxD) > 0) dur = maxD;
                [cam setExposureModeCustomWithDuration:dur ISO:cam.activeFormat.minISO completionHandler:nil];
            }
            [cam unlockForConfiguration];
        }
        AVCaptureDeviceInput *input = cam ? [AVCaptureDeviceInput deviceInputWithDevice:cam error:nil] : nil;
        if (!input || ![session canAddInput:input]) {
            [session commitConfiguration];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.guideOverlay.hidden = NO;
                self.statusLabel.text = @"前置摄像头启动失败。";
                self.isRunning = NO;
            });
            return;
        }
        [session addInput:input];

        // 1:1 with official AJAtViewController::viewDidLoad (0x10004bab0..0x10004bbec):
        // '420f' (kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) + LandscapeLeft + Mirrored!
        AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
        output.videoSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) };
        output.alwaysDiscardsLateVideoFrames = YES;
        [output setSampleBufferDelegate:self queue:self.cameraQueue];
        if ([session canAddOutput:output]) [session addOutput:output];
        [session commitConfiguration];

        for (AVCaptureConnection *conn in output.connections) {
            if (conn.isVideoOrientationSupported) {
                conn.videoOrientation = AVCaptureVideoOrientationLandscapeLeft;
            }
            if (conn.isVideoMirroringSupported) {
                conn.videoMirrored = YES;
            }
        }

        self.captureSession = session;
        [session startRunning];
    });
}

- (void)stopSession {
    self.isRunning = NO;
    AVCaptureSession *s = self.captureSession;
    self.captureSession = nil;
    if (s) {
        // NEVER call stopRunning on self.cameraQueue (deadlocks with sampleBufferDelegate)!
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            if (s.isRunning) [s stopRunning];
        });
    }
}

- (void)startVgaAsync {
    AVCaptureSession *s = self.captureSession;
    if (!s) return;
    self.switchingPreset = YES;
    // 1:1 with official AJAtViewController::startVga (0x10004cf6c..0x10004d0c8):
    // MUST run on a separate global queue — calling stopRunning inside cameraQueue DEADLOCKS!
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (s.isRunning) [s stopRunning];
        if ([s canSetSessionPreset:AVCaptureSessionPreset640x480]) {
            s.sessionPreset = AVCaptureSessionPreset640x480;
        }
        // Re-apply orientation/mirroring after preset switch
        for (AVCaptureOutput *out in s.outputs) {
            for (AVCaptureConnection *conn in out.connections) {
                if (conn.isVideoOrientationSupported) conn.videoOrientation = AVCaptureVideoOrientationLandscapeLeft;
                if (conn.isVideoMirroringSupported) conn.videoMirrored = YES;
            }
        }
        [s startRunning];
        self.switchingPreset = NO;
    });
}

// 1:1 with official AJAtViewController::imageFromPixelBuffer: (0x10004ce54..0x10004cf40):
// Extracts Y-plane grayscale image from '420f' pixel buffer.
- (nullable UIImage *)imageFromPixelBuffer:(CVImageBufferRef)pb {
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    UIImage *img = nil;
    if (CVPixelBufferIsPlanar(pb) && CVPixelBufferGetPlaneCount(pb) > 0) {
        void *base = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        size_t w = CVPixelBufferGetWidthOfPlane(pb, 0);
        size_t h = CVPixelBufferGetHeightOfPlane(pb, 0);
        size_t bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        if (base && w >= 32 && h >= 32) {
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
            CGContextRef ctx = CGBitmapContextCreate(base, w, h, 8, bpr, cs, kCGImageAlphaNone);
            CGImageRef cg = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
            if (ctx) CGContextRelease(ctx);
            CGColorSpaceRelease(cs);
            if (cg) {
                img = [UIImage imageWithCGImage:cg];
                CGImageRelease(cg);
            }
        }
    } else {
        void *base = CVPixelBufferGetBaseAddress(pb);
        size_t bpr = CVPixelBufferGetBytesPerRow(pb);
        size_t w = CVPixelBufferGetWidth(pb);
        size_t h = CVPixelBufferGetHeight(pb);
        if (base && w >= 32 && h >= 32) {
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx = CGBitmapContextCreate(base, w, h, 8, bpr, cs,
                                                     kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
            CGImageRef cg = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
            if (ctx) CGContextRelease(ctx);
            CGColorSpaceRelease(cs);
            if (cg) {
                img = [UIImage imageWithCGImage:cg];
                CGImageRelease(cg);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    return img;
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    if (!self.isRunning || self.isFinished || self.switchingPreset || !self.s3dapi) return;

    self.frameCounter += 1;
    if (self.frameCounter < 5) return;
    self.frameCounter = 0;

    CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pb) return;
    UIImage *img = [self imageFromPixelBuffer:pb];
    if (!img) return;

    int status = 0;
    try {
        status = [self.s3dapi AutoAdjustProcess:img];
    } catch (...) {
        status = 0;
    }

    [self.calibLog appendFormat:@"frame(%dx%d) status=%d\n", (int)img.size.width, (int)img.size.height, status];
    if (status == 7 && !self.switchedToVGA) {
        self.switchedToVGA = YES;
        [self.calibLog appendString:@"-> startVgaAsync!\n"];
        [self flushCalibLog];
        [self startVgaAsync];
    } else if (status == 10 || status == 104 || status == 1) {
        self.isFinished = YES;
        [self stopSession];
        if ([self.s3dapi respondsToSelector:@selector(setSave)]) [self.s3dapi setSave];
        [self.calibLog appendFormat:@"-> SUCCESS status=%d\n", status];
        [self flushCalibLog];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.guideOverlay.hidden = NO;
            self.titleLabel.text = @"自动校准成功";
            self.statusLabel.text = @"参数已保存，点击返回即可体验 3D 效果。";
            if (self.onCompleted) self.onCompleted(YES);
        });
    } else if (status < 0) {
        self.isFinished = YES;
        [self stopSession];
        [self.calibLog appendFormat:@"-> ERROR status=%d\n", status];
        [self flushCalibLog];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.guideOverlay.hidden = NO;
            self.titleLabel.text = @"自动校准失败";
            self.statusLabel.text = [NSString stringWithFormat:@"未识别镜面图像 (码 %d)，请摆正校准盒重试。", status];
        });
    }
}

- (void)onClose {
    [self stopSession];
    void (^cb)(BOOL) = self.onCompleted;
    BOOL saved = self.isFinished && [self.titleLabel.text containsString:@"成功"];
    self.onCompleted = nil;
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb(saved);
    }];
}

@end

// ============================================================================
// MARK: - 3. 3D Dual-Shot Stereo Camera (Left + Right -> SBS 3D Photo)
// ============================================================================

@interface Proto3DCameraVC () <AVCapturePhotoCaptureDelegate>
@property (nonatomic, strong, nullable) AVCaptureSession *session;
@property (nonatomic, strong, nullable) AVCapturePhotoOutput *photoOutput;
@property (nonatomic, strong, nullable) AVCaptureVideoPreviewLayer *previewLayer;
@property (nonatomic, strong) UIImageView *ghostView;
@property (nonatomic, strong) UILabel *guideLabel;
@property (nonatomic, strong) UIButton *shutterBtn;
@property (nonatomic, strong) UIButton *retakeBtn;
@property (nonatomic, strong, nullable) UIImage *leftEyeImage;
@property (nonatomic, strong) dispatch_queue_t camQueue;
@end

@implementation Proto3DCameraVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.camQueue = dispatch_queue_create("com.live3d.proto.3dcam", DISPATCH_QUEUE_SERIAL);

    self.ghostView = [[UIImageView alloc] initWithFrame:self.view.bounds];
    self.ghostView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.ghostView.contentMode = UIViewContentModeScaleAspectFill;
    self.ghostView.alpha = 0.35;
    self.ghostView.hidden = YES;
    [self.view addSubview:self.ghostView];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [closeBtn setTitle:@"✕ 关闭" forState:UIControlStateNormal];
    [closeBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    closeBtn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    closeBtn.layer.cornerRadius = 16;
    closeBtn.contentEdgeInsets = UIEdgeInsetsMake(6, 14, 6, 14);
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:closeBtn];

    self.guideLabel = [[UILabel alloc] init];
    self.guideLabel.text = @"第 1/2 步：拍摄「左眼」画面";
    self.guideLabel.textColor = [UIColor whiteColor];
    self.guideLabel.font = [UIFont boldSystemFontOfSize:15];
    self.guideLabel.textAlignment = NSTextAlignmentCenter;
    self.guideLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.6];
    self.guideLabel.layer.cornerRadius = 10;
    self.guideLabel.clipsToBounds = YES;
    self.guideLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.guideLabel];

    self.shutterBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.shutterBtn setTitle:@"拍左眼" forState:UIControlStateNormal];
    [self.shutterBtn setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
    self.shutterBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    self.shutterBtn.backgroundColor = [UIColor whiteColor];
    self.shutterBtn.layer.cornerRadius = 36;
    self.shutterBtn.layer.borderWidth = 4;
    self.shutterBtn.layer.borderColor = [UIColor colorWithRed:0.14 green:0.72 blue:0.86 alpha:1.0].CGColor;
    self.shutterBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self.shutterBtn addTarget:self action:@selector(onShutter) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.shutterBtn];

    self.retakeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.retakeBtn setTitle:@"重拍左眼" forState:UIControlStateNormal];
    [self.retakeBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.retakeBtn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.6];
    self.retakeBtn.layer.cornerRadius = 16;
    self.retakeBtn.contentEdgeInsets = UIEdgeInsetsMake(8, 14, 8, 14);
    self.retakeBtn.hidden = YES;
    self.retakeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self.retakeBtn addTarget:self action:@selector(onRetake) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.retakeBtn];

    [NSLayoutConstraint activateConstraints:@[
        [closeBtn.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [closeBtn.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:14],

        [self.guideLabel.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [self.guideLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.guideLabel.heightAnchor constraintEqualToConstant:34],
        [self.guideLabel.widthAnchor constraintGreaterThanOrEqualToConstant:230],

        [self.shutterBtn.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.shutterBtn.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-22],
        [self.shutterBtn.widthAnchor constraintEqualToConstant:72],
        [self.shutterBtn.heightAnchor constraintEqualToConstant:72],

        [self.retakeBtn.centerYAnchor constraintEqualToAnchor:self.shutterBtn.centerYAnchor],
        [self.retakeBtn.trailingAnchor constraintEqualToAnchor:self.shutterBtn.leadingAnchor constant:-24],
    ]];

    [self startRearCamera];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.previewLayer.frame = self.view.bounds;
    if (self.previewLayer.connection.isVideoOrientationSupported) {
        UIInterfaceOrientation io = self.view.window.windowScene.interfaceOrientation;
        AVCaptureVideoOrientation vo = AVCaptureVideoOrientationPortrait;
        if (io == UIInterfaceOrientationLandscapeLeft) vo = AVCaptureVideoOrientationLandscapeLeft;
        else if (io == UIInterfaceOrientationLandscapeRight) vo = AVCaptureVideoOrientationLandscapeRight;
        self.previewLayer.connection.videoOrientation = vo;
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    AVCaptureSession *s = self.session;
    self.session = nil;
    if (s) {
        dispatch_async(self.camQueue, ^{ if (s.isRunning) [s stopRunning]; });
    }
}

- (void)startRearCamera {
    AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (st == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            if (granted) dispatch_async(dispatch_get_main_queue(), ^{ [self startRearCamera]; });
        }];
        return;
    }
    if (st != AVAuthorizationStatusAuthorized) {
        self.guideLabel.text = @"请先授权摄像头权限";
        return;
    }

    dispatch_async(self.camQueue, ^{
        AVCaptureSession *s = [[AVCaptureSession alloc] init];
        s.sessionPreset = AVCaptureSessionPresetPhoto;
        AVCaptureDevice *cam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                  mediaType:AVMediaTypeVideo
                                                                   position:AVCaptureDevicePositionBack];
        AVCaptureDeviceInput *inp = cam ? [AVCaptureDeviceInput deviceInputWithDevice:cam error:nil] : nil;
        AVCapturePhotoOutput *out = [[AVCapturePhotoOutput alloc] init];
        if (inp && [s canAddInput:inp] && [s canAddOutput:out]) {
            [s addInput:inp];
            [s addOutput:out];
            self.session = s;
            self.photoOutput = out;
            dispatch_async(dispatch_get_main_queue(), ^{
                AVCaptureVideoPreviewLayer *pl = [AVCaptureVideoPreviewLayer layerWithSession:s];
                pl.videoGravity = AVLayerVideoGravityResizeAspectFill;
                pl.frame = self.view.bounds;
                [self.view.layer insertSublayer:pl atIndex:0];
                self.previewLayer = pl;
            });
            [s startRunning];
        }
    });
}

- (void)onShutter {
    if (!self.photoOutput) return;
    AVCapturePhotoSettings *settings = [AVCapturePhotoSettings photoSettings];
    AVCaptureConnection *conn = [self.photoOutput connectionWithMediaType:AVMediaTypeVideo];
    if (conn.isVideoOrientationSupported && self.previewLayer.connection) {
        conn.videoOrientation = self.previewLayer.connection.videoOrientation;
    }
    [self.photoOutput capturePhotoWithSettings:settings delegate:self];
}

- (void)onRetake {
    self.leftEyeImage = nil;
    self.ghostView.hidden = YES;
    self.retakeBtn.hidden = YES;
    self.guideLabel.text = @"第 1/2 步：拍摄「左眼」画面";
    [self.shutterBtn setTitle:@"拍左眼" forState:UIControlStateNormal];
}

- (UIImage *)normalizeImage:(UIImage *)img maxDim:(CGFloat)maxDim {
    CGSize sz = img.size;
    CGFloat scale = MIN(1.0, maxDim / MAX(sz.width, sz.height));
    CGSize dst = CGSizeMake(round(sz.width * scale), round(sz.height * scale));
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:dst format:fmt];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [img drawInRect:CGRectMake(0, 0, dst.width, dst.height)];
    }];
}

- (UIImage *)stitchLeft:(UIImage *)left right:(UIImage *)right {
    UIImage *L = [self normalizeImage:left maxDim:1600];
    UIImage *R = [self normalizeImage:right maxDim:1600];
    CGFloat w = MIN(L.size.width, R.size.width);
    CGFloat h = MIN(L.size.height, R.size.height);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w * 2, h) format:fmt];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [L drawInRect:CGRectMake(0, 0, w, h)];
        [R drawInRect:CGRectMake(w, 0, w, h)];
    }];
}

- (void)captureOutput:(AVCapturePhotoOutput *)output
didFinishProcessingPhoto:(AVCapturePhoto *)photo
                error:(nullable NSError *)error {
    if (error) return;
    NSData *data = [photo fileDataRepresentation];
    UIImage *img = data ? [UIImage imageWithData:data] : nil;
    if (!img) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.leftEyeImage) {
            self.leftEyeImage = img;
            self.ghostView.image = img;
            self.ghostView.hidden = NO;
            self.retakeBtn.hidden = NO;
            self.guideLabel.text = @"第 2/2 步：水平右移约 2cm，对齐残影后拍「右眼」";
            [self.shutterBtn setTitle:@"拍右眼" forState:UIControlStateNormal];
        } else {
            UIImage *sbs = [self stitchLeft:self.leftEyeImage right:img];
            UIImageWriteToSavedPhotosAlbum(sbs, nil, nil, nil);
            void (^cb)(UIImage *) = self.onCapturedSBSImage;
            [self dismissViewControllerAnimated:YES completion:^{
                if (cb) cb(sbs);
            }];
        }
    });
}

- (void)onClose {
    void (^cb)(UIImage * _Nullable) = self.onCapturedSBSImage;
    self.onCapturedSBSImage = nil;
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb(nil);
    }];
}

@end
