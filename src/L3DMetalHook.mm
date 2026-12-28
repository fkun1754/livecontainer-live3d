#import "L3DMetalHook.h"
#import "L3DEngine.h"
#import "L3DPathAndHooks.h"
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <atomic>
#import <cmath>
#import <objc/runtime.h>
#import <os/lock.h>

static const void *kL3DOwnLayerKey = &kL3DOwnLayerKey;
static const void *kL3DCaptureTextureKey = &kL3DCaptureTextureKey;
static const void *kL3DPendingProxyKey = &kL3DPendingProxyKey;
static const void *kL3DMetalGeomCacheKey = &kL3DMetalGeomCacheKey;
static const void *kL3DMetalOverlayKey = &kL3DMetalOverlayKey;
static const void *kL3DMetalCropTexKey = &kL3DMetalCropTexKey;
static const void *kL3DMetalSavedStyleKey = &kL3DMetalSavedStyleKey;

static std::atomic<bool> gMetalRenderInFlight{false};
static std::atomic<double> gMetalRenderStartTime{0.0};
static NSHashTable<CAMetalLayer *> *gTrackedHostMetalLayers = nil;
static NSLock *gTrackedMetalLock = nil;
static NSLock *gCaptureRingLock = nil;
static dispatch_queue_t gMetal3DRenderQueue = nil;
static id<MTLCommandQueue> gFallbackBlitQueue = nil;

static CGColorSpaceRef L3DGetDisplayP3ColorSpace(void) {
    static CGColorSpaceRef cs = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cs = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
        if (!cs) {
            cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        }
    });
    return cs;
}

// Saved host CAMetalLayer presentation properties so disabling 3D restores them cleanly
@interface L3DMetalLayerSavedStyle : NSObject
@property (nonatomic, assign) CGColorSpaceRef origColorspace;
@property (nonatomic, copy, nullable) CALayerContentsFilter origMagFilter;
@property (nonatomic, copy, nullable) CALayerContentsFilter origMinFilter;
@property (nonatomic, assign) BOOL applied3DStyle;
@end

@implementation L3DMetalLayerSavedStyle
- (void)dealloc {
    if (_origColorspace) {
        CGColorSpaceRelease(_origColorspace);
        _origColorspace = NULL;
    }
}
@end

static void L3DApply3DStyleToHostLayerOnMain(CAMetalLayer *layer) {
    if (!layer || L3DIsOwnMetalLayer(layer)) return;
    L3DMetalLayerSavedStyle *saved = objc_getAssociatedObject(layer, kL3DMetalSavedStyleKey);
    if (!saved) {
        saved = [[L3DMetalLayerSavedStyle alloc] init];
        if (layer.colorspace) {
            saved.origColorspace = CGColorSpaceRetain(layer.colorspace);
        }
        saved.origMagFilter = layer.magnificationFilter;
        saved.origMinFilter = layer.minificationFilter;
        saved.applied3DStyle = NO;
        objc_setAssociatedObject(layer, kL3DMetalSavedStyleKey, saved, OBJC_ASSOCIATION_RETAIN);
    }
    CGColorSpaceRef p3 = L3DGetDisplayP3ColorSpace();
    BOOL needStyle = (!saved.applied3DStyle ||
                      (p3 && layer.colorspace != p3) ||
                      ![layer.magnificationFilter isEqualToString:kCAFilterNearest] ||
                      ![layer.minificationFilter isEqualToString:kCAFilterNearest]);
    if (needStyle) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (p3) layer.colorspace = p3;
        layer.magnificationFilter = kCAFilterNearest;
        layer.minificationFilter = kCAFilterNearest;
        [CATransaction commit];
        saved.applied3DStyle = YES;
    }
}

static void L3DRestoreHostLayerStyleOnMain(CAMetalLayer *layer) {
    if (!layer || L3DIsOwnMetalLayer(layer)) return;
    L3DMetalLayerSavedStyle *saved = objc_getAssociatedObject(layer, kL3DMetalSavedStyleKey);
    if (saved && saved.applied3DStyle) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.colorspace = saved.origColorspace;
        if (saved.origMagFilter) layer.magnificationFilter = saved.origMagFilter;
        if (saved.origMinFilter) layer.minificationFilter = saved.origMinFilter;
        [CATransaction commit];
        saved.applied3DStyle = NO;
    }
    CAMetalLayer *ov = objc_getAssociatedObject(layer, kL3DMetalOverlayKey);
    if (ov && !ov.hidden) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        ov.hidden = YES;
        [CATransaction commit];
    }
}

struct L3DMetalGeomSnapshot {
    CGRect rectInWin = CGRectZero;
    CGRect clippedRectInWin = CGRectZero;
    CGRect winBounds = CGRectZero;
    CGRect snappedRectPx = CGRectZero;
    CGRect snappedOverlayFrame = CGRectZero;
    CGFloat nativeScale = 3.0;
    BOOL isValid = NO;
};

@interface L3DMetalLayerGeomCache : NSObject {
    os_unfair_lock _lock;
    L3DMetalGeomSnapshot _snap;
    CFTimeInterval _lastSyncTime;
    std::atomic<bool> _syncScheduled;
}
- (BOOL)getSnapshot:(L3DMetalGeomSnapshot *)outSnap age:(CFTimeInterval *)outAge;
- (void)setSnapshot:(const L3DMetalGeomSnapshot &)snap time:(CFTimeInterval)now;
- (BOOL)tryScheduleSync;
- (void)finishSync;
@end

@implementation L3DMetalLayerGeomCache
- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _lastSyncTime = 0.0;
        _syncScheduled.store(false, std::memory_order_relaxed);
    }
    return self;
}
- (BOOL)getSnapshot:(L3DMetalGeomSnapshot *)outSnap age:(CFTimeInterval *)outAge {
    os_unfair_lock_lock(&_lock);
    BOOL ok = _snap.isValid;
    if (outSnap) *outSnap = _snap;
    if (outAge) *outAge = _snap.isValid ? (CACurrentMediaTime() - _lastSyncTime) : 999.0;
    os_unfair_lock_unlock(&_lock);
    return ok;
}
- (void)setSnapshot:(const L3DMetalGeomSnapshot &)snap time:(CFTimeInterval)now {
    os_unfair_lock_lock(&_lock);
    _snap = snap;
    _lastSyncTime = now;
    os_unfair_lock_unlock(&_lock);
}
- (BOOL)tryScheduleSync {
    bool expected = false;
    return _syncScheduled.compare_exchange_strong(expected, true, std::memory_order_acq_rel) ? YES : NO;
}
- (void)finishSync {
    _syncScheduled.store(false, std::memory_order_release);
}
@end

static L3DMetalGeomSnapshot L3DComputeMetalLayerGeomOnMainThread(CAMetalLayer *layer, CGFloat fallbackScale) {
    L3DMetalGeomSnapshot snap;
    if (!layer) return snap;

    CALayer *cur = layer;
    CALayer *winLayer = nil;
    while (cur) {
        if ([cur.delegate isKindOfClass:[UIWindow class]]) {
            winLayer = cur;
            break;
        }
        cur = cur.superlayer;
    }
    if (!winLayer || winLayer.bounds.size.width < 1.0 || winLayer.bounds.size.height < 1.0) {
        return snap;
    }

    UIWindow *win = (UIWindow *)winLayer.delegate;
    CGFloat nativeScale = (win.screen.nativeScale >= 1.0) ? win.screen.nativeScale : [UIScreen mainScreen].nativeScale;
    if (nativeScale < 1.0) nativeScale = (fallbackScale >= 1.0 ? fallbackScale : 3.0);

    // Use presentationLayer when animating (UI drawer, feed swipe, resize) so 3D alignment tracks live UI position!
    CALayer *srcLayer = layer.presentationLayer ?: layer;
    CALayer *dstWinLayer = winLayer.presentationLayer ?: winLayer;
    CGRect rectInWin = [srcLayer convertRect:srcLayer.bounds toLayer:dstWinLayer];
    if (CGRectIsNull(rectInWin) || CGRectIsInfinite(rectInWin) ||
        !isfinite(rectInWin.origin.x) || !isfinite(rectInWin.origin.y) ||
        !isfinite(rectInWin.size.width) || !isfinite(rectInWin.size.height) ||
        rectInWin.size.width < 2.0 || rectInWin.size.height < 2.0) {
        rectInWin = [layer convertRect:layer.bounds toLayer:winLayer];
    }

    CGRect winBounds = winLayer.bounds;
    CGRect clipped = CGRectIntersection(rectInWin, winBounds);
    if (CGRectIsNull(clipped) || CGRectIsEmpty(clipped) ||
        clipped.size.width < 2.0 || clipped.size.height < 2.0) {
        return snap;
    }

    CGFloat maxWinPxW = MAX(2.0, floor(winBounds.size.width * nativeScale));
    CGFloat maxWinPxH = MAX(2.0, floor(winBounds.size.height * nativeScale));
    CGFloat pxX = MAX(0.0, round(clipped.origin.x * nativeScale));
    CGFloat pxY = MAX(0.0, round(clipped.origin.y * nativeScale));
    CGFloat pxMaxX = MIN(maxWinPxW, round(CGRectGetMaxX(clipped) * nativeScale));
    CGFloat pxMaxY = MIN(maxWinPxH, round(CGRectGetMaxY(clipped) * nativeScale));
    if (pxMaxX - pxX < 2.0 || pxMaxY - pxY < 2.0) {
        return snap;
    }
    CGFloat pxW = pxMaxX - pxX;
    CGFloat pxH = pxMaxY - pxY;

    CGRect snappedRootRect = CGRectMake(pxX / nativeScale, pxY / nativeScale, pxW / nativeScale, pxH / nativeScale);
    CGRect snappedOverlayFrame = [winLayer convertRect:snappedRootRect toLayer:layer];
    if (CGRectIsNull(snappedOverlayFrame) || CGRectIsInfinite(snappedOverlayFrame) ||
        !isfinite(snappedOverlayFrame.origin.x) || !isfinite(snappedOverlayFrame.origin.y) ||
        !isfinite(snappedOverlayFrame.size.width) || !isfinite(snappedOverlayFrame.size.height) ||
        snappedOverlayFrame.size.width < 2.0 || snappedOverlayFrame.size.height < 2.0) {
        snappedOverlayFrame = layer.bounds;
    }

    snap.rectInWin = rectInWin;
    snap.clippedRectInWin = clipped;
    snap.winBounds = winBounds;
    snap.snappedRectPx = CGRectMake(pxX, pxY, pxW, pxH);
    snap.snappedOverlayFrame = snappedOverlayFrame;
    snap.nativeScale = nativeScale;
    snap.isValid = YES;
    return snap;
}

static BOOL L3DShouldUseAlignedOverlay(const L3DMetalGeomSnapshot &geom, NSUInteger texW, NSUInteger texH) {
    if (!geom.isValid || geom.snappedRectPx.size.width < 20.0 || geom.snappedRectPx.size.height < 20.0) {
        return NO;
    }
    CGFloat scale = geom.nativeScale;
    CGFloat winPxW = round(geom.winBounds.size.width * scale);
    CGFloat winPxH = round(geom.winBounds.size.height * scale);

    BOOL overscanned = (geom.rectInWin.origin.x < -0.5 ||
                        geom.rectInWin.origin.y < -0.5 ||
                        CGRectGetMaxX(geom.rectInWin) > geom.winBounds.size.width + 0.5 ||
                        CGRectGetMaxY(geom.rectInWin) > geom.winBounds.size.height + 0.5 ||
                        (CGFloat)texW > winPxW + 1.0 ||
                        (CGFloat)texH > winPxH + 1.0);
    BOOL scaled = (fabs(geom.rectInWin.size.width * scale - (CGFloat)texW) > 1.5 ||
                   fabs(geom.rectInWin.size.height * scale - (CGFloat)texH) > 1.5);
    return (overscanned || scaled);
}

static CAMetalLayer *L3DSyncAlignedOverlayOnMain(CAMetalLayer *hostLayer,
                                                id<MTLDevice> device,
                                                const L3DMetalGeomSnapshot &geom,
                                                BOOL showOverlay) {
    if (!hostLayer) return nil;
    CAMetalLayer *ov = objc_getAssociatedObject(hostLayer, kL3DMetalOverlayKey);
    if (!showOverlay) {
        if (ov && !ov.hidden) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            ov.hidden = YES;
            [CATransaction commit];
        }
        return nil;
    }
    if (!ov && device) {
        ov = [CAMetalLayer layer];
        ov.device = device;
        ov.pixelFormat = MTLPixelFormatBGRA8Unorm;
        CGColorSpaceRef p3 = L3DGetDisplayP3ColorSpace();
        if (p3) ov.colorspace = p3;
        ov.framebufferOnly = NO;
        ov.opaque = YES;
        ov.allowsNextDrawableTimeout = YES;
        ov.magnificationFilter = kCAFilterNearest;
        ov.minificationFilter = kCAFilterNearest;
        ov.zPosition = 9999.0;
        L3DMarkOwnMetalLayer(ov);
        objc_setAssociatedObject(hostLayer, kL3DMetalOverlayKey, ov, OBJC_ASSOCIATION_RETAIN);
    }
    if (!ov) return nil;

    BOOL frameDiff = (fabs(ov.frame.origin.x - geom.snappedOverlayFrame.origin.x) > 0.05 ||
                      fabs(ov.frame.origin.y - geom.snappedOverlayFrame.origin.y) > 0.05 ||
                      fabs(ov.frame.size.width - geom.snappedOverlayFrame.size.width) > 0.05 ||
                      fabs(ov.frame.size.height - geom.snappedOverlayFrame.size.height) > 0.05);
    if (ov.superlayer != hostLayer || ov.hidden || frameDiff || ov.contentsScale != geom.nativeScale) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (ov.superlayer != hostLayer) {
            [hostLayer addSublayer:ov];
        }
        ov.hidden = NO;
        ov.frame = geom.snappedOverlayFrame;
        ov.contentsScale = geom.nativeScale;
        [CATransaction commit];
    }
    return ov;
}

static dispatch_queue_t L3DGetMetalRenderQueue(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        gMetal3DRenderQueue = dispatch_queue_create("com.live3d.metalhook.render", attr);
    });
    return gMetal3DRenderQueue;
}

static id<MTLCommandQueue> L3DGetFallbackBlitQueue(id<MTLDevice> dev) {
    if (!gFallbackBlitQueue || gFallbackBlitQueue.device != dev) {
        gFallbackBlitQueue = [dev newCommandQueue];
    }
    return gFallbackBlitQueue;
}

void L3DMarkOwnMetalLayer(CAMetalLayer *layer) {
    if (!layer) return;
    objc_setAssociatedObject(layer, kL3DOwnLayerKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

BOOL L3DIsOwnMetalLayer(CAMetalLayer *layer) {
    if (!layer) return NO;
    return [objc_getAssociatedObject(layer, kL3DOwnLayerKey) boolValue];
}

// MARK: - L3DProxyDrawable

@interface L3DProxyDrawable : NSObject <CAMetalDrawable> {
    std::atomic<bool> _presented;
}
@property (nonatomic, strong) id<CAMetalDrawable> realDrawable;
@property (nonatomic, weak, nullable) CAMetalLayer *hostLayer;
@property (nonatomic, strong, nullable) CAMetalLayer *alignedOverlay;
@property (nonatomic, strong) id<MTLTexture> captureTexture;
@property (nonatomic, assign) L3DMetalGeomSnapshot capturedGeom;
@property (nonatomic, assign) BOOL useAlignedOverlay;
@property (nonatomic, assign) BOOL capturedIsLandscape;
- (instancetype)initWithRealDrawable:(id<CAMetalDrawable>)real
                           hostLayer:(CAMetalLayer *)hostLayer
                      alignedOverlay:(nullable CAMetalLayer *)alignedOverlay
                      captureTexture:(id<MTLTexture>)capture
                                geom:(const L3DMetalGeomSnapshot &)geom
                   useAlignedOverlay:(BOOL)useAlignedOverlay
                         isLandscape:(BOOL)isLandscape;
- (void)blitFallbackAndPresent;
- (void)renderAndPresentOnBackgroundQueue;
@end

@implementation L3DProxyDrawable

- (instancetype)initWithRealDrawable:(id<CAMetalDrawable>)real
                           hostLayer:(CAMetalLayer *)hostLayer
                      alignedOverlay:(nullable CAMetalLayer *)alignedOverlay
                      captureTexture:(id<MTLTexture>)capture
                                geom:(const L3DMetalGeomSnapshot &)geom
                   useAlignedOverlay:(BOOL)useAlignedOverlay
                         isLandscape:(BOOL)isLandscape {
    self = [super init];
    if (self) {
        _realDrawable = real;
        _hostLayer = hostLayer;
        _alignedOverlay = alignedOverlay;
        _captureTexture = capture;
        _capturedGeom = geom;
        _useAlignedOverlay = useAlignedOverlay;
        _capturedIsLandscape = isLandscape;
        _presented.store(false, std::memory_order_relaxed);
    }
    return self;
}

- (id<MTLTexture>)texture {
    return self.captureTexture;
}

- (CAMetalLayer *)layer {
    return self.realDrawable.layer;
}

- (NSUInteger)drawableID {
    if ([self.realDrawable respondsToSelector:@selector(drawableID)]) {
        return self.realDrawable.drawableID;
    }
    return 0;
}

- (CFTimeInterval)presentedTime {
    if ([self.realDrawable respondsToSelector:@selector(presentedTime)]) {
        return self.realDrawable.presentedTime;
    }
    return 0.0;
}

- (void)addPresentedHandler:(MTLDrawablePresentedHandler)block {
    if ([self.realDrawable respondsToSelector:@selector(addPresentedHandler:)]) {
        [self.realDrawable addPresentedHandler:block];
    }
}

- (void)blitFallbackAndPresent {
    if (_presented.exchange(true, std::memory_order_acq_rel)) return;
    id<MTLTexture> dstTex = self.realDrawable.texture;
    if (!dstTex || !self.captureTexture || self.captureTexture.pixelFormat != dstTex.pixelFormat) {
        [self.realDrawable present];
        return;
    }
    NSUInteger w = MIN(self.captureTexture.width, dstTex.width);
    NSUInteger h = MIN(self.captureTexture.height, dstTex.height);
    if (w == 0 || h == 0) {
        [self.realDrawable present];
        return;
    }
    id<MTLCommandQueue> q = L3DGetFallbackBlitQueue(dstTex.device);
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (!cb || !blit) {
        [self.realDrawable present];
        return;
    }
    [blit copyFromTexture:self.captureTexture
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(w, h, 1)
                toTexture:dstTex
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    [cb presentDrawable:self.realDrawable];
    [cb commit];
}

- (nullable id<MTLTexture>)croppedVisibleCaptureTextureForGeom:(const L3DMetalGeomSnapshot &)geom
                                                        device:(id<MTLDevice>)device {
    id<MTLTexture> src = self.captureTexture;
    if (!src || !device || !geom.isValid ||
        geom.rectInWin.size.width < 1.0 || geom.rectInWin.size.height < 1.0) {
        return src;
    }
    CGFloat u0 = (geom.clippedRectInWin.origin.x - geom.rectInWin.origin.x) / geom.rectInWin.size.width;
    CGFloat v0 = (geom.clippedRectInWin.origin.y - geom.rectInWin.origin.y) / geom.rectInWin.size.height;
    CGFloat u1 = (CGRectGetMaxX(geom.clippedRectInWin) - geom.rectInWin.origin.x) / geom.rectInWin.size.width;
    CGFloat v1 = (CGRectGetMaxY(geom.clippedRectInWin) - geom.rectInWin.origin.y) / geom.rectInWin.size.height;
    u0 = fmax(0.0, fmin(1.0, u0));
    v0 = fmax(0.0, fmin(1.0, v0));
    u1 = fmax(0.0, fmin(1.0, u1));
    v1 = fmax(0.0, fmin(1.0, v1));

    NSUInteger srcW = src.width;
    NSUInteger srcH = src.height;
    NSUInteger cropX = (NSUInteger)floor(u0 * (CGFloat)srcW);
    NSUInteger cropY = (NSUInteger)floor(v0 * (CGFloat)srcH);
    NSUInteger cropW = (NSUInteger)round((u1 - u0) * (CGFloat)srcW);
    NSUInteger cropH = (NSUInteger)round((v1 - v0) * (CGFloat)srcH);
    if (cropX >= srcW) cropX = 0;
    if (cropY >= srcH) cropY = 0;
    if (cropX + cropW > srcW) cropW = srcW - cropX;
    if (cropY + cropH > srcH) cropH = srcH - cropY;

    if (cropW < 16 || cropH < 16 || (cropX == 0 && cropY == 0 && cropW == srcW && cropH == srcH)) {
        return src;
    }

    CAMetalLayer *host = self.hostLayer;
    id<MTLTexture> cropTex = host ? objc_getAssociatedObject(host, kL3DMetalCropTexKey) : nil;
    if (!cropTex ||
        cropTex.width != cropW ||
        cropTex.height != cropH ||
        cropTex.pixelFormat != src.pixelFormat ||
        cropTex.device != device) {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat
                                                                                        width:cropW
                                                                                       height:cropH
                                                                                    mipmapped:NO];
        MTLTextureUsage u = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        if (src.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB ||
            src.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB) {
            u |= MTLTextureUsagePixelFormatView;
        }
        desc.usage = u;
        desc.storageMode = MTLStorageModePrivate;
        cropTex = [device newTextureWithDescriptor:desc];
        if (host && cropTex) {
            objc_setAssociatedObject(host, kL3DMetalCropTexKey, cropTex, OBJC_ASSOCIATION_RETAIN);
        }
    }
    if (!cropTex) return src;

    id<MTLCommandQueue> q = L3DGetFallbackBlitQueue(device);
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (!cb || !blit) return src;
    [blit copyFromTexture:src
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(cropX, cropY, 0)
               sourceSize:MTLSizeMake(cropW, cropH, 1)
                toTexture:cropTex
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    return cropTex;
}

- (void)renderAndPresentOnBackgroundQueue {
    if (_presented.exchange(true, std::memory_order_acq_rel)) return;

    double now = CACurrentMediaTime();
    // Watchdog: recover automatically if any previous GPU frame ever stalled > 1.5s
    if (gMetalRenderInFlight.load(std::memory_order_acquire) &&
        (now - gMetalRenderStartTime.load(std::memory_order_relaxed)) > 1.5) {
        gMetalRenderInFlight.store(false, std::memory_order_release);
    }

    bool expected = false;
    if (!gMetalRenderInFlight.compare_exchange_strong(expected, true)) {
        // Previous 3D frame is still rendering — NEVER flash raw 2D/SBS onto screen while 3D is active!
        // Release realDrawable without presenting so CoreAnimation holds the previous clean 3D frame.
        return;
    }
    gMetalRenderStartTime.store(now, std::memory_order_relaxed);

    dispatch_async(L3DGetMetalRenderQueue(), ^{
        @autoreleasepool {
            BOOL ok = NO;
            id<MTLTexture> realDstTex = self.realDrawable.texture;
            if (realDstTex && [L3DEngine shared].isActive) {
                if (self.useAlignedOverlay && self.alignedOverlay && self.capturedGeom.isValid) {
                    // Screen-aligned 1:1 physical pixel overlay path (fixes TikTok 1285x2283 overscan & UI scaling!)
                    CAMetalLayer *ov = self.alignedOverlay;
                    CGSize targetSz = CGSizeMake(MIN(8192.0, MAX(2.0, round(self.capturedGeom.snappedRectPx.size.width))),
                                                 MIN(8192.0, MAX(2.0, round(self.capturedGeom.snappedRectPx.size.height))));
                    if (fabs(ov.drawableSize.width - targetSz.width) >= 0.5 ||
                        fabs(ov.drawableSize.height - targetSz.height) >= 0.5) {
                        [CATransaction begin];
                        [CATransaction setDisableActions:YES];
                        ov.drawableSize = targetSz;
                        [CATransaction commit];
                    }
                    id<CAMetalDrawable> ovDrawable = [ov nextDrawable];
                    if (ovDrawable && ovDrawable.texture &&
                        fabs((double)ovDrawable.texture.width - targetSz.width) < 1.0 &&
                        fabs((double)ovDrawable.texture.height - targetSz.height) < 1.0) {
                        id<MTLTexture> croppedInput = [self croppedVisibleCaptureTextureForGeom:self.capturedGeom
                                                                                         device:ovDrawable.texture.device];
                        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                        rpd.colorAttachments[0].texture = ovDrawable.texture;
                        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
                        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

                        ok = [[L3DEngine shared] renderTexture:croppedInput
                                                    toDrawable:ovDrawable
                                          renderPassDescriptor:rpd
                                                    viewRectPx:self.capturedGeom.snappedRectPx
                                                   isLandscape:self.capturedIsLandscape
                                                overrideSource:[L3DEngine shared].sourceFormat
                                                  forCalibMode:NO
                                                       backend:@"Metal"];
                    }
                } else {
                    // Direct 1:1 physical pixel fast path (e.g. Bilibili 1170x658 / 2532x1170)
                    CGRect rectPx = self.capturedGeom.isValid
                                        ? self.capturedGeom.snappedRectPx
                                        : CGRectMake(0, 0, (CGFloat)realDstTex.width, (CGFloat)realDstTex.height);
                    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpd.colorAttachments[0].texture = realDstTex;
                    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
                    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

                    ok = [[L3DEngine shared] renderTexture:self.captureTexture
                                                toDrawable:self.realDrawable
                                      renderPassDescriptor:rpd
                                                viewRectPx:rectPx
                                               isLandscape:self.capturedIsLandscape
                                            overrideSource:[L3DEngine shared].sourceFormat
                                              forCalibMode:NO
                                                   backend:@"Metal"];
                }
            }
            if (!ok) {
                self->_presented.store(false, std::memory_order_release);
                [self blitFallbackAndPresent];
            }
            gMetalRenderInFlight.store(false, std::memory_order_release);
        }
    });
}

- (void)present {
    [self renderAndPresentOnBackgroundQueue];
}

- (void)presentAtTime:(CFTimeInterval)presentationTime {
    [self renderAndPresentOnBackgroundQueue];
}

- (void)presentAfterMinimumDuration:(CFTimeInterval)duration {
    [self renderAndPresentOnBackgroundQueue];
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    if ([self.realDrawable respondsToSelector:aSelector]) {
        return self.realDrawable;
    }
    return [super forwardingTargetForSelector:aSelector];
}

- (BOOL)respondsToSelector:(SEL)aSelector {
    return [super respondsToSelector:aSelector] || [self.realDrawable respondsToSelector:aSelector];
}

@end

// MARK: - 3-Slot Capture Texture Ring Buffer per CAMetalLayer (prevents resize/frame races!)

@interface L3DCaptureRing : NSObject
@property (nonatomic, strong) NSMutableArray<id<MTLTexture>> *textures;
@property (nonatomic, assign) NSUInteger nextIndex;
@property (nonatomic, assign) NSUInteger width;
@property (nonatomic, assign) NSUInteger height;
@property (nonatomic, assign) MTLPixelFormat pixelFormat;
@property (nonatomic, weak) id<MTLDevice> device;
@end

@implementation L3DCaptureRing
@end

static id<MTLTexture> L3DGetCaptureTextureForLayer(CAMetalLayer *layer, id<MTLTexture> refTex) {
    if (!layer || !refTex || !refTex.device || refTex.width < 2 || refTex.height < 2) return nil;
    if (gCaptureRingLock) [gCaptureRingLock lock];
    L3DCaptureRing *ring = objc_getAssociatedObject(layer, kL3DCaptureTextureKey);
    if (!ring ||
        ring.width != refTex.width ||
        ring.height != refTex.height ||
        ring.pixelFormat != refTex.pixelFormat ||
        ring.device != refTex.device ||
        ring.textures.count < 3) {
        ring = [[L3DCaptureRing alloc] init];
        ring.textures = [NSMutableArray arrayWithCapacity:3];
        ring.width = refTex.width;
        ring.height = refTex.height;
        ring.pixelFormat = refTex.pixelFormat;
        ring.device = refTex.device;
        ring.nextIndex = 0;

        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:refTex.pixelFormat
                                                                                        width:refTex.width
                                                                                       height:refTex.height
                                                                                    mipmapped:NO];
        // Never force ShaderWrite onto sRGB / XR10 sRGB drawables (throws Metal validation error!).
        MTLTextureUsage usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        if (refTex.usage & MTLTextureUsageShaderWrite) {
            usage |= MTLTextureUsageShaderWrite;
        }
        // Enable PixelFormatView on sRGB formats so L3DDepthEngine can sample without 2.2x double-gamma darkening!
        if (refTex.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB ||
            refTex.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB) {
            usage |= MTLTextureUsagePixelFormatView;
        }
        desc.usage = usage;
        desc.storageMode = MTLStorageModePrivate;
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> tex = [refTex.device newTextureWithDescriptor:desc];
            if (tex) [ring.textures addObject:tex];
        }
        objc_setAssociatedObject(layer, kL3DCaptureTextureKey, ring, OBJC_ASSOCIATION_RETAIN);
    }
    id<MTLTexture> tex = nil;
    if (ring.textures.count > 0) {
        tex = ring.textures[ring.nextIndex % ring.textures.count];
        ring.nextIndex = (ring.nextIndex + 1) % ring.textures.count;
    }
    if (gCaptureRingLock) [gCaptureRingLock unlock];
    return tex;
}

// MARK: - Swizzled CAMetalLayer & MTLCommandBuffer Methods

static IMP orig_nextDrawable = NULL;
static id<CAMetalDrawable> swizzled_nextDrawable(CAMetalLayer *self, SEL _cmd) {
    id<CAMetalDrawable> real = ((id<CAMetalDrawable>(*)(id, SEL))orig_nextDrawable)(self, _cmd);
    if (!real || L3DIsOwnMetalLayer(self)) {
        return real;
    }

    // Never double-intercept com.zj.live3d (PtCoreObjC hook handles its MTKView directly!)
    if (NSClassFromString(@"PtCoreObjC") != nil) {
        return real;
    }

    id<MTLTexture> realTex = real.texture;
    if (!realTex || realTex.width < 200 || realTex.height < 200) {
        return real;
    }

    if (gTrackedMetalLock && gTrackedHostMetalLayers) {
        [gTrackedMetalLock lock];
        [gTrackedHostMetalLayers addObject:self];
        [gTrackedMetalLock unlock];
    }
    [[L3DEngine shared] noteSynthesizableSurfaceActivity];

    if (![L3DEngine shared].isActive) {
        return real;
    }

    static int metalLogCnt = 0;
    if (metalLogCnt++ < 5) {
        L3DDiagLog(@"MetalHook nextDrawable: layer=%@ size=%lux%lu fmt=%lu fbOnly=%d",
                   NSStringFromClass(self.class),
                   (unsigned long)realTex.width, (unsigned long)realTex.height,
                   (unsigned long)realTex.pixelFormat, (int)self.framebufferOnly);
    }

    id<MTLTexture> capTex = L3DGetCaptureTextureForLayer(self, realTex);
    if (!capTex) {
        return real;
    }

    // Snapshot geometry safely (real-time ~60Hz UI-adaptive refresh!)
    static std::atomic<double> gCachedMetalNativeScale{0.0};
    if (gCachedMetalNativeScale.load(std::memory_order_relaxed) < 1.0 && [NSThread isMainThread]) {
        gCachedMetalNativeScale.store([UIScreen mainScreen].nativeScale, std::memory_order_release);
    }
    double cachedScale = gCachedMetalNativeScale.load(std::memory_order_acquire);
    CGFloat fallbackScale = (self.contentsScale > 0.5) ? self.contentsScale : (cachedScale >= 1.0 ? cachedScale : 3.0);

    L3DMetalLayerGeomCache *geomCache = objc_getAssociatedObject(self, kL3DMetalGeomCacheKey);
    if (!geomCache) {
        if (gCaptureRingLock) [gCaptureRingLock lock];
        geomCache = objc_getAssociatedObject(self, kL3DMetalGeomCacheKey);
        if (!geomCache) {
            geomCache = [[L3DMetalLayerGeomCache alloc] init];
            objc_setAssociatedObject(self, kL3DMetalGeomCacheKey, geomCache, OBJC_ASSOCIATION_RETAIN);
        }
        if (gCaptureRingLock) [gCaptureRingLock unlock];
    }

    L3DMetalGeomSnapshot geom;
    BOOL useAlignedOverlay = NO;
    CAMetalLayer *alignedOverlay = nil;

    if ([NSThread isMainThread]) {
        geom = L3DComputeMetalLayerGeomOnMainThread(self, fallbackScale);
        if (geom.isValid) {
            [geomCache setSnapshot:geom time:CACurrentMediaTime()];
            useAlignedOverlay = L3DShouldUseAlignedOverlay(geom, realTex.width, realTex.height);
            if (!useAlignedOverlay) {
                L3DApply3DStyleToHostLayerOnMain(self);
            }
            alignedOverlay = L3DSyncAlignedOverlayOnMain(self, realTex.device, geom, useAlignedOverlay);
        }
    } else {
        CFTimeInterval age = 999.0;
        if ([geomCache getSnapshot:&geom age:&age] && geom.isValid) {
            useAlignedOverlay = L3DShouldUseAlignedOverlay(geom, realTex.width, realTex.height);
            if (useAlignedOverlay) {
                alignedOverlay = objc_getAssociatedObject(self, kL3DMetalOverlayKey);
            }
        }
        // Refresh geometry every ~15ms (~60Hz) so UI animations, comment drawers, and resizes stay locked 1:1!
        if ((age > 0.015 || (useAlignedOverlay && !alignedOverlay)) && [geomCache tryScheduleSync]) {
            __weak CAMetalLayer *weakLayer = self;
            id<MTLDevice> dev = realTex.device;
            NSUInteger tw = realTex.width;
            NSUInteger th = realTex.height;
            dispatch_async(dispatch_get_main_queue(), ^{
                CAMetalLayer *strongLayer = weakLayer;
                if (strongLayer && [L3DEngine shared].isActive) {
                    double sc = [UIScreen mainScreen].nativeScale;
                    if (sc >= 1.0) gCachedMetalNativeScale.store(sc, std::memory_order_release);
                    CGFloat s = (strongLayer.contentsScale > 0.5) ? strongLayer.contentsScale : (sc >= 1.0 ? sc : 3.0);
                    L3DMetalGeomSnapshot computed = L3DComputeMetalLayerGeomOnMainThread(strongLayer, s);
                    if (computed.isValid) {
                        [geomCache setSnapshot:computed time:CACurrentMediaTime()];
                        BOOL needOv = L3DShouldUseAlignedOverlay(computed, tw, th);
                        if (!needOv) {
                            L3DApply3DStyleToHostLayerOnMain(strongLayer);
                        }
                        L3DSyncAlignedOverlayOnMain(strongLayer, dev, computed, needOv);
                    }
                }
                [geomCache finishSync];
            });
        }
    }
    BOOL isLandscape = L3DCurrentScreenIsLandscape(realTex.width, realTex.height);

    return [[L3DProxyDrawable alloc] initWithRealDrawable:real
                                                hostLayer:self
                                           alignedOverlay:alignedOverlay
                                           captureTexture:capTex
                                                     geom:geom
                                        useAlignedOverlay:useAlignedOverlay
                                              isLandscape:isLandscape];
}

// Per-class trampoline hooks via imp_implementationWithBlock:
// Captures each class's exact original IMP directly in the block (zero super-call recursion,
// zero swizzle-before-register race, and zero global lock / NSString allocation per commit!).
static void L3DHookCommandBufferClass(Class cbCls, NSMutableSet<NSString *> *hooked) {
    if (!cbCls) return;
    NSString *clsName = NSStringFromClass(cbCls);
    if ([hooked containsObject:clsName]) return;
    [hooked addObject:clsName];

    // 1. presentDrawable:
    {
        SEL sel = @selector(presentDrawable:);
        Method m = class_getInstanceMethod(cbCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^(id self, id<MTLDrawable> drawable) {
                if ([drawable isKindOfClass:[L3DProxyDrawable class]]) {
                    objc_setAssociatedObject(self, kL3DPendingProxyKey, drawable, OBJC_ASSOCIATION_RETAIN);
                    return;
                }
                if (orig) ((void (*)(id, SEL, id<MTLDrawable>))orig)(self, sel, drawable);
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(cbCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    // 2. presentDrawable:atTime:
    {
        SEL sel = @selector(presentDrawable:atTime:);
        Method m = class_getInstanceMethod(cbCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^(id self, id<MTLDrawable> drawable, CFTimeInterval time) {
                if ([drawable isKindOfClass:[L3DProxyDrawable class]]) {
                    objc_setAssociatedObject(self, kL3DPendingProxyKey, drawable, OBJC_ASSOCIATION_RETAIN);
                    return;
                }
                if (orig) ((void (*)(id, SEL, id<MTLDrawable>, CFTimeInterval))orig)(self, sel, drawable, time);
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(cbCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    // 3. presentDrawable:afterMinimumDuration:
    {
        SEL sel = @selector(presentDrawable:afterMinimumDuration:);
        Method m = class_getInstanceMethod(cbCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^(id self, id<MTLDrawable> drawable, CFTimeInterval dur) {
                if ([drawable isKindOfClass:[L3DProxyDrawable class]]) {
                    objc_setAssociatedObject(self, kL3DPendingProxyKey, drawable, OBJC_ASSOCIATION_RETAIN);
                    return;
                }
                if (orig) ((void (*)(id, SEL, id<MTLDrawable>, CFTimeInterval))orig)(self, sel, drawable, dur);
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(cbCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    // 4. commit
    {
        SEL sel = @selector(commit);
        Method m = class_getInstanceMethod(cbCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^(id<MTLCommandBuffer> self) {
                L3DProxyDrawable *proxy = objc_getAssociatedObject(self, kL3DPendingProxyKey);
                if (proxy) {
                    objc_setAssociatedObject(self, kL3DPendingProxyKey, nil, OBJC_ASSOCIATION_ASSIGN);
                    [self addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull completedCB) {
                        [proxy renderAndPresentOnBackgroundQueue];
                    }];
                }
                if (orig) ((void (*)(id, SEL))orig)(self, sel);
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(cbCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    L3DDiagLog(@"MetalHook hooked commandBuffer class %@", clsName);
}

BOOL L3DHasVisibleMetalSurface(void) {
    if (!gTrackedMetalLock || !gTrackedHostMetalLayers) return NO;
    [gTrackedMetalLock lock];
    NSArray<CAMetalLayer *> *layers = gTrackedHostMetalLayers.allObjects;
    [gTrackedMetalLock unlock];
    for (CAMetalLayer *lay in layers) {
        if (L3DIsOwnMetalLayer(lay)) continue;
        if (lay.bounds.size.width < 80 || lay.bounds.size.height < 80) continue;
        BOOL visible = YES;
        CALayer *cur = lay;
        UIWindow *win = nil;
        while (cur) {
            if (cur.hidden || cur.opacity <= 0.01f) { visible = NO; break; }
            if (!win && [cur.delegate isKindOfClass:[UIWindow class]]) {
                win = (UIWindow *)cur.delegate;
            }
            cur = cur.superlayer;
        }
        if (visible && win && !win.hidden && win.alpha > 0.01f) {
            return YES;
        }
    }
    return NO;
}

void L3DDrainMetalHookQueue(void (^completion)(void)) {
    dispatch_async(L3DGetMetalRenderQueue(), ^{
        if (completion) completion();
    });
}

void L3DInstallMetalHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gTrackedHostMetalLayers = [NSHashTable weakObjectsHashTable];
        gTrackedMetalLock = [[NSLock alloc] init];
        gCaptureRingLock = [[NSLock alloc] init];
        Class layerCls = [CAMetalLayer class];
        Method mNext = class_getInstanceMethod(layerCls, @selector(nextDrawable));
        if (mNext) {
            orig_nextDrawable = method_setImplementation(mNext, (IMP)swizzled_nextDrawable);
        }

        // Hide aligned overlays & restore host CAMetalLayer colorspace/filters immediately when 3D turns OFF
        [[NSNotificationCenter defaultCenter] addObserverForName:L3DEngineStateDidChangeNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            if (![L3DEngine shared].isActive && gTrackedMetalLock && gTrackedHostMetalLayers) {
                [gTrackedMetalLock lock];
                NSArray<CAMetalLayer *> *layers = gTrackedHostMetalLayers.allObjects;
                [gTrackedMetalLock unlock];
                for (CAMetalLayer *lay in layers) {
                    L3DRestoreHostLayerStyleOnMain(lay);
                }
            }
        }];

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        NSMutableSet<NSString *> *hooked = [NSMutableSet set];
        id<MTLCommandBuffer> cb1 = [queue commandBuffer];
        if (cb1) L3DHookCommandBufferClass(object_getClass(cb1), hooked);
        id<MTLCommandBuffer> cb2 = [queue commandBufferWithUnretainedReferences];
        if (cb2) L3DHookCommandBufferClass(object_getClass(cb2), hooked);
        if (@available(iOS 14.0, *)) {
            MTLCommandBufferDescriptor *d1 = [[MTLCommandBufferDescriptor alloc] init];
            d1.retainedReferences = YES;
            id<MTLCommandBuffer> cb3 = [queue commandBufferWithDescriptor:d1];
            if (cb3) L3DHookCommandBufferClass(object_getClass(cb3), hooked);
            MTLCommandBufferDescriptor *d2 = [[MTLCommandBufferDescriptor alloc] init];
            d2.retainedReferences = NO;
            id<MTLCommandBuffer> cb4 = [queue commandBufferWithDescriptor:d2];
            if (cb4) L3DHookCommandBufferClass(object_getClass(cb4), hooked);
        }
    });
}
