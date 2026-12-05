#import "L3DEngine.h"
#import "L3DPathAndHooks.h"
#import "S3DApiBridge.h"
#import <AVFoundation/AVFoundation.h>
#import <exception>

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
@property (nonatomic, assign) int lastInType;
@property (nonatomic, assign) MTLPixelFormat lastPixelFormat;
@property (nonatomic, assign) BOOL mixParamsValid;
@property (nonatomic, assign) int cachedShortSide;
@property (nonatomic, assign) int cachedLongSide;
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
        _displayFormat = L3DDisplayFormat2D;
        _sourceFormat = L3DSourceFormat2D;
        _scaleMode = L3DScaleModeStandard;
        _eyeTrackingEnabled = YES; // Official default: eye tracking ON when 3D is enabled
        _plusModeEnabled = NO;
        _isCalibrating = NO;
        _lastRenderBackend = @"未检测到画面";
        _renderedFrameCount = 0;
        _lastInType = -1;
        [self reloadSharedPreferences];
    }
    return self;
}

- (BOOL)isActive {
    return (self.displayFormat == L3DDisplayFormat3D) && !self.isCalibrating;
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
    if (dict[@"sourceFormat"]) _sourceFormat = (L3DSourceFormat)[dict[@"sourceFormat"] integerValue];
    if (dict[@"scaleMode"]) _scaleMode = (L3DScaleMode)[dict[@"scaleMode"] integerValue];
    if (dict[@"eyeTrackingEnabled"]) _eyeTrackingEnabled = [dict[@"eyeTrackingEnabled"] boolValue];
    if (dict[@"plusModeEnabled"]) _plusModeEnabled = [dict[@"plusModeEnabled"] boolValue];
}

- (void)saveSharedPreferences {
    NSDictionary *dict = @{
        @"sourceFormat": @(self.sourceFormat),
        @"scaleMode": @(self.scaleMode),
        @"eyeTrackingEnabled": @(self.eyeTrackingEnabled),
        @"plusModeEnabled": @(self.plusModeEnabled),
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

    L3DDiagLog(@"MS3DApi init ret=%d device=%@ uuid=%@ calibrated=%d",
               ret, device.name, savedUUID ?: @"(none)", (int)self.isCalibrated);

    self.api = api;
    self.device = device;
    self.isS3DReady = YES;
    self.mixParamsValid = NO;
    self.lastInType = -1;
    self.lastErrorMessage = nil;

    if ([api respondsToSelector:@selector(setPlusMode:)]) {
        [api setPlusMode:self.plusModeEnabled];
    }
    if ([api respondsToSelector:@selector(handAdjust:)]) {
        [api handAdjust:0];
    }

    __weak L3DEngine *weakSelf = self;
    if ([api respondsToSelector:@selector(SetEyesStatusCallback:)]) {
        [api SetEyesStatusCallback:^(int status) {
            weakSelf.eyeTrackStatus = status;
        }];
    }

    [self.renderLock unlock];
    [self updateEyeTrackingState];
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

- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
           viewRectPx:(CGRect)viewRectPx
          isLandscape:(BOOL)isLandscape
       overrideSource:(L3DSourceFormat)sourceFmt
         forCalibMode:(BOOL)forCalibMode
              backend:(NSString *)backendName {
    if (!inputTexture || !drawable || !renderPassDescriptor) return NO;
    if (!forCalibMode && !self.isActive) return NO;

    id<MTLDevice> dev = inputTexture.device ?: drawable.texture.device;
    if (![self ensureInitializedWithDevice:dev]) {
        return NO;
    }

    int texW = (int)inputTexture.width;
    int texH = (int)inputTexture.height;
    int drawW = (int)drawable.texture.width;
    int drawH = (int)drawable.texture.height;
    if (texW < 2 || texH < 2 || drawW < 2 || drawH < 2) return NO;

    // Cache physical screen native pixels once (thread-safe for off-main-thread Metal rendering!)
    if (self.cachedShortSide < 2 || self.cachedLongSide < 2) {
        CGRect nb = [UIScreen mainScreen].nativeBounds;
        self.cachedShortSide = (int)round(MIN(nb.size.width, nb.size.height));
        self.cachedLongSide  = (int)round(MAX(nb.size.width, nb.size.height));
    }
    int shortSide = self.cachedShortSide;
    int longSide  = self.cachedLongSide;

    // Official orientation mapping (verified from V3DMTKView & MS3DApi::SetTextureMixParam):
    // orientation == 0 -> Landscape (screenDispW = longSide, screenDispH = shortSide)
    // orientation == 1 -> Portrait  (screenDispW = shortSide, screenDispH = longSide)
    int orientation = isLandscape ? 0 : 1;
    int screenW = isLandscape ? longSide : shortSide;
    int screenH = isLandscape ? shortSide : longSide;

    int viewX = (int)floor(viewRectPx.origin.x + 0.5);
    int viewY = (int)floor(viewRectPx.origin.y + 0.5);
    int viewW = (int)floor(viewRectPx.size.width + 0.5);
    int viewH = (int)floor(viewRectPx.size.height + 0.5);
    if (viewW < 2 || viewH < 2) {
        viewX = 0; viewY = 0; viewW = drawW; viewH = drawH;
    }

    int scaleType = (int)self.scaleMode;
    MTLPixelFormat fmt = drawable.texture.pixelFormat;
    int inType = (int)sourceFmt; // 0=2D(AI), 1=LR(SBS), 2=TB

    [self.renderLock lock];
    if (!self.api) {
        [self.renderLock unlock];
        return NO;
    }

    // Ensure calibration mode (SetADJustMode) is ALWAYS 0 when rendering normal video/games!
    if (!forCalibMode && self.isCalibrating) {
        [self.renderLock unlock];
        return NO;
    }

    BOOL needsReconfig = (!self.mixParamsValid ||
                          texW != self.lastTexW ||
                          texH != self.lastTexH ||
                          screenW != self.lastDispW ||
                          screenH != self.lastDispH ||
                          scaleType != self.lastScaleType ||
                          orientation != self.lastOrientation ||
                          inType != self.lastInType ||
                          fmt != self.lastPixelFormat);

    if (needsReconfig) {
        if (!forCalibMode && [self.api respondsToSelector:@selector(handAdjust:)]) {
            [self.api handAdjust:0];
        }
        // CRITICAL S3dapi FIX (verified from iOSMetal3D::setTextureData: @ 0xc91a8):
        // iOSMetal3D::setTextureData: early-returns without updating ScreenWidth/ScreenHeight
        // whenever self->_drawable ([self + 0x50]) is non-nil!
        // Clearing drawable to nil BEFORE SetTextureMixParam guarantees ScreenWidth/ScreenHeight
        // always update on portrait <-> landscape transitions (eliminating right-half striping!).
        [self.api setDrawable:(id _Nonnull)nil renderPassDescriptor:(id _Nonnull)nil];

        // Official V3DMTKView::updateS3DParams:
        // flipX = 1, outTextureType = 0 (3D output!), displaywidth/Height = full physical screen!
        int mixRet = [self.api SetTextureMixParam:1
                                     texturewidth:texW
                                    textureHeight:texH
                                   outTextureType:0
                                     displaywidth:screenW
                                    displayHeight:screenH
                                     outscaleType:scaleType
                                      orientation:orientation
                                 colorPixelFormat:fmt];
        L3DDiagLog(@"SetTextureMixParam ret=%d backend=%@ tex=%dx%d screen=%dx%d view=(%d,%d,%dx%d) fmt=%lu ori=%d scale=%d inType=%d",
                   mixRet, backendName, texW, texH, screenW, screenH, viewX, viewY, viewW, viewH,
                   (unsigned long)fmt, orientation, scaleType, inType);
        self.lastTexW = texW;
        self.lastTexH = texH;
        self.lastDispW = screenW;
        self.lastDispH = screenH;
        self.lastScaleType = scaleType;
        self.lastOrientation = orientation;
        self.lastInType = inType;
        self.lastPixelFormat = fmt;
        self.mixParamsValid = YES;
    }

    [self.api setDrawable:drawable renderPassDescriptor:renderPassDescriptor];
    int res = [self.api RenderByTextureId:inputTexture
                            inTextureType:inType
                                    viewX:viewX
                                    viewY:viewY
                                    viewW:viewW
                                    viewH:viewH];
    // Immediately release drawable reference inside iOSMetal3D so CoreAnimation's 3-drawable pool
    // is never starved and future SetTextureMixParam calls always take effect!
    [self.api setDrawable:(id _Nonnull)nil renderPassDescriptor:(id _Nonnull)nil];
    if (res >= 0) {
        self.renderedFrameCount += 1;
        if (self.renderedFrameCount == 1 || self.renderedFrameCount == 60) {
            L3DDiagLog(@"RenderByTextureId OK count=%lu backend=%@ inType=%d res=%d",
                       (unsigned long)self.renderedFrameCount, backendName, inType, res);
        }
        if (backendName.length && !forCalibMode) {
            self.lastRenderBackend = backendName;
        }
    }
    [self.renderLock unlock];
    return (res >= 0);
}

// MARK: - Property Setters

- (void)setDisplayFormat:(L3DDisplayFormat)displayFormat {
    if (_displayFormat == displayFormat) return;
    _displayFormat = displayFormat;
    self.mixParamsValid = NO;
    if (displayFormat == L3DDisplayFormat3D) {
        [self ensureInitializedWithDevice:MTLCreateSystemDefaultDevice()];
    }
    [self updateEyeTrackingState];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)setSourceFormat:(L3DSourceFormat)sourceFormat {
    if (_sourceFormat == sourceFormat) return;
    _sourceFormat = sourceFormat;
    self.mixParamsValid = NO; // CRITICAL: force SetTextureMixParam reconfiguration immediately!
    self.lastInType = -1;
    [self saveSharedPreferences];
    L3DDiagLog(@"SourceFormat switched -> %ld", (long)sourceFormat);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)setScaleMode:(L3DScaleMode)scaleMode {
    if (_scaleMode == scaleMode) return;
    _scaleMode = scaleMode;
    self.mixParamsValid = NO;
    [self saveSharedPreferences];
}

- (void)setPlusModeEnabled:(BOOL)plusModeEnabled {
    _plusModeEnabled = plusModeEnabled;
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setPlusMode:)]) {
        [self.api setPlusMode:plusModeEnabled];
    }
    self.mixParamsValid = NO;
    [self.renderLock unlock];
    [self saveSharedPreferences];
}

- (void)setEyeTrackingEnabled:(BOOL)eyeTrackingEnabled {
    _eyeTrackingEnabled = eyeTrackingEnabled;
    [self updateEyeTrackingState];
    [self saveSharedPreferences];
}

- (void)setIsCalibrating:(BOOL)isCalibrating {
    if (_isCalibrating == isCalibrating) return;
    _isCalibrating = isCalibrating;
    self.mixParamsValid = NO;
    if (!isCalibrating) {
        [self beginManualAdjustStep:0];
    }
    [self updateEyeTrackingState];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)updateEyeTrackingState {
    BOOL shouldRun = (self.eyeTrackingEnabled && self.isActive) || self.isCalibrating;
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

- (nullable id<MTLTexture>)createHandAdjustTextureWithPath:(NSString *)imagePath device:(id<MTLDevice>)device {
    if (!imagePath.length) return nil;
    if (!device) device = MTLCreateSystemDefaultDevice();
    [self ensureInitializedWithDevice:device];
    [self.renderLock lock];
    id<MTLTexture> tex = nil;
    if (self.api && [self.api respondsToSelector:@selector(setHandADImagePath:mtkDevice:)]) {
        tex = [self.api setHandADImagePath:imagePath mtkDevice:device];
    }
    self.mixParamsValid = NO;
    [self.renderLock unlock];
    return tex;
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
        // S3dapi's AutomaticCalibration::findphone calls cv::Canny which can throw cv::Exception
        // on dark/unaligned frames. Catch C++ exceptions so the app NEVER crashes with SIGABRT!
        try {
            ret = [self.api AutoAdjustProcess:cameraImage];
        } catch (const std::exception &ex) {
            L3DDiagLog(@"AutoAdjustProcess caught C++ exception: %s", ex.what());
            ret = 0;
        } catch (...) {
            L3DDiagLog(@"AutoAdjustProcess caught unknown C++ exception");
            ret = 0;
        }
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
    L3DDiagLog(@"flushParams returned %d", r);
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
