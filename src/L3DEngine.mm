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
@property (nonatomic, copy) NSString *lastRenderBackend;
@property (nonatomic, assign) NSUInteger renderedFrameCount;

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
        _lastRenderBackend = @"未检测到画面";
        _renderedFrameCount = 0;
        [self reloadSharedPreferences];
    }
    return self;
}

- (BOOL)isActive {
    return self.inputMode != L3DInputModeOff;
}

- (BOOL)isCalibrated {
    NSString *showPath = [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"showpara.json"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:showPath]) {
        return YES;
    }
    if (!L3DLoadS3DApiAndInstallResourceHooks()) return NO;
    Class apiCls = L3DGetMS3DApiClass();
    if (apiCls && [apiCls respondsToSelector:@selector(checkADJustData)]) {
        return [(id)apiCls checkADJustData];
    }
    return NO;
}

- (nullable NSString *)readUUIDFromLocalConfig {
    for (NSString *fn in @[@"showpara.json", @"para.json"]) {
        NSString *p = [L3DGetSharedConfigDir() stringByAppendingPathComponent:fn];
        NSData *d = [NSData dataWithContentsOfFile:p];
        if (!d) continue;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([json isKindOfClass:[NSDictionary class]]) {
            NSDictionary *data = json[@"Data"];
            if ([data isKindOfClass:[NSDictionary class]]) {
                NSString *uuid = data[@"UUID"];
                if ([uuid isKindOfClass:[NSString class]] && uuid.length > 6) {
                    return uuid;
                }
            }
        }
    }
    return nil;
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
}

- (void)saveSharedPreferences {
    NSDictionary *dict = @{
        @"scaleMode": @(self.scaleMode),
        @"eyeTrackingEnabled": @(self.eyeTrackingEnabled),
        @"plusModeEnabled": @(self.plusModeEnabled),
        @"flipX": @(self.flipX),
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
        self.lastErrorMessage = @"未加载 S3dapi.framework，请检查 Tweaks 目录并签名";
        [self.renderLock unlock];
        return NO;
    }

    Class apiCls = L3DGetMS3DApiClass();
    if (!apiCls) {
        self.lastErrorMessage = @"MS3DApi 类不可用";
        [self.renderLock unlock];
        return NO;
    }

    id<L3DMS3DApiProtocol> api = [[apiCls alloc] init];
    if (!api) {
        self.lastErrorMessage = @"MS3DApi 实例化失败";
        [self.renderLock unlock];
        return NO;
    }

    NSString *savedUUID = [self readUUIDFromLocalConfig];
    L3DSetSpoofBundleIDOnCurrentThread(YES);
    int ret = -1;
    if (savedUUID.length && [api respondsToSelector:@selector(InitMetalWithDebug:uuid:)]) {
        ret = [api InitMetalWithDebug:device uuid:savedUUID];
    } else if ([api respondsToSelector:@selector(InitMetalWithDebug:)]) {
        ret = [api InitMetalWithDebug:device];
    } else if ([api respondsToSelector:@selector(InitMetal:)]) {
        ret = [api InitMetal:device];
    }
    L3DSetSpoofBundleIDOnCurrentThread(NO);

    L3DDiagLog(@"MS3DApi init ret=%d device=%@ uuid=%@ calibrated=%d", ret, device.name, savedUUID ?: @"(none)", (int)self.isCalibrated);

    self.api = api;
    self.device = device;
    self.isS3DReady = YES;
    self.mixParamsValid = NO;
    self.lastErrorMessage = nil;

    if ([api respondsToSelector:@selector(setPlusMode:)]) {
        [api setPlusMode:self.plusModeEnabled];
    }

    __weak L3DEngine *weakSelf = self;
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

- (void)reloadAfterCalibrationSync {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(initS3DParam:)]) {
        L3DSetSpoofBundleIDOnCurrentThread(YES);
        [self.api initS3DParam:YES];
        L3DSetSpoofBundleIDOnCurrentThread(NO);
    }
    self.mixParamsValid = NO;
    [self.renderLock unlock];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (int)currentS3DOrientation {
    if ([NSThread isMainThread]) {
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]] &&
                    scene.activationState == UISceneActivationStateForegroundActive) {
                    UIInterfaceOrientation ori = ((UIWindowScene *)scene).interfaceOrientation;
                    // From SetTextureMixParam disassembly:
                    // orientation == 0 -> S3DParam::SetOriention(3) (Landscape)
                    // orientation != 0 -> S3DParam::SetOriention(1) (Portrait)
                    return UIInterfaceOrientationIsLandscape(ori) ? 0 : 1;
                }
            }
        }
    }
    CGSize sz = [UIScreen mainScreen].bounds.size;
    return (sz.width > sz.height) ? 0 : 1;
}

- (int)s3dInTypeForMode:(L3DInputMode)mode {
    switch (mode) {
        case L3DInputMode2Dto3D: return 0; // S3DParam InputType=1 + CaleDepth (AI 2D->3D)
        case L3DInputModeSBS:    return 1; // S3DParam InputType=2 (Left-Right 3D)
        case L3DInputModeTB:     return 2; // S3DParam InputType=3 (Top-Bottom 3D)
        default:                 return 0;
    }
}

- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
              backend:(NSString *)backendName {
    return [self renderTexture:inputTexture
                    toDrawable:drawable
          renderPassDescriptor:renderPassDescriptor
                  overrideMode:self.inputMode
                       backend:backendName];
}

- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
         overrideMode:(L3DInputMode)overrideMode
              backend:(NSString *)backendName {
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
    // Official V3DMTKView passes flipX=1 by default; user flipX toggle inverts it
    int flipXVal = self.flipX ? 0 : 1;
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
        // CRITICAL (verified from S3dapi iOSMetalDraw::draw @ 0xcae38):
        // outTextureType == 0 -> S3DParam::SetOutputType(2) -> calls Draw3DTemplate (3D LENTICULAR OUTPUT!)
        // outTextureType != 0 -> S3DParam::SetOutputType(1) -> 2D passthrough!
        int mixRet = [self.api SetTextureMixParam:flipXVal
                        texturewidth:texW
                       textureHeight:texH
                      outTextureType:0
                        displaywidth:dispW
                       displayHeight:dispH
                        outscaleType:scaleType
                         orientation:orientation
                    colorPixelFormat:fmt];
        L3DDiagLog(@"SetTextureMixParam ret=%d backend=%@ in=%dx%d disp=%dx%d fmt=%lu ori=%d scale=%d flipX=%d inType=%d",
                   mixRet, backendName, texW, texH, dispW, dispH, (unsigned long)fmt, orientation, scaleType, flipXVal, inType);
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
    if (res >= 0) {
        self.renderedFrameCount += 1;
        if (self.renderedFrameCount == 1 || self.renderedFrameCount == 60) {
            L3DDiagLog(@"RenderByTextureId OK count=%lu backend=%@ res=%d", (unsigned long)self.renderedFrameCount, backendName, res);
        }
        if (backendName.length) {
            self.lastRenderBackend = backendName;
        }
    } else {
        static int errLogCount = 0;
        if (errLogCount++ < 5) {
            L3DDiagLog(@"RenderByTextureId FAILED res=%d backend=%@", res, backendName);
        }
    }
    [self.renderLock unlock];
    return (res >= 0);
}

// MARK: - Property Setters

- (void)setInputMode:(L3DInputMode)inputMode {
    if (_inputMode == inputMode) return;
    _inputMode = inputMode;
    if (inputMode != L3DInputModeOff) {
        [self ensureInitializedWithDevice:MTLCreateSystemDefaultDevice()];
    }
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

// MARK: - Official Manual & Auto Calibration Proxies

- (void)beginManualAdjustStep:(int)step {
    [self ensureInitializedWithDevice:MTLCreateSystemDefaultDevice()];
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(handAdjust:)]) {
        [self.api handAdjust:step];
    }
    self.mixParamsValid = NO;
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

- (void)saveCalibration {
    [self.renderLock lock];
    if (self.api) {
        if ([self.api respondsToSelector:@selector(handADSave)]) {
            [self.api handADSave];
        }
        if ([self.api respondsToSelector:@selector(setSave)]) {
            [self.api setSave];
        }
        if ([self.api respondsToSelector:@selector(handAdjust:)]) {
            [self.api handAdjust:0];
        }
    }
    self.mixParamsValid = NO;
    [self.renderLock unlock];
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)resetCalibration {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setReset)]) {
        [self.api setReset];
    }
    [self.renderLock unlock];
}

- (int)autoAdjustInitWithView:(UIView *)containerView {
    [self ensureInitializedWithDevice:MTLCreateSystemDefaultDevice()];
    [self.renderLock lock];
    int ret = -1;
    if (self.api && [self.api respondsToSelector:@selector(AutoAdjustInit:)]) {
        L3DSetSpoofBundleIDOnCurrentThread(YES);
        ret = [self.api AutoAdjustInit:containerView];
        L3DSetSpoofBundleIDOnCurrentThread(NO);
    }
    [self.renderLock unlock];
    return ret;
}

- (int)autoAdjustProcessImage:(UIImage *)cameraImage {
    if (!cameraImage) return 0;
    [self.renderLock lock];
    int ret = 0;
    if (self.api && [self.api respondsToSelector:@selector(AutoAdjustProcess:)]) {
        ret = [self.api AutoAdjustProcess:cameraImage];
    }
    [self.renderLock unlock];
    return ret;
}

// MARK: - 3DFan Parameter Sync

- (BOOL)apply3DFanParamsString:(NSString *)paramsStr {
    if (!paramsStr.length) return NO;
    if (!L3DLoadS3DApiAndInstallResourceHooks()) return NO;
    Class apiCls = L3DGetMS3DApiClass();
    if (!apiCls || ![apiCls respondsToSelector:@selector(flushParams:)]) return NO;

    L3DSetSpoofBundleIDOnCurrentThread(YES);
    int r = [(id)apiCls flushParams:paramsStr];
    L3DSetSpoofBundleIDOnCurrentThread(NO);
    NSLog(@"[Live3D] flushParams returned %d", r);
    if (r > 0) {
        [self reloadAfterCalibrationSync];
        return YES;
    }
    return NO;
}

- (nullable NSString *)exportCurrentParamsString {
    if (!L3DLoadS3DApiAndInstallResourceHooks()) return nil;
    Class apiCls = L3DGetMS3DApiClass();
    if (apiCls && [apiCls respondsToSelector:@selector(getParams)]) {
        L3DSetSpoofBundleIDOnCurrentThread(YES);
        NSString *p = [(id)apiCls getParams];
        L3DSetSpoofBundleIDOnCurrentThread(NO);
        if (p.length) return p;
    }
    return nil;
}

- (BOOL)trySyncFromCloudOrLocal {
    NSString *p = [self exportCurrentParamsString];
    if (p.length > 8) {
        return [self apply3DFanParamsString:p];
    }
    return self.isCalibrated;
}

@end
