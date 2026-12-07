#import "L3DPtCoreHook.h"
#import "L3DEngine.h"
#import "L3DMetalHook.h"
#import "L3DPathAndHooks.h"
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>

static NSMutableDictionary<NSValue *, id<MTLTexture>> *gPtMediaTextures = nil;
static NSMutableDictionary<NSValue *, NSValue *> *gPtLastDrawSizes = nil;
static NSLock *gPtLock = nil;
static BOOL gPtHooksInstalled = NO;

static IMP orig_ptUpdateMediaTexture = NULL;
static IMP orig_ptCleanupRenderer = NULL;
static IMP orig_ptDrawFrame = NULL;
static IMP orig_ptSetForceMode = NULL;
static IMP orig_ptSetStereoFmt = NULL;

// Exact verified ABI from ptcore.framework Mach-O __objc_classlist:
// + (void)updateMediaTexture:(void *)renderer :(void *)mtlTextureBridge   types='v32@0:8^v16^v24'
static void swizzled_ptUpdateMediaTexture(id self, SEL _cmd, void *renderer, void *texPtr) {
    if (orig_ptUpdateMediaTexture) {
        ((void (*)(id, SEL, void *, void *))orig_ptUpdateMediaTexture)(self, _cmd, renderer, texPtr);
    }
    if (!renderer) return;

    NSValue *key = [NSValue valueWithPointer:renderer];
    id<MTLTexture> tex = texPtr ? (__bridge id<MTLTexture>)texPtr : nil;
    [gPtLock lock];
    if (tex) {
        gPtMediaTextures[key] = tex;
    } else {
        [gPtMediaTextures removeObjectForKey:key];
    }
    [gPtLock unlock];
}

// + (void)cleanupRenderer:(void *)renderer   types='v24@0:8^v16'
static void swizzled_ptCleanupRenderer(id self, SEL _cmd, void *renderer) {
    if (renderer) {
        NSValue *key = [NSValue valueWithPointer:renderer];
        [gPtLock lock];
        [gPtMediaTextures removeObjectForKey:key];
        [gPtLastDrawSizes removeObjectForKey:key];
        [gPtLock unlock];
    }
    if (orig_ptCleanupRenderer) {
        ((void (*)(id, SEL, void *))orig_ptCleanupRenderer)(self, _cmd, renderer);
    }
}

// + (void)setForceMode:(int)mode   types='v20@0:8i16'
static void swizzled_ptSetForceMode(id self, SEL _cmd, int mode) {
    static int lastLogged = -999;
    if (mode != lastLogged) {
        lastLogged = mode;
        L3DDiagLog(@"PtCoreObjC setForceMode:%d", mode);
    }
    if (orig_ptSetForceMode) {
        ((void (*)(id, SEL, int))orig_ptSetForceMode)(self, _cmd, mode);
    }
}

// + (void)setStereoFmt:(int)fmt   types='v20@0:8i16'
static void swizzled_ptSetStereoFmt(id self, SEL _cmd, int fmt) {
    static int lastLogged = -999;
    if (fmt != lastLogged) {
        lastLogged = fmt;
        L3DDiagLog(@"PtCoreObjC setStereoFmt:%d", fmt);
    }
    if (orig_ptSetStereoFmt) {
        ((void (*)(id, SEL, int))orig_ptSetStereoFmt)(self, _cmd, fmt);
    }
}

// Exact verified ABI from ptcore.framework:
// + (BOOL)drawFrame:(void *)renderer
//          withLeft:(float)left
//            bottom:(float)bottom
//             width:(float)width
//            height:(float)height
//       screenWidth:(float)screenWidth
//      screenHeight:(float)screenHeight
// renderPassDescriptor:(void *)rpdPtr
//          drawable:(void *)drawablePtr
// types='B64@0:8^v16f24f28f32f36f40f44^v48^v56'
static BOOL swizzled_ptDrawFrame(id self,
                                 SEL _cmd,
                                 void *renderer,
                                 float left,
                                 float bottom,
                                 float width,
                                 float height,
                                 float screenWidth,
                                 float screenHeight,
                                 void *rpdPtr,
                                 void *drawablePtr) {
    id<CAMetalDrawable> drawable = drawablePtr ? (__bridge id<CAMetalDrawable>)drawablePtr : nil;
    MTLRenderPassDescriptor *rpd = rpdPtr ? (__bridge MTLRenderPassDescriptor *)rpdPtr : nil;

    if (drawable && [drawable.layer isKindOfClass:[CAMetalLayer class]]) {
        L3DMarkOwnMetalLayer(drawable.layer);
    }

    if (renderer && drawable && rpd && [L3DEngine shared].isActive) {
        id<MTLTexture> mediaTex = nil;
        NSValue *key = [NSValue valueWithPointer:renderer];
        [gPtLock lock];
        mediaTex = gPtMediaTextures[key];
        [gPtLock unlock];

        if (mediaTex && mediaTex.width >= 16 && mediaTex.height >= 16) {
            CGFloat drawW = (CGFloat)drawable.texture.width;
            CGFloat drawH = (CGFloat)drawable.texture.height;
            CGFloat viewX = (width >= 2.0f) ? (CGFloat)left : 0.0;
            CGFloat viewW = (width >= 2.0f) ? (CGFloat)width : drawW;
            CGFloat viewH = (height >= 2.0f) ? (CGFloat)height : drawH;
            CGFloat refH = (screenHeight >= 2.0f) ? (CGFloat)screenHeight : drawH;
            CGFloat viewY = (height >= 2.0f) ? MAX(0.0, refH - ((CGFloat)bottom + viewH)) : 0.0;

            // Freeze fix: if drawable or viewport size shifts (rotation/UI layout change),
            // pause 3D synthesis briefly and let native PtCore draw 2D until settled.
            CGRect curGeom = CGRectMake(drawW, drawH, viewW, viewH);
            BOOL geomChanged = NO;
            [gPtLock lock];
            NSValue *prevGeomVal = gPtLastDrawSizes[key];
            if (prevGeomVal) {
                CGRect prevGeom = prevGeomVal.CGRectValue;
                if (fabs(prevGeom.origin.x - drawW) > 8.0 ||
                    fabs(prevGeom.origin.y - drawH) > 8.0 ||
                    fabs(prevGeom.size.width - viewW) > 8.0 ||
                    fabs(prevGeom.size.height - viewH) > 8.0) {
                    geomChanged = YES;
                }
            }
            gPtLastDrawSizes[key] = [NSValue valueWithCGRect:curGeom];
            [gPtLock unlock];

            if (geomChanged) {
                [[L3DEngine shared] pauseSynthesisTemporarilyForReason:@"PtCoreSizeChanged" resumeDelay:0.30];
                if (orig_ptDrawFrame) {
                    return ((BOOL (*)(id, SEL, void *, float, float, float, float, float, float, void *, void *))orig_ptDrawFrame)(
                        self, _cmd, renderer, left, bottom, width, height, screenWidth, screenHeight, rpdPtr, drawablePtr
                    );
                }
                return NO;
            }

            static int ptLogCnt = 0;
            if (ptLogCnt++ < 5) {
                L3DDiagLog(@"PtCoreHook drawFrame: tex=%lux%lu rect=(%.0f,%.0f,%.0fx%.0f) scr=%.0fx%.0f drw=%lux%lu",
                           (unsigned long)mediaTex.width, (unsigned long)mediaTex.height,
                           left, bottom, width, height, screenWidth, screenHeight,
                           (unsigned long)drawable.texture.width, (unsigned long)drawable.texture.height);
            }

            CGRect viewRectPx = CGRectMake(viewX, viewY, viewW, viewH);
            BOOL isLandscape = L3DCurrentScreenIsLandscape(
                (screenWidth >= 2.0f) ? (CGFloat)screenWidth : drawW,
                (screenHeight >= 2.0f) ? (CGFloat)screenHeight : drawH
            );

            // Ensure clean black letterbox margins when rendering via S3dapi
            if (rpd.colorAttachments[0].texture == nil) {
                rpd.colorAttachments[0].texture = drawable.texture;
            }
            rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
            rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
            rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

            BOOL ok = [[L3DEngine shared] renderTexture:mediaTex
                                             toDrawable:drawable
                                   renderPassDescriptor:rpd
                                             viewRectPx:viewRectPx
                                            isLandscape:isLandscape
                                         overrideSource:[L3DEngine shared].sourceFormat
                                           forCalibMode:NO
                                                backend:@"PtCore"];
            if (ok) {
                return YES;
            }
        }
    }

    if (orig_ptDrawFrame) {
        return ((BOOL (*)(id, SEL, void *, float, float, float, float, float, float, void *, void *))orig_ptDrawFrame)(
            self, _cmd, renderer, left, bottom, width, height, screenWidth, screenHeight, rpdPtr, drawablePtr
        );
    }
    return NO;
}

static void L3DTryInstallPtCoreHooksNow(void) {
    if (gPtHooksInstalled) return;
    Class cls = NSClassFromString(@"PtCoreObjC");
    if (!cls) return;

    gPtHooksInstalled = YES;
    Class metaCls = object_getClass(cls);

    SEL selUpdate = NSSelectorFromString(@"updateMediaTexture::");
    Method mUpdate = class_getClassMethod(cls, selUpdate);
    if (mUpdate) {
        orig_ptUpdateMediaTexture = method_setImplementation(mUpdate, (IMP)swizzled_ptUpdateMediaTexture);
    }

    SEL selClean = NSSelectorFromString(@"cleanupRenderer:");
    Method mClean = class_getClassMethod(cls, selClean);
    if (mClean) {
        orig_ptCleanupRenderer = method_setImplementation(mClean, (IMP)swizzled_ptCleanupRenderer);
    }

    SEL selDraw = NSSelectorFromString(@"drawFrame:withLeft:bottom:width:height:screenWidth:screenHeight:renderPassDescriptor:drawable:");
    Method mDraw = class_getClassMethod(cls, selDraw);
    if (mDraw) {
        orig_ptDrawFrame = method_setImplementation(mDraw, (IMP)swizzled_ptDrawFrame);
    }

    SEL selForce = NSSelectorFromString(@"setForceMode:");
    Method mForce = class_getClassMethod(cls, selForce);
    if (mForce) {
        orig_ptSetForceMode = method_setImplementation(mForce, (IMP)swizzled_ptSetForceMode);
    }

    SEL selFmt = NSSelectorFromString(@"setStereoFmt:");
    Method mFmt = class_getClassMethod(cls, selFmt);
    if (mFmt) {
        orig_ptSetStereoFmt = method_setImplementation(mFmt, (IMP)swizzled_ptSetStereoFmt);
    }

    (void)metaCls;
    L3DDiagLog(@"PtCoreHook installed on PtCoreObjC (update=%d draw=%d clean=%d)",
               (orig_ptUpdateMediaTexture != NULL),
               (orig_ptDrawFrame != NULL),
               (orig_ptCleanupRenderer != NULL));
}

void L3DInstallPtCoreHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gPtMediaTextures = [NSMutableDictionary dictionary];
        gPtLastDrawSizes = [NSMutableDictionary dictionary];
        gPtLock = [[NSLock alloc] init];
        L3DTryInstallPtCoreHooksNow();
        // Retry once after app launch in case ptcore.framework is dynamically loaded later
        if (!gPtHooksInstalled) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                L3DTryInstallPtCoreHooksNow();
            });
        }
    });
}
