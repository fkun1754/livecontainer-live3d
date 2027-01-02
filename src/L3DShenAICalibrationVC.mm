#import "L3DShenAICalibrationVC.h"
#import "L3DEngine.h"
#import "L3DMetalHook.h"
#import "L3DPathAndHooks.h"
#import "L3DPtCoreHook.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#import <atomic>
#import <cmath>
#import <cstring>
#import <dlfcn.h>
#import <exception>
#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <sys/sysctl.h>
#import <unistd.h>

// ============================================================================
// MARK: - 0. Dynamic PtCoreObjC Runtime Bridge (Zero Link-Time ptcore Dependency)
// ============================================================================

static void *L3DPtCreateRenderer(Class ptCls) {
    SEL sel = NSSelectorFromString(@"createRenderer");
    if (!ptCls || ![ptCls respondsToSelector:sel]) return NULL;
    L3DSetInLive3DPtCoreRender(YES);
    void *r = ((void *(*)(id, SEL))objc_msgSend)(ptCls, sel);
    L3DSetInLive3DPtCoreRender(NO);
    return r;
}

static int L3DPtInitRenderer(Class ptCls, void *renderer) {
    SEL sel = NSSelectorFromString(@"initRenderer:");
    if (!ptCls || !renderer || ![ptCls respondsToSelector:sel]) return -1;
    L3DSetInLive3DPtCoreRender(YES);
    int ret = ((int (*)(id, SEL, void *))objc_msgSend)(ptCls, sel, renderer);
    L3DSetInLive3DPtCoreRender(NO);
    return ret;
}

static void L3DPtCleanupRenderer(Class ptCls, void *renderer) {
    SEL sel = NSSelectorFromString(@"cleanupRenderer:");
    if (!ptCls || !renderer || ![ptCls respondsToSelector:sel]) return;
    L3DSetInLive3DPtCoreRender(YES);
    ((void (*)(id, SEL, void *))objc_msgSend)(ptCls, sel, renderer);
    L3DSetInLive3DPtCoreRender(NO);
}

static BOOL L3DPtSetParameters(Class ptCls, NSString *json) {
    SEL sel = NSSelectorFromString(@"setParameters:");
    if (!ptCls || !json.length || ![ptCls respondsToSelector:sel]) return NO;
    L3DSetInLive3DPtCoreRender(YES);
    BOOL ok = ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(ptCls, sel, json);
    L3DSetInLive3DPtCoreRender(NO);
    return ok;
}

static NSString * _Nullable L3DPtGetParameters(Class ptCls) {
    SEL sel = NSSelectorFromString(@"getParameters");
    if (!ptCls || ![ptCls respondsToSelector:sel]) return nil;
    L3DSetInLive3DPtCoreRender(YES);
    NSString *s = ((NSString *(*)(id, SEL))objc_msgSend)(ptCls, sel);
    L3DSetInLive3DPtCoreRender(NO);
    return [s isKindOfClass:[NSString class]] ? s : nil;
}

static void L3DPtCustom(Class ptCls, NSString *cmd) {
    SEL sel = NSSelectorFromString(@"custom:");
    if (!ptCls || !cmd.length || ![ptCls respondsToSelector:sel]) return;
    L3DSetInLive3DPtCoreRender(YES);
    ((void (*)(id, SEL, NSString *))objc_msgSend)(ptCls, sel, cmd);
    L3DSetInLive3DPtCoreRender(NO);
}

static void L3DPtSetForceMode(Class ptCls, int mode) {
    SEL sel = NSSelectorFromString(@"setForceMode:");
    if (!ptCls || ![ptCls respondsToSelector:sel]) return;
    L3DSetInLive3DPtCoreRender(YES);
    ((void (*)(id, SEL, int))objc_msgSend)(ptCls, sel, mode);
    L3DSetInLive3DPtCoreRender(NO);
}

static void L3DPtSetStereoFmt(Class ptCls, int fmt) {
    SEL sel = NSSelectorFromString(@"setStereoFmt:");
    if (!ptCls || ![ptCls respondsToSelector:sel]) return;
    L3DSetInLive3DPtCoreRender(YES);
    ((void (*)(id, SEL, int))objc_msgSend)(ptCls, sel, fmt);
    L3DSetInLive3DPtCoreRender(NO);
}

static void L3DPtSetRotation(Class ptCls, int rot) {
    SEL sel = NSSelectorFromString(@"setRotation:");
    if (!ptCls || ![ptCls respondsToSelector:sel]) return;
    L3DSetInLive3DPtCoreRender(YES);
    ((void (*)(id, SEL, int))objc_msgSend)(ptCls, sel, rot);
    L3DSetInLive3DPtCoreRender(NO);
}

static void L3DPtSetHeadpose(Class ptCls, float x, float y, float z) {
    SEL sel = NSSelectorFromString(@"setHeadposeX:y:z:");
    if (!ptCls || ![ptCls respondsToSelector:sel]) return;
    L3DSetInLive3DPtCoreRender(YES);
    ((void (*)(id, SEL, float, float, float))objc_msgSend)(ptCls, sel, x, y, z);
    L3DSetInLive3DPtCoreRender(NO);
}

static void L3DPtUpdateMediaTexture(Class ptCls, void *renderer, id<MTLTexture> _Nullable tex) {
    SEL sel = NSSelectorFromString(@"updateMediaTexture::");
    if (!ptCls || !renderer || ![ptCls respondsToSelector:sel]) return;
    L3DSetInLive3DPtCoreRender(YES);
    ((void (*)(id, SEL, void *, void *))objc_msgSend)(ptCls, sel, renderer, (__bridge void *)tex);
    L3DSetInLive3DPtCoreRender(NO);
}

static BOOL L3DPtDrawFrame(Class ptCls,
                           void *renderer,
                           float left,
                           float bottom,
                           float width,
                           float height,
                           float screenWidth,
                           float screenHeight,
                           MTLRenderPassDescriptor *rpd,
                           id<CAMetalDrawable> drawable) {
    SEL sel = NSSelectorFromString(@"drawFrame:withLeft:bottom:width:height:screenWidth:screenHeight:renderPassDescriptor:drawable:");
    if (!ptCls || !renderer || !rpd || !drawable || ![ptCls respondsToSelector:sel]) return NO;
    L3DSetInLive3DPtCoreRender(YES);
    BOOL ok = ((BOOL (*)(id, SEL, void *, float, float, float, float, float, float, void *, void *))objc_msgSend)(
        ptCls, sel, renderer, left, bottom, width, height, screenWidth, screenHeight,
        (__bridge void *)rpd, (__bridge void *)drawable);
    L3DSetInLive3DPtCoreRender(NO);
    return ok;
}

static void L3DPtMakeChessboard(Class ptCls, void *bytes, int width, int height, int channel) {
    SEL sel = NSSelectorFromString(@"makeChessboardWithBytes:width:height:channel:");
    if (!ptCls || !bytes || width <= 0 || height <= 0 || ![ptCls respondsToSelector:sel]) return;
    L3DSetInLive3DPtCoreRender(YES);
    ((void (*)(id, SEL, char *, int, int, int))objc_msgSend)(ptCls, sel, (char *)bytes, width, height, channel);
    L3DSetInLive3DPtCoreRender(NO);
}

static int L3DPtCalibCamera(Class ptCls, const void *jpeg, int length, float dx, float dy) {
    SEL sel = NSSelectorFromString(@"calibCameraWithJpeg:length:dx:dy:");
    if (!ptCls || !jpeg || length <= 0 || ![ptCls respondsToSelector:sel]) return -99;
    int ret = -99;
    L3DSetInLive3DPtCoreRender(YES);
    try {
        ret = ((int (*)(id, SEL, const char *, int, float, float))objc_msgSend)(
            ptCls, sel, (const char *)jpeg, length, dx, dy);
    } catch (const std::exception &ex) {
        L3DDiagLog(@"PtCore calibCamera C++ exception: %s", ex.what());
        ret = -98;
    } catch (...) {
        L3DDiagLog(@"PtCore calibCamera unknown C++ exception");
        ret = -98;
    }
    L3DSetInLive3DPtCoreRender(NO);
    return ret;
}

static void L3DPtCalibStereoIndex(Class ptCls, int index) {
    SEL sel = NSSelectorFromString(@"calibStereoIndex:");
    if (!ptCls || ![ptCls respondsToSelector:sel]) return;
    L3DSetInLive3DPtCoreRender(YES);
    try {
        ((void (*)(id, SEL, int))objc_msgSend)(ptCls, sel, index);
    } catch (...) {
        L3DDiagLog(@"PtCore calibStereoIndex(%d) threw C++ exception", index);
    }
    L3DSetInLive3DPtCoreRender(NO);
}

static NSData * _Nullable L3DPtCalibStereoPush(Class ptCls, const void *jpeg, int length, int index) {
    SEL sel = NSSelectorFromString(@"calibStereoPushWithJpeg:length:index:");
    if (!ptCls || !jpeg || length <= 0 || ![ptCls respondsToSelector:sel]) return nil;
    NSData *res = nil;
    L3DSetInLive3DPtCoreRender(YES);
    try {
        res = ((NSData *(*)(id, SEL, const char *, int, int))objc_msgSend)(
            ptCls, sel, (const char *)jpeg, length, index);
    } catch (const std::exception &ex) {
        L3DDiagLog(@"PtCore calibStereoPush(%d) C++ exception: %s", index, ex.what());
    } catch (...) {
        L3DDiagLog(@"PtCore calibStereoPush(%d) unknown C++ exception", index);
    }
    L3DSetInLive3DPtCoreRender(NO);
    return [res isKindOfClass:[NSData class]] ? res : nil;
}

static int L3DPtCalibStereo(Class ptCls) {
    SEL sel = NSSelectorFromString(@"calibStereo");
    if (!ptCls || ![ptCls respondsToSelector:sel]) return -99;
    int ret = -99;
    L3DSetInLive3DPtCoreRender(YES);
    try {
        ret = ((int (*)(id, SEL))objc_msgSend)(ptCls, sel);
    } catch (const std::exception &ex) {
        L3DDiagLog(@"PtCore calibStereo C++ exception: %s", ex.what());
        ret = -98;
    } catch (...) {
        L3DDiagLog(@"PtCore calibStereo unknown C++ exception");
        ret = -98;
    }
    L3DSetInLive3DPtCoreRender(NO);
    return ret;
}

static NSString * _Nullable L3DPtGetSdkLog(Class ptCls, BOOL clear) {
    SEL sel = NSSelectorFromString(@"getSdkLog:");
    if (!ptCls || ![ptCls respondsToSelector:sel]) return nil;
    L3DSetInLive3DPtCoreRender(YES);
    NSString *s = ((NSString *(*)(id, SEL, BOOL))objc_msgSend)(ptCls, sel, clear);
    L3DSetInLive3DPtCoreRender(NO);
    return [s isKindOfClass:[NSString class]] ? s : nil;
}

// ============================================================================
// MARK: - 1. Verified Device3DParameters Preset Table (com.zj.live3d v1.7.2)
// ============================================================================

struct L3DShenAIDevicePreset {
    const char *machine;
    const char *displayName;
    double cot;
    double f;
    double ctx;
    double cty;
    double ppi;
};

static const L3DShenAIDevicePreset kShenAIDevicePresets[] = {
    { "iPhone14,5", "iPhone 13",         1.71, 0.640, -68.0, -9.5, 460.0 },
    { "iPhone14,2", "iPhone 13 Pro",     1.71, 0.650, -67.5, -9.5, 460.0 },
    { "iPhone14,3", "iPhone 13 Pro Max", 1.71, 0.655, -74.5, -9.5, 458.0 },
    { "iPhone14,7", "iPhone 14",         1.71, 0.560, -67.5, -9.5, 460.0 },
    { "iPhone14,8", "iPhone 14 Plus",    1.83, 0.555, -74.5, -9.5, 458.0 },
    { "iPhone15,2", "iPhone 14 Pro",     1.71, 0.600, -65.5,  6.0, 460.0 },
    { "iPhone15,3", "iPhone 14 Pro Max", 1.71, 0.655, -72.0,  7.5, 460.0 },
    { "iPhone15,4", "iPhone 15",         1.71, 0.560, -65.5,  6.5, 460.0 },
    { "iPhone15,5", "iPhone 15 Plus",    1.71, 0.595, -72.0,  7.0, 460.0 },
    { "iPhone16,1", "iPhone 15 Pro",     1.71, 0.620, -65.5,  6.5, 460.0 },
    { "iPhone16,2", "iPhone 15 Pro Max", 1.70, 0.645, -72.0,  7.5, 460.0 },
    { "iPhone17,3", "iPhone 16",         1.71, 0.560, -65.5,  6.5, 460.0 },
    { "iPhone17,4", "iPhone 16 Plus",    1.71, 0.595, -72.0,  7.0, 460.0 },
    { "iPhone17,5", "iPhone 16e",        1.71, 0.525, -67.5, -9.5, 460.0 },
    { "iPhone17,1", "iPhone 16 Pro",     1.70, 0.640, -67.0,  8.0, 460.0 },
    { "iPhone17,2", "iPhone 16 Pro Max", 1.70, 0.652, -73.7,  7.5, 460.0 },
    { "iPhone18,3", "iPhone 17",         1.71, 0.525, -67.5, -9.5, 460.0 },
    { "iPhone18,1", "iPhone 17 Pro",     1.71, 0.640, -65.5,  6.5, 460.0 },
    { "iPhone18,2", "iPhone 17 Pro Max", 1.70, 0.600, -74.0,  7.0, 460.0 },
};

static NSString *L3DCurrentHardwareMachine(void) {
    size_t size = 0;
    sysctlbyname("hw.machine", NULL, &size, NULL, 0);
    if (size == 0 || size > 128) return @"iPhone";
    char buf[129] = {0};
    sysctlbyname("hw.machine", buf, &size, NULL, 0);
    return [NSString stringWithUTF8String:buf] ?: @"iPhone";
}

static L3DShenAIDevicePreset L3DLookupCurrentDevicePreset(void) {
    NSString *machine = L3DCurrentHardwareMachine();
    const char *m = machine.UTF8String;
    if (m) {
        size_t count = sizeof(kShenAIDevicePresets) / sizeof(kShenAIDevicePresets[0]);
        for (size_t i = 0; i < count; i++) {
            if (strcmp(kShenAIDevicePresets[i].machine, m) == 0) {
                return kShenAIDevicePresets[i];
            }
        }
    }
    L3DShenAIDevicePreset fallback = { "iPhone", "通用 iPhone", 1.71, 0.600, -73.7, 7.5, 460.0 };
    return fallback;
}

static int L3DCurrentPtRotationForVC(UIViewController *vc) {
    UIInterfaceOrientation ori = UIInterfaceOrientationPortrait;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *ws = vc.view.window.windowScene;
        if (!ws) {
            for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]] &&
                    ((UIWindowScene *)s).activationState == UISceneActivationStateForegroundActive) {
                    ws = (UIWindowScene *)s;
                    break;
                }
            }
        }
        if (ws && ws.interfaceOrientation != UIInterfaceOrientationUnknown) {
            ori = ws.interfaceOrientation;
        }
    }
    switch (ori) {
        case UIInterfaceOrientationLandscapeRight:     return 90;
        case UIInterfaceOrientationPortraitUpsideDown: return 180;
        case UIInterfaceOrientationLandscapeLeft:      return 270;
        case UIInterfaceOrientationPortrait:
        default:                                       return 0;
    }
}

static NSMutableDictionary<NSString *, id> *L3DBuildDefaultShenAIParamsDict(int rotationCalib, int capW, int capH) {
    L3DShenAIDevicePreset preset = L3DLookupCurrentDevicePreset();
    CGRect nb = [UIScreen mainScreen].nativeBounds;
    int scrW = (int)round(MIN(nb.size.width, nb.size.height));
    int scrH = (int)round(MAX(nb.size.width, nb.size.height));
    if (rotationCalib == 90 || rotationCalib == 270) {
        int tmp = scrW;
        scrW = scrH;
        scrH = tmp;
    }
    double dot = 25.4 / preset.ppi;
    double tmm = 0.14;
    // Geometric initial lenticular subpixel pitch matching ptcore's calibStereoIndex formula:
    // pitch0 ≈ tmm * sqrt(1 + cot^2) * 3.0 / dot
    double initPitch = (tmm * sqrt(1.0 + preset.cot * preset.cot) * 3.0) / dot;

    return [@{
        @"mirdist":       @(138.0),
        @"tmm":           @(tmm),
        @"cot":           @(preset.cot),
        @"pitch":         @(initPitch),
        @"xoff":          @(0.0),
        @"xoffAdd":       @(0.0),
        @"pitchAdd":      @(0.0),
        @"f":             @(preset.f),
        @"CTx":           @(preset.ctx),
        @"CTy":           @(preset.cty),
        @"dot":           @(dot),
        @"scrw":          @(scrW),
        @"scrh":          @(scrH),
        @"capw":          @(capW > 0 ? capW : 1920),
        @"caph":          @(capH > 0 ? capH : 1440),
        @"rgbOrder":      @"BGR",
        @"rgbHor":        @YES,
        @"rotationCalib": @(rotationCalib),
        @"oledoff":       @(1),
        @"sigma":         @(0.73),
        @"decross":       @(0.09),
        @"idxPower":      @(1.5),
        @"zmin":          @(300),
        @"zmax":          @(800),
        @"chessSize":     @(140),
        @"chessBright":   @(128),
        @"maxiterPanel":  @(4),
        @"rms":           @(0.05),
        @"fixF":          @YES,
        @"fixPoint":      @(4),
        @"debug":         @NO,
    } mutableCopy];
}

static NSString * _Nullable L3DSerializeJSONDict(NSDictionary *dict) {
    if (!dict) return nil;
    NSData *d = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (!d) return nil;
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

static NSMutableDictionary<NSString *, id> * _Nullable L3DParseJSONDict(NSString * _Nullable json) {
    if (![json isKindOfClass:[NSString class]] || json.length < 2) return nil;
    NSData *d = [json dataUsingEncoding:NSUTF8StringEncoding];
    if (!d) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingMutableContainers error:nil];
    return [obj isKindOfClass:[NSMutableDictionary class]] ? (NSMutableDictionary *)obj : nil;
}

// Procedural high-contrast SBS 3D checkerboard + depth/crosstalk test texture (1280x720 BGRA8Unorm)
static id<MTLTexture> _Nullable L3DCreateProceduralSBSTestTexture(id<MTLDevice> device) {
    if (!device) return nil;
    const int fullW = 1280;
    const int fullH = 720;
    const int eyeW = fullW / 2;

    NSMutableData *rgba = [NSMutableData dataWithLength:(NSUInteger)(fullW * fullH * 4)];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba.mutableBytes,
                                             fullW,
                                             fullH,
                                             8,
                                             fullW * 4,
                                             cs,
                                             kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;

    // Flip to top-left UIKit coordinates so text and graphics render right-side-up in Metal
    CGContextTranslateCTM(ctx, 0, fullH);
    CGContextScaleCTM(ctx, 1.0, -1.0);

    // Dark neutral background
    CGContextSetRGBFillColor(ctx, 0.05, 0.06, 0.09, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, fullW, fullH));

    // Draw Left eye (eyeIdx = 0) and Right eye (eyeIdx = 1)
    for (int eye = 0; eye < 2; eye++) {
        CGFloat ox = (eye == 0) ? 0.0 : (CGFloat)eyeW;
        CGFloat sign = (eye == 0) ? 1.0 : -1.0; // Positive pop-out disparity

        CGContextSaveGState(ctx);
        CGContextClipToRect(ctx, CGRectMake(ox, 0, eyeW, fullH));

        // 1. Background plane (zero disparity): subtle checkerboard grid
        const CGFloat tile = 40.0;
        for (int r = 0; r < (int)(fullH / tile) + 1; r++) {
            for (int c = 0; c < (int)(eyeW / tile) + 1; c++) {
                BOOL alt = ((r + c) & 1) == 0;
                CGFloat lum = alt ? 0.11 : 0.07;
                CGContextSetRGBFillColor(ctx, lum, lum * 1.08, lum * 1.20, 1.0);
                CGContextFillRect(ctx, CGRectMake(ox + c * tile, r * tile, tile, tile));
            }
        }

        // 2. Outer frame (zero disparity reference)
        CGContextSetRGBStrokeColor(ctx, 0.30, 0.38, 0.48, 0.9);
        CGContextSetLineWidth(ctx, 3.0);
        CGContextStrokeRect(ctx, CGRectMake(ox + 28, 28, eyeW - 56, fullH - 56));

        // 3. Mid-depth floating frame (+10px parallax)
        CGFloat midShift = sign * 10.0;
        CGRect midRect = CGRectMake(ox + 110 + midShift, 120, eyeW - 220, fullH - 240);
        CGContextSetRGBFillColor(ctx, 0.09, 0.15, 0.22, 0.92);
        CGContextFillRect(ctx, midRect);
        CGContextSetRGBStrokeColor(ctx, 0.14, 0.71, 0.84, 1.0);
        CGContextSetLineWidth(ctx, 4.0);
        CGContextStrokeRect(ctx, midRect);

        // 4. Foreground pop-out concentric target (+22px parallax)
        CGFloat fgShift = sign * 22.0;
        CGFloat cx = ox + eyeW * 0.5 + fgShift;
        CGFloat cy = fullH * 0.5;
        CGContextSetRGBFillColor(ctx, 0.14, 0.65, 0.82, 0.28);
        CGContextFillEllipseInRect(ctx, CGRectMake(cx - 110, cy - 110, 220, 220));
        CGContextSetRGBStrokeColor(ctx, 0.95, 0.97, 1.0, 1.0);
        CGContextSetLineWidth(ctx, 5.0);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - 110, cy - 110, 220, 220));

        CGContextSetRGBStrokeColor(ctx, 0.22, 0.85, 0.95, 1.0);
        CGContextSetLineWidth(ctx, 4.0);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - 64, cy - 64, 128, 128));

        // Center crisp crosshair
        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 1.0);
        CGContextSetLineWidth(ctx, 3.0);
        CGContextMoveToPoint(ctx, cx - 34, cy);
        CGContextAddLineToPoint(ctx, cx + 34, cy);
        CGContextMoveToPoint(ctx, cx, cy - 34);
        CGContextAddLineToPoint(ctx, cx, cy + 34);
        CGContextStrokePath(ctx);

        // 5. Crosstalk test markers: Left eye has TOP-LEFT bright red bar, Right eye has TOP-RIGHT bright green bar
        // Under clean 3D separation, left eye sees only red marker and right eye sees only green marker.
        if (eye == 0) {
            CGContextSetRGBFillColor(ctx, 0.95, 0.24, 0.24, 1.0);
            CGContextFillRect(ctx, CGRectMake(ox + 56, 56, 130, 36));
        } else {
            CGContextSetRGBFillColor(ctx, 0.20, 0.88, 0.42, 1.0);
            CGContextFillRect(ctx, CGRectMake(ox + eyeW - 186, 56, 130, 36));
        }

        // Bottom depth bar (+16px parallax)
        CGFloat barShift = sign * 16.0;
        CGContextSetRGBFillColor(ctx, 0.92, 0.95, 1.0, 0.95);
        CGContextFillRect(ctx, CGRectMake(ox + eyeW * 0.5 - 90 + barShift, fullH - 96, 180, 16));

        CGContextRestoreGState(ctx);
    }

    CGContextRelease(ctx);

    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:fullW
                                                                                   height:fullH
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
    if (!tex) return nil;
    [tex replaceRegion:MTLRegionMake2D(0, 0, fullW, fullH)
           mipmapLevel:0
             withBytes:rgba.bytes
           bytesPerRow:fullW * 4];
    return tex;
}

// Runtime-loaded CoreMotion wrapper (links cleanly even without -framework CoreMotion in LDFLAGS)
struct L3DAccelSample {
    double x;
    double y;
    double z;
};

static id _Nullable L3DCreateCoreMotionManager(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/Frameworks/CoreMotion.framework/CoreMotion", RTLD_LAZY);
    });
    Class cls = NSClassFromString(@"CMMotionManager");
    if (!cls) return nil;
    return [[cls alloc] init];
}

static BOOL L3DCoreMotionIsAccelAvailable(id _Nullable mgr) {
    SEL sel = NSSelectorFromString(@"isAccelerometerAvailable");
    if (!mgr || ![mgr respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, sel);
}

static void L3DCoreMotionStartAccel(id _Nullable mgr, NSTimeInterval interval) {
    if (!mgr) return;
    SEL setInt = NSSelectorFromString(@"setAccelerometerUpdateInterval:");
    if ([mgr respondsToSelector:setInt]) {
        ((void (*)(id, SEL, NSTimeInterval))objc_msgSend)(mgr, setInt, interval);
    }
    SEL startSel = NSSelectorFromString(@"startAccelerometerUpdates");
    if ([mgr respondsToSelector:startSel]) {
        ((void (*)(id, SEL))objc_msgSend)(mgr, startSel);
    }
}

static void L3DCoreMotionStopAccel(id _Nullable mgr) {
    SEL stopSel = NSSelectorFromString(@"stopAccelerometerUpdates");
    if (mgr && [mgr respondsToSelector:stopSel]) {
        ((void (*)(id, SEL))objc_msgSend)(mgr, stopSel);
    }
}

static BOOL L3DCoreMotionReadTiltDegrees(id _Nullable mgr, double *outTiltDeg) {
    if (!mgr || !outTiltDeg) return NO;
    SEL dataSel = NSSelectorFromString(@"accelerometerData");
    if (![mgr respondsToSelector:dataSel]) return NO;
    id accelData = ((id (*)(id, SEL))objc_msgSend)(mgr, dataSel);
    if (!accelData) return NO;
    SEL accSel = NSSelectorFromString(@"acceleration");
    if (![accelData respondsToSelector:accSel]) return NO;
    L3DAccelSample a = ((L3DAccelSample (*)(id, SEL))objc_msgSend)(accelData, accSel);
    double mag = sqrt(a.x * a.x + a.y * a.y + a.z * a.z);
    if (mag < 0.2) return NO;
    // Screen facing straight UP => gravity along -Z (a.z ≈ -1.0)
    double cosTheta = (-a.z) / mag;
    if (cosTheta > 1.0) cosTheta = 1.0;
    if (cosTheta < -1.0) cosTheta = -1.0;
    *outTiltDeg = acos(cosTheta) * (180.0 / M_PI);
    return YES;
}

// ============================================================================
// MARK: - 2. L3DShenAIManualCalibVC (Manual Optical Calibration via PtCoreObjC)
// ============================================================================

typedef NS_ENUM(NSInteger, L3DShenAIManualMode) {
    L3DShenAIManualModeRedGreen = 0, // custom:@"redGreen 1"
    L3DShenAIManualModeRedBlue  = 1, // custom:@"redGreen 2"
    L3DShenAIManualModePreview  = 2, // custom:@"redGreen 0" + procedural SBS test texture
};

typedef NS_ENUM(NSInteger, L3DShenAIParamTarget) {
    L3DShenAIParamCot = 0,
    L3DShenAIParamPitchAdd,
    L3DShenAIParamXoffAdd,
    L3DShenAIParamDecross,
    L3DShenAIParamOledOff,
};

@interface L3DShenAIManualCalibVC () <MTKViewDelegate>
@property (nonatomic, strong) NSLock *renderLock;
@property (nonatomic, strong) MTKView *mtkView;
@property (nonatomic, strong, nullable) id<MTLTexture> sbsTestTexture;
@property (nonatomic, assign) void *ptRenderer;
@property (nonatomic, assign) BOOL ptReady;
@property (nonatomic, assign) int lastPtRotation;

@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *currentParams;
@property (nonatomic, copy, nullable) NSString *initialBaselineJson;
@property (nonatomic, assign) L3DShenAIManualMode displayMode;
@property (nonatomic, assign) L3DShenAIParamTarget selectedParam;
@property (nonatomic, assign) BOOL coarseStep;
@property (nonatomic, assign) BOOL hudCollapsed;
@property (nonatomic, assign) BOOL didSave;
@property (nonatomic, assign) BOOL didNotifyFinished;
@property (nonatomic, assign) BOOL didTeardown;
@property (nonatomic, assign) CGFloat savedBrightness;

@property (nonatomic, strong, nullable) NSTimer *repeatTimer;
@property (nonatomic, assign) int repeatDirection;

// HUD views
@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UIButton *cancelBtn;
@property (nonatomic, strong) UISegmentedControl *modeSegment;
@property (nonatomic, strong) UIButton *toggleHudBtn;

@property (nonatomic, strong) UIView *bottomCard;
@property (nonatomic, strong) UILabel *readoutLabel;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) NSArray<UIButton *> *paramButtons;
@property (nonatomic, strong) UIView *numericControlRow;
@property (nonatomic, strong) UIButton *minusBtn;
@property (nonatomic, strong) UILabel *activeValueLabel;
@property (nonatomic, strong) UIButton *plusBtn;
@property (nonatomic, strong) UIButton *stepModeBtn;
@property (nonatomic, strong) UIView *oledControlRow;
@property (nonatomic, strong) UISegmentedControl *oledSegment;
@property (nonatomic, strong) UIButton *resetBtn;
@property (nonatomic, strong) UIButton *saveBtn;
@property (nonatomic, strong, nullable) UILabel *errorBanner;
@end

@implementation L3DShenAIManualCalibVC

- (instancetype)initWithNibName:(NSString *)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil {
    self = [super initWithNibName:nibNameOrNil bundle:nibBundleOrNil];
    if (self) {
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}

- (BOOL)sa_autoTrackPageIgnored { return YES; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAllButUpsideDown; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.renderLock = [[NSLock alloc] init];
    self.lastPtRotation = -1;
    self.displayMode = L3DShenAIManualModeRedGreen;
    self.selectedParam = L3DShenAIParamCot;
    self.coarseStep = NO;
    self.savedBrightness = [UIScreen mainScreen].brightness;

    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    self.mtkView = [[MTKView alloc] initWithFrame:self.view.bounds device:device];
    self.mtkView.autoresizingMask = UIViewAutoresizingNone;
    self.mtkView.autoResizeDrawable = NO;
    self.mtkView.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    self.mtkView.framebufferOnly = NO;
    self.mtkView.contentScaleFactor = [UIScreen mainScreen].nativeScale;
    self.mtkView.preferredFramesPerSecond = 30;
    self.mtkView.delegate = self;
    if ([self.mtkView.layer isKindOfClass:[CAMetalLayer class]]) {
        L3DMarkOwnMetalLayer((CAMetalLayer *)self.mtkView.layer);
    }
    [self.view addSubview:self.mtkView];

    self.sbsTestTexture = L3DCreateProceduralSBSTestTexture(device);
    [self initIsolatedPtCoreRenderer];
    [self buildHUD];
    [self applyDisplayMode:L3DShenAIManualModeRedGreen];
    [self updateParameterSelectionUI];
    [self refreshReadout];
}

- (void)initIsolatedPtCoreRenderer {
    int rot = L3DCurrentPtRotationForVC(self);

    // Resolve initial baseline first: prefer saved ptcore_params.json on disk;
    // validate cot > 0.1 && pitch > 1.0 so uninitialized ptcore defaults never override device presets.
    NSMutableDictionary *baseline = nil;
    NSDictionary *diskDict = [[L3DEngine shared] readShenAIParamsDict];
    if (diskDict && [diskDict[@"cot"] doubleValue] > 0.1 && [diskDict[@"pitch"] doubleValue] > 1.0) {
        baseline = [diskDict mutableCopy];
    } else {
        NSString *exported = [[L3DEngine shared] exportShenAIParamsString];
        NSMutableDictionary *parsed = L3DParseJSONDict(exported);
        if (parsed && [parsed[@"cot"] doubleValue] > 0.1 && [parsed[@"pitch"] doubleValue] > 1.0) {
            baseline = parsed;
        }
    }
    BOOL usedBuiltInPreset = NO;
    if (!baseline) {
        baseline = L3DBuildDefaultShenAIParamsDict(rot, 1920, 1440);
        usedBuiltInPreset = YES;
    }
    NSString *baselineJson = L3DSerializeJSONDict(baseline);
    self.initialBaselineJson = baselineJson;
    self.currentParams = [baseline mutableCopy];

    if (!L3DLoadPtCoreFramework()) {
        L3DDiagLog(@"ShenAIManualCalib: failed to load ptcore.framework");
        return;
    }
    Class ptCls = L3DGetPtCoreObjCClass();
    if (!ptCls) return;

    [self.renderLock lock];
    void *r = L3DPtCreateRenderer(ptCls);
    if (r) {
        L3DPtInitRenderer(ptCls, r);
        if (baselineJson.length >= 16) {
            L3DPtSetParameters(ptCls, baselineJson);
        }
        L3DPtSetForceMode(ptCls, 3); // Force 3D/RG regardless of eye tracking
        L3DPtSetStereoFmt(ptCls, 0);
        L3DPtSetHeadpose(ptCls, 0.0f, 0.0f, 500.0f);
        L3DPtSetRotation(ptCls, rot);
        self.lastPtRotation = rot;
        if (self.sbsTestTexture) {
            L3DPtUpdateMediaTexture(ptCls, r, self.sbsTestTexture);
        }
        NSString *liveJson = L3DPtGetParameters(ptCls);
        NSMutableDictionary *liveDict = L3DParseJSONDict(liveJson);
        if (liveDict && [liveDict[@"cot"] doubleValue] > 0.1 && [liveDict[@"pitch"] doubleValue] > 1.0) {
            self.currentParams = liveDict;
        }
        self.ptRenderer = r;
        self.ptReady = YES;
    }
    [self.renderLock unlock];

    if (usedBuiltInPreset) {
        L3DDiagLog(@"ShenAIManualCalib loaded built-in preset for %@ (%s)",
                   L3DCurrentHardwareMachine(), L3DLookupCurrentDevicePreset().displayName);
    } else {
        L3DDiagLog(@"ShenAIManualCalib loaded existing ptcore_params.json");
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.didTeardown = NO;
    self.savedBrightness = [UIScreen mainScreen].brightness;
    [L3DEngine shared].isCalibrating = YES;
    [UIScreen mainScreen].brightness = 1.0;
    L3DSetCalibrationIdleTimerOverride(YES, NULL);
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onOrientationDidChange)
                                                 name:UIDeviceOrientationDidChangeNotification
                                               object:nil];
    [self.view setNeedsLayout];
}

- (void)onOrientationDidChange {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    });
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIDeviceOrientationDidChangeNotification object:nil];
    if (self.didTeardown) return;
    self.didTeardown = YES;

    [self stopRepeatTimer];
    self.mtkView.paused = YES;
    self.mtkView.delegate = nil;

    [UIScreen mainScreen].brightness = self.savedBrightness;
    L3DSetCalibrationIdleTimerOverride(NO, NULL);

    Class ptCls = L3DGetPtCoreObjCClass();
    [self.renderLock lock];
    void *r = self.ptRenderer;
    self.ptRenderer = NULL;
    self.ptReady = NO;
    if (ptCls) {
        L3DPtCustom(ptCls, @"redGreen 0");
        if (r) {
            L3DPtCleanupRenderer(ptCls, r);
        }
    }
    [self.renderLock unlock];

    // If user cancelled without saving, restore previous saved params into ptcore
    if (!self.didSave && ptCls) {
        NSDictionary *diskDict = [[L3DEngine shared] readShenAIParamsDict];
        if (diskDict && [diskDict[@"cot"] doubleValue] > 0.1 && [diskDict[@"pitch"] doubleValue] > 1.0) {
            NSString *saved = L3DSerializeJSONDict(diskDict);
            if (saved.length >= 16) {
                L3DPtSetParameters(ptCls, saved);
            }
        }
    }

    self.sbsTestTexture = nil;
    [L3DEngine shared].isCalibrating = NO;
    [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:[L3DEngine shared]];
    [self notifyFinishedOnce:self.didSave];
}

- (void)notifyFinishedOnce:(BOOL)saved {
    if (self.didNotifyFinished) return;
    self.didNotifyFinished = YES;
    if (self.onFinished) {
        void (^cb)(BOOL) = self.onFinished;
        self.onFinished = nil;
        cb(saved);
    }
}

// MARK: - HUD Construction (ui-ux-pro-max: >=44pt touch targets, high contrast, no emojis)

- (UIButton *)makeStyledButton:(NSString *)title bg:(UIColor *)bg fg:(UIColor *)fg font:(UIFont *)font {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:fg forState:UIControlStateNormal];
    b.titleLabel.font = font;
    b.backgroundColor = bg;
    b.layer.cornerRadius = 10;
    b.clipsToBounds = YES;
    return b;
}

- (void)buildHUD {
    UIColor *accent = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];
    UIColor *cardBg = [UIColor colorWithRed:0.06 green:0.08 blue:0.11 alpha:0.86];
    UIColor *subtleBg = [UIColor colorWithWhite:1.0 alpha:0.12];
    UIColor *borderColor = [UIColor colorWithWhite:1.0 alpha:0.16];

    // Top bar
    self.topBar = [[UIView alloc] init];
    self.topBar.backgroundColor = cardBg;
    self.topBar.layer.cornerRadius = 14;
    self.topBar.layer.borderWidth = 1.0;
    self.topBar.layer.borderColor = borderColor.CGColor;
    [self.view addSubview:self.topBar];

    self.cancelBtn = [self makeStyledButton:@"取消" bg:subtleBg fg:[UIColor whiteColor]
                                       font:[UIFont systemFontOfSize:14 weight:UIFontWeightMedium]];
    [self.cancelBtn addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];
    [self.topBar addSubview:self.cancelBtn];

    self.modeSegment = [[UISegmentedControl alloc] initWithItems:@[@"红绿条纹", @"红蓝OLED", @"3D预览"]];
    self.modeSegment.selectedSegmentIndex = 0;
    self.modeSegment.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    if (@available(iOS 13.0, *)) {
        self.modeSegment.selectedSegmentTintColor = accent;
    }
    [self.modeSegment setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0],
        NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightMedium],
    } forState:UIControlStateNormal];
    [self.modeSegment setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor whiteColor],
        NSFontAttributeName: [UIFont boldSystemFontOfSize:13],
    } forState:UIControlStateSelected];
    [self.modeSegment addTarget:self action:@selector(onModeChanged:) forControlEvents:UIControlEventValueChanged];
    [self.topBar addSubview:self.modeSegment];

    self.toggleHudBtn = [self makeStyledButton:@"隐藏" bg:subtleBg fg:accent
                                          font:[UIFont systemFontOfSize:13 weight:UIFontWeightSemibold]];
    [self.toggleHudBtn addTarget:self action:@selector(onToggleHud) forControlEvents:UIControlEventTouchUpInside];
    [self.topBar addSubview:self.toggleHudBtn];

    // Error banner if ptcore is missing
    if (!self.ptReady) {
        self.errorBanner = [[UILabel alloc] init];
        self.errorBanner.backgroundColor = [UIColor colorWithRed:0.72 green:0.16 blue:0.16 alpha:0.92];
        self.errorBanner.textColor = [UIColor whiteColor];
        self.errorBanner.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        self.errorBanner.textAlignment = NSTextAlignmentCenter;
        self.errorBanner.numberOfLines = 0;
        self.errorBanner.layer.cornerRadius = 10;
        self.errorBanner.clipsToBounds = YES;
        self.errorBanner.text = @"未能加载 ptcore.framework / FaceMeshIOSLib.framework，请检查安装目录并重新签名。";
        [self.view addSubview:self.errorBanner];
    }

    // Bottom control card
    self.bottomCard = [[UIView alloc] init];
    self.bottomCard.backgroundColor = cardBg;
    self.bottomCard.layer.cornerRadius = 16;
    self.bottomCard.layer.borderWidth = 1.0;
    self.bottomCard.layer.borderColor = borderColor.CGColor;
    [self.view addSubview:self.bottomCard];

    self.readoutLabel = [[UILabel alloc] init];
    self.readoutLabel.textColor = [UIColor colorWithRed:0.68 green:0.94 blue:1.0 alpha:1.0];
    self.readoutLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.readoutLabel.textAlignment = NSTextAlignmentCenter;
    self.readoutLabel.adjustsFontSizeToFitWidth = YES;
    self.readoutLabel.minimumScaleFactor = 0.78;
    [self.bottomCard addSubview:self.readoutLabel];

    self.hintLabel = [[UILabel alloc] init];
    self.hintLabel.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    self.hintLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.numberOfLines = 2;
    [self.bottomCard addSubview:self.hintLabel];

    NSArray<NSString *> *pTitles = @[@"cot", @"pitchAdd", @"xoffAdd", @"decross", @"oledoff"];
    NSMutableArray<UIButton *> *pBtns = [NSMutableArray array];
    for (NSInteger i = 0; i < (NSInteger)pTitles.count; i++) {
        UIButton *b = [self makeStyledButton:pTitles[i] bg:subtleBg fg:[UIColor whiteColor]
                                        font:[UIFont systemFontOfSize:12 weight:UIFontWeightSemibold]];
        b.tag = i;
        b.layer.borderWidth = 1.0;
        b.layer.borderColor = [UIColor clearColor].CGColor;
        [b addTarget:self action:@selector(onSelectParam:) forControlEvents:UIControlEventTouchUpInside];
        [self.bottomCard addSubview:b];
        [pBtns addObject:b];
    }
    self.paramButtons = [pBtns copy];

    // Numeric adjustment row
    self.numericControlRow = [[UIView alloc] init];
    [self.bottomCard addSubview:self.numericControlRow];

    self.minusBtn = [self makeStyledButton:@"-" bg:subtleBg fg:[UIColor whiteColor]
                                      font:[UIFont boldSystemFontOfSize:22]];
    self.minusBtn.layer.borderWidth = 1.2;
    self.minusBtn.layer.borderColor = accent.CGColor;
    [self.minusBtn addTarget:self action:@selector(onStepMinus) forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *lpMinus = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPressMinus:)];
    lpMinus.minimumPressDuration = 0.35;
    [self.minusBtn addGestureRecognizer:lpMinus];
    [self.numericControlRow addSubview:self.minusBtn];

    self.activeValueLabel = [[UILabel alloc] init];
    self.activeValueLabel.textColor = [UIColor whiteColor];
    self.activeValueLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];
    self.activeValueLabel.textAlignment = NSTextAlignmentCenter;
    self.activeValueLabel.adjustsFontSizeToFitWidth = YES;
    self.activeValueLabel.minimumScaleFactor = 0.8;
    [self.numericControlRow addSubview:self.activeValueLabel];

    self.plusBtn = [self makeStyledButton:@"+" bg:subtleBg fg:[UIColor whiteColor]
                                     font:[UIFont boldSystemFontOfSize:22]];
    self.plusBtn.layer.borderWidth = 1.2;
    self.plusBtn.layer.borderColor = accent.CGColor;
    [self.plusBtn addTarget:self action:@selector(onStepPlus) forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *lpPlus = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPressPlus:)];
    lpPlus.minimumPressDuration = 0.35;
    [self.plusBtn addGestureRecognizer:lpPlus];
    [self.numericControlRow addSubview:self.plusBtn];

    self.stepModeBtn = [self makeStyledButton:@"步进: 精调" bg:subtleBg fg:accent
                                         font:[UIFont systemFontOfSize:13 weight:UIFontWeightSemibold]];
    self.stepModeBtn.layer.borderWidth = 1.0;
    self.stepModeBtn.layer.borderColor = [accent colorWithAlphaComponent:0.55].CGColor;
    [self.stepModeBtn addTarget:self action:@selector(onToggleStepMode) forControlEvents:UIControlEventTouchUpInside];
    [self.numericControlRow addSubview:self.stepModeBtn];

    // OLED phase toggle row (shown when oledoff is selected)
    self.oledControlRow = [[UIView alloc] init];
    self.oledControlRow.hidden = YES;
    [self.bottomCard addSubview:self.oledControlRow];

    self.oledSegment = [[UISegmentedControl alloc] initWithItems:@[@"oledoff = 0", @"oledoff = 1"]];
    self.oledSegment.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    if (@available(iOS 13.0, *)) {
        self.oledSegment.selectedSegmentTintColor = accent;
    }
    [self.oledSegment setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0],
        NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightMedium],
    } forState:UIControlStateNormal];
    [self.oledSegment setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor whiteColor],
        NSFontAttributeName: [UIFont boldSystemFontOfSize:13],
    } forState:UIControlStateSelected];
    [self.oledSegment addTarget:self action:@selector(onOledChanged:) forControlEvents:UIControlEventValueChanged];
    [self.oledControlRow addSubview:self.oledSegment];

    // Bottom action row
    self.resetBtn = [self makeStyledButton:@"重置" bg:subtleBg fg:[UIColor whiteColor]
                                      font:[UIFont systemFontOfSize:14 weight:UIFontWeightMedium]];
    [self.resetBtn addTarget:self action:@selector(onReset) forControlEvents:UIControlEventTouchUpInside];
    [self.bottomCard addSubview:self.resetBtn];

    self.saveBtn = [self makeStyledButton:@"保存" bg:accent fg:[UIColor whiteColor]
                                     font:[UIFont boldSystemFontOfSize:15]];
    self.saveBtn.enabled = self.ptReady;
    self.saveBtn.alpha = self.ptReady ? 1.0 : 0.45;
    [self.saveBtn addTarget:self action:@selector(onSave) forControlEvents:UIControlEventTouchUpInside];
    [self.bottomCard addSubview:self.saveBtn];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect vb = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat nativeScale = [UIScreen mainScreen].nativeScale;

    self.mtkView.frame = vb;
    CGSize targetDrawable = CGSizeMake(round(vb.size.width * nativeScale), round(vb.size.height * nativeScale));
    if (targetDrawable.width >= 2.0 && targetDrawable.height >= 2.0 &&
        (fabs(self.mtkView.drawableSize.width - targetDrawable.width) > 0.5 ||
         fabs(self.mtkView.drawableSize.height - targetDrawable.height) > 0.5)) {
        self.mtkView.drawableSize = targetDrawable;
    }

    CGFloat sideInset = MAX(12.0, MAX(safe.left, safe.right) + 8.0);
    CGFloat topY = MAX(10.0, safe.top + 6.0);
    CGFloat topW = MIN(560.0, vb.size.width - sideInset * 2.0);
    CGFloat topX = round((vb.size.width - topW) * 0.5);
    CGFloat topH = 52.0;
    self.topBar.frame = CGRectMake(topX, topY, topW, topH);

    CGFloat pad = 6.0;
    CGFloat btnW = 54.0;
    CGFloat ctrlH = 40.0;
    CGFloat ctrlY = round((topH - ctrlH) * 0.5);
    self.cancelBtn.frame = CGRectMake(pad, ctrlY, btnW, ctrlH);
    self.toggleHudBtn.frame = CGRectMake(topW - pad - btnW, ctrlY, btnW, ctrlH);
    CGFloat segX = pad + btnW + 6.0;
    CGFloat segW = MAX(120.0, topW - segX - pad - btnW - 6.0);
    self.modeSegment.frame = CGRectMake(segX, ctrlY, segW, ctrlH);

    if (self.errorBanner) {
        self.errorBanner.frame = CGRectMake(topX, topY + topH + 10.0, topW, 56.0);
    }

    BOOL isCompactHeight = (vb.size.height < 460.0);
    CGFloat cardW = MIN(520.0, vb.size.width - sideInset * 2.0);
    CGFloat cardX = round((vb.size.width - cardW) * 0.5);
    CGFloat innerPad = 12.0;
    CGFloat innerW = cardW - innerPad * 2.0;
    CGFloat y = 10.0;

    self.readoutLabel.frame = CGRectMake(innerPad, y, innerW, 18.0);
    y += 20.0;

    CGFloat hintH = isCompactHeight ? 18.0 : 32.0;
    self.hintLabel.numberOfLines = isCompactHeight ? 1 : 2;
    self.hintLabel.frame = CGRectMake(innerPad, y, innerW, hintH);
    y += hintH + 8.0;

    // 5 parameter selector buttons
    CGFloat pGap = 6.0;
    CGFloat pCount = (CGFloat)self.paramButtons.count;
    CGFloat pW = floor((innerW - pGap * (pCount - 1.0)) / pCount);
    CGFloat pH = isCompactHeight ? 34.0 : 38.0;
    for (NSInteger i = 0; i < (NSInteger)self.paramButtons.count; i++) {
        self.paramButtons[i].frame = CGRectMake(innerPad + i * (pW + pGap), y, pW, pH);
    }
    y += pH + 10.0;

    // Active adjustment row (44pt touch height)
    CGFloat adjH = 44.0;
    self.numericControlRow.frame = CGRectMake(innerPad, y, innerW, adjH);
    self.oledControlRow.frame = CGRectMake(innerPad, y, innerW, adjH);

    CGFloat stepBtnW = 92.0;
    CGFloat pmW = 48.0;
    self.minusBtn.frame = CGRectMake(0, 0, pmW, adjH);
    self.stepModeBtn.frame = CGRectMake(innerW - stepBtnW, 0, stepBtnW, adjH);
    self.plusBtn.frame = CGRectMake(innerW - stepBtnW - 8.0 - pmW, 0, pmW, adjH);
    CGFloat valX = pmW + 6.0;
    CGFloat valW = MAX(60.0, self.plusBtn.frame.origin.x - valX - 6.0);
    self.activeValueLabel.frame = CGRectMake(valX, 0, valW, adjH);
    self.oledSegment.frame = CGRectMake(0, 2.0, innerW, adjH - 4.0);
    y += adjH + 10.0;

    // Bottom action buttons (44pt height)
    CGFloat actH = 44.0;
    CGFloat resetW = floor((innerW - 10.0) * 0.36);
    CGFloat saveW = innerW - 10.0 - resetW;
    self.resetBtn.frame = CGRectMake(innerPad, y, resetW, actH);
    self.saveBtn.frame = CGRectMake(innerPad + resetW + 10.0, y, saveW, actH);
    y += actH + 10.0;

    CGFloat bottomSafe = MAX(10.0, safe.bottom + 6.0);
    self.bottomCard.frame = CGRectMake(cardX, vb.size.height - bottomSafe - y, cardW, y);
}

// MARK: - Controls & Parameter Mutation

- (void)applyDisplayMode:(L3DShenAIManualMode)mode {
    self.displayMode = mode;
    Class ptCls = L3DGetPtCoreObjCClass();
    [self.renderLock lock];
    if (ptCls) {
        if (mode == L3DShenAIManualModeRedGreen) {
            L3DPtCustom(ptCls, @"redGreen 1");
        } else if (mode == L3DShenAIManualModeRedBlue) {
            L3DPtCustom(ptCls, @"redGreen 2");
        } else {
            L3DPtCustom(ptCls, @"redGreen 0");
            if (self.ptRenderer && self.sbsTestTexture) {
                L3DPtUpdateMediaTexture(ptCls, self.ptRenderer, self.sbsTestTexture);
            }
        }
    }
    [self.renderLock unlock];

    if (mode == L3DShenAIManualModeRedGreen) {
        self.hintLabel.text = @"单眼观察全屏：先调 cot 消除斜向条纹，再调 pitchAdd 消除宽带，最后调 xoffAdd 使画面最纯";
    } else if (mode == L3DShenAIManualModeRedBlue) {
        self.hintLabel.text = @"红蓝 OLED 校验：切换 oledoff (0/1) 对比屏幕颗粒与摩尔纹，保留最均匀的一项";
    } else {
        self.hintLabel.text = @"3D 实景预览：检查中心立体靶标与顶角红/绿单眼标识，微调 decross 消除重影";
    }
}

- (void)onModeChanged:(UISegmentedControl *)seg {
    [self applyDisplayMode:(L3DShenAIManualMode)seg.selectedSegmentIndex];
}

- (void)onToggleHud {
    self.hudCollapsed = !self.hudCollapsed;
    self.bottomCard.hidden = self.hudCollapsed;
    [self.toggleHudBtn setTitle:(self.hudCollapsed ? @"展开" : @"隐藏") forState:UIControlStateNormal];
}

- (void)onSelectParam:(UIButton *)sender {
    self.selectedParam = (L3DShenAIParamTarget)sender.tag;
    [self updateParameterSelectionUI];
    [self refreshReadout];
}

- (void)updateParameterSelectionUI {
    UIColor *accent = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];
    UIColor *subtle = [UIColor colorWithWhite:1.0 alpha:0.10];
    for (UIButton *b in self.paramButtons) {
        BOOL sel = (b.tag == (NSInteger)self.selectedParam);
        b.backgroundColor = sel ? [accent colorWithAlphaComponent:0.28] : subtle;
        b.layer.borderColor = sel ? accent.CGColor : [UIColor clearColor].CGColor;
        [b setTitleColor:(sel ? [UIColor whiteColor] : [UIColor colorWithWhite:0.82 alpha:1.0])
                forState:UIControlStateNormal];
    }
    BOOL isOled = (self.selectedParam == L3DShenAIParamOledOff);
    self.numericControlRow.hidden = isOled;
    self.oledControlRow.hidden = !isOled;
    if (isOled) {
        int curOled = [self.currentParams[@"oledoff"] intValue] != 0 ? 1 : 0;
        self.oledSegment.selectedSegmentIndex = curOled;
    }
}

- (void)onToggleStepMode {
    self.coarseStep = !self.coarseStep;
    [self.stepModeBtn setTitle:(self.coarseStep ? @"步进: 粗调" : @"步进: 精调") forState:UIControlStateNormal];
    [self refreshReadout];
}

- (double)stepDeltaForParam:(L3DShenAIParamTarget)target {
    switch (target) {
        case L3DShenAIParamCot:      return self.coarseStep ? 0.001  : 0.0001;
        case L3DShenAIParamPitchAdd: return self.coarseStep ? 0.001  : 0.0001;
        case L3DShenAIParamXoffAdd:  return self.coarseStep ? 1.0    : 0.1;
        case L3DShenAIParamDecross:  return self.coarseStep ? 0.05   : 0.01;
        case L3DShenAIParamOledOff:
        default:                     return 1.0;
    }
}

- (void)pushCurrentParamsToPtCore {
    Class ptCls = L3DGetPtCoreObjCClass();
    if (!ptCls || !self.currentParams) return;
    NSString *json = L3DSerializeJSONDict(self.currentParams);
    if (!json.length) return;
    [self.renderLock lock];
    L3DPtSetParameters(ptCls, json);
    // Re-apply active redGreen mode in case setParameters touched runtime state
    if (self.displayMode == L3DShenAIManualModeRedGreen) {
        L3DPtCustom(ptCls, @"redGreen 1");
    } else if (self.displayMode == L3DShenAIManualModeRedBlue) {
        L3DPtCustom(ptCls, @"redGreen 2");
    } else {
        L3DPtCustom(ptCls, @"redGreen 0");
    }
    [self.renderLock unlock];
}

- (void)adjustSelectedParamBySign:(int)sign {
    if (!self.currentParams) return;
    double delta = [self stepDeltaForParam:self.selectedParam] * (double)sign;
    switch (self.selectedParam) {
        case L3DShenAIParamCot: {
            double v = [self.currentParams[@"cot"] doubleValue] + delta;
            v = fmax(0.1, fmin(5.0, v));
            self.currentParams[@"cot"] = @(v);
            break;
        }
        case L3DShenAIParamPitchAdd: {
            double v = [self.currentParams[@"pitchAdd"] doubleValue] + delta;
            v = fmax(-2.0, fmin(2.0, v));
            self.currentParams[@"pitchAdd"] = @(v);
            break;
        }
        case L3DShenAIParamXoffAdd: {
            double v = [self.currentParams[@"xoffAdd"] doubleValue] + delta;
            v = fmax(-100.0, fmin(100.0, v));
            self.currentParams[@"xoffAdd"] = @(v);
            break;
        }
        case L3DShenAIParamDecross: {
            double v = [self.currentParams[@"decross"] doubleValue] + delta;
            v = fmax(0.0, fmin(0.45, v));
            self.currentParams[@"decross"] = @(v);
            break;
        }
        case L3DShenAIParamOledOff: {
            int v = ([self.currentParams[@"oledoff"] intValue] == 0) ? 1 : 0;
            self.currentParams[@"oledoff"] = @(v);
            break;
        }
    }
    [self pushCurrentParamsToPtCore];
    [self refreshReadout];
}

- (void)onStepMinus { [self adjustSelectedParamBySign:-1]; }
- (void)onStepPlus  { [self adjustSelectedParamBySign:+1]; }

- (void)startRepeatWithDirection:(int)dir {
    [self stopRepeatTimer];
    self.repeatDirection = dir;
    self.repeatTimer = [NSTimer scheduledTimerWithTimeInterval:0.08
                                                        target:self
                                                      selector:@selector(onRepeatTick)
                                                      userInfo:nil
                                                       repeats:YES];
}

- (void)stopRepeatTimer {
    [self.repeatTimer invalidate];
    self.repeatTimer = nil;
}

- (void)onRepeatTick {
    [self adjustSelectedParamBySign:self.repeatDirection];
}

- (void)onLongPressMinus:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan) {
        [self startRepeatWithDirection:-1];
    } else if (gr.state == UIGestureRecognizerStateEnded ||
               gr.state == UIGestureRecognizerStateCancelled ||
               gr.state == UIGestureRecognizerStateFailed) {
        [self stopRepeatTimer];
    }
}

- (void)onLongPressPlus:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan) {
        [self startRepeatWithDirection:+1];
    } else if (gr.state == UIGestureRecognizerStateEnded ||
               gr.state == UIGestureRecognizerStateCancelled ||
               gr.state == UIGestureRecognizerStateFailed) {
        [self stopRepeatTimer];
    }
}

- (void)onOledChanged:(UISegmentedControl *)seg {
    if (!self.currentParams) return;
    int val = (seg.selectedSegmentIndex == 1) ? 1 : 0;
    self.currentParams[@"oledoff"] = @(val);
    [self pushCurrentParamsToPtCore];
    [self refreshReadout];
}

- (void)onReset {
    NSMutableDictionary *base = L3DParseJSONDict(self.initialBaselineJson);
    if (base) {
        base[@"xoffAdd"] = @(0.0);
        base[@"pitchAdd"] = @(0.0);
        base[@"decross"] = @(0.0);
        self.currentParams = base;
    } else if (self.currentParams) {
        self.currentParams[@"xoffAdd"] = @(0.0);
        self.currentParams[@"pitchAdd"] = @(0.0);
        self.currentParams[@"decross"] = @(0.0);
    }
    [self pushCurrentParamsToPtCore];
    [self updateParameterSelectionUI];
    [self refreshReadout];
}

- (void)onSave {
    Class ptCls = L3DGetPtCoreObjCClass();
    NSString *finalJson = nil;
    if (ptCls) {
        [self.renderLock lock];
        L3DPtCustom(ptCls, @"redGreen 0");
        finalJson = L3DPtGetParameters(ptCls);
        [self.renderLock unlock];
    }
    if (finalJson.length < 16) {
        finalJson = L3DSerializeJSONDict(self.currentParams);
    }
    BOOL ok = (finalJson.length >= 16) && [[L3DEngine shared] applyShenAIParamsString:finalJson];
    self.didSave = ok;
    L3DDiagLog(@"ShenAIManualCalib save result=%d len=%lu", (int)ok, (unsigned long)finalJson.length);
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onCancel {
    self.didSave = NO;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)refreshReadout {
    double cot      = [self.currentParams[@"cot"] doubleValue];
    double pitchAdd = [self.currentParams[@"pitchAdd"] doubleValue];
    double xoffAdd  = [self.currentParams[@"xoffAdd"] doubleValue];
    double decross  = [self.currentParams[@"decross"] doubleValue];
    int oledoff     = [self.currentParams[@"oledoff"] intValue] != 0 ? 1 : 0;

    self.readoutLabel.text = [NSString stringWithFormat:@"cot %.4f  pAdd %+.4f  xAdd %+.1f  decross %.2f  OLED %d",
                              cot, pitchAdd, xoffAdd, decross, oledoff];

    switch (self.selectedParam) {
        case L3DShenAIParamCot:
            self.activeValueLabel.text = [NSString stringWithFormat:@"cot: %.4f", cot];
            break;
        case L3DShenAIParamPitchAdd:
            self.activeValueLabel.text = [NSString stringWithFormat:@"pitchAdd: %+.4f", pitchAdd];
            break;
        case L3DShenAIParamXoffAdd:
            self.activeValueLabel.text = [NSString stringWithFormat:@"xoffAdd: %+.1f", xoffAdd];
            break;
        case L3DShenAIParamDecross:
            self.activeValueLabel.text = [NSString stringWithFormat:@"decross: %.2f", decross];
            break;
        case L3DShenAIParamOledOff:
            self.activeValueLabel.text = [NSString stringWithFormat:@"oledoff: %d", oledoff];
            break;
    }
}

// MARK: - MTKViewDelegate

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    // Handled dynamically on every draw call
}

- (void)drawInMTKView:(MTKView *)view {
    if (!self.ptReady) return;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *rpd = view.currentRenderPassDescriptor;
    if (!drawable || !rpd || !drawable.texture) return;

    float drawW = (float)drawable.texture.width;
    float drawH = (float)drawable.texture.height;
    if (drawW < 2.0f || drawH < 2.0f) return;

    Class ptCls = L3DGetPtCoreObjCClass();
    if (!ptCls) return;

    if (![self.renderLock tryLock]) return;
    void *r = self.ptRenderer;
    if (!r) {
        [self.renderLock unlock];
        return;
    }

    int rot = L3DCurrentPtRotationForVC(self);
    if (rot != self.lastPtRotation) {
        L3DPtSetRotation(ptCls, rot);
        self.lastPtRotation = rot;
    }

    if (rpd.colorAttachments[0].texture == nil) {
        rpd.colorAttachments[0].texture = drawable.texture;
    }
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

    L3DPtDrawFrame(ptCls, r, 0.0f, 0.0f, drawW, drawH, drawW, drawH, rpd, drawable);
    [self.renderLock unlock];
}

@end

// ============================================================================
// MARK: - 3. L3DShenAIAutoCalibVC (Offline Two-Stage Mirror-Box Auto Calibration)
// ============================================================================

typedef NS_ENUM(NSInteger, L3DShenAIAutoState) {
    L3DShenAIAutoStateIdle = 0,
    L3DShenAIAutoStateRunning,
    L3DShenAIAutoStateSucceeded,
    L3DShenAIAutoStateFailed,
    L3DShenAIAutoStateAborted,
};

@interface L3DShenAIAutoCalibVC () <MTKViewDelegate, AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, strong) NSLock *renderLock;
@property (nonatomic, strong) NSLock *frameLock;
@property (nonatomic, strong) dispatch_queue_t cameraQueue;
@property (nonatomic, strong) dispatch_queue_t calibQueue;

@property (nonatomic, strong) MTKView *mtkView;
@property (nonatomic, strong) UIImageView *chessboardView;
@property (nonatomic, strong) UIView *overlayView;
@property (nonatomic, strong) UIView *overlayCard;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *deviceInfoLabel;
@property (nonatomic, strong) UILabel *tiltBadgeLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIProgressView *progressBar;
@property (nonatomic, strong) UIButton *cancelBtn;
@property (nonatomic, strong) UIButton *startBtn;

@property (nonatomic, strong, nullable) AVCaptureSession *captureSession;
@property (nonatomic, strong, nullable) CIContext *ciContext;
@property (nonatomic, strong, nullable) NSData *latestJpegData;
@property (nonatomic, assign) int latestJpegWidth;
@property (nonatomic, assign) int latestJpegHeight;
@property (nonatomic, assign) uint64_t latestFrameSeq;

@property (nonatomic, strong, nullable) id motionManager;
@property (nonatomic, strong, nullable) NSTimer *tiltTimer;

@property (nonatomic, assign) L3DShenAIAutoState autoState;
@property (nonatomic, assign) void *ptRenderer;
@property (nonatomic, assign) BOOL ptReady;
@property (nonatomic, assign) BOOL renderStage2;
@property (nonatomic, assign) int activeRotation;
@property (nonatomic, assign) CGFloat savedBrightness;
@property (nonatomic, assign) BOOL didSave;
@property (nonatomic, assign) BOOL didNotifyFinished;
@property (nonatomic, assign) BOOL didTeardown;
@end

@implementation L3DShenAIAutoCalibVC {
    std::atomic<uint64_t> _sessionGen;
    std::atomic<bool> _calibRunning;
    std::atomic<bool> _wantCaptureJpeg;
    std::atomic<uint64_t> _metalDrawCount;
}

- (instancetype)initWithNibName:(NSString *)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil {
    self = [super initWithNibName:nibNameOrNil bundle:nibBundleOrNil];
    if (self) {
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}

- (BOOL)sa_autoTrackPageIgnored { return YES; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskPortrait; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation { return UIInterfaceOrientationPortrait; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.renderLock = [[NSLock alloc] init];
    self.frameLock = [[NSLock alloc] init];
    self.cameraQueue = dispatch_queue_create("com.live3d.shenai.autocalib.cam", DISPATCH_QUEUE_SERIAL);
    self.calibQueue = dispatch_queue_create("com.live3d.shenai.autocalib.worker", DISPATCH_QUEUE_SERIAL);
    self.ciContext = [CIContext contextWithOptions:@{ kCIContextUseSoftwareRenderer: @NO }];
    self.savedBrightness = [UIScreen mainScreen].brightness;
    self.autoState = L3DShenAIAutoStateIdle;
    _sessionGen.store(0);
    _calibRunning.store(false);
    _wantCaptureJpeg.store(false);
    _metalDrawCount.store(0);

    // Stage 2 fullscreen Metal view (red/green fringe rendering; kept paused until Stage 2)
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    self.mtkView = [[MTKView alloc] initWithFrame:self.view.bounds device:device];
    self.mtkView.autoresizingMask = UIViewAutoresizingNone;
    self.mtkView.autoResizeDrawable = NO;
    self.mtkView.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    self.mtkView.framebufferOnly = NO;
    self.mtkView.contentScaleFactor = [UIScreen mainScreen].nativeScale;
    self.mtkView.preferredFramesPerSecond = 30;
    self.mtkView.paused = YES;
    self.mtkView.delegate = self;
    self.mtkView.hidden = YES;
    if ([self.mtkView.layer isKindOfClass:[CAMetalLayer class]]) {
        L3DMarkOwnMetalLayer((CAMetalLayer *)self.mtkView.layer);
    }
    [self.view addSubview:self.mtkView];

    // Stage 1 fullscreen ChArUco chessboard view
    self.chessboardView = [[UIImageView alloc] initWithFrame:self.view.bounds];
    self.chessboardView.backgroundColor = [UIColor blackColor];
    self.chessboardView.contentMode = UIViewContentModeScaleToFill;
    self.chessboardView.hidden = YES;
    [self.view addSubview:self.chessboardView];

    [self buildOverlayUI];

    // Triple-tap anywhere cancels in-progress auto calibration
    UITapGestureRecognizer *abortTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onAbortTap)];
    abortTap.numberOfTapsRequired = 3;
    [self.view addGestureRecognizer:abortTap];
}

- (void)buildOverlayUI {
    UIColor *accent = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];

    self.overlayView = [[UIView alloc] initWithFrame:self.view.bounds];
    self.overlayView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.overlayView.backgroundColor = [UIColor colorWithRed:0.04 green:0.05 blue:0.08 alpha:0.94];
    [self.view addSubview:self.overlayView];

    self.overlayCard = [[UIView alloc] init];
    self.overlayCard.backgroundColor = [UIColor colorWithRed:0.09 green:0.11 blue:0.15 alpha:1.0];
    self.overlayCard.layer.cornerRadius = 18;
    self.overlayCard.layer.borderWidth = 1.0;
    self.overlayCard.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    self.overlayCard.translatesAutoresizingMaskIntoConstraints = NO;
    [self.overlayView addSubview:self.overlayCard];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.alignment = UIStackViewAlignmentFill;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.overlayCard addSubview:stack];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.text = @"深AI幻境 自动校准（校准盒）";
    self.titleLabel.textColor = [UIColor whiteColor];
    self.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:self.titleLabel];

    L3DShenAIDevicePreset preset = L3DLookupCurrentDevicePreset();
    self.deviceInfoLabel = [[UILabel alloc] init];
    self.deviceInfoLabel.text = [NSString stringWithFormat:@"设备预置: %s (%@)  cot %.2f  f %.3f",
                                 preset.displayName, L3DCurrentHardwareMachine(), preset.cot, preset.f];
    self.deviceInfoLabel.textColor = [UIColor colorWithRed:0.62 green:0.90 blue:1.0 alpha:1.0];
    self.deviceInfoLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.deviceInfoLabel.textAlignment = NSTextAlignmentCenter;
    self.deviceInfoLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.deviceInfoLabel];

    self.tiltBadgeLabel = [[UILabel alloc] init];
    self.tiltBadgeLabel.text = @"正在检测水平倾角...";
    self.tiltBadgeLabel.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    self.tiltBadgeLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    self.tiltBadgeLabel.textAlignment = NSTextAlignmentCenter;
    self.tiltBadgeLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    self.tiltBadgeLabel.layer.cornerRadius = 10;
    self.tiltBadgeLabel.clipsToBounds = YES;
    [self.tiltBadgeLabel.heightAnchor constraintEqualToConstant:36].active = YES;
    [stack addArrangedSubview:self.tiltBadgeLabel];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text =
        @"1. 将贴好 3D 膜的手机屏幕朝上平放入校准盒，合上镜盖。\n"
        @"2. 保持盒内镜面清洁、无强反光，校准过程全程离线完成。\n"
        @"3. 点击下方按钮开始（过程中三击屏幕可随时取消）。";
    self.statusLabel.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:13];
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.statusLabel];

    self.progressBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progressBar.progressTintColor = accent;
    self.progressBar.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.15];
    self.progressBar.progress = 0.0f;
    self.progressBar.hidden = YES;
    [stack addArrangedSubview:self.progressBar];

    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 12;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    self.cancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.cancelBtn setTitle:@"返回" forState:UIControlStateNormal];
    [self.cancelBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.cancelBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    self.cancelBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    self.cancelBtn.layer.cornerRadius = 12;
    [self.cancelBtn.heightAnchor constraintEqualToConstant:46].active = YES;
    [self.cancelBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];

    self.startBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.startBtn setTitle:@"开始校准" forState:UIControlStateNormal];
    [self.startBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.startBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    self.startBtn.backgroundColor = accent;
    self.startBtn.layer.cornerRadius = 12;
    [self.startBtn.heightAnchor constraintEqualToConstant:46].active = YES;
    [self.startBtn addTarget:self action:@selector(onStartTapped) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:self.cancelBtn];
    [btnRow addArrangedSubview:self.startBtn];
    [stack addArrangedSubview:btnRow];

    [NSLayoutConstraint activateConstraints:@[
        [self.overlayCard.centerXAnchor constraintEqualToAnchor:self.overlayView.centerXAnchor],
        [self.overlayCard.centerYAnchor constraintEqualToAnchor:self.overlayView.centerYAnchor],
        [self.overlayCard.widthAnchor constraintLessThanOrEqualToConstant:420],
        [self.overlayCard.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.overlayView.safeAreaLayoutGuide.leadingAnchor constant:20],
        [self.overlayCard.trailingAnchor constraintLessThanOrEqualToAnchor:self.overlayView.safeAreaLayoutGuide.trailingAnchor constant:-20],
        [stack.topAnchor constraintEqualToAnchor:self.overlayCard.topAnchor constant:20],
        [stack.bottomAnchor constraintEqualToAnchor:self.overlayCard.bottomAnchor constant:-20],
        [stack.leadingAnchor constraintEqualToAnchor:self.overlayCard.leadingAnchor constant:18],
        [stack.trailingAnchor constraintEqualToAnchor:self.overlayCard.trailingAnchor constant:-18],
    ]];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect vb = self.view.bounds;
    CGFloat nativeScale = [UIScreen mainScreen].nativeScale;
    self.mtkView.frame = vb;
    self.chessboardView.frame = vb;
    CGSize targetDrawable = CGSizeMake(round(vb.size.width * nativeScale), round(vb.size.height * nativeScale));
    if (targetDrawable.width >= 2.0 && targetDrawable.height >= 2.0 &&
        (fabs(self.mtkView.drawableSize.width - targetDrawable.width) > 0.5 ||
         fabs(self.mtkView.drawableSize.height - targetDrawable.height) > 0.5)) {
        self.mtkView.drawableSize = targetDrawable;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.didTeardown = NO;
    self.savedBrightness = [UIScreen mainScreen].brightness;
    [L3DEngine shared].isCalibrating = YES;
    L3DSetCalibrationIdleTimerOverride(YES, NULL);
    [self startTiltMonitor];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.didTeardown) return;
    self.didTeardown = YES;

    _sessionGen.fetch_add(1);
    _calibRunning.store(false);
    [self stopTiltMonitor];
    [self stopCameraSession];

    self.mtkView.paused = YES;
    self.mtkView.delegate = nil;

    [UIScreen mainScreen].brightness = self.savedBrightness;
    L3DSetCalibrationIdleTimerOverride(NO, NULL);

    Class ptCls = L3DGetPtCoreObjCClass();
    [self.renderLock lock];
    void *r = self.ptRenderer;
    self.ptRenderer = NULL;
    self.ptReady = NO;
    self.renderStage2 = NO;
    if (ptCls) {
        L3DPtCustom(ptCls, @"redGreen 0");
        if (r) {
            L3DPtCleanupRenderer(ptCls, r);
        }
    }
    [self.renderLock unlock];

    [L3DEngine shared].isCalibrating = NO;
    [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:[L3DEngine shared]];
    [self notifyFinishedOnce:self.didSave];
}

- (void)notifyFinishedOnce:(BOOL)saved {
    if (self.didNotifyFinished) return;
    self.didNotifyFinished = YES;
    if (self.onFinished) {
        void (^cb)(BOOL) = self.onFinished;
        self.onFinished = nil;
        cb(saved);
    }
}

// MARK: - CoreMotion Flatness Indicator

- (void)startTiltMonitor {
    if (!self.motionManager) {
        self.motionManager = L3DCreateCoreMotionManager();
    }
    if (!L3DCoreMotionIsAccelAvailable(self.motionManager)) {
        self.tiltBadgeLabel.text = @"水平传感器不可用，放置平整后可直接开始";
        self.tiltBadgeLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
        return;
    }
    L3DCoreMotionStartAccel(self.motionManager, 0.15);
    [self.tiltTimer invalidate];
    self.tiltTimer = [NSTimer scheduledTimerWithTimeInterval:0.20
                                                      target:self
                                                    selector:@selector(refreshTiltReading)
                                                    userInfo:nil
                                                     repeats:YES];
}

- (void)stopTiltMonitor {
    [self.tiltTimer invalidate];
    self.tiltTimer = nil;
    L3DCoreMotionStopAccel(self.motionManager);
}

- (void)refreshTiltReading {
    double deg = 0.0;
    if (!L3DCoreMotionReadTiltDegrees(self.motionManager, &deg)) {
        return;
    }
    BOOL isFlat = (deg <= 6.0);
    if (isFlat) {
        self.tiltBadgeLabel.text = [NSString stringWithFormat:@"当前倾角 %.1f° · 已平放就绪", deg];
        self.tiltBadgeLabel.backgroundColor = [UIColor colorWithRed:0.10 green:0.46 blue:0.26 alpha:0.85];
        if (self.autoState == L3DShenAIAutoStateIdle) {
            [self.startBtn setTitle:@"开始校准" forState:UIControlStateNormal];
        }
    } else {
        self.tiltBadgeLabel.text = [NSString stringWithFormat:@"当前倾角 %.1f° · 请平放入校准盒", deg];
        self.tiltBadgeLabel.backgroundColor = [UIColor colorWithRed:0.62 green:0.38 blue:0.08 alpha:0.85];
        if (self.autoState == L3DShenAIAutoStateIdle) {
            [self.startBtn setTitle:@"直接开始" forState:UIControlStateNormal];
        }
    }
}

- (void)configureButtonsForState:(L3DShenAIAutoState)state {
    self.autoState = state;
    [self.cancelBtn removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
    [self.startBtn removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];

    switch (state) {
        case L3DShenAIAutoStateIdle:
            [self.cancelBtn setTitle:@"返回" forState:UIControlStateNormal];
            [self.cancelBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
            [self.startBtn setTitle:@"开始校准" forState:UIControlStateNormal];
            [self.startBtn addTarget:self action:@selector(onStartTapped) forControlEvents:UIControlEventTouchUpInside];
            self.cancelBtn.enabled = YES;
            self.startBtn.enabled = YES;
            break;
        case L3DShenAIAutoStateRunning:
            [self.cancelBtn setTitle:@"返回" forState:UIControlStateNormal];
            [self.cancelBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
            [self.startBtn setTitle:@"校准中..." forState:UIControlStateNormal];
            self.cancelBtn.enabled = NO;
            self.startBtn.enabled = NO;
            break;
        case L3DShenAIAutoStateSucceeded:
            [self.cancelBtn setTitle:@"重新校准" forState:UIControlStateNormal];
            [self.cancelBtn addTarget:self action:@selector(onStartTapped) forControlEvents:UIControlEventTouchUpInside];
            [self.startBtn setTitle:@"完成" forState:UIControlStateNormal];
            [self.startBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
            self.cancelBtn.enabled = YES;
            self.startBtn.enabled = YES;
            break;
        case L3DShenAIAutoStateFailed:
        case L3DShenAIAutoStateAborted:
            [self.cancelBtn setTitle:@"返回" forState:UIControlStateNormal];
            [self.cancelBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
            [self.startBtn setTitle:@"重新校准" forState:UIControlStateNormal];
            [self.startBtn addTarget:self action:@selector(onStartTapped) forControlEvents:UIControlEventTouchUpInside];
            self.cancelBtn.enabled = YES;
            self.startBtn.enabled = YES;
            break;
    }
}

// MARK: - Camera & TCC Guard

- (BOOL)hostAppDeclaresCameraUsageDescription {
    id val = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSCameraUsageDescription"];
    return ([val isKindOfClass:[NSString class]] && [(NSString *)val length] > 0);
}

- (void)onStartTapped {
    if (_calibRunning.load()) return;

    if (!L3DLoadPtCoreFramework() || !L3DGetPtCoreObjCClass()) {
        self.statusLabel.text = @"未能加载 ptcore.framework / FaceMeshIOSLib.framework，请检查安装目录并重新签名。";
        return;
    }

    // Critical TCC crash guard under LiveContainer
    if (![self hostAppDeclaresCameraUsageDescription]) {
        self.titleLabel.text = @"当前宿主无相机权限声明";
        self.statusLabel.text =
            @"当前宿主应用 Info.plist 未声明 NSCameraUsageDescription，强行调用前置摄像头会触发系统闪退。\n"
            @"请改用「手动校准」，或在具备相机权限的应用内完成自动校准（结果全容器共享）。";
        return;
    }

    AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (auth == AVAuthorizationStatusNotDetermined) {
        __weak L3DShenAIAutoCalibVC *weakSelf = self;
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) {
                    [weakSelf beginAutoCalibrationPipeline];
                } else {
                    weakSelf.statusLabel.text = @"未获得前置摄像头权限，请在系统设置开启或改用手动校准。";
                }
            });
        }];
        return;
    }
    if (auth != AVAuthorizationStatusAuthorized) {
        self.statusLabel.text = @"未获得前置摄像头权限，请在系统设置开启或改用手动校准。";
        return;
    }

    [self beginAutoCalibrationPipeline];
}

- (void)onAbortTap {
    if (!_calibRunning.load()) return;
    _sessionGen.fetch_add(1);
    _calibRunning.store(false);
    [self stopCameraSession];
    dispatch_async(dispatch_get_main_queue(), ^{
        self.renderStage2 = NO;
        self.mtkView.paused = YES;
        self.chessboardView.hidden = YES;
        self.mtkView.hidden = YES;
        self.overlayView.hidden = NO;
        self.progressBar.hidden = YES;
        self.titleLabel.text = @"已取消自动校准";
        self.statusLabel.text = @"可检查手机摆放位置后点击下方按钮重新开始。";
        [self configureButtonsForState:L3DShenAIAutoStateAborted];
    });
}

- (void)onClose {
    _sessionGen.fetch_add(1);
    [self stopCameraSession];
    [self dismissViewControllerAnimated:YES completion:nil];
}

// MARK: - Front Camera Capture (4:3 Max Resolution, Silent SampleBuffer -> JPEG)

- (BOOL)setupAndStartFrontCameraLockedError:(NSString * _Nullable * _Nullable)outErr {
    AVCaptureSession *session = [[AVCaptureSession alloc] init];
    [session beginConfiguration];

    AVCaptureDevice *frontCam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                   mediaType:AVMediaTypeVideo
                                                                    position:AVCaptureDevicePositionFront];
    if (!frontCam) {
        [session commitConfiguration];
        if (outErr) *outErr = @"未找到前置摄像头";
        return NO;
    }

    NSError *err = nil;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:frontCam error:&err];
    if (!input || ![session canAddInput:input]) {
        [session commitConfiguration];
        if (outErr) *outErr = err.localizedDescription ?: @"前置摄像头输入初始化失败";
        return NO;
    }
    [session addInput:input];

    // Pick best 4:3 format matching ptcore CameraManager.getMaxResolution(aspectRatio: 4/3, position: .front)
    AVCaptureDeviceFormat *bestFmt = nil;
    int64_t bestPixels = 0;
    for (AVCaptureDeviceFormat *fmt in frontCam.formats) {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription);
        if (dims.width < 640 || dims.height < 480) continue;
        double ratio = (double)dims.width / (double)dims.height;
        if (fabs(ratio - (4.0 / 3.0)) > 0.06) continue;
        int64_t px = (int64_t)dims.width * (int64_t)dims.height;
        // Prefer crisp high-res 4:3 up to ~4MP so OpenCV ChArUco & fringe fitting stay fast and sharp
        if (px <= 2600 * 2000 && px > bestPixels) {
            bestPixels = px;
            bestFmt = fmt;
        }
    }
    if (bestFmt && [frontCam lockForConfiguration:nil]) {
        frontCam.activeFormat = bestFmt;
        if ([frontCam isFocusModeSupported:AVCaptureFocusModeLocked]) {
            frontCam.focusMode = AVCaptureFocusModeLocked;
        }
        [frontCam unlockForConfiguration];
    } else if ([session canSetSessionPreset:AVCaptureSessionPresetPhoto]) {
        session.sessionPreset = AVCaptureSessionPresetPhoto;
    } else if ([session canSetSessionPreset:AVCaptureSessionPreset1280x720]) {
        session.sessionPreset = AVCaptureSessionPreset1280x720;
    }

    AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
    output.videoSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) };
    output.alwaysDiscardsLateVideoFrames = YES;
    [output setSampleBufferDelegate:self queue:self.cameraQueue];
    if (![session canAddOutput:output]) {
        [session commitConfiguration];
        if (outErr) *outErr = @"摄像头输出配置失败";
        return NO;
    }
    [session addOutput:output];
    [session commitConfiguration];

    AVCaptureVideoOrientation camOri = AVCaptureVideoOrientationPortrait;
    switch (self.activeRotation) {
        case 90:  camOri = AVCaptureVideoOrientationLandscapeRight; break;
        case 180: camOri = AVCaptureVideoOrientationPortraitUpsideDown; break;
        case 270: camOri = AVCaptureVideoOrientationLandscapeLeft; break;
        default:  camOri = AVCaptureVideoOrientationPortrait; break;
    }

    for (AVCaptureConnection *conn in output.connections) {
        if (conn.isVideoOrientationSupported) {
            conn.videoOrientation = camOri;
        }
        if (conn.isVideoMirroringSupported) {
            conn.videoMirrored = NO;
        }
    }

    self.captureSession = session;
    [session startRunning];
    return YES;
}

- (void)stopCameraSession {
    _wantCaptureJpeg.store(false);
    AVCaptureSession *session = self.captureSession;
    self.captureSession = nil;
    if (session) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            if (session.isRunning) {
                [session stopRunning];
            }
        });
    }
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    if (!_wantCaptureJpeg.load(std::memory_order_acquire)) return;
    CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pb) return;

    int w = (int)CVPixelBufferGetWidth(pb);
    int h = (int)CVPixelBufferGetHeight(pb);
    if (w < 64 || h < 64) return;

    NSData *jpeg = nil;
    @autoreleasepool {
        CIImage *ci = [CIImage imageWithCVPixelBuffer:pb];
        CGImageRef cg = [self.ciContext createCGImage:ci fromRect:ci.extent];
        if (cg) {
            UIImage *uiImg = [UIImage imageWithCGImage:cg];
            CGImageRelease(cg);
            jpeg = UIImageJPEGRepresentation(uiImg, 0.92);
        }
    }

    if (jpeg.length > 512) {
        [self.frameLock lock];
        self.latestJpegData = jpeg;
        self.latestJpegWidth = w;
        self.latestJpegHeight = h;
        self.latestFrameSeq += 1;
        [self.frameLock unlock];
        _wantCaptureJpeg.store(false, std::memory_order_release);
    }
}

// Captures one fresh JPEG frame from the active front camera (blocking on calibQueue, max timeoutMs)
- (nullable NSData *)captureFreshJpegTimeoutMs:(int)timeoutMs
                                   sessionGen:(uint64_t)gen
                                     outWidth:(int *)outW
                                    outHeight:(int *)outH {
    [self.frameLock lock];
    uint64_t startSeq = self.latestFrameSeq;
    [self.frameLock unlock];

    _wantCaptureJpeg.store(true, std::memory_order_release);
    int waited = 0;
    while (waited < timeoutMs && _sessionGen.load(std::memory_order_acquire) == gen) {
        [self.frameLock lock];
        uint64_t curSeq = self.latestFrameSeq;
        NSData *jpeg = (curSeq > startSeq) ? self.latestJpegData : nil;
        int w = self.latestJpegWidth;
        int h = self.latestJpegHeight;
        [self.frameLock unlock];
        if (jpeg) {
            if (outW) *outW = w;
            if (outH) *outH = h;
            return jpeg;
        }
        usleep(15000);
        waited += 15;
    }
    _wantCaptureJpeg.store(false, std::memory_order_release);
    return nil;
}

// Builds full-screen ChArUco chessboard UIImage via PtCoreObjC makeChessboardWithBytes (channel=4 RGBA8888)
- (nullable UIImage *)generateChessboardImageWithPixelSize:(CGSize)pxSize ptClass:(Class)ptCls {
    int w = (int)round(pxSize.width);
    int h = (int)round(pxSize.height);
    if (w < 64 || h < 64 || !ptCls) return nil;

    size_t byteCount = (size_t)w * (size_t)h * 4;
    NSMutableData *buf = [NSMutableData dataWithLength:byteCount];
    if (!buf.mutableBytes) return nil;

    L3DPtMakeChessboard(ptCls, buf.mutableBytes, w, h, 4);

    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)buf);
    if (!provider) return nil;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    // Exact bitmapInfo verified from ptcore PtService.makeChessboard (0x4001 = Big32 | PremultipliedLast)
    CGImageRef cg = CGImageCreate((size_t)w,
                                  (size_t)h,
                                  8,
                                  32,
                                  (size_t)w * 4,
                                  cs,
                                  kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast,
                                  provider,
                                  NULL,
                                  false,
                                  kCGRenderingIntentDefault);
    CGColorSpaceRelease(cs);
    CGDataProviderRelease(provider);
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg scale:[UIScreen mainScreen].nativeScale orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    return img;
}

// MARK: - Two-Stage Auto Calibration Pipeline

- (void)beginAutoCalibrationPipeline {
    uint64_t myGen = _sessionGen.fetch_add(1) + 1;
    _calibRunning.store(true);
    self.didSave = NO;
    self.activeRotation = L3DCurrentPtRotationForVC(self);

    [self configureButtonsForState:L3DShenAIAutoStateRunning];
    self.progressBar.hidden = NO;
    self.progressBar.progress = 0.05f;
    self.titleLabel.text = @"正在初始化自动校准...";
    self.statusLabel.text = @"启动前置摄像头并加载设备预置参数，请勿移动手机。";

    CGSize screenPx = CGSizeMake(round(self.view.bounds.size.width * [UIScreen mainScreen].nativeScale),
                                 round(self.view.bounds.size.height * [UIScreen mainScreen].nativeScale));
    int rot = self.activeRotation;

    __weak L3DShenAIAutoCalibVC *weakSelf = self;
    dispatch_async(self.calibQueue, ^{
        L3DShenAIAutoCalibVC *strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_sessionGen.load(std::memory_order_acquire) != myGen) return;

        Class ptCls = L3DGetPtCoreObjCClass();
        if (!ptCls) {
            [strongSelf finishWithSuccess:NO message:@"PtCoreObjC 不可用，请检查 ptcore.framework。" sessionGen:myGen];
            return;
        }

        // 1. Start front camera and probe actual capture resolution
        NSString *camErr = nil;
        if (![strongSelf setupAndStartFrontCameraLockedError:&camErr]) {
            [strongSelf finishWithSuccess:NO
                                  message:[NSString stringWithFormat:@"前置摄像头启动失败：%@", camErr ?: @"未知错误"]
                               sessionGen:myGen];
            return;
        }
        // Brief camera warmup for auto-exposure stabilization
        usleep(400000);
        if (strongSelf->_sessionGen.load(std::memory_order_acquire) != myGen) return;

        int capW = 0, capH = 0;
        NSData *probeJpeg = [strongSelf captureFreshJpegTimeoutMs:2500 sessionGen:myGen outWidth:&capW outHeight:&capH];
        if (strongSelf->_sessionGen.load(std::memory_order_acquire) != myGen) return;
        if (!probeJpeg || capW < 64 || capH < 64) {
            [strongSelf finishWithSuccess:NO message:@"前置摄像头未返回有效图像，请重试。" sessionGen:myGen];
            return;
        }
        L3DDiagLog(@"ShenAIAutoCalib camera ready: %dx%d (screenPx=%.0fx%.0f rot=%d)",
                   capW, capH, screenPx.width, screenPx.height, rot);

        // 2. Initialize isolated PtCoreObjC renderer & pre-load Device3DParameters preset JSON
        [strongSelf.renderLock lock];
        if (!strongSelf.ptRenderer) {
            void *r = L3DPtCreateRenderer(ptCls);
            if (r) {
                L3DPtInitRenderer(ptCls, r);
                strongSelf.ptRenderer = r;
                strongSelf.ptReady = YES;
            }
        }
        NSMutableDictionary *initDict = L3DBuildDefaultShenAIParamsDict(rot, capW, capH);
        NSString *initJson = L3DSerializeJSONDict(initDict);
        BOOL setOk = L3DPtSetParameters(ptCls, initJson);
        L3DPtSetForceMode(ptCls, 3);
        L3DPtSetRotation(ptCls, rot);
        L3DPtSetHeadpose(ptCls, 0.0f, 0.0f, 500.0f);
        L3DPtCustom(ptCls, @"redGreen 0");
        [strongSelf.renderLock unlock];

        if (!strongSelf.ptReady || !setOk) {
            [strongSelf finishWithSuccess:NO message:@"PtCore 校准引擎初始化失败，请确认资源完整。" sessionGen:myGen];
            return;
        }

        // 3. Stage 1: Full-screen ChArUco chessboard + adaptive brightness camera calibration
        UIImage *chessImg = [strongSelf generateChessboardImageWithPixelSize:screenPx ptClass:ptCls];
        if (!chessImg) {
            [strongSelf finishWithSuccess:NO message:@"无法生成棋盘格标定图。" sessionGen:myGen];
            return;
        }

        dispatch_sync(dispatch_get_main_queue(), ^{
            if (strongSelf->_sessionGen.load(std::memory_order_acquire) != myGen) return;
            strongSelf.chessboardView.image = chessImg;
            strongSelf.chessboardView.hidden = NO;
            strongSelf.mtkView.paused = YES;
            strongSelf.mtkView.hidden = YES;
            strongSelf.overlayView.hidden = YES;
        });

        const CGFloat brightnessSteps[] = { 0.85, 0.65, 0.45, 0.30, 1.00, 0.20, 0.55 };
        const int numSteps = (int)(sizeof(brightnessSteps) / sizeof(brightnessSteps[0]));
        BOOL stage1OK = NO;
        CGFloat winningBrightness = 0.75;
        int lastCamRet = -1;

        for (int bIdx = 0; bIdx < numSteps && !stage1OK && strongSelf->_sessionGen.load(std::memory_order_acquire) == myGen; bIdx++) {
            CGFloat bVal = brightnessSteps[bIdx];
            dispatch_sync(dispatch_get_main_queue(), ^{
                if (strongSelf->_sessionGen.load(std::memory_order_acquire) != myGen) return;
                [UIScreen mainScreen].brightness = bVal;
            });
            usleep(280000);

            for (int attempt = 0; attempt < 2 && !stage1OK && strongSelf->_sessionGen.load(std::memory_order_acquire) == myGen; attempt++) {
                NSData *jpeg = [strongSelf captureFreshJpegTimeoutMs:1500 sessionGen:myGen outWidth:NULL outHeight:NULL];
                if (!jpeg) continue;
                int ret = L3DPtCalibCamera(ptCls, jpeg.bytes, (int)jpeg.length, 0.0f, 0.0f);
                lastCamRet = ret;
                L3DDiagLog(@"ShenAIAutoCalib Stage1 b=%.2f try=%d -> calibCamera ret=%d", (double)bVal, attempt, ret);
                if (ret == 0) {
                    stage1OK = YES;
                    winningBrightness = bVal;
                    break;
                }
                usleep(120000);
            }
        }

        if (strongSelf->_sessionGen.load(std::memory_order_acquire) != myGen) return;
        if (!stage1OK) {
            NSString *hint = (lastCamRet == -1)
                ? @"阶段 1 棋盘格识别失败（角点不足 20 个）：请确保手机平放校准盒内、盒盖镜面干净且环境无强反光。"
                : [NSString stringWithFormat:@"阶段 1 相机标定失败 (码 %d)：请重新摆正校准盒后重试。", lastCamRet];
            [strongSelf finishWithSuccess:NO message:hint sessionGen:myGen];
            return;
        }

        // 4. Stage 2: 16-frame Red/Green fringe sweep (fixPoint = 4 -> 4x4 = 16 indices)
        dispatch_sync(dispatch_get_main_queue(), ^{
            if (strongSelf->_sessionGen.load(std::memory_order_acquire) != myGen) return;
            [UIScreen mainScreen].brightness = winningBrightness;
            strongSelf.chessboardView.hidden = YES;
            strongSelf.mtkView.hidden = NO;
            strongSelf.renderStage2 = YES;
            strongSelf.mtkView.paused = NO;
        });

        [strongSelf.renderLock lock];
        L3DPtSetForceMode(ptCls, 3);
        L3DPtSetRotation(ptCls, rot);
        L3DPtSetHeadpose(ptCls, 0.0f, 0.0f, 500.0f);
        L3DPtCustom(ptCls, @"redGreen 1");
        [strongSelf.renderLock unlock];

        const int totalFrames = 16;
        for (int idx = 0; idx < totalFrames && strongSelf->_sessionGen.load(std::memory_order_acquire) == myGen; idx++) {
            [strongSelf.renderLock lock];
            L3DPtCalibStereoIndex(ptCls, idx);
            uint64_t targetDraw = strongSelf->_metalDrawCount.load(std::memory_order_acquire) + 2;
            [strongSelf.renderLock unlock];

            // Wait for MTKView to commit >=2 frames + panel/camera settle (~180ms)
            int waitMs = 0;
            while (strongSelf->_metalDrawCount.load(std::memory_order_acquire) < targetDraw &&
                   waitMs < 400 && strongSelf->_sessionGen.load(std::memory_order_acquire) == myGen) {
                usleep(15000);
                waitMs += 15;
            }
            usleep(180000);
            if (strongSelf->_sessionGen.load(std::memory_order_acquire) != myGen) return;

            NSData *jpeg = [strongSelf captureFreshJpegTimeoutMs:1500 sessionGen:myGen outWidth:NULL outHeight:NULL];
            if (!jpeg) {
                L3DDiagLog(@"ShenAIAutoCalib Stage2 index=%d camera timeout", idx);
                continue;
            }
            NSData *remapped = L3DPtCalibStereoPush(ptCls, jpeg.bytes, (int)jpeg.length, idx);
            L3DDiagLog(@"ShenAIAutoCalib Stage2 push idx=%d/%d jpeg=%lu remapped=%lu",
                       idx + 1, totalFrames, (unsigned long)jpeg.length, (unsigned long)remapped.length);
        }

        if (strongSelf->_sessionGen.load(std::memory_order_acquire) != myGen) return;

        // 5. Solve optical grating parameters via Ceres Solver (calibStereo)
        dispatch_async(dispatch_get_main_queue(), ^{
            if (strongSelf->_sessionGen.load(std::memory_order_acquire) != myGen) return;
            strongSelf.renderStage2 = NO;
            strongSelf.mtkView.paused = YES;
            strongSelf.mtkView.hidden = YES;
            strongSelf.overlayView.hidden = NO;
            strongSelf.progressBar.hidden = NO;
            strongSelf.progressBar.progress = 0.88f;
            strongSelf.titleLabel.text = @"正在求解光栅光学参数...";
            strongSelf.statusLabel.text = @"16 帧条纹采集完成，正在进行端侧 Ceres 拟合计算，请稍候。";
        });

        [strongSelf.renderLock lock];
        L3DPtCustom(ptCls, @"redGreen 0");
        [strongSelf.renderLock unlock];

        int stereoRet = L3DPtCalibStereo(ptCls);
        NSString *sdkLog = L3DPtGetSdkLog(ptCls, YES);
        L3DDiagLog(@"ShenAIAutoCalib calibStereo ret=%d log=%@",
                   stereoRet, (sdkLog.length > 240 ? [sdkLog substringToIndex:240] : (sdkLog ?: @"")));

        if (strongSelf->_sessionGen.load(std::memory_order_acquire) != myGen) return;

        if (stereoRet == 0) {
            NSString *finalJson = L3DPtGetParameters(ptCls);
            BOOL saved = (finalJson.length >= 16) && [[L3DEngine shared] applyShenAIParamsString:finalJson];
            if (saved) {
                NSDictionary *d = L3DParseJSONDict(finalJson);
                NSString *summary = [NSString stringWithFormat:
                    @"校准参数已写入全局共享配置（全容器所有应用通用）。\n"
                    @"cot=%.4f  pitch=%.4f  xoff=%.2f",
                    [d[@"cot"] doubleValue],
                    [d[@"pitch"] doubleValue],
                    [d[@"xoff"] doubleValue]];
                [strongSelf finishWithSuccess:YES message:summary sessionGen:myGen];
            } else {
                [strongSelf finishWithSuccess:NO message:@"参数求解完成，但写入本地共享配置失败，请重试。" sessionGen:myGen];
            }
        } else {
            NSString *errMsg = [NSString stringWithFormat:
                @"阶段 2 光栅拟合失败 (码 %d)：条纹拟合误差过大，可能是初始机型参数偏差、镜头过曝或盒内晃动导致，请调整环境光线后重试或改用手动校准。",
                stereoRet];
            [strongSelf finishWithSuccess:NO message:errMsg sessionGen:myGen];
        }
    });
}

- (void)finishWithSuccess:(BOOL)success message:(NSString *)message sessionGen:(uint64_t)gen {
    if (_sessionGen.load(std::memory_order_acquire) != gen) return;
    _calibRunning.store(false);
    [self stopCameraSession];

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_sessionGen.load(std::memory_order_acquire) != gen) return;
        self.didSave = success;
        self.renderStage2 = NO;
        self.mtkView.paused = YES;
        self.chessboardView.hidden = YES;
        self.mtkView.hidden = YES;
        self.overlayView.hidden = NO;
        self.progressBar.hidden = !success;
        self.progressBar.progress = success ? 1.0f : 0.0f;
        self.titleLabel.text = success ? @"自动校准成功" : @"自动校准失败";
        self.statusLabel.text = message ?: @"";
        [self configureButtonsForState:(success ? L3DShenAIAutoStateSucceeded : L3DShenAIAutoStateFailed)];
    });
}

// MARK: - MTKViewDelegate (Stage 2 Red/Green Fringe Rendering)

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    // Dynamic drawable dimensions handled per-frame
}

- (void)drawInMTKView:(MTKView *)view {
    if (!self.ptReady || !self.renderStage2) return;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *rpd = view.currentRenderPassDescriptor;
    if (!drawable || !rpd || !drawable.texture) return;

    float drawW = (float)drawable.texture.width;
    float drawH = (float)drawable.texture.height;
    if (drawW < 2.0f || drawH < 2.0f) return;

    Class ptCls = L3DGetPtCoreObjCClass();
    if (!ptCls) return;

    if (![self.renderLock tryLock]) return;
    void *r = self.ptRenderer;
    if (!r) {
        [self.renderLock unlock];
        return;
    }

    if (rpd.colorAttachments[0].texture == nil) {
        rpd.colorAttachments[0].texture = drawable.texture;
    }
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

    BOOL ok = L3DPtDrawFrame(ptCls, r, 0.0f, 0.0f, drawW, drawH, drawW, drawH, rpd, drawable);
    [self.renderLock unlock];

    if (ok) {
        _metalDrawCount.fetch_add(1, std::memory_order_release);
    }
}

@end
