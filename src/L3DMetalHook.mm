#import "L3DMetalHook.h"
#import "L3DEngine.h"
#import "L3DPathAndHooks.h"
#import <Metal/Metal.h>
#import <objc/runtime.h>

static const void *kL3DOwnLayerKey = &kL3DOwnLayerKey;
static const void *kL3DCaptureTextureKey = &kL3DCaptureTextureKey;
static const void *kL3DPendingProxyKey = &kL3DPendingProxyKey;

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
@property (nonatomic, assign) BOOL presented;
- (instancetype)initWithRealDrawable:(id<CAMetalDrawable>)real captureTexture:(id<MTLTexture>)capture;
- (void)renderAndPresent;
@end

@implementation L3DProxyDrawable

- (instancetype)initWithRealDrawable:(id<CAMetalDrawable>)real captureTexture:(id<MTLTexture>)capture {
    self = [super init];
    if (self) {
        _realDrawable = real;
        _captureTexture = capture;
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

- (void)renderAndPresent {
    if (self.presented) return;
    self.presented = YES;

    id<MTLTexture> dstTex = self.realDrawable.texture;
    if (!dstTex) {
        [self.realDrawable present];
        return;
    }

    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture = dstTex;
    rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

    CAMetalLayer *ml = self.realDrawable.layer;
    CALayer *rootLayer = ml;
    while (rootLayer.superlayer) rootLayer = rootLayer.superlayer;
    CGFloat scale = [UIScreen mainScreen].nativeScale;
    CGRect rectInWin = (ml && rootLayer) ? [ml convertRect:ml.bounds toLayer:rootLayer] : CGRectZero;
    CGRect rectPx = CGRectMake(rectInWin.origin.x * scale, rectInWin.origin.y * scale,
                               rectInWin.size.width * scale, rectInWin.size.height * scale);
    BOOL isLandscape = rootLayer ? (rootLayer.bounds.size.width > rootLayer.bounds.size.height)
                                 : (dstTex.width > dstTex.height);

    BOOL ok = [[L3DEngine shared] renderTexture:self.captureTexture
                                     toDrawable:self.realDrawable
                           renderPassDescriptor:rpd
                                     viewRectPx:rectPx
                                    isLandscape:isLandscape
                                 overrideSource:[L3DEngine shared].sourceFormat
                                   forCalibMode:NO
                                        backend:@"Metal"];
    if (!ok) {
        // Safe fallback: blit captureTexture directly to realDrawable so screen never freezes black
        id<MTLDevice> dev = dstTex.device;
        id<MTLCommandQueue> q = [dev newCommandQueue];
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
}

- (void)present {
    [self renderAndPresent];
}

- (void)presentAtTime:(CFTimeInterval)presentationTime {
    [self renderAndPresent];
}

- (void)presentAfterMinimumDuration:(CFTimeInterval)duration {
    [self renderAndPresent];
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

// MARK: - Capture Texture Cache per CAMetalLayer

static id<MTLTexture> L3DGetCaptureTextureForLayer(CAMetalLayer *layer, id<MTLTexture> refTex) {
    id<MTLTexture> cached = objc_getAssociatedObject(layer, kL3DCaptureTextureKey);
    if (cached &&
        cached.width == refTex.width &&
        cached.height == refTex.height &&
        cached.pixelFormat == refTex.pixelFormat &&
        cached.device == refTex.device) {
        return cached;
    }

    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:refTex.pixelFormat
                                                                                    width:refTex.width
                                                                                   height:refTex.height
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    desc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> tex = [refTex.device newTextureWithDescriptor:desc];
    if (tex) {
        objc_setAssociatedObject(layer, kL3DCaptureTextureKey, tex, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return tex;
}

// MARK: - Swizzled CAMetalLayer & MTLCommandBuffer Methods

static IMP orig_nextDrawable = NULL;
static id<CAMetalDrawable> swizzled_nextDrawable(CAMetalLayer *self, SEL _cmd) {
    id<CAMetalDrawable> real = ((id<CAMetalDrawable>(*)(id, SEL))orig_nextDrawable)(self, _cmd);
    if (!real || L3DIsOwnMetalLayer(self) || ![L3DEngine shared].isActive) {
        return real;
    }

    id<MTLTexture> realTex = real.texture;
    if (!realTex || realTex.width < 200 || realTex.height < 200) {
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

    return [[L3DProxyDrawable alloc] initWithRealDrawable:real captureTexture:capTex];
}

static IMP orig_presentDrawable = NULL;
static void swizzled_presentDrawable(id self, SEL _cmd, id<MTLDrawable> drawable) {
    if ([drawable isKindOfClass:[L3DProxyDrawable class]]) {
        objc_setAssociatedObject(self, kL3DPendingProxyKey, drawable, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    ((void (*)(id, SEL, id<MTLDrawable>))orig_presentDrawable)(self, _cmd, drawable);
}

static IMP orig_presentDrawableAtTime = NULL;
static void swizzled_presentDrawableAtTime(id self, SEL _cmd, id<MTLDrawable> drawable, CFTimeInterval time) {
    if ([drawable isKindOfClass:[L3DProxyDrawable class]]) {
        objc_setAssociatedObject(self, kL3DPendingProxyKey, drawable, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    ((void (*)(id, SEL, id<MTLDrawable>, CFTimeInterval))orig_presentDrawableAtTime)(self, _cmd, drawable, time);
}

static IMP orig_presentDrawableAfterMin = NULL;
static void swizzled_presentDrawableAfterMin(id self, SEL _cmd, id<MTLDrawable> drawable, CFTimeInterval dur) {
    if ([drawable isKindOfClass:[L3DProxyDrawable class]]) {
        objc_setAssociatedObject(self, kL3DPendingProxyKey, drawable, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    ((void (*)(id, SEL, id<MTLDrawable>, CFTimeInterval))orig_presentDrawableAfterMin)(self, _cmd, drawable, dur);
}

static IMP orig_commit = NULL;
static void swizzled_commit(id<MTLCommandBuffer> self, SEL _cmd) {
    L3DProxyDrawable *proxy = objc_getAssociatedObject(self, kL3DPendingProxyKey);
    if (proxy) {
        objc_setAssociatedObject(self, kL3DPendingProxyKey, nil, OBJC_ASSOCIATION_ASSIGN);
    }

    ((void (*)(id, SEL))orig_commit)(self, _cmd);

    if (proxy) {
        // Wait for the guest app's render pass into captureTexture to finish, then
        // run S3dapi's 3D interlacing into realDrawable and present it.
        [self waitUntilCompleted];
        [proxy renderAndPresent];
    }
}

static void L3DHookCommandBufferClass(Class cbCls, NSMutableSet<NSString *> *hooked) {
    if (!cbCls) return;
    NSString *clsName = NSStringFromClass(cbCls);
    if ([hooked containsObject:clsName]) return;
    [hooked addObject:clsName];

    // Check which class in the hierarchy actually implements presentDrawable: & commit
    Method mPres1 = class_getInstanceMethod(cbCls, @selector(presentDrawable:));
    if (mPres1 && orig_presentDrawable == NULL) {
        orig_presentDrawable = method_setImplementation(mPres1, (IMP)swizzled_presentDrawable);
    }
    Method mPres2 = class_getInstanceMethod(cbCls, @selector(presentDrawable:atTime:));
    if (mPres2 && orig_presentDrawableAtTime == NULL) {
        orig_presentDrawableAtTime = method_setImplementation(mPres2, (IMP)swizzled_presentDrawableAtTime);
    }
    Method mPres3 = class_getInstanceMethod(cbCls, @selector(presentDrawable:afterMinimumDuration:));
    if (mPres3 && orig_presentDrawableAfterMin == NULL) {
        orig_presentDrawableAfterMin = method_setImplementation(mPres3, (IMP)swizzled_presentDrawableAfterMin);
    }
    Method mCommit = class_getInstanceMethod(cbCls, @selector(commit));
    if (mCommit && orig_commit == NULL) {
        orig_commit = method_setImplementation(mCommit, (IMP)swizzled_commit);
    }
    L3DDiagLog(@"MetalHook hooked commandBuffer class %@", clsName);
}

void L3DInstallMetalHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class layerCls = [CAMetalLayer class];
        Method mNext = class_getInstanceMethod(layerCls, @selector(nextDrawable));
        if (mNext) {
            orig_nextDrawable = method_setImplementation(mNext, (IMP)swizzled_nextDrawable);
        }

        // Discover concrete private MTLCommandBuffer classes for both retained & unretained (used by libmpv/MoltenVK!)
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        NSMutableSet<NSString *> *hooked = [NSMutableSet set];
        id<MTLCommandBuffer> cb1 = [queue commandBuffer];
        if (cb1) L3DHookCommandBufferClass(object_getClass(cb1), hooked);
        id<MTLCommandBuffer> cb2 = [queue commandBufferWithUnretainedReferences];
        if (cb2) L3DHookCommandBufferClass(object_getClass(cb2), hooked);
    });
}
