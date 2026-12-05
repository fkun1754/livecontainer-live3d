#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

// Reconstructed ObjC interface matching S3dapi.framework (com.vstar3d.ddd 3.5.44).
// S3dapi.framework is loaded dynamically at runtime via dlopen(..., RTLD_LAZY | RTLD_LOCAL)
// to avoid @rpath failures and prevent OpenCV/TFLite C++ symbol collisions with guest apps.

@protocol L3DMS3DApiProtocol <NSObject>
@optional
- (int)InitMetal:(id<MTLDevice>)device;
- (int)InitMetalWithDebug:(id<MTLDevice>)device;
- (int)InitMetalWithDebug:(id<MTLDevice>)device uuid:(NSString *)uuid;
- (int)InitMetalWithUUID:(id<MTLDevice>)device uuid:(NSString *)uuid;
- (int)initS3DParam:(BOOL)isDebug;
- (int)shutDown;

- (void)setDrawable:(id<CAMetalDrawable>)drawable renderPassDescriptor:(MTLRenderPassDescriptor *)rpd;
- (int)SetTextureOutput:(int)outType;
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
- (id<MTLTexture>)GetOutTextureId;
- (void)CaleDepth:(id<MTLTexture>)texture;
- (void)setDepthDisCount:(int)count;
- (void)setImageRotate:(int)rotate;

// Eye tracking
- (void)openDetectEyes;
- (void)closeDetectEyes;
- (int)SetEyesStatusCallback:(void (^)(int status))callback;
- (void)setMainView:(UIView *)view;

// Calibration & 3D tuning
- (void)setOffsetXValue:(float)offsetX;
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

- (double)getLcdLineWidth;
- (double)getLcdD;
- (double)getLcdWp;
- (double)getLcdCurrL;

- (void)setReset;
- (void)setSave;

// Class methods
+ (BOOL)checkADJustData;
+ (NSString *)getParams;
+ (int)flushParams:(NSString *)params;
+ (NSString *)getVer;
+ (NSString *)getUUID;
@end

@protocol L3DS3DUtilProtocol <NSObject>
@optional
+ (NSString *)getDeviceName;
+ (BOOL)isSupportDevice;
+ (NSString *)getConfigPath;
+ (NSString *)getKeyChainUUID;
@end
