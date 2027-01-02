#import "L3DEngine.h"
#import "L3DDepthEngine.h"
#import "L3DFloatingUI.h"
#import "L3DMetalHook.h"
#import "L3DPathAndHooks.h"
#import "L3DPtCoreHook.h"
#import "L3DVideoHook.h"
#import "S3DApiBridge.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <atomic>
#import <cmath>
#import <cstring>
#import <exception>
#import <objc/message.h>
#import <objc/runtime.h>
#import <sys/utsname.h>
#import <unistd.h>

NSNotificationName const L3DEngineStateDidChangeNotification = @"L3DEngineStateDidChangeNotification";
NSNotificationName const L3DEngineEyeStatusDidChangeNotification = @"L3DEngineEyeStatusDidChangeNotification";

// Cached screen orientation updated on main thread so render threads NEVER touch UIKit!
// -1 = unknown, 0 = portrait, 1 = landscape
static std::atomic<int> gCachedIsLandscape{-1};
static std::atomic<int> gCachedInterfaceOrientation{(int)UIInterfaceOrientationUnknown};

static inline BOOL L3DIsReverseLandscape(void) {
    return gCachedInterfaceOrientation.load(std::memory_order_acquire) == (int)UIInterfaceOrientationLandscapeLeft;
}

// Track host UI's idleTimerDisabled so disabling 3D / exiting calibration restores host rules,
// while active 3D synthesis ALWAYS keeps screen awake (常亮)!
static std::atomic<bool> gHostIdleTimerDisabled{false};
static std::atomic<bool> gCalibIdleOverride{false};
static std::atomic<bool> gAppInBackground{false};
static __thread BOOL tlsInLive3DIdleTimerChange = NO;
static IMP orig_setIdleTimerDisabled = NULL;
static int gLastLoggedIdleDesired = -1;

// Thread-local guard for VIDetectEyes::init hardcoded 15fps (CMTimeMake(1, 15)) crash on iPhone 16e:
// S3dapi calls setActiveVideoMinFrameDuration:/MaxFrameDuration: BEFORE setSessionPreset:640x480,
// which throws NSInvalidArgumentException if the default activeFormat does not support 15fps.
static __thread BOOL tlsInOpenDetectEyes = NO;
static IMP orig_setActiveVideoMinFrameDuration = NULL;
static IMP orig_setActiveVideoMaxFrameDuration = NULL;

static CMTime L3DClampFrameDurationForDevice(AVCaptureDevice *dev, CMTime requested) {
    if (!dev || !CMTIME_IS_NUMERIC(requested) || requested.value <= 0 || requested.timescale <= 0) {
        return requested;
    }
    AVCaptureDeviceFormat *fmt = dev.activeFormat;
    if (!fmt || fmt.videoSupportedFrameRateRanges.count == 0) return requested;

    CMTime best = requested;
    double bestDist = 1e9;
    double reqSec = CMTimeGetSeconds(requested);
    for (AVFrameRateRange *r in fmt.videoSupportedFrameRateRanges) {
        CMTime minD = r.minFrameDuration;
        CMTime maxD = r.maxFrameDuration;
        if (CMTimeCompare(requested, minD) >= 0 && CMTimeCompare(requested, maxD) <= 0) {
            return requested; // Supported directly
        }
        double minSec = CMTimeGetSeconds(minD);
        double maxSec = CMTimeGetSeconds(maxD);
        CMTime clamped = (reqSec < minSec) ? minD : maxD;
        double dist = fabs(reqSec - CMTimeGetSeconds(clamped));
        if (dist < bestDist) {
            bestDist = dist;
            best = clamped;
        }
    }
    return best;
}

static void swizzled_setActiveVideoMinFrameDuration(AVCaptureDevice *self, SEL _cmd, CMTime dur) {
    if (tlsInOpenDetectEyes) {
        dur = L3DClampFrameDurationForDevice(self, dur);
    }
    ((void (*)(id, SEL, CMTime))orig_setActiveVideoMinFrameDuration)(self, _cmd, dur);
}

static void swizzled_setActiveVideoMaxFrameDuration(AVCaptureDevice *self, SEL _cmd, CMTime dur) {
    if (tlsInOpenDetectEyes) {
        dur = L3DClampFrameDurationForDevice(self, dur);
    }
    ((void (*)(id, SEL, CMTime))orig_setActiveVideoMaxFrameDuration)(self, _cmd, dur);
}

BOOL L3DOpenDetectEyesSafely(id _Nullable api) {
    if (!api || ![api respondsToSelector:@selector(openDetectEyes)]) return NO;
    tlsInOpenDetectEyes = YES;
    BOOL openedOk = NO;
    @try {
        try {
            [(id<L3DMS3DApiProtocol>)api openDetectEyes];
            openedOk = YES;
        } catch (const std::exception &e) {
            L3DDiagLog(@"openDetectEyes C++ exception: %s", e.what());
        } catch (...) {
            L3DDiagLog(@"openDetectEyes unknown C++ exception");
        }
    } @catch (NSException *ex) {
        L3DDiagLog(@"openDetectEyes NSException: %@ (%@)", ex.name, ex.reason);
    }
    tlsInOpenDetectEyes = NO;
    return openedOk;
}

// Reverse-landscape (UIInterfaceOrientationLandscapeLeft, front camera on RIGHT) camera orientation hook:
// Only mutates connection.videoOrientation when entering reverse landscape (LandscapeLeft) or restoring
// from a previous reverse-landscape switch (LandscapeRight), leaving normal landscape/portrait 100% untouched.
static IMP orig_VIDetectEyes_captureOutput = NULL;
static std::atomic<int> gVIDetectEyesExceptionCount{0};
static std::atomic<uint64_t> gVIDetectEyesFrameCount{0};
static std::atomic<bool> gVIDetectEyesOverrodeOrientation{false};
static void swizzled_VIDetectEyes_captureOutput(id self, SEL _cmd, AVCaptureOutput *output, CMSampleBufferRef sampleBuffer, AVCaptureConnection *connection) {
    if (!sampleBuffer) return;
    BOOL reverseLand = L3DIsReverseLandscape();
    if (connection && connection.isVideoOrientationSupported) {
        if (reverseLand) {
            if (connection.videoOrientation != AVCaptureVideoOrientationLandscapeLeft) {
                BOOL wasMirrored = connection.isVideoMirroringSupported ? connection.isVideoMirrored : YES;
                connection.videoOrientation = AVCaptureVideoOrientationLandscapeLeft;
                if (connection.isVideoMirroringSupported) {
                    if (connection.automaticallyAdjustsVideoMirroring) {
                        connection.automaticallyAdjustsVideoMirroring = NO;
                    }
                    connection.videoMirrored = wasMirrored;
                }
                gVIDetectEyesOverrodeOrientation.store(true, std::memory_order_release);
                L3DDiagLog(@"VIDetectEyes connection orientation -> LandscapeLeft(180deg) (mirrored=%d)", (int)wasMirrored);
                return; // Skip single transition frame
            }
        } else if (gVIDetectEyesOverrodeOrientation.load(std::memory_order_acquire)) {
            if (connection.videoOrientation != AVCaptureVideoOrientationLandscapeRight) {
                BOOL wasMirrored = connection.isVideoMirroringSupported ? connection.isVideoMirrored : YES;
                connection.videoOrientation = AVCaptureVideoOrientationLandscapeRight;
                if (connection.isVideoMirroringSupported) {
                    if (connection.automaticallyAdjustsVideoMirroring) {
                        connection.automaticallyAdjustsVideoMirroring = NO;
                    }
                    connection.videoMirrored = wasMirrored;
                }
                L3DDiagLog(@"VIDetectEyes connection orientation -> LandscapeRight(0deg) restored (mirrored=%d)", (int)wasMirrored);
                gVIDetectEyesOverrodeOrientation.store(false, std::memory_order_release);
                return; // Skip single transition frame
            }
            gVIDetectEyesOverrodeOrientation.store(false, std::memory_order_release);
        }
    }
    // Guard only against genuinely tiny/corrupt frames (never drop valid portrait or rotated frames)
    CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    size_t pbW = 0, pbH = 0;
    if (pb) {
        pbW = CVPixelBufferGetWidth(pb);
        pbH = CVPixelBufferGetHeight(pb);
        if (pbW < 160 || pbH < 120) {
            return;
        }
    }
    @try {
        try {
            ((void (*)(id, SEL, id, CMSampleBufferRef, id))orig_VIDetectEyes_captureOutput)(self, _cmd, output, sampleBuffer, connection);
        } catch (const std::exception &e) {
            int n = gVIDetectEyesExceptionCount.fetch_add(1, std::memory_order_relaxed) + 1;
            if (n <= 5) {
                L3DDiagLog(@"VIDetectEyes C++ exception caught (#%d): %s", n, e.what());
            }
        } catch (...) {
            int n = gVIDetectEyesExceptionCount.fetch_add(1, std::memory_order_relaxed) + 1;
            if (n <= 5) {
                L3DDiagLog(@"VIDetectEyes unknown C++ exception caught (#%d)", n);
            }
        }
    } @catch (NSException *ex) {
        int n = gVIDetectEyesExceptionCount.fetch_add(1, std::memory_order_relaxed) + 1;
        if (n <= 5) {
            L3DDiagLog(@"VIDetectEyes NSException caught (#%d): %@ (%@)", n, ex.name, ex.reason);
        }
    }

    uint64_t fc = gVIDetectEyesFrameCount.fetch_add(1, std::memory_order_relaxed) + 1;
    if (fc == 1 || fc == 45) {
        static Ivar ivDetect = NULL, ivDev = NULL, ivOri = NULL, ivNoFind = NULL, ivEyeLoc = NULL;
        static dispatch_once_t ivOnce;
        dispatch_once(&ivOnce, ^{
            Class c = [self class];
            ivDetect = class_getInstanceVariable(c, "_detectEyes");
            ivDev    = class_getInstanceVariable(c, "deviceF");
            ivOri    = class_getInstanceVariable(c, "_oriention");
            ivNoFind = class_getInstanceVariable(c, "_NoFindNum");
            ivEyeLoc = class_getInstanceVariable(c, "_eyelocation");
        });
        uint8_t *base = (uint8_t *)(__bridge void *)self;
        void *detPtr = ivDetect ? *(void **)(base + ivar_getOffset(ivDetect)) : NULL;
        void *devPtr = ivDev ? *(void **)(base + ivar_getOffset(ivDev)) : NULL;
        int viOri = ivOri ? *(int *)(base + ivar_getOffset(ivOri)) : -1;
        int noFind = ivNoFind ? *(int *)(base + ivar_getOffset(ivNoFind)) : -1;
        uint8_t *el = ivEyeLoc ? *(uint8_t **)(base + ivar_getOffset(ivEyeLoc)) : NULL;
        int hasFace = el ? *(int32_t *)(el + 0x48) : -9;
        L3DDiagLog(@"VIDetectEyes diag#%llu: pb=%zux%zu connOri=%ld mir=%d rev=%d viOri=%d detect=%d dev=%d noFind=%d hasFace=%d",
                   (unsigned long long)fc, pbW, pbH,
                   (long)(connection ? connection.videoOrientation : -1),
                   (int)(connection && connection.isVideoMirroringSupported ? connection.isVideoMirrored : 0),
                   (int)reverseLand, viOri, (int)(detPtr != NULL), (int)(devPtr != NULL), noFind, hasFace);
    }
}

static void L3DInstallVIDetectEyesOrientationHook(void) {
    static dispatch_once_t viHookOnce;
    dispatch_once(&viHookOnce, ^{
        Class viCls = NSClassFromString(@"VIDetectEyes");
        if (!viCls) return;
        SEL sel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
        Method m = class_getInstanceMethod(viCls, sel);
        if (m) {
            orig_VIDetectEyes_captureOutput = method_setImplementation(m, (IMP)swizzled_VIDetectEyes_captureOutput);
            L3DDiagLog(@"Installed VIDetectEyes reverse-landscape orientation hook");
        }
    });
}

// Lightweight Metal compute shader for pre-3D soft-shoulder brightness boost & sRGB double-gamma fix
static const char *const kL3DBrightnessBoostMSL = R"(
#include <metal_stdlib>
using namespace metal;

struct L3DBoostParams {
    float boost;
    uint isSRGBInput;
};

static inline float3 l3d_linear_to_srgb(float3 c) {
    c = clamp(c, 0.0f, 1.0f);
    float3 lo = c * 12.92f;
    float3 hi = 1.055f * pow(max(c, float3(1e-6f)), float3(1.0f / 2.4f)) - 0.055f;
    return select(hi, lo, c <= 0.0031308f);
}

kernel void l3d_boost_brightness(
    texture2d<float, access::read>  inTex  [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant L3DBoostParams&        p      [[buffer(0)]],
    uint2                           gid    [[thread_position_in_grid]])
{
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
    float4 raw = inTex.read(gid);
    float3 c = clamp(raw.rgb, 0.0f, 1.0f);
    // If input was BGRA8Unorm_sRGB / RGBA8Unorm_sRGB, Metal read() auto-linearized it;
    // re-encode to sRGB before writing to linear BGRA8Unorm so S3dapi avoids 2.2x double-gamma crush.
    if (p.isSRGBInput != 0u) {
        c = l3d_linear_to_srgb(c);
    }
    if (p.boost > 1.001f) {
        float3 lifted = c * p.boost;
        float3 shoulder = lifted / (1.0f + max(p.boost - 1.0f, 0.0f) * c);
        float shoulderMix = 0.45f;
        c = clamp(mix(lifted, shoulder, shoulderMix), 0.0f, 1.0f);
    }
    outTex.write(float4(c, raw.a), gid);
}
)";


// Forward declaration for kernel-level video-only keep-awake player (works in LiveContainer even when front camera blocks Attention Awareness!)
static void L3DSyncKeepAwakeMediaAssertion(BOOL wantActive);

static BOOL L3DWantKeepScreenAwake(void) {
    return ([L3DEngine shared].isActive || gCalibIdleOverride.load(std::memory_order_acquire)) &&
           !gAppInBackground.load(std::memory_order_acquire);
}

static void L3DCallOrigSetIdleTimerDisabled(UIApplication *app, BOOL disabled) {
    if (!app) return;
    tlsInLive3DIdleTimerChange = YES;
    if (orig_setIdleTimerDisabled) {
        ((void (*)(id, SEL, BOOL))orig_setIdleTimerDisabled)(app, @selector(setIdleTimerDisabled:), disabled);
    } else {
        app.idleTimerDisabled = disabled;
    }
    // Also register a reason-based idle timer assertion on SpringBoard when available
    SEL reasonSel = NSSelectorFromString(@"_setIdleTimerDisabled:forReason:");
    if ([app respondsToSelector:reasonSel]) {
        ((void (*)(id, SEL, BOOL, NSString *))objc_msgSend)(app, reasonSel, disabled, @"Live3DKeepAwake");
    }
    tlsInLive3DIdleTimerChange = NO;
}

// ============================================================================
// Video-Only (Zero Audio Track!) 16x16 1fps Looping Keep-Awake Media Assertion
// Uses iOS AVPlayer.preventsDisplaySleepDuringVideoPlayback to hold a real
// mediaserverd PreventUserIdleDisplaySleep IOPMAssertion even inside
// LiveContainer and even when front camera disables Face ID Attention Awareness.
// ============================================================================
@interface L3DKeepAwakePlayer : NSObject
@property (nonatomic, strong, nullable) AVQueuePlayer *player;
@property (nonatomic, strong, nullable) AVPlayerLooper *looper;
@property (nonatomic, strong, nullable) AVPlayerLayer *playerLayer;
@property (nonatomic, assign) BOOL generatingFile;
@property (nonatomic, assign) BOOL wantPlaying;
@property (nonatomic, assign) int lastLoggedState;
+ (instancetype)shared;
- (void)setActive:(BOOL)active;
@end

@implementation L3DKeepAwakePlayer

+ (instancetype)shared {
    static L3DKeepAwakePlayer *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[L3DKeepAwakePlayer alloc] init];
        inst.lastLoggedState = -1;
    });
    return inst;
}

- (NSString *)videoFilePath {
    return [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"keepawake.mp4"];
}

- (BOOL)hasValidVideoFile {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:[self videoFilePath] error:nil];
    return ([attrs fileSize] > 512);
}

- (void)generateTinyVideoFileWithCompletion:(void (^)(BOOL ok))completion {
    if (self.generatingFile) return;
    self.generatingFile = YES;
    NSString *path = [self videoFilePath];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL ok = NO;
        @autoreleasepool {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            NSURL *url = [NSURL fileURLWithPath:path];
            NSError *err = nil;
            AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeMPEG4 error:&err];
            if (writer && !err) {
                NSDictionary *videoSettings = @{
                    AVVideoCodecKey: AVVideoCodecTypeH264,
                    AVVideoWidthKey: @16,
                    AVVideoHeightKey: @16,
                };
                AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:videoSettings];
                input.expectsMediaDataInRealTime = NO;
                NSDictionary *pbAttrs = @{
                    (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                    (id)kCVPixelBufferWidthKey: @16,
                    (id)kCVPixelBufferHeightKey: @16,
                };
                AVAssetWriterInputPixelBufferAdaptor *adaptor =
                    [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                                                                     sourcePixelBufferAttributes:pbAttrs];
                if ([writer canAddInput:input]) {
                    [writer addInput:input];
                    if ([writer startWriting]) {
                        [writer startSessionAtSourceTime:kCMTimeZero];
                        CVPixelBufferRef pb = NULL;
                        CVReturn cr = CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA,
                                                          (__bridge CFDictionaryRef)pbAttrs, &pb);
                        if (cr == kCVReturnSuccess && pb) {
                            CVPixelBufferLockBaseAddress(pb, 0);
                            void *base = CVPixelBufferGetBaseAddress(pb);
                            size_t bpr = CVPixelBufferGetBytesPerRow(pb);
                            if (base) memset(base, 0, bpr * 16);
                            CVPixelBufferUnlockBaseAddress(pb, 0);

                            for (int i = 0; i < 3; i++) {
                                while (!input.isReadyForMoreMediaData) {
                                    usleep(1000);
                                }
                                [adaptor appendPixelBuffer:pb withPresentationTime:CMTimeMake(i, 1)];
                            }
                            CVPixelBufferRelease(pb);
                        }
                        [input markAsFinished];
                        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                        [writer finishWritingWithCompletionHandler:^{
                            dispatch_semaphore_signal(sem);
                        }];
                        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
                        ok = (writer.status == AVAssetWriterStatusCompleted);
                    }
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.generatingFile = NO;
            if (completion) completion(ok);
        });
    });
}

- (void)ensurePlayerLayerMounted {
    if (!self.playerLayer) return;
    UIView *hostView = [[L3DFloatingUI shared] keepAwakeHostView];
    if (!hostView) {
        if (@available(iOS 13.0, *)) {
            for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    UIWindowScene *ws = (UIWindowScene *)s;
                    for (UIWindow *w in ws.windows) {
                        if (!w.hidden && w.rootViewController.view) {
                            hostView = w.rootViewController.view;
                            break;
                        }
                    }
                }
                if (hostView) break;
            }
        }
    }
    if (hostView && self.playerLayer.superlayer != hostView.layer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.playerLayer.frame = CGRectMake(0, 0, 1, 1);
        self.playerLayer.opacity = 0.01f;
        [hostView.layer insertSublayer:self.playerLayer atIndex:0];
        [CATransaction commit];
    }
}

- (void)ensurePlayerCreatedAndSync {
    if (!self.wantPlaying) return;
    if (![self hasValidVideoFile]) {
        __weak L3DKeepAwakePlayer *weakSelf = self;
        [self generateTinyVideoFileWithCompletion:^(BOOL ok) {
            if (ok && weakSelf.wantPlaying) {
                [weakSelf ensurePlayerCreatedAndSync];
            }
        }];
        return;
    }

    if (!self.player) {
        NSURL *url = [NSURL fileURLWithPath:[self videoFilePath]];
        AVPlayerItem *tpl = [AVPlayerItem playerItemWithURL:url];
        AVQueuePlayer *qp = [AVQueuePlayer queuePlayerWithItems:@[]];
        qp.muted = YES;
        qp.volume = 0.0f;
        qp.allowsExternalPlayback = NO;
        qp.preventsDisplaySleepDuringVideoPlayback = YES;
        qp.actionAtItemEnd = AVPlayerActionAtItemEndNone;
        L3DMarkOwnKeepAwakeLayer(qp);

        AVPlayerLooper *looper = [AVPlayerLooper playerLooperWithPlayer:qp templateItem:tpl];
        AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:qp];
        L3DMarkOwnKeepAwakeLayer(layer);
        layer.frame = CGRectMake(0, 0, 1, 1);
        layer.opacity = 0.01f;

        self.player = qp;
        self.looper = looper;
        self.playerLayer = layer;
    }

    [self ensurePlayerLayerMounted];
    self.player.muted = YES;
    self.player.preventsDisplaySleepDuringVideoPlayback = YES;
    if (self.player.rate < 0.5f) {
        [self.player play];
    }
    if (self.lastLoggedState != 1) {
        self.lastLoggedState = 1;
        L3DDiagLog(@"KeepAwake media assertion -> ACTIVE (preventsDisplaySleep=%d mounted=%d)",
                   (int)self.player.preventsDisplaySleepDuringVideoPlayback,
                   (int)(self.playerLayer.superlayer != nil));
    }
}

- (void)setActive:(BOOL)active {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setActive:active]; });
        return;
    }
    self.wantPlaying = active;
    if (active) {
        [self ensurePlayerCreatedAndSync];
    } else {
        if (self.player && self.player.rate > 0.0f) {
            [self.player pause];
        }
        if (self.lastLoggedState != 0) {
            self.lastLoggedState = 0;
            L3DDiagLog(@"KeepAwake media assertion -> PAUSED");
        }
    }
}

@end

static void L3DSyncKeepAwakeMediaAssertion(BOOL wantActive) {
    [[L3DKeepAwakePlayer shared] setActive:wantActive];
}

static void L3DApplyEffectiveIdleTimerDisabled(BOOL forceRefresh) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            L3DApplyEffectiveIdleTimerDisabled(forceRefresh);
        });
        return;
    }
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    BOOL wantKeepAwake = L3DWantKeepScreenAwake();
    BOOL desired = wantKeepAwake ? YES : (gHostIdleTimerDisabled.load(std::memory_order_acquire) ? YES : NO);
    BOOL current = app.idleTimerDisabled;

    if (desired) {
        if (!current || forceRefresh) {
            L3DCallOrigSetIdleTimerDisabled(app, YES);
        }
    } else {
        if (current || forceRefresh) {
            L3DCallOrigSetIdleTimerDisabled(app, NO);
        }
    }

    // Kernel/mediaserverd video-only PreventUserIdleDisplaySleep assertion (works in LiveContainer + front camera!)
    L3DSyncKeepAwakeMediaAssertion(wantKeepAwake);

    if (gLastLoggedIdleDesired != (int)desired) {
        gLastLoggedIdleDesired = (int)desired;
        L3DDiagLog(@"IdleTimer -> %d (isActive=%d calib=%d host=%d actual=%d)",
                   (int)desired, (int)[L3DEngine shared].isActive,
                   (int)gCalibIdleOverride.load(std::memory_order_acquire),
                   (int)gHostIdleTimerDisabled.load(std::memory_order_acquire),
                   (int)app.idleTimerDisabled);
    }
}

static void swizzled_setIdleTimerDisabled(UIApplication *self, SEL _cmd, BOOL disabled) {
    if (!tlsInLive3DIdleTimerChange) {
        gHostIdleTimerDisabled.store(disabled ? true : false, std::memory_order_release);
        // While 3D synthesis or Calibration is active, keep screen awake; once exited, host value takes over
        if (L3DWantKeepScreenAwake()) {
            disabled = YES;
        }
    }
    ((void (*)(id, SEL, BOOL))orig_setIdleTimerDisabled)(self, _cmd, disabled);
}

void L3DSetCalibrationIdleTimerOverride(BOOL active, BOOL *outSavedHostState) {
    if (![NSThread isMainThread]) {
        dispatch_sync(dispatch_get_main_queue(), ^{
            L3DSetCalibrationIdleTimerOverride(active, outSavedHostState);
        });
        return;
    }
    if (active) {
        if (outSavedHostState) *outSavedHostState = gHostIdleTimerDisabled.load(std::memory_order_acquire) ? YES : NO;
        gCalibIdleOverride.store(true, std::memory_order_release);
    } else {
        gCalibIdleOverride.store(false, std::memory_order_release);
    }
    L3DApplyEffectiveIdleTimerDisabled(active);
}

void L3DRefreshCachedScreenOrientation(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            L3DRefreshCachedScreenOrientation();
        });
        return;
    }
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)s;
                if (ws.activationState == UISceneActivationStateForegroundActive ||
                    ws.activationState == UISceneActivationStateForegroundInactive) {
                    UIInterfaceOrientation ori = ws.interfaceOrientation;
                    if (ori != UIInterfaceOrientationUnknown) {
                        gCachedIsLandscape.store(UIInterfaceOrientationIsLandscape(ori) ? 1 : 0, std::memory_order_relaxed);
                        gCachedInterfaceOrientation.store((int)ori, std::memory_order_release);
                        return;
                    }
                }
            }
        }
    }
    CGRect b = [UIScreen mainScreen].bounds;
    gCachedIsLandscape.store((b.size.width >= b.size.height) ? 1 : 0, std::memory_order_relaxed);
}

BOOL L3DCurrentScreenIsLandscape(CGFloat fallbackW, CGFloat fallbackH) {
    int cached = gCachedIsLandscape.load(std::memory_order_relaxed);
    if (cached == 0) return NO;
    if (cached == 1) return YES;
    return (fallbackW >= fallbackH);
}

@interface L3DEngine ()
@property (nonatomic, strong, nullable) id<L3DMS3DApiProtocol> api;
@property (nonatomic, strong, nullable) id<MTLDevice> device;
@property (nonatomic, strong, nullable) id<MTLCommandQueue> swapBlitQueue;
@property (nonatomic, strong, nullable) id<MTLTexture> swapTexture;
@property (nonatomic, strong, nullable) id<MTLTexture> zoom2xTexture;
@property (nonatomic, strong, nullable) id<MTLComputePipelineState> boostPipeline;
@property (nonatomic, strong, nullable) id<MTLTexture> boostTexture;
@property (nonatomic, assign) float lastAppliedScaleFactor;
@property (nonatomic, strong) NSLock *renderLock;
@property (nonatomic, strong) dispatch_queue_t eyeTrackQueue;
@property (nonatomic, assign) BOOL isS3DReady;
@property (nonatomic, assign) BOOL isPtCoreReady;
@property (nonatomic, assign, readwrite) BOOL filmBrandConfirmed;
@property (nonatomic, assign, readwrite) L3DFilmBrand activeSessionFilmBrand;
@property (nonatomic, assign) int initReturnCode;
@property (nonatomic, assign) int eyeTrackStatus;
@property (nonatomic, assign) int lastNotifiedEyeStatus;
@property (nonatomic, assign) float renderFPS;
@property (nonatomic, copy, nullable) NSString *lastErrorMessage;
@property (nonatomic, copy) NSString *lastRenderBackend;
@property (nonatomic, assign) NSUInteger renderedFrameCount;
@property (nonatomic, assign) int lastInputWidth;
@property (nonatomic, assign) int lastInputHeight;
@property (nonatomic, strong, nullable) id<MTLTexture> lastRenderedTexture;
@property (nonatomic, assign) MTLPixelFormat lastConfiguredPixelFormat;

// Cached Depth32Float_Stencil8 attachment matching iOSMetalDraw::loadAssets (0x104 = 260)
@property (nonatomic, strong, nullable) id<MTLTexture> depthStencilTex;

@property (nonatomic, assign) int lastDrawW;
@property (nonatomic, assign) int lastDrawH;
@property (nonatomic, assign) int lastScaleType;
@property (nonatomic, assign) int lastOrientation;
@property (nonatomic, assign) int lastInType;
@property (nonatomic, assign) MTLPixelFormat lastPixelFormat;
@property (nonatomic, assign) BOOL mixParamsValid;
@property (nonatomic, assign) BOOL pendingOrientationCacheBust;
@property (nonatomic, assign) int cachedLongSide;
@property (nonatomic, assign) int cachedShortSide;

@property (nonatomic, assign) CFTimeInterval fpsLastTime;
@property (nonatomic, assign) NSUInteger fpsFrameCount;
@end

@implementation L3DEngine {
    std::atomic<bool> _atomicMixDirty;
    std::atomic<float> _atomicAiDepthStrength;
    std::atomic<float> _atomicBrightnessBoost;
    std::atomic<double> _lastSurfaceActivityTime;
    std::atomic<double> _activeStartTime;
    NSTimer *_surfaceWatchTimer;
    BOOL _hasSavedScreenBrightness;
    CGFloat _savedScreenBrightness;
    BOOL _loggedMissingCameraUsageDesc;
    BOOL _loggedDepthWarmupSkip;
    BOOL _eyeTrackingRunning;
    __weak id _eyeTrackingApi;
    BOOL _loggedEyeFirstLock;
    // Reverse-landscape S3DParam eye-tracking & phase calibration snapshot
    void *_revCalibParamPtr;
    double _origCameraX;
    double _origCameraY;
    double _origHDistMvFix;
    double _origUserMove;
    int32_t _origModxy0;
    BOOL _appliedReverseCalib;
    // 深AI幻境 (ptcore.framework) renderer state
    void *_ptRenderer;
    int _ptLastRotation;
    int _ptLastStereoFmt;
    BOOL _ptTriedAutoSync;
}

+ (instancetype)shared {
    static L3DEngine *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[L3DEngine alloc] init];
    });
    return instance;
}

+ (NSString *)nameForFilmBrand:(L3DFilmBrand)brand {
    switch (brand) {
        case L3DFilmBrandShenAI: return @"深AI幻境";
        case L3DFilmBrand3DFan:
        default:                 return @"3D饭";
    }
}

+ (NSString *)nameForSourceFormat:(L3DSourceFormat)fmt {
    switch (fmt) {
        case L3DSourceFormat2D:      return @"2D转3D";
        case L3DSourceFormatLR:      return @"3D左右";
        case L3DSourceFormatTB:      return @"3D上下";
        case L3DSourceFormatVR180TB: return @"180°上下";
        case L3DSourceFormatVR180LR: return @"180°左右";
        case L3DSourceFormatVR360TB: return @"360°上下";
        case L3DSourceFormatVR360LR: return @"360°左右";
        default: return @"未知";
    }
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _renderLock = [[NSLock alloc] init];
        dispatch_queue_attr_t eyeAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _eyeTrackQueue = dispatch_queue_create("com.live3d.eyetrack", eyeAttr);
        _filmBrand = L3DFilmBrand3DFan;
        _filmBrandConfirmed = NO;
        _activeSessionFilmBrand = L3DFilmBrand3DFan;
        _ptRenderer = NULL;
        _ptLastRotation = -1;
        _ptLastStereoFmt = -1;
        _ptTriedAutoSync = NO;
        _displayFormat = L3DDisplayFormat2D;
        _sourceFormat = L3DSourceFormatLR;    // 3D 左右 (SBS)
        _scaleMode = L3DScaleModeStandard;    // 官方默认: 1 = 标准
        _fullWidthZoom2x = NO;                // 3D全宽画面放大两倍 (默认关闭)
        _lastAppliedScaleFactor = 1.0f;
        _swapEyes = NO;
        _autoStopWhenNoSurface = NO;          // 默认保持合成，不自动关闭
        _eyeTrackingEnabled = YES;
        _showEyeDistance = YES;
        _showEyeDistanceAlert = YES;
        _plusModeEnabled = NO;                // 与官方 ProtoV3DMTKView 默认一致，避免 passv=4..15 导致明显变暗
        _aiDepthStrength = 2.0f;              // Depth Anything V2 立体深度强度 (0.5 ~ 10.0)
        _atomicAiDepthStrength.store(2.0f, std::memory_order_relaxed);
        _brightnessBoost = 1.15f;             // 3D亮度补偿 (1.0 ~ 1.25)
        _atomicBrightnessBoost.store(1.15f, std::memory_order_relaxed);
        _autoBrightnessEnabled = YES;         // 3D开启时自动提亮背光，关闭时恢复
        _isCalibrating = NO;
        _initReturnCode = -99;
        _lastRenderBackend = @"未检测到画面";
        _renderedFrameCount = 0;
        _lastOrientation = -1;
        _lastInType = -1;
        _atomicMixDirty.store(true);
        _lastSurfaceActivityTime.store(0.0);
        _activeStartTime.store(0.0);
        [self reloadSharedPreferences];
        _activeSessionFilmBrand = _filmBrand;

        static dispatch_once_t appHookOnce;
        dispatch_once(&appHookOnce, ^{
            Class appCls = [UIApplication class];
            Method mIdle = class_getInstanceMethod(appCls, @selector(setIdleTimerDisabled:));
            if (mIdle) {
                orig_setIdleTimerDisabled = method_setImplementation(mIdle, (IMP)swizzled_setIdleTimerDisabled);
            }
            Class devCls = [AVCaptureDevice class];
            Method mMinDur = class_getInstanceMethod(devCls, @selector(setActiveVideoMinFrameDuration:));
            if (mMinDur) {
                orig_setActiveVideoMinFrameDuration = method_setImplementation(mMinDur, (IMP)swizzled_setActiveVideoMinFrameDuration);
            }
            Method mMaxDur = class_getInstanceMethod(devCls, @selector(setActiveVideoMaxFrameDuration:));
            if (mMaxDur) {
                orig_setActiveVideoMaxFrameDuration = method_setImplementation(mMaxDur, (IMP)swizzled_setActiveVideoMaxFrameDuration);
            }
        });

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onDeviceOrientationOrAppActive)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onAppDidBecomeActive)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onAppDidEnterBackground)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onAppDidEnterBackground)
                                                     name:UIApplicationWillTerminateNotification
                                                   object:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            UIApplication *app = [UIApplication sharedApplication];
            gHostIdleTimerDisabled.store(app.idleTimerDisabled ? true : false, std::memory_order_release);
            CGRect nb = [UIScreen mainScreen].nativeBounds;
            if (nb.size.width >= 2.0 && nb.size.height >= 2.0) {
                self.cachedLongSide  = (int)round(MAX(nb.size.width, nb.size.height));
                self.cachedShortSide = (int)round(MIN(nb.size.width, nb.size.height));
            }
            [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
            L3DRefreshCachedScreenOrientation();
        });
    }
    return self;
}

- (void)noteSynthesizableSurfaceActivity {
    _lastSurfaceActivityTime.store(CACurrentMediaTime(), std::memory_order_relaxed);
}

- (BOOL)hasSynthesizableSurface {
    double now = CACurrentMediaTime();
    if ((now - _lastSurfaceActivityTime.load(std::memory_order_relaxed)) <= 2.5) {
        return YES;
    }
    if ([NSThread isMainThread]) {
        if (L3DHasVisibleVideoSurface() || L3DHasVisibleMetalSurface()) {
            return YES;
        }
    }
    return NO;
}

- (void)refreshSurfaceWatchTimer {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshSurfaceWatchTimer]; });
        return;
    }
    BOOL needWatch = (self.displayFormat == L3DDisplayFormat3D && !self.isCalibrating);
    if (!needWatch) {
        [_surfaceWatchTimer invalidate];
        _surfaceWatchTimer = nil;
        return;
    }
    if (!_surfaceWatchTimer) {
        _surfaceWatchTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                              target:self
                                                            selector:@selector(checkSurfaceStillActive)
                                                            userInfo:nil
                                                             repeats:YES];
    }
}

- (void)checkSurfaceStillActive {
    if (self.displayFormat != L3DDisplayFormat3D || self.isCalibrating) {
        [self refreshSurfaceWatchTimer];
        return;
    }
    double now = CACurrentMediaTime();
    BOOL hasSurf = [self hasSynthesizableSurface];
    // Keep both SpringBoard idle-timer & mediaserverd video assertion alive while 3D is active
    L3DRefreshCachedScreenOrientation();
    L3DApplyEffectiveIdleTimerDisabled(NO);
    if (!self.autoStopWhenNoSurface) {
        return; // Default: keep 3D synthesis enabled (保持合成)
    }
    // Grace period 2.5s after enabling 3D
    if ((now - _activeStartTime.load(std::memory_order_relaxed)) < 2.5) {
        return;
    }
    if (!hasSurf) {
        L3DDiagLog(@"Synthesizable interface exited (autoStopWhenNoSurface=YES) -> auto turning OFF 3D synthesis & keep-awake");
        self.displayFormat = L3DDisplayFormat2D;
    }
}

- (void)syncAutoScreenBrightness {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self syncAutoScreenBrightness]; });
        return;
    }
    BOOL wantBoost = self.isActive && self.autoBrightnessEnabled && !gAppInBackground.load(std::memory_order_acquire);
    UIScreen *scr = [UIScreen mainScreen];
    if (!scr) return;
    if (wantBoost) {
        if (!_hasSavedScreenBrightness) {
            _savedScreenBrightness = scr.brightness;
            _hasSavedScreenBrightness = YES;
        }
        // Matches official S3dapi PlusOfflight=0.6 / PlusOnlight=0.7 design, slightly bumped for XDR OLED
        CGFloat target = self.plusModeEnabled ? 0.80 : 0.65;
        if (scr.brightness < target) {
            scr.brightness = target;
            L3DDiagLog(@"AutoBrightness lifted %.2f -> %.2f (plusMode=%d)", (double)_savedScreenBrightness, (double)target, (int)self.plusModeEnabled);
        }
    } else if (_hasSavedScreenBrightness) {
        scr.brightness = _savedScreenBrightness;
        L3DDiagLog(@"AutoBrightness restored -> %.2f", (double)_savedScreenBrightness);
        _hasSavedScreenBrightness = NO;
    }
}

- (void)onDeviceOrientationOrAppActive {
    L3DRefreshCachedScreenOrientation();
    // UIWindowScene.interfaceOrientation settles right after UIDeviceOrientationDidChangeNotification
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        L3DRefreshCachedScreenOrientation();
    });
}

- (void)onAppDidBecomeActive {
    gAppInBackground.store(false, std::memory_order_release);
    L3DRefreshCachedScreenOrientation();
    L3DApplyEffectiveIdleTimerDisabled(YES);
    [self syncAutoScreenBrightness];
}

- (void)onAppDidEnterBackground {
    gAppInBackground.store(true, std::memory_order_release);
    L3DApplyEffectiveIdleTimerDisabled(YES);
    [self syncAutoScreenBrightness];
}

- (BOOL)isActive {
    return (self.displayFormat == L3DDisplayFormat3D) && !self.isCalibrating;
}

- (NSString *)ai2D3DStatusString {
    return [L3DDepthEngine shared].engineStatusName;
}

- (void)stopSynthesisAndDrainWithCompletion:(void (^)(void))completion {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self stopSynthesisAndDrainWithCompletion:completion];
        });
        return;
    }

    // 1. Turn OFF 3D synthesis and mark calibrating immediately so no new frames enter S3dapi
    if (self.displayFormat != L3DDisplayFormat2D) {
        self.displayFormat = L3DDisplayFormat2D;
    }
    self.isCalibrating = YES;
    L3DHideAllVideoOverlays();

    // 2. Drain all async render/decode/ANE/eye-tracking queues so S3dapi & front camera are 100% idle
    dispatch_group_t grp = dispatch_group_create();

    dispatch_group_enter(grp);
    L3DDrainVideoHookQueues(^{
        dispatch_group_leave(grp);
    });

    dispatch_group_enter(grp);
    L3DDrainMetalHookQueue(^{
        dispatch_group_leave(grp);
    });

    dispatch_group_enter(grp);
    [[L3DDepthEngine shared] drainAsyncWithCompletion:^{
        dispatch_group_leave(grp);
    }];

    dispatch_group_enter(grp);
    dispatch_async(self.eyeTrackQueue, ^{
        id<L3DMS3DApiProtocol> api = self.api;
        if (api && [api respondsToSelector:@selector(closeDetectEyes)]) {
            [api closeDetectEyes];
        }
        self.eyeTrackStatus = 0;
        // Also acquire & release renderLock to confirm no renderTexture: is mid-flight
        [self.renderLock lock];
        [self.renderLock unlock];
        dispatch_group_leave(grp);
    });

    dispatch_group_notify(grp, dispatch_get_main_queue(), ^{
        L3DDiagLog(@"stopSynthesisAndDrainWithCompletion finished cleanly");
        if (completion) completion();
    });
}

- (BOOL)isPanoramaFormat {
    return (_sourceFormat == L3DSourceFormatVR180TB || _sourceFormat == L3DSourceFormatVR180LR ||
            _sourceFormat == L3DSourceFormatVR360TB || _sourceFormat == L3DSourceFormatVR360LR);
}

- (NSString *)shenAIParamsFilePath {
    return [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"ptcore_params.json"];
}

- (nullable NSDictionary<NSString *, id> *)readShenAIParamsDict {
    NSString *path = [self shenAIParamsFilePath];
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if ([obj isKindOfClass:[NSDictionary class]] && ((NSDictionary *)obj)[@"cot"] != nil && ((NSDictionary *)obj)[@"pitch"] != nil) {
        return (NSDictionary<NSString *, id> *)obj;
    }
    return nil;
}

- (nullable NSString *)exportShenAIParamsString {
    NSString *str = [NSString stringWithContentsOfFile:[self shenAIParamsFilePath] encoding:NSUTF8StringEncoding error:nil];
    if (str.length >= 16) return str;
    if (L3DLoadPtCoreFramework()) {
        Class ptCls = L3DGetPtCoreObjCClass();
        SEL selGet = NSSelectorFromString(@"getParameters");
        if (ptCls && [ptCls respondsToSelector:selGet]) {
            L3DSetInLive3DPtCoreRender(YES);
            NSString *live = ((NSString *(*)(id, SEL))objc_msgSend)(ptCls, selGet);
            L3DSetInLive3DPtCoreRender(NO);
            if ([live isKindOfClass:[NSString class]] && live.length >= 16) return live;
        }
    }
    return nil;
}

- (void)pushShenAIParamsToPtCoreIfLoaded:(NSString *)jsonStr {
    if (jsonStr.length < 16) return;
    Class ptCls = L3DGetPtCoreObjCClass();
    SEL selSet = NSSelectorFromString(@"setParameters:");
    if (ptCls && [ptCls respondsToSelector:selSet]) {
        L3DSetInLive3DPtCoreRender(YES);
        ((void (*)(id, SEL, NSString *))objc_msgSend)(ptCls, selSet, jsonStr);
        L3DSetInLive3DPtCoreRender(NO);
    }
}

- (BOOL)applyShenAIParamsString:(NSString *)jsonStr {
    if (![jsonStr isKindOfClass:[NSString class]] || jsonStr.length < 16) return NO;
    NSString *trimmed = [jsonStr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSData *d = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
    id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *dict = (NSDictionary *)obj;
    if (dict[@"cot"] == nil || dict[@"pitch"] == nil) return NO;
    NSError *err = nil;
    BOOL wrote = [trimmed writeToFile:[self shenAIParamsFilePath] atomically:YES encoding:NSUTF8StringEncoding error:&err];
    if (!wrote) return NO;
    [self.renderLock lock];
    [self pushShenAIParamsToPtCoreIfLoaded:trimmed];
    [self.renderLock unlock];
    L3DDiagLog(@"Saved ShenAI ptcore_params.json (%lu bytes)", (unsigned long)trimmed.length);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
    return YES;
}

- (BOOL)syncShenAIParamsWithStatus:(NSString * _Nullable * _Nullable)outStatus {
    NSString *info = nil;
    NSString *jsonStr = L3DSyncShenAIParamsFromLiveContainer(&info);
    if (outStatus) *outStatus = info;
    if (jsonStr.length >= 16) {
        [self.renderLock lock];
        [self pushShenAIParamsToPtCoreIfLoaded:jsonStr];
        [self.renderLock unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
        });
        return YES;
    }
    return NO;
}

- (BOOL)updateShenAIFineTuneXoffAdd:(double)xoffAdd pitchAdd:(double)pitchAdd decross:(double)decross {
    NSDictionary *orig = [self readShenAIParamsDict];
    if (!orig) return NO;
    NSMutableDictionary *mut = [orig mutableCopy];
    mut[@"xoffAdd"] = @(xoffAdd);
    mut[@"pitchAdd"] = @(pitchAdd);
    mut[@"decross"] = @(fmax(0.0, fmin(1.0, decross)));
    NSData *d = [NSJSONSerialization dataWithJSONObject:mut options:0 error:nil];
    if (!d) return NO;
    NSString *jsonStr = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    return [self applyShenAIParamsString:jsonStr];
}

- (void)resetShenAIFineTune {
    NSDictionary *orig = [self readShenAIParamsDict];
    if (!orig) return;
    [self updateShenAIFineTuneXoffAdd:0.0 pitchAdd:0.0 decross:0.0];
}

- (BOOL)isCalibratedForBrand:(L3DFilmBrand)brand {
    if (brand == L3DFilmBrandShenAI) {
        if ([self readShenAIParamsDict] != nil) return YES;
        if (!_ptTriedAutoSync) {
            _ptTriedAutoSync = YES;
            NSString *synced = L3DSyncShenAIParamsFromLiveContainer(NULL);
            if (synced.length >= 16) return YES;
        }
        return NO;
    }
    NSString *showPath = [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"showpara.json"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:showPath]) {
        return YES;
    }
    // Never dlopen S3dapi.framework when the current process is isolated for ShenAI!
    if (self.activeSessionFilmBrand != L3DFilmBrand3DFan) return NO;
    if (!L3DLoadS3DApiAndInstallResourceHooks()) return NO;
    Class apiCls = L3DGetMS3DApiClass();
    if (apiCls && [apiCls respondsToSelector:@selector(checkADJustData)]) {
        return [(id)apiCls checkADJustData];
    }
    return NO;
}

- (BOOL)isCalibrated {
    return [self isCalibratedForBrand:self.filmBrand];
}

- (nullable NSString *)readUUIDFromLocalConfig {
    for (NSString *fn in @[@"showpara.json", @"para.json"]) {
        NSString *p = [L3DGetSharedConfigDir() stringByAppendingPathComponent:fn];
        NSData *d = [NSData dataWithContentsOfFile:p];
        if (!d) continue;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([json isKindOfClass:[NSDictionary class]]) {
            NSDictionary *data = json[@"Data"];
            if ([data isKindOfClass:[NSDictionary class]]) {
                NSString *uuid = data[@"UUID"];
                if ([uuid isKindOfClass:[NSString class]] && uuid.length > 6) {
                    return uuid;
                }
            }
        }
    }
    return nil;
}

- (NSString *)prefsFilePath {
    return [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"live3d_prefs.plist"];
}

- (void)reloadSharedPreferences {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:[self prefsFilePath]];
    if (!dict) return;
    NSInteger prefsVersion = [dict[@"prefsVersion"] integerValue];
    if (dict[@"filmBrand"] != nil) {
        NSInteger b = [dict[@"filmBrand"] integerValue];
        _filmBrand = (b == (NSInteger)L3DFilmBrandShenAI) ? L3DFilmBrandShenAI : L3DFilmBrand3DFan;
    }
    if (dict[@"filmBrandConfirmed"] != nil) {
        _filmBrandConfirmed = [dict[@"filmBrandConfirmed"] boolValue];
    }
    if (dict[@"sourceFormat"]) _sourceFormat = (L3DSourceFormat)[dict[@"sourceFormat"] integerValue];
    if (dict[@"scaleMode"]) _scaleMode = (L3DScaleMode)[dict[@"scaleMode"] integerValue];
    if (dict[@"fullWidthZoom2x"] != nil) {
        _fullWidthZoom2x = [dict[@"fullWidthZoom2x"] boolValue];
    } else if (dict[@"fullWidthZoomMode"] != nil) {
        _fullWidthZoom2x = ([dict[@"fullWidthZoomMode"] integerValue] == 2);
    }
    if (dict[@"swapEyes"]) _swapEyes = [dict[@"swapEyes"] boolValue];
    if (dict[@"autoStopWhenNoSurface"]) _autoStopWhenNoSurface = [dict[@"autoStopWhenNoSurface"] boolValue];
    if (dict[@"eyeTrackingEnabled"]) _eyeTrackingEnabled = [dict[@"eyeTrackingEnabled"] boolValue];
    if (dict[@"showEyeDistance"]) _showEyeDistance = [dict[@"showEyeDistance"] boolValue];
    if (dict[@"showEyeDistanceAlert"]) _showEyeDistanceAlert = [dict[@"showEyeDistanceAlert"] boolValue];
    if (prefsVersion < 2) {
        // One-time migration: ensure Depth PLUS defaults to OFF when upgrading from legacy prefs
        _plusModeEnabled = NO;
    } else if (dict[@"plusModeEnabled"] != nil) {
        _plusModeEnabled = [dict[@"plusModeEnabled"] boolValue];
    }
    if (dict[@"aiDepthStrength"]) {
        float s = MAX(0.5f, MIN(10.0f, [dict[@"aiDepthStrength"] floatValue]));
        _aiDepthStrength = s;
        _atomicAiDepthStrength.store(s, std::memory_order_relaxed);
    }
    if (dict[@"brightnessBoost"]) {
        float b = MAX(1.0f, MIN(1.25f, [dict[@"brightnessBoost"] floatValue]));
        _brightnessBoost = b;
        _atomicBrightnessBoost.store(b, std::memory_order_relaxed);
    }
    if (dict[@"autoBrightnessEnabled"] != nil) {
        _autoBrightnessEnabled = [dict[@"autoBrightnessEnabled"] boolValue];
    }
    if (prefsVersion < 2) {
        [self saveSharedPreferences];
    }
}

- (void)saveSharedPreferences {
    NSDictionary *dict = @{
        @"prefsVersion": @(2),
        @"filmBrand": @(self.filmBrand),
        @"filmBrandConfirmed": @(self.filmBrandConfirmed),
        @"sourceFormat": @(self.sourceFormat),
        @"scaleMode": @(self.scaleMode),
        @"fullWidthZoom2x": @(self.fullWidthZoom2x),
        @"swapEyes": @(self.swapEyes),
        @"autoStopWhenNoSurface": @(self.autoStopWhenNoSurface),
        @"eyeTrackingEnabled": @(self.eyeTrackingEnabled),
        @"showEyeDistance": @(self.showEyeDistance),
        @"showEyeDistanceAlert": @(self.showEyeDistanceAlert),
        @"plusModeEnabled": @(self.plusModeEnabled),
        @"aiDepthStrength": @(self.aiDepthStrength),
        @"brightnessBoost": @(self.brightnessBoost),
        @"autoBrightnessEnabled": @(self.autoBrightnessEnabled),
    };
    [dict writeToFile:[self prefsFilePath] atomically:YES];
}

- (BOOL)ensureInitializedWithDevice:(id<MTLDevice>)device {
    if (!device) {
        device = MTLCreateSystemDefaultDevice();
    }
    if (!device) {
        self.lastErrorMessage = @"无法创建 Metal 设备";
        return NO;
    }

    if (self.isS3DReady && self.api) {
        return YES;
    }

    [self.renderLock lock];
    if (self.isS3DReady && self.api) {
        [self.renderLock unlock];
        return YES;
    }

    if (!L3DLoadS3DApiAndInstallResourceHooks()) {
        self.lastErrorMessage = @"未加载 S3dapi.framework，请检查 Tweaks/Live3D 目录并签名";
        [self.renderLock unlock];
        return NO;
    }

    Class apiCls = L3DGetMS3DApiClass();
    if (!apiCls) {
        self.lastErrorMessage = @"MS3DApi 类不可用";
        [self.renderLock unlock];
        return NO;
    }
    L3DInstallVIDetectEyesOrientationHook();

    id<L3DMS3DApiProtocol> api = [[apiCls alloc] init];
    if (!api) {
        self.lastErrorMessage = @"MS3DApi 实例化失败";
        [self.renderLock unlock];
        return NO;
    }

    NSString *savedUUID = [self readUUIDFromLocalConfig];
    L3DSetSpoofBundleIDOnCurrentThread(YES);
    int ret = -1;
    if (savedUUID.length && [api respondsToSelector:@selector(InitMetalWithUUID:uuid:)]) {
        ret = [api InitMetalWithUUID:device uuid:savedUUID];
    }
    if (ret <= 0 && [api respondsToSelector:@selector(InitMetalWithDebug:uuid:)]) {
        ret = [api InitMetalWithDebug:device uuid:savedUUID ?: @""];
    }
    if (ret <= 0 && [api respondsToSelector:@selector(InitMetalWithDebug:)]) {
        ret = [api InitMetalWithDebug:device];
    }
    if (ret <= 0 && [api respondsToSelector:@selector(InitMetal:)]) {
        ret = [api InitMetal:device];
    }
    L3DSetSpoofBundleIDOnCurrentThread(NO);

    self.initReturnCode = ret;
    double loadedMove = [api respondsToSelector:@selector(getUserMove)] ? [api getUserMove] : 0.0;
    double loadedCot  = [api respondsToSelector:@selector(getLcdCotB)] ? [api getLcdCotB] : 0.0;
    L3DDiagLog(@"MS3DApi init ret=%d device=%@ uuid=%@ calibrated=%d move=%.6f cot=%.6f",
               ret, device.name, savedUUID ?: @"(none)", (int)self.isCalibrated, loadedMove, loadedCot);

    if (ret <= 0) {
        self.lastErrorMessage = [NSString stringWithFormat:@"MS3DApi 初始化失败 (码 %d)", ret];
        [self.renderLock unlock];
        return NO;
    }

    self.api = api;
    self.device = device;
    self.swapBlitQueue = [device newCommandQueue];
    self.isS3DReady = YES;
    self.mixParamsValid = NO;
    self.lastOrientation = -1;
    self.lastInType = -1;
    self.lastConfiguredPixelFormat = MTLPixelFormatInvalid;
    self.lastErrorMessage = nil;
    _atomicMixDirty.store(true);

    if ([api respondsToSelector:@selector(setPlusMode:)]) {
        [api setPlusMode:self.plusModeEnabled];
    }
    if ([api respondsToSelector:@selector(handAdjust:)]) {
        [api handAdjust:0];
    }

    __weak L3DEngine *weakSelf = self;
    if ([api respondsToSelector:@selector(SetEyesStatusCallback:)]) {
        [api SetEyesStatusCallback:^(int status) {
            L3DEngine *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.eyeTrackStatus = status;
            if (status > 0 && !strongSelf->_loggedEyeFirstLock) {
                strongSelf->_loggedEyeFirstLock = YES;
                L3DDiagLog(@"EyeTracking locked: %dmm", status);
            }
            int prevNotified = strongSelf.lastNotifiedEyeStatus;
            BOOL lockChanged = ((prevNotified <= 0) != (status <= 0));
            BOOL alertCrossed = ((prevNotified > 0 && prevNotified < 300) != (status > 0 && status < 300));
            if (lockChanged || alertCrossed || abs(prevNotified - status) >= 5) {
                strongSelf.lastNotifiedEyeStatus = status;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:strongSelf];
                });
            }
        }];
    }

    [self.renderLock unlock];
    [self updateEyeTrackingState];
    return YES;
}

- (void)reloadAfterCalibrationSync {
    dispatch_async(self.eyeTrackQueue, ^{
        [self.renderLock lock];
        id<L3DMS3DApiProtocol> oldApi = self.api;
        self.api = nil;
        self.isS3DReady = NO;
        self.mixParamsValid = NO;
        self.lastOrientation = -1;
        self.lastInType = -1;
        self.eyeTrackStatus = 0;
        self->_eyeTrackingRunning = NO;
        self->_eyeTrackingApi = nil;
        self->_loggedEyeFirstLock = NO;
        self->_revCalibParamPtr = NULL;
        self->_appliedReverseCalib = NO;
        self->_atomicMixDirty.store(true);
        if (oldApi) {
            if ([oldApi respondsToSelector:@selector(closeDetectEyes)]) {
                [oldApi closeDetectEyes];
            }
            if ([oldApi respondsToSelector:@selector(shutDown)]) {
                [oldApi shutDown];
            }
        }
        id<MTLDevice> dev = self.device ?: MTLCreateSystemDefaultDevice();
        [self.renderLock unlock];

        // Rebuild a fresh MS3DApi so ShowPhone::getPara() pulls the updated showpara.json
        // and iOSMetal3D / iOSMetalDraw / VIDetectEyes bind to the NEW S3DParam* (initS3DParam: alone does NOT update iOSMetalDraw!).
        if (dev) {
            BOOL ok = [self ensureInitializedWithDevice:dev];
            L3DDiagLog(@"reloadAfterCalibrationSync rebuilt MS3DApi ok=%d", (int)ok);
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
        });
    });
}

- (nullable id<MTLTexture>)depthStencilTextureForDevice:(id<MTLDevice>)device width:(NSUInteger)w height:(NSUInteger)h {
    if (self.depthStencilTex && self.depthStencilTex.width == w && self.depthStencilTex.height == h && self.depthStencilTex.device == device) {
        return self.depthStencilTex;
    }
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                    width:w
                                                                                   height:h
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModePrivate;
    self.depthStencilTex = [device newTextureWithDescriptor:desc];
    return self.depthStencilTex;
}

// Pure hardware GPU blit swapping left<->right (SBS/VR-LR) or top<->bottom (TB/VR-TB) halves (~0.05ms on A18)
- (id<MTLTexture>)swapEyesTextureIfNeeded:(id<MTLTexture>)srcTex
                                   device:(id<MTLDevice>)device
                               sourceFmt:(L3DSourceFormat)sourceFmt {
    if (!self.swapEyes || !srcTex || !device) return srcTex;

    BOOL isLR = (sourceFmt == L3DSourceFormatLR || sourceFmt == L3DSourceFormatVR180LR || sourceFmt == L3DSourceFormatVR360LR);
    BOOL isTB = (sourceFmt == L3DSourceFormatTB || sourceFmt == L3DSourceFormatVR180TB || sourceFmt == L3DSourceFormatVR360TB);
    if (!isLR && !isTB) return srcTex;

    NSUInteger w = srcTex.width;
    NSUInteger h = srcTex.height;
    if (w < 4 || h < 4) return srcTex;

    if (!self.swapBlitQueue || self.swapBlitQueue.device != device) {
        self.swapBlitQueue = [device newCommandQueue];
    }
    if (!self.swapBlitQueue) return srcTex;

    if (!self.swapTexture ||
        self.swapTexture.width != w ||
        self.swapTexture.height != h ||
        self.swapTexture.pixelFormat != srcTex.pixelFormat ||
        self.swapTexture.device != device) {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:srcTex.pixelFormat
                                                                                        width:w
                                                                                       height:h
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModePrivate;
        self.swapTexture = [device newTextureWithDescriptor:desc];
    }
    if (!self.swapTexture) return srcTex;

    id<MTLCommandBuffer> cb = [self.swapBlitQueue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (isLR) {
        NSUInteger halfW = w / 2;
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(halfW, 0, 0) sourceSize:MTLSizeMake(halfW, h, 1)
                    toTexture:self.swapTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(halfW, h, 1)
                    toTexture:self.swapTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(halfW, 0, 0)];
    } else {
        NSUInteger halfH = h / 2;
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, halfH, 0) sourceSize:MTLSizeMake(w, halfH, 1)
                    toTexture:self.swapTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, halfH, 1)
                    toTexture:self.swapTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, halfH, 0)];
    }
    [blit endEncoding];
    [cb commit];
    // Blit takes <0.1ms and ensures cross-queue visibility before S3dapi's own MTLCommandQueue reads swapTexture
    [cb waitUntilCompleted];
    return self.swapTexture;
}

// Zero-overhead GPU 2x center zoom per eye for Full-Width 3D (L3DScaleModeFullWidth + fullWidthZoom2x).
// S3dapi SetDisplayMode(3) defines each eye's display aspect ratio as eyeW / eyeH.
// Exact 2.0x uniform zoom relative to default Full-Width fit inside viewW x viewH with zero stretch.
- (id<MTLTexture>)zoomTextureIfNeeded:(id<MTLTexture>)srcTex
                               device:(id<MTLDevice>)device
                               inType:(int)inType
                                viewW:(int)viewW
                                viewH:(int)viewH {
    if (!srcTex || !device) return srcTex;
    BOOL isLR = (inType == (int)L3DSourceFormatLR);
    BOOL isTB = (inType == (int)L3DSourceFormatTB);
    if (!isLR && !isTB) return srcTex;

    NSUInteger w = srcTex.width;
    NSUInteger h = srcTex.height;
    NSUInteger eyeW = isLR ? (w / 2) : w;
    NSUInteger eyeH = isTB ? (h / 2) : h;
    if (eyeW < 32 || eyeH < 32 || viewW < 16 || viewH < 16) return srcTex;

    double eyeAspect = (double)eyeW / (double)eyeH;
    double screenAspect = (double)viewW / (double)viewH;
    if (eyeAspect <= 1e-6 || screenAspect <= 1e-6) return srcTex;

    double fracW = 1.0;
    double fracH = 1.0;
    if (eyeAspect <= screenAspect) {
        fracW = fmin(1.0, (screenAspect / eyeAspect) / 2.0);
        fracH = 0.5;
    } else {
        fracW = 0.5;
        fracH = fmin(1.0, (eyeAspect / screenAspect) / 2.0);
    }
    fracW = fmax(0.05, fmin(1.0, fracW));
    fracH = fmax(0.05, fmin(1.0, fracH));

    NSUInteger cropW = MIN(eyeW, MAX((NSUInteger)16, (NSUInteger)llround((double)eyeW * fracW))) & ~(NSUInteger)1;
    NSUInteger cropH = MIN(eyeH, MAX((NSUInteger)16, (NSUInteger)llround((double)eyeH * fracH))) & ~(NSUInteger)1;
    if (cropW < 16 || cropH < 16) return srcTex;
    if (cropW >= eyeW && cropH >= eyeH) return srcTex;

    NSUInteger outW = isLR ? (cropW * 2) : cropW;
    NSUInteger outH = isTB ? (cropH * 2) : cropH;
    NSUInteger offX = (eyeW - cropW) / 2;
    NSUInteger offY = (eyeH - cropH) / 2;

    if (!self.swapBlitQueue || self.swapBlitQueue.device != device) {
        self.swapBlitQueue = [device newCommandQueue];
    }
    if (!self.swapBlitQueue) return srcTex;

    if (!self.zoom2xTexture ||
        self.zoom2xTexture.width != outW ||
        self.zoom2xTexture.height != outH ||
        self.zoom2xTexture.pixelFormat != srcTex.pixelFormat ||
        self.zoom2xTexture.device != device) {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:srcTex.pixelFormat
                                                                                        width:outW
                                                                                       height:outH
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModePrivate;
        self.zoom2xTexture = [device newTextureWithDescriptor:desc];
    }
    if (!self.zoom2xTexture) return srcTex;

    id<MTLCommandBuffer> cb = [self.swapBlitQueue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (!cb || !blit) return srcTex;
    if (isLR) {
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(offX, offY, 0) sourceSize:MTLSizeMake(cropW, cropH, 1)
                    toTexture:self.zoom2xTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(eyeW + offX, offY, 0) sourceSize:MTLSizeMake(cropW, cropH, 1)
                    toTexture:self.zoom2xTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(cropW, 0, 0)];
    } else {
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(offX, offY, 0) sourceSize:MTLSizeMake(cropW, cropH, 1)
                    toTexture:self.zoom2xTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(offX, eyeH + offY, 0) sourceSize:MTLSizeMake(cropW, cropH, 1)
                    toTexture:self.zoom2xTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, cropH, 0)];
    }
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    return self.zoom2xTexture;
}

// Pre-3D GPU brightness soft-shoulder boost & sRGB double-gamma fix for non-DepthEngine inputs (SBS/TB/VR)
- (id<MTLTexture>)preprocessTextureForBrightnessAndSRGB:(id<MTLTexture>)srcTex
                                                 device:(id<MTLDevice>)device
                                                  boost:(float)boost {
    if (!srcTex || !device) return srcTex;
    MTLPixelFormat pfmt = srcTex.pixelFormat;
    BOOL isSRGB = (pfmt == MTLPixelFormatBGRA8Unorm_sRGB || pfmt == MTLPixelFormatRGBA8Unorm_sRGB);
    BOOL needBoost = (boost > 1.005f);
    if (!isSRGB && !needBoost) return srcTex;

    // Zero-copy fast path when only fixing sRGB double-gamma (no boost requested) and texture supports PixelFormatView
    if (isSRGB && !needBoost && (srcTex.usage & MTLTextureUsagePixelFormatView)) {
        MTLPixelFormat linearFmt = (pfmt == MTLPixelFormatBGRA8Unorm_sRGB) ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
        id<MTLTexture> viewTex = [srcTex newTextureViewWithPixelFormat:linearFmt];
        if (viewTex) return viewTex;
    }

    // Ensure readable by compute shader
    if (!(srcTex.usage & MTLTextureUsageShaderRead)) {
        return srcTex;
    }

    NSUInteger w = srcTex.width;
    NSUInteger h = srcTex.height;
    if (w < 2 || h < 2) return srcTex;

    if (!self.swapBlitQueue || self.swapBlitQueue.device != device) {
        self.swapBlitQueue = [device newCommandQueue];
    }
    if (!self.swapBlitQueue) return srcTex;

    if (!self.boostPipeline || self.boostPipeline.device != device) {
        NSError *err = nil;
        NSString *srcStr = [NSString stringWithUTF8String:kL3DBrightnessBoostMSL];
        id<MTLLibrary> lib = [device newLibraryWithSource:srcStr options:nil error:&err];
        if (!lib) {
            L3DDiagLog(@"Failed to compile brightness boost MSL: %@", err.localizedDescription);
            return srcTex;
        }
        id<MTLFunction> fn = [lib newFunctionWithName:@"l3d_boost_brightness"];
        if (!fn) return srcTex;
        self.boostPipeline = [device newComputePipelineStateWithFunction:fn error:&err];
        if (!self.boostPipeline) {
            L3DDiagLog(@"Failed to build brightness boost pipeline: %@", err.localizedDescription);
            return srcTex;
        }
    }

    if (!self.boostTexture ||
        self.boostTexture.width != w ||
        self.boostTexture.height != h ||
        self.boostTexture.device != device) {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                        width:w
                                                                                       height:h
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        desc.storageMode = MTLStorageModePrivate;
        self.boostTexture = [device newTextureWithDescriptor:desc];
    }
    if (!self.boostTexture) return srcTex;

    struct { float boost; uint32_t isSRGBInput; } params = { needBoost ? boost : 1.0f, isSRGB ? 1u : 0u };
    id<MTLCommandBuffer> cb = [self.swapBlitQueue commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!cb || !enc) return srcTex;

    [enc setComputePipelineState:self.boostPipeline];
    [enc setTexture:srcTex atIndex:0];
    [enc setTexture:self.boostTexture atIndex:1];
    [enc setBytes:&params length:sizeof(params) atIndex:0];

    NSUInteger tw = MIN((NSUInteger)16, MAX((NSUInteger)1, self.boostPipeline.threadExecutionWidth));
    NSUInteger th = MIN((NSUInteger)16, MAX((NSUInteger)1, self.boostPipeline.maxTotalThreadsPerThreadgroup / tw));
    MTLSize tg = MTLSizeMake(tw, th, 1);
    MTLSize grid = MTLSizeMake((w + tw - 1) / tw, (h + th - 1) / th, 1);
    [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    return self.boostTexture;
}

// Exact 180-deg reverse-landscape eye-tracking & calibration parameter symmetry (leaves lenticular interlacing 100% untouched).
// Verified against S3dapi.framework (S3DParam::CalcTempPara / GetMovex) and v3dstar.metallib (Mould3DLEDNEW202502):
//   offsetx_rev == -offsetx_norm + Delta_geom (mod P_curr)
//   CameraX_rev = -CameraX, CameraY_rev = -CameraY, HDistMvFix_rev = -HDistMvFix
//   UserMove_rev = frac(-UserMove_orig + Delta_geom / P_curr) + 1.0
//   modxy0_rev = modxy0_orig ^ ((screenW - screenH) & 1)
- (void)syncReverseLandscapeCalibration:(BOOL)reverseActive
                                screenW:(int)screenW
                                screenH:(int)screenH {
    if (!self.api) return;
    static Ivar s3dParamIvar = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s3dParamIvar = class_getInstanceVariable([self.api class], "_s3dParam");
    });
    if (!s3dParamIvar) return;
    uint8_t *p = *(uint8_t **)((uint8_t *)(__bridge void *)self.api + ivar_getOffset(s3dParamIvar));
    if (!p) return;

    uint8_t *s3dPhone  = *(uint8_t **)(p + 0xd8);
    uint8_t *showPhone = *(uint8_t **)(p + 0xe0);
    double  *camXPtr   = (double *)(p + 0x70);
    double  *camYPtr   = (double *)(p + 0x78);
    double  *hdistPtr  = (double *)(p + 0x88);
    double  *uMovePtr  = (double *)(p + 0x220);
    double  *eyeMvPtr  = (double *)(p + 0x250);
    int32_t *modxyPtr  = s3dPhone ? (int32_t *)(s3dPhone + 0x1c0) : (int32_t *)(p + 0x48);

    if (p != _revCalibParamPtr) {
        double cx = *camXPtr, cy = *camYPtr, hd = *hdistPtr, um = *uMovePtr;
        if (!std::isfinite(cx) || !std::isfinite(cy) || !std::isfinite(hd) || !std::isfinite(um)) return;
        if (fabs(cx) > 300.0 || fabs(cy) > 300.0) return;
        _revCalibParamPtr    = p;
        _origCameraX         = cx;
        _origCameraY         = cy;
        _origHDistMvFix      = hd;
        _origUserMove        = um;
        _origModxy0          = *modxyPtr;
        _appliedReverseCalib = NO;
    }

    if (!reverseActive) {
        if (_appliedReverseCalib) {
            *camXPtr  = _origCameraX;
            *camYPtr  = _origCameraY;
            *hdistPtr = _origHDistMvFix;
            *uMovePtr = _origUserMove;
            *modxyPtr = _origModxy0;
            *eyeMvPtr = 0.0; // Clear stale reverse mEyeMoveX & bypass 0.05px deadzone
            _appliedReverseCalib = NO;
            L3DDiagLog(@"Reverse-landscape eye-tracking calibration -> RESTORED (camX=%.2f camY=%.2f um=%.5f)",
                       _origCameraX, _origCameraY, _origUserMove);
        } else {
            _origCameraX    = *camXPtr;
            _origCameraY    = *camYPtr;
            _origHDistMvFix = *hdistPtr;
            _origUserMove   = *uMovePtr;
            _origModxy0     = *modxyPtr;
        }
        return;
    }

    // 1. Predict exact P_curr that S3DParam::CalcTempPara will compute on this frame
    double mCover0 = *(double *)(p + 0x1d8);
    double mD      = *(double *)(p + 0x40);
    double mBestL  = *(double *)(p + 0x298);
    double mIPD    = *(double *)(p + 0x170);
    double mFovVGA = *(double *)(p + 0x80);
    double mCurrL  = *(double *)(p + 0x180);
    if (mCover0 < 0.5 || mBestL < 10.0) return;

    double currL = (mCurrL > 10.0) ? mCurrL : mBestL;
    uint8_t *el = *(uint8_t **)(p + 0x118);
    if (el) {
        int32_t hasFace  = *(int32_t *)(el + 0x48);
        uint8_t isAdjust = *(uint8_t *)(el + 0x4c);
        double  eyeDist  = *(double *)(el + 0x30);
        if (hasFace >= 1) {
            if (isAdjust == 1) {
                currL = mBestL;
            } else if (eyeDist > 1e-3 && mFovVGA > 1e-6) {
                currL = (mIPD * (640.0 / eyeDist)) / mFovVGA;
            }
        }
    }
    double pBest = mCover0 * (mBestL + mD) / mBestL;
    double pCurr = (currL > 1.0) ? (mCover0 * (currL + mD) / currL) : pBest;
    if (pCurr < 0.1) pCurr = pBest;

    // 2. Exact shader cotB = 3.0 * (mCot + mCotFix / 3.0)
    double mCot    = *(double *)(p + 0x1c0);
    double mCotFix = *(double *)(p + 0x190);
    double cotB    = 3.0 * mCot + mCotFix;

    // 3. Exact geometric phase offset Delta_geom (in pixels) for full physical screen (screenW x screenH)
    const char *f0Code = s3dPhone ? *(const char **)(s3dPhone + 0x1e0)
                                  : (showPhone ? *(const char **)(showPhone + 0x78) : NULL);
    BOOL isOldLEDNew = (f0Code && strcmp(f0Code, "Mould3DLEDNEW") == 0);
    double deltaGeom = 0.0;
    if (!isOldLEDNew) {
        deltaGeom = (cotB >= 1.0)
            ? (cotB * (double)(screenH - 1) - (double)(screenW - 1) - 0.5 * cotB)
            : (cotB * (double)(screenH - 1) - (double)(screenW - 1) + 0.5);
    } else {
        int32_t plusMode = *(int32_t *)(p + 0x234);
        double ratio = *(double *)(p + 0x50);
        if (plusMode >= 1) {
            float dL = (float)(currL - mBestL);
            if (dL > 500.0f) dL = 500.0f;
            if (dL < 0.0f)   dL = 0.0f;
            double rMax = *(double *)(p + 0x58);
            double rMin = *(double *)(p + 0x60);
            ratio = rMin + (rMax - rMin) * ((double)dL / 500.0);
        }
        deltaGeom = (cotB >= 1.0)
            ? (cotB * (double)(screenH - 1) - (double)(screenW - 1) - 2.0 * cotB + 1.5 * cotB * ratio)
            : (cotB * (double)(screenH - 1) - (double)(screenW - 1) - (2.0 / cotB) * (1.0 - ratio) + 0.5 * ratio);
    }

    // 4. Wrap UserMove into [1.0, 2.0) so ParaUniforms.offsetx stays strictly positive
    double rawUM = -_origUserMove + deltaGeom / pCurr;
    double revUM = (rawUM - floor(rawUM)) + 1.0;

    // 5. Apply exact reverse-landscape S3DParam eye-tracking & phase calibration
    *camXPtr  = -_origCameraX;
    *camYPtr  = -_origCameraY;
    *hdistPtr = -_origHDistMvFix;
    *uMovePtr = revUM;
    if (((screenW - screenH) & 1) != 0) {
        *modxyPtr = _origModxy0 ^ 1;
    }
    if (!_appliedReverseCalib) {
        *eyeMvPtr = 0.0;
        _appliedReverseCalib = YES;
        L3DDiagLog(@"Reverse-landscape eye-tracking calibration -> ACTIVE (camX=%.2f camY=%.2f hd=%.3f cotB=%.5f pCurr=%.5f revUM=%.5f)",
                   *camXPtr, *camYPtr, *hdistPtr, cotB, pCurr, revUM);
    }
}

- (BOOL)ensurePtCoreInitializedLocked {
    if (self.isPtCoreReady && _ptRenderer != NULL) return YES;
    if (!L3DLoadPtCoreFramework()) {
        self.lastErrorMessage = @"未加载 ptcore.framework / FaceMeshIOSLib.framework，请检查 Tweaks/Live3D 目录并签名";
        return NO;
    }
    Class ptCls = L3DGetPtCoreObjCClass();
    if (!ptCls) {
        self.lastErrorMessage = @"PtCoreObjC 类不可用";
        return NO;
    }
    SEL selCreate = NSSelectorFromString(@"createRenderer");
    SEL selInit   = NSSelectorFromString(@"initRenderer:");
    SEL selForce  = NSSelectorFromString(@"setForceMode:");
    if (![ptCls respondsToSelector:selCreate] || ![ptCls respondsToSelector:selInit]) {
        self.lastErrorMessage = @"PtCoreObjC 接口不匹配";
        return NO;
    }
    L3DSetInLive3DPtCoreRender(YES);
    void *r = ((void *(*)(id, SEL))objc_msgSend)(ptCls, selCreate);
    if (r) {
        ((void (*)(id, SEL, void *))objc_msgSend)(ptCls, selInit, r);
        if ([ptCls respondsToSelector:selForce]) {
            ((void (*)(id, SEL, int))objc_msgSend)(ptCls, selForce, 1);
        }
    }
    L3DSetInLive3DPtCoreRender(NO);
    if (!r) {
        self.lastErrorMessage = @"PtCore 渲染器创建失败";
        return NO;
    }
    _ptRenderer = r;
    _ptLastRotation = -1;
    _ptLastStereoFmt = -1;
    self.isPtCoreReady = YES;
    self.lastErrorMessage = nil;

    NSString *jsonStr = [NSString stringWithContentsOfFile:[self shenAIParamsFilePath] encoding:NSUTF8StringEncoding error:nil];
    if (jsonStr.length < 16 && !_ptTriedAutoSync) {
        _ptTriedAutoSync = YES;
        jsonStr = L3DSyncShenAIParamsFromLiveContainer(NULL);
    }
    if (jsonStr.length >= 16) {
        [self pushShenAIParamsToPtCoreIfLoaded:jsonStr];
    }
    L3DDiagLog(@"PtCoreObjC renderer initialized (ptr=%p, hasParams=%d)", r, (int)(jsonStr.length >= 16));
    return YES;
}

- (BOOL)renderTextureWithPtCore:(id<MTLTexture>)inputTexture
                     toDrawable:(id<CAMetalDrawable>)drawable
           renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
                     viewRectPx:(CGRect)viewRectPx
                    isLandscape:(BOOL)isLandscape
                 overrideSource:(L3DSourceFormat)sourceFmt
                        backend:(NSString *)backendName {
    id<MTLDevice> dev = drawable.texture.device ?: inputTexture.device;
    int inW = (int)inputTexture.width;
    int inH = (int)inputTexture.height;
    int drawW = (int)drawable.texture.width;
    int drawH = (int)drawable.texture.height;
    if (inW < 2 || inH < 2 || drawW < 2 || drawH < 2 || !dev) return NO;

    self.lastInputWidth = inW;
    self.lastInputHeight = inH;
    float boost = _atomicBrightnessBoost.load(std::memory_order_relaxed);

    // Reuse CoreML Depth Anything V2 for 2D->3D!
    id<MTLTexture> depthSBSTex = nil;
    int inType = (int)sourceFmt;
    if (sourceFmt == L3DSourceFormat2D) {
        L3DDepthEngine *depthEngine = [L3DDepthEngine shared];
        [depthEngine prepareWithDevice:dev];
        depthSBSTex = [depthEngine synthesizeSBSTextureFromInput:inputTexture
                                                         device:dev
                                                       swapEyes:self.swapEyes
                                                       plusMode:self.plusModeEnabled
                                                  depthStrength:_atomicAiDepthStrength.load(std::memory_order_relaxed)
                                                brightnessBoost:boost];
        if (depthSBSTex) {
            _loggedDepthWarmupSkip = NO;
            inType = (int)L3DSourceFormatLR;
        } else {
            if (!_loggedDepthWarmupSkip) {
                _loggedDepthWarmupSkip = YES;
                L3DDiagLog(@"2D->3D DepthEngine warming up (ShenAI backend)");
            }
            return NO;
        }
    }

    if (![self.renderLock tryLock]) return NO;
    if (!self.isActive) {
        [self.renderLock unlock];
        return NO;
    }
    if (![self ensurePtCoreInitializedLocked]) {
        [self.renderLock unlock];
        return NO;
    }

    self.device = dev;
    if (!self.swapBlitQueue || self.swapBlitQueue.device != dev) {
        self.swapBlitQueue = [dev newCommandQueue];
    }

    id<MTLTexture> texToRender = depthSBSTex ?: [self preprocessTextureForBrightnessAndSRGB:inputTexture device:dev boost:boost];
    int viewX = MAX(0, (int)floor(viewRectPx.origin.x + 0.5));
    int viewY = MAX(0, (int)floor(viewRectPx.origin.y + 0.5));
    int rectW = (int)floor(viewRectPx.size.width + 0.5);
    int rectH = (int)floor(viewRectPx.size.height + 0.5);
    int viewW = (rectW >= 2 && rectW <= drawW) ? rectW : drawW;
    int viewH = (rectH >= 2 && rectH <= drawH) ? rectH : drawH;

    if (self.scaleMode == L3DScaleModeFullWidth && self.fullWidthZoom2x) {
        texToRender = [self zoomTextureIfNeeded:texToRender device:dev inType:inType viewW:viewW viewH:viewH];
    }

    // Compute aspect-fit viewport inside viewRectPx (for Standard / FullWidth) or Fill
    float dstX = (float)viewX;
    float dstY = (float)viewY;
    float dstW = (float)viewW;
    float dstH = (float)viewH;
    if (self.scaleMode != L3DScaleModeFill && texToRender.height > 0) {
        double srcAspect = (double)texToRender.width / (double)texToRender.height;
        if (depthSBSTex || self.scaleMode == L3DScaleModeFullWidth || srcAspect >= 2.6) {
            srcAspect *= 0.5; // Full-SBS single-eye aspect
        }
        double boxAspect = (double)viewW / (double)viewH;
        if (srcAspect > 0.05 && boxAspect > 0.05) {
            if (srcAspect > boxAspect) {
                dstH = (float)round((double)viewW / srcAspect);
                dstY = (float)viewY + ((float)viewH - dstH) * 0.5f;
            } else {
                dstW = (float)round((double)viewH * srcAspect);
                dstX = (float)viewX + ((float)viewW - dstW) * 0.5f;
            }
        }
    }
    float glBottom = fmaxf(0.0f, (float)drawH - (dstY + dstH));

    // Native 4-orientation rotation for ptcore.framework (0/90/180/270)
    int ori = gCachedInterfaceOrientation.load(std::memory_order_acquire);
    int ptRot = isLandscape ? 90 : 0;
    if (ori == (int)UIInterfaceOrientationPortrait)                ptRot = 0;
    else if (ori == (int)UIInterfaceOrientationLandscapeRight)     ptRot = 90;
    else if (ori == (int)UIInterfaceOrientationPortraitUpsideDown) ptRot = 180;
    else if (ori == (int)UIInterfaceOrientationLandscapeLeft)      ptRot = 270;

    int desiredStereoFmt = (depthSBSTex != nil) ? 0 : (self.swapEyes ? 1 : 0);

    Class ptCls = L3DGetPtCoreObjCClass();
    MTLRenderPassDescriptor *rpd = [renderPassDescriptor copy];
    if (rpd.colorAttachments[0].texture == nil) {
        rpd.colorAttachments[0].texture = drawable.texture;
    }
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

    BOOL ok = NO;
    L3DSetInLive3DPtCoreRender(YES);
    @try {
        if (ptRot != _ptLastRotation) {
            SEL selRot = NSSelectorFromString(@"setRotation:");
            if ([ptCls respondsToSelector:selRot]) {
                ((void (*)(id, SEL, int))objc_msgSend)(ptCls, selRot, ptRot);
            }
            _ptLastRotation = ptRot;
        }
        if (desiredStereoFmt != _ptLastStereoFmt) {
            SEL selFmt = NSSelectorFromString(@"setStereoFmt:");
            if ([ptCls respondsToSelector:selFmt]) {
                ((void (*)(id, SEL, int))objc_msgSend)(ptCls, selFmt, desiredStereoFmt);
            }
            _ptLastStereoFmt = desiredStereoFmt;
        }
        SEL selUpdate = NSSelectorFromString(@"updateMediaTexture::");
        SEL selDraw   = NSSelectorFromString(@"drawFrame:withLeft:bottom:width:height:screenWidth:screenHeight:renderPassDescriptor:drawable:");
        if ([ptCls respondsToSelector:selUpdate] && [ptCls respondsToSelector:selDraw]) {
            ((void (*)(id, SEL, void *, void *))objc_msgSend)(ptCls, selUpdate, _ptRenderer, (__bridge void *)texToRender);
            ok = ((BOOL (*)(id, SEL, void *, float, float, float, float, float, float, void *, void *))objc_msgSend)(
                ptCls, selDraw, _ptRenderer,
                dstX, glBottom, dstW, dstH,
                (float)drawW, (float)drawH,
                (__bridge void *)rpd, (__bridge void *)drawable);
        }
    } @catch (NSException *ex) {
        L3DDiagLog(@"PtCoreObjC drawFrame exception: %@ (%@)", ex.name, ex.reason);
        ok = NO;
    }
    L3DSetInLive3DPtCoreRender(NO);

    if (ok) {
        self.lastRenderedTexture = texToRender;
        [self noteSynthesizableSurfaceActivity];
        self.renderedFrameCount += 1;
        self.fpsFrameCount += 1;
        CFTimeInterval now = CACurrentMediaTime();
        if (self.fpsLastTime == 0.0) {
            self.fpsLastTime = now;
        } else if (now - self.fpsLastTime >= 0.5) {
            self.renderFPS = (float)(self.fpsFrameCount / (now - self.fpsLastTime));
            self.fpsFrameCount = 0;
            self.fpsLastTime = now;
        }
        if (backendName.length) {
            self.lastRenderBackend = [NSString stringWithFormat:@"%@(深AI)", backendName];
        }
    }
    [self.renderLock unlock];
    return ok;
}

- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
           viewRectPx:(CGRect)viewRectPx
          isLandscape:(BOOL)isLandscape
       overrideSource:(L3DSourceFormat)sourceFmt
         forCalibMode:(BOOL)forCalibMode
              backend:(NSString *)backendName {
    if (!inputTexture || !drawable || !renderPassDescriptor) return NO;
    if (!forCalibMode && !self.isActive) return NO;

    // Route to 深AI幻境 (ptcore.framework) backend strictly based on session-latched brand
    if (!forCalibMode && self.activeSessionFilmBrand == L3DFilmBrandShenAI) {
        return [self renderTextureWithPtCore:inputTexture
                                  toDrawable:drawable
                        renderPassDescriptor:renderPassDescriptor
                                  viewRectPx:viewRectPx
                                 isLandscape:isLandscape
                              overrideSource:sourceFmt
                                     backend:backendName];
    }

    id<MTLDevice> dev = drawable.texture.device ?: inputTexture.device;
    if (![self ensureInitializedWithDevice:dev]) {
        return NO;
    }

    int inW = (int)inputTexture.width;
    int inH = (int)inputTexture.height;
    int drawW = (int)drawable.texture.width;
    int drawH = (int)drawable.texture.height;
    if (inW < 2 || inH < 2 || drawW < 2 || drawH < 2) return NO;

    self.lastInputWidth = inW;
    self.lastInputHeight = inH;

    // CRITICAL VERIFIED OFFICIAL REQUIREMENT (from V3DMTKView::createMTKView @ 0x100040dec):
    // displaywidth  = ALWAYS MAX(nativeBounds.w, nativeBounds.h) (long side, e.g. 2532)
    // displayHeight = ALWAYS MIN(nativeBounds.w, nativeBounds.h) (short side, e.g. 1170)
    // NEVER swap them in portrait — orientation=1 handles portrait lenticular rotation!
    if (self.cachedLongSide < 2 || self.cachedShortSide < 2) {
        CGRect nb = [UIScreen mainScreen].nativeBounds;
        self.cachedLongSide  = (int)round(MAX(nb.size.width, nb.size.height));
        self.cachedShortSide = (int)round(MIN(nb.size.width, nb.size.height));
    }
    int screenW = self.cachedLongSide;
    int screenH = self.cachedShortSide;

    // Authoritative screen orientation: 0 = Landscape, 1 = Portrait
    int orientation = isLandscape ? 0 : 1;

    int viewX = (int)floor(viewRectPx.origin.x + 0.5);
    int viewY = (int)floor(viewRectPx.origin.y + 0.5);
    int rectW = (int)floor(viewRectPx.size.width + 0.5);
    int rectH = (int)floor(viewRectPx.size.height + 0.5);
    int viewW = (rectW >= 2 && rectW <= drawW) ? rectW : drawW;
    int viewH = (rectH >= 2 && rectH <= drawH) ? rectH : drawH;
    if (viewX < 0) viewX = 0;
    if (viewY < 0) viewY = 0;

    int scaleType = (int)self.scaleMode;
    MTLPixelFormat rawDrawableFmt = drawable.texture.pixelFormat;
    MTLPixelFormat fmt = rawDrawableFmt;
    BOOL drawableIsSRGB = (rawDrawableFmt == MTLPixelFormatBGRA8Unorm_sRGB || rawDrawableFmt == MTLPixelFormatRGBA8Unorm_sRGB);
    if (drawableIsSRGB) {
        // S3dapi's Draw3DTemplate sets MTLTextureUsageShaderWrite on _colorPixelFormat, which crashes Metal on _sRGB!
        fmt = (rawDrawableFmt == MTLPixelFormatBGRA8Unorm_sRGB) ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
    }
    int inType = (int)sourceFmt;
    float boost = _atomicBrightnessBoost.load(std::memory_order_relaxed);

    // 2D -> 3D Upgrade: Use CoreML Depth Anything V2-Small on ANE (518x294 + temporal smoothing + GPU DIBR)
    // Generates an SBS stereo texture and feeds S3dapi with inType=1, bypassing S3dapi's heavy 66MB TFLite!
    id<MTLTexture> depthSBSTex = nil;
    if (!forCalibMode && sourceFmt == L3DSourceFormat2D) {
        L3DDepthEngine *depthEngine = [L3DDepthEngine shared];
        [depthEngine prepareWithDevice:dev];
        depthSBSTex = [depthEngine synthesizeSBSTextureFromInput:inputTexture
                                                         device:dev
                                                       swapEyes:self.swapEyes
                                                       plusMode:self.plusModeEnabled
                                                  depthStrength:_atomicAiDepthStrength.load(std::memory_order_relaxed)
                                                brightnessBoost:boost];
        if (depthSBSTex) {
            _loggedDepthWarmupSkip = NO;
            inType = (int)L3DSourceFormatLR; // Feed pre-warped Full-SBS directly to S3dapi lenticular weaver!
        } else {
            // CRITICAL CRASH-C1 FIX: NEVER fall back to S3dapi inType=0 (loads 66MB TFLite model.bmd + GPU delegate
            // concurrently with CoreML DepthAnythingV2Small -> Jetsam OOM kill!). Pass through 2D safely while warming up.
            if (!_loggedDepthWarmupSkip) {
                _loggedDepthWarmupSkip = YES;
                L3DDiagLog(@"2D->3D DepthEngine warming up or unavailable; skipping S3dapi inType=0 fallback to prevent OOM");
            }
            return NO;
        }
    }

    // CRITICAL ASPECT RATIO FIX (verified from S3dapi iOSMetalDraw::draw @ 0xcaa80..0xcab70):
    // For inType=1 (LR), DisplayMode=2 (outscaleType=1, 标准) treats texture as Half-SBS (texW/texH),
    // whereas DisplayMode=3 (outscaleType=2, 3D全宽) applies (texW/texH)*0.5 for Full-SBS (2*eyeW x eyeH)!
    // So when feeding our Full-SBS depthSBSTex, map 标准(1)->2 so original aspect is preserved 1:1 without 2x stretch!
    int mixScaleType = scaleType;
    if (depthSBSTex && scaleType != L3DScaleModeFill) {
        mixScaleType = L3DScaleModeFullWidth;
    }

    // Non-blocking tryLock on normal playback prevents frame pile-up / UI freeze under heavy AI load
    if (forCalibMode) {
        [self.renderLock lock];
    } else if (![self.renderLock tryLock]) {
        return NO;
    }

    if (!self.api || (!forCalibMode && !self.isActive)) {
        [self.renderLock unlock];
        return NO;
    }

    // Copy renderPassDescriptor so we never mutate caller's descriptor
    MTLRenderPassDescriptor *rpd = [renderPassDescriptor copy];
    if (!rpd) {
        [self.renderLock unlock];
        return NO;
    }

    // If drawable is _sRGB, bind a non-sRGB texture view as colorAttachments[0] to match linear pipeline fmt
    if (drawableIsSRGB) {
        if (drawable.texture.usage & MTLTextureUsagePixelFormatView) {
            id<MTLTexture> nonSRGBTarget = [drawable.texture newTextureViewWithPixelFormat:fmt];
            if (nonSRGBTarget) {
                rpd.colorAttachments[0].texture = nonSRGBTarget;
            } else {
                [self.renderLock unlock];
                return NO;
            }
        } else {
            // Cannot safely render S3dapi's ShaderWrite pipeline onto an _sRGB drawable without PixelFormatView
            [self.renderLock unlock];
            return NO;
        }
    }

    // CRITICAL CRASH-C4 FIX: Ensure BOTH depthAttachment and stencilAttachment are Depth32Float_Stencil8 (0x104)
    // AND match exact drawable dimensions (drawW x drawH) for S3dapi's hardcoded render pipeline!
    id<MTLTexture> curDepth = rpd.depthAttachment.texture;
    id<MTLTexture> curStencil = rpd.stencilAttachment.texture;
    BOOL depthValid = (curDepth &&
                       curDepth.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 &&
                       (int)curDepth.width == drawW &&
                       (int)curDepth.height == drawH);
    BOOL stencilValid = (curStencil &&
                         curStencil.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 &&
                         (int)curStencil.width == drawW &&
                         (int)curStencil.height == drawH);
    if (!depthValid || !stencilValid) {
        id<MTLTexture> dsTex = [self depthStencilTextureForDevice:dev width:(NSUInteger)drawW height:(NSUInteger)drawH];
        if (!dsTex) {
            [self.renderLock unlock];
            return NO;
        }
        rpd.depthAttachment.texture = dsTex;
        rpd.depthAttachment.loadAction = MTLLoadActionClear;
        rpd.depthAttachment.storeAction = MTLStoreActionDontCare;
        rpd.depthAttachment.clearDepth = 1.0;
        rpd.stencilAttachment.texture = dsTex;
        rpd.stencilAttachment.loadAction = MTLLoadActionClear;
        rpd.stencilAttachment.storeAction = MTLStoreActionDontCare;
    }

    BOOL pixelFormatChanged = (self.lastConfiguredPixelFormat != MTLPixelFormatInvalid &&
                               fmt != self.lastConfiguredPixelFormat);
    if (pixelFormatChanged) {
        // S3dapi's SetTextureMixParam skips iOSMetal3D startWithParam:...colorPixelFormat: once _iOSMetal3D != nil!
        // Rebuild MS3DApi cleanly when switching drawable pixel formats (e.g. BGRA8Unorm <-> RGBA16Float).
        // CRITICAL CRASH-C3 FIX: Never call shutDown synchronously while eyeTrackQueue / VIDetectEyes may be active!
        // Retire oldApi asynchronously on serial eyeTrackQueue after draining camera & in-flight GPU work.
        L3DDiagLog(@"PixelFormat changed %lu -> %lu; rebuilding MS3DApi instance safely",
                   (unsigned long)self.lastConfiguredPixelFormat, (unsigned long)fmt);
        id<L3DMS3DApiProtocol> oldApi = self.api;
        self.api = nil;
        self.isS3DReady = NO;
        self.mixParamsValid = NO;
        self.lastConfiguredPixelFormat = MTLPixelFormatInvalid;
        _revCalibParamPtr = NULL;
        _appliedReverseCalib = NO;
        [self.renderLock unlock];
        if (oldApi) {
            dispatch_async(self.eyeTrackQueue, ^{
                if (self->_eyeTrackingApi == oldApi) {
                    self->_eyeTrackingRunning = NO;
                    self->_eyeTrackingApi = nil;
                }
                @try {
                    if ([oldApi respondsToSelector:@selector(closeDetectEyes)]) [oldApi closeDetectEyes];
                    usleep(150000); // Allow VIDetectEyes async stopRunning & in-flight Metal CB to drain
                    if ([oldApi respondsToSelector:@selector(shutDown)]) [oldApi shutDown];
                } @catch (NSException *ex) {
                    L3DDiagLog(@"Safe oldApi retire exception: %@", ex.reason);
                }
            });
        }
        if (![self ensureInitializedWithDevice:dev]) {
            return NO;
        }
        if (forCalibMode) {
            [self.renderLock lock];
        } else if (![self.renderLock tryLock]) {
            return NO;
        }
        if (!self.api || (!forCalibMode && !self.isActive)) {
            [self.renderLock unlock];
            return NO;
        }
    }

    // For native Full-SBS (32:9, aspect >= 2.6) captured directly from video source, map 标准(1)->3D全宽(2)
    // so S3dapi preserves true single-eye aspect ratio without 2x horizontal squeeze.
    if (!forCalibMode && !depthSBSTex && sourceFmt == L3DSourceFormatLR &&
        scaleType == L3DScaleModeStandard && inputTexture.height > 0) {
        double srcAspect = (double)inputTexture.width / (double)inputTexture.height;
        if (srcAspect >= 2.6) {
            mixScaleType = L3DScaleModeFullWidth;
        }
    }

    // Keep mixScaleType = L3DScaleModeFullWidth (2) when 2x zoom is active so S3dapi preserves
    // each cropped eye's exact aspect ratio (cropW / cropH) 1:1 with zero horizontal stretching!
    BOOL wantFullWidth2x = (!forCalibMode && scaleType == L3DScaleModeFullWidth && self.fullWidthZoom2x);

    BOOL mixDirty = _atomicMixDirty.exchange(false, std::memory_order_acq_rel);
    BOOL orientationChanged = (self.lastOrientation >= 0 && orientation != self.lastOrientation);
    BOOL needsReconfig = (mixDirty ||
                          !self.mixParamsValid ||
                          drawW != self.lastDrawW ||
                          drawH != self.lastDrawH ||
                          mixScaleType != self.lastScaleType ||
                          orientation != self.lastOrientation ||
                          inType != self.lastInType ||
                          fmt != self.lastPixelFormat);

    if (needsReconfig) {
        [self.api setDrawable:nil renderPassDescriptor:nil];

        int mixRet = [self.api SetTextureMixParam:1
                                     texturewidth:drawW
                                    textureHeight:drawH
                                   outTextureType:0
                                      displaywidth:screenW
                                     displayHeight:screenH
                                     outscaleType:mixScaleType
                                      orientation:orientation
                                 colorPixelFormat:fmt];
        L3DDiagLog(@"SetTextureMixParam ret=%d backend=%@ in=%dx%d drw=%dx%d scr=%dx%d view=(%d,%d,%dx%d) fmt=%lu ori=%d sc=%d inType=%d swap=%d boost=%.2f",
                   mixRet, backendName, inW, inH,
                   drawW, drawH, screenW, screenH,
                   viewX, viewY, viewW, viewH, (unsigned long)fmt, orientation, mixScaleType, inType, (int)self.swapEyes, boost);
        self.lastDrawW = drawW;
        self.lastDrawH = drawH;
        self.lastScaleType = mixScaleType;
        self.lastOrientation = orientation;
        self.lastInType = inType;
        self.lastPixelFormat = fmt;
        self.lastConfiguredPixelFormat = fmt;
        self.mixParamsValid = YES;

        // CRITICAL PORTRAIT/LANDSCAPE FIX (verified from S3dapi iOSMetalDraw::draw @ 0xcafbc..0xcaff8):
        // iOSMetalDraw caches (0, 0, 2532, 1170) in Landscape, and on Portrait compares
        // (viewY, viewX, subH, subW) == (0, 0, 2532, 1170) which FALSELY MATCHES and skips
        // rebuilding the vertex buffer, leaving lenticular UVs rotated 90 degrees!
        // Bust the cache on the single transition frame by perturbing viewW by 2px so the vertex
        // buffer is guaranteed to rebuild for the new orientation, then restores exact viewW next frame.
        if (orientationChanged) {
            self.pendingOrientationCacheBust = YES;
        }
    }

    int renderViewW = viewW;
    if (self.pendingOrientationCacheBust) {
        self.pendingOrientationCacheBust = NO;
        renderViewW = MAX(2, viewW - 2);
    }

    id<MTLTexture> texToRender = inputTexture;
    if (depthSBSTex) {
        // Depth Anything V2 DIBR shader already applied swapEyes + brightnessBoost + sRGB fix
        texToRender = depthSBSTex;
    } else if (!forCalibMode) {
        texToRender = [self swapEyesTextureIfNeeded:inputTexture device:dev sourceFmt:sourceFmt];
        texToRender = [self preprocessTextureForBrightnessAndSRGB:texToRender device:dev boost:boost];
    }

    float desiredApiScale = 1.0f;
    if (wantFullWidth2x) {
        if (inType == (int)L3DSourceFormatLR || inType == (int)L3DSourceFormatTB) {
            texToRender = [self zoomTextureIfNeeded:texToRender
                                             device:dev
                                             inType:inType
                                              viewW:renderViewW
                                              viewH:viewH];
        } else {
            desiredApiScale = 2.0f;
        }
    }
    if (fabsf(desiredApiScale - self.lastAppliedScaleFactor) > 0.01f || needsReconfig) {
        if ([self.api respondsToSelector:@selector(setScaleFactor:scaleCenterX:scaleCenterY:)]) {
            [self.api setScaleFactor:desiredApiScale scaleCenterX:0.5f scaleCenterY:0.5f];
        }
        self.lastAppliedScaleFactor = desiredApiScale;
    }

    id<MTLTexture> screenshotTex = texToRender;
    BOOL reverseCalibActive = (!forCalibMode && isLandscape && L3DIsReverseLandscape());
    [self syncReverseLandscapeCalibration:reverseCalibActive screenW:screenW screenH:screenH];

    int res = -1;
    @try {
        [self.api setDrawable:drawable renderPassDescriptor:rpd];
        res = [self.api RenderByTextureId:texToRender
                              inTextureType:inType
                                      viewX:viewX
                                      viewY:viewY
                                      viewW:renderViewW
                                      viewH:viewH];
        [self.api setDrawable:nil renderPassDescriptor:nil];
    } @catch (NSException *ex) {
        L3DDiagLog(@"RenderByTextureId exception: %@ (%@)", ex.name, ex.reason);
        res = -1;
    }

    if (res >= 0) {
        self.lastRenderedTexture = screenshotTex;
        if (!forCalibMode) {
            [self noteSynthesizableSurfaceActivity];
        }
        self.renderedFrameCount += 1;
        self.fpsFrameCount += 1;
        CFTimeInterval now = CACurrentMediaTime();
        if (self.fpsLastTime == 0.0) {
            self.fpsLastTime = now;
        } else if (now - self.fpsLastTime >= 0.5) {
            self.renderFPS = (float)(self.fpsFrameCount / (now - self.fpsLastTime));
            self.fpsFrameCount = 0;
            self.fpsLastTime = now;
        }
        if (self.renderedFrameCount == 1 || self.renderedFrameCount == 60) {
            L3DDiagLog(@"RenderByTextureId OK count=%lu backend=%@ in=%dx%d ori=%d inType=%d swap=%d res=%d",
                       (unsigned long)self.renderedFrameCount, backendName, inW, inH, orientation, inType, (int)self.swapEyes, res);
        }
        if (backendName.length && !forCalibMode) {
            self.lastRenderBackend = backendName;
        }
    }
    [self.renderLock unlock];
    return (res >= 0);
}

// MARK: - Lock-Free Property Setters (NEVER block main thread!)

- (BOOL)tryEnable3DSynthesis {
    if (self.displayFormat == L3DDisplayFormat3D) return YES;
    if (self.autoStopWhenNoSurface && !self.hasSynthesizableSurface) {
        L3DDiagLog(@"Blocked enabling 3D synthesis (autoStopWhenNoSurface=YES): no synthesizable surface detected");
        return NO;
    }
    self.displayFormat = L3DDisplayFormat3D;
    return (self.displayFormat == L3DDisplayFormat3D);
}

- (void)setDisplayFormat:(L3DDisplayFormat)displayFormat {
    if (displayFormat == L3DDisplayFormat3D && self.autoStopWhenNoSurface && !self.hasSynthesizableSurface) {
        L3DDiagLog(@"Refused setDisplayFormat:3D because autoStopWhenNoSurface=YES and no surface active");
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
        });
        return;
    }
    if (_displayFormat == displayFormat) return;
    _displayFormat = displayFormat;
    _atomicMixDirty.store(true, std::memory_order_release);
    if (displayFormat == L3DDisplayFormat3D) {
        _activeStartTime.store(CACurrentMediaTime(), std::memory_order_release);
        [[L3DDepthEngine shared] resetTemporalHistory];
        dispatch_async(self.eyeTrackQueue, ^{
            id<MTLDevice> dev = self.device ?: MTLCreateSystemDefaultDevice();
            if (self.activeSessionFilmBrand == L3DFilmBrandShenAI) {
                [self.renderLock lock];
                [self ensurePtCoreInitializedLocked];
                [self.renderLock unlock];
            } else {
                [self ensureInitializedWithDevice:dev];
            }
            if (self.sourceFormat == L3DSourceFormat2D && dev) {
                [[L3DDepthEngine shared] prepareWithDevice:dev];
            }
            [self updateEyeTrackingState];
        });
    } else {
        [self updateEyeTrackingState];
    }
    [self refreshSurfaceWatchTimer];
    L3DApplyEffectiveIdleTimerDisabled(displayFormat == L3DDisplayFormat3D);
    [self syncAutoScreenBrightness];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (BOOL)filmBrandRestartPending {
    return (self.filmBrand != self.activeSessionFilmBrand);
}

- (BOOL)selectFilmBrand:(L3DFilmBrand)brand needsRestart:(BOOL * _Nullable)outNeedsRestart {
    BOOL changed = (_filmBrand != brand);
    BOOL firstConfirm = !_filmBrandConfirmed;
    _filmBrand = brand;
    _filmBrandConfirmed = YES;

    // S3dapi.framework and ptcore.framework/FaceMeshIOSLib.framework share colliding
    // TFLite/Eigen/OpenCV symbols and cannot safely hot-switch inside the same process.
    BOOL sdkAlreadyLoaded = (self.isS3DReady || self.api != nil ||
                             self.isPtCoreReady || _ptRenderer != NULL);
    BOOL needsRestart = NO;
    if (!sdkAlreadyLoaded) {
        _activeSessionFilmBrand = brand;
    } else if (brand != _activeSessionFilmBrand) {
        needsRestart = YES;
        if (self.displayFormat != L3DDisplayFormat2D) {
            self.displayFormat = L3DDisplayFormat2D;
        }
    }

    if (outNeedsRestart) {
        *outNeedsRestart = needsRestart;
    }
    _atomicMixDirty.store(true, std::memory_order_release);
    [self saveSharedPreferences];
    if (!needsRestart) {
        [self updateEyeTrackingState];
    }
    if (changed || firstConfirm) {
        L3DDiagLog(@"FilmBrand selected -> %ld (%@), activeSession=%ld, confirmed=1, needsRestart=%d",
                   (long)brand, [L3DEngine nameForFilmBrand:brand],
                   (long)_activeSessionFilmBrand, (int)needsRestart);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
    return YES;
}

- (void)setFilmBrand:(L3DFilmBrand)filmBrand {
    [self selectFilmBrand:filmBrand needsRestart:NULL];
}

- (void)setSourceFormat:(L3DSourceFormat)sourceFormat {
    _sourceFormat = sourceFormat;
    _atomicMixDirty.store(true, std::memory_order_release);
    if (sourceFormat == L3DSourceFormat2D) {
        [[L3DDepthEngine shared] resetTemporalHistory];
        id<MTLDevice> dev = self.device ?: MTLCreateSystemDefaultDevice();
        if (dev) {
            [[L3DDepthEngine shared] prepareWithDevice:dev];
        }
    }
    if ([self isPanoramaFormat]) {
        [self operatePanoramaRatioX:0.0f ratioY:0.0f fov:80.0f];
    }
    [self saveSharedPreferences];
    L3DDiagLog(@"SourceFormat switched -> %ld (%@)", (long)sourceFormat, [L3DEngine nameForSourceFormat:sourceFormat]);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)setScaleMode:(L3DScaleMode)scaleMode {
    _scaleMode = scaleMode;
    _atomicMixDirty.store(true, std::memory_order_release);
    [self saveSharedPreferences];
    L3DDiagLog(@"ScaleMode -> %ld", (long)scaleMode);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)setFullWidthZoom2x:(BOOL)fullWidthZoom2x {
    if (_fullWidthZoom2x == fullWidthZoom2x) return;
    _fullWidthZoom2x = fullWidthZoom2x;
    _atomicMixDirty.store(true, std::memory_order_release);
    [self saveSharedPreferences];
    L3DDiagLog(@"FullWidthZoom2x -> %d", (int)fullWidthZoom2x);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)setSwapEyes:(BOOL)swapEyes {
    _swapEyes = swapEyes;
    [self saveSharedPreferences];
    L3DDiagLog(@"SwapEyes -> %d", (int)swapEyes);
}

- (void)setAutoStopWhenNoSurface:(BOOL)autoStopWhenNoSurface {
    _autoStopWhenNoSurface = autoStopWhenNoSurface;
    [self saveSharedPreferences];
}

- (void)setAiDepthStrength:(float)aiDepthStrength {
    [self setAiDepthStrength:aiDepthStrength persist:YES];
}


- (void)setAiDepthStrength:(float)aiDepthStrength persist:(BOOL)persist {
    float clamped = MAX(0.5f, MIN(10.0f, aiDepthStrength));
    _aiDepthStrength = clamped;
    _atomicAiDepthStrength.store(clamped, std::memory_order_relaxed);
    if (persist) {
        [self saveSharedPreferences];
        L3DDiagLog(@"AiDepthStrength -> %.1f", clamped);
    }
}

- (void)setBrightnessBoost:(float)brightnessBoost {
    [self setBrightnessBoost:brightnessBoost persist:YES];
}

- (void)setBrightnessBoost:(float)brightnessBoost persist:(BOOL)persist {
    float clamped = MAX(1.0f, MIN(1.25f, brightnessBoost));
    _brightnessBoost = clamped;
    _atomicBrightnessBoost.store(clamped, std::memory_order_relaxed);
    if (persist) {
        [self saveSharedPreferences];
        L3DDiagLog(@"BrightnessBoost -> %.2f", clamped);
    }
}

- (void)setAutoBrightnessEnabled:(BOOL)autoBrightnessEnabled {
    if (_autoBrightnessEnabled == autoBrightnessEnabled) return;
    _autoBrightnessEnabled = autoBrightnessEnabled;
    [self saveSharedPreferences];
    [self syncAutoScreenBrightness];
    L3DDiagLog(@"AutoBrightnessEnabled -> %d", (int)autoBrightnessEnabled);
}

- (void)setEyeTrackingEnabled:(BOOL)eyeTrackingEnabled {
    _eyeTrackingEnabled = eyeTrackingEnabled;
    [self updateEyeTrackingState];
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:self];
    });
}

- (void)setShowEyeDistance:(BOOL)showEyeDistance {
    _showEyeDistance = showEyeDistance;
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:self];
    });
}

- (void)setShowEyeDistanceAlert:(BOOL)showEyeDistanceAlert {
    _showEyeDistanceAlert = showEyeDistanceAlert;
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:self];
    });
}

- (void)setPlusModeEnabled:(BOOL)plusModeEnabled {
    if (_plusModeEnabled == plusModeEnabled) return;
    _plusModeEnabled = plusModeEnabled;
    [self saveSharedPreferences];
    [self syncAutoScreenBrightness];
    dispatch_async(self.eyeTrackQueue, ^{
        [self.renderLock lock];
        id<L3DMS3DApiProtocol> api = self.api;
        if (api && [api respondsToSelector:@selector(setPlusMode:)]) {
            [api setPlusMode:plusModeEnabled];
        }
        [self.renderLock unlock];
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)setIsCalibrating:(BOOL)isCalibrating {
    if (_isCalibrating == isCalibrating) return;
    _isCalibrating = isCalibrating;
    _atomicMixDirty.store(true, std::memory_order_release);
    if (!isCalibrating) {
        [self beginManualAdjustStep:0];
    }
    [self updateEyeTrackingState];
    [self refreshSurfaceWatchTimer];
    L3DApplyEffectiveIdleTimerDisabled(self.isActive);
    [self syncAutoScreenBrightness];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)updateEyeTrackingState {
    BOOL shouldRun = (self.activeSessionFilmBrand == L3DFilmBrand3DFan &&
                      self.eyeTrackingEnabled &&
                      self.displayFormat == L3DDisplayFormat3D &&
                      !self.isCalibrating);
    dispatch_async(self.eyeTrackQueue, ^{
        if (shouldRun) {
            // CRITICAL CRASH-C2 FIX: Never call AVCaptureDevice camera APIs if host Info.plist lacks NSCameraUsageDescription (TCC SIGABRT!)
            NSString *camDesc = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSCameraUsageDescription"];
            if (![camDesc isKindOfClass:[NSString class]] || camDesc.length == 0) {
                if (!self->_loggedMissingCameraUsageDesc) {
                    self->_loggedMissingCameraUsageDesc = YES;
                    L3DDiagLog(@"Host bundle lacks NSCameraUsageDescription; skipping eye tracking to avoid iOS TCC crash");
                }
                self.eyeTrackStatus = 0;
                return;
            }
            AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
            if (auth == AVAuthorizationStatusNotDetermined) {
                [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
                    if (granted) [self updateEyeTrackingState];
                }];
                return;
            }
            if (auth != AVAuthorizationStatusAuthorized) {
                L3DDiagLog(@"EyeTracking skipped: camera auth=%ld", (long)auth);
                return;
            }
        }

        // Run AVCaptureSession start/stop OFF main thread and without holding renderLock during camera startup!
        id<L3DMS3DApiProtocol> api = self.api;
        if (!api) {
            self->_eyeTrackingRunning = NO;
            self->_eyeTrackingApi = nil;
            return;
        }
        if (shouldRun) {
            if (self->_eyeTrackingRunning && self->_eyeTrackingApi == api) {
                return; // Already running on this MS3DApi instance; avoid double openDetectEyes!
            }
            if ([api respondsToSelector:@selector(openDetectEyes)]) {
                gVIDetectEyesFrameCount.store(0, std::memory_order_relaxed);
                gVIDetectEyesOverrodeOrientation.store(false, std::memory_order_release);
                if (L3DOpenDetectEyesSafely(api)) {
                    self->_eyeTrackingRunning = YES;
                    self->_eyeTrackingApi = api;
                    self->_loggedEyeFirstLock = NO;
                    L3DDiagLog(@"EyeTracking -> OPENED (api=%p)", (__bridge void *)api);
                }
            }
        } else {
            if (self->_eyeTrackingRunning && self->_eyeTrackingApi == api) {
                if ([api respondsToSelector:@selector(closeDetectEyes)]) {
                    @try {
                        try {
                            [api closeDetectEyes];
                        } catch (...) {
                            L3DDiagLog(@"closeDetectEyes C++ exception");
                        }
                    } @catch (NSException *ex) {
                        L3DDiagLog(@"closeDetectEyes NSException: %@ (%@)", ex.name, ex.reason);
                    }
                }
                self->_eyeTrackingRunning = NO;
                self->_eyeTrackingApi = nil;
                L3DDiagLog(@"EyeTracking -> CLOSED");
            }
            self.eyeTrackStatus = 0;
        }
    });
}

// MARK: - VR Panorama, Screenshot, Optical Report

- (void)operatePanoramaRatioX:(float)rx ratioY:(float)ry fov:(float)fov {
    dispatch_async(self.eyeTrackQueue, ^{
        [self.renderLock lock];
        id<L3DMS3DApiProtocol> api = self.api;
        if (api && [api respondsToSelector:@selector(swipeGesture:ratioY:fov:)]) {
            [api swipeGesture:rx ratioY:ry fov:fov];
        }
        [self.renderLock unlock];
    });
}

- (nullable UIImage *)capture3DScreenshot {
    id<MTLTexture> srcTex = nil;
    id<MTLDevice> dev = nil;
    id<MTLCommandQueue> queue = nil;
    [self.renderLock lock];
    srcTex = self.lastRenderedTexture;
    dev = self.device;
    queue = self.swapBlitQueue;
    [self.renderLock unlock];

    if (srcTex && dev && queue &&
        (srcTex.pixelFormat == MTLPixelFormatBGRA8Unorm ||
         srcTex.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB ||
         srcTex.pixelFormat == MTLPixelFormatRGBA8Unorm ||
         srcTex.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB)) {
        NSUInteger w = srcTex.width;
        NSUInteger h = srcTex.height;
        if (w >= 2 && h >= 2) {
            id<MTLTexture> readableTex = srcTex;
            if (srcTex.storageMode == MTLStorageModePrivate) {
                MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:srcTex.pixelFormat
                                                                                                width:w
                                                                                               height:h
                                                                                            mipmapped:NO];
                desc.usage = MTLTextureUsageShaderRead;
                desc.storageMode = MTLStorageModeShared;
                id<MTLTexture> staging = [dev newTextureWithDescriptor:desc];
                if (!staging) return nil;
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                if (!cb || !blit) return nil;
                [blit copyFromTexture:srcTex
                          sourceSlice:0
                          sourceLevel:0
                         sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(w, h, 1)
                            toTexture:staging
                     destinationSlice:0
                     destinationLevel:0
                    destinationOrigin:MTLOriginMake(0, 0, 0)];
                [blit endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                readableTex = staging;
            }

            size_t bpr = w * 4;
            NSMutableData *buf = [NSMutableData dataWithLength:bpr * h];
            if (!buf) return nil;
            [readableTex getBytes:buf.mutableBytes bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];

            BOOL isBGRA = (srcTex.pixelFormat == MTLPixelFormatBGRA8Unorm ||
                           srcTex.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB);
            CGBitmapInfo bitmapInfo = isBGRA
                ? (kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst)
                : (kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast);
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)buf);
            CGImageRef cgImg = CGImageCreate(w, h, 8, 32, bpr, cs, bitmapInfo, provider, NULL, false, kCGRenderingIntentDefault);
            UIImage *result = cgImg ? [UIImage imageWithCGImage:cgImg] : nil;
            if (cgImg) CGImageRelease(cgImg);
            if (provider) CGDataProviderRelease(provider);
            if (cs) CGColorSpaceRelease(cs);
            return result;
        }
    }
    return nil;
}

- (NSString *)opticalParamsReport {
    // 100% pure Foundation/JSON report: NEVER calls S3dapi/S3DUtil getters or acquires renderLock,
    // eliminating every possible crash or main-thread stall when viewing optical parameters.
    NSMutableString *s = [NSMutableString string];
    @try {
        struct utsname sysInfo;
        NSString *hwModel = (uname(&sysInfo) == 0)
            ? [NSString stringWithCString:sysInfo.machine encoding:NSUTF8StringEncoding]
            : @"?";
        [s appendFormat:@"版本: %@ | 宿主: %@\n", L3D_MODULE_VERSION, [NSBundle mainBundle].bundleIdentifier ?: @"?"];
        [s appendFormat:@"当前膜品牌: %@ | 硬件: %@\n", [L3DEngine nameForFilmBrand:self.filmBrand], hwModel ?: @"?"];

        if (self.filmBrand == L3DFilmBrandShenAI) {
            BOOL ptLoaded = (L3DGetPtCoreObjCClass() != nil);
            NSDictionary *pt = [self readShenAIParamsDict];
            [s appendFormat:@"SDK: ptcore.framework (%@)\n", ptLoaded ? @"已加载" : @"待开启3D加载"];
            [s appendFormat:@"校准: %@ | 画面源=%@ (%dx%d %.0ffps)\n",
             (pt != nil) ? @"已同步" : @"未同步",
             self.lastRenderBackend ?: @"Idle", self.lastInputWidth, self.lastInputHeight, self.renderFPS];
            if (pt) {
                [s appendString:@"\n--- 深AI幻境 光学参数 (ptcore) ---\n"];
                for (NSString *k in @[@"cot", @"pitch", @"xoff", @"xoffAdd", @"pitchAdd", @"decross", @"idxPower", @"t0", @"toff", @"f", @"zmin", @"zmax", @"rgbOrder", @"rgbHor", @"oledoff", @"rotationCalib"]) {
                    if (pt[k] != nil) {
                        [s appendFormat:@"%@: %@\n", k, pt[k]];
                    }
                }
            } else {
                [s appendString:@"\n尚未同步深AI幻境校准参数。请先在 深AI幻境 App 内完成校准，然后点击「官方同步」或「粘贴参数」。\n"];
            }
            return s;
        }

        NSString *cfgDir = L3DGetSharedConfigDir();
        NSDictionary *showData = nil;
        NSDictionary *paraData = nil;
        NSData *sd = [NSData dataWithContentsOfFile:[cfgDir stringByAppendingPathComponent:@"showpara.json"]];
        if (sd) {
            id obj = [NSJSONSerialization JSONObjectWithData:sd options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"Data"] isKindOfClass:[NSDictionary class]]) {
                showData = obj[@"Data"];
            }
        }
        NSData *pd = [NSData dataWithContentsOfFile:[cfgDir stringByAppendingPathComponent:@"para.json"]];
        if (pd) {
            id obj = [NSJSONSerialization JSONObjectWithData:pd options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"Data"] isKindOfClass:[NSDictionary class]]) {
                paraData = obj[@"Data"];
            }
        }

        NSString *mpName = [paraData[@"mpName"] isKindOfClass:[NSString class]] ? paraData[@"mpName"] : hwModel;
        NSString *sdkVer = [showData[@"SDKVer"] isKindOfClass:[NSString class]] ? showData[@"SDKVer"] : @"?";
        NSString *eyeStr = !self.eyeTrackingEnabled ? @"关"
            : (self.eyeTrackStatus > 0 ? [NSString stringWithFormat:@"已锁定 %dmm", self.eyeTrackStatus] : @"搜索中");
        [s appendFormat:@"机型: %@ | 参数版本: %@\n", mpName ?: @"?", sdkVer ?: @"?"];
        [s appendFormat:@"校准: %@ | InitRet=%d | 眼追: %@\n",
         self.isCalibrated ? @"已校准" : @"未校准", self.initReturnCode, eyeStr];
        [s appendFormat:@"画面源: %@ (%dx%d %.0ffps)\n",
         self.lastRenderBackend ?: @"Idle", self.lastInputWidth, self.lastInputHeight, self.renderFPS];
        [s appendFormat:@"UUID: %@\n", [self readUUIDFromLocalConfig] ?: @"(未绑定)"];

        if (showData) {
            [s appendString:@"\n--- 光栅校准参数 (showpara) ---\n"];
            for (NSString *k in @[@"BaseLcdCover", @"LcdCot", @"ShowD", @"ShowUserMove", @"CalibrationDistance", @"modxy0", @"PortraitFixMove"]) {
                if (showData[k] != nil) {
                    [s appendFormat:@"%@: %@\n", k, showData[k]];
                }
            }
        }
        if (paraData) {
            [s appendString:@"\n--- 屏幕与相机参数 (para) ---\n"];
            for (NSString *k in @[@"LcdWp", @"LensW", @"LensR", @"CameraX", @"CameraY", @"FovVGA", @"HDistMvFix"]) {
                if (paraData[k] != nil) {
                    [s appendFormat:@"%@: %@\n", k, paraData[k]];
                }
            }
        }
        if (!showData && !paraData) {
            [s appendString:@"\n尚未检测到 3D饭 光学参数文件，请先点击「官方同步」或完成校准。\n"];
        }
    } @catch (NSException *ex) {
        [s appendFormat:@"\n读取异常: %@", ex.reason ?: ex.name];
    }
    return s;
}

// MARK: - Official Manual & Auto Calibration Proxies

- (void)beginManualAdjustStep:(int)step {
    [self ensureInitializedWithDevice:MTLCreateSystemDefaultDevice()];
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(handAdjust:)]) {
        [self.api handAdjust:step];
    }
    self.mixParamsValid = NO;
    _atomicMixDirty.store(true, std::memory_order_release);
    [self.renderLock unlock];
}

- (nullable id<MTLTexture>)createHandAdjustTextureWithPath:(NSString *)imagePath device:(id<MTLDevice>)device {
    if (!imagePath.length) return nil;
    if (!device) device = MTLCreateSystemDefaultDevice();
    [self ensureInitializedWithDevice:device];
    [self.renderLock lock];
    id<MTLTexture> tex = nil;
    if (self.api && [self.api respondsToSelector:@selector(setHandADImagePath:mtkDevice:)]) {
        tex = [self.api setHandADImagePath:imagePath mtkDevice:device];
    }
    self.mixParamsValid = NO;
    _atomicMixDirty.store(true, std::memory_order_release);
    [self.renderLock unlock];
    return tex;
}

- (double)userRotate {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserRotate)]) ? [self.api getUserRotate] : 0.0;
    [self.renderLock unlock];
    return v;
}

- (double)userRotateStep {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserRotateStep)]) ? [self.api getUserRotateStep] : 0.01;
    [self.renderLock unlock];
    return (v > 0.0) ? v : 0.01;
}

- (void)setUserRotate:(double)val {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setUserRotate:)]) [self.api setUserRotate:val];
    [self.renderLock unlock];
}

- (double)handADCotFix {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getHandADCotFix)]) ? [self.api getHandADCotFix] : 0.0;
    [self.renderLock unlock];
    return v;
}

- (void)setHandADCotFix:(double)val {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setHandADCotFix:)]) [self.api setHandADCotFix:val];
    [self.renderLock unlock];
}

- (double)userMove {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserMove)]) ? [self.api getUserMove] : 0.0;
    [self.renderLock unlock];
    return v;
}

- (void)setUserMove:(double)val {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setUserMove:)]) [self.api setUserMove:val];
    [self.renderLock unlock];
}

- (void)saveCalibration {
    [self.renderLock lock];
    if (self.api) {
        // NOTE: Do NOT call handADSave here — SetHandADSaveandCotFix() adds +0.10 (~36 deg) phase shift!
        if ([self.api respondsToSelector:@selector(setSave)]) [self.api setSave];
        if ([self.api respondsToSelector:@selector(handAdjust:)]) [self.api handAdjust:0];
    }
    self.mixParamsValid = NO;
    _atomicMixDirty.store(true, std::memory_order_release);
    [self.renderLock unlock];
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)resetCalibration {
    if (self.filmBrand == L3DFilmBrandShenAI) {
        [self resetShenAIFineTune];
        return;
    }
    [self.renderLock lock];
    if (self.api) {
        if ([self.api respondsToSelector:@selector(setReset)]) [self.api setReset];
        if ([self.api respondsToSelector:@selector(setSave)]) [self.api setSave];
    }
    self.mixParamsValid = NO;
    _atomicMixDirty.store(true, std::memory_order_release);
    [self.renderLock unlock];
    [self reloadAfterCalibrationSync];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (int)autoAdjustInitWithView:(UIView *)containerView {
    [self ensureInitializedWithDevice:MTLCreateSystemDefaultDevice()];
    [self.renderLock lock];
    int ret = -1;
    if (self.api && [self.api respondsToSelector:@selector(AutoAdjustInit:)]) {
        L3DSetSpoofBundleIDOnCurrentThread(YES);
        ret = [self.api AutoAdjustInit:containerView];
        L3DSetSpoofBundleIDOnCurrentThread(NO);
        if (ret >= 0) {
            CGRect nb = [UIScreen mainScreen].nativeBounds;
            int maxSide = (int)round(MAX(nb.size.width, nb.size.height));
            int minSide = (int)round(MIN(nb.size.width, nb.size.height));
            if ([self.api respondsToSelector:@selector(SetTextureMixParam:texturewidth:textureHeight:outTextureType:displaywidth:displayHeight:outscaleType:orientation:colorPixelFormat:)]) {
                [self.api SetTextureMixParam:1
                                texturewidth:maxSide
                               textureHeight:minSide
                              outTextureType:0
                                displaywidth:maxSide
                               displayHeight:minSide
                                outscaleType:1
                                 orientation:0
                            colorPixelFormat:MTLPixelFormatBGRA8Unorm];
            } else if ([self.api respondsToSelector:@selector(SetTextureMixParam:texturewidth:textureHeight:outTextureType:displaywidth:displayHeight:outscaleType:orientation:)]) {
                [self.api SetTextureMixParam:1
                                texturewidth:maxSide
                               textureHeight:minSide
                              outTextureType:0
                                displaywidth:maxSide
                               displayHeight:minSide
                                outscaleType:1
                                 orientation:0];
            }
        }
    }
    [self.renderLock unlock];
    return ret;
}

- (int)autoAdjustProcessImage:(UIImage *)cameraImage {
    if (!cameraImage) return 0;
    [self.renderLock lock];
    int ret = 0;
    if (self.api && [self.api respondsToSelector:@selector(AutoAdjustProcess:)]) {
        try {
            ret = [self.api AutoAdjustProcess:cameraImage];
        } catch (const std::exception &ex) {
            L3DDiagLog(@"AutoAdjustProcess caught C++ exception: %s", ex.what());
            ret = 0;
        } catch (...) {
            L3DDiagLog(@"AutoAdjustProcess caught unknown C++ exception");
            ret = 0;
        }
    }
    [self.renderLock unlock];
    return ret;
}

// MARK: - 3DFan Parameter Sync

- (BOOL)apply3DFanParamsString:(NSString *)paramsStr {
    if (!paramsStr.length) return NO;
    if (!L3DLoadS3DApiAndInstallResourceHooks()) return NO;
    Class apiCls = L3DGetMS3DApiClass();
    if (!apiCls || ![apiCls respondsToSelector:@selector(flushParams:)]) return NO;

    L3DSetSpoofBundleIDOnCurrentThread(YES);
    int r = [(id)apiCls flushParams:paramsStr];
    L3DSetSpoofBundleIDOnCurrentThread(NO);
    L3DDiagLog(@"flushParams returned %d", r);
    if (r > 0) {
        [self reloadAfterCalibrationSync];
        return YES;
    }
    return NO;
}

- (nullable NSString *)exportCurrentParamsString {
    if (self.filmBrand == L3DFilmBrandShenAI) {
        return [self exportShenAIParamsString];
    }
    if (!L3DLoadS3DApiAndInstallResourceHooks()) return nil;
    Class apiCls = L3DGetMS3DApiClass();
    if (apiCls && [apiCls respondsToSelector:@selector(getParams)]) {
        L3DSetSpoofBundleIDOnCurrentThread(YES);
        NSString *p = [(id)apiCls getParams];
        L3DSetSpoofBundleIDOnCurrentThread(NO);
        if (p.length) return p;
    }
    return nil;
}

- (BOOL)trySyncFromCloudOrLocal {
    NSString *p = [self exportCurrentParamsString];
    if (p.length > 8) {
        return [self apply3DFanParamsString:p];
    }
    return self.isCalibrated;
}

@end
