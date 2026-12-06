#import "L3DEngine.h"
#import "L3DPathAndHooks.h"
#import "S3DApiBridge.h"
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <exception>

NSNotificationName const L3DEngineStateDidChangeNotification = @"L3DEngineStateDidChangeNotification";
NSNotificationName const L3DEngineEyeStatusDidChangeNotification = @"L3DEngineEyeStatusDidChangeNotification";

@interface L3DEngine ()
@property (nonatomic, strong, nullable) id<L3DMS3DApiProtocol> api;
@property (nonatomic, strong, nullable) id<MTLDevice> device;
@property (nonatomic, strong) NSLock *renderLock;
@property (nonatomic, assign) BOOL isS3DReady;
@property (nonatomic, assign) int initReturnCode;
@property (nonatomic, assign) int eyeTrackStatus;
@property (nonatomic, assign) float renderFPS;
@property (nonatomic, copy, nullable) NSString *lastErrorMessage;
@property (nonatomic, copy) NSString *lastRenderBackend;
@property (nonatomic, assign) NSUInteger renderedFrameCount;
@property (nonatomic, assign) int lastInputWidth;
@property (nonatomic, assign) int lastInputHeight;

// Cached Depth32Float_Stencil8 attachment matching iOSMetalDraw::loadAssets (0x104 = 260)!
@property (nonatomic, strong, nullable) id<MTLTexture> depthStencilTex;

@property (nonatomic, assign) int lastDrawW;
@property (nonatomic, assign) int lastDrawH;
@property (nonatomic, assign) int lastScaleType;
@property (nonatomic, assign) int lastOrientation;
@property (nonatomic, assign) int lastInType;
@property (nonatomic, assign) MTLPixelFormat lastPixelFormat;
@property (nonatomic, assign) BOOL mixParamsValid;
@property (nonatomic, assign) int cachedLongSide;
@property (nonatomic, assign) int cachedShortSide;

@property (nonatomic, assign) CFTimeInterval fpsLastTime;
@property (nonatomic, assign) NSUInteger fpsFrameCount;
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

+ (NSString *)nameForSourceFormat:(L3DSourceFormat)fmt {
    switch (fmt) {
        case L3DSourceFormat2D:      return @"2D(AI)";
        case L3DSourceFormatLR:      return @"3D左右";
        case L3DSourceFormatTB:      return @"3D上下";
        case L3DSourceFormatVR180TB: return @"180°上下";
        case L3DSourceFormatVR180LR: return @"180°左右";
        case L3DSourceFormatVR360TB: return @"360°上下";
        case L3DSourceFormatVR360LR: return @"360°左右";
        default: return @"未知";
    }
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _renderLock = [[NSLock alloc] init];
        _displayFormat = L3DDisplayFormat2D;
        _sourceFormat = L3DSourceFormatLR;    // Default to 3D 左右 (SBS) — ideal for Moonlight 3D games/Desktop!
        _scaleMode = L3DScaleModeStandard;    // Default 1 = 标准 (Fit)
        _eyeTrackingEnabled = YES;
        _showEyeDistance = YES;
        _showEyeDistanceAlert = YES;
        _plusModeEnabled = NO;
        _imageRotate = 0;
        _depthDiscount = 2;                   // Smooth 2D->3D AI on 60fps streams
        _offsetXValue = 0.0f;
        _isCalibrating = NO;
        _initReturnCode = -99;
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

- (BOOL)isPanoramaFormat {
    return (_sourceFormat == L3DSourceFormatVR180TB || _sourceFormat == L3DSourceFormatVR180LR ||
            _sourceFormat == L3DSourceFormatVR360TB || _sourceFormat == L3DSourceFormatVR360LR);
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
    if (dict[@"showEyeDistance"]) _showEyeDistance = [dict[@"showEyeDistance"] boolValue];
    if (dict[@"showEyeDistanceAlert"]) _showEyeDistanceAlert = [dict[@"showEyeDistanceAlert"] boolValue];
    if (dict[@"plusModeEnabled"]) _plusModeEnabled = [dict[@"plusModeEnabled"] boolValue];
    if (dict[@"depthDiscount"]) _depthDiscount = MAX(1, MIN(5, [dict[@"depthDiscount"] intValue]));
    if (dict[@"offsetXValue"]) _offsetXValue = [dict[@"offsetXValue"] floatValue];
}

- (void)saveSharedPreferences {
    NSDictionary *dict = @{
        @"sourceFormat": @(self.sourceFormat),
        @"scaleMode": @(self.scaleMode),
        @"eyeTrackingEnabled": @(self.eyeTrackingEnabled),
        @"showEyeDistance": @(self.showEyeDistance),
        @"showEyeDistanceAlert": @(self.showEyeDistanceAlert),
        @"plusModeEnabled": @(self.plusModeEnabled),
        @"depthDiscount": @(self.depthDiscount),
        @"offsetXValue": @(self.offsetXValue),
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
        self.lastErrorMessage = @"未加载 S3dapi.framework，请检查 Tweaks/Live3D 目录并签名";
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

    // 1:1 with verified ProtoV3DMTKView: prefer InitMetalWithUUID:uuid: when UUID is present!
    NSString *savedUUID = [self readUUIDFromLocalConfig];
    L3DSetSpoofBundleIDOnCurrentThread(YES);
    int ret = -1;
    if (savedUUID.length && [api respondsToSelector:@selector(InitMetalWithUUID:uuid:)]) {
        ret = [api InitMetalWithUUID:device uuid:savedUUID];
    } else if ([api respondsToSelector:@selector(InitMetalWithDebug:uuid:)]) {
        ret = [api InitMetalWithDebug:device uuid:savedUUID ?: @""];
    } else if ([api respondsToSelector:@selector(InitMetalWithDebug:)]) {
        ret = [api InitMetalWithDebug:device];
    } else if ([api respondsToSelector:@selector(InitMetal:)]) {
        ret = [api InitMetal:device];
    }
    L3DSetSpoofBundleIDOnCurrentThread(NO);

    self.initReturnCode = ret;
    L3DDiagLog(@"MS3DApi init ret=%d device=%@ uuid=%@ calibrated=%d",
               ret, device.name, savedUUID ?: @"(none)", (int)self.isCalibrated);

    self.api = api;
    self.device = device;
    self.isS3DReady = YES;
    self.mixParamsValid = NO;
    self.lastInType = -1;
    self.lastErrorMessage = nil;

    if ([api respondsToSelector:@selector(setPlusMode:)]) [api setPlusMode:self.plusModeEnabled];
    if ([api respondsToSelector:@selector(setDepthDisCount:)]) [api setDepthDisCount:self.depthDiscount];
    if ([api respondsToSelector:@selector(setOffsetXValue:)]) [api setOffsetXValue:self.offsetXValue];
    if ([api respondsToSelector:@selector(setImageRotate:)]) [api setImageRotate:self.imageRotate];
    if ([api respondsToSelector:@selector(handAdjust:)]) [api handAdjust:0];

    __weak L3DEngine *weakSelf = self;
    if ([api respondsToSelector:@selector(SetEyesStatusCallback:)]) {
        [api SetEyesStatusCallback:^(int status) {
            int prev = weakSelf.eyeTrackStatus;
            weakSelf.eyeTrackStatus = status;
            if ((prev <= 0) != (status <= 0) || abs(prev - status) >= 5) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:weakSelf];
                });
            }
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
        [self.api initS3DParam:NO];
        L3DSetSpoofBundleIDOnCurrentThread(NO);
    }
    self.mixParamsValid = NO;
    [self.renderLock unlock];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (nullable id<MTLTexture>)depthStencilTextureForDevice:(id<MTLDevice>)device width:(NSUInteger)w height:(NSUInteger)h {
    if (self.depthStencilTex && self.depthStencilTex.width == w && self.depthStencilTex.height == h && self.depthStencilTex.device == device) {
        return self.depthStencilTex;
    }
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                    width:w
                                                                                   height:h
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModePrivate;
    self.depthStencilTex = [device newTextureWithDescriptor:desc];
    return self.depthStencilTex;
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

    id<MTLDevice> dev = drawable.texture.device ?: inputTexture.device;
    if (![self ensureInitializedWithDevice:dev]) {
        return NO;
    }

    int inW = (int)inputTexture.width;
    int inH = (int)inputTexture.height;
    int drawW = (int)drawable.texture.width;
    int drawH = (int)drawable.texture.height;
    if (inW < 2 || inH < 2 || drawW < 2 || drawH < 2) return NO;

    self.lastInputWidth = inW;
    self.lastInputHeight = inH;

    // CRITICAL VERIFIED OFFICIAL REQUIREMENT (from V3DMTKView::createMTKView @ 0x100040dec):
    // displaywidth  = ALWAYS MAX(nativeBounds.w, nativeBounds.h) (long side, e.g. 2532)
    // displayHeight = ALWAYS MIN(nativeBounds.w, nativeBounds.h) (short side, e.g. 1170)
    // NEVER swap them in portrait — orientation=1 handles portrait lenticular rotation!
    if (self.cachedLongSide < 2 || self.cachedShortSide < 2) {
        CGRect nb = [UIScreen mainScreen].nativeBounds;
        self.cachedLongSide  = (int)round(MAX(nb.size.width, nb.size.height));
        self.cachedShortSide = (int)round(MIN(nb.size.width, nb.size.height));
    }
    int screenW = self.cachedLongSide;
    int screenH = self.cachedShortSide;

    // Derive orientation directly from actual physical screen/drawable orientation
    int orientation = isLandscape ? 0 : 1;

    int viewX = (int)floor(viewRectPx.origin.x + 0.5);
    int viewY = (int)floor(viewRectPx.origin.y + 0.5);
    int viewW = (int)floor(viewRectPx.size.width + 0.5);
    int viewH = (int)floor(viewRectPx.size.height + 0.5);
    if (viewW < 2 || viewH < 2) {
        viewX = 0; viewY = 0; viewW = drawW; viewH = drawH;
    }

    int scaleType = (int)self.scaleMode;
    MTLPixelFormat fmt = drawable.texture.pixelFormat;
    int inType = (int)sourceFmt;

    [self.renderLock lock];
    if (!self.api) {
        [self.renderLock unlock];
        return NO;
    }
    if (!forCalibMode && self.isCalibrating) {
        [self.renderLock unlock];
        return NO;
    }

    // CRITICAL VERIFIED OFFICIAL REQUIREMENT (from iOSMetalDraw::loadAssets @ 0xc9da4):
    // S3dapi's render pipeline REQUIRES Depth32Float_Stencil8 (0x104) attached to the RenderPassDescriptor!
    if (renderPassDescriptor.depthAttachment.texture == nil) {
        id<MTLTexture> dsTex = [self depthStencilTextureForDevice:dev width:(NSUInteger)drawW height:(NSUInteger)drawH];
        if (dsTex) {
            renderPassDescriptor.depthAttachment.texture = dsTex;
            renderPassDescriptor.depthAttachment.loadAction = MTLLoadActionClear;
            renderPassDescriptor.depthAttachment.storeAction = MTLStoreActionDontCare;
            renderPassDescriptor.depthAttachment.clearDepth = 1.0;
            renderPassDescriptor.stencilAttachment.texture = dsTex;
            renderPassDescriptor.stencilAttachment.loadAction = MTLLoadActionClear;
            renderPassDescriptor.stencilAttachment.storeAction = MTLStoreActionDontCare;
        }
    }

    // 1:1 with verified ProtoV3DMTKView: texturewidth/Height = drawable size (drawW, drawH)!
    BOOL needsReconfig = (!self.mixParamsValid ||
                          drawW != self.lastDrawW ||
                          drawH != self.lastDrawH ||
                          scaleType != self.lastScaleType ||
                          orientation != self.lastOrientation ||
                          inType != self.lastInType ||
                          fmt != self.lastPixelFormat);

    if (needsReconfig) {
        if (!forCalibMode && [self.api respondsToSelector:@selector(handAdjust:)]) {
            [self.api handAdjust:0];
        }
        // Clear retained drawable BEFORE SetTextureMixParam so iOSMetal3D::setTextureData: NEVER skips!
        [self.api setDrawable:nil renderPassDescriptor:nil];

        int mixRet = [self.api SetTextureMixParam:1
                                     texturewidth:drawW
                                    textureHeight:drawH
                                   outTextureType:0
                                     displaywidth:screenW
                                    displayHeight:screenH
                                     outscaleType:scaleType
                                      orientation:orientation
                                 colorPixelFormat:fmt];
        L3DDiagLog(@"SetTextureMixParam ret=%d backend=%@ in=%dx%d drw=%dx%d scr=%dx%d view=(%d,%d,%dx%d) fmt=%lu ori=%d sc=%d inType=%d",
                   mixRet, backendName, inW, inH, drawW, drawH, screenW, screenH,
                   viewX, viewY, viewW, viewH, (unsigned long)fmt, orientation, scaleType, inType);
        self.lastDrawW = drawW;
        self.lastDrawH = drawH;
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
    // Immediately clear drawable reference inside iOSMetal3D to prevent pool starvation & future param skips!
    [self.api setDrawable:nil renderPassDescriptor:nil];

    if (res >= 0) {
        self.renderedFrameCount += 1;
        self.fpsFrameCount += 1;
        CFTimeInterval now = CACurrentMediaTime();
        if (self.fpsLastTime == 0.0) {
            self.fpsLastTime = now;
        } else if (now - self.fpsLastTime >= 0.5) {
            self.renderFPS = (float)(self.fpsFrameCount / (now - self.fpsLastTime));
            self.fpsFrameCount = 0;
            self.fpsLastTime = now;
        }
        if (self.renderedFrameCount == 1 || self.renderedFrameCount == 60) {
            L3DDiagLog(@"RenderByTextureId OK count=%lu backend=%@ in=%dx%d inType=%d res=%d",
                       (unsigned long)self.renderedFrameCount, backendName, inW, inH, inType, res);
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
    _sourceFormat = sourceFormat;
    self.mixParamsValid = NO;
    self.lastInType = -1;
    if ([self isPanoramaFormat]) {
        [self operatePanoramaRatioX:0.0f ratioY:0.0f fov:80.0f];
    }
    [self saveSharedPreferences];
    L3DDiagLog(@"SourceFormat switched -> %ld (%@)", (long)sourceFormat, [L3DEngine nameForSourceFormat:sourceFormat]);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)setScaleMode:(L3DScaleMode)scaleMode {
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

- (void)setImageRotate:(int)imageRotate {
    _imageRotate = imageRotate ? 1 : 0;
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setImageRotate:)]) {
        [self.api setImageRotate:_imageRotate];
    }
    [self.renderLock unlock];
}

- (void)setDepthDiscount:(int)depthDiscount {
    _depthDiscount = MAX(1, MIN(5, depthDiscount));
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setDepthDisCount:)]) {
        [self.api setDepthDisCount:_depthDiscount];
    }
    [self.renderLock unlock];
    [self saveSharedPreferences];
}

- (void)setOffsetXValue:(float)offsetXValue {
    _offsetXValue = offsetXValue;
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setOffsetXValue:)]) {
        [self.api setOffsetXValue:offsetXValue];
    }
    [self.renderLock unlock];
    [self saveSharedPreferences];
}

- (void)setEyeTrackingEnabled:(BOOL)eyeTrackingEnabled {
    _eyeTrackingEnabled = eyeTrackingEnabled;
    [self updateEyeTrackingState];
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:self];
    });
}

- (void)setShowEyeDistance:(BOOL)showEyeDistance {
    _showEyeDistance = showEyeDistance;
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:self];
    });
}

- (void)setShowEyeDistanceAlert:(BOOL)showEyeDistanceAlert {
    _showEyeDistanceAlert = showEyeDistanceAlert;
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:self];
    });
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
    BOOL shouldRun = (self.eyeTrackingEnabled && self.isActive);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (shouldRun) {
            AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
            if (auth == AVAuthorizationStatusNotDetermined) {
                [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
                    if (granted) [self updateEyeTrackingState];
                }];
                return;
            }
            if (auth != AVAuthorizationStatusAuthorized) return;
        }

        [self.renderLock lock];
        if (self.api) {
            if (shouldRun) {
                if ([self.api respondsToSelector:@selector(openDetectEyes)]) [self.api openDetectEyes];
            } else {
                if ([self.api respondsToSelector:@selector(closeDetectEyes)]) [self.api closeDetectEyes];
                self.eyeTrackStatus = 0;
            }
        }
        [self.renderLock unlock];
    });
}

// MARK: - VR Panorama, Screenshot, Optical Report

- (void)operatePanoramaRatioX:(float)rx ratioY:(float)ry fov:(float)fov {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(swipeGesture:ratioY:fov:)]) {
        [self.api swipeGesture:rx ratioY:ry fov:fov];
    }
    [self.renderLock unlock];
}

- (void)resetViewTransform {
    [self.renderLock lock];
    if (self.api) {
        if ([self.api respondsToSelector:@selector(setScaleFactor:scaleCenterX:scaleCenterY:)]) {
            [self.api setScaleFactor:1.0f scaleCenterX:0.5f scaleCenterY:0.5f];
        }
        if ([self.api respondsToSelector:@selector(swipeGesture:ratioY:fov:)]) {
            [self.api swipeGesture:0.0f ratioY:0.0f fov:80.0f];
        }
    }
    [self.renderLock unlock];
}

- (nullable UIImage *)capture3DScreenshot {
    UIImage *shot = nil;
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(getVideoShotImage)]) {
        shot = [self.api getVideoShotImage];
    }
    [self.renderLock unlock];
    return shot;
}

- (NSString *)opticalParamsReport {
    [self ensureInitializedWithDevice:MTLCreateSystemDefaultDevice()];
    NSMutableString *s = [NSMutableString string];
    Class apiCls = L3DGetMS3DApiClass();
    Class utilCls = L3DGetS3DUtilClass();
    NSString *ver = (apiCls && [apiCls respondsToSelector:@selector(getVer)]) ? [(id)apiCls getVer] : @"?";
    NSString *dev = (utilCls && [utilCls respondsToSelector:@selector(getDeviceName)]) ? [(id)utilCls getDeviceName] : @"?";
    BOOL sup = (utilCls && [utilCls respondsToSelector:@selector(isSupportDevice)]) ? [(id)utilCls isSupportDevice] : NO;
    [s appendFormat:@"宿主App: %@\n", [NSBundle mainBundle].bundleIdentifier ?: @"?"];
    [s appendFormat:@"SDK版本: %@ | 机型: %@ (支持=%@)\n", ver ?: @"?", dev ?: @"?", sup ? @"YES" : @"NO"];
    [s appendFormat:@"校准: %@ | InitRet=%d | 画面源=%@ (%dx%d %.0ffps)\n",
     self.isCalibrated ? @"已校准 ✓" : @"未校准 ✗", self.initReturnCode,
     self.lastRenderBackend, self.lastInputWidth, self.lastInputHeight, self.renderFPS];
    [s appendFormat:@"UUID: %@\n", [self readUUIDFromLocalConfig] ?: @"(未绑定)"];

    [self.renderLock lock];
    id<L3DMS3DApiProtocol> api = self.api;
    if (api) {
        [s appendString:@"\n--- 光栅光学参数 ---\n"];
        if ([api respondsToSelector:@selector(getLcdCurrL)])     [s appendFormat:@"CurrL: %.2f mm\n", [api getLcdCurrL]];
        if ([api respondsToSelector:@selector(getLcdBestL)])     [s appendFormat:@"BestL: %.2f mm\n", [api getLcdBestL]];
        if ([api respondsToSelector:@selector(getLcdCotA)])      [s appendFormat:@"CotA: %.6f\n", [api getLcdCotA]];
        if ([api respondsToSelector:@selector(getLcdCotB)])      [s appendFormat:@"CotB: %.6f\n", [api getLcdCotB]];
        if ([api respondsToSelector:@selector(getLcdD)])         [s appendFormat:@"LcdD: %.6f\n", [api getLcdD]];
        if ([api respondsToSelector:@selector(getLcdWp)])        [s appendFormat:@"LcdWp: %.6f\n", [api getLcdWp]];
        if ([api respondsToSelector:@selector(getLcdLineWidth)]) [s appendFormat:@"LineWidth: %.6f\n", [api getLcdLineWidth]];
        if ([api respondsToSelector:@selector(getLcdCover)])     [s appendFormat:@"LcdCover: %.6f\n", [api getLcdCover]];
        if ([api respondsToSelector:@selector(getUserRotate)])   [s appendFormat:@"UserRotate: %.6f\n", [api getUserRotate]];
        if ([api respondsToSelector:@selector(getUserMove)])     [s appendFormat:@"UserMove: %.6f\n", [api getUserMove]];
    }
    [self.renderLock unlock];
    return s;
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
    if (self.api && [self.api respondsToSelector:@selector(setUserRotate:)]) [self.api setUserRotate:val];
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
    if (self.api && [self.api respondsToSelector:@selector(setHandADCotFix:)]) [self.api setHandADCotFix:val];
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
    if (self.api && [self.api respondsToSelector:@selector(setUserMove:)]) [self.api setUserMove:val];
    [self.renderLock unlock];
}

- (void)saveCalibration {
    [self.renderLock lock];
    if (self.api) {
        if ([self.api respondsToSelector:@selector(handADSave)]) [self.api handADSave];
        if ([self.api respondsToSelector:@selector(setSave)]) [self.api setSave];
        if ([self.api respondsToSelector:@selector(handAdjust:)]) [self.api handAdjust:0];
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
    if (self.api) {
        if ([self.api respondsToSelector:@selector(setReset)]) [self.api setReset];
        if ([self.api respondsToSelector:@selector(setSave)]) [self.api setSave];
    }
    self.mixParamsValid = NO;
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
        if (ret >= 0 && [self.api respondsToSelector:@selector(SetTextureMixParam:texturewidth:textureHeight:outTextureType:displaywidth:displayHeight:outscaleType:orientation:)]) {
            CGRect nb = [UIScreen mainScreen].nativeBounds;
            int maxSide = (int)round(MAX(nb.size.width, nb.size.height));
            int minSide = (int)round(MIN(nb.size.width, nb.size.height));
            [self.api SetTextureMixParam:1
                            texturewidth:maxSide
                           textureHeight:minSide
                          outTextureType:0
                            displaywidth:maxSide
                           displayHeight:maxSide
                            outscaleType:1
                             orientation:0];
        }
    }
    [self.renderLock unlock];
    return ret;
}

- (int)autoAdjustProcessImage:(UIImage *)cameraImage {
    if (!cameraImage) return 0;
    [self.renderLock lock];
    int ret = 0;
    if (self.api && [self.api respondsToSelector:@selector(AutoAdjustProcess:)]) {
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
