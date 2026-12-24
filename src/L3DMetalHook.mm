#import "L3DMetalHook.h"
#import "L3DEngine.h"
#import "L3DPathAndHooks.h"
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <atomic>
#import <objc/runtime.h>

static const void *kL3DOwnLayerKey = &kL3DOwnLayerKey;
static const void *kL3DCaptureTextureKey = &kL3DCaptureTextureKey;
static const void *kL3DPendingProxyKey = &kL3DPendingProxyKey;

static std::atomic<bool> gMetalRenderInFlight{false};
static std::atomic<double> gMetalRenderStartTime{0.0};
static NSHashTable<CAMetalLayer *> *gTrackedHostMetalLayers = nil;
static NSLock *gTrackedMetalLock = nil;
static dispatch_queue_t gMetal3DRenderQueue = nil;
static id<MTLCommandQueue> gFallbackBlitQueue = nil;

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

@interface L3DProxyDrawable : NSObject <CAMetalDrawable>
@property (nonatomic, strong) id<CAMetalDrawable> realDrawable;
@property (nonatomic, strong) id<MTLTexture> captureTexture;
@property (nonatomic, assign) CGRect capturedRectPx;
@property (nonatomic, assign) BOOL capturedIsLandscape;
@property (nonatomic, assign) BOOL presented;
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
        _presented = NO;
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
    if (self.presented) return;
    self.presented = YES;
    id<MTLTexture> dstTex = self.realDrawable.texture;
    if (!dstTex || !self.captureTexture) {
        [self.realDrawable present];
        return;
    }
    id<MTLCommandQueue> q = L3DGetFallbackBlitQueue(dstTex.device);
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    NSUInteger w = MIN(self.captureTexture.width, dstTex.width);
    NSUInteger h = MIN(self.captureTexture.height, dstTex.height);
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
    if (self.presented) return;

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
        self.presented = YES;
        return;
    }
    gMetalRenderStartTime.store(now, std::memory_order_relaxed);
    self.presented = YES;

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
                self.presented = NO;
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
        desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        desc.storageMode = MTLStorageModePrivate;
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> tex = [refTex.device newTextureWithDescriptor:desc];
            if (tex) [ring.textures addObject:tex];
        }
        objc_setAssociatedObject(layer, kL3DCaptureTextureKey, ring, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (ring.textures.count == 0) return nil;
    id<MTLTexture> tex = ring.textures[ring.nextIndex % ring.textures.count];
    ring.nextIndex = (ring.nextIndex + 1) % ring.textures.count;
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
    static CGFloat gCachedMetalNativeScale = 0.0;
    if (gCachedMetalNativeScale < 1.0 && [NSThread isMainThread]) {
        gCachedMetalNativeScale = [UIScreen mainScreen].nativeScale;
    }
    CGFloat scale = (self.contentsScale > 0.5) ? self.contentsScale : (gCachedMetalNativeScale >= 1.0 ? gCachedMetalNativeScale : 3.0);
    CGRect rectPx = CGRectMake(0, 0, (CGFloat)realTex.width, (CGFloat)realTex.height);
    if ([NSThread isMainThread]) {
        CALayer *rootLayer = self;
        while (rootLayer.superlayer) rootLayer = rootLayer.superlayer;
        if (rootLayer) {
            CGRect rectInWin = [self convertRect:self.bounds toLayer:rootLayer];
            CGRect clipped = CGRectIntersection(rectInWin, rootLayer.bounds);
            if (!CGRectIsNull(clipped) && !CGRectIsEmpty(clipped)) {
                rectPx = CGRectMake(round(clipped.origin.x * scale), round(clipped.origin.y * scale),
                                    MAX(2.0, round(clipped.size.width * scale)), MAX(2.0, round(clipped.size.height * scale)));
            }
        }
    }
    BOOL isLandscape = L3DCurrentScreenIsLandscape(realTex.width, realTex.height);

    return [[L3DProxyDrawable alloc] initWithRealDrawable:real
                                           captureTexture:capTex
                                                   rectPx:rectPx
                                              isLandscape:isLandscape];
}

static NSMutableDictionary<NSString *, NSValue *> *L3DMetalOrigIMPMap(void) {
    static NSMutableDictionary<NSString *, NSValue *> *map = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        map = [NSMutableDictionary dictionary];
    });
    return map;
}

static NSLock *L3DMetalOrigIMPLock(void) {
    static NSLock *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [[NSLock alloc] init];
    });
    return lock;
}

static IMP L3DMetalLookupOrigIMP(id obj, SEL sel) {
    Class cur = object_getClass(obj);
    NSString *selName = NSStringFromSelector(sel);
    NSLock *lock = L3DMetalOrigIMPLock();
    NSMutableDictionary<NSString *, NSValue *> *map = L3DMetalOrigIMPMap();
    IMP found = NULL;
    [lock lock];
    while (cur && !found) {
        NSString *key = [NSString stringWithFormat:@"%@::%@", NSStringFromClass(cur), selName];
        NSValue *v = map[key];
        if (v) {
            found = (IMP)v.pointerValue;
            break;
        }
        cur = class_getSuperclass(cur);
    }
    [lock unlock];
    return found;
}

static void L3DMetalSwizzleMethodOnClass(Class cls, SEL sel, IMP swizzled) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP current = method_getImplementation(m);
    if (current == swizzled) return;
    IMP orig = current;
    if (!class_addMethod(cls, sel, swizzled, method_getTypeEncoding(m))) {
        orig = method_setImplementation(m, swizzled);
    }
    if (orig && orig != swizzled) {
        NSString *key = [NSString stringWithFormat:@"%@::%@", NSStringFromClass(cls), NSStringFromSelector(sel)];
        NSLock *lock = L3DMetalOrigIMPLock();
        [lock lock];
        L3DMetalOrigIMPMap()[key] = [NSValue valueWithPointer:(void *)orig];
        [lock unlock];
    }
}

static void swizzled_presentDrawable(id self, SEL _cmd, id<MTLDrawable> drawable) {
    if ([drawable isKindOfClass:[L3DProxyDrawable class]]) {
        objc_setAssociatedObject(self, kL3DPendingProxyKey, drawable, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    IMP orig = L3DMetalLookupOrigIMP(self, _cmd);
    if (orig && orig != (IMP)swizzled_presentDrawable) {
        ((void (*)(id, SEL, id<MTLDrawable>))orig)(self, _cmd, drawable);
    }
}

static void swizzled_presentDrawableAtTime(id self, SEL _cmd, id<MTLDrawable> drawable, CFTimeInterval time) {
    if ([drawable isKindOfClass:[L3DProxyDrawable class]]) {
        objc_setAssociatedObject(self, kL3DPendingProxyKey, drawable, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    IMP orig = L3DMetalLookupOrigIMP(self, _cmd);
    if (orig && orig != (IMP)swizzled_presentDrawableAtTime) {
        ((void (*)(id, SEL, id<MTLDrawable>, CFTimeInterval))orig)(self, _cmd, drawable, time);
    }
}

static void swizzled_presentDrawableAfterMin(id self, SEL _cmd, id<MTLDrawable> drawable, CFTimeInterval dur) {
    if ([drawable isKindOfClass:[L3DProxyDrawable class]]) {
        objc_setAssociatedObject(self, kL3DPendingProxyKey, drawable, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    IMP orig = L3DMetalLookupOrigIMP(self, _cmd);
    if (orig && orig != (IMP)swizzled_presentDrawableAfterMin) {
        ((void (*)(id, SEL, id<MTLDrawable>, CFTimeInterval))orig)(self, _cmd, drawable, dur);
    }
}

static void swizzled_commit(id<MTLCommandBuffer> self, SEL _cmd) {
    L3DProxyDrawable *proxy = objc_getAssociatedObject(self, kL3DPendingProxyKey);
    if (proxy) {
        objc_setAssociatedObject(self, kL3DPendingProxyKey, nil, OBJC_ASSOCIATION_ASSIGN);
        // ASYNC completion handler (NEVER blocks main/render thread with waitUntilCompleted!)
        [self addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull completedCB) {
            [proxy renderAndPresentOnBackgroundQueue];
        }];
    }

    IMP orig = L3DMetalLookupOrigIMP(self, _cmd);
    if (orig && orig != (IMP)swizzled_commit) {
        ((void (*)(id, SEL))orig)(self, _cmd);
    }
}

static void L3DHookCommandBufferClass(Class cbCls, NSMutableSet<NSString *> *hooked) {
    if (!cbCls) return;
    NSString *clsName = NSStringFromClass(cbCls);
    if ([hooked containsObject:clsName]) return;
    [hooked addObject:clsName];

    L3DMetalSwizzleMethodOnClass(cbCls, @selector(presentDrawable:), (IMP)swizzled_presentDrawable);
    L3DMetalSwizzleMethodOnClass(cbCls, @selector(presentDrawable:atTime:), (IMP)swizzled_presentDrawableAtTime);
    L3DMetalSwizzleMethodOnClass(cbCls, @selector(presentDrawable:afterMinimumDuration:), (IMP)swizzled_presentDrawableAfterMin);
    L3DMetalSwizzleMethodOnClass(cbCls, @selector(commit), (IMP)swizzled_commit);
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
    });
}
