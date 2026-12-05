#import "L3DVideoHook.h"
#import "L3DEngine.h"
#import "L3DMetalHook.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static const void *kL3DVideoOverlayKey = &kL3DVideoOverlayKey;
static const void *kL3DVideoOutputKey = &kL3DVideoOutputKey;

@interface L3DVideoHookManager : NSObject
@property (nonatomic, strong) NSHashTable<AVPlayerLayer *> *playerLayers;
@property (nonatomic, strong, nullable) CADisplayLink *displayLink;
@property (nonatomic, strong, nullable) id<MTLDevice> device;
@property (nonatomic, assign) CVMetalTextureCacheRef textureCache;
+ (instancetype)shared;
- (void)registerPlayerLayer:(AVPlayerLayer *)layer;
- (AVPlayerItemVideoOutput *)attachOutputIfNeededForPlayer:(AVPlayer *)player;
- (void)syncOverlayFrameForLayer:(AVPlayerLayer *)layer;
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
        _device = MTLCreateSystemDefaultDevice();
        if (_device) {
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

- (CAMetalLayer *)overlayLayerForPlayerLayer:(AVPlayerLayer *)playerLayer createIfNeeded:(BOOL)create {
    CAMetalLayer *overlay = objc_getAssociatedObject(playerLayer, kL3DVideoOverlayKey);
    if (!overlay && create && self.device) {
        overlay = [CAMetalLayer layer];
        overlay.device = self.device;
        overlay.pixelFormat = MTLPixelFormatBGRA8Unorm;
        overlay.framebufferOnly = NO;
        overlay.opaque = YES;
        overlay.contentsScale = [UIScreen mainScreen].nativeScale;
        L3DMarkOwnMetalLayer(overlay);
        [playerLayer addSublayer:overlay];
        objc_setAssociatedObject(playerLayer, kL3DVideoOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return overlay;
}

- (void)syncOverlayFrameForLayer:(AVPlayerLayer *)playerLayer {
    CAMetalLayer *overlay = [self overlayLayerForPlayerLayer:playerLayer createIfNeeded:NO];
    if (!overlay) return;

    CGRect targetFrame = playerLayer.videoRect;
    if (CGRectIsEmpty(targetFrame) || targetFrame.size.width < 10 || targetFrame.size.height < 10) {
        targetFrame = playerLayer.bounds;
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

- (void)refreshActiveState {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL active = [L3DEngine shared].isActive;
        if (active && self.playerLayers.count > 0) {
            if (!self.displayLink) {
                self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayLink:)];
                [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
            }
            self.displayLink.paused = NO;
        } else {
            self.displayLink.paused = YES;
            for (AVPlayerLayer *pl in self.playerLayers.allObjects) {
                CAMetalLayer *overlay = [self overlayLayerForPlayerLayer:pl createIfNeeded:NO];
                overlay.hidden = YES;
            }
        }
    });
}

- (void)onDisplayLink:(CADisplayLink *)link {
    if (![L3DEngine shared].isActive || !self.textureCache) return;

    CFTimeInterval nextVSync = link.timestamp + link.duration;
    for (AVPlayerLayer *pl in self.playerLayers.allObjects) {
        if (pl.hidden || !pl.superlayer || pl.bounds.size.width < 120 || pl.bounds.size.height < 120) {
            CAMetalLayer *ov = [self overlayLayerForPlayerLayer:pl createIfNeeded:NO];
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

        size_t w = CVPixelBufferGetWidth(pixelBuffer);
        size_t h = CVPixelBufferGetHeight(pixelBuffer);
        CVMetalTextureRef cvTex = NULL;
        CVReturn status = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                    self.textureCache,
                                                                    pixelBuffer,
                                                                    NULL,
                                                                    MTLPixelFormatBGRA8Unorm,
                                                                    w,
                                                                    h,
                                                                    0,
                                                                    &cvTex);
        if (status == kCVReturnSuccess && cvTex) {
            id<MTLTexture> videoTex = CVMetalTextureGetTexture(cvTex);
            CAMetalLayer *overlay = [self overlayLayerForPlayerLayer:pl createIfNeeded:YES];
            if (overlay) {
                overlay.hidden = NO;
                [self syncOverlayFrameForLayer:pl];
                id<CAMetalDrawable> drawable = [overlay nextDrawable];
                if (drawable && drawable.texture) {
                    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpd.colorAttachments[0].texture = drawable.texture;
                    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
                    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                    [[L3DEngine shared] renderTexture:videoTex
                                           toDrawable:drawable
                                 renderPassDescriptor:rpd];
                }
            }
            CFRelease(cvTex);
        }
        CVPixelBufferRelease(pixelBuffer);
    }
}

@end

// MARK: - AVPlayerLayer & AVPlayer Swizzles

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

void L3DInstallVideoHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class plCls = [AVPlayerLayer class];
        Method m1 = class_getInstanceMethod(plCls, @selector(setPlayer:));
        if (m1) {
            orig_setPlayer = method_setImplementation(m1, (IMP)swizzled_setPlayer);
        }
        Method m2 = class_getInstanceMethod(plCls, @selector(layoutSublayers));
        if (m2) {
            orig_layoutSublayers = method_setImplementation(m2, (IMP)swizzled_layoutSublayers);
        }

        Class pCls = [AVPlayer class];
        Method m3 = class_getInstanceMethod(pCls, @selector(replaceCurrentItemWithPlayerItem:));
        if (m3) {
            orig_replaceCurrentItem = method_setImplementation(m3, (IMP)swizzled_replaceCurrentItem);
        }
        NSLog(@"[Live3D] Installed Video hooks on AVPlayerLayer & AVPlayer");
    });
}
