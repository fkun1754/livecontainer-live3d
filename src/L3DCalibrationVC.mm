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
// MARK: - 1. 1:1 Official Auto Calibration (Mirror + Front Camera, Landscape)
// ============================================================================

@interface L3DAutoCalibVC : UIViewController <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, strong) UIView *patternContainer;
@property (nonatomic, strong) UIView *guideOverlay;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong, nullable) AVCaptureSession *captureSession;
@property (nonatomic, strong) dispatch_queue_t cameraQueue;
@property (nonatomic, assign) BOOL isRunning;
@property (nonatomic, assign) BOOL isFinished;
@property (nonatomic, assign) BOOL switchedToVGA;
@property (nonatomic, assign) NSInteger frameCounter;
@property (nonatomic, assign) CGFloat savedBrightness;
@property (nonatomic, assign) int lastStatusLogged;
@end

@implementation L3DAutoCalibVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.cameraQueue = dispatch_queue_create("com.live3d.autocalib.camera", DISPATCH_QUEUE_SERIAL);
    self.lastStatusLogged = -999;
    self.savedBrightness = [UIScreen mainScreen].brightness;

    // Fullscreen container where MS3DApi's AutoAdjustInit: attaches iOSMetalView
    self.patternContainer = [[UIView alloc] initWithFrame:self.view.bounds];
    self.patternContainer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.patternContainer.backgroundColor = [UIColor blackColor];
    [self.view addSubview:self.patternContainer];

    // Official guide overlay (COMPLETELY hidden once calibration starts!)
    self.guideOverlay = [[UIView alloc] initWithFrame:self.view.bounds];
    self.guideOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.guideOverlay.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.94];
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
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.guideOverlay.safeAreaLayoutGuide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.guideOverlay.safeAreaLayoutGuide.trailingAnchor constant:-24],
    ]];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.text = @"自动校准（镜子校准）";
    self.titleLabel.textColor = [UIColor whiteColor];
    self.titleLabel.font = [UIFont boldSystemFontOfSize:20];
    [stack addArrangedSubview:self.titleLabel];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = @"将手机放在校准盒子的镜子下方，点击「开始校准」。\n（校准期间请保持手机静止，三击屏幕可中途取消）";
    self.statusLabel.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:14];
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.statusLabel];

    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 14;

    self.closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.closeButton setTitle:@"返回" forState:UIControlStateNormal];
    [self.closeButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.closeButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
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
    [self.startButton addTarget:self action:@selector(onStartAutoCalib) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:self.closeButton];
    [btnRow addArrangedSubview:self.startButton];
    [stack addArrangedSubview:btnRow];

    UITapGestureRecognizer *abortTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onAbortTap)];
    abortTap.numberOfTapsRequired = 3;
    [self.view addGestureRecognizer:abortTap];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    L3DEnsureAppDelegateWindowMethod();
    [L3DEngine shared].isCalibrating = YES;
    L3DSetForceLandscapeForCalibration(YES);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopCamera];
    [UIScreen mainScreen].brightness = self.savedBrightness;
    [UIApplication sharedApplication].idleTimerDisabled = NO;
    // Pause any MTKView attached by S3dapi's AutoAdjustInit: before dismissing
    for (UIView *sub in self.patternContainer.subviews) {
        if ([sub isKindOfClass:[MTKView class]]) {
            ((MTKView *)sub).paused = YES;
        }
        [sub removeFromSuperview];
    }
    [L3DEngine shared].isCalibrating = NO;
    L3DSetForceLandscapeForCalibration(NO);
}

- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscapeRight; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation { return UIInterfaceOrientationLandscapeRight; }
- (BOOL)prefersStatusBarHidden { return YES; }

- (void)onStartAutoCalib {
    // Ensure -window exists on UIApplicationDelegate before S3dapi's iOSMetalView draws!
    L3DEnsureAppDelegateWindowMethod();

    AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (auth == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) [self beginAutoCalibrationSession];
                else self.statusLabel.text = @"未授权摄像头权限，无法进行自动校准。";
            });
        }];
        return;
    }
    if (auth != AVAuthorizationStatusAuthorized) {
        self.statusLabel.text = @"未授权摄像头权限，请在系统设置中开启摄像头权限。";
        return;
    }
    [self beginAutoCalibrationSession];
}

- (void)beginAutoCalibrationSession {
    self.isFinished = NO;
    self.isRunning = YES;
    self.switchedToVGA = NO;
    self.frameCounter = 0;
    self.lastStatusLogged = -999;

    // Official AJAtViewController sets max brightness + disables idle timer for crisp mirror reflection!
    [UIScreen mainScreen].brightness = 1.0;
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    // Clear any previous AutoAdjustInit subview before re-initializing
    for (UIView *sub in self.patternContainer.subviews) {
        if ([sub isKindOfClass:[MTKView class]]) {
            ((MTKView *)sub).paused = YES;
        }
        [sub removeFromSuperview];
    }

    int initRet = [[L3DEngine shared] autoAdjustInitWithView:self.patternContainer];
    [self markAllMetalLayersUnder:self.patternContainer.layer];
    L3DDiagLog(@"AutoAdjustInit returned %d (container=%.0fx%.0f)",
               initRet, self.patternContainer.bounds.size.width, self.patternContainer.bounds.size.height);

    if (initRet < 0) {
        self.statusLabel.text = @"自动校准初始化失败，请确认资源完整或改用手动校准。";
        self.isRunning = NO;
        return;
    }

    // Completely hide guide overlay so 100% of top/mid/bottom green & blue mirror calibration blocks show cleanly!
    self.guideOverlay.hidden = YES;
    [self startFrontCamera];
}

- (void)onAbortTap {
    if (self.isRunning && !self.isFinished) {
        [self stopCamera];
        self.guideOverlay.hidden = NO;
        self.statusLabel.text = @"已取消本次自动校准，可点击「开始校准」重试。";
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
        if ([session canSetSessionPreset:AVCaptureSessionPreset1280x720]) {
            session.sessionPreset = AVCaptureSessionPreset1280x720;
        } else {
            session.sessionPreset = AVCaptureSessionPresetHigh;
        }
        AVCaptureDevice *frontCam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                       mediaType:AVMediaTypeVideo
                                                                        position:AVCaptureDevicePositionFront];
        if (frontCam && [frontCam lockForConfiguration:nil]) {
            // Exact official AJAtViewController exposure: 30ms + minISO so mirror blocks aren't overexposed!
            if ([frontCam isExposureModeSupported:AVCaptureExposureModeCustom]) {
                CMTime dur = CMTimeMake(30, 1000);
                CMTime minDur = frontCam.activeFormat.minExposureDuration;
                CMTime maxDur = frontCam.activeFormat.maxExposureDuration;
                if (CMTimeCompare(dur, minDur) < 0) dur = minDur;
                if (CMTimeCompare(dur, maxDur) > 0) dur = maxDur;
                [frontCam setExposureModeCustomWithDuration:dur
                                                        ISO:frontCam.activeFormat.minISO
                                          completionHandler:nil];
            }
            [frontCam unlockForConfiguration];
        }

        NSError *err = nil;
        AVCaptureDeviceInput *input = frontCam ? [AVCaptureDeviceInput deviceInputWithDevice:frontCam error:&err] : nil;
        if (!input || ![session canAddInput:input]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.guideOverlay.hidden = NO;
                self.statusLabel.text = @"前置摄像头启动失败，请重试或改用手动校准。";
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

- (void)switchToVGAPreset {
    AVCaptureSession *session = self.captureSession;
    if (!session || self.switchedToVGA) return;
    self.switchedToVGA = YES;
    L3DDiagLog(@"AutoAdjust status=7 -> switching camera preset to 640x480 (startVga)");
    if ([session canSetSessionPreset:AVCaptureSessionPreset640x480]) {
        [session stopRunning];
        session.sessionPreset = AVCaptureSessionPreset640x480;
        [session startRunning];
    }
}

- (nullable UIImage *)imageFromPixelBuffer:(CVImageBufferRef)pixelBuffer {
    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    void *baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer);
    size_t width = CVPixelBufferGetWidth(pixelBuffer);
    size_t height = CVPixelBufferGetHeight(pixelBuffer);
    if (!baseAddress || width < 32 || height < 32) {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        return nil;
    }
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(baseAddress, width, height, 8, bytesPerRow, colorSpace,
                                                 kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGImageRef quartzImage = context ? CGBitmapContextCreateImage(context) : NULL;
    if (context) CGContextRelease(context);
    CGColorSpaceRelease(colorSpace);
    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    if (!quartzImage) return nil;
    UIImage *image = [UIImage imageWithCGImage:quartzImage];
    CGImageRelease(quartzImage);
    return image;
}

- (void)stopCamera {
    self.isRunning = NO;
    AVCaptureSession *session = self.captureSession;
    self.captureSession = nil;
    if (session) {
        dispatch_async(self.cameraQueue, ^{
            if (session.isRunning) [session stopRunning];
        });
    }
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    if (!self.isRunning || self.isFinished) return;

    // Exact official AJAtViewController cadence: process every 5th camera frame!
    self.frameCounter += 1;
    if ((self.frameCounter % 5) != 0) return;

    CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) return;

    UIImage *uiImg = [self imageFromPixelBuffer:pixelBuffer];
    if (!uiImg) return;

    int status = [[L3DEngine shared] autoAdjustProcessImage:uiImg];
    if (status != self.lastStatusLogged) {
        self.lastStatusLogged = status;
        L3DDiagLog(@"AutoAdjustProcess status=%d (frame=%ld, img=%.0fx%.0f)",
                   status, (long)self.frameCounter, uiImg.size.width, uiImg.size.height);
    }
    if (status == 7) {
        [self switchToVGAPreset];
    } else if (status == 10 || status == 104 || status == 1) {
        self.isFinished = YES;
        [self stopCamera];
        [[L3DEngine shared] saveCalibration];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.guideOverlay.hidden = NO;
            self.titleLabel.text = @"自动校准成功";
            self.statusLabel.text = @"已保存至 LiveContainer 全局共享配置，所有应用通用。";
            [self.startButton setTitle:@"重新校准" forState:UIControlStateNormal];
        });
    } else if (status < 0) {
        self.isFinished = YES;
        [self stopCamera];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.guideOverlay.hidden = NO;
            self.titleLabel.text = @"自动校准失败";
            self.statusLabel.text = [NSString stringWithFormat:@"未清晰识别镜面图像 (码 %d)，请摆正校准盒镜子并保持光线充足后重试。", status];
            [self.startButton setTitle:@"重新校准" forState:UIControlStateNormal];
        });
    }
}

- (void)onClose {
    [self stopCamera];
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

// ============================================================================
// MARK: - 2. 1:1 Official Manual Calibration V2 (TDHandAdjust2ViewV2 + TDHandAdjustVCV2)
//   - Step 1: handAdjust:1 + setHandADImagePath:adjust08.png + 2 vertical green lines
//             slider [-150..150], setUserRotate: initRotate + rate * rotateStep * 3.0
//   - Step 2: handAdjust:2 + setHandADImagePath:adjust08.png + 1 horizontal green line
//             slider [-150..150], setHandADCotFix: rate * getHandADCotFix
//   - Step 3: handAdjust:0 + preview1.png (3D SBS Giraffe!) + no green lines
//             slider [-150..150], setUserMove: initMove + rate * 0.03
// ============================================================================

@interface L3DManualCalibVC : UIViewController <MTKViewDelegate>
@property (nonatomic, strong) MTKView *mtkView;
@property (nonatomic, strong, nullable) id<MTLTexture> currentTexture;
@property (nonatomic, strong, nullable) id<MTLTexture> giraffeTexture;
@property (nonatomic, assign) NSInteger step; // 1, 2, 3

@property (nonatomic, assign) double initLcdRotate;
@property (nonatomic, assign) double initLcdMove;

@property (nonatomic, strong) UIView *hudContainer;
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
@property (nonatomic, strong, nullable) NSTimer *eyeTimer;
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

    L3DEngine *e = [L3DEngine shared];
    [e ensureInitializedWithDevice:device];
    // Official TDHandAdjustVCV2.viewDidLoad reads initial params BEFORE handAdjust:1 resets!
    self.initLcdRotate = e.userRotate;
    self.initLcdMove = e.userMove;

    [self loadGiraffeTexture];
    [self buildOfficialV2HUD];
    [self enterStep:1];

    self.eyeTimer = [NSTimer scheduledTimerWithTimeInterval:0.35
                                                     target:self
                                                   selector:@selector(refreshEyeDistance)
                                                   userInfo:nil
                                                    repeats:YES];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [L3DEngine shared].isCalibrating = YES;
    L3DSetForceLandscapeForCalibration(YES);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.eyeTimer invalidate];
    self.eyeTimer = nil;
    self.mtkView.paused = YES;
    self.mtkView.delegate = nil;
    [L3DEngine shared].isCalibrating = NO;
    L3DSetForceLandscapeForCalibration(NO);
}

- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscapeRight; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation { return UIInterfaceOrientationLandscapeRight; }
- (BOOL)prefersStatusBarHidden { return YES; }

- (void)loadGiraffeTexture {
    id<MTLDevice> dev = self.mtkView.device;
    if (!dev) return;

    // Official TDHandAdjust2ViewV2 Step 3 uses TDBundle.bundle/preview1.png (3D SBS Giraffe 1836x1075)!
    for (NSString *fname in @[@"preview1.png", @"adjust03.jpg", @"adjust02.jpg"]) {
        NSString *path = L3DPathForResourceFile(fname);
        if (path) {
            MTKTextureLoader *loader = [[MTKTextureLoader alloc] initWithDevice:dev];
            NSDictionary *opts = @{
                MTKTextureLoaderOptionSRGB: @NO,
                MTKTextureLoaderOptionTextureUsage: @(MTLTextureUsageShaderRead),
            };
            id<MTLTexture> tex = [loader newTextureWithContentsOfURL:[NSURL fileURLWithPath:path] options:opts error:nil];
            if (tex) {
                self.giraffeTexture = tex;
                L3DDiagLog(@"ManualCalib loaded Step 3 giraffe texture: %@ (%lux%lu)",
                           fname, (unsigned long)tex.width, (unsigned long)tex.height);
                return;
            }
        }
    }
}

- (nullable id<MTLTexture>)loadOfficialHandAdjustTexture {
    // Official TDHandAdjust2ViewV2 Step 1 & Step 2 call:
    // [renderView setHandADImagePath:pathToAdjust08Png] -> [s3dapi setHandADImagePath:path mtkDevice:device]
    // S3dapi internally synthesizes the official green-square striped pattern from adjust08.png!
    NSString *path = L3DPathForResourceFile(@"adjust08.png");
    if (path) {
        id<MTLTexture> tex = [[L3DEngine shared] createHandAdjustTextureWithPath:path device:self.mtkView.device];
        if (tex) {
            L3DDiagLog(@"ManualCalib setHandADImagePath OK: %@ (%lux%lu fmt=%lu)",
                       path.lastPathComponent, (unsigned long)tex.width, (unsigned long)tex.height, (unsigned long)tex.pixelFormat);
            return tex;
        }
    }
    L3DDiagLog(@"ManualCalib setHandADImagePath returned nil, falling back to giraffeTexture");
    return self.giraffeTexture;
}

- (UIButton *)makeCircleBtn:(NSString *)title action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    b.layer.cornerRadius = 18;
    b.layer.borderWidth = 1.5;
    b.layer.borderColor = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0].CGColor;
    b.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.35];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton *)makePillActionBtn:(NSString *)title action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    b.layer.cornerRadius = 8;
    b.layer.borderWidth = 1.2;
    b.layer.borderColor = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0].CGColor;
    b.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildOfficialV2HUD {
    self.hudContainer = [[UIView alloc] initWithFrame:self.view.bounds];
    self.hudContainer.backgroundColor = [UIColor clearColor];
    [self.view addSubview:self.hudContainer];

    // Official green guide lines (Step 1: 2 vertical lines; Step 2: 1 horizontal line)
    UIColor *green = [UIColor colorWithRed:0.15 green:1.0 blue:0.25 alpha:0.9];
    self.guideLineV1 = [[UIView alloc] init];
    self.guideLineV1.backgroundColor = green;
    self.guideLineV1.userInteractionEnabled = NO;
    [self.hudContainer addSubview:self.guideLineV1];

    self.guideLineV2 = [[UIView alloc] init];
    self.guideLineV2.backgroundColor = green;
    self.guideLineV2.userInteractionEnabled = NO;
    [self.hudContainer addSubview:self.guideLineV2];

    self.guideLineH = [[UIView alloc] init];
    self.guideLineH.backgroundColor = green;
    self.guideLineH.userInteractionEnabled = NO;
    [self.hudContainer addSubview:self.guideLineH];

    // Top bar: ← 返回 + Eye distance (mm) + step hint
    UIColor *cyan = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0]; // Official #24B6D5
    self.backBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.backBtn setTitle:@"← 返回" forState:UIControlStateNormal];
    [self.backBtn setTitleColor:cyan forState:UIControlStateNormal];
    self.backBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [self.backBtn addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];
    [self.hudContainer addSubview:self.backBtn];

    self.eyeDistLabel = [[UILabel alloc] init];
    self.eyeDistLabel.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    self.eyeDistLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightMedium];
    self.eyeDistLabel.text = @"👁 检测中...";
    [self.hudContainer addSubview:self.eyeDistLabel];

    self.hintLabel = [[UILabel alloc] init];
    self.hintLabel.textColor = [UIColor colorWithWhite:0.94 alpha:0.92];
    self.hintLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.42];
    self.hintLabel.layer.cornerRadius = 8;
    self.hintLabel.clipsToBounds = YES;
    [self.hudContainer addSubview:self.hintLabel];

    // Official TDHandAdjust2ViewV2.sliderView: range [-150..+150], step +-1, #24B6D5!
    self.minusBtn = [self makeCircleBtn:@"−" action:@selector(onSliderDec)];
    self.plusBtn = [self makeCircleBtn:@"+" action:@selector(onSliderInc)];
    [self.hudContainer addSubview:self.minusBtn];
    [self.hudContainer addSubview:self.plusBtn];

    self.verticalSlider = [[UISlider alloc] init];
    self.verticalSlider.minimumValue = -150.0f;
    self.verticalSlider.maximumValue = 150.0f;
    self.verticalSlider.value = 0.0f;
    self.verticalSlider.continuous = YES;
    self.verticalSlider.minimumTrackTintColor = cyan;
    self.verticalSlider.maximumTrackTintColor = [UIColor whiteColor];
    self.verticalSlider.thumbTintColor = [UIColor whiteColor];
    self.verticalSlider.transform = CGAffineTransformMakeRotation(M_PI_2);
    [self.verticalSlider addTarget:self action:@selector(onSliderChanged) forControlEvents:UIControlEventValueChanged];
    [self.hudContainer addSubview:self.verticalSlider];

    // Bottom-right action buttons: 上一步 / 下一步 / 保存
    self.prevBtn = [self makePillActionBtn:@"上一步" action:@selector(onPrev)];
    self.nextBtn = [self makePillActionBtn:@"下一步" action:@selector(onNext)];
    self.saveBtn = [self makePillActionBtn:@"保存" action:@selector(onSave)];
    [self.hudContainer addSubview:self.prevBtn];
    [self.hudContainer addSubview:self.nextBtn];
    [self.hudContainer addSubview:self.saveBtn];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect vb = self.view.bounds;

    BOOL isNativeLandscape = (vb.size.width > vb.size.height);
    CGFloat W, H;
    if (isNativeLandscape) {
        self.hudContainer.transform = CGAffineTransformIdentity;
        self.hudContainer.frame = vb;
        W = vb.size.width;
        H = vb.size.height;
    } else {
        W = vb.size.height;
        H = vb.size.width;
        self.hudContainer.transform = CGAffineTransformIdentity;
        self.hudContainer.bounds = CGRectMake(0, 0, W, H);
        self.hudContainer.center = CGPointMake(CGRectGetMidX(vb), CGRectGetMidY(vb));
        self.hudContainer.transform = CGAffineTransformMakeRotation(M_PI_2);
    }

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

- (void)refreshEyeDistance {
    int st = [L3DEngine shared].eyeTrackStatus;
    if (st > 0) {
        self.eyeDistLabel.text = [NSString stringWithFormat:@"👁 %dmm", st];
    } else {
        self.eyeDistLabel.text = @"👁 请正视屏幕";
    }
}

- (void)enterStep:(NSInteger)step {
    self.step = step;
    L3DEngine *e = [L3DEngine shared];
    self.verticalSlider.value = 0.0f;

    if (step == 1) {
        [e beginManualAdjustStep:1];
        self.currentTexture = [self loadOfficialHandAdjustTexture];
        // Step 1: align stripes with HORIZONTAL green line!
        self.guideLineV1.hidden = YES;
        self.guideLineV2.hidden = YES;
        self.guideLineH.hidden = NO;
        self.prevBtn.hidden = YES;
        self.nextBtn.hidden = NO;
        self.saveBtn.hidden = YES;
        self.hintLabel.text = @"第 1/3 步：拖动左侧滑杆，使方块内条纹与水平绿线对齐";
    } else if (step == 2) {
        [e beginManualAdjustStep:2];
        self.currentTexture = [self loadOfficialHandAdjustTexture];
        // Step 2: align stripes with VERTICAL green lines!
        self.guideLineV1.hidden = NO;
        self.guideLineV2.hidden = NO;
        self.guideLineH.hidden = YES;
        self.prevBtn.hidden = NO;
        self.nextBtn.hidden = NO;
        self.saveBtn.hidden = YES;
        self.hintLabel.text = @"第 2/3 步：微调左侧滑杆，使方块内竖向明暗条纹与垂直绿线平行";
    } else {
        [e beginManualAdjustStep:0];
        self.currentTexture = self.giraffeTexture;
        self.guideLineV1.hidden = YES;
        self.guideLineV2.hidden = YES;
        self.guideLineH.hidden = YES;
        self.prevBtn.hidden = NO;
        self.nextBtn.hidden = YES;
        self.saveBtn.hidden = NO;
        self.hintLabel.text = @"第 3/3 步：微调滑杆至 3D 长颈鹿清晰无重影，点「保存」";
    }
}

- (void)applySliderValue {
    // 1:1 verified from Runner TDHandAdjustVCV2.didSliderValueChangd: @ 0x100090f40!
    L3DEngine *e = [L3DEngine shared];
    double rate = (double)self.verticalSlider.value;
    if (self.step == 1) {
        [e setUserRotate:(self.initLcdRotate + rate * e.userRotateStep * 3.0)];
    } else if (self.step == 2) {
        [e setHandADCotFix:(rate * e.handADCotFix)];
    } else {
        [e setUserMove:(self.initLcdMove + rate * 0.03)];
    }
}

- (void)onSliderChanged { [self applySliderValue]; }
- (void)onSliderDec {
    self.verticalSlider.value = MAX(self.verticalSlider.minimumValue, self.verticalSlider.value - 1.0f);
    [self applySliderValue];
}
- (void)onSliderInc {
    self.verticalSlider.value = MIN(self.verticalSlider.maximumValue, self.verticalSlider.value + 1.0f);
    [self applySliderValue];
}
- (void)onPrev { if (self.step > 1) [self enterStep:self.step - 1]; }
- (void)onNext { if (self.step < 3) [self enterStep:self.step + 1]; }
- (void)onSave {
    [[L3DEngine shared] saveCalibration];
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)onCancel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {}

- (void)drawInMTKView:(MTKView *)view {
    id<MTLTexture> tex = self.currentTexture;
    if (!tex) return;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *rpd = view.currentRenderPassDescriptor;
    if (!drawable || !rpd) return;

    CGSize ds = view.drawableSize;
    BOOL isLandscape = (ds.width > ds.height);
    CGRect fullPx = CGRectMake(0, 0, ds.width, ds.height);
    // Official V3DMTKView initializes inTextureType = 1 (L3DSourceFormatLR) for ALL 3 manual calibration steps!
    [[L3DEngine shared] renderTexture:tex
                           toDrawable:drawable
                 renderPassDescriptor:rpd
                           viewRectPx:fullPx
                          isLandscape:isLandscape
                       overrideSource:L3DSourceFormatLR
                         forCalibMode:YES
                              backend:@"Calibration"];
}

@end

// ============================================================================
// MARK: - Factory Functions
// ============================================================================

UIViewController *L3DCreateAutoCalibrationVC(void) {
    return [[L3DAutoCalibVC alloc] init];
}

UIViewController *L3DCreateManualCalibrationVC(void) {
    return [[L3DManualCalibVC alloc] init];
}

@implementation L3DCalibrationVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
}
@end
