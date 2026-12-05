#import "L3DCalibrationVC.h"
#import "L3DConnectSync.h"
#import "L3DEngine.h"
#import "L3DMetalHook.h"
#import "L3DPathAndHooks.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>

// ============================================================================
// MARK: - 1. Official Auto Calibration (Mirror + Front Camera)
// ============================================================================

@interface L3DAutoCalibVC : UIViewController <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, strong) UIView *patternContainer;
@property (nonatomic, strong) UIView *guideCard;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong, nullable) AVCaptureSession *captureSession;
@property (nonatomic, strong) dispatch_queue_t cameraQueue;
@property (nonatomic, strong) CIContext *ciContext;
@property (nonatomic, assign) BOOL isRunning;
@property (nonatomic, assign) BOOL isFinished;
@property (nonatomic, assign) NSTimeInterval lastProcessTime;
@end

@implementation L3DAutoCalibVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.cameraQueue = dispatch_queue_create("com.live3d.autocalib.camera", DISPATCH_QUEUE_SERIAL);
    self.ciContext = [CIContext contextWithOptions:nil];

    // Fullscreen container where MS3DApi's AutoAdjustInit: attaches iOSMetalView
    self.patternContainer = [[UIView alloc] initWithFrame:self.view.bounds];
    self.patternContainer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.patternContainer.backgroundColor = [UIColor blackColor];
    [self.view addSubview:self.patternContainer];

    // Overlay guide card
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark];
    UIVisualEffectView *card = [[UIVisualEffectView alloc] initWithEffect:blur];
    card.layer.cornerRadius = 16;
    card.clipsToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:card];
    self.guideCard = card;

    [NSLayoutConstraint activateConstraints:@[
        [card.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:16],
        [card.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [card.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-18],
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [card.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.contentView.topAnchor constant:16],
        [stack.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor constant:-16],
        [stack.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor constant:-16],
    ]];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"自动校准（镜子校准）";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:17];
    [stack addArrangedSubview:title];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = @"请将手机屏幕朝上平放在校准盒子的镜子正下方，调高屏幕亮度并保持手机静止，点击「开始自动校准」。";
    self.statusLabel.textColor = [UIColor colorWithWhite:0.9 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:14];
    self.statusLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.statusLabel];

    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 10;
    row.distribution = UIStackViewDistributionFillEqually;

    self.startButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.startButton setTitle:@"开始自动校准" forState:UIControlStateNormal];
    [self.startButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.startButton.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    self.startButton.backgroundColor = [UIColor systemIndigoColor];
    self.startButton.layer.cornerRadius = 10;
    [self.startButton.heightAnchor constraintEqualToConstant:42].active = YES;
    [self.startButton addTarget:self action:@selector(onStartAutoCalib) forControlEvents:UIControlEventTouchUpInside];

    self.closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.closeButton setTitle:@"返回" forState:UIControlStateNormal];
    [self.closeButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.closeButton.titleLabel.font = [UIFont systemFontOfSize:15];
    self.closeButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    self.closeButton.layer.cornerRadius = 10;
    [self.closeButton.heightAnchor constraintEqualToConstant:42].active = YES;
    [self.closeButton addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];

    [row addArrangedSubview:self.closeButton];
    [row addArrangedSubview:self.startButton];
    [stack addArrangedSubview:row];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    L3DSetForceLandscapeForCalibration(YES);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopCamera];
    L3DSetForceLandscapeForCalibration(NO);
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskLandscapeRight;
}

- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    return UIInterfaceOrientationLandscapeRight;
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (void)onStartAutoCalib {
    AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (auth == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) {
                    [self beginAutoCalibrationSession];
                } else {
                    self.statusLabel.text = @"未授权摄像头权限，无法执行自动校准。请在系统设置中开启摄像头权限或改用手动校准。";
                }
            });
        }];
        return;
    }
    if (auth != AVAuthorizationStatusAuthorized) {
        self.statusLabel.text = @"未授权摄像头权限，请在系统设置中开启摄像头权限或改用手动校准。";
        return;
    }
    [self beginAutoCalibrationSession];
}

- (void)beginAutoCalibrationSession {
    self.isFinished = NO;
    self.isRunning = YES;
    self.startButton.enabled = NO;
    self.statusLabel.text = @"正在初始化镜面校准程序，请保持手机对准镜子静止不动...";

    // Official AutoAdjustInit attaches S3dapi's own calibration metal view to patternContainer
    int initRet = [[L3DEngine shared] autoAdjustInitWithView:self.patternContainer];
    // Mark any CAMetalLayer sublayers added by S3dapi so our Metal hook won't intercept them
    [self markAllMetalLayersUnder:self.patternContainer.layer];

    if (initRet < 0) {
        self.statusLabel.text = @"自动校准初始化失败，请确认 Live3DResources 完整，或改用手动校准。";
        self.startButton.enabled = YES;
        self.isRunning = NO;
        return;
    }

    // Dim/hide the guide card completely so 100% of top/mid/bottom green & blue
    // calibration blocks reflect cleanly into the mirror (matching official 3DFan!).
    self.guideCard.hidden = YES;
    UITapGestureRecognizer *abortTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onAbortTap)];
    abortTap.numberOfTapsRequired = 3;
    [self.view addGestureRecognizer:abortTap];
    [self startFrontCamera];
}

- (void)onAbortTap {
    if (self.isRunning && !self.isFinished) {
        [self stopCamera];
        self.guideCard.hidden = NO;
        self.guideCard.alpha = 1.0;
        self.statusLabel.text = @"已手动中止自动校准，可点击重试或返回。";
        [self.startButton setTitle:@"重新自动校准" forState:UIControlStateNormal];
        self.startButton.enabled = YES;
    }
}

- (void)markAllMetalLayersUnder:(CALayer *)layer {
    if (!layer) return;
    if ([layer isKindOfClass:[CAMetalLayer class]]) {
        L3DMarkOwnMetalLayer((CAMetalLayer *)layer);
    }
    for (CALayer *sub in layer.sublayers) {
        [self markAllMetalLayersUnder:sub];
    }
}

- (void)startFrontCamera {
    dispatch_async(self.cameraQueue, ^{
        AVCaptureSession *session = [[AVCaptureSession alloc] init];
        session.sessionPreset = AVCaptureSessionPresetHigh;

        AVCaptureDevice *frontCam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                       mediaType:AVMediaTypeVideo
                                                                        position:AVCaptureDevicePositionFront];
        if (!frontCam) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.statusLabel.text = @"未找到前置摄像头，请改用手动校准。";
                self.startButton.enabled = YES;
                self.isRunning = NO;
            });
            return;
        }

        NSError *err = nil;
        AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:frontCam error:&err];
        if (!input || ![session canAddInput:input]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.statusLabel.text = @"前置摄像头启动失败，请重试或改用手动校准。";
                self.startButton.enabled = YES;
                self.isRunning = NO;
            });
            return;
        }
        [session addInput:input];

        AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
        output.videoSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) };
        output.alwaysDiscardsLateVideoFrames = YES;
        [output setSampleBufferDelegate:self queue:self.cameraQueue];
        if ([session canAddOutput:output]) {
            [session addOutput:output];
        }

        self.captureSession = session;
        [session startRunning];
    });
}

- (void)stopCamera {
    self.isRunning = NO;
    AVCaptureSession *session = self.captureSession;
    self.captureSession = nil;
    if (session) {
        dispatch_async(self.cameraQueue, ^{
            if (session.isRunning) {
                [session stopRunning];
            }
        });
    }
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    if (!self.isRunning || self.isFinished) return;

    NSTimeInterval now = CACurrentMediaTime();
    if (now - self.lastProcessTime < 0.12) return; // ~8fps throttle for OpenCV AutoAdjustProcess
    self.lastProcessTime = now;

    CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) return;

    CIImage *ciImage = [CIImage imageWithCVPixelBuffer:pixelBuffer];
    CGImageRef cgImg = [self.ciContext createCGImage:ciImage fromRect:ciImage.extent];
    if (!cgImg) return;
    UIImage *uiImg = [UIImage imageWithCGImage:cgImg];
    CGImageRelease(cgImg);

    int status = [[L3DEngine shared] autoAdjustProcessImage:uiImg];
    if (status == 104 || status == 1) {
        // Auto calibration succeeded!
        self.isFinished = YES;
        [self stopCamera];
        [[L3DEngine shared] saveCalibration];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.guideCard.hidden = NO;
            self.guideCard.alpha = 1.0;
            self.statusLabel.text = @"自动校准成功！校准参数已保存至 LiveContainer 全局共享目录，所有应用通用。";
            [self.startButton setTitle:@"已完成" forState:UIControlStateNormal];
            self.startButton.backgroundColor = [UIColor systemGreenColor];
        });
    } else if (status < 0) {
        self.isFinished = YES;
        [self stopCamera];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.guideCard.hidden = NO;
            self.guideCard.alpha = 1.0;
            self.statusLabel.text = [NSString stringWithFormat:@"自动校准未能识别镜面图像 (码 %d)。请调整手机与镜子距离、确保光线充足后点击重试，或改用手动校准。", status];
            [self.startButton setTitle:@"重新自动校准" forState:UIControlStateNormal];
            self.startButton.enabled = YES;
        });
    }
}

- (void)onClose {
    [self stopCamera];
    [[L3DEngine shared] beginManualAdjustStep:0];
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

// ============================================================================
// MARK: - 2. Official 3-Step Manual Calibration (Slanted Stripes -> Fine Cot -> Red/Blue)
// ============================================================================

@interface L3DManualCalibVC : UIViewController <MTKViewDelegate>
@property (nonatomic, strong) MTKView *mtkView;
@property (nonatomic, strong, nullable) id<MTLTexture> redBlueTexture;
@property (nonatomic, assign) NSInteger step; // 1 = Stripes Rotate, 2 = Fine Cot, 3 = Red/Blue Move

@property (nonatomic, assign) double baseRotate;
@property (nonatomic, assign) double baseCot;
@property (nonatomic, assign) double baseMove;

@property (nonatomic, strong) UILabel *stepTitleLabel;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UIButton *prevBtn;
@property (nonatomic, strong) UIButton *nextOrSaveBtn;
@property (nonatomic, strong) UIView *guideLineV1;
@property (nonatomic, strong) UIView *guideLineV2;
@property (nonatomic, strong) UIView *guideLineH;
@end

@implementation L3DManualCalibVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];

    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    self.mtkView = [[MTKView alloc] initWithFrame:self.view.bounds device:device];
    self.mtkView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.mtkView.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    self.mtkView.framebufferOnly = NO;
    self.mtkView.contentScaleFactor = [UIScreen mainScreen].nativeScale;
    self.mtkView.preferredFramesPerSecond = 30;
    self.mtkView.delegate = self;
    if ([self.mtkView.layer isKindOfClass:[CAMetalLayer class]]) {
        L3DMarkOwnMetalLayer((CAMetalLayer *)self.mtkView.layer);
    }
    [self.view addSubview:self.mtkView];

    [[L3DEngine shared] ensureInitializedWithDevice:device];
    [self loadRedBlueTexture];
    [self buildOverlayUI];
    [self enterStep:1];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    L3DSetForceLandscapeForCalibration(YES);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[L3DEngine shared] beginManualAdjustStep:0];
    L3DSetForceLandscapeForCalibration(NO);
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskLandscapeRight;
}

- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    return UIInterfaceOrientationLandscapeRight;
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (void)loadRedBlueTexture {
    id<MTLDevice> dev = self.mtkView.device;
    if (!dev) return;

    // Prefer official adjust08.png (3D giraffe from TDBundle.bundle, matching official V2!)
    for (NSString *fname in @[@"adjust08.png", @"newredblue.png"]) {
        NSString *path = L3DPathForResourceFile(fname);
        if (path) {
            MTKTextureLoader *loader = [[MTKTextureLoader alloc] initWithDevice:dev];
            NSDictionary *opts = @{
                MTKTextureLoaderOptionSRGB: @NO,
                MTKTextureLoaderOptionTextureUsage: @(MTLTextureUsageShaderRead),
            };
            id<MTLTexture> tex = [loader newTextureWithContentsOfURL:[NSURL fileURLWithPath:path] options:opts error:nil];
            if (tex) {
                self.redBlueTexture = tex;
                return;
            }
        }
    }

    // Fallback: procedural Left=Pure Red / Right=Pure Blue SBS texture
    NSUInteger w = 1024, h = 512;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:w height:h mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:desc];
    NSMutableData *pixels = [NSMutableData dataWithLength:w * h * 4];
    uint8_t *buf = (uint8_t *)pixels.mutableBytes;
    for (NSUInteger y = 0; y < h; y++) {
        for (NSUInteger x = 0; x < w; x++) {
            NSUInteger idx = (y * w + x) * 4;
            if (x < w / 2) {
                buf[idx + 0] = 0; buf[idx + 1] = 0; buf[idx + 2] = 255; buf[idx + 3] = 255;
            } else {
                buf[idx + 0] = 255; buf[idx + 1] = 0; buf[idx + 2] = 0; buf[idx + 3] = 255;
            }
        }
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:buf bytesPerRow:w * 4];
    self.redBlueTexture = tex;
}

- (void)buildOverlayUI {
    // Official V2 thin green reference guide lines
    self.guideLineV1 = [[UIView alloc] init];
    self.guideLineV1.backgroundColor = [UIColor colorWithRed:0.1 green:1.0 blue:0.2 alpha:0.85];
    self.guideLineV1.userInteractionEnabled = NO;
    [self.view addSubview:self.guideLineV1];

    self.guideLineV2 = [[UIView alloc] init];
    self.guideLineV2.backgroundColor = [UIColor colorWithRed:0.1 green:1.0 blue:0.2 alpha:0.85];
    self.guideLineV2.userInteractionEnabled = NO;
    [self.view addSubview:self.guideLineV2];

    self.guideLineH = [[UIView alloc] init];
    self.guideLineH.backgroundColor = [UIColor colorWithRed:0.1 green:1.0 blue:0.2 alpha:0.85];
    self.guideLineH.userInteractionEnabled = NO;
    [self.view addSubview:self.guideLineH];

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark];
    UIVisualEffectView *card = [[UIVisualEffectView alloc] initWithEffect:blur];
    card.layer.cornerRadius = 16;
    card.clipsToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:card];

    [NSLayoutConstraint activateConstraints:@[
        [card.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:14],
        [card.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-14],
        [card.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-14],
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [card.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.contentView.topAnchor constant:14],
        [stack.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor constant:-14],
        [stack.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor constant:14],
        [stack.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor constant:-14],
    ]];

    UIStackView *topRow = [[UIStackView alloc] init];
    topRow.axis = UILayoutConstraintAxisHorizontal;
    topRow.distribution = UIStackViewDistributionEqualSpacing;

    self.stepTitleLabel = [[UILabel alloc] init];
    self.stepTitleLabel.textColor = [UIColor whiteColor];
    self.stepTitleLabel.font = [UIFont boldSystemFontOfSize:16];
    [topRow addArrangedSubview:self.stepTitleLabel];

    UIButton *cancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancelBtn setTitle:@"取消" forState:UIControlStateNormal];
    [cancelBtn setTitleColor:[UIColor lightGrayColor] forState:UIControlStateNormal];
    [cancelBtn addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];
    [topRow addArrangedSubview:cancelBtn];
    [stack addArrangedSubview:topRow];

    self.hintLabel = [[UILabel alloc] init];
    self.hintLabel.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    self.hintLabel.font = [UIFont systemFontOfSize:13];
    self.hintLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.hintLabel];

    // Single official adjustment slider with − / + fine buttons (NO raw technical numbers!)
    UIStackView *sliderRow = [[UIStackView alloc] init];
    sliderRow.axis = UILayoutConstraintAxisHorizontal;
    sliderRow.spacing = 10;
    sliderRow.alignment = UIStackViewAlignmentCenter;

    UIButton *decBtn = [self makeFineBtn:@"−" action:@selector(onSliderDec)];
    UIButton *incBtn = [self makeFineBtn:@"+" action:@selector(onSliderInc)];

    self.slider = [[UISlider alloc] init];
    self.slider.minimumValue = -10.0f;
    self.slider.maximumValue = 10.0f;
    self.slider.value = 0.0f;
    [self.slider addTarget:self action:@selector(onSliderChanged) forControlEvents:UIControlEventValueChanged];

    [sliderRow addArrangedSubview:decBtn];
    [sliderRow addArrangedSubview:self.slider];
    [sliderRow addArrangedSubview:incBtn];
    [stack addArrangedSubview:sliderRow];

    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 10;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    self.prevBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.prevBtn setTitle:@"上一步" forState:UIControlStateNormal];
    [self.prevBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.prevBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    self.prevBtn.layer.cornerRadius = 10;
    [self.prevBtn.heightAnchor constraintEqualToConstant:40].active = YES;
    [self.prevBtn addTarget:self action:@selector(onPrev) forControlEvents:UIControlEventTouchUpInside];

    self.nextOrSaveBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.nextOrSaveBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.nextOrSaveBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    self.nextOrSaveBtn.backgroundColor = [UIColor systemIndigoColor];
    self.nextOrSaveBtn.layer.cornerRadius = 10;
    [self.nextOrSaveBtn.heightAnchor constraintEqualToConstant:40].active = YES;
    [self.nextOrSaveBtn addTarget:self action:@selector(onNextOrSave) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:self.prevBtn];
    [btnRow addArrangedSubview:self.nextOrSaveBtn];
    [stack addArrangedSubview:btnRow];
}

- (UIButton *)makeFineBtn:(NSString *)title action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:20];
    b.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.2];
    b.layer.cornerRadius = 18;
    [b.widthAnchor constraintEqualToConstant:36].active = YES;
    [b.heightAnchor constraintEqualToConstant:36].active = YES;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    self.guideLineV1.frame = CGRectMake(round(b.size.width * 0.25), 0, 1.5, b.size.height);
    self.guideLineV2.frame = CGRectMake(round(b.size.width * 0.75), 0, 1.5, b.size.height);
    self.guideLineH.frame = CGRectMake(0, round(b.size.height * 0.5), b.size.width, 1.5);
}

- (void)enterStep:(NSInteger)step {
    self.step = step;
    L3DEngine *e = [L3DEngine shared];

    if (step == 1) {
        // Official V2 Step 1: handAdjust:1 (green square + vertical guide lines)
        [e beginManualAdjustStep:1];
        self.guideLineV1.hidden = NO;
        self.guideLineV2.hidden = NO;
        self.guideLineH.hidden = YES;
        self.baseRotate = e.userRotate;
        self.slider.minimumValue = -10.0f;
        self.slider.maximumValue = 10.0f;
        self.slider.value = 0.0f;
        self.stepTitleLabel.text = @"手动校准 (第 1/3 步：对齐竖向条纹)";
        self.hintLabel.text = @"正视屏幕约 30~35cm，滑动滑杆或点 +/-，使绿色方块中的斜纹/明暗边缘与两条绿色参考线完全平行。";
        self.prevBtn.hidden = YES;
        [self.nextOrSaveBtn setTitle:@"下一步" forState:UIControlStateNormal];
        self.nextOrSaveBtn.backgroundColor = [UIColor systemIndigoColor];
    } else if (step == 2) {
        // Official V2 Step 2: handAdjust:2 (green square + horizontal guide line)
        [e beginManualAdjustStep:2];
        self.guideLineV1.hidden = YES;
        self.guideLineV2.hidden = YES;
        self.guideLineH.hidden = NO;
        self.baseCot = e.handADCotFix;
        self.slider.minimumValue = -10.0f;
        self.slider.maximumValue = 10.0f;
        self.slider.value = 0.0f;
        self.stepTitleLabel.text = @"手动校准 (第 2/3 步：对齐横向参考线)";
        self.hintLabel.text = @"保持正视屏幕，微调滑杆使绿色方块中的暗区/条纹与绿色水平参考线完全对齐均匀。";
        self.prevBtn.hidden = NO;
        [self.nextOrSaveBtn setTitle:@"下一步" forState:UIControlStateNormal];
        self.nextOrSaveBtn.backgroundColor = [UIColor systemIndigoColor];
    } else {
        // Official V2 Step 3: handAdjust:0 + official 3D Giraffe (adjust08.png)
        [e beginManualAdjustStep:0];
        self.guideLineV1.hidden = YES;
        self.guideLineV2.hidden = YES;
        self.guideLineH.hidden = YES;
        self.baseMove = e.userMove;
        self.slider.minimumValue = -10.0f;
        self.slider.maximumValue = 10.0f;
        self.slider.value = 0.0f;
        self.stepTitleLabel.text = @"手动校准 (第 3/3 步：3D 画面清晰对齐)";
        self.hintLabel.text = @"微调滑杆直到长颈鹿 3D 画面清晰立体、无重影串视，然后点击「保存校准」。";
        self.prevBtn.hidden = NO;
        [self.nextOrSaveBtn setTitle:@"保存校准" forState:UIControlStateNormal];
        self.nextOrSaveBtn.backgroundColor = [UIColor systemGreenColor];
    }
}

- (void)applySliderValue {
    L3DEngine *e = [L3DEngine shared];
    double rate = (double)self.slider.value;
    if (self.step == 1) {
        // Exact official TDHandAdjustVCV2 formula: initRotate + rate * getUserRotateStep * 3.0
        double stepVal = e.userRotateStep;
        [e setUserRotate:(self.baseRotate + rate * stepVal * 3.0)];
    } else if (self.step == 2) {
        // Fine cot adjustment
        double cotStep = (fabs(self.baseCot) > 1e-6) ? (fabs(self.baseCot) * 0.05) : 0.002;
        [e setHandADCotFix:(self.baseCot + rate * cotStep)];
    } else {
        // Exact phase move alignment for Red/Blue eye separation
        [e setUserMove:(self.baseMove + rate * 0.5)];
    }
}

- (void)onSliderChanged {
    [self applySliderValue];
}

- (void)onSliderDec {
    self.slider.value = MAX(self.slider.minimumValue, self.slider.value - 0.25f);
    [self applySliderValue];
}

- (void)onSliderInc {
    self.slider.value = MIN(self.slider.maximumValue, self.slider.value + 0.25f);
    [self applySliderValue];
}

- (void)onPrev {
    if (self.step > 1) {
        [self enterStep:self.step - 1];
    }
}

- (void)onNextOrSave {
    if (self.step < 3) {
        [self enterStep:self.step + 1];
    } else {
        [[L3DEngine shared] saveCalibration];
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)onCancel {
    [[L3DEngine shared] beginManualAdjustStep:0];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {}

- (void)drawInMTKView:(MTKView *)view {
    if (!self.redBlueTexture) return;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *rpd = view.currentRenderPassDescriptor;
    if (!drawable || !rpd) return;

    // When step == 1 or 2, S3dapi's GetADJustMode() is 100/101 so iOSMetalDraw automatically
    // substitutes its internal slanted-stripe calibration texture (GetAJTextureId)!
    // When step == 3, GetADJustMode() is 0 so it renders redBlueTexture in SBS 3D mode!
    [[L3DEngine shared] renderTexture:self.redBlueTexture
                           toDrawable:drawable
                 renderPassDescriptor:rpd
                         overrideMode:L3DInputModeSBS
                              backend:@"Calibration"];
}

@end

// ============================================================================
// MARK: - 3. Calibration Mode Picker (Auto Mirror / Manual Stripes / 3DFan Sync)
// ============================================================================

@implementation L3DCalibrationVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.98];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:22],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-22],
    ]];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"选择 3D 光学膜校准方式";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:20];
    title.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:title];

    UILabel *sub = [[UILabel alloc] init];
    sub.text = @"校准或同步一次后将自动保存至 LiveContainer 共享配置，所有应用通用，无需重复校准。";
    sub.textColor = [UIColor lightGrayColor];
    sub.font = [UIFont systemFontOfSize:13];
    sub.numberOfLines = 0;
    sub.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:sub];

    [stack addArrangedSubview:[self makeCardButton:@"从 3DFan 读取已有校准参数（免校准）"
                                             color:[UIColor systemTealColor]
                                            action:@selector(onSync3DFan)]];
    [stack addArrangedSubview:[self makeCardButton:@"自动校准（将手机置于镜子下方）"
                                             color:[UIColor systemIndigoColor]
                                            action:@selector(onAutoCalib)]];
    [stack addArrangedSubview:[self makeCardButton:@"手动校准（调直黑白斜纹 + 红蓝对齐）"
                                             color:[UIColor systemBlueColor]
                                            action:@selector(onManualCalib)]];
    [stack addArrangedSubview:[self makeCardButton:@"返回"
                                             color:[UIColor colorWithWhite:0.25 alpha:1.0]
                                            action:@selector(onClose)]];
}

- (UIButton *)makeCardButton:(NSString *)title color:(UIColor *)color action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    b.backgroundColor = color;
    b.layer.cornerRadius = 12;
    [b.heightAnchor constraintEqualToConstant:48].active = YES;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)onSync3DFan {
    L3DRequest3DFanSync(self);
}

- (void)onAutoCalib {
    L3DAutoCalibVC *vc = [[L3DAutoCalibVC alloc] init];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)onManualCalib {
    L3DManualCalibVC *vc = [[L3DManualCalibVC alloc] init];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end
