#pragma once

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

// Full 1:1 ObjC bridge matching official S3dapi.framework (com.vstar3d.ddd 3.5.44).
// All ARM64 ABI parameter types verified from S3dapi Mach-O ObjC method type encodings.

@protocol L3DMS3DApiProtocol <NSObject>
@optional
// Lifecycle & Init
- (int)InitMetal:(id<MTLDevice>)device;
- (int)InitMetalWithDebug:(id<MTLDevice>)device;
- (int)InitMetalWithDebug:(id<MTLDevice>)device uuid:(NSString *)uuid;
- (int)InitMetalWithUUID:(id<MTLDevice>)device uuid:(NSString *)uuid;
- (int)initS3DParam:(BOOL)isDebug;
- (int)shutDown;

// Metal Rendering
- (void)setDrawable:(nullable id<CAMetalDrawable>)drawable
renderPassDescriptor:(nullable MTLRenderPassDescriptor *)rpd;
- (int)SetTextureOutput:(int)outType;

- (int)SetTextureMixParam:(int)flipX
             texturewidth:(int)texW
            textureHeight:(int)texH
           outTextureType:(int)outType
             displaywidth:(int)dispW
            displayHeight:(int)dispH
             outscaleType:(int)scaleType
              orientation:(int)orientation;

- (int)SetTextureMixParam:(int)flipX
             texturewidth:(int)texW
            textureHeight:(int)texH
           outTextureType:(int)outType
             displaywidth:(int)dispW
            displayHeight:(int)dispH
             outscaleType:(int)scaleType
              orientation:(int)orientation
         colorPixelFormat:(MTLPixelFormat)pixelFormat;

- (int)RenderByTextureId:(id<MTLTexture>)texture inTextureType:(int)inType;
- (int)RenderByTextureId:(id<MTLTexture>)texture
           inTextureType:(int)inType
                   viewX:(int)viewX
                   viewY:(int)viewY
                   viewW:(int)viewW
                   viewH:(int)viewH;
- (nullable id<MTLTexture>)GetOutTextureId;
- (void)CaleDepth:(id<MTLTexture>)texture;

// VR Panorama, Zoom, Pan, Rotate, AI Depth, Screenshot
- (void)swipeGesture:(float)ratioX ratioY:(float)ratioY fov:(float)fov;
- (void)setScaleFactor:(float)scale scaleCenterX:(float)cx scaleCenterY:(float)cy;
- (void)setScaleSwipeOffSet:(float)dx offsetY:(float)dy;
- (void)setImageRotate:(int)rotate;
- (void)setDepthDisCount:(int)count;
- (void)setOffsetXValue:(float)offsetX;
- (nullable UIImage *)getVideoShotImage;

// Eye tracking
- (void)openDetectEyes;
- (void)closeDetectEyes;
- (int)SetEyesStatusCallback:(void (^)(int status))callback;
- (void)setMainView:(UIView *)view;

// Calibration & 3D tuning
- (void)setPlusMode:(BOOL)enabled;
- (BOOL)getPlusMode;

- (double)getUserMove;
- (void)setUserMove:(double)val;
- (double)GetSaveUserMove;

- (double)getUserRotate;
- (double)getUserRotateStep;
- (void)setUserRotate:(double)val;

- (double)getUserWpFix;
- (double)getUserWpFixStep;
- (void)setUserWpFix:(double)val;

- (double)getUserDFix;
- (double)getUserDFixStep;
- (void)setUserDFix:(double)val;

- (void)handAdjust:(int)mode;
- (nullable id<MTLTexture>)setHandADImagePath:(NSString *)path mtkDevice:(id<MTLDevice>)device;
- (double)getHandADCotFix;
- (void)setHandADCotFix:(double)val;
- (void)handADSave;

- (int)AutoAdjustInit:(UIView *)view;
- (int)AutoAdjustProcess:(UIImage *)image;

// Read-only Optical Lenticular Screen Parameters
- (double)getLcdCurrL;
- (double)getLcdBestL;
- (double)getLcdCotA;
- (double)getLcdCotB;
- (double)getLcdD;
- (double)getLcdWp;
- (double)getLcdLineWidth;
- (double)getLcdCover;

- (void)setReset;
- (void)setSave;

// Class methods
+ (BOOL)checkADJustData;
+ (nullable NSString *)getParams;
+ (int)flushParams:(NSString *)params;
+ (nullable NSString *)getVer;
+ (nullable NSString *)getUUID;
@end

@protocol L3DS3DUtilProtocol <NSObject>
@optional
+ (nullable NSString *)getDeviceName;
+ (BOOL)isSupportDevice;
+ (nullable NSString *)getConfigPath;
+ (nullable NSString *)getKeyChainUUID;
+ (BOOL)is3DImage:(UIImage *)image;
+ (BOOL)is3DPixelBuffer:(CVPixelBufferRef)pixelBuffer;
@end
