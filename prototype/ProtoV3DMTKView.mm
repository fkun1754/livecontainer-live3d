#import "ProtoV3DMTKView.h"
#import <AVFoundation/AVFoundation.h>

@interface ProtoV3DMTKView ()
@property (nonatomic, strong) MTKView *mtkView;
@property (nonatomic, strong, nullable) id<ProtoMS3DApi> s3dapi;
@property (nonatomic, strong, nullable) id<MTLTexture> currentTexture;
@property (nonatomic, assign) BOOL isManualCalibration;

// Exact official V3DMTKView ivars:
// mTextureWidth/Height = mtkView.drawableSize (physical pixels of render target)
// mScreenWidth/Height  = FIXED MAX/MIN of [UIScreen mainScreen].nativeBounds!
@property (nonatomic, assign) int mTextureWidth;
@property (nonatomic, assign) int mTextureHeight;
@property (nonatomic, assign) int mScreenWidth;
@property (nonatomic, assign) int mScreenHeight;

// Track last-applied SetTextureMixParam values so ANY change is guaranteed to re-apply cleanly on draw
@property (nonatomic, assign) BOOL paramsDirty;
@property (nonatomic, assign) int lastMixParamRet;
@property (nonatomic, assign) int lastRenderRet;

@property (nonatomic, assign) float vrRatioX;
@property (nonatomic, assign) float vrRatioY;
@property (nonatomic, assign) float vrFov;
@property (nonatomic, assign) float zoomScale;

@property (nonatomic, assign) int eyeDistanceMM;
@property (nonatomic, assign) float renderFPS;
@property (nonatomic, assign) int initReturnCode;
@property (nonatomic, assign) CFTimeInterval fpsLastTime;
@property (nonatomic, assign) NSUInteger fpsFrameCount;
@property (nonatomic, assign) CGRect lastViewRectPx;
@property (nonatomic, strong) NSLock *apiLock;
@property (nonatomic, assign) int captureSkipFrames;
@property (nonatomic, copy, nullable) void (^pendingCaptureBlock)(UIImage * _Nullable image, int dw, int dh, int viewW, int viewH);
@end

@implementation ProtoV3DMTKView

- (instancetype)initWithFrame:(CGRect)frame {
    return [self initWithFrame:frame isManualCalibration:NO];
}

- (instancetype)initWithFrame:(CGRect)frame isManualCalibration:(BOOL)isManualCalibration {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor blackColor];
        _isManualCalibration = isManualCalibration;
        _apiLock = [[NSLock alloc] init];

        // Exact official V3DMTKView defaults (verified from 0x100040d6c..0x100040d9c):
        _outTextureType = 0; // 0 = 3D output
        _outscaleType = 1;   // 1 = 标准 (Fit); 0 = 满屏, 2 = 3D全宽
        _s3dOrientation = (frame.size.width >= frame.size.height) ? 0 : 1; // 0 = Landscape, 1 = Portrait
        _inTextureType = 1;  // 1 = 3D 左右 (SBS)
        _eyeTrackingEnabled = YES;
        _plusModeEnabled = NO;
        _imageRotate = 0;
        _depthDiscount = 1;
        _offsetXValue = 0.0f;
        _vrRatioX = 0.0f;
        _vrRatioY = 0.0f;
        _vrFov = 80.0f;
        _zoomScale = 1.0f;
        _initReturnCode = -99;
        _paramsDirty = YES;

        [self createMTKView];
    }
    return self;
}

- (void)createMTKView {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    self.mtkView = [[MTKView alloc] initWithFrame:self.bounds device:device];
    self.mtkView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.mtkView.delegate = self;
    self.mtkView.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    // CRITICAL OFFICIAL REQUIREMENT (verified from V3DMTKView::createMTKView @ 0x100040b44):
    // iOSMetalDraw::loadAssets creates its render pipeline with Depth32Float_Stencil8 (0x104)!
    self.mtkView.depthStencilPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    self.mtkView.framebufferOnly = NO;
    self.mtkView.preferredFramesPerSecond = 60;
    self.mtkView.backgroundColor = [UIColor blackColor];
    [self addSubview:self.mtkView];

    CGSize ds = self.mtkView.drawableSize;
    self.mTextureWidth = (int)MAX(2.0, ds.width);
    self.mTextureHeight = (int)MAX(2.0, ds.height);

    // CRITICAL OFFICIAL REQUIREMENT (verified from V3DMTKView::createMTKView @ 0x100040dec):
    // mScreenWidth is ALWAYS MAX(nativeBounds.w, nativeBounds.h) (long side, e.g. 2532)
    // mScreenHeight is ALWAYS MIN(nativeBounds.w, nativeBounds.h) (short side, e.g. 1170)
    // NEVER swap them when rotating to portrait — orientation=1 handles portrait rotation!
    CGRect nb = [UIScreen mainScreen].nativeBounds;
    int nw = (int)round(nb.size.width);
    int nh = (int)round(nb.size.height);
    self.mScreenWidth = MAX(nw, nh);
    self.mScreenHeight = MIN(nw, nh);

    if (ProtoLoadS3DApi()) {
        Class apiCls = ProtoGetMS3DApiClass();
        if (apiCls) {
            id<ProtoMS3DApi> api = [[apiCls alloc] init];
            NSString *uuid = ProtoReadSavedUUID();
            ProtoSetSpoofBundleID(YES);
            int ret = -1;
            if (self.isManualCalibration && uuid.length && [api respondsToSelector:@selector(InitMetalWithDebug:uuid:)]) {
                ret = [api InitMetalWithDebug:device uuid:uuid];
            } else if (uuid.length && [api respondsToSelector:@selector(InitMetalWithUUID:uuid:)]) {
                ret = [api InitMetalWithUUID:device uuid:uuid];
            } else if ([api respondsToSelector:@selector(InitMetalWithDebug:uuid:)]) {
                ret = [api InitMetalWithDebug:device uuid:uuid ?: @""];
            } else if ([api respondsToSelector:@selector(InitMetal:)]) {
                ret = [api InitMetal:device];
            }
            ProtoSetSpoofBundleID(NO);
            self.initReturnCode = ret;
            self.s3dapi = api;

            if ([api respondsToSelector:@selector(getPlusMode)]) {
                _plusModeEnabled = [api getPlusMode];
            }

            __weak ProtoV3DMTKView *weakSelf = self;
            if ([api respondsToSelector:@selector(SetEyesStatusCallback:)]) {
                [api SetEyesStatusCallback:^(int status) {
                    weakSelf.eyeDistanceMM = status;
                    if (weakSelf.onEyeStatusChanged) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (weakSelf.onEyeStatusChanged) {
                                weakSelf.onEyeStatusChanged(status);
                            }
                        });
                    }
                }];
            }

            [self updateS3DParams];
            [self applyEyeTrackingState];
        }
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.mtkView.frame = self.bounds;
    if (!self.lockOrientationForTest && self.bounds.size.width > 10 && self.bounds.size.height > 10) {
        int newOri = (self.bounds.size.width >= self.bounds.size.height) ? 0 : 1;
        if (newOri != _s3dOrientation) {
            _s3dOrientation = newOri;
            self.paramsDirty = YES;
            [self updateS3DParams];
        }
    }
}

- (BOOL)is180Format { return (_inTextureType == 4 || _inTextureType == 5); }
- (BOOL)is360Format { return (_inTextureType == 6 || _inTextureType == 7); }
- (BOOL)isPanoramaFormat { return [self is180Format] || [self is360Format]; }

+ (NSString *)nameForInTextureType:(int)inType {
    switch (inType) {
        case 0: return @"2D(AI)";
        case 1: return @"3D左右";
        case 2: return @"3D上下";
        case 4: return @"180°上下";
        case 5: return @"180°左右";
        case 6: return @"360°上下";
        case 7: return @"360°左右";
        default: return [NSString stringWithFormat:@"模式%d", inType];
    }
}

- (void)applyMixParamsLocked {
    if (!self.s3dapi || self.mTextureWidth < 2 || self.mTextureHeight < 2) return;
    // Clear retained drawable before SetTextureMixParam so iOSMetal3D::setTextureData: NEVER skips update!
    [self.s3dapi setDrawable:nil renderPassDescriptor:nil];
    int r = [self.s3dapi SetTextureMixParam:1
                               texturewidth:self.mTextureWidth
                              textureHeight:self.mTextureHeight
                             outTextureType:self.outTextureType
                               displaywidth:self.mScreenWidth
                              displayHeight:self.mScreenHeight
                               outscaleType:self.outscaleType
                                orientation:self.s3dOrientation
                           colorPixelFormat:self.mtkView.colorPixelFormat];
    self.lastMixParamRet = r;
    self.paramsDirty = NO;
}

- (void)updateS3DParams {
    [self.apiLock lock];
    [self applyMixParamsLocked];
    [self.apiLock unlock];
}

- (void)reloadCalibrationParams {
    [self.apiLock lock];
    if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(initS3DParam:)]) {
        ProtoSetSpoofBundleID(YES);
        [self.s3dapi initS3DParam:self.isManualCalibration];
        ProtoSetSpoofBundleID(NO);
    }
    self.paramsDirty = YES;
    [self applyMixParamsLocked];
    [self.apiLock unlock];
}

- (void)resetCalibrationToDefaults {
    [self.apiLock lock];
    if (self.s3dapi) {
        if ([self.s3dapi respondsToSelector:@selector(setReset)]) [self.s3dapi setReset];
        if ([self.s3dapi respondsToSelector:@selector(setSave)]) [self.s3dapi setSave];
    }
    [self.apiLock unlock];
    [self reloadCalibrationParams];
}

// MARK: - Property Setters

- (void)setOutTextureType:(int)outTextureType {
    _outTextureType = outTextureType;
    self.paramsDirty = YES;
    [self updateS3DParams];
}

- (void)setInTextureType:(int)inTextureType {
    _inTextureType = inTextureType;
    self.paramsDirty = YES;
    [self updateS3DParams];
    if ([self isPanoramaFormat]) {
        [self operatePanoramaRatioX:0.0f ratioY:0.0f fov:80.0f];
    }
}

- (void)setOutscaleType:(int)outscaleType {
    _outscaleType = outscaleType;
    self.paramsDirty = YES;
    [self updateS3DParams];
}

- (void)setS3dOrientation:(int)s3dOrientation {
    _s3dOrientation = s3dOrientation;
    self.paramsDirty = YES;
    [self updateS3DParams];
}

- (void)setPlusModeEnabled:(BOOL)plusModeEnabled {
    _plusModeEnabled = plusModeEnabled;
    [self.apiLock lock];
    if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(setPlusMode:)]) {
        [self.s3dapi setPlusMode:plusModeEnabled];
    }
    [self.apiLock unlock];
}

- (void)setImageRotate:(int)imageRotate {
    _imageRotate = imageRotate ? 1 : 0;
    [self.apiLock lock];
    if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(setImageRotate:)]) {
        [self.s3dapi setImageRotate:_imageRotate];
    }
    [self.apiLock unlock];
}

- (void)setDepthDiscount:(int)depthDiscount {
    _depthDiscount = MAX(1, MIN(10, depthDiscount));
    [self.apiLock lock];
    if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(setDepthDisCount:)]) {
        [self.s3dapi setDepthDisCount:_depthDiscount];
    }
    [self.apiLock unlock];
}

- (void)setOffsetXValue:(float)offsetXValue {
    _offsetXValue = offsetXValue;
    [self.apiLock lock];
    if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(setOffsetXValue:)]) {
        [self.s3dapi setOffsetXValue:offsetXValue];
    }
    [self.apiLock unlock];
}

- (void)setEyeTrackingEnabled:(BOOL)eyeTrackingEnabled {
    _eyeTrackingEnabled = eyeTrackingEnabled;
    [self applyEyeTrackingState];
}

- (void)applyEyeTrackingState {
    if (self.eyeTrackingEnabled) {
        AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
        if (auth == AVAuthorizationStatusNotDetermined) {
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
                if (granted) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self applyEyeTrackingState];
                    });
                }
            }];
            return;
        }
        if (auth != AVAuthorizationStatusAuthorized) return;
        [self.apiLock lock];
        if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(openDetectEyes)]) {
            [self.s3dapi openDetectEyes];
        }
        [self.apiLock unlock];
    } else {
        [self.apiLock lock];
        if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(closeDetectEyes)]) {
            [self.s3dapi closeDetectEyes];
        }
        self.eyeDistanceMM = 0;
        [self.apiLock unlock];
    }
}

// MARK: - VR Panorama & Zoom/Pan Controls

- (void)operatePanoramaRatioX:(float)ratioX ratioY:(float)ratioY fov:(float)fov {
    float clampedX = MAX(-(float)M_PI_2 * 0.95f, MIN((float)M_PI_2 * 0.95f, ratioX));
    float clampedFov = MAX(40.0f, MIN(115.0f, fov));
    self.vrRatioX = clampedX;
    self.vrRatioY = ratioY;
    self.vrFov = clampedFov;

    [self.apiLock lock];
    if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(swipeGesture:ratioY:fov:)]) {
        [self.s3dapi swipeGesture:clampedX ratioY:ratioY fov:clampedFov];
    }
    [self.apiLock unlock];
}

- (void)setZoomScale:(float)scale centerX:(float)cx centerY:(float)cy {
    float s = MAX(1.0f, MIN(4.0f, scale));
    float ncx = MAX(0.0f, MIN(1.0f, cx));
    float ncy = MAX(0.0f, MIN(1.0f, cy));
    self.zoomScale = s;

    [self.apiLock lock];
    if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(setScaleFactor:scaleCenterX:scaleCenterY:)]) {
        [self.s3dapi setScaleFactor:s scaleCenterX:ncx scaleCenterY:ncy];
    }
    [self.apiLock unlock];
}

- (void)panZoomOffsetX:(float)dx offsetY:(float)dy {
    [self.apiLock lock];
    if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(setScaleSwipeOffSet:offsetY:)]) {
        [self.s3dapi setScaleSwipeOffSet:dx offsetY:dy];
    }
    [self.apiLock unlock];
}

- (void)resetViewTransform {
    [self setZoomScale:1.0f centerX:0.5f centerY:0.5f];
    [self operatePanoramaRatioX:0.0f ratioY:0.0f fov:80.0f];
}

// MARK: - 3D Screenshot & Offscreen GPU Pixel Readback (for Self-Test!)

- (nullable UIImage *)capture3DScreenshot {
    UIImage *shot = nil;
    [self.apiLock lock];
    if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(getVideoShotImage)]) {
        shot = [self.s3dapi getVideoShotImage];
    }
    [self.apiLock unlock];

    if (!shot && self.mtkView.bounds.size.width > 10 && self.mtkView.bounds.size.height > 10) {
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = [UIScreen mainScreen].nativeScale;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:self.mtkView.bounds.size format:fmt];
        shot = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [self.mtkView drawViewHierarchyInRect:self.mtkView.bounds afterScreenUpdates:NO];
        }];
    }
    return shot;
}

- (void)captureNextLiveFrameAfterFrames:(int)skipFrames completion:(void (^)(UIImage * _Nullable image, int dw, int dh, int viewW, int viewH))completion {
    self.captureSkipFrames = MAX(0, skipFrames);
    self.pendingCaptureBlock = completion;
}

- (nullable UIImage *)imageFromMTLTexture:(id<MTLTexture>)tex {
    if (!tex) return nil;
    NSUInteger tw = tex.width;
    NSUInteger th = tex.height;
    if (tw < 4 || th < 4) return nil;

    size_t bpr = tw * 4;
    uint8_t *buf = (uint8_t *)calloc(th, bpr);
    if (!buf) return nil;

    // Blit into a dedicated MTLStorageModeShared texture and waitUntilCompleted so GPU output is 100% synchronized!
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:tex.pixelFormat
                                                                                  width:tw
                                                                                 height:th
                                                                              mipmapped:NO];
    sd.storageMode = MTLStorageModeShared;
    sd.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> sharedTex = [self.mtkView.device newTextureWithDescriptor:sd];
    id<MTLCommandQueue> q = [self.mtkView.device newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:tex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(tw, th, 1)
                toTexture:sharedTex
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    [sharedTex getBytes:buf bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0];

    CGBitmapInfo bi = (tex.pixelFormat == MTLPixelFormatRGBA8Unorm)
        ? (kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast)
        : (kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf, tw, th, 8, bpr, cs, bi);
    CGImageRef cg = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
    if (ctx) CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    free(buf);
    if (!cg) return nil;
    UIImage *res = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return res;
}

- (BOOL)detectIs3DImage:(UIImage *)image {
    if (!image) return NO;
    Class utilCls = ProtoGetS3DUtilClass();
    if (utilCls && [utilCls respondsToSelector:@selector(is3DImage:)]) {
        return [(id)utilCls is3DImage:image];
    }
    return NO;
}

- (BOOL)detectIs3DPixelBuffer:(CVPixelBufferRef)pixelBuffer {
    if (!pixelBuffer) return NO;
    Class utilCls = ProtoGetS3DUtilClass();
    if (utilCls && [utilCls respondsToSelector:@selector(is3DPixelBuffer:)]) {
        return [(id)utilCls is3DPixelBuffer:pixelBuffer];
    }
    return NO;
}

// MARK: - Optical Params Diagnostics

- (NSString *)opticalParamsReport {
    NSMutableString *s = [NSMutableString string];
    Class apiCls = ProtoGetMS3DApiClass();
    Class utilCls = ProtoGetS3DUtilClass();

    NSString *ver = (apiCls && [apiCls respondsToSelector:@selector(getVer)]) ? [(id)apiCls getVer] : @"?";
    BOOL cal = (apiCls && [apiCls respondsToSelector:@selector(checkADJustData)]) ? [(id)apiCls checkADJustData] : NO;
    NSString *dev = (utilCls && [utilCls respondsToSelector:@selector(getDeviceName)]) ? [(id)utilCls getDeviceName] : @"?";
    BOOL sup = (utilCls && [utilCls respondsToSelector:@selector(isSupportDevice)]) ? [(id)utilCls isSupportDevice] : NO;
    NSString *uuid = ProtoReadSavedUUID() ?: @"(未绑定)";

    [s appendFormat:@"SDK 版本: %@\n", ver ?: @"?"];
    [s appendFormat:@"机型识别: %@ (支持=%@)\n", dev ?: @"?", sup ? @"YES" : @"NO"];
    [s appendFormat:@"校准状态: %@ (InitRet=%d MixRet=%d DrawRet=%d)\n", cal ? @"已校准 ✓" : @"未校准 ✗", self.initReturnCode, self.lastMixParamRet, self.lastRenderRet];
    [s appendFormat:@"UUID: %@\n", uuid];
    [s appendFormat:@"物理屏参数: %dx%d | 渲染目标: %dx%d | 方向:%d\n", self.mScreenWidth, self.mScreenHeight, self.mTextureWidth, self.mTextureHeight, self.s3dOrientation];

    [self.apiLock lock];
    id<ProtoMS3DApi> api = self.s3dapi;
    if (api) {
        [s appendString:@"\n--- 光栅底层光学参数 ---\n"];
        if ([api respondsToSelector:@selector(getLcdCurrL)])     [s appendFormat:@"CurrL (当前视距): %.2f mm\n", [api getLcdCurrL]];
        if ([api respondsToSelector:@selector(getLcdBestL)])     [s appendFormat:@"BestL (最佳视距): %.2f mm\n", [api getLcdBestL]];
        if ([api respondsToSelector:@selector(getLcdCotA)])      [s appendFormat:@"CotA (斜率A): %.6f\n", [api getLcdCotA]];
        if ([api respondsToSelector:@selector(getLcdCotB)])      [s appendFormat:@"CotB (斜率B): %.6f\n", [api getLcdCotB]];
        if ([api respondsToSelector:@selector(getLcdD)])         [s appendFormat:@"LcdD (折射距): %.6f\n", [api getLcdD]];
        if ([api respondsToSelector:@selector(getLcdWp)])        [s appendFormat:@"LcdWp (节距): %.6f\n", [api getLcdWp]];
        if ([api respondsToSelector:@selector(getLcdLineWidth)]) [s appendFormat:@"LineWidth (线宽): %.6f\n", [api getLcdLineWidth]];
        if ([api respondsToSelector:@selector(getLcdCover)])     [s appendFormat:@"LcdCover (覆膜): %.6f\n", [api getLcdCover]];

        [s appendString:@"\n--- 用户手动微调偏置 ---\n"];
        if ([api respondsToSelector:@selector(getUserRotate)])   [s appendFormat:@"UserRotate: %.6f\n", [api getUserRotate]];
        if ([api respondsToSelector:@selector(getUserMove)])     [s appendFormat:@"UserMove: %.6f\n", [api getUserMove]];
        if ([api respondsToSelector:@selector(getUserWpFix)])    [s appendFormat:@"UserWpFix: %.6f\n", [api getUserWpFix]];
        if ([api respondsToSelector:@selector(getUserDFix)])     [s appendFormat:@"UserDFix: %.6f\n", [api getUserDFix]];
        if ([api respondsToSelector:@selector(getPlusMode)])     [s appendFormat:@"PlusMode: %@\n", [api getPlusMode] ? @"开启" : @"关闭"];
    }
    [self.apiLock unlock];
    return s;
}

// MARK: - Media Input Methods (1:1 official V3DMTKView)

- (void)setupVideo:(CVPixelBufferRef)pixelBuffer {
    if (!pixelBuffer || !self.mtkView.device) return;
    size_t w = CVPixelBufferGetWidth(pixelBuffer);
    size_t h = CVPixelBufferGetHeight(pixelBuffer);
    if (w < 2 || h < 2) return;

    id<MTLTexture> tex = self.currentTexture;
    if (!tex || tex.width != w || tex.height != h || tex.pixelFormat != MTLPixelFormatBGRA8Unorm) {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                        width:w
                                                                                       height:h
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        tex = [self.mtkView.device newTextureWithDescriptor:desc];
        self.currentTexture = tex;
        self.paramsDirty = YES;
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    void *base = CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t bpr = CVPixelBufferGetBytesPerRow(pixelBuffer);
    if (base && tex) {
        [tex replaceRegion:MTLRegionMake2D(0, 0, w, h)
               mipmapLevel:0
                 withBytes:base
               bytesPerRow:bpr];
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
}

- (void)showImage:(UIImage *)image {
    if (!image || !self.mtkView.device) return;
    CGImageRef cgImg = image.CGImage;
    if (!cgImg) return;

    size_t w = CGImageGetWidth(cgImg);
    size_t h = CGImageGetHeight(cgImg);
    if (image.imageOrientation != UIImageOrientationUp) {
        CGSize sz = CGSizeMake(image.size.width * image.scale, image.size.height * image.scale);
        if (sz.width >= 2 && sz.height >= 2) {
            UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
            fmt.scale = 1.0;
            UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
            UIImage *up = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                [image drawInRect:CGRectMake(0, 0, sz.width, sz.height)];
            }];
            if (up.CGImage) {
                cgImg = up.CGImage;
                w = CGImageGetWidth(cgImg);
                h = CGImageGetHeight(cgImg);
            }
        }
    }
    if (w < 2 || h < 2) return;

    size_t bpr = w * 4;
    void *pixels = calloc(h, bpr);
    if (!pixels) return;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(pixels, w, h, 8, bpr, cs,
                                             kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cgImg);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);

    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:w
                                                                                   height:h
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [self.mtkView.device newTextureWithDescriptor:desc];
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:pixels bytesPerRow:bpr];
    free(pixels);

    self.currentTexture = tex;
    self.paramsDirty = YES;
}

- (void)setHandADImagePath:(NSString *)imagePath {
    if (!imagePath.length || !self.s3dapi || !self.mtkView.device) return;
    [self.apiLock lock];
    id<MTLTexture> tex = nil;
    if ([self.s3dapi respondsToSelector:@selector(setHandADImagePath:mtkDevice:)]) {
        tex = [self.s3dapi setHandADImagePath:imagePath mtkDevice:self.mtkView.device];
    }
    [self.apiLock unlock];
    if (tex) {
        self.currentTexture = tex;
        self.paramsDirty = YES;
    }
}

// MARK: - MTKViewDelegate (1:1 official V3DMTKView + strict atomic param sync!)

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    int dw = (int)MAX(2.0, round(size.width));
    int dh = (int)MAX(2.0, round(size.height));
    self.mTextureWidth = dw;
    self.mTextureHeight = dh;
    if (!self.lockOrientationForTest) {
        _s3dOrientation = (dw >= dh) ? 0 : 1;
    }
    self.paramsDirty = YES;
    [self updateS3DParams];
}

- (void)drawInMTKView:(MTKView *)view {
    id<MTLTexture> tex = self.currentTexture;
    if (!tex || !self.s3dapi) return;

    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *rpd = view.currentRenderPassDescriptor;
    if (!drawable || !rpd) return;

    int dw = (int)drawable.texture.width;
    int dh = (int)drawable.texture.height;
    if (dw < 2 || dh < 2) return;

    UIWindow *win = self.window;
    CGRect rectInWin = win ? [self convertRect:self.bounds toView:win] : self.bounds;
    CGFloat scale = [UIScreen mainScreen].nativeScale;
    int viewX = (int)floor(rectInWin.origin.x * scale + 0.5);
    int viewY = (int)floor(rectInWin.origin.y * scale + 0.5);
    int viewW = (int)floor(rectInWin.size.width * scale + 0.5);
    int viewH = (int)floor(rectInWin.size.height * scale + 0.5);
    if (viewW < 2 || viewH < 2) return;
    self.lastViewRectPx = CGRectMake(viewX, viewY, viewW, viewH);

    [self.apiLock lock];
    // GUARANTEE orientation & drawable size are ALWAYS 100% in sync with real physical drawable!
    if (dw != self.mTextureWidth || dh != self.mTextureHeight) {
        self.mTextureWidth = dw;
        self.mTextureHeight = dh;
        self.paramsDirty = YES;
    }
    if (!self.lockOrientationForTest) {
        int actualOri = (dw >= dh) ? 0 : 1;
        if (actualOri != _s3dOrientation) {
            _s3dOrientation = actualOri;
            self.paramsDirty = YES;
        }
    }
    if (self.paramsDirty) {
        [self applyMixParamsLocked];
    }

    [self.s3dapi setDrawable:drawable renderPassDescriptor:rpd];
    int r = [self.s3dapi RenderByTextureId:tex
                             inTextureType:self.inTextureType
                                     viewX:viewX
                                     viewY:viewY
                                     viewW:viewW
                                     viewH:viewH];
    self.lastRenderRet = r;
    // Immediately clear drawable reference inside iOSMetal3D to prevent pool starvation & SetTextureMixParam skips!
    [self.s3dapi setDrawable:nil renderPassDescriptor:nil];
    [self.apiLock unlock];

    if (self.pendingCaptureBlock) {
        if (self.captureSkipFrames > 0) {
            self.captureSkipFrames -= 1;
        } else {
            void (^cb)(UIImage * _Nullable, int, int, int, int) = self.pendingCaptureBlock;
            self.pendingCaptureBlock = nil;
            // Wait briefly for S3dapi's Metal commandBuffer to finish writing to drawable.texture, then blit!
            id<MTLTexture> dTex = drawable.texture;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(40 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                UIImage *snap = [self imageFromMTLTexture:dTex];
                cb(snap, dw, dh, viewW, viewH);
            });
        }
    }

    self.fpsFrameCount += 1;
    CFTimeInterval now = CACurrentMediaTime();
    if (self.fpsLastTime == 0.0) {
        self.fpsLastTime = now;
    } else if (now - self.fpsLastTime >= 0.5) {
        self.renderFPS = (float)(self.fpsFrameCount / (now - self.fpsLastTime));
        self.fpsFrameCount = 0;
        self.fpsLastTime = now;
    }
}

- (NSString *)debugSummary {
    NSString *modeStr = (self.outTextureType == 0) ? @"3D" : @"2D";
    NSString *srcStr = [ProtoV3DMTKView nameForInTextureType:self.inTextureType];
    NSString *scaleStr = (self.outscaleType == 0) ? @"满屏" : ((self.outscaleType == 1) ? @"标准" : @"全宽");
    NSString *oriStr = (self.s3dOrientation == 0) ? @"横" : @"竖";
    NSString *eyeStr = self.eyeTrackingEnabled ? (self.eyeDistanceMM > 0 ? [NSString stringWithFormat:@"%dmm", self.eyeDistanceMM] : @"搜眼") : @"关";
    return [NSString stringWithFormat:@"%.0ffps | %@·%@·%@·%@ | 眼:%@ | %dx%d",
            self.renderFPS, modeStr, srcStr, scaleStr, oriStr, eyeStr,
            self.mTextureWidth, self.mTextureHeight];
}

- (void)shutdown {
    self.mtkView.paused = YES;
    self.mtkView.delegate = nil;
    [self.apiLock lock];
    if (self.s3dapi) {
        if ([self.s3dapi respondsToSelector:@selector(closeDetectEyes)]) {
            [self.s3dapi closeDetectEyes];
        }
        if ([self.s3dapi respondsToSelector:@selector(shutDown)]) {
            [self.s3dapi shutDown];
        }
        self.s3dapi = nil;
    }
    [self.apiLock unlock];
}

- (void)dealloc {
    [self shutdown];
}

@end
