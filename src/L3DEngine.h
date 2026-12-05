#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Matches official 3DFan TDPlayModel.source_format -> MS3DApi inTextureType
typedef NS_ENUM(NSInteger, L3DSourceFormat) {
    L3DSourceFormat2D = 0,     // 2D片源 (AI 2D->3D, inTextureType = 0)
    L3DSourceFormatLR = 1,     // 3D左右 (SBS, inTextureType = 1)
    L3DSourceFormatTB = 2,     // 3D上下 (TB, inTextureType = 2)
};

// Matches official 3DFan TDPlayModel.display_format
typedef NS_ENUM(NSInteger, L3DDisplayFormat) {
    L3DDisplayFormat2D = 0,    // 2D 显示 (关闭3D叠加)
    L3DDisplayFormat3D = 1,    // 3D 显示 (裸眼3D合成)
};

// Matches official 3DFan TDPlayModel.display_scale -> SetTextureMixParam outscaleType
typedef NS_ENUM(NSInteger, L3DScaleMode) {
    L3DScaleModeStandard = 0,  // 标准 (Fit)
    L3DScaleModeFill = 1,      // 满屏 (Fill)
    L3DScaleModeFullWidth = 2, // 全宽 (Full Width)
};

extern NSNotificationName const L3DEngineStateDidChangeNotification;

@interface L3DEngine : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) L3DDisplayFormat displayFormat;
@property (nonatomic, assign) L3DSourceFormat sourceFormat;
@property (nonatomic, assign) L3DScaleMode scaleMode;
@property (nonatomic, assign) BOOL eyeTrackingEnabled;
@property (nonatomic, assign) BOOL plusModeEnabled;

// When YES, normal app video/game hooks pause S3dapi rendering so calibration has exclusive access
@property (nonatomic, assign) BOOL isCalibrating;

@property (nonatomic, readonly) BOOL isActive;
@property (nonatomic, readonly) BOOL isS3DReady;
@property (nonatomic, readonly) BOOL isCalibrated;
@property (nonatomic, readonly) int eyeTrackStatus; // <=0 not locked, >0 distance in mm
@property (nonatomic, readonly, nullable) NSString *lastErrorMessage;
@property (nonatomic, readonly, copy) NSString *lastRenderBackend;
@property (nonatomic, readonly) NSUInteger renderedFrameCount;

- (BOOL)ensureInitializedWithDevice:(id<MTLDevice>)device;
- (void)reloadAfterCalibrationSync;

// Render an input BGRA8Unorm MTLTexture into a CAMetalDrawable using exact official V3DMTKView params:
// - displaywidth/displayHeight = full physical screen pixels (nativeBounds rotated to current orientation)
// - viewRectPx = exact physical pixel rect of the video/game view on screen
- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
           viewRectPx:(CGRect)viewRectPx
          isLandscape:(BOOL)isLandscape
       overrideSource:(L3DSourceFormat)sourceFmt
         forCalibMode:(BOOL)forCalibMode
              backend:(NSString *)backendName;

// Official Manual Calibration (matching TDHandAdjustVCV2)
- (void)beginManualAdjustStep:(int)step; // 1=step1 stripes, 2=step2 fine stripes, 0=step3/normal
- (nullable id<MTLTexture>)createHandAdjustTextureWithPath:(NSString *)imagePath device:(id<MTLDevice>)device;
- (double)userRotate;
- (double)userRotateStep;
- (void)setUserRotate:(double)val;

- (double)handADCotFix;
- (void)setHandADCotFix:(double)val;

- (double)userMove;
- (void)setUserMove:(double)val;

- (void)saveCalibration;
- (void)resetCalibration;

// Official Auto Calibration (mirror + front camera)
- (int)autoAdjustInitWithView:(UIView *)containerView;
- (int)autoAdjustProcessImage:(UIImage *)cameraImage;

// 3DFan parameter sync
- (BOOL)apply3DFanParamsString:(NSString *)paramsStr;
- (nullable NSString *)exportCurrentParamsString;
- (BOOL)trySyncFromCloudOrLocal;

- (void)saveSharedPreferences;
- (void)reloadSharedPreferences;

@end

NS_ASSUME_NONNULL_END
