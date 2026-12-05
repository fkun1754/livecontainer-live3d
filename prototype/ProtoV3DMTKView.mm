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

@property (nonatomic, assign) int eyeDistanceMM;
@property (nonatomic, assign) float renderFPS;
@property (nonatomic, assign) int initReturnCode;
@property (nonatomic, assign) CFTimeInterval fpsLastTime;
@property (nonatomic, assign) NSUInteger fpsFrameCount;
@property (nonatomic, assign) CGRect lastViewRectPx;
@property (nonatomic, strong) NSLock *apiLock;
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
        _outscaleType = 0;   // 0 = Standard
        _s3dOrientation = 0; // 0 = Landscape
        _inTextureType = 1;  // 1 = SBS LR
        _eyeTrackingEnabled = YES;
        _plusModeEnabled = NO;
        _initReturnCode = -99;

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
    // Automatically track portrait vs landscape based on actual window bounds!
    UIWindow *win = self.window;
    if (win) {
        int newOri = (win.bounds.size.width >= win.bounds.size.height) ? 0 : 1;
        if (newOri != _s3dOrientation) {
            _s3dOrientation = newOri;
            [self updateS3DParams];
        }
    }
}

- (void)updateS3DParams {
    [self.apiLock lock];
    if (self.s3dapi && self.mTextureWidth >= 2 && self.mTextureHeight >= 2) {
        // Clear retained drawable before SetTextureMixParam so iOSMetal3D::setTextureData: NEVER skips update!
        [self.s3dapi setDrawable:nil renderPassDescriptor:nil];
        [self.s3dapi SetTextureMixParam:1
                           texturewidth:self.mTextureWidth
                          textureHeight:self.mTextureHeight
                         outTextureType:self.outTextureType
                           displaywidth:self.mScreenWidth
                          displayHeight:self.mScreenHeight
                           outscaleType:self.outscaleType
                            orientation:self.s3dOrientation
                       colorPixelFormat:self.mtkView.colorPixelFormat];
    }
    [self.apiLock unlock];
}

- (void)reloadCalibrationParams {
    [self.apiLock lock];
    if (self.s3dapi && [self.s3dapi respondsToSelector:@selector(initS3DParam:)]) {
        ProtoSetSpoofBundleID(YES);
        [self.s3dapi initS3DParam:self.isManualCalibration];
        ProtoSetSpoofBundleID(NO);
    }
    [self.apiLock unlock];
    [self updateS3DParams];
}

// MARK: - Property Setters

- (void)setOutTextureType:(int)outTextureType {
    if (_outTextureType == outTextureType) return;
    _outTextureType = outTextureType;
    [self updateS3DParams];
}

- (void)setInTextureType:(int)inTextureType {
    if (_inTextureType == inTextureType) return;
    _inTextureType = inTextureType;
    [self updateS3DParams];
}

- (void)setOutscaleType:(int)outscaleType {
    if (_outscaleType == outscaleType) return;
    _outscaleType = outscaleType;
    [self updateS3DParams];
}

- (void)setS3dOrientation:(int)s3dOrientation {
    if (_s3dOrientation == s3dOrientation) return;
    _s3dOrientation = s3dOrientation;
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
        [self updateS3DParams];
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
    if (w < 2 || h < 2) return;

    // Decode into clean top-down BGRA8Unorm matching official V3DMTKView::setupTexture!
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
    [self updateS3DParams];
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
        [self updateS3DParams];
    }
}

// MARK: - MTKViewDelegate (1:1 official V3DMTKView)

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    self.mTextureWidth = (int)MAX(2.0, round(size.width));
    self.mTextureHeight = (int)MAX(2.0, round(size.height));
    [self updateS3DParams];
}

- (void)drawInMTKView:(MTKView *)view {
    id<MTLTexture> tex = self.currentTexture;
    if (!tex || !self.s3dapi) return;

    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *rpd = view.currentRenderPassDescriptor;
    if (!drawable || !rpd) return;

    // Exact official V3DMTKView::drawInMTKView: screen-space pixel rect calculation!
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
    [self.s3dapi setDrawable:drawable renderPassDescriptor:rpd];
    [self.s3dapi RenderByTextureId:tex
                     inTextureType:self.inTextureType
                             viewX:viewX
                             viewY:viewY
                             viewW:viewW
                             viewH:viewH];
    // Immediately clear drawable reference inside iOSMetal3D to prevent pool starvation & SetTextureMixParam skips!
    [self.s3dapi setDrawable:nil renderPassDescriptor:nil];
    [self.apiLock unlock];

    // FPS measurement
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
    NSString *srcStr = (self.inTextureType == 0) ? @"2D(AI)" : ((self.inTextureType == 1) ? @"左右SBS" : @"上下TB");
    NSString *oriStr = (self.s3dOrientation == 0) ? @"横屏" : @"竖屏";
    NSString *eyeStr = self.eyeTrackingEnabled ? (self.eyeDistanceMM > 0 ? [NSString stringWithFormat:@"%dmm", self.eyeDistanceMM] : @"搜眼") : @"关";
    return [NSString stringWithFormat:@"%.0ffps | %@ %@ %@ | 眼:%@ | 屏:%dx%d 帧:%lux%lu",
            self.renderFPS, modeStr, srcStr, oriStr, eyeStr,
            self.mScreenWidth, self.mScreenHeight,
            (unsigned long)self.currentTexture.width, (unsigned long)self.currentTexture.height];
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
