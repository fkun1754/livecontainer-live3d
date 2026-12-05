#import "L3DVideoHook.h"
#import "L3DEngine.h"
#import "L3DMetalHook.h"
#import "L3DPathAndHooks.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/EAGLDrawable.h>
#import <OpenGLES/ES2/gl.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <vector>

static const void *kL3DVideoOverlayKey = &kL3DVideoOverlayKey;
static const void *kL3DVideoOutputKey = &kL3DVideoOutputKey;
static const void *kL3DEAGLLayerKey = &kL3DEAGLLayerKey;
static const void *kL3DConvTextureKey = &kL3DConvTextureKey;
static const void *kL3DBusyFlagKey = &kL3DBusyFlagKey;
static const void *kL3DRendererOwnerLayerKey = &kL3DRendererOwnerLayerKey;
static const void *kL3DReadFBOKey = &kL3DReadFBOKey;
static __weak CAEAGLLayer *gLastActiveEAGLLayer = nil;

@interface L3DVideoHookManager : NSObject
@property (nonatomic, strong) NSHashTable<AVPlayerLayer *> *playerLayers;
@property (nonatomic, strong) NSHashTable<CALayer *> *allOverlayOwners;
@property (nonatomic, strong, nullable) CADisplayLink *displayLink;
@property (nonatomic, strong, nullable) id<MTLDevice> device;
@property (nonatomic, strong, nullable) id<MTLCommandQueue> convQueue;
@property (nonatomic, strong, nullable) CIContext *ciContext;
@property (nonatomic, assign) CVMetalTextureCacheRef textureCache;
@property (nonatomic, assign) CGColorSpaceRef srgbSpace;
+ (instancetype)shared;
- (void)registerPlayerLayer:(AVPlayerLayer *)layer;
- (AVPlayerItemVideoOutput *)attachOutputIfNeededForPlayer:(AVPlayer *)player;
- (void)syncOverlayFrameForLayer:(CALayer *)ownerLayer;
- (void)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer ontoOwnerLayer:(CALayer *)ownerLayer backend:(NSString *)backend;
- (void)renderGLRGBA:(const uint8_t *)rgba width:(int)w height:(int)h ontoOwnerLayer:(CALayer *)ownerLayer;
- (void)scanAllWindowsForVideoLayers;
- (void)refreshActiveState;
@end

@implementation L3DVideoHookManager

+ (instancetype)shared {
    static L3DVideoHookManager *mgr = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mgr = [[L3DVideoHookManager alloc] init];
    });
    return mgr;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _playerLayers = [NSHashTable weakObjectsHashTable];
        _allOverlayOwners = [NSHashTable weakObjectsHashTable];
        _device = MTLCreateSystemDefaultDevice();
        _srgbSpace = CGColorSpaceCreateDeviceRGB();
        if (_device) {
            _convQueue = [_device newCommandQueue];
            _ciContext = [CIContext contextWithMTLDevice:_device options:@{
                kCIContextWorkingColorSpace: [NSNull null],
                kCIContextCacheIntermediates: @NO,
            }];
            CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, _device, NULL, &_textureCache);
        }
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(refreshActiveState)
                                                     name:L3DEngineStateDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    if (_textureCache) {
        CFRelease(_textureCache);
        _textureCache = NULL;
    }
    if (_srgbSpace) {
        CGColorSpaceRelease(_srgbSpace);
        _srgbSpace = NULL;
    }
}

- (void)registerPlayerLayer:(AVPlayerLayer *)layer {
    if (!layer) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.playerLayers addObject:layer];
        if (layer.player) {
            [self attachOutputIfNeededForPlayer:layer.player];
        }
        [self refreshActiveState];
    });
}

- (void)scanSublayersRecursively:(CALayer *)layer depth:(int)depth summary:(NSMutableArray<NSString *> *)summary {
    if (!layer || depth > 25) return;
    NSString *clsName = NSStringFromClass(layer.class);
    BOOL interesting = ([layer isKindOfClass:[AVPlayerLayer class]] ||
                        [layer isKindOfClass:[AVSampleBufferDisplayLayer class]] ||
                        [layer isKindOfClass:[CAMetalLayer class]] ||
                        [layer isKindOfClass:[CAEAGLLayer class]] ||
                        [clsName containsString:@"Video"] ||
                        [clsName containsString:@"Player"] ||
                        [clsName containsString:@"MPV"] ||
                        [clsName containsString:@"Metal"] ||
                        [clsName containsString:@"GL"]);
    if (interesting && layer.bounds.size.width >= 50 && layer.bounds.size.height >= 50) {
        [summary addObject:[NSString stringWithFormat:@"%@(%.0fx%.0f,hidden=%d)",
                            clsName, layer.bounds.size.width, layer.bounds.size.height, (int)layer.hidden]];
    }
    if ([layer isKindOfClass:[AVPlayerLayer class]]) {
        AVPlayerLayer *pl = (AVPlayerLayer *)layer;
        [self.playerLayers addObject:pl];
        if (pl.player) {
            [self attachOutputIfNeededForPlayer:pl.player];
        }
    } else if ([layer isKindOfClass:[CAEAGLLayer class]]) {
        if (!layer.hidden && layer.bounds.size.width >= 80 && layer.bounds.size.height >= 80) {
            gLastActiveEAGLLayer = (CAEAGLLayer *)layer;
        }
    } else if ([layer isKindOfClass:[AVSampleBufferDisplayLayer class]]) {
        if (@available(iOS 17.0, *)) {
            AVSampleBufferDisplayLayer *sbdl = (AVSampleBufferDisplayLayer *)layer;
            id renderer = sbdl.sampleBufferRenderer;
            if (renderer) {
                objc_setAssociatedObject(renderer, kL3DRendererOwnerLayerKey, sbdl, OBJC_ASSOCIATION_ASSIGN);
            }
        }
    }
    for (CALayer *sub in [layer.sublayers copy]) {
        [self scanSublayersRecursively:sub depth:depth + 1 summary:summary];
    }
}

- (void)scanAllWindowsForVideoLayers {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self scanAllWindowsForVideoLayers];
        });
        return;
    }
    NSMutableArray<NSString *> *summary = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    [self scanSublayersRecursively:w.layer depth:0 summary:summary];
                }
            }
        }
    }
    L3DDiagLog(@"Window scan found render layers (%lu): %@",
               (unsigned long)summary.count, [summary componentsJoinedByString:@", "]);
}

- (AVPlayerItemVideoOutput *)attachOutputIfNeededForPlayer:(AVPlayer *)player {
    AVPlayerItem *item = player.currentItem;
    if (!item) return nil;

    AVPlayerItemVideoOutput *existing = objc_getAssociatedObject(item, kL3DVideoOutputKey);
    if (existing) return existing;

    NSDictionary *attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    AVPlayerItemVideoOutput *output = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:attrs];
    output.suppressesPlayerRendering = NO;
    [item addOutput:output];
    objc_setAssociatedObject(item, kL3DVideoOutputKey, output, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return output;
}

- (CAMetalLayer *)overlayLayerForOwner:(CALayer *)ownerLayer createIfNeeded:(BOOL)create {
    if (!ownerLayer) return nil;
    CAMetalLayer *overlay = objc_getAssociatedObject(ownerLayer, kL3DVideoOverlayKey);
    if (!overlay && create && self.device) {
        overlay = [CAMetalLayer layer];
        overlay.device = self.device;
        overlay.pixelFormat = MTLPixelFormatBGRA8Unorm;
        overlay.framebufferOnly = NO;
        overlay.opaque = YES;
        overlay.contentsScale = [UIScreen mainScreen].nativeScale;
        overlay.zPosition = 999.0;
        L3DMarkOwnMetalLayer(overlay);
        [ownerLayer addSublayer:overlay];
        objc_setAssociatedObject(ownerLayer, kL3DVideoOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self.allOverlayOwners addObject:ownerLayer];
    }
    return overlay;
}

- (void)syncOverlayFrameForLayer:(CALayer *)ownerLayer {
    CAMetalLayer *overlay = [self overlayLayerForOwner:ownerLayer createIfNeeded:NO];
    if (!overlay) return;

    CGRect targetFrame = ownerLayer.bounds;
    if ([ownerLayer isKindOfClass:[AVPlayerLayer class]]) {
        CGRect vr = ((AVPlayerLayer *)ownerLayer).videoRect;
        if (!CGRectIsEmpty(vr) && vr.size.width >= 20 && vr.size.height >= 20) {
            targetFrame = vr;
        }
    }
    CGFloat scale = [UIScreen mainScreen].nativeScale;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    overlay.frame = targetFrame;
    overlay.contentsScale = scale;
    overlay.drawableSize = CGSizeMake(MAX(2.0, round(targetFrame.size.width * scale)),
                                      MAX(2.0, round(targetFrame.size.height * scale)));
    [CATransaction commit];
}

- (id<MTLTexture>)reusableTextureForOwner:(CALayer *)owner width:(NSUInteger)w height:(NSUInteger)h format:(MTLPixelFormat)fmt {
    id<MTLTexture> tex = objc_getAssociatedObject(owner, kL3DConvTextureKey);
    if (tex && tex.width == w && tex.height == h && tex.pixelFormat == fmt) {
        return tex;
    }
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                    width:w
                                                                                   height:h
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModeShared;
    tex = [self.device newTextureWithDescriptor:desc];
    if (tex) {
        objc_setAssociatedObject(owner, kL3DConvTextureKey, tex, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return tex;
}

- (void)presentInputTexture:(id<MTLTexture>)inputTex ontoOwnerLayer:(CALayer *)ownerLayer backend:(NSString *)backend {
    if (!inputTex || !ownerLayer || ![L3DEngine shared].isActive) return;
    if (ownerLayer.hidden || !ownerLayer.superlayer || ownerLayer.bounds.size.width < 80 || ownerLayer.bounds.size.height < 80) {
        CAMetalLayer *ov = [self overlayLayerForOwner:ownerLayer createIfNeeded:NO];
        ov.hidden = YES;
        return;
    }
    CAMetalLayer *overlay = [self overlayLayerForOwner:ownerLayer createIfNeeded:YES];
    if (!overlay) return;
    overlay.hidden = NO;
    [self syncOverlayFrameForLayer:ownerLayer];
    id<CAMetalDrawable> drawable = [overlay nextDrawable];
    if (!drawable || !drawable.texture) return;

    // Exact official V3DMTKView screen-space rect & orientation calculation!
    CALayer *rootLayer = overlay;
    while (rootLayer.superlayer) rootLayer = rootLayer.superlayer;
    CGFloat scale = [UIScreen mainScreen].nativeScale;
    CGRect rectInRoot = [overlay convertRect:overlay.bounds toLayer:rootLayer];
    CGRect rectPx = CGRectMake(rectInRoot.origin.x * scale,
                               rectInRoot.origin.y * scale,
                               rectInRoot.size.width * scale,
                               rectInRoot.size.height * scale);
    BOOL isLandscape = (rootLayer.bounds.size.width > rootLayer.bounds.size.height);

    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture = drawable.texture;
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

    [[L3DEngine shared] renderTexture:inputTex
                           toDrawable:drawable
                 renderPassDescriptor:rpd
                           viewRectPx:rectPx
                          isLandscape:isLandscape
                       overrideSource:[L3DEngine shared].sourceFormat
                         forCalibMode:NO
                              backend:backend];
}

// Converts ANY CVPixelBuffer (BGRA, NV12 420v/420f, P010 HDR) to a BGRA8Unorm MTLTexture on GPU and renders 3D!
- (void)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer ontoOwnerLayer:(CALayer *)ownerLayer backend:(NSString *)backend {
    if (!pixelBuffer || !ownerLayer || !self.device || ![L3DEngine shared].isActive) return;
    if (![NSThread isMainThread]) {
        CVPixelBufferRetain(pixelBuffer);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self renderPixelBuffer:pixelBuffer ontoOwnerLayer:ownerLayer backend:backend];
            CVPixelBufferRelease(pixelBuffer);
        });
        return;
    }

    size_t w = CVPixelBufferGetWidth(pixelBuffer);
    size_t h = CVPixelBufferGetHeight(pixelBuffer);
    if (w < 16 || h < 16) return;

    OSType pixFmt = CVPixelBufferGetPixelFormatType(pixelBuffer);
    id<MTLTexture> inputTex = nil;
    CVMetalTextureRef cvTex = NULL;

    if (pixFmt == kCVPixelFormatType_32BGRA && self.textureCache) {
        CVReturn st = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                self.textureCache,
                                                                pixelBuffer,
                                                                NULL,
                                                                MTLPixelFormatBGRA8Unorm,
                                                                w, h, 0,
                                                                &cvTex);
        if (st == kCVReturnSuccess && cvTex) {
            inputTex = CVMetalTextureGetTexture(cvTex);
        }
    }

    if (!inputTex && self.ciContext && self.convQueue) {
        id<MTLTexture> dstTex = [self reusableTextureForOwner:ownerLayer width:w height:h format:MTLPixelFormatBGRA8Unorm];
        if (dstTex) {
            CIImage *ci = [CIImage imageWithCVPixelBuffer:pixelBuffer];
            CGAffineTransform flip = CGAffineTransformMakeScale(1.0, -1.0);
            flip = CGAffineTransformTranslate(flip, 0.0, -(CGFloat)h);
            ci = [ci imageByApplyingTransform:flip];

            id<MTLCommandBuffer> cb = [self.convQueue commandBuffer];
            [self.ciContext render:ci
                      toMTLTexture:dstTex
                     commandBuffer:cb
                            bounds:CGRectMake(0, 0, (CGFloat)w, (CGFloat)h)
                        colorSpace:self.srgbSpace];
            [cb commit];
            [cb waitUntilCompleted];
            inputTex = dstTex;
        }
    }

    if (inputTex) {
        [self presentInputTexture:inputTex ontoOwnerLayer:ownerLayer backend:backend];
    }

    if (cvTex) {
        CFRelease(cvTex);
    }
}

- (void)renderGLRGBA:(const uint8_t *)rgba width:(int)w height:(int)h ontoOwnerLayer:(CALayer *)ownerLayer {
    if (!rgba || w < 16 || h < 16 || !ownerLayer || !self.device || ![L3DEngine shared].isActive) return;

    // CRITICAL COLOR FIX: Official V3DMTKView::setupVideo: uses MTLPixelFormatBGRA8Unorm (80)!
    // Convert glReadPixels (bottom-up RGBA) -> top-down BGRA so S3dapi colors match 100%!
    id<MTLTexture> tex = [self reusableTextureForOwner:ownerLayer width:(NSUInteger)w height:(NSUInteger)h format:MTLPixelFormatBGRA8Unorm];
    if (!tex) return;

    NSUInteger rowBytes = (NSUInteger)w * 4;
    std::vector<uint8_t> bgra((size_t)rowBytes * (size_t)h);
    for (int y = 0; y < h; y++) {
        const uint8_t *srcRow = rgba + (size_t)(h - 1 - y) * rowBytes;
        uint8_t *dstRow = bgra.data() + (size_t)y * rowBytes;
        for (int x = 0; x < w; x++) {
            size_t o = (size_t)x * 4;
            dstRow[o + 0] = srcRow[o + 2]; // B
            dstRow[o + 1] = srcRow[o + 1]; // G
            dstRow[o + 2] = srcRow[o + 0]; // R
            dstRow[o + 3] = 255;           // A
        }
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h)
           mipmapLevel:0
             withBytes:bgra.data()
           bytesPerRow:rowBytes];

    if ([NSThread isMainThread]) {
        [self presentInputTexture:tex ontoOwnerLayer:ownerLayer backend:@"OpenGL"];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self presentInputTexture:tex ontoOwnerLayer:ownerLayer backend:@"OpenGL"];
        });
    }
}

- (void)refreshActiveState {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL active = [L3DEngine shared].isActive;
        if (active) {
            [self scanAllWindowsForVideoLayers];
            if (!self.displayLink) {
                self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayLink:)];
                [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
            }
            self.displayLink.paused = NO;
        } else {
            self.displayLink.paused = YES;
            for (CALayer *owner in self.allOverlayOwners.allObjects) {
                CAMetalLayer *overlay = [self overlayLayerForOwner:owner createIfNeeded:NO];
                overlay.hidden = YES;
            }
        }
    });
}

- (void)onDisplayLink:(CADisplayLink *)link {
    if (![L3DEngine shared].isActive) return;

    CFTimeInterval nextVSync = link.timestamp + link.duration;
    for (AVPlayerLayer *pl in self.playerLayers.allObjects) {
        if (pl.hidden || !pl.superlayer || pl.bounds.size.width < 80 || pl.bounds.size.height < 80) {
            CAMetalLayer *ov = [self overlayLayerForOwner:pl createIfNeeded:NO];
            ov.hidden = YES;
            continue;
        }
        AVPlayer *player = pl.player;
        if (!player || !player.currentItem) continue;

        AVPlayerItemVideoOutput *output = [self attachOutputIfNeededForPlayer:player];
        if (!output) continue;

        CMTime itemTime = [output itemTimeForHostTime:nextVSync];
        if (![output hasNewPixelBufferForItemTime:itemTime]) {
            continue;
        }

        CVPixelBufferRef pixelBuffer = [output copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
        if (!pixelBuffer) continue;
        [self renderPixelBuffer:pixelBuffer ontoOwnerLayer:pl backend:@"AVPlayer"];
        CVPixelBufferRelease(pixelBuffer);
    }
}

@end

// MARK: - 1. AVPlayerLayer & AVPlayer Hooks

static IMP orig_setPlayer = NULL;
static void swizzled_setPlayer(AVPlayerLayer *self, SEL _cmd, AVPlayer *player) {
    ((void (*)(id, SEL, AVPlayer *))orig_setPlayer)(self, _cmd, player);
    if (player) {
        [[L3DVideoHookManager shared] registerPlayerLayer:self];
    }
}

static IMP orig_layoutSublayers = NULL;
static void swizzled_layoutSublayers(AVPlayerLayer *self, SEL _cmd) {
    ((void (*)(id, SEL))orig_layoutSublayers)(self, _cmd);
    if ([L3DEngine shared].isActive) {
        [[L3DVideoHookManager shared] syncOverlayFrameForLayer:self];
    }
}

static IMP orig_replaceCurrentItem = NULL;
static void swizzled_replaceCurrentItem(AVPlayer *self, SEL _cmd, AVPlayerItem *item) {
    ((void (*)(id, SEL, AVPlayerItem *))orig_replaceCurrentItem)(self, _cmd, item);
    if (item && [L3DEngine shared].isActive) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[L3DVideoHookManager shared] attachOutputIfNeededForPlayer:self];
        });
    }
}

// MARK: - 2. AVSampleBufferDisplayLayer Hook (LiLite / KSPlayer / mpv / VideoToolbox players!)

static IMP orig_enqueueSampleBuffer = NULL;
static void swizzled_enqueueSampleBuffer(AVSampleBufferDisplayLayer *self, SEL _cmd, CMSampleBufferRef sampleBuffer) {
    ((void (*)(id, SEL, CMSampleBufferRef))orig_enqueueSampleBuffer)(self, _cmd, sampleBuffer);
    if (!sampleBuffer || ![L3DEngine shared].isActive) return;

    CVImageBufferRef imgBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (imgBuf && CFGetTypeID(imgBuf) == CVPixelBufferGetTypeID()) {
        if ([objc_getAssociatedObject(self, kL3DBusyFlagKey) boolValue]) {
            return; // drop frame instead of backing up or deadlocking
        }
        objc_setAssociatedObject(self, kL3DBusyFlagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CVPixelBufferRef pb = (CVPixelBufferRef)imgBuf;
        CVPixelBufferRetain(pb);
        dispatch_async(dispatch_get_main_queue(), ^{
            [[L3DVideoHookManager shared] renderPixelBuffer:pb
                                             ontoOwnerLayer:self
                                                    backend:@"SampleBuffer"];
            CVPixelBufferRelease(pb);
            objc_setAssociatedObject(self, kL3DBusyFlagKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        });
    }
}

static IMP orig_sbdlLayoutSublayers = NULL;
static void swizzled_sbdlLayoutSublayers(AVSampleBufferDisplayLayer *self, SEL _cmd) {
    ((void (*)(id, SEL))orig_sbdlLayoutSublayers)(self, _cmd);
    if ([L3DEngine shared].isActive) {
        [[L3DVideoHookManager shared] syncOverlayFrameForLayer:self];
    }
}

// MARK: - 2b. AVSampleBufferVideoRenderer Hook (iOS 17+ / LiLite / SwiftUI VideoToolbox!)

static IMP orig_sampleBufferRenderer = NULL;
static id swizzled_sampleBufferRenderer(AVSampleBufferDisplayLayer *self, SEL _cmd) {
    id renderer = ((id (*)(id, SEL))orig_sampleBufferRenderer)(self, _cmd);
    if (renderer) {
        objc_setAssociatedObject(renderer, kL3DRendererOwnerLayerKey, self, OBJC_ASSOCIATION_ASSIGN);
    }
    return renderer;
}

static IMP orig_rendererEnqueueSampleBuffer = NULL;
static void swizzled_rendererEnqueueSampleBuffer(id self, SEL _cmd, CMSampleBufferRef sampleBuffer) {
    ((void (*)(id, SEL, CMSampleBufferRef))orig_rendererEnqueueSampleBuffer)(self, _cmd, sampleBuffer);
    if (!sampleBuffer || ![L3DEngine shared].isActive) return;

    CVImageBufferRef imgBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!imgBuf || CFGetTypeID(imgBuf) != CVPixelBufferGetTypeID()) return;

    AVSampleBufferDisplayLayer *ownerLayer = objc_getAssociatedObject(self, kL3DRendererOwnerLayerKey);
    if (!ownerLayer) {
        static int missingOwnerLogs = 0;
        if (missingOwnerLogs++ < 3) {
            L3DDiagLog(@"SampleBufferVideoRenderer enqueue called without ownerLayer; scanning windows...");
        }
        [[L3DVideoHookManager shared] scanAllWindowsForVideoLayers];
        return;
    }

    if ([objc_getAssociatedObject(ownerLayer, kL3DBusyFlagKey) boolValue]) {
        return;
    }
    objc_setAssociatedObject(ownerLayer, kL3DBusyFlagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CVPixelBufferRef pb = (CVPixelBufferRef)imgBuf;
    CVPixelBufferRetain(pb);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[L3DVideoHookManager shared] renderPixelBuffer:pb
                                         ontoOwnerLayer:ownerLayer
                                                backend:@"SampleBufferRenderer"];
        CVPixelBufferRelease(pb);
        objc_setAssociatedObject(ownerLayer, kL3DBusyFlagKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    });
}

// MARK: - 3. OpenGL ES (CAEAGLLayer / EAGLContext) Hook (LiLite libmpv / IJKPlayer / 皮皮喵 / GL games!)

static IMP orig_renderbufferStorage = NULL;
static BOOL swizzled_renderbufferStorage(EAGLContext *self, SEL _cmd, NSUInteger target, id<EAGLDrawable> drawable) {
    BOOL ok = ((BOOL (*)(id, SEL, NSUInteger, id<EAGLDrawable>))orig_renderbufferStorage)(self, _cmd, target, drawable);
    if (ok && [(id)drawable isKindOfClass:[CAEAGLLayer class]]) {
        CAEAGLLayer *glLayer = (CAEAGLLayer *)drawable;
        objc_setAssociatedObject(self, kL3DEAGLLayerKey, glLayer, OBJC_ASSOCIATION_ASSIGN);
        gLastActiveEAGLLayer = glLayer;
        static int storageLogs = 0;
        if (storageLogs++ < 5) {
            L3DDiagLog(@"EAGL renderbufferStorage bound CAEAGLLayer(%.0fx%.0f) ctx=%p",
                       glLayer.bounds.size.width, glLayer.bounds.size.height, (__bridge void *)self);
        }
    }
    return ok;
}

static IMP orig_eaglLayoutSublayers = NULL;
static void swizzled_eaglLayoutSublayers(CAEAGLLayer *self, SEL _cmd) {
    ((void (*)(id, SEL))orig_eaglLayoutSublayers)(self, _cmd);
    if ([L3DEngine shared].isActive) {
        [[L3DVideoHookManager shared] syncOverlayFrameForLayer:self];
    }
}

static void L3DCaptureCurrentRenderbuffer(EAGLContext *ctx) {
    if (![L3DEngine shared].isActive) return;

    CAEAGLLayer *glLayer = objc_getAssociatedObject(ctx, kL3DEAGLLayerKey);
    if (!glLayer) {
        glLayer = gLastActiveEAGLLayer;
    }
    if (!glLayer) {
        static int noLayerLogs = 0;
        if (noLayerLogs++ < 3) {
            L3DDiagLog(@"EAGL presentRenderbuffer: no CAEAGLLayer yet (ctx=%p)", (__bridge void *)ctx);
        }
        return;
    }

    GLint w = 0, h = 0, rbId = 0, prevFBO = 0;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &rbId);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &w);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &h);

    static int presLogs = 0;
    if (presLogs++ < 5) {
        L3DDiagLog(@"EAGL presentRenderbuffer: rb=%d size=%dx%d layer=(%.0fx%.0f) ctx=%p",
                   rbId, w, h, glLayer.bounds.size.width, glLayer.bounds.size.height, (__bridge void *)ctx);
    }

    if (rbId == 0 || w < 120 || h < 120 || w > 4096 || h > 4096) {
        return;
    }

    // Bind a dedicated readback FBO attached to the exact presented color renderbuffer
    // so glReadPixels ALWAYS reads the real displayed video frame without touching mpv's FBO!
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &prevFBO);
    NSNumber *fboNum = objc_getAssociatedObject(ctx, kL3DReadFBOKey);
    GLuint readFBO = fboNum ? (GLuint)fboNum.unsignedIntValue : 0;
    if (readFBO == 0) {
        glGenFramebuffers(1, &readFBO);
        objc_setAssociatedObject(ctx, kL3DReadFBOKey, @(readFBO), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    glBindFramebuffer(GL_FRAMEBUFFER, readFBO);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, (GLuint)rbId);

    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
        static std::vector<uint8_t> glBuf;
        glBuf.resize((size_t)w * (size_t)h * 4);
        glPixelStorei(GL_PACK_ALIGNMENT, 4);
        glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, glBuf.data());
        [[L3DVideoHookManager shared] renderGLRGBA:glBuf.data() width:w height:h ontoOwnerLayer:glLayer];
    } else if (presLogs <= 6) {
        L3DDiagLog(@"EAGL readFBO incomplete status=0x%x", glCheckFramebufferStatus(GL_FRAMEBUFFER));
    }

    glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)prevFBO);
}

static IMP orig_presentRenderbuffer = NULL;
static BOOL swizzled_presentRenderbuffer(EAGLContext *self, SEL _cmd, NSUInteger target) {
    L3DCaptureCurrentRenderbuffer(self);
    return ((BOOL (*)(id, SEL, NSUInteger))orig_presentRenderbuffer)(self, _cmd, target);
}

static IMP orig_presentRenderbufferAtTime = NULL;
static BOOL swizzled_presentRenderbufferAtTime(EAGLContext *self, SEL _cmd, NSUInteger target, CFTimeInterval time) {
    L3DCaptureCurrentRenderbuffer(self);
    return ((BOOL (*)(id, SEL, NSUInteger, CFTimeInterval))orig_presentRenderbufferAtTime)(self, _cmd, target, time);
}

static IMP orig_presentRenderbufferAfterMin = NULL;
static BOOL swizzled_presentRenderbufferAfterMin(EAGLContext *self, SEL _cmd, NSUInteger target, CFTimeInterval dur) {
    L3DCaptureCurrentRenderbuffer(self);
    return ((BOOL (*)(id, SEL, NSUInteger, CFTimeInterval))orig_presentRenderbufferAfterMin)(self, _cmd, target, dur);
}

void L3DInstallVideoHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // CRITICAL: Instantiate manager immediately so L3DEngineStateDidChangeNotification is observed!
        [L3DVideoHookManager shared];

        // 1. AVPlayerLayer & AVPlayer
        Class plCls = [AVPlayerLayer class];
        Method m1 = class_getInstanceMethod(plCls, @selector(setPlayer:));
        if (m1) orig_setPlayer = method_setImplementation(m1, (IMP)swizzled_setPlayer);
        Method m2 = class_getInstanceMethod(plCls, @selector(layoutSublayers));
        if (m2) orig_layoutSublayers = method_setImplementation(m2, (IMP)swizzled_layoutSublayers);

        Class pCls = [AVPlayer class];
        Method m3 = class_getInstanceMethod(pCls, @selector(replaceCurrentItemWithPlayerItem:));
        if (m3) orig_replaceCurrentItem = method_setImplementation(m3, (IMP)swizzled_replaceCurrentItem);

        // 2. AVSampleBufferDisplayLayer + iOS 17+ AVSampleBufferVideoRenderer
        Class sbdlCls = [AVSampleBufferDisplayLayer class];
        Method m4 = class_getInstanceMethod(sbdlCls, @selector(enqueueSampleBuffer:));
        if (m4) orig_enqueueSampleBuffer = method_setImplementation(m4, (IMP)swizzled_enqueueSampleBuffer);
        Method m5 = class_getInstanceMethod(sbdlCls, @selector(layoutSublayers));
        if (m5) orig_sbdlLayoutSublayers = method_setImplementation(m5, (IMP)swizzled_sbdlLayoutSublayers);
        Method m5b = class_getInstanceMethod(sbdlCls, NSSelectorFromString(@"sampleBufferRenderer"));
        if (m5b) orig_sampleBufferRenderer = method_setImplementation(m5b, (IMP)swizzled_sampleBufferRenderer);

        Class sbvrCls = NSClassFromString(@"AVSampleBufferVideoRenderer");
        if (sbvrCls) {
            Method m5c = class_getInstanceMethod(sbvrCls, @selector(enqueueSampleBuffer:));
            if (m5c) orig_rendererEnqueueSampleBuffer = method_setImplementation(m5c, (IMP)swizzled_rendererEnqueueSampleBuffer);
        }

        // 3. EAGLContext + CAEAGLLayer (OpenGL ES — LiLite libmpv / IJKPlayer / 皮皮喵)
        Class eaglCls = [EAGLContext class];
        Method m6 = class_getInstanceMethod(eaglCls, @selector(renderbufferStorage:fromDrawable:));
        if (m6) orig_renderbufferStorage = method_setImplementation(m6, (IMP)swizzled_renderbufferStorage);
        Method m7 = class_getInstanceMethod(eaglCls, @selector(presentRenderbuffer:));
        if (m7) orig_presentRenderbuffer = method_setImplementation(m7, (IMP)swizzled_presentRenderbuffer);
        Method m7b = class_getInstanceMethod(eaglCls, @selector(presentRenderbuffer:atTime:));
        if (m7b) orig_presentRenderbufferAtTime = method_setImplementation(m7b, (IMP)swizzled_presentRenderbufferAtTime);
        Method m7c = class_getInstanceMethod(eaglCls, @selector(presentRenderbuffer:afterMinimumDuration:));
        if (m7c) orig_presentRenderbufferAfterMin = method_setImplementation(m7c, (IMP)swizzled_presentRenderbufferAfterMin);

        Class glLayerCls = [CAEAGLLayer class];
        Method m8 = class_getInstanceMethod(glLayerCls, @selector(layoutSublayers));
        if (m8) orig_eaglLayoutSublayers = method_setImplementation(m8, (IMP)swizzled_eaglLayoutSublayers);

        L3DDiagLog(@"Installed Video hooks (AVPlayerLayer + AVSampleBufferDisplayLayer + AVSampleBufferVideoRenderer=%d + OpenGL ES)",
                   (int)(sbvrCls != nil));
    });
}
