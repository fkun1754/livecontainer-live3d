#import "L3DVideoHook.h"
#import "L3DDepthEngine.h"
#import "L3DEngine.h"
#import "L3DMetalHook.h"
#import "L3DPathAndHooks.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/CGImageProperties.h>
#import <Metal/Metal.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/EAGLDrawable.h>
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES2/glext.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <atomic>
#import <cmath>
#import <cstring>
#import <mutex>
#import <objc/runtime.h>
#import <os/lock.h>
#import <vector>

static const void *kL3DVideoOverlayKey = &kL3DVideoOverlayKey;
static const void *kL3DVideoOutputKey = &kL3DVideoOutputKey;
static const void *kL3DEAGLLayerKey = &kL3DEAGLLayerKey;
static const void *kL3DConvTextureKey = &kL3DConvTextureKey;
static const void *kL3DBusyFlagKey = &kL3DBusyFlagKey;
static const void *kL3DRendererOwnerLayerKey = &kL3DRendererOwnerLayerKey;
static const void *kL3DReadFBOKey = &kL3DReadFBOKey;
static const void *kL3DDownFBOKey = &kL3DDownFBOKey;
static const void *kL3DDownRBKey = &kL3DDownRBKey;
static const void *kL3DDownSizeKey = &kL3DDownSizeKey;
static const void *kL3DGLInteropRingKey = &kL3DGLInteropRingKey;
static const void *kL3DGeometryCacheKey = &kL3DGeometryCacheKey;
static const void *kL3DKeepAwakeTagKey = &kL3DKeepAwakeTagKey;
static const void *kL3DItemOrientationKey = &kL3DItemOrientationKey;
static const void *kL3DLayerIDRStateKey = &kL3DLayerIDRStateKey;

void L3DMarkOwnKeepAwakeLayer(id layerOrPlayer) {
    if (!layerOrPlayer) return;
    objc_setAssociatedObject(layerOrPlayer, kL3DKeepAwakeTagKey, @YES, OBJC_ASSOCIATION_RETAIN);
}

BOOL L3DIsOwnKeepAwakeLayer(id layerOrPlayer) {
    if (!layerOrPlayer) return NO;
    return [objc_getAssociatedObject(layerOrPlayer, kL3DKeepAwakeTagKey) boolValue];
}

// Monotonic generation-token gate prevents timeout-recovery resets from racing with late completions.
struct L3DInFlightGate {
    std::atomic<uint64_t> activeToken{0};
    std::atomic<uint64_t> nextSeq{1};
    std::atomic<double> startTime{0.0};

    uint64_t tryAcquire(double now, double timeoutSec) {
        uint64_t cur = activeToken.load(std::memory_order_acquire);
        if (cur != 0) {
            if ((now - startTime.load(std::memory_order_relaxed)) <= timeoutSec) {
                return 0;
            }
            uint64_t tok = nextSeq.fetch_add(1, std::memory_order_relaxed);
            if (tok == 0) tok = nextSeq.fetch_add(1, std::memory_order_relaxed);
            if (!activeToken.compare_exchange_strong(cur, tok, std::memory_order_acq_rel)) {
                return 0;
            }
            startTime.store(now, std::memory_order_relaxed);
            return tok;
        }
        uint64_t tok = nextSeq.fetch_add(1, std::memory_order_relaxed);
        if (tok == 0) tok = nextSeq.fetch_add(1, std::memory_order_relaxed);
        uint64_t expected = 0;
        if (!activeToken.compare_exchange_strong(expected, tok, std::memory_order_acq_rel)) {
            return 0;
        }
        startTime.store(now, std::memory_order_relaxed);
        return tok;
    }

    void release(uint64_t tok) {
        if (tok == 0) return;
        uint64_t expected = tok;
        activeToken.compare_exchange_strong(expected, 0, std::memory_order_acq_rel);
    }
};

static L3DInFlightGate gGLInFlightGate;
static std::atomic<double> gLastGLCaptureTime{0.0};
static std::atomic<int> gGLBgRaSupport{0}; // 0=untested, 1=BGRA supported, -1=RGBA fallback

// Thread-safe fallback glReadPixels staging buffers (freed when 3D turns OFF)
static std::mutex gGLReadbackMutex;
static std::vector<uint8_t> gGLRawBuf;
static std::vector<uint8_t> gGLFlipBuf;

static void L3DClearGLReadbackBuffersIfInactive(void) {
    if ([L3DEngine shared].isActive) return;
    std::lock_guard<std::mutex> lock(gGLReadbackMutex);
    if ([L3DEngine shared].isActive) return;
    std::vector<uint8_t>().swap(gGLRawBuf);
    std::vector<uint8_t>().swap(gGLFlipBuf);
}

// Moonlight / AVSampleBufferDisplayLayer hardware VideoToolbox gate
static L3DInFlightGate gVTRenderGate;
static std::atomic<double> gLastVTRenderSubmitTime{0.0};

@interface L3DWeakBox : NSObject
@property (atomic, weak, nullable) id value;
+ (instancetype)boxWithValue:(nullable id)value;
@end

@implementation L3DWeakBox
+ (instancetype)boxWithValue:(nullable id)value {
    L3DWeakBox *b = [[L3DWeakBox alloc] init];
    b.value = value;
    return b;
}
@end

// Thread-safe per-layer busy flag for AVPlayer / Path A SampleBuffer rendering
@interface L3DAtomicBusyFlag : NSObject {
@public
    std::atomic<bool> busy;
}
@end

@implementation L3DAtomicBusyFlag
- (instancetype)init {
    self = [super init];
    if (self) {
        busy.store(false, std::memory_order_relaxed);
    }
    return self;
}
@end

// Per-AVSampleBufferDisplayLayer IDR state (ONLY bound to Path B compressed VT layers)
@interface L3DLayerIDRState : NSObject {
@public
    std::atomic<bool> pendingIDR;
    std::atomic<double> lastRequestTime;
}
@end

@implementation L3DLayerIDRState
- (instancetype)init {
    self = [super init];
    if (self) {
        pendingIDR.store(false, std::memory_order_relaxed);
        lastRequestTime.store(0.0, std::memory_order_relaxed);
    }
    return self;
}
@end

static CGImagePropertyOrientation L3DOrientationFromPreferredTransform(CGAffineTransform t) {
    // Quantize transformed basis vectors (a, b) and (c, d) in top-left (Y-down) buffer space
    int ia = 0, ib = 0, ic = 0, id_ = 0;
    if (fabs(t.a) >= fabs(t.b)) {
        if (fabs(t.a) > 1e-4) ia = (t.a > 0.0) ? 1 : -1;
    } else {
        if (fabs(t.b) > 1e-4) ib = (t.b > 0.0) ? 1 : -1;
    }
    if (fabs(t.c) >= fabs(t.d)) {
        if (fabs(t.c) > 1e-4) ic = (t.c > 0.0) ? 1 : -1;
    } else {
        if (fabs(t.d) > 1e-4) id_ = (t.d > 0.0) ? 1 : -1;
    }

    if (ia ==  1 && ib ==  0 && ic ==  0 && id_ ==  1) return kCGImagePropertyOrientationUp;            // 0°
    if (ia == -1 && ib ==  0 && ic ==  0 && id_ ==  1) return kCGImagePropertyOrientationUpMirrored;    // 0° + H-mirror
    if (ia == -1 && ib ==  0 && ic ==  0 && id_ == -1) return kCGImagePropertyOrientationDown;          // 180°
    if (ia ==  1 && ib ==  0 && ic ==  0 && id_ == -1) return kCGImagePropertyOrientationDownMirrored;  // 180° + H-mirror
    if (ia ==  0 && ib ==  1 && ic ==  1 && id_ ==  0) return kCGImagePropertyOrientationLeftMirrored;  // Transpose
    if (ia ==  0 && ib ==  1 && ic == -1 && id_ ==  0) return kCGImagePropertyOrientationRight;         // 90° CW
    if (ia ==  0 && ib == -1 && ic == -1 && id_ ==  0) return kCGImagePropertyOrientationRightMirrored; // Anti-transpose
    if (ia ==  0 && ib == -1 && ic ==  1 && id_ ==  0) return kCGImagePropertyOrientationLeft;          // 270° CW (90° CCW)
    return kCGImagePropertyOrientationUp;
}

static BOOL L3DOrientationSwapsDimensions(CGImagePropertyOrientation orient) {
    return (orient == kCGImagePropertyOrientationLeft ||
            orient == kCGImagePropertyOrientationRight ||
            orient == kCGImagePropertyOrientationLeftMirrored ||
            orient == kCGImagePropertyOrientationRightMirrored);
}

static BOOL L3DComputeLayerOnScreenInfo(CALayer *lay,
                                        CGRect * _Nullable outRectInWin,
                                        CGFloat * _Nullable outVisibleArea,
                                        CALayer * _Nullable * _Nullable outRootLayer) {
    if (!lay || lay.bounds.size.width < 80 || lay.bounds.size.height < 80) return NO;
    CALayer *cur = lay;
    UIWindow *win = nil;
    CALayer *winLayer = nil;
    while (cur) {
        if (cur.hidden || cur.opacity <= 0.01f) return NO;
        // On iOS 16+/27, UIWindow.layer has a private superlayer (_UIContextLayer) whose delegate is nil.
        // Capture UIWindow during the walk instead of assuming the topmost CALayer is UIWindow.layer.
        if (!win && [cur.delegate isKindOfClass:[UIWindow class]]) {
            win = (UIWindow *)cur.delegate;
            winLayer = cur;
        }
        cur = cur.superlayer;
    }
    // Require an attached UIWindow so detached/recycled off-screen layers always return NO.
    if (!win || !winLayer) return NO;
    if (win.hidden || win.alpha <= 0.01f) return NO;
    if (winLayer.bounds.size.width < 1.0 || winLayer.bounds.size.height < 1.0) return NO;

    CGRect rectInWin = [lay convertRect:lay.bounds toLayer:winLayer];
    CGRect visRect = CGRectIntersection(rectInWin, winLayer.bounds);
    if (CGRectIsNull(visRect) || CGRectIsEmpty(visRect)) return NO;

    // Intersect visRect with every clipping ancestor up to winLayer.
    if (lay != winLayer) {
        CALayer *anc = lay.superlayer;
        while (anc && anc != winLayer) {
            if (anc.masksToBounds) {
                CGRect ancRectInWin = [anc convertRect:anc.bounds toLayer:winLayer];
                visRect = CGRectIntersection(visRect, ancRectInWin);
                if (CGRectIsNull(visRect) || CGRectIsEmpty(visRect)) return NO;
            }
            anc = anc.superlayer;
        }
    }

    CGFloat visArea = visRect.size.width * visRect.size.height;
    CGFloat fullArea = MAX(1.0, rectInWin.size.width * rectInWin.size.height);
    if (outRectInWin) *outRectInWin = rectInWin;
    if (outVisibleArea) *outVisibleArea = visArea;
    if (outRootLayer) *outRootLayer = winLayer;

    return (visRect.size.width >= 60.0 &&
            visRect.size.height >= 60.0 &&
            visArea >= 6400.0 &&
            (visArea / fullArea) >= 0.30);
}

@interface L3DVideoTexRing : NSObject
@property (nonatomic, strong) NSMutableArray<id<MTLTexture>> *textures;
@property (nonatomic, assign) NSUInteger width;
@property (nonatomic, assign) NSUInteger height;
@property (nonatomic, assign) MTLPixelFormat pixelFormat;
@property (nonatomic, assign) NSUInteger nextIndex;
@end

@implementation L3DVideoTexRing
@end

// Zero-Copy OpenGL ES 3 <-> Metal IOSurface Interop Ring (3-slot triple buffer)
// Replaces synchronous glReadPixels + CPU Y-flip + CPU BGRA swap + CPU replaceRegion with
// a single <0.1ms GPU glBlitFramebuffer straight into a Metal-readable IOSurface!
@interface L3DGLInteropSlot : NSObject
@property (nonatomic, assign) CVPixelBufferRef pixelBuffer;
@property (nonatomic, assign) CVOpenGLESTextureRef glTexRef;
@property (nonatomic, assign) CVMetalTextureRef mtlTexRef;
@property (nonatomic, strong, nullable) id<MTLTexture> metalTexture;
@property (nonatomic, assign) GLuint fbo;
@property (nonatomic, assign) GLuint glTexName;
@end

@implementation L3DGLInteropSlot
- (void)dealloc {
    if (_mtlTexRef) { CFRelease(_mtlTexRef); _mtlTexRef = NULL; }
    if (_glTexRef) { CFRelease(_glTexRef); _glTexRef = NULL; }
    if (_pixelBuffer) { CVPixelBufferRelease(_pixelBuffer); _pixelBuffer = NULL; }
}
@end

@interface L3DGLInteropRing : NSObject
@property (nonatomic, assign) CVOpenGLESTextureCacheRef glCache;
@property (nonatomic, assign) CVMetalTextureCacheRef mtlCache;
@property (nonatomic, strong) NSMutableArray<L3DGLInteropSlot *> *slots;
@property (nonatomic, assign) GLint width;
@property (nonatomic, assign) GLint height;
@property (nonatomic, assign) NSUInteger nextIndex;
@property (nonatomic, assign) BOOL disabled;
@property (nonatomic, assign) BOOL verifiedZeroCopy;
@end

@implementation L3DGLInteropRing
- (void)deleteFBOsOnCurrentContext {
    for (L3DGLInteropSlot *s in self.slots) {
        if (s.fbo != 0) {
            GLuint f = s.fbo;
            glDeleteFramebuffers(1, &f);
            s.fbo = 0;
        }
    }
    [self.slots removeAllObjects];
    self.verifiedZeroCopy = NO;
    if (self.glCache) CVOpenGLESTextureCacheFlush(self.glCache, 0);
    if (self.mtlCache) CVMetalTextureCacheFlush(self.mtlCache, 0);
}
- (void)dealloc {
    if (_glCache) { CFRelease(_glCache); _glCache = NULL; }
    if (_mtlCache) { CFRelease(_mtlCache); _mtlCache = NULL; }
}
@end

struct L3DOverlayGeomSnapshot {
    CGRect ownerBounds = CGRectZero;
    CGRect rectInWindow = CGRectZero;
    CGRect rectPx = CGRectZero;
    CGRect lastOverlayFrame = CGRectZero;
    CGRect lastVideoRect = CGRectZero;
    CGSize targetDrawableSize = CGSizeZero;
    CGFloat onScreenArea = 0.0;
    CGFloat contentsScale = 0.0;
    L3DSourceFormat lastSourceFormat = L3DSourceFormat2D;
    L3DScaleMode lastScaleMode = L3DScaleModeStandard;
    L3DFullWidthZoomMode lastFullWidthZoomMode = L3DFullWidthZoomOff;
    CGFloat ownerAngle = 0.0;
    BOOL isOwnerRotated90 = NO;
    BOOL isLandscape = NO;
    BOOL isVisible = NO;
    BOOL isOnScreen = NO;
    BOOL overlayHidden = YES;
    CFTimeInterval lastSyncTime = 0.0;
    CFTimeInterval lastRenderedTime = 0.0;
    CFTimeInterval lastPresentTime = 0.0;
    CFTimeInterval lastPausedRedrawAttemptTime = 0.0;
    uint64_t pausedRedrawGen = 0;
    BOOL needsPausedRedraw = NO;
    NSUInteger lastInputWidth = 0;
    NSUInteger lastInputHeight = 0;
};

@interface L3DOverlayGeometryCache : NSObject {
    os_unfair_lock _lock;
    L3DOverlayGeomSnapshot _data;
}
- (L3DOverlayGeomSnapshot)snapshot;
- (void)update:(void (^)(L3DOverlayGeomSnapshot *s))block;
@end

@implementation L3DOverlayGeometryCache
- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}
- (L3DOverlayGeomSnapshot)snapshot {
    os_unfair_lock_lock(&_lock);
    L3DOverlayGeomSnapshot copy = _data;
    os_unfair_lock_unlock(&_lock);
    return copy;
}
- (void)update:(void (^)(L3DOverlayGeomSnapshot *s))block {
    if (!block) return;
    os_unfair_lock_lock(&_lock);
    block(&_data);
    os_unfair_lock_unlock(&_lock);
}
@end

@interface L3DVideoHookManager : NSObject {
    std::atomic<double> _atomicNativeScale;
    std::atomic<bool> _maintScheduled;
}
@property (nonatomic, strong) NSHashTable<AVPlayerLayer *> *playerLayers;
@property (nonatomic, strong) NSHashTable<AVPlayerItem *> *attachedPlayerItems;
@property (nonatomic, strong) NSHashTable<CALayer *> *allOverlayOwners;
@property (nonatomic, strong) NSHashTable<CAEAGLLayer *> *trackedEAGLLayers;
@property (nonatomic, strong) NSHashTable<CALayer *> *pendingLayoutSyncLayers;
@property (nonatomic, weak, nullable) CAEAGLLayer *primaryGLLayer;
@property (nonatomic, strong, nullable) NSTimer *overlayMaintenanceTimer;
@property (nonatomic, assign) CFTimeInterval lastMaintScanTime;
@property (nonatomic, strong) NSLock *layerTableLock;
@property (nonatomic, strong) NSLock *convTexLock;
@property (nonatomic, strong) dispatch_queue_t renderQueue;
@property (nonatomic, strong) dispatch_queue_t vtDecodeQueue;
@property (nonatomic, strong, nullable) CADisplayLink *displayLink;
@property (nonatomic, strong, nullable) id<MTLDevice> device;
@property (nonatomic, strong, nullable) id<MTLCommandQueue> convQueue;
@property (nonatomic, strong, nullable) CIContext *ciContext;
@property (nonatomic, assign) CVMetalTextureCacheRef textureCache;
@property (nonatomic, assign) CGColorSpaceRef srgbSpace;
@property (nonatomic, assign) CGColorSpaceRef displayP3Space;

// Hardware VideoToolbox session for compressed CMSampleBuffer streams (Moonlight H.264/HEVC/AV1!)
@property (nonatomic, assign) VTDecompressionSessionRef vtSession;
@property (nonatomic, assign) CMFormatDescriptionRef vtFormatDesc;
@property (nonatomic, assign) BOOL vtGotSyncFrame;
@property (nonatomic, assign) int vtDecodeErrors;
@property (atomic, weak, nullable) CALayer *activeCompressedOwnerLayer;
@property (atomic, copy, nullable) NSString *activeCompressedBackend;

+ (instancetype)shared;
- (CGFloat)cachedNativeScale;
- (void)refreshCachedNativeScaleWithWindow:(nullable UIWindow *)win;
- (L3DOverlayGeometryCache *)geometryCacheForOwner:(CALayer *)ownerLayer;
- (L3DAtomicBusyFlag *)busyFlagForOwner:(id)owner;
- (void)requestOneShotIDRForLayer:(nullable CALayer *)ownerLayer;
- (void)registerPlayerLayer:(AVPlayerLayer *)layer;
- (void)registerEAGLLayer:(CAEAGLLayer *)layer;
- (void)scheduleMaintenanceForLayer:(nullable CALayer *)layer;
- (nullable CAEAGLLayer *)bestVisibleEAGLLayerMatchingWidth:(int)w height:(int)h preferred:(nullable CAEAGLLayer *)preferred;
- (nullable AVPlayerItemVideoOutput *)attachOutputIfNeededForPlayer:(AVPlayer *)player;
- (CGImagePropertyOrientation)cachedOrientationForPlayerItem:(nullable AVPlayerItem *)item;
- (void)hideOverlayForOwnerLayer:(nullable CALayer *)ownerLayer;
- (void)syncOverlayFrameForLayer:(CALayer *)ownerLayer createIfNeeded:(BOOL)create;
- (void)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer
           ontoOwnerLayer:(CALayer *)ownerLayer
              orientation:(CGImagePropertyOrientation)orientation
                  backend:(NSString *)backend
               completion:(nullable void (^)(void))completion;
- (void)renderPixelBufferOnRenderQueue:(CVPixelBufferRef)pixelBuffer
                               overlay:(CAMetalLayer *)overlay
                                rectPx:(CGRect)rectPx
                    targetDrawableSize:(CGSize)targetDrawableSize
                           isLandscape:(BOOL)isLandscape
                           orientation:(CGImagePropertyOrientation)orientation
                            ownerLayer:(CALayer *)ownerLayer
                               backend:(NSString *)backend;
- (void)enqueueCompressedSampleBuffer:(CMSampleBufferRef)sampleBuffer ontoOwnerLayer:(CALayer *)ownerLayer backend:(NSString *)backend;
- (void)submitGLTexture:(id<MTLTexture>)tex
          keepAliveSlot:(nullable L3DGLInteropSlot *)keepAliveSlot
         ontoOwnerLayer:(CALayer *)ownerLayer
                  token:(uint64_t)token;
- (nullable id<MTLTexture>)reusableTextureForOwner:(CALayer *)owner width:(NSUInteger)w height:(NSUInteger)h format:(MTLPixelFormat)fmt;
- (void)scanAllWindowsForVideoLayers;
- (void)maintainActiveOverlays;
- (void)refreshActiveState;
- (void)hideAllOverlaysNow;
- (void)teardownVTSessionLocked;
@end

static constexpr OSType L3DFourCC(uint8_t a, uint8_t b, uint8_t c, uint8_t d) {
    return ((OSType)a << 24) | ((OSType)b << 16) | ((OSType)c << 8) | (OSType)d;
}

static BOOL L3DIsHDR10BitPixelFormat(OSType pixFmt) {
    return (pixFmt == L3DFourCC('p', '0', '1', '0') ||
            pixFmt == L3DFourCC('x', '4', '2', '0') ||
            pixFmt == L3DFourCC('x', 'f', '2', '0') ||
            pixFmt == L3DFourCC('x', '4', '2', '2') ||
            pixFmt == L3DFourCC('x', 'f', '2', '2') ||
            pixFmt == L3DFourCC('x', '4', '4', '4') ||
            pixFmt == L3DFourCC('x', 'f', '4', '4') ||
            pixFmt == L3DFourCC('L', '1', '0', 'r') ||
            pixFmt == L3DFourCC('l', '1', '0', 'r') ||
            pixFmt == L3DFourCC('R', 'G', 'h', 'A'));
}

static BOOL L3DIsSyncSampleBuffer(CMSampleBufferRef sb) {
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (!attachments || CFArrayGetCount(attachments) == 0) return YES;
    CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    if (!dict) return YES;
    CFBooleanRef notSync = (CFBooleanRef)CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync);
    return (notSync == NULL || !CFBooleanGetValue(notSync));
}

static void L3DVTDecompressionOutputCallback(void *decompressionOutputRefCon,
                                             void *sourceFrameRefCon,
                                             OSStatus status,
                                             VTDecodeInfoFlags infoFlags,
                                             CVImageBufferRef imageBuffer,
                                             CMTime presentationTimeStamp,
                                             CMTime presentationDuration) {
    (void)sourceFrameRefCon;
    (void)infoFlags;
    (void)presentationTimeStamp;
    (void)presentationDuration;

    L3DVideoHookManager *mgr = (__bridge L3DVideoHookManager *)decompressionOutputRefCon;
    CALayer *ownerLayer = mgr.activeCompressedOwnerLayer;
    if (!mgr || status != noErr || !imageBuffer || ![L3DEngine shared].isActive) {
        if (status != noErr && mgr && [L3DEngine shared].isActive) {
            mgr.vtDecodeErrors += 1;
            if (!mgr.vtGotSyncFrame || mgr.vtDecodeErrors >= 30) {
                mgr.vtDecodeErrors = 0;
                [mgr requestOneShotIDRForLayer:ownerLayer];
            }
        }
        return;
    }

    mgr.vtGotSyncFrame = YES;
    mgr.vtDecodeErrors = 0;

    if (!ownerLayer) return;
    NSString *backend = mgr.activeCompressedBackend ?: @"SampleBuffer";

    double nowT = CACurrentMediaTime();
    // Lock cleanly to 30 Hz ONLY in AI 2D->3D mode (1/33s avoids 60Hz VSync beat-skipping to 20fps!)
    if ([L3DEngine shared].sourceFormat == L3DSourceFormat2D) {
        double prevSub = gLastVTRenderSubmitTime.load(std::memory_order_relaxed);
        if ((nowT - prevSub) < (1.0 / 33.0)) {
            return;
        }
    }

    // Never block vtDecodeQueue: drop ONLY the 3D render if previous frame is still rendering.
    uint64_t token = gVTRenderGate.tryAcquire(nowT, 0.6);
    if (token == 0) {
        return;
    }
    gLastVTRenderSubmitTime.store(nowT, std::memory_order_relaxed);

    CVPixelBufferRef pb = (CVPixelBufferRef)imageBuffer;
    CVPixelBufferRetain(pb);

    CAMetalLayer *overlay = objc_getAssociatedObject(ownerLayer, kL3DVideoOverlayKey);
    L3DOverlayGeometryCache *cache = [mgr geometryCacheForOwner:ownerLayer];
    L3DOverlayGeomSnapshot snap = [cache snapshot];
    CFTimeInterval now = CACurrentMediaTime();

    if (!overlay || snap.overlayHidden || !snap.isVisible || !snap.isOnScreen || (now - snap.lastSyncTime) > 0.35) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![L3DEngine shared].isActive) {
                CVPixelBufferRelease(pb);
                gVTRenderGate.release(token);
                return;
            }
            [mgr syncOverlayFrameForLayer:ownerLayer createIfNeeded:YES];
            CAMetalLayer *ov = objc_getAssociatedObject(ownerLayer, kL3DVideoOverlayKey);
            L3DOverlayGeomSnapshot s = [[mgr geometryCacheForOwner:ownerLayer] snapshot];
            if (!ov || s.overlayHidden || !s.isVisible || !s.isOnScreen || ![L3DEngine shared].isActive) {
                CVPixelBufferRelease(pb);
                gVTRenderGate.release(token);
                return;
            }
            CGRect rPx = s.rectPx;
            CGSize drawSz = s.targetDrawableSize;
            BOOL isLand = s.isLandscape;
            dispatch_async(mgr.renderQueue, ^{
                @autoreleasepool {
                    [mgr renderPixelBufferOnRenderQueue:pb
                                                overlay:ov
                                                 rectPx:rPx
                                     targetDrawableSize:drawSz
                                            isLandscape:isLand
                                            orientation:kCGImagePropertyOrientationUp
                                             ownerLayer:ownerLayer
                                                backend:backend];
                }
                CVPixelBufferRelease(pb);
                gVTRenderGate.release(token);
            });
        });
        return;
    }

    CGRect rPx = snap.rectPx;
    CGSize drawSz = snap.targetDrawableSize;
    BOOL isLand = snap.isLandscape;
    dispatch_async(mgr.renderQueue, ^{
        @autoreleasepool {
            [mgr renderPixelBufferOnRenderQueue:pb
                                        overlay:overlay
                                         rectPx:rPx
                             targetDrawableSize:drawSz
                                    isLandscape:isLand
                                    orientation:kCGImagePropertyOrientationUp
                                     ownerLayer:ownerLayer
                                        backend:backend];
        }
        CVPixelBufferRelease(pb);
        gVTRenderGate.release(token);
    });
}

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
        _atomicNativeScale.store(3.0, std::memory_order_relaxed);
        _maintScheduled.store(false, std::memory_order_relaxed);
        _playerLayers = [NSHashTable weakObjectsHashTable];
        _attachedPlayerItems = [NSHashTable weakObjectsHashTable];
        _allOverlayOwners = [NSHashTable weakObjectsHashTable];
        _trackedEAGLLayers = [NSHashTable weakObjectsHashTable];
        _pendingLayoutSyncLayers = [NSHashTable weakObjectsHashTable];
        _layerTableLock = [[NSLock alloc] init];
        _convTexLock = [[NSLock alloc] init];
        dispatch_queue_attr_t renderAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        _renderQueue = dispatch_queue_create("com.live3d.metal.render", renderAttr);
        dispatch_queue_attr_t vtAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _vtDecodeQueue = dispatch_queue_create("com.live3d.vt.decode", vtAttr);
        _device = MTLCreateSystemDefaultDevice();
        _srgbSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!_srgbSpace) {
            _srgbSpace = CGColorSpaceCreateDeviceRGB();
        }
        _displayP3Space = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
        if (!_displayP3Space && _srgbSpace) {
            _displayP3Space = CGColorSpaceRetain(_srgbSpace);
        }
        if (_device) {
            _convQueue = [_device newCommandQueue];
            // Keep default linear working color space so HDR/P010/BT.2020 tone-maps cleanly into sRGB.
            _ciContext = [CIContext contextWithMTLDevice:_device options:@{
                kCIContextCacheIntermediates: @NO,
            }];
            CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, _device, NULL, &_textureCache);
        }
    }
    return self;
}

- (void)dealloc {
    [self teardownVTSessionLocked];
    if (_textureCache) {
        CFRelease(_textureCache);
        _textureCache = NULL;
    }
    if (_displayP3Space) {
        CGColorSpaceRelease(_displayP3Space);
        _displayP3Space = NULL;
    }
    if (_srgbSpace) {
        CGColorSpaceRelease(_srgbSpace);
        _srgbSpace = NULL;
    }
}

- (CGFloat)cachedNativeScale {
    double sc = _atomicNativeScale.load(std::memory_order_relaxed);
    return (sc >= 1.0) ? (CGFloat)sc : 3.0;
}

- (void)refreshCachedNativeScaleWithWindow:(nullable UIWindow *)win {
    if (![NSThread isMainThread]) return;
    CGFloat sc = 0.0;
    if (win && win.screen && win.screen.nativeScale >= 1.0) {
        sc = win.screen.nativeScale;
    }
    if (sc < 1.0) {
        if (@available(iOS 13.0, *)) {
            for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    UIWindowScene *ws = (UIWindowScene *)s;
                    if (ws.screen && ws.screen.nativeScale >= 1.0) {
                        sc = ws.screen.nativeScale;
                        break;
                    }
                }
            }
        }
    }
    if (sc < 1.0) {
        sc = [UIScreen mainScreen].nativeScale;
    }
    if (sc >= 1.0) {
        _atomicNativeScale.store((double)sc, std::memory_order_relaxed);
    }
}

- (L3DLayerIDRState *)idrStateForLayer:(AVSampleBufferDisplayLayer *)layer {
    L3DLayerIDRState *st = objc_getAssociatedObject(layer, kL3DLayerIDRStateKey);
    if (st) return st;
    [self.layerTableLock lock];
    st = objc_getAssociatedObject(layer, kL3DLayerIDRStateKey);
    if (!st) {
        st = [[L3DLayerIDRState alloc] init];
        objc_setAssociatedObject(layer, kL3DLayerIDRStateKey, st, OBJC_ASSOCIATION_RETAIN);
    }
    [self.layerTableLock unlock];
    return st;
}

- (void)requestOneShotIDRForLayer:(nullable CALayer *)ownerLayer {
    if (![ownerLayer isKindOfClass:[AVSampleBufferDisplayLayer class]]) return;
    L3DLayerIDRState *st = [self idrStateForLayer:(AVSampleBufferDisplayLayer *)ownerLayer];
    double now = CACurrentMediaTime();
    double prev = st->lastRequestTime.load(std::memory_order_relaxed);
    // 3.0s cooldown prevents repeated reinitializeDisplayLayer reset loops in Moonlight
    if ((now - prev) >= 3.0) {
        if (st->lastRequestTime.compare_exchange_strong(prev, now)) {
            st->pendingIDR.store(true, std::memory_order_release);
        }
    }
}

- (void)teardownVTSessionLocked {
    CALayer *prevOwner = self.activeCompressedOwnerLayer;
    if ([prevOwner isKindOfClass:[AVSampleBufferDisplayLayer class]]) {
        L3DLayerIDRState *st = objc_getAssociatedObject(prevOwner, kL3DLayerIDRStateKey);
        if (st) {
            st->pendingIDR.store(false, std::memory_order_release);
        }
    }
    if (_vtSession) {
        VTDecompressionSessionInvalidate(_vtSession);
        CFRelease(_vtSession);
        _vtSession = NULL;
    }
    if (_vtFormatDesc) {
        CFRelease(_vtFormatDesc);
        _vtFormatDesc = NULL;
    }
    _vtGotSyncFrame = NO;
    _vtDecodeErrors = 0;
}

- (BOOL)ensureVTSessionForFormatLocked:(CMFormatDescriptionRef)fmtDesc {
    if (!fmtDesc) return NO;
    if (_vtSession && _vtFormatDesc && CMFormatDescriptionEqual(_vtFormatDesc, fmtDesc)) {
        return YES;
    }
    [self teardownVTSessionLocked];

    NSDictionary *destAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    VTDecompressionOutputCallbackRecord cb;
    cb.decompressionOutputCallback = L3DVTDecompressionOutputCallback;
    cb.decompressionOutputRefCon = (__bridge void *)self;

    VTDecompressionSessionRef sess = NULL;
    OSStatus st = VTDecompressionSessionCreate(kCFAllocatorDefault,
                                               fmtDesc,
                                               NULL,
                                               (__bridge CFDictionaryRef)destAttrs,
                                               &cb,
                                               &sess);
    if (st != noErr || !sess) {
        L3DDiagLog(@"VTDecompressionSessionCreate (BGRA) failed: %d, retrying with native pixel format", (int)st);
        st = VTDecompressionSessionCreate(kCFAllocatorDefault,
                                          fmtDesc,
                                          NULL,
                                          NULL,
                                          &cb,
                                          &sess);
    }
    if (st != noErr || !sess) {
        L3DDiagLog(@"VTDecompressionSessionCreate failed: %d", (int)st);
        return NO;
    }
    VTSessionSetProperty(sess, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);

    _vtSession = sess;
    _vtFormatDesc = (CMFormatDescriptionRef)CFRetain(fmtDesc);
    _vtGotSyncFrame = NO;
    _vtDecodeErrors = 0;

    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fmtDesc);
    FourCharCode codec = CMFormatDescriptionGetMediaSubType(fmtDesc);
    L3DDiagLog(@"Created hardware VTDecompressionSession: %dx%d codec='%c%c%c%c'",
               dims.width, dims.height,
               (char)((codec >> 24) & 0xFF), (char)((codec >> 16) & 0xFF),
               (char)((codec >> 8) & 0xFF), (char)(codec & 0xFF));
    return YES;
}

- (void)enqueueCompressedSampleBuffer:(CMSampleBufferRef)sampleBuffer ontoOwnerLayer:(CALayer *)ownerLayer backend:(NSString *)backend {
    if (!sampleBuffer || !ownerLayer || ![L3DEngine shared].isActive) return;

    CMFormatDescriptionRef fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer);
    if (!fmtDesc || CMFormatDescriptionGetMediaType(fmtDesc) != kCMMediaType_Video) return;

    BOOL isSync = L3DIsSyncSampleBuffer(sampleBuffer);
    NSString *backendCopy = backend.length > 0 ? [backend copy] : @"SampleBuffer";

    CFRetain(sampleBuffer);
    dispatch_async(self.vtDecodeQueue, ^{
        @autoreleasepool {
            if (![L3DEngine shared].isActive) {
                CFRelease(sampleBuffer);
                return;
            }
            self.activeCompressedOwnerLayer = ownerLayer;
            self.activeCompressedBackend = backendCopy;

            BOOL createdFresh = (self.vtSession == NULL);
            if (![self ensureVTSessionForFormatLocked:fmtDesc]) {
                CFRelease(sampleBuffer);
                return;
            }
            if (isSync) {
                self.vtGotSyncFrame = YES;
            } else if (createdFresh || !self.vtGotSyncFrame) {
                // Mid-stream 2D -> 3D switch (e.g. Moonlight infinite GOP):
                // Request a one-shot IDR scoped to this specific AVSampleBufferDisplayLayer,
                // and skip non-sync P/B frames until the IDR arrives!
                [self requestOneShotIDRForLayer:ownerLayer];
                CFRelease(sampleBuffer);
                return;
            }

            VTDecodeInfoFlags outFlags = 0;
            OSStatus st = VTDecompressionSessionDecodeFrame(self.vtSession,
                                                            sampleBuffer,
                                                            0, // synchronous on dedicated vtDecodeQueue (<1ms on A18)
                                                            NULL,
                                                            &outFlags);
            if (st != noErr) {
                self.vtDecodeErrors += 1;
                if (!self.vtGotSyncFrame || self.vtDecodeErrors >= 10) {
                    self.vtDecodeErrors = 0;
                    [self requestOneShotIDRForLayer:ownerLayer];
                }
            }
            CFRelease(sampleBuffer);
        }
    });
}

- (void)registerPlayerLayer:(AVPlayerLayer *)layer {
    if (!layer || L3DIsOwnKeepAwakeLayer(layer) || L3DIsOwnKeepAwakeLayer(layer.player)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (L3DIsOwnKeepAwakeLayer(layer) || L3DIsOwnKeepAwakeLayer(layer.player)) return;
        [self.layerTableLock lock];
        [self.playerLayers addObject:layer];
        [self.layerTableLock unlock];
        if ([L3DEngine shared].isActive) {
            if (layer.player) {
                [self attachOutputIfNeededForPlayer:layer.player];
            }
            [self refreshActiveState];
        }
    });
}

- (void)registerEAGLLayer:(CAEAGLLayer *)layer {
    if (!layer) return;
    [self.layerTableLock lock];
    [self.trackedEAGLLayers addObject:layer];
    [self.layerTableLock unlock];

    if ([NSThread isMainThread]) {
        CGRect b = layer.bounds;
        CGFloat cs = layer.contentsScale;
        L3DOverlayGeometryCache *cache = [self geometryCacheForOwner:layer];
        [cache update:^(L3DOverlayGeomSnapshot *s) {
            s->ownerBounds = b;
            s->contentsScale = cs;
        }];
    } else if ([L3DEngine shared].isActive) {
        [self scheduleMaintenanceForLayer:layer];
    }
}

- (void)scheduleMaintenanceForLayer:(nullable CALayer *)layer {
    if (layer) {
        [self.layerTableLock lock];
        [self.pendingLayoutSyncLayers addObject:layer];
        [self.layerTableLock unlock];
    }
    bool expected = false;
    if (!_maintScheduled.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_maintScheduled.store(false, std::memory_order_release);
        NSArray<CALayer *> *toSync = nil;
        [self.layerTableLock lock];
        toSync = self.pendingLayoutSyncLayers.allObjects;
        [self.pendingLayoutSyncLayers removeAllObjects];
        [self.layerTableLock unlock];
        if (![L3DEngine shared].isActive) return;
        [self maintainActiveOverlays];
        for (CALayer *lay in toSync) {
            [self syncOverlayFrameForLayer:lay createIfNeeded:NO];
        }
    });
}

- (nullable CAEAGLLayer *)bestVisibleEAGLLayerMatchingWidth:(int)w height:(int)h preferred:(nullable CAEAGLLayer *)preferred {
    CGFloat scale = self.cachedNativeScale;

    auto isCachedAttached = ^BOOL(const L3DOverlayGeomSnapshot &s) {
        if (s.lastSyncTime > 0.0) {
            return (s.isOnScreen && s.ownerBounds.size.width >= 80.0 && s.ownerBounds.size.height >= 80.0);
        }
        return (s.ownerBounds.size.width >= 80.0 && s.ownerBounds.size.height >= 80.0);
    };

    auto cachedMatchesSize = ^BOOL(const L3DOverlayGeomSnapshot &s) {
        if (!isCachedAttached(s)) return NO;
        CGFloat lScale = s.contentsScale > 0.5 ? s.contentsScale : scale;
        int ew = (int)round(s.ownerBounds.size.width * lScale);
        int eh = (int)round(s.ownerBounds.size.height * lScale);
        return (abs(ew - w) <= 64 && abs(eh - h) <= 64);
    };

    CAEAGLLayer *primary = nil;
    NSArray<CAEAGLLayer *> *snapshot = nil;
    [self.layerTableLock lock];
    primary = self.primaryGLLayer;
    snapshot = self.trackedEAGLLayers.allObjects;
    [self.layerTableLock unlock];

    // CRITICAL ANTI-FREEZE RULE FOR SHORT-VIDEO FEEDS (e.g. lilite / orientation switch):
    // When multiple CAEAGLLayers exist simultaneously (current video + off-screen preloaded cell),
    // ONLY capture frames belonging to the single on-screen primaryGLLayer!
    if (primary) {
        L3DOverlayGeomSnapshot ps = [[self geometryCacheForOwner:primary] snapshot];
        if (isCachedAttached(ps)) {
            if (preferred != nil && preferred != primary) {
                return nil;
            }
            if (preferred == primary || cachedMatchesSize(ps) || snapshot.count <= 1) {
                return primary;
            }
            return nil;
        }
    }

    // Primary not chosen yet: schedule coalesced main-thread primary election without reading CALayer on GL thread.
    [self scheduleMaintenanceForLayer:preferred];

    if (preferred) {
        L3DOverlayGeomSnapshot ps = [[self geometryCacheForOwner:preferred] snapshot];
        if (ps.lastSyncTime == 0.0 || (ps.isOnScreen && cachedMatchesSize(ps))) {
            return preferred;
        }
    }

    CAEAGLLayer *bestExact = nil;
    CGFloat bestExactArea = 0;
    CAEAGLLayer *bestFallback = nil;
    CGFloat bestFallbackArea = 0;
    for (CAEAGLLayer *lay in snapshot) {
        L3DOverlayGeomSnapshot s = [[self geometryCacheForOwner:lay] snapshot];
        if (s.lastSyncTime > 0.0 && !s.isOnScreen) continue;
        if (!isCachedAttached(s)) continue;
        CGFloat area = (s.onScreenArea > 0.0) ? s.onScreenArea : (s.ownerBounds.size.width * s.ownerBounds.size.height);
        if (cachedMatchesSize(s)) {
            if (area > bestExactArea) {
                bestExactArea = area;
                bestExact = lay;
            }
        }
        if (area > bestFallbackArea) {
            bestFallbackArea = area;
            bestFallback = lay;
        }
    }
    if (bestExact) return bestExact;
    if (preferred) {
        L3DOverlayGeomSnapshot ps = [[self geometryCacheForOwner:preferred] snapshot];
        if (ps.lastSyncTime == 0.0 || ps.isOnScreen) {
            return preferred;
        }
    }
    return bestFallback;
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
        if (!L3DIsOwnKeepAwakeLayer(pl) && !L3DIsOwnKeepAwakeLayer(pl.player)) {
            [self.layerTableLock lock];
            [self.playerLayers addObject:pl];
            [self.layerTableLock unlock];
            if ([L3DEngine shared].isActive && pl.player) {
                [self attachOutputIfNeededForPlayer:pl.player];
            }
        }
    } else if ([layer isKindOfClass:[CAEAGLLayer class]]) {
        if (layer.bounds.size.width >= 80 && layer.bounds.size.height >= 80) {
            [self registerEAGLLayer:(CAEAGLLayer *)layer];
        }
    } else if ([layer isKindOfClass:[AVSampleBufferDisplayLayer class]]) {
        if (@available(iOS 17.0, *)) {
            AVSampleBufferDisplayLayer *sbdl = (AVSampleBufferDisplayLayer *)layer;
            id renderer = sbdl.sampleBufferRenderer;
            if (renderer) {
                objc_setAssociatedObject(renderer, kL3DRendererOwnerLayerKey, [L3DWeakBox boxWithValue:sbdl], OBJC_ASSOCIATION_RETAIN);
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
    NSString *joined = [summary componentsJoinedByString:@", "];
    static NSString *lastLoggedSummary = nil;
    if (![joined isEqualToString:lastLoggedSummary]) {
        lastLoggedSummary = [joined copy];
        L3DDiagLog(@"Window scan found render layers (%lu): %@",
                   (unsigned long)summary.count, joined);
    }
}

- (nullable AVPlayerItemVideoOutput *)attachOutputIfNeededForPlayer:(AVPlayer *)player {
    if (![L3DEngine shared].isActive) return nil;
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
    objc_setAssociatedObject(item, kL3DVideoOutputKey, output, OBJC_ASSOCIATION_RETAIN);
    [self.layerTableLock lock];
    [self.attachedPlayerItems addObject:item];
    [self.layerTableLock unlock];
    return output;
}

- (CGImagePropertyOrientation)cachedOrientationForPlayerItem:(nullable AVPlayerItem *)item {
    if (!item) return kCGImagePropertyOrientationUp;
    NSNumber *cached = objc_getAssociatedObject(item, kL3DItemOrientationKey);
    if (cached) {
        return (CGImagePropertyOrientation)cached.unsignedIntValue;
    }
    AVAssetTrack *videoTrack = nil;
    for (AVPlayerItemTrack *pt in item.tracks) {
        AVAssetTrack *at = pt.assetTrack;
        if (at && [at.mediaType isEqualToString:AVMediaTypeVideo]) {
            if (pt.enabled) {
                videoTrack = at;
                break;
            }
            if (!videoTrack) videoTrack = at;
        }
    }
    if (!videoTrack && item.asset) {
        if ([item.asset statusOfValueForKey:@"tracks" error:nil] == AVKeyValueStatusLoaded) {
            NSArray<AVAssetTrack *> *tracks = [item.asset tracksWithMediaType:AVMediaTypeVideo];
            for (AVAssetTrack *at in tracks) {
                if (at.enabled) {
                    videoTrack = at;
                    break;
                }
                if (!videoTrack) videoTrack = at;
            }
        }
    }
    if (!videoTrack) {
        return kCGImagePropertyOrientationUp;
    }
    CGImagePropertyOrientation orient = L3DOrientationFromPreferredTransform(videoTrack.preferredTransform);
    objc_setAssociatedObject(item, kL3DItemOrientationKey, @((uint32_t)orient), OBJC_ASSOCIATION_RETAIN);
    if (orient != kCGImagePropertyOrientationUp) {
        L3DDiagLog(@"Cached AVPlayerItem preferredTransform orientation=%u for item=%p", (unsigned)orient, item);
    }
    return orient;
}

- (void)insertOverlay:(CAMetalLayer *)overlay intoOwnerLayer:(CALayer *)ownerLayer {
    if ([ownerLayer isKindOfClass:[AVPlayerLayer class]]) {
        unsigned insertIdx = 0;
        NSArray<CALayer *> *subs = ownerLayer.sublayers;
        for (NSUInteger i = 0; i < subs.count; i++) {
            CALayer *sub = subs[i];
            if (sub == overlay) continue;
            NSString *cls = NSStringFromClass(sub.class);
            if ([cls containsString:@"Video"] || [cls containsString:@"FigVideo"]) {
                insertIdx = (unsigned)(i + 1);
            }
        }
        if (insertIdx == 0 && subs.count > 0) {
            NSString *cls0 = NSStringFromClass(subs[0].class);
            if (![cls0 containsString:@"Subtitle"] && ![cls0 containsString:@"Caption"]) {
                insertIdx = 1;
            }
        }
        if (insertIdx > subs.count) insertIdx = (unsigned)subs.count;
        [ownerLayer insertSublayer:overlay atIndex:insertIdx];
    } else {
        // CAEAGLLayer / AVSampleBufferDisplayLayer render their own backing content behind sublayer 0,
        // so inserting at index 0 places the 3D overlay over video without covering controls/subtitles/danmaku.
        [ownerLayer insertSublayer:overlay atIndex:0];
    }
}

- (void)ensureAVPlayerOverlayOrder:(CAMetalLayer *)overlay inOwnerLayer:(AVPlayerLayer *)ownerLayer {
    NSArray<CALayer *> *subs = ownerLayer.sublayers;
    if (subs.count < 2) return;
    NSUInteger ovIdx = [subs indexOfObjectIdenticalTo:overlay];
    if (ovIdx == NSNotFound) return;
    NSUInteger lastVideoIdx = NSNotFound;
    for (NSUInteger i = 0; i < subs.count; i++) {
        CALayer *sub = subs[i];
        if (sub == overlay) continue;
        NSString *cls = NSStringFromClass(sub.class);
        if ([cls containsString:@"Video"] || [cls containsString:@"FigVideo"]) {
            lastVideoIdx = i;
        }
    }
    if (lastVideoIdx != NSNotFound && ovIdx < lastVideoIdx) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [ownerLayer insertSublayer:overlay above:subs[lastVideoIdx]];
        [CATransaction commit];
    }
}

- (CAMetalLayer *)overlayLayerForOwner:(CALayer *)ownerLayer createIfNeeded:(BOOL)create {
    if (!ownerLayer) return nil;
    if ([ownerLayer isKindOfClass:[CAMetalLayer class]] && L3DIsOwnMetalLayer((CAMetalLayer *)ownerLayer)) {
        return nil;
    }
    CAMetalLayer *overlay = objc_getAssociatedObject(ownerLayer, kL3DVideoOverlayKey);
    if (!overlay && create && self.device) {
        if (![ownerLayer isKindOfClass:[AVPlayerLayer class]] &&
            ![ownerLayer isKindOfClass:[AVSampleBufferDisplayLayer class]] &&
            ![ownerLayer isKindOfClass:[CAEAGLLayer class]]) {
            return nil;
        }
        overlay = [CAMetalLayer layer];
        overlay.device = self.device;
        overlay.pixelFormat = MTLPixelFormatBGRA8Unorm;
        if (self.displayP3Space) {
            overlay.colorspace = self.displayP3Space;
        }
        overlay.framebufferOnly = NO;
        overlay.opaque = YES;
        overlay.allowsNextDrawableTimeout = YES;
        overlay.contentsScale = self.cachedNativeScale;
        overlay.magnificationFilter = kCAFilterNearest;
        overlay.minificationFilter = kCAFilterNearest;
        L3DMarkOwnMetalLayer(overlay);
        [self insertOverlay:overlay intoOwnerLayer:ownerLayer];
        objc_setAssociatedObject(ownerLayer, kL3DVideoOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN);
        [self.layerTableLock lock];
        [self.allOverlayOwners addObject:ownerLayer];
        [self.layerTableLock unlock];
    }
    return overlay;
}

- (L3DOverlayGeometryCache *)geometryCacheForOwner:(CALayer *)ownerLayer {
    L3DOverlayGeometryCache *cache = objc_getAssociatedObject(ownerLayer, kL3DGeometryCacheKey);
    if (cache) return cache;
    [self.layerTableLock lock];
    cache = objc_getAssociatedObject(ownerLayer, kL3DGeometryCacheKey);
    if (!cache) {
        cache = [[L3DOverlayGeometryCache alloc] init];
        objc_setAssociatedObject(ownerLayer, kL3DGeometryCacheKey, cache, OBJC_ASSOCIATION_RETAIN);
    }
    [self.layerTableLock unlock];
    return cache;
}

- (L3DAtomicBusyFlag *)busyFlagForOwner:(id)owner {
    L3DAtomicBusyFlag *flag = objc_getAssociatedObject(owner, kL3DBusyFlagKey);
    if (flag) return flag;
    [self.layerTableLock lock];
    flag = objc_getAssociatedObject(owner, kL3DBusyFlagKey);
    if (!flag) {
        flag = [[L3DAtomicBusyFlag alloc] init];
        objc_setAssociatedObject(owner, kL3DBusyFlagKey, flag, OBJC_ASSOCIATION_RETAIN);
    }
    [self.layerTableLock unlock];
    return flag;
}

- (void)hideOverlayForOwnerLayer:(nullable CALayer *)ownerLayer {
    if (!ownerLayer) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hideOverlayForOwnerLayer:ownerLayer];
        });
        return;
    }
    CAMetalLayer *ov = [self overlayLayerForOwner:ownerLayer createIfNeeded:NO];
    if (ov && !ov.hidden) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        ov.hidden = YES;
        [CATransaction commit];
    }
    L3DOverlayGeometryCache *cache = objc_getAssociatedObject(ownerLayer, kL3DGeometryCacheKey);
    if (cache) {
        [cache update:^(L3DOverlayGeomSnapshot *s) {
            s->isVisible = NO;
            s->overlayHidden = YES;
        }];
    }
}

- (void)syncOverlayFrameForLayer:(CALayer *)ownerLayer createIfNeeded:(BOOL)create {
    if (!ownerLayer) return;
    if ([ownerLayer isKindOfClass:[CAMetalLayer class]] && L3DIsOwnMetalLayer((CAMetalLayer *)ownerLayer)) {
        return;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self syncOverlayFrameForLayer:ownerLayer createIfNeeded:create];
        });
        return;
    }
    if (![L3DEngine shared].isActive) {
        [self hideOverlayForOwnerLayer:ownerLayer];
        return;
    }

    L3DOverlayGeometryCache *cache = [self geometryCacheForOwner:ownerLayer];
    CGRect newBounds = ownerLayer.bounds;
    CGFloat ownerScale = ownerLayer.contentsScale;
    CGRect rectInWin = CGRectZero;
    CGFloat visArea = 0.0;
    CALayer *rootLayer = nil;
    BOOL onScreen = L3DComputeLayerOnScreenInfo(ownerLayer, &rectInWin, &visArea, &rootLayer);

    UIWindow *win = (rootLayer && [rootLayer.delegate isKindOfClass:[UIWindow class]])
                        ? (UIWindow *)rootLayer.delegate
                        : nil;
    [self refreshCachedNativeScaleWithWindow:win];

    // For OpenGL layers, enforce single active primaryGLLayer so off-screen/secondary feed cells NEVER show overlays
    BOOL allowedGL = YES;
    if ([ownerLayer isKindOfClass:[CAEAGLLayer class]]) {
        [self.layerTableLock lock];
        CAEAGLLayer *primary = self.primaryGLLayer;
        if (!primary && onScreen) {
            self.primaryGLLayer = (CAEAGLLayer *)ownerLayer;
            primary = (CAEAGLLayer *)ownerLayer;
        }
        allowedGL = (primary == ownerLayer);
        [self.layerTableLock unlock];
    }

    BOOL playerReady = YES;
    if ([ownerLayer isKindOfClass:[AVPlayerLayer class]]) {
        AVPlayer *p = ((AVPlayerLayer *)ownerLayer).player;
        playerReady = (p != nil && p.currentItem != nil);
    }

    BOOL visible = (onScreen && allowedGL && playerReady && rootLayer != nil);
    CFTimeInterval now = CACurrentMediaTime();

    if (!visible) {
        CAMetalLayer *ov = [self overlayLayerForOwner:ownerLayer createIfNeeded:NO];
        if (ov && !ov.hidden) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            ov.hidden = YES;
            [CATransaction commit];
        }
        [cache update:^(L3DOverlayGeomSnapshot *s) {
            s->ownerBounds = newBounds;
            s->contentsScale = ownerScale;
            s->rectInWindow = rectInWin;
            s->onScreenArea = visArea;
            s->isOnScreen = onScreen;
            s->isVisible = NO;
            s->overlayHidden = YES;
            s->lastSyncTime = now;
        }];
        return;
    }

    CAMetalLayer *overlay = [self overlayLayerForOwner:ownerLayer createIfNeeded:create];
    if (!overlay) {
        [cache update:^(L3DOverlayGeomSnapshot *s) {
            s->ownerBounds = newBounds;
            s->contentsScale = ownerScale;
            s->rectInWindow = rectInWin;
            s->onScreenArea = visArea;
            s->isOnScreen = onScreen;
            s->isVisible = NO;
            s->overlayHidden = YES;
            s->lastSyncTime = now;
        }];
        return;
    }

    if ([ownerLayer isKindOfClass:[AVPlayerLayer class]]) {
        [self ensureAVPlayerOverlayOrder:overlay inOwnerLayer:(AVPlayerLayer *)ownerLayer];
    }

    L3DSourceFormat srcFmt = [L3DEngine shared].sourceFormat;
    L3DScaleMode scaleMode = [L3DEngine shared].scaleMode;
    L3DFullWidthZoomMode fwZoomMode = [L3DEngine shared].fullWidthZoomMode;
    BOOL fwZoomActive = (fwZoomMode != L3DFullWidthZoomOff);
    CGRect targetFrame = ownerLayer.bounds;
    CGRect videoRect = CGRectZero;
    // Restore v1.0.2 AVPlayerLayer videoRect sizing so 3D synthesis matches the original video rect
    // instead of stretching to full screen; expand to full ownerLayer.bounds for ultra-wide Full-SBS
    // or explicit 3D Full-Width (including Full-Width Adaptive/2x zoom so left/right black bars never clip the image).
    if ([ownerLayer isKindOfClass:[AVPlayerLayer class]]) {
        CGRect vr = ((AVPlayerLayer *)ownerLayer).videoRect;
        if (!CGRectIsEmpty(vr) && vr.size.width >= 20 && vr.size.height >= 20) {
            double vrAspect = vr.size.width / vr.size.height;
            BOOL expandToFull = (scaleMode == L3DScaleModeFullWidth && fwZoomActive) ||
                                (srcFmt == L3DSourceFormatLR && (vrAspect >= 2.6 || scaleMode == L3DScaleModeFullWidth));
            if (!expandToFull) {
                targetFrame = vr;
                videoRect = vr;
            }
        }
    }

    CGFloat scale = self.cachedNativeScale;

    // CRITICAL PENTILE OLED LENTICULAR 1:1 PIXEL ALIGNMENT:
    // Intersect rawRectInRoot with rootLayer.bounds BEFORE pixel snapping so pxX >= 0 and pxY >= 0 always hold
    // and never shift out of phase when L3DEngine clamps viewRectPx.
    CGRect rawRectInRoot = [ownerLayer convertRect:targetFrame toLayer:rootLayer];
    CGRect clippedRectInRoot = CGRectIntersection(rawRectInRoot, rootLayer.bounds);
    if (CGRectIsNull(clippedRectInRoot) || CGRectIsEmpty(clippedRectInRoot) ||
        clippedRectInRoot.size.width < 2.0 || clippedRectInRoot.size.height < 2.0) {
        if (!overlay.hidden) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            overlay.hidden = YES;
            [CATransaction commit];
        }
        [cache update:^(L3DOverlayGeomSnapshot *s) {
            s->ownerBounds = newBounds;
            s->contentsScale = ownerScale;
            s->rectInWindow = rectInWin;
            s->onScreenArea = visArea;
            s->isOnScreen = onScreen;
            s->isVisible = NO;
            s->overlayHidden = YES;
            s->lastSyncTime = now;
        }];
        return;
    }

    CGFloat maxRootPxW = MAX(2.0, floor(rootLayer.bounds.size.width * scale));
    CGFloat maxRootPxH = MAX(2.0, floor(rootLayer.bounds.size.height * scale));
    CGFloat pxX = MAX(0.0, round(clippedRectInRoot.origin.x * scale));
    CGFloat pxY = MAX(0.0, round(clippedRectInRoot.origin.y * scale));
    CGFloat pxMaxX = MIN(maxRootPxW, round(CGRectGetMaxX(clippedRectInRoot) * scale));
    CGFloat pxMaxY = MIN(maxRootPxH, round(CGRectGetMaxY(clippedRectInRoot) * scale));
    if (pxMaxX - pxX < 2.0) {
        pxX = MAX(0.0, MIN(pxX, maxRootPxW - 2.0));
        pxMaxX = MIN(maxRootPxW, pxX + 2.0);
    }
    if (pxMaxY - pxY < 2.0) {
        pxY = MAX(0.0, MIN(pxY, maxRootPxH - 2.0));
        pxMaxY = MIN(maxRootPxH, pxY + 2.0);
    }
    CGFloat pxW = MAX(2.0, pxMaxX - pxX);
    CGFloat pxH = MAX(2.0, pxMaxY - pxY);

    CGRect snappedRootRect = CGRectMake(pxX / scale, pxY / scale, pxW / scale, pxH / scale);
    CGRect snappedOverlayFrame = [rootLayer convertRect:snappedRootRect toLayer:ownerLayer];
    if (CGRectIsNull(snappedOverlayFrame) || CGRectIsInfinite(snappedOverlayFrame) ||
        !isfinite(snappedOverlayFrame.origin.x) || !isfinite(snappedOverlayFrame.origin.y) ||
        !isfinite(snappedOverlayFrame.size.width) || !isfinite(snappedOverlayFrame.size.height) ||
        snappedOverlayFrame.size.width < 2.0 || snappedOverlayFrame.size.height < 2.0) {
        snappedOverlayFrame = targetFrame;
    }

    // Detect ±90° rotated ownerLayer relative to rootLayer:
    // NEVER swap targetDrawableSize to (pxH, pxW) while leaving overlay rotated 90° relative to physical ridges!
    // Instead counter-rotate overlay.transform so overlay's local axes remain parallel to rootLayer physical axes,
    // and keep targetDrawableSize = (pxW, pxH) matching finalRectPx 1:1.
    CGPoint p0 = [ownerLayer convertPoint:CGPointZero toLayer:rootLayer];
    CGPoint pX = [ownerLayer convertPoint:CGPointMake(1.0, 0.0) toLayer:rootLayer];
    CGPoint pY = [ownerLayer convertPoint:CGPointMake(0.0, 1.0) toLayer:rootLayer];
    CGPoint vx = CGPointMake(pX.x - p0.x, pX.y - p0.y);
    CGPoint vy = CGPointMake(pY.x - p0.x, pY.y - p0.y);
    BOOL isOwnerRotated90 = (fabs(vx.y) > fabs(vx.x) && fabs(vy.x) > fabs(vy.y));
    CGSize targetDrawableSize = CGSizeMake(pxW, pxH);

    CGFloat ownerAngle = atan2(vx.y, vx.x);
    CATransform3D desiredTransform = isOwnerRotated90
                                         ? CATransform3DMakeRotation(-ownerAngle, 0.0, 0.0, 1.0)
                                         : CATransform3DIdentity;
    CATransform3D curT = overlay.transform;
    BOOL transformDiff = (fabs(curT.m11 - desiredTransform.m11) > 1e-4 ||
                          fabs(curT.m12 - desiredTransform.m12) > 1e-4 ||
                          fabs(curT.m21 - desiredTransform.m21) > 1e-4 ||
                          fabs(curT.m22 - desiredTransform.m22) > 1e-4);

    CGRect desiredBounds = CGRectMake(0.0, 0.0, pxW / scale, pxH / scale);
    CGPoint desiredPos = CGPointMake(CGRectGetMidX(snappedOverlayFrame), CGRectGetMidY(snappedOverlayFrame));
    BOOL geomDiff = NO;
    if (isOwnerRotated90) {
        geomDiff = (fabs(overlay.bounds.origin.x - desiredBounds.origin.x) > 0.05 ||
                    fabs(overlay.bounds.origin.y - desiredBounds.origin.y) > 0.05 ||
                    fabs(overlay.bounds.size.width - desiredBounds.size.width) > 0.05 ||
                    fabs(overlay.bounds.size.height - desiredBounds.size.height) > 0.05 ||
                    fabs(overlay.position.x - desiredPos.x) > 0.05 ||
                    fabs(overlay.position.y - desiredPos.y) > 0.05);
    } else {
        geomDiff = (fabs(overlay.frame.origin.x - snappedOverlayFrame.origin.x) > 0.05 ||
                    fabs(overlay.frame.origin.y - snappedOverlayFrame.origin.y) > 0.05 ||
                    fabs(overlay.frame.size.width - snappedOverlayFrame.size.width) > 0.05 ||
                    fabs(overlay.frame.size.height - snappedOverlayFrame.size.height) > 0.05);
    }

    // Only update CoreAnimation geometry/hidden on main thread; serialize drawableSize updates
    // on renderQueue right before nextDrawable so resize/rotation NEVER races with Metal!
    BOOL needsLayerUpdate = (overlay.hidden || transformDiff || geomDiff || overlay.contentsScale != scale);
    if (needsLayerUpdate) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        overlay.hidden = NO;
        if (isOwnerRotated90) {
            overlay.transform = desiredTransform;
            overlay.bounds = desiredBounds;
            overlay.position = desiredPos;
        } else {
            overlay.transform = CATransform3DIdentity;
            overlay.frame = snappedOverlayFrame;
        }
        overlay.contentsScale = scale;
        [CATransaction commit];
    }

    CGRect syncedOverlayFrame = isOwnerRotated90 ? overlay.frame : snappedOverlayFrame;

    L3DRefreshCachedScreenOrientation();
    BOOL isLand = L3DCurrentScreenIsLandscape(rootLayer.bounds.size.width, rootLayer.bounds.size.height);
    CGRect finalRectPx = CGRectMake(pxX, pxY, pxW, pxH);
    [cache update:^(L3DOverlayGeomSnapshot *s) {
        BOOL modeChanged = (s->lastSourceFormat != srcFmt ||
                            s->lastScaleMode != scaleMode ||
                            s->lastFullWidthZoomMode != fwZoomMode);
        if (needsLayerUpdate || modeChanged) {
            s->needsPausedRedraw = YES;
            s->pausedRedrawGen += 1;
        }
        s->ownerBounds = newBounds;
        s->contentsScale = ownerScale;
        s->rectInWindow = rectInWin;
        s->onScreenArea = visArea;
        s->targetDrawableSize = targetDrawableSize;
        s->rectPx = finalRectPx;
        s->lastOverlayFrame = syncedOverlayFrame;
        s->lastVideoRect = videoRect;
        s->lastSourceFormat = srcFmt;
        s->lastScaleMode = scaleMode;
        s->lastFullWidthZoomMode = fwZoomMode;
        s->ownerAngle = ownerAngle;
        s->isOwnerRotated90 = isOwnerRotated90;
        s->isLandscape = isLand;
        s->isOnScreen = onScreen;
        s->isVisible = YES;
        s->overlayHidden = NO;
        s->lastSyncTime = now;
    }];
}

- (nullable id<MTLTexture>)reusableTextureForOwner:(CALayer *)owner width:(NSUInteger)w height:(NSUInteger)h format:(MTLPixelFormat)fmt {
    if (!owner || !self.device || w < 2 || h < 2 || w > 8192 || h > 8192) return nil;
    // 3-slot ring buffer prevents overwrites from racing with S3dapi's async GPU texture read!
    [self.convTexLock lock];
    L3DVideoTexRing *ring = objc_getAssociatedObject(owner, kL3DConvTextureKey);
    if (![ring isKindOfClass:[L3DVideoTexRing class]] ||
        ring.width != w ||
        ring.height != h ||
        ring.pixelFormat != fmt ||
        ring.textures.count < 3) {
        ring = [[L3DVideoTexRing alloc] init];
        ring.textures = [NSMutableArray arrayWithCapacity:3];
        ring.width = w;
        ring.height = h;
        ring.pixelFormat = fmt;
        ring.nextIndex = 0;
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                        width:w
                                                                                       height:h
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModeShared;
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> t = [self.device newTextureWithDescriptor:desc];
            if (t) [ring.textures addObject:t];
        }
        objc_setAssociatedObject(owner, kL3DConvTextureKey, ring, OBJC_ASSOCIATION_RETAIN);
    }
    id<MTLTexture> tex = nil;
    if (ring.textures.count > 0) {
        tex = ring.textures[ring.nextIndex % ring.textures.count];
        ring.nextIndex = (ring.nextIndex + 1) % ring.textures.count;
    }
    [self.convTexLock unlock];
    return tex;
}

// Runs OFF main thread on self.renderQueue so AI 2D->3D & Metal never freeze UI!
- (void)renderInputTextureOnRenderQueue:(id<MTLTexture>)inputTex
                                overlay:(CAMetalLayer *)overlay
                                 rectPx:(CGRect)rectPx
                     targetDrawableSize:(CGSize)targetDrawableSize
                            isLandscape:(BOOL)isLandscape
                             ownerLayer:(nullable CALayer *)ownerLayer
                                backend:(NSString *)backend {
    if (!inputTex || !overlay || ![L3DEngine shared].isActive) return;
    if (ownerLayer) {
        L3DOverlayGeometryCache *cache = objc_getAssociatedObject(ownerLayer, kL3DGeometryCacheKey);
        if (cache) {
            L3DOverlayGeomSnapshot s = [cache snapshot];
            if (!s.isVisible || s.overlayHidden) return;
        }
    }

    @autoreleasepool {
        // Serialize drawableSize updates strictly on renderQueue right before nextDrawable!
        // Exact 0.5px tolerance ensures 1:1 physical pixel mapping (never stretches lenticular mask!)
        CGFloat szW = (isfinite(targetDrawableSize.width) && targetDrawableSize.width >= 2.0)
                          ? targetDrawableSize.width
                          : rectPx.size.width;
        CGFloat szH = (isfinite(targetDrawableSize.height) && targetDrawableSize.height >= 2.0)
                          ? targetDrawableSize.height
                          : rectPx.size.height;
        if (!isfinite(szW) || !isfinite(szH) || szW < 2.0 || szH < 2.0) {
            return;
        }
        CGSize targetSz = CGSizeMake(MIN(8192.0, MAX(2.0, round(szW))),
                                     MIN(8192.0, MAX(2.0, round(szH))));
        if (fabs(overlay.drawableSize.width - targetSz.width) >= 0.5 ||
            fabs(overlay.drawableSize.height - targetSz.height) >= 0.5) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            overlay.drawableSize = targetSz;
            [CATransaction commit];
        }

        id<CAMetalDrawable> drawable = [overlay nextDrawable];
        if (!drawable || !drawable.texture) return;

        // Drop stale-sized drawable mid-resize so CoreAnimation NEVER stretches lenticular pixels!
        if (fabs((double)drawable.texture.width - targetSz.width) >= 1.0 ||
            fabs((double)drawable.texture.height - targetSz.height) >= 1.0) {
            return;
        }

        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = drawable.texture;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

        BOOL ok = [[L3DEngine shared] renderTexture:inputTex
                                         toDrawable:drawable
                               renderPassDescriptor:rpd
                                         viewRectPx:rectPx
                                        isLandscape:isLandscape
                                     overrideSource:[L3DEngine shared].sourceFormat
                                       forCalibMode:NO
                                            backend:backend];
        if (ok && ownerLayer) {
            L3DOverlayGeometryCache *cache = objc_getAssociatedObject(ownerLayer, kL3DGeometryCacheKey);
            if (cache) {
                CFTimeInterval now = CACurrentMediaTime();
                [cache update:^(L3DOverlayGeomSnapshot *s) {
                    s->lastRenderedTime = now;
                }];
            }
        }
    }
}

- (void)renderPixelBufferOnRenderQueue:(CVPixelBufferRef)pixelBuffer
                               overlay:(CAMetalLayer *)overlay
                                rectPx:(CGRect)rectPx
                    targetDrawableSize:(CGSize)targetDrawableSize
                           isLandscape:(BOOL)isLandscape
                           orientation:(CGImagePropertyOrientation)orientation
                            ownerLayer:(CALayer *)ownerLayer
                               backend:(NSString *)backend {
    size_t w = CVPixelBufferGetWidth(pixelBuffer);
    size_t h = CVPixelBufferGetHeight(pixelBuffer);
    if (w < 16 || h < 16 || ![L3DEngine shared].isActive) return;

    OSType pixFmt = CVPixelBufferGetPixelFormatType(pixelBuffer);
    id<MTLTexture> inputTex = nil;

    // Fast path for upright BGRA CVPixelBuffer:
    // Blit zero-copy CVMetalTextureRef into our 3-slot L3DVideoTexRing with synchronous waitUntilCompleted
    // so CFRelease(cvTex) & CVPixelBufferRelease(pixelBuffer) NEVER race with S3dapi's async GPU execution!
    if (orientation == kCGImagePropertyOrientationUp &&
        pixFmt == kCVPixelFormatType_32BGRA &&
        self.textureCache &&
        self.convQueue) {
        CVMetalTextureRef cvTex = NULL;
        CVReturn st = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                self.textureCache,
                                                                pixelBuffer,
                                                                NULL,
                                                                MTLPixelFormatBGRA8Unorm,
                                                                w, h, 0,
                                                                &cvTex);
        if (st == kCVReturnSuccess && cvTex) {
            id<MTLTexture> srcTex = CVMetalTextureGetTexture(cvTex);
            id<MTLTexture> dstTex = srcTex
                                        ? [self reusableTextureForOwner:ownerLayer
                                                                  width:w
                                                                 height:h
                                                                 format:MTLPixelFormatBGRA8Unorm]
                                        : nil;
            if (srcTex && dstTex) {
                id<MTLCommandBuffer> cb = [self.convQueue commandBuffer];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                if (blit) {
                    [blit copyFromTexture:srcTex
                              sourceSlice:0
                              sourceLevel:0
                             sourceOrigin:MTLOriginMake(0, 0, 0)
                               sourceSize:MTLSizeMake(w, h, 1)
                                toTexture:dstTex
                         destinationSlice:0
                         destinationLevel:0
                        destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [blit endEncoding];
                    [cb commit];
                    [cb waitUntilCompleted];
                    inputTex = dstTex;
                }
            }
            CFRelease(cvTex);
            CVMetalTextureCacheFlush(self.textureCache, 0);
        }
    }

    // CoreImage GPU path for rotated/mirrored AVPlayer tracks, NV12 / P010 HDR, or non-Metal-compatible buffers
    if (!inputTex && self.ciContext && self.convQueue) {
        BOOL swapDims = L3DOrientationSwapsDimensions(orientation);
        size_t outW = swapDims ? h : w;
        size_t outH = swapDims ? w : h;
        id<MTLTexture> dstTex = [self reusableTextureForOwner:ownerLayer
                                                        width:outW
                                                       height:outH
                                                       format:MTLPixelFormatBGRA8Unorm];
        if (dstTex) {
            NSDictionary<CIImageOption, id> *ciOpts = nil;
            if (L3DIsHDR10BitPixelFormat(pixFmt)) {
                if (@available(iOS 14.1, *)) {
                    ciOpts = @{ kCIImageToneMapHDRtoSDR: @YES };
                }
            }
            CIImage *ci = ciOpts
                              ? [CIImage imageWithCVPixelBuffer:pixelBuffer options:ciOpts]
                              : [CIImage imageWithCVPixelBuffer:pixelBuffer];
            if (ci) {
                if (orientation != kCGImagePropertyOrientationUp) {
                    ci = [ci imageByApplyingOrientation:(int)orientation];
                }
                CGRect ext = ci.extent;
                if (ext.origin.x != 0.0 || ext.origin.y != 0.0) {
                    ci = [ci imageByApplyingTransform:CGAffineTransformMakeTranslation(-ext.origin.x, -ext.origin.y)];
                }
                CGAffineTransform flip = CGAffineTransformMakeScale(1.0, -1.0);
                flip = CGAffineTransformTranslate(flip, 0.0, -(CGFloat)outH);
                ci = [ci imageByApplyingTransform:flip];

                id<MTLCommandBuffer> cb = [self.convQueue commandBuffer];
                if (cb) {
                    [self.ciContext render:ci
                              toMTLTexture:dstTex
                             commandBuffer:cb
                                    bounds:CGRectMake(0, 0, (CGFloat)outW, (CGFloat)outH)
                                colorSpace:self.srgbSpace];
                    [cb commit];
                    [cb waitUntilCompleted];
                    inputTex = dstTex;
                }
            }
        }
    }

    if (inputTex) {
        [self renderInputTextureOnRenderQueue:inputTex
                                      overlay:overlay
                                       rectPx:rectPx
                           targetDrawableSize:targetDrawableSize
                                  isLandscape:isLandscape
                                   ownerLayer:ownerLayer
                                      backend:backend];
    }
}

- (void)submitGLTexture:(id<MTLTexture>)tex
          keepAliveSlot:(nullable L3DGLInteropSlot *)keepAliveSlot
         ontoOwnerLayer:(CALayer *)ownerLayer
                  token:(uint64_t)token {
    if (!tex || !ownerLayer || ![L3DEngine shared].isActive) {
        gGLInFlightGate.release(token);
        return;
    }

    CAMetalLayer *overlay = [self overlayLayerForOwner:ownerLayer createIfNeeded:NO];
    L3DOverlayGeometryCache *cache = [self geometryCacheForOwner:ownerLayer];
    NSUInteger texW = tex.width;
    NSUInteger texH = tex.height;
    __block BOOL dimChanged = NO;
    __block L3DOverlayGeomSnapshot snap;
    [cache update:^(L3DOverlayGeomSnapshot *s) {
        dimChanged = (s->lastInputWidth != texW || s->lastInputHeight != texH);
        s->lastInputWidth = texW;
        s->lastInputHeight = texH;
        snap = *s;
    }];
    CFTimeInterval now = CACurrentMediaTime();

    if (!overlay || snap.overlayHidden || !snap.isVisible || !snap.isOnScreen || dimChanged || (now - snap.lastSyncTime) > 0.50) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![L3DEngine shared].isActive) {
                gGLInFlightGate.release(token);
                return;
            }
            [self syncOverlayFrameForLayer:ownerLayer createIfNeeded:YES];
            CAMetalLayer *ov = [self overlayLayerForOwner:ownerLayer createIfNeeded:NO];
            L3DOverlayGeomSnapshot s = [[self geometryCacheForOwner:ownerLayer] snapshot];
            if (!ov || s.overlayHidden || !s.isVisible || !s.isOnScreen || ![L3DEngine shared].isActive) {
                gGLInFlightGate.release(token);
                return;
            }
            CGRect rPx = s.rectPx;
            CGSize drawSz = s.targetDrawableSize;
            BOOL isLand = s.isLandscape;
            dispatch_async(self.renderQueue, ^{
                [self renderInputTextureOnRenderQueue:tex
                                              overlay:ov
                                               rectPx:rPx
                                   targetDrawableSize:drawSz
                                          isLandscape:isLand
                                           ownerLayer:ownerLayer
                                              backend:@"OpenGL"];
                if (keepAliveSlot) {
                    (void)keepAliveSlot.metalTexture;
                }
                gGLInFlightGate.release(token);
            });
        });
        return;
    }

    CGRect rPx = snap.rectPx;
    CGSize drawSz = snap.targetDrawableSize;
    BOOL isLand = snap.isLandscape;
    dispatch_async(self.renderQueue, ^{
        [self renderInputTextureOnRenderQueue:tex
                                      overlay:overlay
                                       rectPx:rPx
                           targetDrawableSize:drawSz
                                  isLandscape:isLand
                                   ownerLayer:ownerLayer
                                      backend:@"OpenGL"];
        if (keepAliveSlot) {
            (void)keepAliveSlot.metalTexture;
        }
        gGLInFlightGate.release(token);
    });
}

- (void)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer
           ontoOwnerLayer:(CALayer *)ownerLayer
              orientation:(CGImagePropertyOrientation)orientation
                  backend:(NSString *)backend
               completion:(nullable void (^)(void))completion {
    if (!pixelBuffer || !ownerLayer || !self.device || ![L3DEngine shared].isActive) {
        if (completion) completion();
        return;
    }

    if ([NSThread isMainThread]) {
        [self syncOverlayFrameForLayer:ownerLayer createIfNeeded:YES];
    } else {
        CVPixelBufferRetain(pixelBuffer);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self renderPixelBuffer:pixelBuffer
                     ontoOwnerLayer:ownerLayer
                        orientation:orientation
                            backend:backend
                         completion:completion];
            CVPixelBufferRelease(pixelBuffer);
        });
        return;
    }

    CAMetalLayer *overlay = [self overlayLayerForOwner:ownerLayer createIfNeeded:NO];
    L3DOverlayGeomSnapshot snap = [[self geometryCacheForOwner:ownerLayer] snapshot];
    if (!overlay || !snap.isVisible || snap.overlayHidden) {
        if (completion) completion();
        return;
    }

    CGRect rectPx = snap.rectPx;
    CGSize drawSz = snap.targetDrawableSize;
    BOOL isLandscape = snap.isLandscape;

    CVPixelBufferRetain(pixelBuffer);
    dispatch_async(self.renderQueue, ^{
        @autoreleasepool {
            [self renderPixelBufferOnRenderQueue:pixelBuffer
                                         overlay:overlay
                                          rectPx:rectPx
                              targetDrawableSize:drawSz
                                     isLandscape:isLandscape
                                     orientation:orientation
                                      ownerLayer:ownerLayer
                                         backend:backend];
            CVPixelBufferRelease(pixelBuffer);
        }
        if (completion) completion();
    });
}

- (NSArray<CALayer *> *)snapshotAllKnownOwnerLayers {
    NSMutableSet<CALayer *> *set = [NSMutableSet set];
    [self.layerTableLock lock];
    for (CALayer *l in self.allOverlayOwners) [set addObject:l];
    for (CAEAGLLayer *l in self.trackedEAGLLayers) [set addObject:l];
    for (AVPlayerLayer *l in self.playerLayers) [set addObject:l];
    [self.layerTableLock unlock];
    return set.allObjects;
}

- (void)hideAllOverlaysNow {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hideAllOverlaysNow];
        });
        return;
    }
    NSArray<CALayer *> *owners = [self snapshotAllKnownOwnerLayers];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer *owner in owners) {
        CAMetalLayer *overlay = [self overlayLayerForOwner:owner createIfNeeded:NO];
        if (overlay) {
            overlay.hidden = YES;
        }
        L3DOverlayGeometryCache *cache = objc_getAssociatedObject(owner, kL3DGeometryCacheKey);
        if (cache) {
            [cache update:^(L3DOverlayGeomSnapshot *s) {
                s->isVisible = NO;
                s->overlayHidden = YES;
            }];
        }
    }
    [CATransaction commit];
}

- (void)maintainActiveOverlays {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self maintainActiveOverlays];
        });
        return;
    }
    if (![L3DEngine shared].isActive) {
        [self.overlayMaintenanceTimer invalidate];
        self.overlayMaintenanceTimer = nil;
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    L3DRefreshCachedScreenOrientation();

    NSArray<CAEAGLLayer *> *glSnapshot = nil;
    NSArray<CALayer *> *ownersSnapshot = nil;
    [self.layerTableLock lock];
    glSnapshot = self.trackedEAGLLayers.allObjects;
    ownersSnapshot = self.allOverlayOwners.allObjects;
    [self.layerTableLock unlock];

    // 1. Elect the single largest actively-presenting on-screen CAEAGLLayer
    // (beats paused background players underneath modal fullscreen VCs AND ignores off-screen preloaded feed cells!)
    auto pickBestGL = ^CAEAGLLayer *(NSArray<CAEAGLLayer *> *layers, CGFloat *outArea) {
        CAEAGLLayer *best = nil;
        BOOL bestActive = NO;
        CGFloat bestA = 0.0;
        for (CAEAGLLayer *lay in layers) {
            CGFloat visArea = 0.0;
            if (!L3DComputeLayerOnScreenInfo(lay, NULL, &visArea, NULL)) continue;
            L3DOverlayGeometryCache *c = objc_getAssociatedObject(lay, kL3DGeometryCacheKey);
            L3DOverlayGeomSnapshot snap = c ? [c snapshot] : L3DOverlayGeomSnapshot{};
            BOOL recActive = (snap.lastPresentTime > 0.0 && (now - snap.lastPresentTime) <= 1.0);
            if (!best ||
                (recActive && !bestActive) ||
                (recActive == bestActive && visArea > bestA)) {
                best = lay;
                bestActive = recActive;
                bestA = visArea;
            }
        }
        if (outArea) *outArea = bestA;
        return best;
    };

    CGFloat bestArea = 0.0;
    CAEAGLLayer *bestGL = pickBestGL(glSnapshot, &bestArea);

    // If no on-screen CAEAGLLayer is tracked yet, periodically re-scan windows (catches new SwiftUI/feed cells!)
    if (!bestGL && (now - self.lastMaintScanTime) >= 1.2) {
        self.lastMaintScanTime = now;
        [self scanAllWindowsForVideoLayers];
        [self.layerTableLock lock];
        glSnapshot = self.trackedEAGLLayers.allObjects;
        ownersSnapshot = self.allOverlayOwners.allObjects;
        [self.layerTableLock unlock];
        bestGL = pickBestGL(glSnapshot, &bestArea);
    }

    [self.layerTableLock lock];
    CAEAGLLayer *prevPrimary = self.primaryGLLayer;
    self.primaryGLLayer = bestGL;
    [self.layerTableLock unlock];

    if (bestGL && bestGL != prevPrimary) {
        [[L3DDepthEngine shared] resetTemporalHistory];
        L3DDiagLog(@"Primary CAEAGLLayer switched -> %p (%.0fx%.0f, visArea=%.0f)",
                   bestGL, bestGL.bounds.size.width, bestGL.bounds.size.height, bestArea);
    }

    // 2. Hide off-screen, non-primary, or detached-player overlays.
    // Do NOT hide active on-screen CAEAGLLayer / AVSampleBufferDisplayLayer overlays when playback is paused!
    L3DSourceFormat curSrcFmt = [L3DEngine shared].sourceFormat;
    L3DScaleMode curScaleMode = [L3DEngine shared].scaleMode;
    L3DFullWidthZoomMode curFWZoomMode = [L3DEngine shared].fullWidthZoomMode;
    BOOL curFWZoomActive = (curFWZoomMode != L3DFullWidthZoomOff);
    for (CALayer *owner in ownersSnapshot) {
        CAMetalLayer *ov = [self overlayLayerForOwner:owner createIfNeeded:NO];
        if (!ov) continue;
        L3DOverlayGeometryCache *cache = [self geometryCacheForOwner:owner];
        CGRect rInWin = CGRectZero;
        CGFloat visArea = 0.0;
        CALayer *rootLay = nil;
        BOOL onScreen = L3DComputeLayerOnScreenInfo(owner, &rInWin, &visArea, &rootLay);
        CGRect ownerB = owner.bounds;
        CGFloat ownerCS = owner.contentsScale;
        [cache update:^(L3DOverlayGeomSnapshot *s) {
            s->isOnScreen = onScreen;
            s->onScreenArea = visArea;
            if (!onScreen) {
                s->ownerBounds = ownerB;
                s->contentsScale = ownerCS;
            }
        }];

        BOOL shouldHide = !onScreen;
        if (!shouldHide && [owner isKindOfClass:[CAEAGLLayer class]]) {
            if (owner != bestGL) {
                shouldHide = YES;
            }
        } else if (!shouldHide && [owner isKindOfClass:[AVPlayerLayer class]]) {
            AVPlayer *p = ((AVPlayerLayer *)owner).player;
            if (!p || !p.currentItem) {
                shouldHide = YES;
            }
        }

        if (shouldHide) {
            [self hideOverlayForOwnerLayer:owner];
            continue;
        }

        // 3. Re-sync geometry if the active on-screen layer moved, resized, rotated, or changed sourceFormat/videoRect!
        if (!ov.hidden && rootLay) {
            L3DOverlayGeomSnapshot snap = [cache snapshot];
            BOOL curLand = L3DCurrentScreenIsLandscape(rootLay.bounds.size.width, rootLay.bounds.size.height);
            BOOL targetChanged = NO;
            if ([owner isKindOfClass:[AVPlayerLayer class]]) {
                if (snap.lastSourceFormat != curSrcFmt ||
                    snap.lastScaleMode != curScaleMode ||
                    snap.lastFullWidthZoomMode != curFWZoomMode) {
                    targetChanged = YES;
                } else {
                    CGRect vr = ((AVPlayerLayer *)owner).videoRect;
                    if (!CGRectIsEmpty(vr) && vr.size.width >= 20 && vr.size.height >= 20) {
                        double vrAspect = vr.size.width / vr.size.height;
                        BOOL expandToFull = (curScaleMode == L3DScaleModeFullWidth && curFWZoomActive) ||
                                            (curSrcFmt == L3DSourceFormatLR && (vrAspect >= 2.6 || curScaleMode == L3DScaleModeFullWidth));
                        CGRect desiredVR = expandToFull ? CGRectZero : vr;
                        if (fabs(desiredVR.origin.x - snap.lastVideoRect.origin.x) > 0.15 ||
                            fabs(desiredVR.origin.y - snap.lastVideoRect.origin.y) > 0.15 ||
                            fabs(desiredVR.size.width - snap.lastVideoRect.size.width) > 0.15 ||
                            fabs(desiredVR.size.height - snap.lastVideoRect.size.height) > 0.15) {
                            targetChanged = YES;
                        }
                    }
                }
            }
            CGPoint mp0 = [owner convertPoint:CGPointZero toLayer:rootLay];
            CGPoint mpX = [owner convertPoint:CGPointMake(1.0, 0.0) toLayer:rootLay];
            CGPoint mpY = [owner convertPoint:CGPointMake(0.0, 1.0) toLayer:rootLay];
            CGPoint mvx = CGPointMake(mpX.x - mp0.x, mpX.y - mp0.y);
            CGPoint mvy = CGPointMake(mpY.x - mp0.x, mpY.y - mp0.y);
            BOOL curRot90 = (fabs(mvx.y) > fabs(mvx.x) && fabs(mvy.x) > fabs(mvy.y));
            CGFloat curAngle = atan2(mvx.y, mvx.x);
            BOOL rotChanged = (curRot90 != snap.isOwnerRotated90 ||
                               (curRot90 && (fabs(cos(curAngle) - cos(snap.ownerAngle)) > 0.01 ||
                                             fabs(sin(curAngle) - sin(snap.ownerAngle)) > 0.01)));
            BOOL geomChanged = (targetChanged ||
                                rotChanged ||
                                fabs(rInWin.origin.x - snap.rectInWindow.origin.x) > 0.10 ||
                                fabs(rInWin.origin.y - snap.rectInWindow.origin.y) > 0.10 ||
                                fabs(owner.bounds.size.width - snap.ownerBounds.size.width) > 0.10 ||
                                fabs(owner.bounds.size.height - snap.ownerBounds.size.height) > 0.10 ||
                                fabs(ov.frame.origin.x - snap.lastOverlayFrame.origin.x) > 0.15 ||
                                fabs(ov.frame.origin.y - snap.lastOverlayFrame.origin.y) > 0.15 ||
                                fabs(ov.frame.size.width - snap.lastOverlayFrame.size.width) > 0.15 ||
                                fabs(ov.frame.size.height - snap.lastOverlayFrame.size.height) > 0.15 ||
                                snap.isLandscape != curLand);
            if (geomChanged) {
                [self syncOverlayFrameForLayer:owner createIfNeeded:NO];
            }
        }
    }
}

- (void)detachAllPlayerOutputsOnMainThread {
    NSMutableSet<AVPlayerItem *> *items = [NSMutableSet set];
    [self.layerTableLock lock];
    for (AVPlayerItem *it in self.attachedPlayerItems) [items addObject:it];
    [self.attachedPlayerItems removeAllObjects];
    NSArray<AVPlayerLayer *> *pls = self.playerLayers.allObjects;
    [self.layerTableLock unlock];
    for (AVPlayerLayer *pl in pls) {
        if (pl.player.currentItem) [items addObject:pl.player.currentItem];
    }
    for (AVPlayerItem *item in items) {
        AVPlayerItemVideoOutput *out = objc_getAssociatedObject(item, kL3DVideoOutputKey);
        if (out) {
            [item removeOutput:out];
            objc_setAssociatedObject(item, kL3DVideoOutputKey, nil, OBJC_ASSOCIATION_RETAIN);
        }
    }
}

- (void)refreshActiveState {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshCachedNativeScaleWithWindow:nil];
        BOOL active = [L3DEngine shared].isActive;
        if (active) {
            [self scanAllWindowsForVideoLayers];
            [self maintainActiveOverlays];
            if (!self.overlayMaintenanceTimer) {
                self.overlayMaintenanceTimer = [NSTimer timerWithTimeInterval:0.05
                                                                       target:self
                                                                     selector:@selector(maintainActiveOverlays)
                                                                     userInfo:nil
                                                                      repeats:YES];
                [[NSRunLoop mainRunLoop] addTimer:self.overlayMaintenanceTimer forMode:NSRunLoopCommonModes];
            }

            [self.layerTableLock lock];
            NSArray<AVPlayerLayer *> *pls = self.playerLayers.allObjects;
            [self.layerTableLock unlock];
            for (AVPlayerLayer *pl in pls) {
                if (pl.player) {
                    [self attachOutputIfNeededForPlayer:pl.player];
                }
                L3DOverlayGeometryCache *cache = [self geometryCacheForOwner:pl];
                [cache update:^(L3DOverlayGeomSnapshot *s) {
                    s->needsPausedRedraw = YES;
                    s->pausedRedrawGen += 1;
                }];
            }

            // Thermal optimization: only run CADisplayLink when AVPlayerLayer(s) actually exist!
            if (pls.count > 0) {
                if (!self.displayLink) {
                    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayLink:)];
                    [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
                }
                if (@available(iOS 15.0, *)) {
                    if ([L3DEngine shared].sourceFormat == L3DSourceFormat2D) {
                        self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(24, 30, 30);
                    } else {
                        self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
                    }
                }
                self.displayLink.paused = NO;
            } else {
                self.displayLink.paused = YES;
            }
        } else {
            [self.overlayMaintenanceTimer invalidate];
            self.overlayMaintenanceTimer = nil;
            [self.layerTableLock lock];
            self.primaryGLLayer = nil;
            [self.layerTableLock unlock];
            self.displayLink.paused = YES;
            [self detachAllPlayerOutputsOnMainThread];
            [self hideAllOverlaysNow];
            dispatch_async(self.vtDecodeQueue, ^{
                [self teardownVTSessionLocked];
            });
            NSArray<CALayer *> *allOwners = [self snapshotAllKnownOwnerLayers];
            dispatch_async(self.renderQueue, ^{
                if ([L3DEngine shared].isActive) return;
                [self.convTexLock lock];
                for (CALayer *owner in allOwners) {
                    objc_setAssociatedObject(owner, kL3DConvTextureKey, nil, OBJC_ASSOCIATION_RETAIN);
                }
                [self.convTexLock unlock];
                if (self.textureCache) {
                    CVMetalTextureCacheFlush(self.textureCache, 0);
                }
                L3DClearGLReadbackBuffersIfInactive();
            });
        }
    });
}

- (void)onDisplayLink:(CADisplayLink *)link {
    if (![L3DEngine shared].isActive) return;

    [self.layerTableLock lock];
    NSArray<AVPlayerLayer *> *pls = self.playerLayers.allObjects;
    [self.layerTableLock unlock];

    CFTimeInterval nextVSync = link.timestamp + link.duration;
    for (AVPlayerLayer *pl in pls) {
        if (!L3DComputeLayerOnScreenInfo(pl, NULL, NULL, NULL)) {
            [self hideOverlayForOwnerLayer:pl];
            continue;
        }
        AVPlayer *player = pl.player;
        if (!player || !player.currentItem) {
            [self hideOverlayForOwnerLayer:pl];
            continue;
        }
        [[L3DEngine shared] noteSynthesizableSurfaceActivity];

        AVPlayerItemVideoOutput *output = [self attachOutputIfNeededForPlayer:player];
        if (!output) continue;

        CMTime itemTime = [output itemTimeForHostTime:nextVSync];
        BOOL hasNewFrame = [output hasNewPixelBufferForItemTime:itemTime];
        L3DOverlayGeometryCache *cache = [self geometryCacheForOwner:pl];
        L3DOverlayGeomSnapshot snap = [cache snapshot];
        BOOL isPausedRedraw = NO;
        if (!hasNewFrame) {
            if (fabsf(player.rate) < 0.01f && snap.needsPausedRedraw) {
                CFTimeInterval nowT = CACurrentMediaTime();
                if ((nowT - snap.lastPausedRedrawAttemptTime) >= 0.10) {
                    isPausedRedraw = YES;
                }
            }
            if (!isPausedRedraw) continue;
        }

        L3DAtomicBusyFlag *busyFlag = [self busyFlagForOwner:pl];
        bool expected = false;
        if (!busyFlag->busy.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
            continue;
        }
        uint64_t redrawGen = snap.pausedRedrawGen;
        CVPixelBufferRef pixelBuffer = NULL;
        if (isPausedRedraw) {
            CFTimeInterval nowT = CACurrentMediaTime();
            [cache update:^(L3DOverlayGeomSnapshot *s) {
                s->lastPausedRedrawAttemptTime = nowT;
            }];
            CMTime curTime = player.currentTime;
            if (CMTIME_IS_VALID(curTime)) {
                pixelBuffer = [output copyPixelBufferForItemTime:curTime itemTimeForDisplay:NULL];
            }
            if (!pixelBuffer && CMTIME_IS_VALID(itemTime)) {
                pixelBuffer = [output copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
            }
        } else {
            pixelBuffer = [output copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
        }
        if (!pixelBuffer) {
            busyFlag->busy.store(false, std::memory_order_release);
            continue;
        }
        CGImagePropertyOrientation orientation = [self cachedOrientationForPlayerItem:player.currentItem];
        [self renderPixelBuffer:pixelBuffer
                 ontoOwnerLayer:pl
                    orientation:orientation
                        backend:@"AVPlayer"
                     completion:^{
            [cache update:^(L3DOverlayGeomSnapshot *s) {
                if (s->pausedRedrawGen == redrawGen) {
                    s->needsPausedRedraw = NO;
                }
            }];
            busyFlag->busy.store(false, std::memory_order_release);
        }];
        CVPixelBufferRelease(pixelBuffer);
    }
}

@end

// MARK: - Unified CALayer layoutSublayers Hook (SAFE: never double-swizzles CALayer!)

static IMP orig_caLayerLayoutSublayers = NULL;
static void swizzled_caLayerLayoutSublayers(CALayer *self, SEL _cmd) {
    ((void (*)(id, SEL))orig_caLayerLayoutSublayers)(self, _cmd);
    if ([self isKindOfClass:[CAEAGLLayer class]]) {
        if (self.bounds.size.width >= 80 && self.bounds.size.height >= 80) {
            [[L3DVideoHookManager shared] registerEAGLLayer:(CAEAGLLayer *)self];
        }
        if ([L3DEngine shared].isActive) {
            [[L3DVideoHookManager shared] scheduleMaintenanceForLayer:self];
        }
    } else if ([self isKindOfClass:[AVPlayerLayer class]] ||
               [self isKindOfClass:[AVSampleBufferDisplayLayer class]]) {
        if (!L3DIsOwnKeepAwakeLayer(self) && [L3DEngine shared].isActive) {
            [[L3DVideoHookManager shared] scheduleMaintenanceForLayer:self];
        }
    }
}

// MARK: - 1. AVPlayerLayer & AVPlayer Hooks

static IMP orig_setPlayer = NULL;
static void swizzled_setPlayer(AVPlayerLayer *self, SEL _cmd, AVPlayer *player) {
    ((void (*)(id, SEL, AVPlayer *))orig_setPlayer)(self, _cmd, player);
    if (L3DIsOwnKeepAwakeLayer(self)) return;
    if (player) {
        if (!L3DIsOwnKeepAwakeLayer(player)) {
            [[L3DVideoHookManager shared] registerPlayerLayer:self];
        }
    } else {
        // Player detached -> immediately hide any 3D overlay on this AVPlayerLayer.
        if (objc_getAssociatedObject(self, kL3DVideoOverlayKey) != nil) {
            [[L3DVideoHookManager shared] hideOverlayForOwnerLayer:self];
        }
    }
}

static IMP orig_replaceCurrentItem = NULL;
static void swizzled_replaceCurrentItem(AVPlayer *self, SEL _cmd, AVPlayerItem *item) {
    ((void (*)(id, SEL, AVPlayerItem *))orig_replaceCurrentItem)(self, _cmd, item);
    if (item && !L3DIsOwnKeepAwakeLayer(self) && [L3DEngine shared].isActive) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([L3DEngine shared].isActive) {
                [[L3DVideoHookManager shared] attachOutputIfNeededForPlayer:self];
            }
        });
    }
}

// MARK: - 2. AVSampleBufferDisplayLayer Hook (Moonlight H.264/HEVC/AV1 + KSPlayer + VideoToolbox!)

static BOOL L3DIsMoonlightHostApp(void) {
    if (NSClassFromString(@"VideoDecoderRenderer") != nil) {
        return YES;
    }
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    return (bid != nil && [bid localizedCaseInsensitiveContainsString:@"moonlight"]);
}

static IMP orig_sbdlStatus = NULL;
static AVQueuedSampleBufferRenderingStatus swizzled_sbdlStatus(AVSampleBufferDisplayLayer *self, SEL _cmd) {
    if ([L3DEngine shared].isActive) {
        L3DLayerIDRState *idrState = objc_getAssociatedObject(self, kL3DLayerIDRStateKey);
        if (idrState &&
            idrState->pendingIDR.load(std::memory_order_acquire) &&
            idrState->pendingIDR.exchange(false, std::memory_order_acq_rel)) {
            if (L3DIsMoonlightHostApp()) {
                L3DDiagLog(@"One-shot IDR request triggered via AVSampleBufferDisplayLayer.status (%p)", self);
                return AVQueuedSampleBufferRenderingStatusFailed;
            }
        }
    }
    return ((AVQueuedSampleBufferRenderingStatus (*)(id, SEL))orig_sbdlStatus)(self, _cmd);
}

static void L3DHandleSampleBufferForLayer(CMSampleBufferRef sampleBuffer, AVSampleBufferDisplayLayer *ownerLayer, NSString *backend) {
    if (!sampleBuffer || !ownerLayer || ![L3DEngine shared].isActive) return;

    CVImageBufferRef imgBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (imgBuf && CFGetTypeID(imgBuf) == CVPixelBufferGetTypeID()) {
        // Path A: Already-decoded CVPixelBuffer (KSPlayer / local VideoToolbox)
        L3DVideoHookManager *mgr = [L3DVideoHookManager shared];
        L3DAtomicBusyFlag *busyFlag = [mgr busyFlagForOwner:ownerLayer];
        bool expected = false;
        if (!busyFlag->busy.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
            return;
        }
        CVPixelBufferRef pb = (CVPixelBufferRef)imgBuf;
        CVPixelBufferRetain(pb);
        dispatch_async(dispatch_get_main_queue(), ^{
            [mgr renderPixelBuffer:pb
                    ontoOwnerLayer:ownerLayer
                       orientation:kCGImagePropertyOrientationUp
                           backend:backend
                        completion:^{
                busyFlag->busy.store(false, std::memory_order_release);
            }];
            CVPixelBufferRelease(pb);
        });
    } else {
        // Path B: Compressed H.264 / HEVC / AV1 CMSampleBufferRef (Moonlight!)
        [[L3DVideoHookManager shared] enqueueCompressedSampleBuffer:sampleBuffer
                                                     ontoOwnerLayer:ownerLayer
                                                            backend:backend];
    }
}

static __thread BOOL tlsInSBDLEnqueue = NO;

static IMP orig_enqueueSampleBuffer = NULL;
static void swizzled_enqueueSampleBuffer(AVSampleBufferDisplayLayer *self, SEL _cmd, CMSampleBufferRef sampleBuffer) {
    tlsInSBDLEnqueue = YES;
    ((void (*)(id, SEL, CMSampleBufferRef))orig_enqueueSampleBuffer)(self, _cmd, sampleBuffer);
    tlsInSBDLEnqueue = NO;
    [[L3DEngine shared] noteSynthesizableSurfaceActivity];
    L3DHandleSampleBufferForLayer(sampleBuffer, self, @"SampleBuffer");
}

// MARK: - 2b. AVSampleBufferVideoRenderer Hook (iOS 17+ VideoToolbox)

static IMP orig_sampleBufferRenderer = NULL;
static id swizzled_sampleBufferRenderer(AVSampleBufferDisplayLayer *self, SEL _cmd) {
    id renderer = ((id (*)(id, SEL))orig_sampleBufferRenderer)(self, _cmd);
    if (renderer) {
        objc_setAssociatedObject(renderer, kL3DRendererOwnerLayerKey, [L3DWeakBox boxWithValue:self], OBJC_ASSOCIATION_RETAIN);
    }
    return renderer;
}

static IMP orig_rendererEnqueueSampleBuffer = NULL;
static void swizzled_rendererEnqueueSampleBuffer(id self, SEL _cmd, CMSampleBufferRef sampleBuffer) {
    ((void (*)(id, SEL, CMSampleBufferRef))orig_rendererEnqueueSampleBuffer)(self, _cmd, sampleBuffer);
    if (tlsInSBDLEnqueue) return; // Prevent double-decoding when AVSampleBufferDisplayLayer forwards to renderer!
    if (!sampleBuffer) return;
    [[L3DEngine shared] noteSynthesizableSurfaceActivity];
    if (![L3DEngine shared].isActive) return;

    L3DWeakBox *box = objc_getAssociatedObject(self, kL3DRendererOwnerLayerKey);
    AVSampleBufferDisplayLayer *ownerLayer = [box isKindOfClass:[L3DWeakBox class]] ? (AVSampleBufferDisplayLayer *)box.value : nil;
    if (!ownerLayer) {
        [[L3DVideoHookManager shared] scanAllWindowsForVideoLayers];
        return;
    }
    L3DHandleSampleBufferForLayer(sampleBuffer, ownerLayer, @"SampleBufferRenderer");
}

// MARK: - 3. OpenGL ES (CAEAGLLayer / EAGLContext) Hook

static IMP orig_renderbufferStorage = NULL;
static BOOL swizzled_renderbufferStorage(EAGLContext *self, SEL _cmd, NSUInteger target, id<EAGLDrawable> drawable) {
    BOOL ok = ((BOOL (*)(id, SEL, NSUInteger, id<EAGLDrawable>))orig_renderbufferStorage)(self, _cmd, target, drawable);
    if (drawable == nil) {
        objc_setAssociatedObject(self, kL3DEAGLLayerKey, nil, OBJC_ASSOCIATION_RETAIN);
    } else if (ok && [(id)drawable isKindOfClass:[CAEAGLLayer class]]) {
        CAEAGLLayer *glLayer = (CAEAGLLayer *)drawable;
        objc_setAssociatedObject(self, kL3DEAGLLayerKey, [L3DWeakBox boxWithValue:glLayer], OBJC_ASSOCIATION_RETAIN);
        [[L3DVideoHookManager shared] registerEAGLLayer:glLayer];
    }
    return ok;
}

static void L3DCaptureCurrentRenderbuffer(EAGLContext *ctx, NSUInteger target) {
    if (!ctx || target != (NSUInteger)GL_RENDERBUFFER || [EAGLContext currentContext] != ctx) return;
    if (![L3DEngine shared].isActive) return;

    L3DSourceFormat srcFmt = [L3DEngine shared].sourceFormat;
    double now = CACurrentMediaTime();
    if (srcFmt == L3DSourceFormat2D) {
        double prev = gLastGLCaptureTime.load(std::memory_order_relaxed);
        // Lock cleanly to 30 Hz on 60Hz displays ONLY in AI 2D->3D mode (1/33s avoids beat-skipping to 20fps!)
        if ((now - prev) < (1.0 / 33.0)) return;
    }

    uint64_t token = gGLInFlightGate.tryAcquire(now, 0.5);
    if (token == 0) return;

    GLint w = 0, h = 0, rbId = 0;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &rbId);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &w);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &h);

    if (rbId == 0 || w < 120 || h < 120 || w > 4096 || h > 4096) {
        gGLInFlightGate.release(token);
        return;
    }

    [[L3DEngine shared] noteSynthesizableSurfaceActivity];

    L3DWeakBox *prefBox = objc_getAssociatedObject(ctx, kL3DEAGLLayerKey);
    CAEAGLLayer *preferred = [prefBox isKindOfClass:[L3DWeakBox class]] ? (CAEAGLLayer *)prefBox.value : nil;
    CAEAGLLayer *glLayer = [[L3DVideoHookManager shared] bestVisibleEAGLLayerMatchingWidth:w height:h preferred:preferred];
    if (!glLayer) {
        gGLInFlightGate.release(token);
        return;
    }

    gLastGLCaptureTime.store(now, std::memory_order_relaxed);

    BOOL isES3 = (ctx.API >= kEAGLRenderingAPIOpenGLES3);
    GLint prevDrawFBO = 0, prevReadFBO = 0;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &prevDrawFBO);
    if (isES3) {
        glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &prevReadFBO);
    } else {
        prevReadFBO = prevDrawFBO;
    }
    GLboolean prevScissor = glIsEnabled(GL_SCISSOR_TEST);
    GLboolean prevColorMask[4] = {GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE};
    glGetBooleanv(GL_COLOR_WRITEMASK, prevColorMask);
    GLint prevPackAlign = 4;
    glGetIntegerv(GL_PACK_ALIGNMENT, &prevPackAlign);
    GLint prevPackRowLen = 0, prevPackSkipPixels = 0, prevPackSkipRows = 0, prevPackBuf = 0, prevReadBuf = GL_COLOR_ATTACHMENT0;
    if (isES3) {
        glGetIntegerv(GL_PACK_ROW_LENGTH, &prevPackRowLen);
        glGetIntegerv(GL_PACK_SKIP_PIXELS, &prevPackSkipPixels);
        glGetIntegerv(GL_PACK_SKIP_ROWS, &prevPackSkipRows);
        glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &prevPackBuf);
        glGetIntegerv(GL_READ_BUFFER, &prevReadBuf);
    }

    // CRITICAL iOS EAGL ANTI-FREEZE FIX (e.g. lilite vertical short-video feed):
    // Leaving a CAEAGLLayer-backed renderbuffer attached to a secondary FBO pins its CoreAnimation
    // drawable storage and permanently freezes the host player on Video #1 even after 3D is turned OFF!
    // 1) Prefer reading directly from prevDrawFBO if rbId is ALREADY its GL_COLOR_ATTACHMENT0.
    // 2) Otherwise temporarily attach rbId to readFBO and ALWAYS detach (0) before restoring state!
    GLuint srcReadFBO = 0;
    GLuint tempReadFBO = 0;
    BOOL attachedToTempReadFBO = NO;

    if (prevDrawFBO != 0) {
        GLint attType = GL_NONE, attName = 0;
        glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                                              GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &attType);
        if (attType == GL_RENDERBUFFER) {
            glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                                                  GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &attName);
            if (attName == rbId) {
                srcReadFBO = (GLuint)prevDrawFBO;
            }
        }
    }

    if (srcReadFBO == 0) {
        NSNumber *fboNum = objc_getAssociatedObject(ctx, kL3DReadFBOKey);
        tempReadFBO = fboNum ? (GLuint)fboNum.unsignedIntValue : 0;
        if (tempReadFBO == 0) {
            glGenFramebuffers(1, &tempReadFBO);
            objc_setAssociatedObject(ctx, kL3DReadFBOKey, @(tempReadFBO), OBJC_ASSOCIATION_RETAIN);
        }
        glBindFramebuffer(GL_FRAMEBUFFER, tempReadFBO);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, (GLuint)rbId);
        attachedToTempReadFBO = YES;
        srcReadFBO = tempReadFBO;
    } else {
        glBindFramebuffer(GL_FRAMEBUFFER, srcReadFBO);
    }

    // Query srcReadFBO's own GL_READ_BUFFER AFTER binding srcReadFBO so we restore it accurately (including GL_NONE).
    GLint srcPrevReadBuf = GL_COLOR_ATTACHMENT0;
    BOOL hasSrcPrevReadBuf = NO;
    if (isES3 && !attachedToTempReadFBO && srcReadFBO != 0) {
        glGetIntegerv(GL_READ_BUFFER, &srcPrevReadBuf);
        hasSrcPrevReadBuf = YES;
    }

    id<MTLTexture> uploadTex = nil;
    L3DGLInteropSlot *uploadSlot = nil;
    BOOL zeroCopyWaitFailed = NO;
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
        // Allow up to 2560 zero-copy GL capture for native 3D SBS/TB/VR; cap at 1280 (960 in AI 2D->3D).
        GLint zeroCopyMaxDim = (srcFmt == L3DSourceFormat2D) ? 960 : 2560;
        GLint capW = w;
        GLint capH = h;
        if (w > zeroCopyMaxDim || h > zeroCopyMaxDim) {
            double sc = (double)zeroCopyMaxDim / (double)MAX(w, h);
            capW = MAX(64, ((GLint)round(w * sc)) & ~1);
            capH = MAX(64, ((GLint)round(h * sc)) & ~1);
        }

        // FAST PATH (ES3): Zero-Copy GPU glBlitFramebuffer -> IOSurface CVPixelBuffer -> Metal MTLTexture!
        if (isES3) {
            id<MTLDevice> mtlDev = [L3DVideoHookManager shared].device;
            L3DGLInteropRing *ring = objc_getAssociatedObject(ctx, kL3DGLInteropRingKey);
            if (!ring && mtlDev) {
                ring = [[L3DGLInteropRing alloc] init];
                ring.slots = [NSMutableArray arrayWithCapacity:3];
                ring.verifiedZeroCopy = NO;
                CVOpenGLESTextureCacheRef gCache = NULL;
                CVMetalTextureCacheRef mCache = NULL;
                CVReturn gr = CVOpenGLESTextureCacheCreate(kCFAllocatorDefault, NULL, ctx, NULL, &gCache);
                CVReturn mr = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, mtlDev, NULL, &mCache);
                if (gr == kCVReturnSuccess && mr == kCVReturnSuccess && gCache && mCache) {
                    ring.glCache = gCache;
                    ring.mtlCache = mCache;
                } else {
                    if (gCache) CFRelease(gCache);
                    if (mCache) CFRelease(mCache);
                    ring.disabled = YES;
                }
                objc_setAssociatedObject(ctx, kL3DGLInteropRingKey, ring, OBJC_ASSOCIATION_RETAIN);
            }

            if (ring && !ring.disabled && ring.glCache && ring.mtlCache) {
                if (ring.width != capW || ring.height != capH || ring.slots.count < 3) {
                    [ring deleteFBOsOnCurrentContext];
                    ring.width = capW;
                    ring.height = capH;
                    ring.nextIndex = 0;
                    ring.verifiedZeroCopy = NO;

                    GLint prevTex2D = 0;
                    glGetIntegerv(GL_TEXTURE_BINDING_2D, &prevTex2D);
                    NSDictionary *pbAttrs = @{
                        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
                        (id)kCVPixelBufferOpenGLESCompatibilityKey: @YES,
                        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
                    };
                    BOOL allOK = YES;
                    for (int i = 0; i < 3; i++) {
                        CVPixelBufferRef pb = NULL;
                        CVOpenGLESTextureRef gTex = NULL;
                        CVMetalTextureRef mTex = NULL;
                        if (CVPixelBufferCreate(kCFAllocatorDefault, (size_t)capW, (size_t)capH,
                                                kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)pbAttrs, &pb) != kCVReturnSuccess || !pb) {
                            allOK = NO; break;
                        }
                        if (CVOpenGLESTextureCacheCreateTextureFromImage(kCFAllocatorDefault, ring.glCache, pb, NULL,
                                                                         GL_TEXTURE_2D, GL_RGBA, capW, capH,
                                                                         GL_BGRA_EXT, GL_UNSIGNED_BYTE, 0, &gTex) != kCVReturnSuccess || !gTex) {
                            CVPixelBufferRelease(pb);
                            allOK = NO; break;
                        }
                        if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, ring.mtlCache, pb, NULL,
                                                                      MTLPixelFormatBGRA8Unorm, (size_t)capW, (size_t)capH, 0, &mTex) != kCVReturnSuccess || !mTex) {
                            CFRelease(gTex);
                            CVPixelBufferRelease(pb);
                            allOK = NO; break;
                        }
                        GLuint texName = CVOpenGLESTextureGetName(gTex);
                        glBindTexture(GL_TEXTURE_2D, texName);
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);

                        GLuint fbo = 0;
                        glGenFramebuffers(1, &fbo);
                        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
                        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texName, 0);
                        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
                            glDeleteFramebuffers(1, &fbo);
                            CFRelease(mTex);
                            CFRelease(gTex);
                            CVPixelBufferRelease(pb);
                            allOK = NO; break;
                        }
                        L3DGLInteropSlot *slot = [[L3DGLInteropSlot alloc] init];
                        slot.pixelBuffer = pb;
                        slot.glTexRef = gTex;
                        slot.mtlTexRef = mTex;
                        slot.metalTexture = CVMetalTextureGetTexture(mTex);
                        slot.fbo = fbo;
                        slot.glTexName = texName;
                        [ring.slots addObject:slot];
                    }
                    glBindTexture(GL_TEXTURE_2D, (GLuint)prevTex2D);
                    if (!allOK) {
                        [ring deleteFBOsOnCurrentContext];
                        ring.disabled = YES;
                        L3DDiagLog(@"GL->Metal zero-copy interop unavailable for %dx%d -> fallback to glReadPixels", capW, capH);
                    }
                }

                if (!ring.disabled && ring.slots.count > 0) {
                    L3DGLInteropSlot *slot = ring.slots[ring.nextIndex % ring.slots.count];
                    ring.nextIndex = (ring.nextIndex + 1) % ring.slots.count;
                    if (prevScissor) glDisable(GL_SCISSOR_TEST);
                    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                    glBindFramebuffer(GL_READ_FRAMEBUFFER, srcReadFBO);
                    glReadBuffer(GL_COLOR_ATTACHMENT0);
                    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, slot.fbo);

                    if (!ring.verifiedZeroCopy) {
                        while (glGetError() != GL_NO_ERROR) {}
                    }
                    // Hardware Y-flip + downscale + RGBA->BGRA directly into Metal-shared IOSurface (<0.2ms!)
                    glBlitFramebuffer(0, h, w, 0, 0, 0, capW, capH, GL_COLOR_BUFFER_BIT, GL_LINEAR);
                    GLenum blitErr = ring.verifiedZeroCopy ? GL_NO_ERROR : glGetError();
                    if (blitErr == GL_NO_ERROR) {
                        // Fence wait guarantees IOSurface writes are coherent before Metal reads on its queue
                        BOOL syncOK = NO;
                        GLsync sync = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
                        if (sync) {
                            GLenum waitRes = glClientWaitSync(sync, GL_SYNC_FLUSH_COMMANDS_BIT, 50000000ULL);
                            glDeleteSync(sync);
                            syncOK = (waitRes == GL_ALREADY_SIGNALED || waitRes == GL_CONDITION_SATISFIED);
                        } else {
                            glFinish();
                            syncOK = YES;
                        }
                        if (syncOK) {
                            uploadTex = slot.metalTexture;
                            uploadSlot = slot;
                            if (!ring.verifiedZeroCopy) {
                                ring.verifiedZeroCopy = YES;
                                L3DDiagLog(@"GL->Metal zero-copy interop ACTIVE: %dx%d -> %dx%d", w, h, capW, capH);
                            }
                        } else {
                            zeroCopyWaitFailed = YES;
                            L3DDiagLog(@"GL->Metal zero-copy fence wait failed/timed out -> skipping frame");
                        }
                    } else {
                        [ring deleteFBOsOnCurrentContext];
                        ring.disabled = YES;
                        L3DDiagLog(@"GL->Metal zero-copy blit failed (err=0x%x) -> fallback to glReadPixels", (unsigned)blitErr);
                    }
                }
            }
        }

        // FALLBACK PATH (ES2 or if interop unavailable): downscale + thread-safe glReadPixels
        if (!uploadTex && !zeroCopyWaitFailed) {
            GLint fallbackMaxDim = (srcFmt == L3DSourceFormat2D) ? 960 : 1280;
            GLint fbCapW = w;
            GLint fbCapH = h;
            BOOL readingFromDownFBO = NO;
            if (isES3 && (w > fallbackMaxDim || h > fallbackMaxDim)) {
                double sc = (double)fallbackMaxDim / (double)MAX(w, h);
                GLint targetW = MAX(64, ((GLint)round(w * sc)) & ~1);
                GLint targetH = MAX(64, ((GLint)round(h * sc)) & ~1);

                GLuint downFBO = (GLuint)[objc_getAssociatedObject(ctx, kL3DDownFBOKey) unsignedIntValue];
                GLuint downRB = (GLuint)[objc_getAssociatedObject(ctx, kL3DDownRBKey) unsignedIntValue];
                NSValue *prevSzVal = objc_getAssociatedObject(ctx, kL3DDownSizeKey);
                CGSize prevSz = prevSzVal ? prevSzVal.CGSizeValue : CGSizeZero;

                if (downFBO == 0) {
                    glGenFramebuffers(1, &downFBO);
                    objc_setAssociatedObject(ctx, kL3DDownFBOKey, @(downFBO), OBJC_ASSOCIATION_RETAIN);
                }
                if (downRB == 0) {
                    glGenRenderbuffers(1, &downRB);
                    objc_setAssociatedObject(ctx, kL3DDownRBKey, @(downRB), OBJC_ASSOCIATION_RETAIN);
                }
                if ((GLint)prevSz.width != targetW || (GLint)prevSz.height != targetH) {
                    glBindRenderbuffer(GL_RENDERBUFFER, downRB);
                    glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, targetW, targetH);
                    glBindFramebuffer(GL_FRAMEBUFFER, downFBO);
                    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, downRB);
                    glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)rbId);
                    objc_setAssociatedObject(ctx, kL3DDownSizeKey, [NSValue valueWithCGSize:CGSizeMake(targetW, targetH)], OBJC_ASSOCIATION_RETAIN);
                } else {
                    glBindFramebuffer(GL_FRAMEBUFFER, downFBO);
                }

                if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
                    if (prevScissor) glDisable(GL_SCISSOR_TEST);
                    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                    glBindFramebuffer(GL_READ_FRAMEBUFFER, srcReadFBO);
                    glReadBuffer(GL_COLOR_ATTACHMENT0);
                    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, downFBO);
                    glBlitFramebuffer(0, 0, w, h, 0, 0, targetW, targetH, GL_COLOR_BUFFER_BIT, GL_LINEAR);
                    glBindFramebuffer(GL_FRAMEBUFFER, downFBO);
                    fbCapW = targetW;
                    fbCapH = targetH;
                    readingFromDownFBO = YES;
                } else {
                    glBindFramebuffer(GL_FRAMEBUFFER, srcReadFBO);
                }
            } else {
                glBindFramebuffer(GL_FRAMEBUFFER, srcReadFBO);
            }

            size_t rowBytes = (size_t)fbCapW * 4;
            size_t totalBytes = rowBytes * (size_t)fbCapH;

            std::lock_guard<std::mutex> readLock(gGLReadbackMutex);
            if (gGLRawBuf.size() < totalBytes) gGLRawBuf.resize(totalBytes);
            if (gGLFlipBuf.size() < totalBytes) gGLFlipBuf.resize(totalBytes);

            glPixelStorei(GL_PACK_ALIGNMENT, 1);
            if (isES3) {
                if (prevPackRowLen != 0) glPixelStorei(GL_PACK_ROW_LENGTH, 0);
                if (prevPackSkipPixels != 0) glPixelStorei(GL_PACK_SKIP_PIXELS, 0);
                if (prevPackSkipRows != 0) glPixelStorei(GL_PACK_SKIP_ROWS, 0);
                if (prevPackBuf != 0) glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
                glReadBuffer(GL_COLOR_ATTACHMENT0);
            }

            BOOL readAsBGRA = NO;
            if (!readingFromDownFBO) {
                int bgraMode = gGLBgRaSupport.load(std::memory_order_relaxed);
                if (bgraMode >= 0) {
                    while (glGetError() != GL_NO_ERROR) {}
                    glReadPixels(0, 0, fbCapW, fbCapH, GL_BGRA_EXT, GL_UNSIGNED_BYTE, gGLRawBuf.data());
                    if (glGetError() == GL_NO_ERROR) {
                        if (bgraMode == 0) gGLBgRaSupport.store(1, std::memory_order_relaxed);
                        readAsBGRA = YES;
                    } else {
                        gGLBgRaSupport.store(-1, std::memory_order_relaxed);
                    }
                }
            }
            if (!readAsBGRA) {
                glReadPixels(0, 0, fbCapW, fbCapH, GL_RGBA, GL_UNSIGNED_BYTE, gGLRawBuf.data());
            }

            for (GLint y = 0; y < fbCapH; y++) {
                const uint8_t *srcRow = gGLRawBuf.data() + (size_t)(fbCapH - 1 - y) * rowBytes;
                uint8_t *dstRow = gGLFlipBuf.data() + (size_t)y * rowBytes;
                if (readAsBGRA) {
                    memcpy(dstRow, srcRow, rowBytes);
                } else {
                    const uint32_t *s32 = (const uint32_t *)srcRow;
                    uint32_t *d32 = (uint32_t *)dstRow;
                    for (GLint x = 0; x < fbCapW; x++) {
                        uint32_t px = s32[x];
                        d32[x] = (px & 0xFF00FF00u) | ((px & 0x00FF0000u) >> 16) | ((px & 0x000000FFu) << 16);
                    }
                }
            }

            uploadTex = [[L3DVideoHookManager shared] reusableTextureForOwner:glLayer
                                                                        width:(NSUInteger)fbCapW
                                                                       height:(NSUInteger)fbCapH
                                                                       format:MTLPixelFormatBGRA8Unorm];
            if (uploadTex) {
                [uploadTex replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)fbCapW, (NSUInteger)fbCapH)
                             mipmapLevel:0
                               withBytes:gGLFlipBuf.data()
                             bytesPerRow:rowBytes];
            }
        }
    }

    // ALWAYS detach CAEAGLLayer's renderbuffer from our temp FBO so EAGL can freely recycle drawables!
    if (attachedToTempReadFBO && tempReadFBO != 0) {
        glBindFramebuffer(GL_FRAMEBUFFER, tempReadFBO);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, 0);
    }

    // Restore EVERY OpenGL ES 2/3 state bit we touched (including srcReadFBO's GL_READ_BUFFER & GL_NONE)!
    glPixelStorei(GL_PACK_ALIGNMENT, prevPackAlign);
    glColorMask(prevColorMask[0], prevColorMask[1], prevColorMask[2], prevColorMask[3]);
    if (isES3) {
        if (prevPackRowLen != 0) glPixelStorei(GL_PACK_ROW_LENGTH, prevPackRowLen);
        if (prevPackSkipPixels != 0) glPixelStorei(GL_PACK_SKIP_PIXELS, prevPackSkipPixels);
        if (prevPackSkipRows != 0) glPixelStorei(GL_PACK_SKIP_ROWS, prevPackSkipRows);
        if (prevPackBuf != 0) glBindBuffer(GL_PIXEL_PACK_BUFFER, (GLuint)prevPackBuf);
    }
    if (prevScissor) {
        glEnable(GL_SCISSOR_TEST);
    } else {
        glDisable(GL_SCISSOR_TEST);
    }
    glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)rbId);
    if (isES3) {
        if (hasSrcPrevReadBuf) {
            glBindFramebuffer(GL_READ_FRAMEBUFFER, srcReadFBO);
            glReadBuffer((GLenum)srcPrevReadBuf);
        }
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)prevDrawFBO);
        glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)prevReadFBO);
        if (prevReadFBO != 0 && (!hasSrcPrevReadBuf || (GLuint)prevReadFBO != srcReadFBO)) {
            glReadBuffer((GLenum)prevReadBuf);
        }
    } else {
        glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)prevDrawFBO);
    }
    while (glGetError() != GL_NO_ERROR) {}

    if (uploadTex) {
        [[L3DVideoHookManager shared] submitGLTexture:uploadTex
                                        keepAliveSlot:uploadSlot
                                       ontoOwnerLayer:glLayer
                                                token:token];
    } else {
        gGLInFlightGate.release(token);
    }
}

static void L3DNoteGLContextPresented(EAGLContext *ctx) {
    L3DWeakBox *box = objc_getAssociatedObject(ctx, kL3DEAGLLayerKey);
    CAEAGLLayer *glLayer = [box isKindOfClass:[L3DWeakBox class]] ? (CAEAGLLayer *)box.value : nil;
    if (glLayer) {
        [[L3DEngine shared] noteSynthesizableSurfaceActivity];
        L3DOverlayGeometryCache *cache = [[L3DVideoHookManager shared] geometryCacheForOwner:glLayer];
        CFTimeInterval now = CACurrentMediaTime();
        [cache update:^(L3DOverlayGeomSnapshot *s) {
            s->lastPresentTime = now;
        }];
    }
}

static IMP orig_presentRenderbuffer = NULL;
static BOOL swizzled_presentRenderbuffer(EAGLContext *self, SEL _cmd, NSUInteger target) {
    L3DNoteGLContextPresented(self);
    if ([L3DEngine shared].isActive) {
        L3DCaptureCurrentRenderbuffer(self, target);
    }
    return ((BOOL (*)(id, SEL, NSUInteger))orig_presentRenderbuffer)(self, _cmd, target);
}

static IMP orig_presentRenderbufferAtTime = NULL;
static BOOL swizzled_presentRenderbufferAtTime(EAGLContext *self, SEL _cmd, NSUInteger target, CFTimeInterval time) {
    L3DNoteGLContextPresented(self);
    if ([L3DEngine shared].isActive) {
        L3DCaptureCurrentRenderbuffer(self, target);
    }
    return ((BOOL (*)(id, SEL, NSUInteger, CFTimeInterval))orig_presentRenderbufferAtTime)(self, _cmd, target, time);
}

static IMP orig_presentRenderbufferAfterMin = NULL;
static BOOL swizzled_presentRenderbufferAfterMin(EAGLContext *self, SEL _cmd, NSUInteger target, CFTimeInterval dur) {
    L3DNoteGLContextPresented(self);
    if ([L3DEngine shared].isActive) {
        L3DCaptureCurrentRenderbuffer(self, target);
    }
    return ((BOOL (*)(id, SEL, NSUInteger, CFTimeInterval))orig_presentRenderbufferAfterMin)(self, _cmd, target, dur);
}

void L3DHideAllVideoOverlays(void) {
    [[L3DVideoHookManager shared] hideAllOverlaysNow];
}

void L3DDrainVideoHookQueues(void (^completion)(void)) {
    L3DVideoHookManager *mgr = [L3DVideoHookManager shared];
    auto pauseOnMain = ^{
        mgr.displayLink.paused = YES;
        [mgr.overlayMaintenanceTimer invalidate];
        mgr.overlayMaintenanceTimer = nil;
        [mgr hideAllOverlaysNow];
    };
    if ([NSThread isMainThread]) {
        pauseOnMain();
    } else {
        dispatch_sync(dispatch_get_main_queue(), pauseOnMain);
    }
    dispatch_async(mgr.vtDecodeQueue, ^{
        [mgr teardownVTSessionLocked];
        dispatch_async(dispatch_get_main_queue(), ^{
            dispatch_async(mgr.renderQueue, ^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    [mgr hideAllOverlaysNow];
                    if (completion) completion();
                });
            });
        });
    });
}

static BOOL L3DIsCALayerVisibleOnScreen(CALayer *lay) {
    return L3DComputeLayerOnScreenInfo(lay, NULL, NULL, NULL);
}

BOOL L3DHasVisibleVideoSurface(void) {
    if (![NSThread isMainThread]) return NO;
    L3DVideoHookManager *mgr = [L3DVideoHookManager shared];
    [mgr.layerTableLock lock];
    NSArray<AVPlayerLayer *> *pls = mgr.playerLayers.allObjects;
    NSArray<CAEAGLLayer *> *glLayers = mgr.trackedEAGLLayers.allObjects;
    NSArray<CALayer *> *owners = mgr.allOverlayOwners.allObjects;
    [mgr.layerTableLock unlock];

    for (AVPlayerLayer *pl in pls) {
        if (L3DIsOwnKeepAwakeLayer(pl)) continue;
        if (L3DIsCALayerVisibleOnScreen(pl) && pl.player && pl.player.currentItem) {
            return YES;
        }
    }
    for (CAEAGLLayer *gl in glLayers) {
        if (L3DIsCALayerVisibleOnScreen(gl)) return YES;
    }
    for (CALayer *own in owners) {
        if (L3DIsCALayerVisibleOnScreen(own)) return YES;
    }
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)s).windows) {
                if (w.hidden) continue;
                NSMutableArray<CALayer *> *stack = [NSMutableArray arrayWithObject:w.layer];
                while (stack.count > 0) {
                    CALayer *cur = stack.lastObject;
                    [stack removeLastObject];
                    if (cur.hidden || cur.opacity <= 0.01f) continue;
                    if (([cur isKindOfClass:[AVPlayerLayer class]] ||
                         [cur isKindOfClass:[AVSampleBufferDisplayLayer class]] ||
                         [cur isKindOfClass:[CAEAGLLayer class]]) &&
                        !L3DIsOwnKeepAwakeLayer(cur) &&
                        cur.bounds.size.width >= 80 && cur.bounds.size.height >= 80) {
                        return YES;
                    }
                    if (cur.sublayers.count > 0) {
                        [stack addObjectsFromArray:cur.sublayers];
                    }
                }
            }
        }
    }
    return NO;
}

BOOL L3DHasActivePlayingAVPlayer(void) {
    if (![NSThread isMainThread]) return NO;
    L3DVideoHookManager *mgr = [L3DVideoHookManager shared];
    [mgr.layerTableLock lock];
    NSArray<AVPlayerLayer *> *pls = mgr.playerLayers.allObjects;
    [mgr.layerTableLock unlock];
    for (AVPlayerLayer *pl in pls) {
        if (L3DIsOwnKeepAwakeLayer(pl)) continue;
        AVPlayer *p = pl.player;
        if (p && !L3DIsOwnKeepAwakeLayer(p) && p.rate > 0.01f && p.preventsDisplaySleepDuringVideoPlayback) {
            return YES;
        }
    }
    return NO;
}

// MARK: - Install All Video & GL Hooks

void L3DInstallVideoHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // ONLY install ObjC method swizzles + lightweight notification observer here.
        // Do NOT call [L3DVideoHookManager shared] (defers UIScreen/MTLDevice/CIContext out of +constructor).
        Method mCALayout = class_getInstanceMethod([CALayer class], @selector(layoutSublayers));
        if (mCALayout) {
            orig_caLayerLayoutSublayers = method_setImplementation(mCALayout, (IMP)swizzled_caLayerLayoutSublayers);
        }

        Class plCls = [AVPlayerLayer class];
        Method m1 = class_getInstanceMethod(plCls, @selector(setPlayer:));
        if (m1) orig_setPlayer = method_setImplementation(m1, (IMP)swizzled_setPlayer);

        Class pCls = [AVPlayer class];
        Method m3 = class_getInstanceMethod(pCls, @selector(replaceCurrentItemWithPlayerItem:));
        if (m3) orig_replaceCurrentItem = method_setImplementation(m3, (IMP)swizzled_replaceCurrentItem);

        // AVSampleBufferDisplayLayer (Moonlight H.264/HEVC/AV1 + KSPlayer!)
        Class sbCls = [AVSampleBufferDisplayLayer class];
        Method m4 = class_getInstanceMethod(sbCls, @selector(enqueueSampleBuffer:));
        if (m4) orig_enqueueSampleBuffer = method_setImplementation(m4, (IMP)swizzled_enqueueSampleBuffer);

        Method mStatus = class_getInstanceMethod(sbCls, @selector(status));
        if (mStatus) orig_sbdlStatus = method_setImplementation(mStatus, (IMP)swizzled_sbdlStatus);

        if (@available(iOS 17.0, *)) {
            Method mRend = class_getInstanceMethod(sbCls, @selector(sampleBufferRenderer));
            if (mRend) orig_sampleBufferRenderer = method_setImplementation(mRend, (IMP)swizzled_sampleBufferRenderer);

            Class rCls = NSClassFromString(@"AVSampleBufferVideoRenderer");
            if (rCls) {
                Method mREnq = class_getInstanceMethod(rCls, @selector(enqueueSampleBuffer:));
                if (mREnq) orig_rendererEnqueueSampleBuffer = method_setImplementation(mREnq, (IMP)swizzled_rendererEnqueueSampleBuffer);
            }
        }

        // OpenGL ES
        Class eaglCls = [EAGLContext class];
        if (eaglCls) {
            Method mStor = class_getInstanceMethod(eaglCls, @selector(renderbufferStorage:fromDrawable:));
            if (mStor) orig_renderbufferStorage = method_setImplementation(mStor, (IMP)swizzled_renderbufferStorage);
            Method mPres1 = class_getInstanceMethod(eaglCls, @selector(presentRenderbuffer:));
            if (mPres1) orig_presentRenderbuffer = method_setImplementation(mPres1, (IMP)swizzled_presentRenderbuffer);
            Method mPres2 = class_getInstanceMethod(eaglCls, @selector(presentRenderbuffer:atTime:));
            if (mPres2) orig_presentRenderbufferAtTime = method_setImplementation(mPres2, (IMP)swizzled_presentRenderbufferAtTime);
            Method mPres3 = class_getInstanceMethod(eaglCls, @selector(presentRenderbuffer:afterMinimumDuration:));
            if (mPres3) orig_presentRenderbufferAfterMin = method_setImplementation(mPres3, (IMP)swizzled_presentRenderbufferAfterMin);
        }

        [[NSNotificationCenter defaultCenter] addObserverForName:L3DEngineStateDidChangeNotification
                                                          object:nil
                                                           queue:nil
                                                      usingBlock:^(__unused NSNotification *note) {
            [[L3DVideoHookManager shared] refreshActiveState];
        }];

        L3DDiagLog(@"Installed video hooks: AVPlayer + AVSampleBufferDisplayLayer(VT hardware) + OpenGL ES");
    });
}
