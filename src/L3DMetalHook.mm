#import "L3DMetalHook.h"
#import "L3DEngine.h"
#import "L3DPathAndHooks.h"
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <atomic>
#import <objc/runtime.h>
#import <os/lock.h>

static const void *kL3DOwnLayerKey = &kL3DOwnLayerKey;
static const void *kL3DCaptureTextureKey = &kL3DCaptureTextureKey;
static const void *kL3DPendingProxyKey = &kL3DPendingProxyKey;
static const void *kL3DMetalGeomCacheKey = &kL3DMetalGeomCacheKey;

static std::atomic<bool> gMetalRenderInFlight{false};
static std::atomic<double> gMetalRenderStartTime{0.0};
static NSHashTable<CAMetalLayer *> *gTrackedHostMetalLayers = nil;
static NSLock *gTrackedMetalLock = nil;
static NSLock *gCaptureRingLock = nil;
static dispatch_queue_t gMetal3DRenderQueue = nil;
static id<MTLCommandQueue> gFallbackBlitQueue = nil;

@interface L3DMetalLayerGeomCache : NSObject {
    os_unfair_lock _lock;
    CGRect _rectPx;
    BOOL _hasRect;
    CFTimeInterval _lastSyncTime;
    std::atomic<bool> _syncScheduled;
}
- (BOOL)getRectPx:(CGRect *)outRect age:(CFTimeInterval *)outAge;
- (void)setRectPx:(CGRect)rectPx time:(CFTimeInterval)now;
- (BOOL)tryScheduleSync;
- (void)finishSync;
@end

@implementation L3DMetalLayerGeomCache
- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _rectPx = CGRectZero;
        _hasRect = NO;
        _lastSyncTime = 0.0;
        _syncScheduled.store(false, std::memory_order_relaxed);
    }
    return self;
}
- (BOOL)getRectPx:(CGRect *)outRect age:(CFTimeInterval *)outAge {
    os_unfair_lock_lock(&_lock);
    BOOL ok = _hasRect;
    if (ok && outRect) *outRect = _rectPx;
    if (outAge) *outAge = _hasRect ? (CACurrentMediaTime() - _lastSyncTime) : 999.0;
    os_unfair_lock_unlock(&_lock);
    return ok;
}
- (void)setRectPx:(CGRect)rectPx time:(CFTimeInterval)now {
    os_unfair_lock_lock(&_lock);
    _rectPx = rectPx;
    _hasRect = YES;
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

static CGRect L3DComputeMetalLayerRectPxOnMainThread(CAMetalLayer *layer, CGFloat scale) {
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
        return CGRectZero;
    }
    CGRect rectInWin = [layer convertRect:layer.bounds toLayer:winLayer];
    CGRect clipped = CGRectIntersection(rectInWin, winLayer.bounds);
    if (CGRectIsNull(clipped) || CGRectIsEmpty(clipped)) {
        return CGRectZero;
    }
    return CGRectMake(MAX(0.0, round(clipped.origin.x * scale)),
                      MAX(0.0, round(clipped.origin.y * scale)),
                      MAX(2.0, round(clipped.size.width * scale)),
                      MAX(2.0, round(clipped.size.height * scale)));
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
@property (nonatomic, strong) id<MTLTexture> captureTexture;
@property (nonatomic, assign) CGRect capturedRectPx;
@property (nonatomic, assign) BOOL capturedIsLandscape;
- (instancetype)initWithRealDrawable:(id<CAMetalDrawable>)real
                      captureTexture:(id<MTLTexture>)capture
                              rectPx:(CGRect)rectPx
                         isLandscape:(BOOL)isLandscape;
- (void)blitFallbackAndPresent;
- (void)renderAndPresentOnBackgroundQueue;
@end

@implementation L3DProxyDrawable

- (instancetype)initWithRealDrawable:(id<CAMetalDrawable>)real
                      captureTexture:(id<MTLTexture>)capture
                              rectPx:(CGRect)rectPx
                         isLandscape:(BOOL)isLandscape {
    self = [super init];
    if (self) {
        _realDrawable = real;
        _captureTexture = capture;
        _capturedRectPx = rectPx;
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
            id<MTLTexture> dstTex = self.realDrawable.texture;
            BOOL ok = NO;
            if (dstTex && [L3DEngine shared].isActive) {
                MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                rpd.colorAttachments[0].texture = dstTex;
                rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
                rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

                ok = [[L3DEngine shared] renderTexture:self.captureTexture
                                            toDrawable:self.realDrawable
                                  renderPassDescriptor:rpd
                                            viewRectPx:self.capturedRectPx
                                           isLandscape:self.capturedIsLandscape
                                        overrideSource:[L3DEngine shared].sourceFormat
                                          forCalibMode:NO
                                               backend:@"Metal"];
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

    // Snapshot geometry safely (avoid accessing [UIScreen mainScreen] off main thread!)
    static std::atomic<double> gCachedMetalNativeScale{0.0};
    if (gCachedMetalNativeScale.load(std::memory_order_relaxed) < 1.0 && [NSThread isMainThread]) {
        gCachedMetalNativeScale.store([UIScreen mainScreen].nativeScale, std::memory_order_release);
    }
    double cachedScale = gCachedMetalNativeScale.load(std::memory_order_acquire);
    CGFloat scale = (self.contentsScale > 0.5) ? self.contentsScale : (cachedScale >= 1.0 ? cachedScale : 3.0);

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

    CGRect rectPx = CGRectMake(0, 0, (CGFloat)realTex.width, (CGFloat)realTex.height);
    if ([NSThread isMainThread]) {
        CGRect computed = L3DComputeMetalLayerRectPxOnMainThread(self, scale);
        if (computed.size.width >= 2.0 && computed.size.height >= 2.0) {
            rectPx = computed;
            [geomCache setRectPx:rectPx time:CACurrentMediaTime()];
        }
    } else {
        CGRect cachedRect = CGRectZero;
        CFTimeInterval age = 999.0;
        if ([geomCache getRectPx:&cachedRect age:&age] && cachedRect.size.width >= 2.0 && cachedRect.size.height >= 2.0) {
            rectPx = cachedRect;
        }
        if (age > 0.25 && [geomCache tryScheduleSync]) {
            __weak CAMetalLayer *weakLayer = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                CAMetalLayer *strongLayer = weakLayer;
                if (strongLayer) {
                    double sc = [UIScreen mainScreen].nativeScale;
                    if (sc >= 1.0) gCachedMetalNativeScale.store(sc, std::memory_order_release);
                    CGFloat s = (strongLayer.contentsScale > 0.5) ? strongLayer.contentsScale : (sc >= 1.0 ? sc : 3.0);
                    CGRect computed = L3DComputeMetalLayerRectPxOnMainThread(strongLayer, s);
                    if (computed.size.width >= 2.0 && computed.size.height >= 2.0) {
                        [geomCache setRectPx:computed time:CACurrentMediaTime()];
                    }
                }
                [geomCache finishSync];
            });
        }
    }
    BOOL isLandscape = L3DCurrentScreenIsLandscape(realTex.width, realTex.height);

    return [[L3DProxyDrawable alloc] initWithRealDrawable:real
                                           captureTexture:capTex
                                                   rectPx:rectPx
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
