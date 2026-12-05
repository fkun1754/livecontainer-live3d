#pragma once

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Full 1:1 ObjC bridge matching official S3dapi.framework (com.vstar3d.ddd 3.5.44)
// All ARM64 ABI parameter types verified from S3dapi Mach-O ObjC method type encodings.
@protocol ProtoMS3DApi <NSObject>
@optional
// Lifecycle & Init
- (int)InitMetal:(id<MTLDevice>)device;
- (int)InitMetalWithUUID:(id<MTLDevice>)device uuid:(NSString *)uuid;
- (int)InitMetalWithDebug:(id<MTLDevice>)device uuid:(NSString *)uuid;
- (int)initS3DParam:(BOOL)isDebug;
- (int)shutDown;

// Metal Rendering
- (void)setDrawable:(nullable id<CAMetalDrawable>)drawable
renderPassDescriptor:(nullable MTLRenderPassDescriptor *)rpd;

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

- (int)RenderByTextureId:(id<MTLTexture>)texture
           inTextureType:(int)inType
                   viewX:(int)viewX
                   viewY:(int)viewY
                   viewW:(int)viewW
                   viewH:(int)viewH;
- (nullable id<MTLTexture>)GetOutTextureId;

// VR Panorama, Zoom, Pan, Rotate, AI Depth, Screenshot
- (void)swipeGesture:(float)ratioX ratioY:(float)ratioY fov:(float)fov;
- (void)setScaleFactor:(float)scale scaleCenterX:(float)cx scaleCenterY:(float)cy;
- (void)setScaleSwipeOffSet:(float)dx offsetY:(float)dy;
- (void)setImageRotate:(int)rotate;
- (void)setDepthDisCount:(int)discount;
- (void)setOffsetXValue:(float)offsetX;
- (nullable UIImage *)getVideoShotImage;

// Eye Tracking
- (void)openDetectEyes;
- (void)closeDetectEyes;
- (int)SetEyesStatusCallback:(void (^)(int status))callback;

// 3D Enhancement Mode
- (void)setPlusMode:(BOOL)enabled;
- (BOOL)getPlusMode;

// Manual Calibration V2 & Optical Parameter Read/Write
- (void)handAdjust:(int)mode;
- (nullable id<MTLTexture>)setHandADImagePath:(NSString *)path mtkDevice:(id<MTLDevice>)device;
- (double)getUserRotate;
- (double)getUserRotateStep;
- (void)setUserRotate:(double)val;
- (double)getHandADCotFix;
- (void)setHandADCotFix:(double)val;
- (double)getUserMove;
- (double)GetSaveUserMove;
- (void)setUserMove:(double)val;
- (double)getUserWpFix;
- (double)getUserWpFixStep;
- (void)setUserWpFix:(double)val;
- (double)getUserDFix;
- (double)getUserDFixStep;
- (void)setUserDFix:(double)val;
- (void)handADSave;
- (void)setSave;
- (void)setReset;

// Read-only Optical Lenticular Screen Parameters
- (double)getLcdCurrL;
- (double)getLcdBestL;
- (double)getLcdCotA;
- (double)getLcdCotB;
- (double)getLcdD;
- (double)getLcdWp;
- (double)getLcdLineWidth;
- (double)getLcdCover;

// Auto Calibration (Mirror)
- (int)AutoAdjustInit:(UIView *)view;
- (int)AutoAdjustProcess:(UIImage *)image;

// Class-level Calibration Config Sync & Inspection
+ (BOOL)checkADJustData;
+ (nullable NSString *)getParams;
+ (int)flushParams:(NSString *)params;
+ (nullable NSString *)getVer;
+ (nullable NSString *)getUUID;
@end

@protocol ProtoS3DUtil <NSObject>
@optional
+ (nullable NSString *)getDeviceName;
+ (BOOL)isSupportDevice;
+ (nullable NSString *)getConfigPath;
+ (BOOL)is3DImage:(UIImage *)image;
+ (BOOL)is3DPixelBuffer:(CVPixelBufferRef)pixelBuffer;
@end

// Dynamically loads S3dapi.framework from mainBundle/Frameworks/S3dapi.framework/S3dapi
BOOL ProtoLoadS3DApi(void);
Class _Nullable ProtoGetMS3DApiClass(void);
Class _Nullable ProtoGetS3DUtilClass(void);

// Thread-local CFBundleIdentifier spoof -> com.vstar3d.ddd during S3dapi init/sync calls
void ProtoSetSpoofBundleID(BOOL spoof);

// Reads activated UUID from Documents/showpara.json or Documents/para.json (or returns nil)
NSString * _Nullable ProtoReadSavedUUID(void);

// Finds a bundled resource inside mainBundle or mainBundle/TDBundle.bundle
NSString * _Nullable ProtoPathForBundleResource(NSString *filename);

// App-wide Documents config directory (official S3dapi default!)
NSString *ProtoDocumentsDir(void);

// Export/Import calibration payload using official +[MS3DApi getParams] / +[MS3DApi flushParams:]
NSString * _Nullable ProtoExportCalibrationParams(void);
int ProtoImportCalibrationParams(NSString *payload);

NS_ASSUME_NONNULL_END
