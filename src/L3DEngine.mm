#import "L3DEngine.h"
#import "L3DPathAndHooks.h"
#import "S3DApiBridge.h"
#import <AVFoundation/AVFoundation.h>

NSNotificationName const L3DEngineStateDidChangeNotification = @"L3DEngineStateDidChangeNotification";

@interface L3DEngine ()
@property (nonatomic, strong, nullable) id<L3DMS3DApiProtocol> api;
@property (nonatomic, strong, nullable) id<MTLDevice> device;
@property (nonatomic, strong) NSLock *renderLock;
@property (nonatomic, assign) BOOL isS3DReady;
@property (nonatomic, assign) int eyeTrackStatus;
@property (nonatomic, copy, nullable) NSString *lastErrorMessage;

// Cached SetTextureMixParam state to avoid redundant reconfiguration
@property (nonatomic, assign) int lastTexW;
@property (nonatomic, assign) int lastTexH;
@property (nonatomic, assign) int lastDispW;
@property (nonatomic, assign) int lastDispH;
@property (nonatomic, assign) int lastScaleType;
@property (nonatomic, assign) int lastOrientation;
@property (nonatomic, assign) int lastFlipX;
@property (nonatomic, assign) MTLPixelFormat lastPixelFormat;
@property (nonatomic, assign) BOOL mixParamsValid;
@end

@implementation L3DEngine

+ (instancetype)shared {
    static L3DEngine *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[L3DEngine alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _renderLock = [[NSLock alloc] init];
        _inputMode = L3DInputModeOff;
        _scaleMode = L3DScaleModeFit;
        _eyeTrackingEnabled = NO;
        _plusModeEnabled = NO;
        _flipX = NO;
        _offsetX = 0.0f;
        _depthStrength = 10;
        [self reloadSharedPreferences];
    }
    return self;
}

- (BOOL)isActive {
    return self.inputMode != L3DInputModeOff;
}

- (NSString *)prefsFilePath {
    return [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"live3d_prefs.plist"];
}

- (void)reloadSharedPreferences {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:[self prefsFilePath]];
    if (!dict) return;
    if (dict[@"scaleMode"]) _scaleMode = (L3DScaleMode)[dict[@"scaleMode"] integerValue];
    if (dict[@"eyeTrackingEnabled"]) _eyeTrackingEnabled = [dict[@"eyeTrackingEnabled"] boolValue];
    if (dict[@"plusModeEnabled"]) _plusModeEnabled = [dict[@"plusModeEnabled"] boolValue];
    if (dict[@"flipX"]) _flipX = [dict[@"flipX"] boolValue];
    if (dict[@"offsetX"]) _offsetX = [dict[@"offsetX"] floatValue];
    if (dict[@"depthStrength"]) _depthStrength = [dict[@"depthStrength"] intValue];
}

- (void)saveSharedPreferences {
    NSDictionary *dict = @{
        @"scaleMode": @(self.scaleMode),
        @"eyeTrackingEnabled": @(self.eyeTrackingEnabled),
        @"plusModeEnabled": @(self.plusModeEnabled),
        @"flipX": @(self.flipX),
        @"offsetX": @(self.offsetX),
        @"depthStrength": @(self.depthStrength),
    };
    [dict writeToFile:[self prefsFilePath] atomically:YES];
}

- (BOOL)ensureInitializedWithDevice:(id<MTLDevice>)device {
    if (!device) {
        device = MTLCreateSystemDefaultDevice();
    }
    if (!device) {
        self.lastErrorMessage = @"无法创建 Metal 设备";
        return NO;
    }

    [self.renderLock lock];
    if (self.isS3DReady && self.api) {
        [self.renderLock unlock];
        return YES;
    }

    if (!L3DLoadS3DApiAndInstallResourceHooks()) {
        self.lastErrorMessage = @"未找到 Live3DResources/S3dapi.framework，请检查资源目录";
        [self.renderLock unlock];
        return NO;
    }

    Class apiCls = L3DGetMS3DApiClass();
    if (!apiCls) {
        self.lastErrorMessage = @"MS3DApi 类加载失败";
        [self.renderLock unlock];
        return NO;
    }

    id<L3DMS3DApiProtocol> api = [[apiCls alloc] init];
    if (!api) {
        self.lastErrorMessage = @"MS3DApi 实例化失败";
        [self.renderLock unlock];
        return NO;
    }

    // Spoof CFBundleIdentifier -> com.vstar3d.ddd during initS3DParam so S3dapi fetches
    // official device optical parameters cleanly. Use InitMetalWithDebug: to allow
    // local calibration even before online activation.
    L3DSetSpoofBundleIDOnCurrentThread(YES);
    int ret = -1;
    if ([api respondsToSelector:@selector(InitMetalWithDebug:)]) {
        ret = [api InitMetalWithDebug:device];
    } else if ([api respondsToSelector:@selector(InitMetal:)]) {
        ret = [api InitMetal:device];
    }
    L3DSetSpoofBundleIDOnCurrentThread(NO);

    NSLog(@"[Live3D] MS3DApi init returned %d (device=%@)", ret, device.name);

    self.api = api;
    self.device = device;
    self.isS3DReady = YES;
    self.mixParamsValid = NO;
    self.lastErrorMessage = nil;

    // Apply saved tuning parameters
    if ([api respondsToSelector:@selector(setPlusMode:)]) {
        [api setPlusMode:self.plusModeEnabled];
    }
    if ([api respondsToSelector:@selector(setOffsetXValue:)]) {
        [api setOffsetXValue:self.offsetX];
    }
    if ([api respondsToSelector:@selector(setDepthDisCount:)]) {
        [api setDepthDisCount:self.depthStrength];
    }

    __weak typeof(self) weakSelf = self;
    if ([api respondsToSelector:@selector(SetEyesStatusCallback:)]) {
        [api SetEyesStatusCallback:^(int status) {
            weakSelf.eyeTrackStatus = status;
        }];
    }

    [self.renderLock unlock];

    if (self.eyeTrackingEnabled && self.isActive) {
        [self updateEyeTrackingState];
    }
    return YES;
}

- (int)currentS3DOrientation {
    __block UIInterfaceOrientation ori = UIInterfaceOrientationPortrait;
    void (^readOri)(void) = ^{
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]] &&
                    scene.activationState == UISceneActivationStateForegroundActive) {
                    ori = ((UIWindowScene *)scene).interfaceOrientation;
                    break;
                }
            }
        }
    };
    if ([NSThread isMainThread]) {
        readOri();
    } else {
        // Non-blocking fallback using screen bounds aspect ratio
        CGSize sz = [UIScreen mainScreen].bounds.size;
        return (sz.width > sz.height) ? 0 : 1;
    }
    // From SetTextureMixParam disassembly:
    // orientation == 0 -> S3DParam::SetOriention(3) (Landscape)
    // orientation != 0 -> S3DParam::SetOriention(1) (Portrait)
    return UIInterfaceOrientationIsLandscape(ori) ? 0 : 1;
}

- (int)s3dInTypeForMode:(L3DInputMode)mode {
    switch (mode) {
        case L3DInputMode2Dto3D: return 0; // S3DParam SetInputType(1) + CaleDepth
        case L3DInputModeSBS:    return 1; // S3DParam SetInputType(2) (Left/Right)
        case L3DInputModeTB:     return 2; // S3DParam SetInputType(3) (Top/Bottom)
        default:                 return 0;
    }
}

- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor {
    return [self renderTexture:inputTexture
                    toDrawable:drawable
          renderPassDescriptor:renderPassDescriptor
                  overrideMode:self.inputMode];
}

- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
         overrideMode:(L3DInputMode)overrideMode {
    if (!inputTexture || !drawable || !renderPassDescriptor || overrideMode == L3DInputModeOff) {
        return NO;
    }

    id<MTLDevice> dev = inputTexture.device ?: drawable.texture.device;
    if (![self ensureInitializedWithDevice:dev]) {
        return NO;
    }

    int texW = (int)inputTexture.width;
    int texH = (int)inputTexture.height;
    int dispW = (int)drawable.texture.width;
    int dispH = (int)drawable.texture.height;
    if (texW < 2 || texH < 2 || dispW < 2 || dispH < 2) {
        return NO;
    }

    int orientation = [self currentS3DOrientation];
    int scaleType = (int)self.scaleMode;
    int flipXVal = self.flipX ? 1 : 0;
    MTLPixelFormat fmt = drawable.texture.pixelFormat;
    int inType = [self s3dInTypeForMode:overrideMode];

    [self.renderLock lock];
    if (!self.api) {
        [self.renderLock unlock];
        return NO;
    }

    BOOL needsReconfig = (!self.mixParamsValid ||
                          texW != self.lastTexW ||
                          texH != self.lastTexH ||
                          dispW != self.lastDispW ||
                          dispH != self.lastDispH ||
                          scaleType != self.lastScaleType ||
                          orientation != self.lastOrientation ||
                          flipXVal != self.lastFlipX ||
                          fmt != self.lastPixelFormat);

    if (needsReconfig) {
        // outTextureType = 1 -> S3DParam::SetOutputType(1) (3D lenticular interlaced output)
        [self.api SetTextureMixParam:flipXVal
                        texturewidth:texW
                       textureHeight:texH
                      outTextureType:1
                        displaywidth:dispW
                       displayHeight:dispH
                        outscaleType:scaleType
                         orientation:orientation
                    colorPixelFormat:fmt];
        self.lastTexW = texW;
        self.lastTexH = texH;
        self.lastDispW = dispW;
        self.lastDispH = dispH;
        self.lastScaleType = scaleType;
        self.lastOrientation = orientation;
        self.lastFlipX = flipXVal;
        self.lastPixelFormat = fmt;
        self.mixParamsValid = YES;
    }

    [self.api setDrawable:drawable renderPassDescriptor:renderPassDescriptor];
    int res = [self.api RenderByTextureId:inputTexture
                            inTextureType:inType
                                    viewX:0
                                    viewY:0
                                    viewW:dispW
                                    viewH:dispH];
    [self.renderLock unlock];
    return (res >= 0);
}

// MARK: - Property Setters

- (void)setInputMode:(L3DInputMode)inputMode {
    if (_inputMode == inputMode) return;
    _inputMode = inputMode;
    [self updateEyeTrackingState];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)setScaleMode:(L3DScaleMode)scaleMode {
    _scaleMode = scaleMode;
    self.mixParamsValid = NO;
    [self saveSharedPreferences];
}

- (void)setFlipX:(BOOL)flipX {
    _flipX = flipX;
    self.mixParamsValid = NO;
    [self saveSharedPreferences];
}

- (void)setPlusModeEnabled:(BOOL)plusModeEnabled {
    _plusModeEnabled = plusModeEnabled;
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setPlusMode:)]) {
        [self.api setPlusMode:plusModeEnabled];
    }
    [self.renderLock unlock];
    [self saveSharedPreferences];
}

- (void)setOffsetX:(float)offsetX {
    _offsetX = offsetX;
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setOffsetXValue:)]) {
        [self.api setOffsetXValue:offsetX];
    }
    [self.renderLock unlock];
    [self saveSharedPreferences];
}

- (void)setDepthStrength:(int)depthStrength {
    _depthStrength = depthStrength;
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setDepthDisCount:)]) {
        [self.api setDepthDisCount:depthStrength];
    }
    [self.renderLock unlock];
    [self saveSharedPreferences];
}

- (void)setEyeTrackingEnabled:(BOOL)eyeTrackingEnabled {
    _eyeTrackingEnabled = eyeTrackingEnabled;
    [self updateEyeTrackingState];
    [self saveSharedPreferences];
}

- (void)updateEyeTrackingState {
    BOOL shouldRun = self.eyeTrackingEnabled && self.isActive;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (shouldRun) {
            AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
            if (auth == AVAuthorizationStatusNotDetermined) {
                [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
                    if (granted) {
                        [self updateEyeTrackingState];
                    }
                }];
                return;
            }
            if (auth != AVAuthorizationStatusAuthorized) {
                self.lastErrorMessage = @"人眼追踪需要前置摄像头权限";
                return;
            }
        }

        [self.renderLock lock];
        if (self.api) {
            if (shouldRun) {
                if ([self.api respondsToSelector:@selector(openDetectEyes)]) {
                    [self.api openDetectEyes];
                }
            } else {
                if ([self.api respondsToSelector:@selector(closeDetectEyes)]) {
                    [self.api closeDetectEyes];
                }
                self.eyeTrackStatus = 0;
            }
        }
        [self.renderLock unlock];
    });
}

// MARK: - Calibration Proxies

- (double)userMove {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserMove)]) ? [self.api getUserMove] : 0.0;
    [self.renderLock unlock];
    return v;
}

- (void)setUserMove:(double)val {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setUserMove:)]) {
        [self.api setUserMove:val];
    }
    [self.renderLock unlock];
}

- (double)userRotate {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserRotate)]) ? [self.api getUserRotate] : 0.0;
    [self.renderLock unlock];
    return v;
}

- (double)userRotateStep {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserRotateStep)]) ? [self.api getUserRotateStep] : 0.01;
    [self.renderLock unlock];
    return (v > 0.0) ? v : 0.01;
}

- (void)setUserRotate:(double)val {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setUserRotate:)]) {
        [self.api setUserRotate:val];
    }
    [self.renderLock unlock];
}

- (double)userWpFix {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserWpFix)]) ? [self.api getUserWpFix] : 0.0;
    [self.renderLock unlock];
    return v;
}

- (double)userWpFixStep {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserWpFixStep)]) ? [self.api getUserWpFixStep] : 0.001;
    [self.renderLock unlock];
    return (v > 0.0) ? v : 0.001;
}

- (void)setUserWpFix:(double)val {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setUserWpFix:)]) {
        [self.api setUserWpFix:val];
    }
    [self.renderLock unlock];
}

- (double)userDFix {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserDFix)]) ? [self.api getUserDFix] : 0.0;
    [self.renderLock unlock];
    return v;
}

- (double)userDFixStep {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserDFixStep)]) ? [self.api getUserDFixStep] : 0.01;
    [self.renderLock unlock];
    return (v > 0.0) ? v : 0.01;
}

- (void)setUserDFix:(double)val {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setUserDFix:)]) {
        [self.api setUserDFix:val];
    }
    [self.renderLock unlock];
}

- (double)handADCotFix {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getHandADCotFix)]) ? [self.api getHandADCotFix] : 0.0;
    [self.renderLock unlock];
    return v;
}

- (void)setHandADCotFix:(double)val {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setHandADCotFix:)]) {
        [self.api setHandADCotFix:val];
    }
    [self.renderLock unlock];
}

- (void)saveCalibration {
    [self.renderLock lock];
    if (self.api) {
        if ([self.api respondsToSelector:@selector(setSave)]) {
            [self.api setSave];
        }
        if ([self.api respondsToSelector:@selector(handADSave)]) {
            [self.api handADSave];
        }
    }
    [self.renderLock unlock];
    [self saveSharedPreferences];
}

- (void)resetCalibration {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setReset)]) {
        [self.api setReset];
    }
    [self.renderLock unlock];
}

@end
