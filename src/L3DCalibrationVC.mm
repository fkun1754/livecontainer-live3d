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
// MARK: - 1. 1:1 Official Auto Calibration (AJAtViewController, Landscape)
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
@property (nonatomic, assign) BOOL switchingPreset;
@property (nonatomic, assign) NSInteger frameCounter;
@property (nonatomic, assign) CGFloat savedBrightness;
@property (nonatomic, assign) int lastStatusLogged;
@property (nonatomic, strong) NSMutableString *calibLog;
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

    // Official guide overlay (COMPLETELY hidden once calibration starts)
    self.guideOverlay = [[UIView alloc] initWithFrame:self.view.bounds];
    self.guideOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.guideOverlay.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.09 alpha:0.95];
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
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.guideOverlay.safeAreaLayoutGuide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.guideOverlay.safeAreaLayoutGuide.trailingAnchor constant:-24],
    ]];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.text = @"自动校准（镜子校准盒）";
    self.titleLabel.textColor = [UIColor whiteColor];
    self.titleLabel.font = [UIFont boldSystemFontOfSize:19];
    [stack addArrangedSubview:self.titleLabel];

    NSString *boxPath = L3DPathForResourceFile(@"autoadjust_box.png");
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
    self.statusLabel.text = @"将手机横放于校准盒子镜子下方，屏幕亮度将自动调至最高。\n点击开始校准（三击屏幕可中途取消返回）";
    self.statusLabel.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:13];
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
    self.closeButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    self.closeButton.layer.cornerRadius = 22;
    [self.closeButton.widthAnchor constraintEqualToConstant:116].active = YES;
    [self.closeButton.heightAnchor constraintEqualToConstant:44].active = YES;
    [self.closeButton addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];

    self.startButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.startButton setTitle:@"开始校准" forState:UIControlStateNormal];
    [self.startButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.startButton.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    self.startButton.backgroundColor = [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:1.0];
    self.startButton.layer.cornerRadius = 22;
    [self.startButton.widthAnchor constraintEqualToConstant:148].active = YES;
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
- (BOOL)sa_autoTrackPageIgnored { return YES; }

- (void)flushCalibLog {
    if (!self.calibLog.length) return;
    NSString *p = [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"live3d_autocalib.log"];
    [self.calibLog writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)onStartAutoCalib {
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
    self.switchingPreset = NO;
    self.frameCounter = 0;
    self.lastStatusLogged = -999;
    self.calibLog = [NSMutableString stringWithString:@"[Live3D AutoCalib] start\n"];

    [UIScreen mainScreen].brightness = 1.0;
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    for (UIView *sub in self.patternContainer.subviews) {
        if ([sub isKindOfClass:[MTKView class]]) {
            ((MTKView *)sub).paused = YES;
        }
        [sub removeFromSuperview];
    }

    int initRet = [[L3DEngine shared] autoAdjustInitWithView:self.patternContainer];
    [self markAllMetalLayersUnder:self.patternContainer.layer];
    [self.calibLog appendFormat:@"AutoAdjustInit ret=%d container=%.0fx%.0f\n",
     initRet, self.patternContainer.bounds.size.width, self.patternContainer.bounds.size.height];
    L3DDiagLog(@"AutoAdjustInit returned %d (container=%.0fx%.0f)",
               initRet, self.patternContainer.bounds.size.width, self.patternContainer.bounds.size.height);

    if (initRet < 0) {
        self.statusLabel.text = [NSString stringWithFormat:@"自动校准初始化失败 (码 %d)，请确认资源完整或改用手动校准。", initRet];
        self.isRunning = NO;
        [self flushCalibLog];
        return;
    }

    self.guideOverlay.hidden = YES;
    [self startFrontCamera];
}

- (void)onAbortTap {
    if (self.isRunning && !self.isFinished) {
        [self stopCamera];
        [self flushCalibLog];
        self.guideOverlay.hidden = NO;
        self.statusLabel.text = @"已取消本次自动校准，可点击开始校准重试。";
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
    // Run session configuration on a global queue (never on cameraQueue to avoid start/stop deadlocks)
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        AVCaptureSession *session = [[AVCaptureSession alloc] init];
        [session beginConfiguration];
        if ([session canSetSessionPreset:AVCaptureSessionPreset1280x720]) {
            session.sessionPreset = AVCaptureSessionPreset1280x720;
        } else {
            session.sessionPreset = AVCaptureSessionPresetHigh;
        }
        AVCaptureDevice *frontCam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                       mediaType:AVMediaTypeVideo
                                                                        position:AVCaptureDevicePositionFront];
        if (frontCam && [frontCam lockForConfiguration:nil]) {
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
            [session commitConfiguration];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.guideOverlay.hidden = NO;
                self.statusLabel.text = @"前置摄像头启动失败，请重试或改用手动校准。";
                self.isRunning = NO;
            });
            return;
        }
        [session addInput:input];

        // 1:1 with official AJAtViewController: '420f' planar YCbCr + LandscapeLeft + Mirrored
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

- (void)startVgaAsync {
    AVCaptureSession *session = self.captureSession;
    if (!session) return;
    self.switchingPreset = YES;
    // CRITICAL: Must run off self.cameraQueue — calling stopRunning inside captureOutput: DEADLOCKS!
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        L3DDiagLog(@"AutoAdjust status=7 -> async switch camera preset to 640x480 (startVga)");
        if (session.isRunning) [session stopRunning];
        if ([session canSetSessionPreset:AVCaptureSessionPreset640x480]) {
            session.sessionPreset = AVCaptureSessionPreset640x480;
        }
        for (AVCaptureOutput *out in session.outputs) {
            for (AVCaptureConnection *conn in out.connections) {
                if (conn.isVideoOrientationSupported) conn.videoOrientation = AVCaptureVideoOrientationLandscapeLeft;
                if (conn.isVideoMirroringSupported) conn.videoMirrored = YES;
            }
        }
        [session startRunning];
        self.switchingPreset = NO;
    });
}

// 1:1 with official AJAtViewController::imageFromPixelBuffer: (Y-plane grayscale from '420f')
- (nullable UIImage *)imageFromPixelBuffer:(CVImageBufferRef)pixelBuffer {
    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    UIImage *image = nil;
    if (CVPixelBufferIsPlanar(pixelBuffer) && CVPixelBufferGetPlaneCount(pixelBuffer) > 0) {
        void *base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
        size_t width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0);
        size_t height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0);
        size_t bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
        if (base && width >= 32 && height >= 32) {
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
            CGContextRef ctx = CGBitmapContextCreate(base, width, height, 8, bytesPerRow, cs, kCGImageAlphaNone);
            CGImageRef cg = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
            if (ctx) CGContextRelease(ctx);
            CGColorSpaceRelease(cs);
            if (cg) {
                image = [UIImage imageWithCGImage:cg];
                CGImageRelease(cg);
            }
        }
    } else {
        void *base = CVPixelBufferGetBaseAddress(pixelBuffer);
        size_t bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer);
        size_t width = CVPixelBufferGetWidth(pixelBuffer);
        size_t height = CVPixelBufferGetHeight(pixelBuffer);
        if (base && width >= 32 && height >= 32) {
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx = CGBitmapContextCreate(base, width, height, 8, bytesPerRow, cs,
                                                     kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
            CGImageRef cg = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
            if (ctx) CGContextRelease(ctx);
            CGColorSpaceRelease(cs);
            if (cg) {
                image = [UIImage imageWithCGImage:cg];
                CGImageRelease(cg);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    return image;
}

- (void)stopCamera {
    self.isRunning = NO;
    AVCaptureSession *session = self.captureSession;
    self.captureSession = nil;
    if (session) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            if (session.isRunning) [session stopRunning];
        });
    }
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    if (!self.isRunning || self.isFinished || self.switchingPreset) return;

    // Official AJAtViewController cadence: process every 5th camera frame
    self.frameCounter += 1;
    if (self.frameCounter < 5) return;
    self.frameCounter = 0;

    CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) return;

    UIImage *uiImg = [self imageFromPixelBuffer:pixelBuffer];
    if (!uiImg) return;

    int status = [[L3DEngine shared] autoAdjustProcessImage:uiImg];
    [self.calibLog appendFormat:@"frame(%dx%d) status=%d\n", (int)uiImg.size.width, (int)uiImg.size.height, status];
    if (status != self.lastStatusLogged) {
        self.lastStatusLogged = status;
        L3DDiagLog(@"AutoAdjustProcess status=%d (img=%.0fx%.0f)", status, uiImg.size.width, uiImg.size.height);
    }

    // Verified from AJAtViewController disassembly:
    //   status == 7  -> switch to 640x480 VGA
    //   status == 10 -> calibration complete & save (NOTE: status == 1 is intermediate progress!)
    //   status < 0   -> failure
    if (status == 7 && !self.switchedToVGA) {
        self.switchedToVGA = YES;
        [self.calibLog appendString:@"-> startVgaAsync\n"];
        [self flushCalibLog];
        [self startVgaAsync];
    } else if (status == 10) {
        self.isFinished = YES;
        [self stopCamera];
        [[L3DEngine shared] saveCalibration];
        [self.calibLog appendString:@"-> SUCCESS (status=10)\n"];
        [self flushCalibLog];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.guideOverlay.hidden = NO;
            self.titleLabel.text = @"自动校准成功";
            self.statusLabel.text = @"校准参数已写入 LiveContainer 全局共享配置，容器内所有应用通用。";
            [self.startButton setTitle:@"重新校准" forState:UIControlStateNormal];
        });
    } else if (status < 0) {
        self.isFinished = YES;
        [self stopCamera];
        [self.calibLog appendFormat:@"-> FAIL (status=%d)\n", status];
        [self flushCalibLog];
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
// MARK: - 2. 1:1 Official Manual Calibration V2 (Notice + 3 Steps, Landscape)
// ============================================================================

@interface L3DManualCalibVC : UIViewController <MTKViewDelegate>
@property (nonatomic, strong) MTKView *mtkView;
@property (nonatomic, strong, nullable) id<MTLTexture> currentTexture;
@property (nonatomic, strong, nullable) id<MTLTexture> giraffeTexture;
@property (nonatomic, assign) NSInteger step; // 1 = Rotate + H-Line, 2 = CotFix + V-Lines, 3 = Move + Giraffe

@property (nonatomic, assign) double initLcdRotate;
@property (nonatomic, assign) double initLcdMove;

@property (nonatomic, strong) UIView *hudContainer;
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
    self.mtkView.depthStencilPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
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
    self.initLcdRotate = e.userRotate;
    self.initLcdMove = e.userMove;

    [self loadGiraffeTexture];
    [self buildOfficialV2HUD];
    [self buildNoticeOverlay];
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
- (BOOL)sa_autoTrackPageIgnored { return YES; }

- (void)loadGiraffeTexture {
    id<MTLDevice> dev = self.mtkView.device;
    if (!dev) return;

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
                return;
            }
        }
    }
}

- (nullable id<MTLTexture>)loadOfficialHandAdjustTexture {
    NSString *path = L3DPathForResourceFile(@"adjust08.png");
    if (path) {
        id<MTLTexture> tex = [[L3DEngine shared] createHandAdjustTextureWithPath:path device:self.mtkView.device];
        if (tex) return tex;
    }
    return self.giraffeTexture;
}

- (UIButton *)makeCircleBtn:(NSString *)title action:(SEL)sel {
    UIColor *cyan = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:cyan forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    b.layer.cornerRadius = 20;
    b.layer.borderWidth = 1.5;
    b.layer.borderColor = cyan.CGColor;
    b.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton *)makePillActionBtn:(NSString *)title action:(SEL)sel {
    UIColor *cyan = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:cyan forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    b.layer.cornerRadius = 8;
    b.layer.borderWidth = 1.2;
    b.layer.borderColor = cyan.CGColor;
    b.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildOfficialV2HUD {
    self.hudContainer = [[UIView alloc] initWithFrame:self.view.bounds];
    self.hudContainer.backgroundColor = [UIColor clearColor];
    [self.view addSubview:self.hudContainer];

    UIColor *green = [UIColor colorWithRed:0.15 green:1.0 blue:0.25 alpha:0.9];
    UIColor *cyan = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];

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

    self.backBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.backBtn setTitle:@"返回" forState:UIControlStateNormal];
    [self.backBtn setTitleColor:cyan forState:UIControlStateNormal];
    self.backBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    self.backBtn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    self.backBtn.layer.cornerRadius = 8;
    [self.backBtn addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];
    [self.hudContainer addSubview:self.backBtn];

    self.eyeDistLabel = [[UILabel alloc] init];
    self.eyeDistLabel.textColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    self.eyeDistLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
    self.eyeDistLabel.textAlignment = NSTextAlignmentCenter;
    self.eyeDistLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    self.eyeDistLabel.layer.cornerRadius = 8;
    self.eyeDistLabel.clipsToBounds = YES;
    self.eyeDistLabel.text = @"请正视屏幕";
    [self.hudContainer addSubview:self.eyeDistLabel];

    self.hintLabel = [[UILabel alloc] init];
    self.hintLabel.textColor = [UIColor whiteColor];
    self.hintLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.48];
    self.hintLabel.layer.cornerRadius = 8;
    self.hintLabel.clipsToBounds = YES;
    [self.hudContainer addSubview:self.hintLabel];

    self.paramLabel = [[UILabel alloc] init];
    self.paramLabel.textColor = [UIColor colorWithWhite:0.84 alpha:1.0];
    self.paramLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.paramLabel.textAlignment = NSTextAlignmentCenter;
    self.paramLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    self.paramLabel.layer.cornerRadius = 8;
    self.paramLabel.clipsToBounds = YES;
    [self.hudContainer addSubview:self.paramLabel];

    self.minusBtn = [self makeCircleBtn:@"-" action:@selector(onSliderDec)];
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

    self.resetStepBtn = [self makePillActionBtn:@"归零" action:@selector(onResetStep)];
    self.prevBtn = [self makePillActionBtn:@"上一步" action:@selector(onPrev)];
    self.nextBtn = [self makePillActionBtn:@"下一步" action:@selector(onNext)];
    self.saveBtn = [self makePillActionBtn:@"保存" action:@selector(onSave)];
    [self.hudContainer addSubview:self.resetStepBtn];
    [self.hudContainer addSubview:self.prevBtn];
    [self.hudContainer addSubview:self.nextBtn];
    [self.hudContainer addSubview:self.saveBtn];
}

- (void)buildNoticeOverlay {
    self.noticeOverlay = [[UIView alloc] initWithFrame:self.hudContainer.bounds];
    self.noticeOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.noticeOverlay.backgroundColor = [UIColor colorWithRed:0.05 green:0.06 blue:0.08 alpha:0.95];
    [self.hudContainer addSubview:self.noticeOverlay];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor colorWithRed:0.11 green:0.13 blue:0.17 alpha:1.0];
    card.layer.cornerRadius = 16;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.noticeOverlay addSubview:card];

    UIStackView *st = [[UIStackView alloc] init];
    st.axis = UILayoutConstraintAxisVertical;
    st.spacing = 12;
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
        @"4. 第 3 步（相位）：微调 3D 长颈鹿至立体清晰、无重影后点击保存。\n"
        @"5. 可点击加减号按钮做正负 1 步精密微调。";
    body.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    body.font = [UIFont systemFontOfSize:13];
    body.numberOfLines = 0;
    [st addArrangedSubview:body];

    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 12;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *cancelB = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancelB setTitle:@"返回" forState:UIControlStateNormal];
    [cancelB setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    cancelB.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    cancelB.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.15];
    cancelB.layer.cornerRadius = 10;
    [cancelB.heightAnchor constraintEqualToConstant:44].active = YES;
    [cancelB addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];

    UIButton *startB = [UIButton buttonWithType:UIButtonTypeSystem];
    [startB setTitle:@"开始手动校准" forState:UIControlStateNormal];
    [startB setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    startB.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    startB.backgroundColor = [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:1.0];
    startB.layer.cornerRadius = 10;
    [startB.heightAnchor constraintEqualToConstant:44].active = YES;
    [startB addTarget:self action:@selector(onDismissNotice) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:cancelB];
    [btnRow addArrangedSubview:startB];
    [st addArrangedSubview:btnRow];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.noticeOverlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.noticeOverlay.centerYAnchor],
        [card.widthAnchor constraintLessThanOrEqualToConstant:520],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.noticeOverlay.leadingAnchor constant:28],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.noticeOverlay.trailingAnchor constant:-28],
        [st.topAnchor constraintEqualToAnchor:card.topAnchor constant:18],
        [st.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-18],
        [st.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [st.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
    ]];
}

- (void)onDismissNotice {
    self.noticeOverlay.hidden = YES;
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

    self.backBtn.frame = CGRectMake(28, 16, 68, 36);
    self.eyeDistLabel.frame = CGRectMake(104, 16, 114, 36);
    self.hintLabel.frame = CGRectMake(226, 16, MAX(180, W - 416), 36);
    self.paramLabel.frame = CGRectMake(W - 182, 16, 154, 36);

    CGFloat leftX = 50.0;
    self.minusBtn.frame = CGRectMake(leftX - 20, 68, 40, 40);
    self.plusBtn.frame  = CGRectMake(leftX - 20, H - 60, 40, 40);
    CGFloat sliderLen = MAX(120, H - 196);
    self.verticalSlider.bounds = CGRectMake(0, 0, sliderLen, 36);
    self.verticalSlider.center = CGPointMake(leftX, (68 + 40 + (H - 60)) * 0.5);

    CGFloat btnW = 76, btnH = 40, rightEdge = W - 28;
    self.nextBtn.frame = CGRectMake(rightEdge - btnW, H - 60, btnW, btnH);
    self.saveBtn.frame = CGRectMake(rightEdge - btnW, H - 60, btnW, btnH);
    self.prevBtn.frame = CGRectMake(rightEdge - btnW * 2 - 10, H - 60, btnW, btnH);
    self.resetStepBtn.frame = CGRectMake(rightEdge - btnW * 3 - 20, H - 60, 66, btnH);
}

- (void)refreshEyeDistance {
    int st = [L3DEngine shared].eyeTrackStatus;
    if (st > 0) {
        self.eyeDistLabel.text = [NSString stringWithFormat:@"人眼 %dmm", st];
    } else {
        self.eyeDistLabel.text = @"请正视屏幕";
    }
}

- (void)updateParamLabel {
    L3DEngine *e = [L3DEngine shared];
    double v = self.verticalSlider.value;
    if (self.step == 1) {
        self.paramLabel.text = [NSString stringWithFormat:@"滑:%+.0f Rot:%.4f", v, e.userRotate];
    } else if (self.step == 2) {
        self.paramLabel.text = [NSString stringWithFormat:@"滑:%+.0f CotFix", v];
    } else {
        self.paramLabel.text = [NSString stringWithFormat:@"滑:%+.0f Mov:%.3f", v, e.userMove];
    }
}

- (void)enterStep:(NSInteger)step {
    self.step = step;
    L3DEngine *e = [L3DEngine shared];
    self.verticalSlider.value = 0.0f;

    if (step == 1) {
        [e beginManualAdjustStep:1];
        self.currentTexture = [self loadOfficialHandAdjustTexture];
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
        self.guideLineV1.hidden = NO;
        self.guideLineV2.hidden = NO;
        self.guideLineH.hidden = YES;
        self.prevBtn.hidden = NO;
        self.nextBtn.hidden = NO;
        self.saveBtn.hidden = YES;
        self.hintLabel.text = @"第 2/3 步：微调左侧滑杆，使竖向明暗条纹与垂直绿线平行";
    } else {
        [e beginManualAdjustStep:0];
        self.currentTexture = self.giraffeTexture;
        self.guideLineV1.hidden = YES;
        self.guideLineV2.hidden = YES;
        self.guideLineH.hidden = YES;
        self.prevBtn.hidden = NO;
        self.nextBtn.hidden = YES;
        self.saveBtn.hidden = NO;
        self.hintLabel.text = @"第 3/3 步：微调滑杆至 3D 长颈鹿清晰无重影，点击保存";
    }
    [self updateParamLabel];
}

- (void)applySliderValue {
    L3DEngine *e = [L3DEngine shared];
    double rate = (double)self.verticalSlider.value;
    if (self.step == 1) {
        [e setUserRotate:(self.initLcdRotate + rate * e.userRotateStep * 3.0)];
    } else if (self.step == 2) {
        [e setHandADCotFix:(rate * e.handADCotFix)];
    } else {
        [e setUserMove:(self.initLcdMove + rate * 0.03)];
    }
    [self updateParamLabel];
}

- (void)onSliderChanged { [self applySliderValue]; }
- (void)onResetStep {
    self.verticalSlider.value = 0.0f;
    [self applySliderValue];
}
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
