#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Minimal 1:1 ObjC bridge matching official S3dapi.framework (com.vstar3d.ddd 3.5.44)
@protocol ProtoMS3DApi <NSObject>
@optional
- (int)InitMetal:(id<MTLDevice>)device;
- (int)InitMetalWithUUID:(id<MTLDevice>)device uuid:(NSString *)uuid;
- (int)InitMetalWithDebug:(id<MTLDevice>)device uuid:(NSString *)uuid;
- (int)initS3DParam:(BOOL)isDebug;
- (int)shutDown;

- (void)setDrawable:(nullable id<CAMetalDrawable>)drawable
renderPassDescriptor:(nullable MTLRenderPassDescriptor *)rpd;

- (int)SetTextureMixParam:(int)flipX
             texturewidth:(int)texW
            textureHeight:(int)texH
           outTextureType:(int)outType
             displaywidth:(int)dispW
            displayHeight:(int)dispH
             outscaleType:(int)scaleType
              orientation:(int)orientation
         colorPixelFormat:(MTLPixelFormat)pixelFormat;

- (int)RenderByTextureId:(id<MTLTexture>)texture
           inTextureType:(int)inType
                   viewX:(int)viewX
                   viewY:(int)viewY
                   viewW:(int)viewW
                   viewH:(int)viewH;

- (void)openDetectEyes;
- (void)closeDetectEyes;
- (int)SetEyesStatusCallback:(void (^)(int status))callback;

- (void)setPlusMode:(BOOL)enabled;
- (BOOL)getPlusMode;

- (void)handAdjust:(int)mode;
- (nullable id<MTLTexture>)setHandADImagePath:(NSString *)path mtkDevice:(id<MTLDevice>)device;
- (double)getUserRotate;
- (double)getUserRotateStep;
- (void)setUserRotate:(double)val;
- (double)getHandADCotFix;
- (void)setHandADCotFix:(double)val;
- (double)getUserMove;
- (void)setUserMove:(double)val;
- (void)handADSave;
- (void)setSave;
- (void)setReset;

- (int)AutoAdjustInit:(UIView *)view;
- (int)AutoAdjustProcess:(UIImage *)image;

+ (BOOL)checkADJustData;
+ (nullable NSString *)getParams;
+ (int)flushParams:(NSString *)params;
+ (nullable NSString *)getVer;
+ (nullable NSString *)getUUID;
@end

// Dynamically loads S3dapi.framework from mainBundle/Frameworks/S3dapi.framework/S3dapi
BOOL ProtoLoadS3DApi(void);
Class _Nullable ProtoGetMS3DApiClass(void);

// Thread-local CFBundleIdentifier spoof -> com.vstar3d.ddd during S3dapi init/sync calls
void ProtoSetSpoofBundleID(BOOL spoof);

// Reads activated UUID from Documents/showpara.json or Documents/para.json (or returns nil)
NSString * _Nullable ProtoReadSavedUUID(void);

// Finds a bundled resource inside mainBundle or mainBundle/TDBundle.bundle
NSString * _Nullable ProtoPathForBundleResource(NSString *filename);

// App-wide Documents config directory (official S3dapi default!)
NSString *ProtoDocumentsDir(void);

NS_ASSUME_NONNULL_END
