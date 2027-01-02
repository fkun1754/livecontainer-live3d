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
static const void *kL3DNativeSrcRingKey = &kL3DNativeSrcRingKey;
static const void *kL3DLastNativeVideoTexKey = &kL3DLastNativeVideoTexKey;
static const void *kL3DPendingProxyKey = &kL3DPendingProxyKey;
static const void *kL3DEncoderProxyKey = &kL3DEncoderProxyKey;
static const void *kL3DCmdBufSrcKey = &kL3DCmdBufSrcKey;
static const void *kL3DEncoderCmdSrcKey = &kL3DEncoderCmdSrcKey;
static const void *kL3DMetalGeomCacheKey = &kL3DMetalGeomCacheKey;
static const void *kL3DMetalOverlayKey = &kL3DMetalOverlayKey;
static const void *kL3DMetalCropTexKey = &kL3DMetalCropTexKey;
static const void *kL3DMetalSavedStyleKey = &kL3DMetalSavedStyleKey;

static std::atomic<bool> gMetalRenderInFlight{false};
static std::atomic<double> gMetalRenderStartTime{0.0};
static NSHashTable<CAMetalLayer *> *gTrackedHostMetalLayers = nil;
static NSLock *gTrackedMetalLock = nil;
static NSLock *gCaptureRingLock = nil;
static os_unfair_lock gActiveCaptureMapLock = OS_UNFAIR_LOCK_INIT;
static NSMapTable<id<MTLTexture>, id> *gActiveCaptureMap = nil;
static os_unfair_lock gHookedEncoderLock = OS_UNFAIR_LOCK_INIT;
static NSMutableSet<NSString *> *gHookedEncoderClasses = nil;
static dispatch_queue_t gMetal3DRenderQueue = nil;
static id<MTLCommandQueue> gFallbackBlitQueue = nil;
static __thread BOOL tlsInL3DNativeExtract = NO;

struct L3DScopedNativeExtractGuard {
    BOOL prev;
    L3DScopedNativeExtractGuard() : prev(tlsInL3DNativeExtract) { tlsInL3DNativeExtract = YES; }
    ~L3DScopedNativeExtractGuard() { tlsInL3DNativeExtract = prev; }
};

static std::atomic<int> gTexBindLogCount{0};
static os_unfair_lock gTexBindLogLock = OS_UNFAIR_LOCK_INIT;
static NSMutableSet<NSString *> *gTexBindLogSeen = nil;

static void L3DLogTextureBindingIfNeeded(const char *encType, id<MTLTexture> tex, NSUInteger idx) {
    if (!tex || idx >= 8 || tex.textureType != MTLTextureType2D) return;
    if (gTexBindLogCount.load(std::memory_order_relaxed) >= 8) return;
    NSUInteger w = tex.width;
    NSUInteger h = tex.height;
    if (w < 160 || h < 90) return;

    NSString *key = [NSString stringWithFormat:@"%s:%lux%lu:%lu:%lu",
                     encType, (unsigned long)w, (unsigned long)h,
                     (unsigned long)tex.pixelFormat, (unsigned long)idx];
    BOOL shouldLog = NO;
    os_unfair_lock_lock(&gTexBindLogLock);
    if (!gTexBindLogSeen) gTexBindLogSeen = [NSMutableSet setWithCapacity:8];
    if (gTexBindLogSeen.count < 8 && ![gTexBindLogSeen containsObject:key]) {
        [gTexBindLogSeen addObject:key];
        gTexBindLogCount.store((int)gTexBindLogSeen.count, std::memory_order_relaxed);
        shouldLog = YES;
    }
    os_unfair_lock_unlock(&gTexBindLogLock);

    if (shouldLog) {
        L3DDiagLog(@"MetalHook texBind[%s] idx=%lu %lux%lu fmt=%lu usage=0x%lx",
                   encType, (unsigned long)idx, (unsigned long)w, (unsigned long)h,
                   (unsigned long)tex.pixelFormat, (unsigned long)tex.usage);
    }
}

typedef NS_ENUM(NSInteger, L3DVideoSrcKind) {
    L3DVideoSrcNone = 0,
    L3DVideoSrcNV12 = 1,
    L3DVideoSrcYUV420P = 2,
    L3DVideoSrcRGB = 3,
};

// Lightweight Metal compute shaders to convert native decoded video textures (NV12/P010/YUV420P/RGB)
// captured directly from player render encoders into clean BGRA8Unorm at exact original video resolution.
static const char *const kL3DMetalSrcConvertMSL = R"(
#include <metal_stdlib>
using namespace metal;

static inline float3 l3d_bt709_video_to_rgb(float y, float cb, float cr) {
    float yf = (y - (16.0f / 255.0f)) * (255.0f / 219.0f);
    float u = cb - 0.5f;
    float v = cr - 0.5f;
    float r = yf + 1.5748f * v;
    float g = yf - 0.187324f * u - 0.468124f * v;
    float b = yf + 1.8556f * u;
    return clamp(float3(r, g, b), 0.0f, 1.0f);
}

static inline float3 l3d_src_linear_to_srgb(float3 c) {
    c = clamp(c, 0.0f, 1.0f);
    float3 lo = c * 12.92f;
    float3 hi = 1.055f * pow(max(c, float3(1e-6f)), float3(1.0f / 2.4f)) - 0.055f;
    return select(hi, lo, c <= 0.0031308f);
}

kernel void l3d_nv12_to_bgra(
    texture2d<float, access::sample> yTex   [[texture(0)]],
    texture2d<float, access::sample> uvTex  [[texture(1)]],
    texture2d<float, access::write>  outTex [[texture(2)]],
    uint2                            gid    [[thread_position_in_grid]])
{
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float y = yTex.sample(s, uv).r;
    float2 cbcr = uvTex.sample(s, uv).rg;
    float3 rgb = l3d_bt709_video_to_rgb(y, cbcr.x, cbcr.y);
    outTex.write(float4(rgb, 1.0f), gid);
}

kernel void l3d_yuv420p_to_bgra(
    texture2d<float, access::sample> yTex   [[texture(0)]],
    texture2d<float, access::sample> uTex   [[texture(1)]],
    texture2d<float, access::sample> vTex   [[texture(2)]],
    texture2d<float, access::write>  outTex [[texture(3)]],
    uint2                            gid    [[thread_position_in_grid]])
{
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float y = yTex.sample(s, uv).r;
    float cb = uTex.sample(s, uv).r;
    float cr = vTex.sample(s, uv).r;
    float3 rgb = l3d_bt709_video_to_rgb(y, cb, cr);
    outTex.write(float4(rgb, 1.0f), gid);
}

kernel void l3d_rgb_to_bgra(
    texture2d<float, access::sample> inTex  [[texture(0)]],
    texture2d<float, access::write>  outTex [[texture(1)]],
    constant uint&                   isSRGB [[buffer(0)]],
    uint2                            gid    [[thread_position_in_grid]])
{
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float4 c = inTex.sample(s, uv);
    float3 rgb = clamp(c.rgb, 0.0f, 1.0f);
    if (isSRGB != 0u) {
        rgb = l3d_src_linear_to_srgb(rgb);
    }
    outTex.write(float4(rgb, 1.0f), gid);
}
)";

static os_unfair_lock gSrcConvPSOLock = OS_UNFAIR_LOCK_INIT;
static id<MTLDevice> gSrcConvDevice = nil;
static id<MTLComputePipelineState> gSrcNV12PSO = nil;
static id<MTLComputePipelineState> gSrcYUV420PSO = nil;
static id<MTLComputePipelineState> gSrcRGBPSO = nil;

static BOOL L3DEnsureSrcConvertPipelines(id<MTLDevice> device) {
    if (!device) return NO;
    os_unfair_lock_lock(&gSrcConvPSOLock);
    if (gSrcConvDevice == device && gSrcNV12PSO && gSrcYUV420PSO && gSrcRGBPSO) {
        os_unfair_lock_unlock(&gSrcConvPSOLock);
        return YES;
    }
    NSError *err = nil;
    NSString *src = [NSString stringWithUTF8String:kL3DMetalSrcConvertMSL];
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil error:&err];
    if (lib) {
        id<MTLFunction> f1 = [lib newFunctionWithName:@"l3d_nv12_to_bgra"];
        id<MTLFunction> f2 = [lib newFunctionWithName:@"l3d_yuv420p_to_bgra"];
        id<MTLFunction> f3 = [lib newFunctionWithName:@"l3d_rgb_to_bgra"];
        if (f1) gSrcNV12PSO = [device newComputePipelineStateWithFunction:f1 error:nil];
        if (f2) gSrcYUV420PSO = [device newComputePipelineStateWithFunction:f2 error:nil];
        if (f3) gSrcRGBPSO = [device newComputePipelineStateWithFunction:f3 error:nil];
        gSrcConvDevice = device;
    }
    BOOL ok = (gSrcNV12PSO && gSrcYUV420PSO && gSrcRGBPSO);
    os_unfair_lock_unlock(&gSrcConvPSOLock);
    return ok;
}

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
        // Keep zPosition=0 inside hostLayer so sibling danmaku & player UI layers stay cleanly ABOVE the 3D video!
        ov.zPosition = 0.0;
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

static id<MTLTexture> L3DGetNativeSrcTextureForLayer(CAMetalLayer *layer, id<MTLDevice> dev, NSUInteger w, NSUInteger h);
static id<MTLTexture> L3DCopyValidLatestNativeYUV(id<MTLDevice> dev, NSUInteger capW, NSUInteger capH);
static void L3DSaveLastNativeVideoTexForLayer(CAMetalLayer *layer,
                                              id<MTLTexture> tex,
                                              id<MTLDevice> dev,
                                              NSUInteger capW,
                                              NSUInteger capH,
                                              NSString *backendName);
static id<MTLTexture> L3DCopyLastNativeVideoTexForLayer(CAMetalLayer *layer,
                                                        id<MTLDevice> dev,
                                                        NSUInteger capW,
                                                        NSUInteger capH,
                                                        NSString * __strong *outBackend);
static void L3DClearLastNativeVideoTexForLayer(CAMetalLayer *layer);

static inline BOOL L3DIsSingleChannelFmt(MTLPixelFormat f) {
    return (f == MTLPixelFormatR8Unorm || f == MTLPixelFormatR16Unorm || f == MTLPixelFormatR16Float);
}

static inline BOOL L3DIsTwoChannelFmt(MTLPixelFormat f) {
    return (f == MTLPixelFormatRG8Unorm || f == MTLPixelFormatRG16Unorm || f == MTLPixelFormatRG16Float);
}

static inline BOOL L3DIsColorRGBFmt(MTLPixelFormat f) {
    return (f == MTLPixelFormatBGRA8Unorm || f == MTLPixelFormatRGBA8Unorm ||
            f == MTLPixelFormatBGRA8Unorm_sRGB || f == MTLPixelFormatRGBA8Unorm_sRGB ||
            f == MTLPixelFormatRGBA16Float || f == MTLPixelFormatBGR10A2Unorm ||
            f == MTLPixelFormatRGB10A2Unorm ||
            f == MTLPixelFormatBGR10_XR || f == MTLPixelFormatBGRA10_XR ||
            f == MTLPixelFormatBGR10_XR_sRGB || f == MTLPixelFormatBGRA10_XR_sRGB);
}

static inline BOOL L3DIsHalfDim(NSUInteger sub, NSUInteger full) {
    NSUInteger half = (full + 1) / 2;
    return (sub + 2 >= half && sub <= half + 2);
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
@property (nonatomic, strong, nullable) id<MTLTexture> nativeVideoTexture;
@property (nonatomic, strong, nullable) id<MTLTexture> rawSrcYOrRGB;
@property (nonatomic, strong, nullable) id<MTLTexture> rawSrcUOrUV;
@property (nonatomic, strong, nullable) id<MTLTexture> rawSrcV;
@property (nonatomic, assign) L3DVideoSrcKind rawSrcKind;
@property (nonatomic, assign) BOOL rawSrcLocked;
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
- (void)recordFragmentSourceTexture:(id<MTLTexture>)tex atIndex:(NSUInteger)index;
- (void)encodeNativeSourceExtractionIntoCommandBuffer:(id<MTLCommandBuffer>)cmdBuf;
- (void)blitFallbackAndPresent;
- (void)renderAndPresentOnBackgroundQueue;
@end

@interface L3DCmdBufVideoSrc : NSObject
@property (nonatomic, strong, nullable) id<MTLTexture> rawSrcYOrRGB;
@property (nonatomic, strong, nullable) id<MTLTexture> rawSrcUOrUV;
@property (nonatomic, strong, nullable) id<MTLTexture> rawSrcV;
@property (nonatomic, strong, nullable) NSMutableArray<id<MTLTexture>> *rgbCandidates;
@property (nonatomic, assign) L3DVideoSrcKind rawSrcKind;
@property (nonatomic, assign) BOOL rawSrcLocked;
- (void)recordTexture:(id<MTLTexture>)tex atIndex:(NSUInteger)index allowWritableRGB:(BOOL)allowWritableRGB;
- (nullable id<MTLTexture>)bestRGBCandidateAvoidingCaptureTexture:(nullable id<MTLTexture>)capTex;
@end

@implementation L3DCmdBufVideoSrc
- (void)recordTexture:(id<MTLTexture>)tex atIndex:(NSUInteger)index allowWritableRGB:(BOOL)allowWritableRGB {
    if (self.rawSrcLocked || !tex || index >= 8) return;
    if (tex.textureType != MTLTextureType2D) return;
    NSUInteger w = tex.width;
    NSUInteger h = tex.height;
    if (w < 160 || h < 90) return;
    MTLPixelFormat pf = tex.pixelFormat;

    if (L3DIsSingleChannelFmt(pf)) {
        if (!self.rawSrcYOrRGB || self.rawSrcKind == L3DVideoSrcRGB || w > self.rawSrcYOrRGB.width) {
            if (self.rawSrcYOrRGB && L3DIsSingleChannelFmt(self.rawSrcYOrRGB.pixelFormat) &&
                L3DIsHalfDim(self.rawSrcYOrRGB.width, w) && L3DIsHalfDim(self.rawSrcYOrRGB.height, h)) {
                self.rawSrcUOrUV = self.rawSrcYOrRGB;
            }
            self.rawSrcYOrRGB = tex;
            if (self.rawSrcUOrUV && L3DIsTwoChannelFmt(self.rawSrcUOrUV.pixelFormat) &&
                L3DIsHalfDim(self.rawSrcUOrUV.width, w) && L3DIsHalfDim(self.rawSrcUOrUV.height, h)) {
                self.rawSrcKind = L3DVideoSrcNV12;
                self.rawSrcLocked = YES;
            } else if (self.rawSrcUOrUV && self.rawSrcV) {
                self.rawSrcKind = L3DVideoSrcYUV420P;
                self.rawSrcLocked = YES;
            }
        } else if (self.rawSrcYOrRGB && L3DIsSingleChannelFmt(self.rawSrcYOrRGB.pixelFormat) &&
                   L3DIsHalfDim(w, self.rawSrcYOrRGB.width) && L3DIsHalfDim(h, self.rawSrcYOrRGB.height)) {
            if (!self.rawSrcUOrUV || !L3DIsSingleChannelFmt(self.rawSrcUOrUV.pixelFormat)) {
                self.rawSrcUOrUV = tex;
            } else if (self.rawSrcUOrUV != tex && !self.rawSrcV) {
                self.rawSrcV = tex;
                self.rawSrcKind = L3DVideoSrcYUV420P;
                self.rawSrcLocked = YES;
            }
        }
        return;
    }

    if (L3DIsTwoChannelFmt(pf)) {
        self.rawSrcUOrUV = tex;
        if (self.rawSrcYOrRGB && L3DIsSingleChannelFmt(self.rawSrcYOrRGB.pixelFormat) &&
            L3DIsHalfDim(w, self.rawSrcYOrRGB.width) && L3DIsHalfDim(h, self.rawSrcYOrRGB.height)) {
            self.rawSrcKind = L3DVideoSrcNV12;
            self.rawSrcLocked = YES;
        }
        return;
    }

    if (L3DIsColorRGBFmt(pf) && index < 4 && w >= 240 && h >= 135) {
        if (!allowWritableRGB && (tex.usage & MTLTextureUsageShaderWrite) != 0) {
            return;
        }
        if (!self.rgbCandidates) {
            self.rgbCandidates = [NSMutableArray arrayWithCapacity:4];
        }
        BOOL updatedExisting = NO;
        for (NSUInteger i = 0; i < self.rgbCandidates.count; i++) {
            id<MTLTexture> existing = self.rgbCandidates[i];
            if (existing.width == w && existing.height == h) {
                self.rgbCandidates[i] = tex;
                updatedExisting = YES;
                break;
            }
        }
        if (!updatedExisting && self.rgbCandidates.count < 4) {
            [self.rgbCandidates addObject:tex];
        }
        BOOL hasPartialY = (self.rawSrcYOrRGB && L3DIsSingleChannelFmt(self.rawSrcYOrRGB.pixelFormat));
        if (!hasPartialY && (self.rawSrcKind == L3DVideoSrcNone || self.rawSrcKind == L3DVideoSrcRGB)) {
            if (!self.rawSrcYOrRGB || (w * h > self.rawSrcYOrRGB.width * self.rawSrcYOrRGB.height)) {
                self.rawSrcYOrRGB = tex;
                self.rawSrcKind = L3DVideoSrcRGB;
            }
        }
    }
}

- (nullable id<MTLTexture>)bestRGBCandidateAvoidingCaptureTexture:(nullable id<MTLTexture>)capTex {
    NSUInteger capW = capTex ? capTex.width : 0;
    NSUInteger capH = capTex ? capTex.height : 0;
    id<MTLTexture> best = nil;
    BOOL bestDiffCap = NO;
    for (id<MTLTexture> t in self.rgbCandidates) {
        if (!t || t == capTex || t.parentTexture == capTex) continue;
        BOOL diffCap = (capW > 0 && capH > 0) ? (t.width != capW || t.height != capH) : YES;
        if (!best ||
            (diffCap && !bestDiffCap) ||
            (diffCap == bestDiffCap && (t.width * t.height > best.width * best.height))) {
            best = t;
            bestDiffCap = diffCap;
        }
    }
    return best;
}
@end

@interface L3DWeakProxyBox : NSObject
@property (nonatomic, weak, nullable) L3DProxyDrawable *proxy;
@end
@implementation L3DWeakProxyBox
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
    L3DScopedNativeExtractGuard guard;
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

- (nullable id<MTLTexture>)croppedVisibleTexture:(id<MTLTexture>)src
                                         forGeom:(const L3DMetalGeomSnapshot &)geom
                                          device:(id<MTLDevice>)device {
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

    L3DScopedNativeExtractGuard guard;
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

- (id<MTLTexture>)resolveBestInputTextureForDevice:(id<MTLDevice>)dev backendOut:(NSString * __autoreleasing *)outBackend {
    id<MTLTexture> baseInput = self.nativeVideoTexture;
    NSString *backendName = baseInput ? @"MetalSrc" : @"Metal";
    NSUInteger capW = self.captureTexture.width;
    NSUInteger capH = self.captureTexture.height;

    if (!baseInput || self.rawSrcKind == L3DVideoSrcRGB) {
        id<MTLTexture> yuvTex = L3DCopyValidLatestNativeYUV(dev, capW, capH);
        if (yuvTex) {
            baseInput = yuvTex;
            backendName = @"MetalSrcYUV";
        }
    }
    if (baseInput) {
        L3DSaveLastNativeVideoTexForLayer(self.hostLayer, baseInput, dev, capW, capH, backendName);
    } else {
        NSString *cachedBackend = nil;
        id<MTLTexture> cachedTex = L3DCopyLastNativeVideoTexForLayer(self.hostLayer, dev, capW, capH, &cachedBackend);
        if (cachedTex) {
            baseInput = cachedTex;
            backendName = cachedBackend ?: @"MetalSrc";
        } else {
            baseInput = self.captureTexture;
            backendName = @"Metal";
        }
    }
    *outBackend = backendName;
    return baseInput;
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
            L3DScopedNativeExtractGuard guard;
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
                        NSString *backendName = @"Metal";
                        id<MTLTexture> baseInput = [self resolveBestInputTextureForDevice:ovDrawable.texture.device
                                                                               backendOut:&backendName];
                        BOOL isNativeSrc = (baseInput != self.captureTexture);
                        id<MTLTexture> croppedInput = isNativeSrc
                                                          ? baseInput
                                                          : [self croppedVisibleTexture:baseInput
                                                                                forGeom:self.capturedGeom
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
                                                       backend:backendName];
                    }
                } else {
                    // Direct 1:1 physical pixel fast path (e.g. Bilibili 1170x658 / 2532x1170).
                    // Prefer native decoded video source texture (zero black bars, zero danmaku clipping)!
                    NSString *backendName = @"Metal";
                    id<MTLTexture> baseInput = [self resolveBestInputTextureForDevice:realDstTex.device
                                                                           backendOut:&backendName];
                    CGRect rectPx = self.capturedGeom.isValid
                                        ? self.capturedGeom.snappedRectPx
                                        : CGRectMake(0, 0, (CGFloat)realDstTex.width, (CGFloat)realDstTex.height);
                    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpd.colorAttachments[0].texture = realDstTex;
                    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
                    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

                    ok = [[L3DEngine shared] renderTexture:baseInput
                                                toDrawable:self.realDrawable
                                      renderPassDescriptor:rpd
                                                viewRectPx:rectPx
                                               isLandscape:self.capturedIsLandscape
                                            overrideSource:[L3DEngine shared].sourceFormat
                                              forCalibMode:NO
                                                   backend:backendName];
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

- (void)recordFragmentSourceTexture:(id<MTLTexture>)tex atIndex:(NSUInteger)index {
    if (self.rawSrcLocked || !tex || index >= 8) return;
    if (tex == self.captureTexture || tex.parentTexture == self.captureTexture || tex.textureType != MTLTextureType2D) return;
    NSUInteger w = tex.width;
    NSUInteger h = tex.height;
    if (w < 160 || h < 90) return;
    MTLPixelFormat pf = tex.pixelFormat;

    if (L3DIsSingleChannelFmt(pf)) {
        if (!self.rawSrcYOrRGB || self.rawSrcKind == L3DVideoSrcRGB || w > self.rawSrcYOrRGB.width) {
            // Full-res luma Y plane
            if (self.rawSrcYOrRGB && L3DIsSingleChannelFmt(self.rawSrcYOrRGB.pixelFormat) &&
                L3DIsHalfDim(self.rawSrcYOrRGB.width, w) && L3DIsHalfDim(self.rawSrcYOrRGB.height, h)) {
                self.rawSrcUOrUV = self.rawSrcYOrRGB;
            }
            self.rawSrcYOrRGB = tex;
            if (self.rawSrcUOrUV && L3DIsTwoChannelFmt(self.rawSrcUOrUV.pixelFormat) &&
                L3DIsHalfDim(self.rawSrcUOrUV.width, w) && L3DIsHalfDim(self.rawSrcUOrUV.height, h)) {
                self.rawSrcKind = L3DVideoSrcNV12;
                self.rawSrcLocked = YES;
            } else if (self.rawSrcUOrUV && self.rawSrcV) {
                self.rawSrcKind = L3DVideoSrcYUV420P;
                self.rawSrcLocked = YES;
            }
        } else if (self.rawSrcYOrRGB && L3DIsSingleChannelFmt(self.rawSrcYOrRGB.pixelFormat) &&
                   L3DIsHalfDim(w, self.rawSrcYOrRGB.width) && L3DIsHalfDim(h, self.rawSrcYOrRGB.height)) {
            // Half-res U or V plane (YUV420P)
            if (!self.rawSrcUOrUV || !L3DIsSingleChannelFmt(self.rawSrcUOrUV.pixelFormat)) {
                self.rawSrcUOrUV = tex;
            } else if (self.rawSrcUOrUV != tex && !self.rawSrcV) {
                self.rawSrcV = tex;
                self.rawSrcKind = L3DVideoSrcYUV420P;
                self.rawSrcLocked = YES;
            }
        }
        return;
    }

    if (L3DIsTwoChannelFmt(pf)) {
        // Half-res interleaved CbCr UV plane (NV12 / P010)
        self.rawSrcUOrUV = tex;
        if (self.rawSrcYOrRGB && L3DIsSingleChannelFmt(self.rawSrcYOrRGB.pixelFormat) &&
            L3DIsHalfDim(w, self.rawSrcYOrRGB.width) && L3DIsHalfDim(h, self.rawSrcYOrRGB.height)) {
            self.rawSrcKind = L3DVideoSrcNV12;
            self.rawSrcLocked = YES;
        }
        return;
    }

    if (L3DIsColorRGBFmt(pf) &&
        (self.rawSrcKind == L3DVideoSrcNone || self.rawSrcKind == L3DVideoSrcRGB) &&
        index < 4 && w >= 240 && h >= 135) {
        // Native RGB/BGRA video source texture (never clobber a partial Y plane or captured YUV).
        // Strongly prefer non-capture-sized textures over capture-sized composited canvases!
        if (self.rawSrcYOrRGB && L3DIsSingleChannelFmt(self.rawSrcYOrRGB.pixelFormat)) {
            return;
        }
        NSUInteger capW = self.captureTexture.width;
        NSUInteger capH = self.captureTexture.height;
        BOOL newDiffCap = (w != capW || h != capH);
        BOOL curHasRGB = (self.rawSrcKind == L3DVideoSrcRGB && self.rawSrcYOrRGB != nil);
        BOOL curDiffCap = curHasRGB && (self.rawSrcYOrRGB.width != capW || self.rawSrcYOrRGB.height != capH);
        if (!curHasRGB ||
            (newDiffCap && !curDiffCap) ||
            (newDiffCap == curDiffCap && (w * h > self.rawSrcYOrRGB.width * self.rawSrcYOrRGB.height))) {
            self.rawSrcYOrRGB = tex;
            self.rawSrcKind = L3DVideoSrcRGB;
        }
    }
}

- (void)encodeNativeSourceExtractionIntoCommandBuffer:(id<MTLCommandBuffer>)cmdBuf {
    if (!cmdBuf || self.rawSrcKind == L3DVideoSrcNone || !self.rawSrcYOrRGB) return;
    id<MTLTexture> yOrRGB = self.rawSrcYOrRGB;
    if (self.rawSrcKind == L3DVideoSrcRGB && !L3DIsColorRGBFmt(yOrRGB.pixelFormat)) return;
    NSUInteger srcW = yOrRGB.width;
    NSUInteger srcH = yOrRGB.height;
    if (srcW < 160 || srcH < 90 || !cmdBuf.device) return;

    // Safety: guard only against 90-deg coded landscape-in-portrait (e.g. 1920x1080 rotated in TikTok portrait feed),
    // while allowing ultra-wide Full-SBS (ratio > 2.2) and portrait videos inside landscape players.
    NSUInteger capW = self.captureTexture.width;
    NSUInteger capH = self.captureTexture.height;
    double srcRatio = (double)MAX(srcW, srcH) / (double)MAX((NSUInteger)1, MIN(srcW, srcH));
    double capRatio = (double)MAX(capW, capH) / (double)MAX((NSUInteger)1, MIN(capW, capH));
    if (capW < capH && srcW > srcH && capRatio > 1.35 && srcRatio > 1.15 && srcRatio <= 2.2) {
        return;
    }

    // For RGB source that already has identical dimensions to captureTexture, no extra copy needed
    if (self.rawSrcKind == L3DVideoSrcRGB && srcW == capW && srcH == capH) {
        return;
    }

    if (!L3DEnsureSrcConvertPipelines(cmdBuf.device)) return;
    CAMetalLayer *host = self.hostLayer;
    id<MTLTexture> dstTex = L3DGetNativeSrcTextureForLayer(host, cmdBuf.device, srcW, srcH);
    if (!dstTex) return;

    id<MTLComputePipelineState> pso = nil;
    if (self.rawSrcKind == L3DVideoSrcNV12 && self.rawSrcUOrUV) {
        pso = gSrcNV12PSO;
    } else if (self.rawSrcKind == L3DVideoSrcYUV420P && self.rawSrcUOrUV && self.rawSrcV) {
        pso = gSrcYUV420PSO;
    } else if (self.rawSrcKind == L3DVideoSrcRGB) {
        pso = gSrcRGBPSO;
    }
    if (!pso) return;

    {
        L3DScopedNativeExtractGuard guard;
        id<MTLComputeCommandEncoder> enc = [cmdBuf computeCommandEncoder];
        if (!enc) return;
        [enc setComputePipelineState:pso];
        if (self.rawSrcKind == L3DVideoSrcNV12) {
            [enc setTexture:yOrRGB atIndex:0];
            [enc setTexture:self.rawSrcUOrUV atIndex:1];
            [enc setTexture:dstTex atIndex:2];
        } else if (self.rawSrcKind == L3DVideoSrcYUV420P) {
            [enc setTexture:yOrRGB atIndex:0];
            [enc setTexture:self.rawSrcUOrUV atIndex:1];
            [enc setTexture:self.rawSrcV atIndex:2];
            [enc setTexture:dstTex atIndex:3];
        } else {
            uint32_t isSRGB = (yOrRGB.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB ||
                               yOrRGB.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB ||
                               yOrRGB.pixelFormat == MTLPixelFormatBGR10_XR_sRGB ||
                               yOrRGB.pixelFormat == MTLPixelFormatBGRA10_XR_sRGB) ? 1u : 0u;
            [enc setTexture:yOrRGB atIndex:0];
            [enc setTexture:dstTex atIndex:1];
            [enc setBytes:&isSRGB length:sizeof(isSRGB) atIndex:0];
        }
        NSUInteger tw = MIN((NSUInteger)16, MAX((NSUInteger)1, pso.threadExecutionWidth));
        NSUInteger th = MAX((NSUInteger)1, MIN((NSUInteger)16, pso.maxTotalThreadsPerThreadgroup / tw));
        MTLSize tg = MTLSizeMake(tw, th, 1);
        MTLSize grid = MTLSizeMake((srcW + tw - 1) / tw, (srcH + th - 1) / th, 1);
        [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        [enc endEncoding];
    }

    self.nativeVideoTexture = dstTex;
    L3DSaveLastNativeVideoTexForLayer(self.hostLayer, dstTex, cmdBuf.device, capW, capH, @"MetalSrc");

    static NSInteger sLastLogKind = -1;
    static NSUInteger sLastLogW = 0, sLastLogH = 0, sLastCapW = 0, sLastCapH = 0;
    if (sLastLogKind != self.rawSrcKind || sLastLogW != srcW || sLastLogH != srcH ||
        sLastCapW != capW || sLastCapH != capH) {
        sLastLogKind = self.rawSrcKind;
        sLastLogW = srcW; sLastLogH = srcH;
        sLastCapW = capW; sLastCapH = capH;
        L3DDiagLog(@"MetalHook captured native video source: kind=%ld src=%lux%lu fmt=%lu cap=%lux%lu",
                   (long)self.rawSrcKind, (unsigned long)srcW, (unsigned long)srcH,
                   (unsigned long)yOrRGB.pixelFormat, (unsigned long)capW, (unsigned long)capH);
    }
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

static id<MTLTexture> L3DGetNativeSrcTextureForLayer(CAMetalLayer *layer, id<MTLDevice> dev, NSUInteger w, NSUInteger h) {
    if (!layer || !dev || w < 16 || h < 16) return nil;
    if (gCaptureRingLock) [gCaptureRingLock lock];
    L3DCaptureRing *ring = objc_getAssociatedObject(layer, kL3DNativeSrcRingKey);
    if (!ring ||
        ring.width != w ||
        ring.height != h ||
        ring.pixelFormat != MTLPixelFormatBGRA8Unorm ||
        ring.device != dev ||
        ring.textures.count < 3) {
        ring = [[L3DCaptureRing alloc] init];
        ring.textures = [NSMutableArray arrayWithCapacity:3];
        ring.width = w;
        ring.height = h;
        ring.pixelFormat = MTLPixelFormatBGRA8Unorm;
        ring.device = dev;
        ring.nextIndex = 0;
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                        width:w
                                                                                       height:h
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        desc.storageMode = MTLStorageModePrivate;
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> t = [dev newTextureWithDescriptor:desc];
            if (t) [ring.textures addObject:t];
        }
        objc_setAssociatedObject(layer, kL3DNativeSrcRingKey, ring, OBJC_ASSOCIATION_RETAIN);
    }
    id<MTLTexture> tex = nil;
    if (ring.textures.count > 0) {
        tex = ring.textures[ring.nextIndex % ring.textures.count];
        ring.nextIndex = (ring.nextIndex + 1) % ring.textures.count;
    }
    if (gCaptureRingLock) [gCaptureRingLock unlock];
    return tex;
}

@interface L3DLastNativeVideoCache : NSObject
@property (nonatomic, strong, nullable) id<MTLTexture> texture;
@property (nonatomic, weak, nullable) id<MTLDevice> device;
@property (nonatomic, assign) NSUInteger capWidth;
@property (nonatomic, assign) NSUInteger capHeight;
@property (nonatomic, copy, nullable) NSString *backendName;
@end

@implementation L3DLastNativeVideoCache
@end

static void L3DSaveLastNativeVideoTexForLayer(CAMetalLayer *layer,
                                              id<MTLTexture> tex,
                                              id<MTLDevice> dev,
                                              NSUInteger capW,
                                              NSUInteger capH,
                                              NSString *backendName) {
    if (!layer || !tex || !dev || capW < 16 || capH < 16) return;
    if (gCaptureRingLock) [gCaptureRingLock lock];
    L3DLastNativeVideoCache *cache = objc_getAssociatedObject(layer, kL3DLastNativeVideoTexKey);
    if (!cache) {
        cache = [[L3DLastNativeVideoCache alloc] init];
        objc_setAssociatedObject(layer, kL3DLastNativeVideoTexKey, cache, OBJC_ASSOCIATION_RETAIN);
    }
    cache.texture = tex;
    cache.device = dev;
    cache.capWidth = capW;
    cache.capHeight = capH;
    cache.backendName = backendName;
    if (gCaptureRingLock) [gCaptureRingLock unlock];
}

static id<MTLTexture> L3DCopyLastNativeVideoTexForLayer(CAMetalLayer *layer,
                                                        id<MTLDevice> dev,
                                                        NSUInteger capW,
                                                        NSUInteger capH,
                                                        NSString * __strong *outBackend) {
    if (!layer || !dev || capW < 16 || capH < 16) return nil;
    id<MTLTexture> tex = nil;
    NSString *backend = nil;
    if (gCaptureRingLock) [gCaptureRingLock lock];
    L3DLastNativeVideoCache *cache = objc_getAssociatedObject(layer, kL3DLastNativeVideoTexKey);
    if (cache && cache.texture && cache.device == dev && cache.capWidth >= 16 && cache.capHeight >= 16) {
        BOOL sameDims = (cache.capWidth == capW && cache.capHeight == capH);
        BOOL sameAspect = NO;
        if (!sameDims && ((cache.capWidth > cache.capHeight) == (capW > capH))) {
            double r1 = (double)cache.capWidth / (double)cache.capHeight;
            double r2 = (double)capW / (double)capH;
            sameAspect = (fabs(r1 - r2) < 0.05);
        }
        if (sameDims || sameAspect) {
            tex = cache.texture;
            backend = cache.backendName;
        }
    }
    if (gCaptureRingLock) [gCaptureRingLock unlock];
    if (outBackend) *outBackend = backend;
    return tex;
}

static void L3DClearLastNativeVideoTexForLayer(CAMetalLayer *layer) {
    if (!layer) return;
    if (gCaptureRingLock) [gCaptureRingLock lock];
    objc_setAssociatedObject(layer, kL3DLastNativeVideoTexKey, nil, OBJC_ASSOCIATION_RETAIN);
    if (gCaptureRingLock) [gCaptureRingLock unlock];
}

static os_unfair_lock gLatestNativeYUVLock = OS_UNFAIR_LOCK_INIT;
static id<MTLTexture> gLatestNativeYUVTex = nil;
static __weak id<MTLDevice> gLatestNativeYUVDevice = nil;
static NSUInteger gLatestNativeYUVWidth = 0;
static NSUInteger gLatestNativeYUVHeight = 0;
static L3DVideoSrcKind gLatestNativeYUVKind = L3DVideoSrcNone;
static CFTimeInterval gLatestNativeYUVTime = 0.0;
static L3DCaptureRing *gGlobalNativeYUVRing = nil;

static id<MTLTexture> L3DGetGlobalNativeYUVTexture(id<MTLDevice> dev, NSUInteger w, NSUInteger h) {
    if (!dev || w < 16 || h < 16) return nil;
    os_unfair_lock_lock(&gLatestNativeYUVLock);
    L3DCaptureRing *ring = gGlobalNativeYUVRing;
    if (!ring ||
        ring.width != w ||
        ring.height != h ||
        ring.pixelFormat != MTLPixelFormatBGRA8Unorm ||
        ring.device != dev ||
        ring.textures.count < 3) {
        ring = [[L3DCaptureRing alloc] init];
        ring.textures = [NSMutableArray arrayWithCapacity:3];
        ring.width = w;
        ring.height = h;
        ring.pixelFormat = MTLPixelFormatBGRA8Unorm;
        ring.device = dev;
        ring.nextIndex = 0;
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                        width:w
                                                                                       height:h
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        desc.storageMode = MTLStorageModePrivate;
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> t = [dev newTextureWithDescriptor:desc];
            if (t) [ring.textures addObject:t];
        }
        gGlobalNativeYUVRing = ring;
    }
    id<MTLTexture> tex = nil;
    if (ring.textures.count > 0) {
        tex = ring.textures[ring.nextIndex % ring.textures.count];
        ring.nextIndex = (ring.nextIndex + 1) % ring.textures.count;
    }
    os_unfair_lock_unlock(&gLatestNativeYUVLock);
    return tex;
}

static id<MTLTexture> L3DCopyValidLatestNativeYUV(id<MTLDevice> dev, NSUInteger capW, NSUInteger capH) {
    if (!dev || capW < 16 || capH < 16) return nil;
    id<MTLTexture> tex = nil;
    id<MTLDevice> texDev = nil;
    NSUInteger srcW = 0, srcH = 0;
    CFTimeInterval ts = 0.0;

    os_unfair_lock_lock(&gLatestNativeYUVLock);
    tex = gLatestNativeYUVTex;
    texDev = gLatestNativeYUVDevice;
    srcW = gLatestNativeYUVWidth;
    srcH = gLatestNativeYUVHeight;
    ts = gLatestNativeYUVTime;
    os_unfair_lock_unlock(&gLatestNativeYUVLock);

    if (!tex || texDev != dev || srcW < 160 || srcH < 90) return nil;
    CFTimeInterval age = CACurrentMediaTime() - ts;
    if (age < 0.0 || age >= 30.0) return nil;

    double srcRatio = (double)MAX(srcW, srcH) / (double)MAX((NSUInteger)1, MIN(srcW, srcH));
    double capRatio = (double)MAX(capW, capH) / (double)MAX((NSUInteger)1, MIN(capW, capH));
    if (capW < capH && srcW > srcH && capRatio > 1.35 && srcRatio > 1.15 && srcRatio <= 2.2) {
        return nil;
    }
    return tex;
}

static void L3DClearGlobalNativeYUV(void) {
    os_unfair_lock_lock(&gLatestNativeYUVLock);
    gLatestNativeYUVTex = nil;
    gLatestNativeYUVDevice = nil;
    gLatestNativeYUVWidth = 0;
    gLatestNativeYUVHeight = 0;
    gLatestNativeYUVKind = L3DVideoSrcNone;
    gLatestNativeYUVTime = 0.0;
    gGlobalNativeYUVRing = nil;
    os_unfair_lock_unlock(&gLatestNativeYUVLock);
}

static void L3DEncodeGlobalNativeYUVExtractionIntoCommandBuffer(id<MTLCommandBuffer> cmdBuf,
                                                               L3DCmdBufVideoSrc *cmdSrc) {
    if (!cmdBuf || !cmdBuf.device || !cmdSrc || !cmdSrc.rawSrcYOrRGB) return;
    L3DVideoSrcKind kind = cmdSrc.rawSrcKind;
    if (kind != L3DVideoSrcNV12 && kind != L3DVideoSrcYUV420P) return;
    id<MTLTexture> yTex = cmdSrc.rawSrcYOrRGB;
    id<MTLTexture> uOrUVTex = cmdSrc.rawSrcUOrUV;
    id<MTLTexture> vTex = cmdSrc.rawSrcV;
    if (kind == L3DVideoSrcNV12 && !uOrUVTex) return;
    if (kind == L3DVideoSrcYUV420P && (!uOrUVTex || !vTex)) return;

    NSUInteger srcW = yTex.width;
    NSUInteger srcH = yTex.height;
    if (srcW < 160 || srcH < 90) return;

    id<MTLDevice> dev = cmdBuf.device;
    if (!L3DEnsureSrcConvertPipelines(dev)) return;
    id<MTLTexture> dstTex = L3DGetGlobalNativeYUVTexture(dev, srcW, srcH);
    if (!dstTex) return;

    id<MTLComputePipelineState> pso = (kind == L3DVideoSrcNV12) ? gSrcNV12PSO : gSrcYUV420PSO;
    if (!pso) return;

    {
        L3DScopedNativeExtractGuard guard;
        id<MTLComputeCommandEncoder> enc = [cmdBuf computeCommandEncoder];
        if (!enc) return;
        [enc setComputePipelineState:pso];
        if (kind == L3DVideoSrcNV12) {
            [enc setTexture:yTex atIndex:0];
            [enc setTexture:uOrUVTex atIndex:1];
            [enc setTexture:dstTex atIndex:2];
        } else {
            [enc setTexture:yTex atIndex:0];
            [enc setTexture:uOrUVTex atIndex:1];
            [enc setTexture:vTex atIndex:2];
            [enc setTexture:dstTex atIndex:3];
        }
        NSUInteger tw = MIN((NSUInteger)16, MAX((NSUInteger)1, pso.threadExecutionWidth));
        NSUInteger th = MAX((NSUInteger)1, MIN((NSUInteger)16, pso.maxTotalThreadsPerThreadgroup / tw));
        MTLSize tg = MTLSizeMake(tw, th, 1);
        MTLSize grid = MTLSizeMake((srcW + tw - 1) / tw, (srcH + th - 1) / th, 1);
        [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        [enc endEncoding];
    }

    [cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull completedCB) {
        (void)yTex;
        (void)uOrUVTex;
        (void)vTex;
        if (completedCB.status == MTLCommandBufferStatusError) return;
        if (![L3DEngine shared].isActive) return;
        os_unfair_lock_lock(&gLatestNativeYUVLock);
        gLatestNativeYUVTex = dstTex;
        gLatestNativeYUVDevice = dev;
        gLatestNativeYUVWidth = srcW;
        gLatestNativeYUVHeight = srcH;
        gLatestNativeYUVKind = kind;
        gLatestNativeYUVTime = CACurrentMediaTime();
        os_unfair_lock_unlock(&gLatestNativeYUVLock);

        static NSInteger sLastGlobalLogKind = -1;
        static NSUInteger sLastGlobalLogW = 0, sLastGlobalLogH = 0;
        if (sLastGlobalLogKind != kind || sLastGlobalLogW != srcW || sLastGlobalLogH != srcH) {
            sLastGlobalLogKind = kind;
            sLastGlobalLogW = srcW;
            sLastGlobalLogH = srcH;
            L3DDiagLog(@"MetalHook captured cross-CB native YUV: kind=%ld src=%lux%lu fmt=%lu",
                       (long)kind, (unsigned long)srcW, (unsigned long)srcH,
                       (unsigned long)yTex.pixelFormat);
        }
    }];
}

static void L3DAttachCmdSrcToEncoder(id<MTLCommandBuffer> cmdBuf, id enc) {
    if (!cmdBuf || !enc) return;
    L3DCmdBufVideoSrc *cmdSrc = objc_getAssociatedObject(cmdBuf, kL3DCmdBufSrcKey);
    if (!cmdSrc) {
        cmdSrc = [[L3DCmdBufVideoSrc alloc] init];
        objc_setAssociatedObject(cmdBuf, kL3DCmdBufSrcKey, cmdSrc, OBJC_ASSOCIATION_RETAIN);
    }
    objc_setAssociatedObject(enc, kL3DEncoderCmdSrcKey, cmdSrc, OBJC_ASSOCIATION_RETAIN);
}

static void L3DHookRenderEncoderClass(Class encCls) {
    if (!encCls) return;
    NSString *clsName = NSStringFromClass(encCls);
    NSString *hookKey = [@"R:" stringByAppendingString:clsName];
    os_unfair_lock_lock(&gHookedEncoderLock);
    if (!gHookedEncoderClasses) gHookedEncoderClasses = [NSMutableSet set];
    if ([gHookedEncoderClasses containsObject:hookKey]) {
        os_unfair_lock_unlock(&gHookedEncoderLock);
        return;
    }
    [gHookedEncoderClasses addObject:hookKey];
    os_unfair_lock_unlock(&gHookedEncoderLock);

    // Hook setFragmentTexture:atIndex:
    {
        SEL sel = @selector(setFragmentTexture:atIndex:);
        Method m = class_getInstanceMethod(encCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^(id self, id<MTLTexture> tex, NSUInteger idx) {
                if (!tlsInL3DNativeExtract && tex && idx < 8) {
                    L3DWeakProxyBox *box = objc_getAssociatedObject(self, kL3DEncoderProxyKey);
                    L3DProxyDrawable *proxy = box.proxy;
                    L3DCmdBufVideoSrc *cmdSrc = objc_getAssociatedObject(self, kL3DEncoderCmdSrcKey);
                    if (proxy || cmdSrc) {
                        L3DLogTextureBindingIfNeeded("Render", tex, idx);
                        if (proxy) {
                            [proxy recordFragmentSourceTexture:tex atIndex:idx];
                        }
                        if (cmdSrc) {
                            [cmdSrc recordTexture:tex atIndex:idx allowWritableRGB:YES];
                        }
                    }
                }
                if (orig) ((void (*)(id, SEL, id<MTLTexture>, NSUInteger))orig)(self, sel, tex, idx);
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(encCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    // Hook setFragmentTextures:withRange:
    {
        SEL sel = @selector(setFragmentTextures:withRange:);
        Method m = class_getInstanceMethod(encCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^(id self, const id<MTLTexture> *textures, NSRange range) {
                if (!tlsInL3DNativeExtract && textures && range.length > 0 && range.location < 8) {
                    L3DWeakProxyBox *box = objc_getAssociatedObject(self, kL3DEncoderProxyKey);
                    L3DProxyDrawable *proxy = box.proxy;
                    L3DCmdBufVideoSrc *cmdSrc = objc_getAssociatedObject(self, kL3DEncoderCmdSrcKey);
                    if (proxy || cmdSrc) {
                        NSUInteger end = MIN((NSUInteger)8, range.location + range.length);
                        for (NSUInteger i = range.location; i < end; i++) {
                            id<MTLTexture> tex = textures[i - range.location];
                            if (tex) {
                                L3DLogTextureBindingIfNeeded("Render", tex, i);
                                if (proxy) [proxy recordFragmentSourceTexture:tex atIndex:i];
                                if (cmdSrc) [cmdSrc recordTexture:tex atIndex:i allowWritableRGB:YES];
                            }
                        }
                    }
                }
                if (orig) ((void (*)(id, SEL, const id<MTLTexture> *, NSRange))orig)(self, sel, textures, range);
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(encCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    L3DDiagLog(@"MetalHook hooked renderEncoder class %@", clsName);
}

static void L3DHookComputeEncoderClass(Class encCls) {
    if (!encCls) return;
    NSString *clsName = NSStringFromClass(encCls);
    NSString *hookKey = [@"C:" stringByAppendingString:clsName];
    os_unfair_lock_lock(&gHookedEncoderLock);
    if (!gHookedEncoderClasses) gHookedEncoderClasses = [NSMutableSet set];
    if ([gHookedEncoderClasses containsObject:hookKey]) {
        os_unfair_lock_unlock(&gHookedEncoderLock);
        return;
    }
    [gHookedEncoderClasses addObject:hookKey];
    os_unfair_lock_unlock(&gHookedEncoderLock);

    // Hook setTexture:atIndex:
    {
        SEL sel = @selector(setTexture:atIndex:);
        Method m = class_getInstanceMethod(encCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^(id self, id<MTLTexture> tex, NSUInteger idx) {
                if (!tlsInL3DNativeExtract && tex && idx < 8) {
                    L3DCmdBufVideoSrc *cmdSrc = objc_getAssociatedObject(self, kL3DEncoderCmdSrcKey);
                    if (cmdSrc) {
                        L3DLogTextureBindingIfNeeded("Compute", tex, idx);
                        [cmdSrc recordTexture:tex atIndex:idx allowWritableRGB:NO];
                    }
                }
                if (orig) ((void (*)(id, SEL, id<MTLTexture>, NSUInteger))orig)(self, sel, tex, idx);
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(encCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    // Hook setTextures:withRange:
    {
        SEL sel = @selector(setTextures:withRange:);
        Method m = class_getInstanceMethod(encCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^(id self, const id<MTLTexture> *textures, NSRange range) {
                if (!tlsInL3DNativeExtract && textures && range.length > 0 && range.location < 8) {
                    L3DCmdBufVideoSrc *cmdSrc = objc_getAssociatedObject(self, kL3DEncoderCmdSrcKey);
                    if (cmdSrc) {
                        NSUInteger end = MIN((NSUInteger)8, range.location + range.length);
                        for (NSUInteger i = range.location; i < end; i++) {
                            id<MTLTexture> tex = textures[i - range.location];
                            if (tex) {
                                L3DLogTextureBindingIfNeeded("Compute", tex, i);
                                [cmdSrc recordTexture:tex atIndex:i allowWritableRGB:NO];
                            }
                        }
                    }
                }
                if (orig) ((void (*)(id, SEL, const id<MTLTexture> *, NSRange))orig)(self, sel, textures, range);
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(encCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    L3DDiagLog(@"MetalHook hooked computeEncoder class %@", clsName);
}

static void L3DHookBlitEncoderClass(Class encCls) {
    if (!encCls) return;
    NSString *clsName = NSStringFromClass(encCls);
    NSString *hookKey = [@"B:" stringByAppendingString:clsName];
    os_unfair_lock_lock(&gHookedEncoderLock);
    if (!gHookedEncoderClasses) gHookedEncoderClasses = [NSMutableSet set];
    if ([gHookedEncoderClasses containsObject:hookKey]) {
        os_unfair_lock_unlock(&gHookedEncoderLock);
        return;
    }
    [gHookedEncoderClasses addObject:hookKey];
    os_unfair_lock_unlock(&gHookedEncoderLock);

    // Hook copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:
    {
        SEL sel = @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:);
        Method m = class_getInstanceMethod(encCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^(id self,
                         id<MTLTexture> srcTex, NSUInteger srcSlice, NSUInteger srcLevel,
                         MTLOrigin srcOrigin, MTLSize srcSize,
                         id<MTLTexture> dstTex, NSUInteger dstSlice, NSUInteger dstLevel,
                         MTLOrigin dstOrigin) {
                if (!tlsInL3DNativeExtract && srcTex && [L3DEngine shared].isActive) {
                    L3DCmdBufVideoSrc *cmdSrc = objc_getAssociatedObject(self, kL3DEncoderCmdSrcKey);
                    L3DProxyDrawable *proxy = nil;
                    if (dstTex) {
                        os_unfair_lock_lock(&gActiveCaptureMapLock);
                        if (gActiveCaptureMap) {
                            proxy = [gActiveCaptureMap objectForKey:dstTex];
                            if (!proxy && dstTex.parentTexture) {
                                proxy = [gActiveCaptureMap objectForKey:dstTex.parentTexture];
                            }
                        }
                        os_unfair_lock_unlock(&gActiveCaptureMapLock);
                    }
                    if (cmdSrc || proxy) {
                        L3DLogTextureBindingIfNeeded("Blit", srcTex, 0);
                        if (cmdSrc) {
                            [cmdSrc recordTexture:srcTex atIndex:0 allowWritableRGB:YES];
                        }
                        if (proxy) {
                            [proxy recordFragmentSourceTexture:srcTex atIndex:0];
                        }
                    }
                }
                if (orig) {
                    ((void (*)(id, SEL, id<MTLTexture>, NSUInteger, NSUInteger, MTLOrigin, MTLSize,
                               id<MTLTexture>, NSUInteger, NSUInteger, MTLOrigin))orig)
                        (self, sel, srcTex, srcSlice, srcLevel, srcOrigin, srcSize,
                         dstTex, dstSlice, dstLevel, dstOrigin);
                }
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(encCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    // Also hook 2-arg convenience copyFromTexture:toTexture: if implemented
    {
        SEL sel = @selector(copyFromTexture:toTexture:);
        Method m = class_getInstanceMethod(encCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^(id self, id<MTLTexture> srcTex, id<MTLTexture> dstTex) {
                if (!tlsInL3DNativeExtract && srcTex && [L3DEngine shared].isActive) {
                    L3DCmdBufVideoSrc *cmdSrc = objc_getAssociatedObject(self, kL3DEncoderCmdSrcKey);
                    L3DProxyDrawable *proxy = nil;
                    if (dstTex) {
                        os_unfair_lock_lock(&gActiveCaptureMapLock);
                        if (gActiveCaptureMap) {
                            proxy = [gActiveCaptureMap objectForKey:dstTex];
                            if (!proxy && dstTex.parentTexture) {
                                proxy = [gActiveCaptureMap objectForKey:dstTex.parentTexture];
                            }
                        }
                        os_unfair_lock_unlock(&gActiveCaptureMapLock);
                    }
                    if (cmdSrc || proxy) {
                        L3DLogTextureBindingIfNeeded("Blit", srcTex, 0);
                        if (cmdSrc) {
                            [cmdSrc recordTexture:srcTex atIndex:0 allowWritableRGB:YES];
                        }
                        if (proxy) {
                            [proxy recordFragmentSourceTexture:srcTex atIndex:0];
                        }
                    }
                }
                if (orig) ((void (*)(id, SEL, id<MTLTexture>, id<MTLTexture>))orig)(self, sel, srcTex, dstTex);
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(encCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    L3DDiagLog(@"MetalHook hooked blitEncoder class %@", clsName);
}

// MARK: - Swizzled CAMetalLayer & MTLCommandBuffer Methods

static IMP orig_nextDrawable = NULL;
static id<CAMetalDrawable> swizzled_nextDrawable(CAMetalLayer *self, SEL _cmd) {
    id<CAMetalDrawable> real = ((id<CAMetalDrawable>(*)(id, SEL))orig_nextDrawable)(self, _cmd);
    if (!real || L3DIsOwnMetalLayer(self)) {
        return real;
    }

    // Never double-intercept com.zj.live3d (PtCoreObjC hook handles its MTKView directly!).
    // CRITICAL: Check host bundleIdentifier, NOT NSClassFromString(@"PtCoreObjC"), because
    // when Live3D loads ptcore.framework in ShenAI mode inside another app (e.g. Bilibili),
    // PtCoreObjC exists in-process and we MUST still intercept CAMetalLayer!
    static BOOL sIsShenAIHostApp = NO;
    static dispatch_once_t hostCheckOnce;
    dispatch_once(&hostCheckOnce, ^{
        sIsShenAIHostApp = [[NSBundle mainBundle].bundleIdentifier isEqualToString:@"com.zj.live3d"];
    });
    if (sIsShenAIHostApp) {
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

    L3DProxyDrawable *proxy = [[L3DProxyDrawable alloc] initWithRealDrawable:real
                                                                   hostLayer:self
                                                              alignedOverlay:alignedOverlay
                                                              captureTexture:capTex
                                                                        geom:geom
                                                           useAlignedOverlay:useAlignedOverlay
                                                                 isLandscape:isLandscape];
    os_unfair_lock_lock(&gActiveCaptureMapLock);
    if (!gActiveCaptureMap) gActiveCaptureMap = [NSMapTable weakToWeakObjectsMapTable];
    [gActiveCaptureMap setObject:proxy forKey:capTex];
    os_unfair_lock_unlock(&gActiveCaptureMapLock);
    return proxy;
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

    // 4. renderCommandEncoderWithDescriptor: (intercepts native decoded video source textures!)
    {
        SEL sel = @selector(renderCommandEncoderWithDescriptor:);
        Method m = class_getInstanceMethod(cbCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^id<MTLRenderCommandEncoder>(id<MTLCommandBuffer> self, MTLRenderPassDescriptor *desc) {
                id<MTLRenderCommandEncoder> enc = orig ? ((id<MTLRenderCommandEncoder>(*)(id, SEL, MTLRenderPassDescriptor *))orig)(self, sel, desc) : nil;
                if (enc && desc && [L3DEngine shared].isActive && !tlsInL3DNativeExtract) {
                    id<MTLTexture> colorTex = desc.colorAttachments[0].texture;
                    if (colorTex) {
                        L3DProxyDrawable *proxy = nil;
                        os_unfair_lock_lock(&gActiveCaptureMapLock);
                        if (gActiveCaptureMap) {
                            proxy = [gActiveCaptureMap objectForKey:colorTex];
                            if (!proxy && colorTex.parentTexture) {
                                proxy = [gActiveCaptureMap objectForKey:colorTex.parentTexture];
                            }
                        }
                        os_unfair_lock_unlock(&gActiveCaptureMapLock);
                        L3DHookRenderEncoderClass(object_getClass(enc));
                        if (proxy) {
                            L3DWeakProxyBox *box = [[L3DWeakProxyBox alloc] init];
                            box.proxy = proxy;
                            objc_setAssociatedObject(enc, kL3DEncoderProxyKey, box, OBJC_ASSOCIATION_RETAIN);
                        }
                        // Also record native YUV/RGB video sources across multi-pass encoders on the same command buffer
                        L3DAttachCmdSrcToEncoder(self, enc);
                    }
                }
                return enc;
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(cbCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    // 4b. computeCommandEncoder / computeCommandEncoderWithDescriptor: / computeCommandEncoderWithDispatchType:
    {
        SEL sel = @selector(computeCommandEncoder);
        Method m = class_getInstanceMethod(cbCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^id<MTLComputeCommandEncoder>(id<MTLCommandBuffer> self) {
                id<MTLComputeCommandEncoder> enc = orig ? ((id<MTLComputeCommandEncoder>(*)(id, SEL))orig)(self, sel) : nil;
                if (enc && [L3DEngine shared].isActive && !tlsInL3DNativeExtract) {
                    L3DHookComputeEncoderClass(object_getClass(enc));
                    L3DAttachCmdSrcToEncoder(self, enc);
                }
                return enc;
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(cbCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }
    {
        SEL sel = @selector(computeCommandEncoderWithDescriptor:);
        Method m = class_getInstanceMethod(cbCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^id<MTLComputeCommandEncoder>(id<MTLCommandBuffer> self, MTLComputePassDescriptor *desc) {
                id<MTLComputeCommandEncoder> enc = orig ? ((id<MTLComputeCommandEncoder>(*)(id, SEL, MTLComputePassDescriptor *))orig)(self, sel, desc) : nil;
                if (enc && [L3DEngine shared].isActive && !tlsInL3DNativeExtract) {
                    L3DHookComputeEncoderClass(object_getClass(enc));
                    L3DAttachCmdSrcToEncoder(self, enc);
                }
                return enc;
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(cbCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }
    {
        SEL sel = @selector(computeCommandEncoderWithDispatchType:);
        Method m = class_getInstanceMethod(cbCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^id<MTLComputeCommandEncoder>(id<MTLCommandBuffer> self, MTLDispatchType dispatchType) {
                id<MTLComputeCommandEncoder> enc = orig ? ((id<MTLComputeCommandEncoder>(*)(id, SEL, MTLDispatchType))orig)(self, sel, dispatchType) : nil;
                if (enc && [L3DEngine shared].isActive && !tlsInL3DNativeExtract) {
                    L3DHookComputeEncoderClass(object_getClass(enc));
                    L3DAttachCmdSrcToEncoder(self, enc);
                }
                return enc;
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(cbCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    // 4c. blitCommandEncoder / blitCommandEncoderWithDescriptor:
    {
        SEL sel = @selector(blitCommandEncoder);
        Method m = class_getInstanceMethod(cbCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^id<MTLBlitCommandEncoder>(id<MTLCommandBuffer> self) {
                id<MTLBlitCommandEncoder> enc = orig ? ((id<MTLBlitCommandEncoder>(*)(id, SEL))orig)(self, sel) : nil;
                if (enc && [L3DEngine shared].isActive && !tlsInL3DNativeExtract) {
                    L3DHookBlitEncoderClass(object_getClass(enc));
                    L3DAttachCmdSrcToEncoder(self, enc);
                }
                return enc;
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(cbCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }
    {
        SEL sel = @selector(blitCommandEncoderWithDescriptor:);
        Method m = class_getInstanceMethod(cbCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^id<MTLBlitCommandEncoder>(id<MTLCommandBuffer> self, MTLBlitPassDescriptor *desc) {
                id<MTLBlitCommandEncoder> enc = orig ? ((id<MTLBlitCommandEncoder>(*)(id, SEL, MTLBlitPassDescriptor *))orig)(self, sel, desc) : nil;
                if (enc && [L3DEngine shared].isActive && !tlsInL3DNativeExtract) {
                    L3DHookBlitEncoderClass(object_getClass(enc));
                    L3DAttachCmdSrcToEncoder(self, enc);
                }
                return enc;
            };
            IMP tramp = imp_implementationWithBlock(block);
            if (!class_addMethod(cbCls, sel, tramp, method_getTypeEncoding(m))) {
                orig = method_setImplementation(m, tramp);
            }
        }
    }

    // 5. commit
    {
        SEL sel = @selector(commit);
        Method m = class_getInstanceMethod(cbCls, sel);
        if (m) {
            __block IMP orig = method_getImplementation(m);
            id block = ^(id<MTLCommandBuffer> self) {
                L3DProxyDrawable *proxy = objc_getAssociatedObject(self, kL3DPendingProxyKey);
                L3DCmdBufVideoSrc *cmdSrc = objc_getAssociatedObject(self, kL3DCmdBufSrcKey);
                if (cmdSrc) {
                    objc_setAssociatedObject(self, kL3DCmdBufSrcKey, nil, OBJC_ASSOCIATION_ASSIGN);
                }
                if (proxy) {
                    objc_setAssociatedObject(self, kL3DPendingProxyKey, nil, OBJC_ASSOCIATION_ASSIGN);
                    // Promote native YUV (highest priority) or non-capture-sized RGB from earlier passes on this CB
                    if (cmdSrc) {
                        BOOL cmdIsYUV = (cmdSrc.rawSrcKind == L3DVideoSrcNV12 || cmdSrc.rawSrcKind == L3DVideoSrcYUV420P);
                        BOOL proxyIsYUV = (proxy.rawSrcKind == L3DVideoSrcNV12 || proxy.rawSrcKind == L3DVideoSrcYUV420P);
                        if (cmdIsYUV && !proxyIsYUV && cmdSrc.rawSrcYOrRGB &&
                            cmdSrc.rawSrcYOrRGB != proxy.captureTexture &&
                            cmdSrc.rawSrcYOrRGB.parentTexture != proxy.captureTexture) {
                            proxy.rawSrcYOrRGB = cmdSrc.rawSrcYOrRGB;
                            proxy.rawSrcUOrUV = cmdSrc.rawSrcUOrUV;
                            proxy.rawSrcV = cmdSrc.rawSrcV;
                            proxy.rawSrcKind = cmdSrc.rawSrcKind;
                        } else if (!proxyIsYUV) {
                            id<MTLTexture> bestRGB = [cmdSrc bestRGBCandidateAvoidingCaptureTexture:proxy.captureTexture];
                            if (bestRGB) {
                                NSUInteger capW = proxy.captureTexture.width;
                                NSUInteger capH = proxy.captureTexture.height;
                                BOOL bestDiffCap = (bestRGB.width != capW || bestRGB.height != capH);
                                BOOL proxyHasRGB = (proxy.rawSrcKind == L3DVideoSrcRGB && proxy.rawSrcYOrRGB != nil);
                                BOOL proxyDiffCap = proxyHasRGB && (proxy.rawSrcYOrRGB.width != capW || proxy.rawSrcYOrRGB.height != capH);
                                if (!proxyHasRGB ||
                                    (bestDiffCap && !proxyDiffCap) ||
                                    (bestDiffCap == proxyDiffCap && (bestRGB.width * bestRGB.height > proxy.rawSrcYOrRGB.width * proxy.rawSrcYOrRGB.height))) {
                                    proxy.rawSrcYOrRGB = bestRGB;
                                    proxy.rawSrcUOrUV = nil;
                                    proxy.rawSrcV = nil;
                                    proxy.rawSrcKind = L3DVideoSrcRGB;
                                }
                            }
                        }
                    }
                    // Extract native decoded video source on this same command buffer BEFORE commit
                    // so source YUV/RGB textures are 100% live and synchronized without any CPU stall!
                    [proxy encodeNativeSourceExtractionIntoCommandBuffer:self];
                    [self addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull completedCB) {
                        [proxy renderAndPresentOnBackgroundQueue];
                    }];
                } else if (cmdSrc && [L3DEngine shared].isActive && !tlsInL3DNativeExtract) {
                    // Cross-CommandBuffer native YUV extraction (e.g. player decodes/converts YUV in cb1,
                    // then presents the composited screen-sized canvas in cb2!)
                    L3DEncodeGlobalNativeYUVExtractionIntoCommandBuffer(self, cmdSrc);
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

        // Hide aligned overlays, restore host CAMetalLayer colorspace/filters, and release cross-CB YUV ring when 3D turns OFF
        [[NSNotificationCenter defaultCenter] addObserverForName:L3DEngineStateDidChangeNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            if (![L3DEngine shared].isActive) {
                L3DClearGlobalNativeYUV();
                if (gTrackedMetalLock && gTrackedHostMetalLayers) {
                    [gTrackedMetalLock lock];
                    NSArray<CAMetalLayer *> *layers = gTrackedHostMetalLayers.allObjects;
                    [gTrackedMetalLock unlock];
                    for (CAMetalLayer *lay in layers) {
                        L3DClearLastNativeVideoTexForLayer(lay);
                        L3DRestoreHostLayerStyleOnMain(lay);
                    }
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
