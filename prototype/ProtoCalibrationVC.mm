#import "ProtoCalibrationVC.h"
#import "ProtoS3DCore.h"
#import "ProtoV3DMTKView.h"
#import <AVFoundation/AVFoundation.h>
#import <exception>

// ============================================================================
// MARK: - 1. 1:1 Official Manual Calibration V2 (Landscape, ProtoV3DMTKView)
// ============================================================================

@interface ProtoManualCalibVC ()
@property (nonatomic, strong) ProtoV3DMTKView *renderView;
@property (nonatomic, assign) NSInteger step; // 1 = Rotate + Horizontal Line, 2 = CotFix + Vertical Lines, 3 = Move + Giraffe
@property (nonatomic, assign) double initLcdRotate;
@property (nonatomic, assign) double initLcdMove;

@property (nonatomic, strong) UIButton *backBtn;
@property (nonatomic, strong) UILabel *eyeDistLabel;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) UISlider *verticalSlider;
@property (nonatomic, strong) UIButton *minusBtn;
@property (nonatomic, strong) UIButton *plusBtn;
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

    self.prevBtn = [self makeActionBtn:@"上一步" action:@selector(onPrev)];
    self.nextBtn = [self makeActionBtn:@"下一步" action:@selector(onNext)];
    self.saveBtn = [self makeActionBtn:@"保存" action:@selector(onSave)];
    [self.view addSubview:self.prevBtn];
    [self.view addSubview:self.nextBtn];
    [self.view addSubview:self.saveBtn];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width;
    CGFloat H = self.view.bounds.size.height;

    self.guideLineV1.frame = CGRectMake(round(W * 0.32), 0, 1.5, H);
    self.guideLineV2.frame = CGRectMake(round(W * 0.68), 0, 1.5, H);
    self.guideLineH.frame  = CGRectMake(0, round(H * 0.50), W, 1.5);

    self.backBtn.frame = CGRectMake(28, 16, 76, 32);
    self.eyeDistLabel.frame = CGRectMake(116, 16, 130, 32);
    self.hintLabel.frame = CGRectMake(250, 16, MAX(200, W - 310), 32);

    CGFloat leftX = 48.0;
    self.minusBtn.frame = CGRectMake(leftX - 18, 66, 36, 36);
    self.plusBtn.frame  = CGRectMake(leftX - 18, H - 56, 36, 36);
    CGFloat sliderLen = MAX(120, H - 180);
    self.verticalSlider.bounds = CGRectMake(0, 0, sliderLen, 32);
    self.verticalSlider.center = CGPointMake(leftX, (66 + 36 + (H - 56)) * 0.5);

    CGFloat btnW = 76, btnH = 36, rightEdge = W - 28;
    self.nextBtn.frame = CGRectMake(rightEdge - btnW, H - 56, btnW, btnH);
    self.saveBtn.frame = CGRectMake(rightEdge - btnW, H - 56, btnW, btnH);
    self.prevBtn.frame = CGRectMake(rightEdge - btnW * 2 - 12, H - 56, btnW, btnH);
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
}

- (void)onSliderChanged { [self applySlider]; }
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
// MARK: - 2. 1:1 Official Auto Calibration (AJAtViewController)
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
@property (nonatomic, assign) NSInteger frameCounter;
@property (nonatomic, assign) CGFloat savedBrightness;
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
    stack.spacing = 16;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.guideOverlay addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:self.guideOverlay.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:self.guideOverlay.centerYAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:420],
    ]];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.text = @"自动校准（镜子校准）";
    self.titleLabel.textColor = [UIColor whiteColor];
    self.titleLabel.font = [UIFont boldSystemFontOfSize:20];
    [stack addArrangedSubview:self.titleLabel];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = @"将手机横放于校准盒子镜子下方，点击「开始校准」。\n（三击屏幕可随时取消返回）";
    self.statusLabel.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:14];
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
    self.closeButton.layer.cornerRadius = 22;
    [self.closeButton.widthAnchor constraintEqualToConstant:110].active = YES;
    [self.closeButton.heightAnchor constraintEqualToConstant:44].active = YES;
    [self.closeButton addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];

    self.startButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.startButton setTitle:@"开始校准" forState:UIControlStateNormal];
    [self.startButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.startButton.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    self.startButton.backgroundColor = [UIColor systemTealColor];
    self.startButton.layer.cornerRadius = 22;
    [self.startButton.widthAnchor constraintEqualToConstant:140].active = YES;
    [self.startButton.heightAnchor constraintEqualToConstant:44].active = YES;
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
    self.frameCounter = 0;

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

    if (ret < 0) {
        self.statusLabel.text = [NSString stringWithFormat:@"AutoAdjustInit 失败 (码 %d)", ret];
        self.isRunning = NO;
        return;
    }

    self.guideOverlay.hidden = YES;
    [self startFrontCamera];
}

- (void)onAbortTap {
    if (self.isRunning && !self.isFinished) {
        [self stopSession];
        self.guideOverlay.hidden = NO;
        self.statusLabel.text = @"已取消本次自动校准。";
    }
}

- (void)startFrontCamera {
    dispatch_async(self.cameraQueue, ^{
        AVCaptureSession *session = [[AVCaptureSession alloc] init];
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
            dispatch_async(dispatch_get_main_queue(), ^{
                self.guideOverlay.hidden = NO;
                self.statusLabel.text = @"前置摄像头启动失败。";
                self.isRunning = NO;
            });
            return;
        }
        [session addInput:input];

        AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
        output.videoSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) };
        output.alwaysDiscardsLateVideoFrames = YES;
        [output setSampleBufferDelegate:self queue:self.cameraQueue];
        if ([session canAddOutput:output]) [session addOutput:output];

        self.captureSession = session;
        [session startRunning];
    });
}

- (void)stopSession {
    self.isRunning = NO;
    AVCaptureSession *s = self.captureSession;
    self.captureSession = nil;
    if (s) {
        dispatch_async(self.cameraQueue, ^{
            if (s.isRunning) [s stopRunning];
        });
    }
}

- (nullable UIImage *)imageFromPixelBuffer:(CVImageBufferRef)pb {
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    void *base = CVPixelBufferGetBaseAddress(pb);
    size_t bpr = CVPixelBufferGetBytesPerRow(pb);
    size_t w = CVPixelBufferGetWidth(pb);
    size_t h = CVPixelBufferGetHeight(pb);
    if (!base || w < 32 || h < 32) {
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        return nil;
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(base, w, h, 8, bpr, cs,
                                             kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGImageRef cg = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
    if (ctx) CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    if (!self.isRunning || self.isFinished || !self.s3dapi) return;

    self.frameCounter += 1;
    if ((self.frameCounter % 5) != 0) return;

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

    if (status == 7 && !self.switchedToVGA) {
        self.switchedToVGA = YES;
        AVCaptureSession *s = self.captureSession;
        if (s && [s canSetSessionPreset:AVCaptureSessionPreset640x480]) {
            [s stopRunning];
            s.sessionPreset = AVCaptureSessionPreset640x480;
            [s startRunning];
        }
    } else if (status == 10 || status == 104 || status == 1) {
        self.isFinished = YES;
        [self stopSession];
        if ([self.s3dapi respondsToSelector:@selector(setSave)]) [self.s3dapi setSave];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.guideOverlay.hidden = NO;
            self.titleLabel.text = @"自动校准成功";
            self.statusLabel.text = @"参数已保存，点击返回即可体验 3D 效果。";
            if (self.onCompleted) self.onCompleted(YES);
        });
    } else if (status < 0) {
        self.isFinished = YES;
        [self stopSession];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.guideOverlay.hidden = NO;
            self.titleLabel.text = @"自动校准失败";
            self.statusLabel.text = [NSString stringWithFormat:@"未识别镜面图像 (码 %d)，请摆正校准盒重试。", status];
        });
    }
}

- (void)onClose {
    [self stopSession];
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end
