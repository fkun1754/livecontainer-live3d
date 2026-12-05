#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, L3DInputMode) {
    L3DInputModeOff = 0,     // 2D passthrough (disabled)
    L3DInputMode2Dto3D = 1,  // AI 2D -> 3D (S3dapi inTextureType = 0)
    L3DInputModeSBS = 2,     // Side-by-Side Left/Right 3D (S3dapi inTextureType = 1)
    L3DInputModeTB = 3,      // Top-Bottom 3D (S3dapi inTextureType = 2)
};

typedef NS_ENUM(NSInteger, L3DScaleMode) {
    L3DScaleModeFit = 0,
    L3DScaleModeFill = 1,
    L3DScaleModeFull = 2,
};

extern NSNotificationName const L3DEngineStateDidChangeNotification;

@interface L3DEngine : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) L3DInputMode inputMode;
@property (nonatomic, assign) L3DScaleMode scaleMode;
@property (nonatomic, assign) BOOL eyeTrackingEnabled;
@property (nonatomic, assign) BOOL plusModeEnabled;
@property (nonatomic, assign) BOOL flipX;

@property (nonatomic, readonly) BOOL isActive;
@property (nonatomic, readonly) BOOL isS3DReady;
@property (nonatomic, readonly) BOOL isCalibrated;
@property (nonatomic, readonly) int eyeTrackStatus;
@property (nonatomic, readonly, nullable) NSString *lastErrorMessage;
@property (nonatomic, readonly, copy) NSString *lastRenderBackend;
@property (nonatomic, readonly) NSUInteger renderedFrameCount;

// Ensure MS3DApi is initialized for the given Metal device
- (BOOL)ensureInitializedWithDevice:(id<MTLDevice>)device;

// Reload S3D parameters after calibration or 3DFan sync
- (void)reloadAfterCalibrationSync;

// Render an input MTLTexture into a CAMetalDrawable using S3dapi's Metal 3D pipeline.
- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
         overrideMode:(L3DInputMode)overrideMode
              backend:(NSString *)backendName;

- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
              backend:(NSString *)backendName;

// Official Manual Calibration (matching TDHandAdjustVCV2)
- (void)beginManualAdjustStep:(int)step; // 1=slanted stripes (rotate), 2=fine stripes (cot), 0=normal/step3 red-blue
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

// Apply calibration params string received from 3DFan (tdconnect://)
- (BOOL)apply3DFanParamsString:(NSString *)paramsStr;
- (nullable NSString *)exportCurrentParamsString;
- (BOOL)trySyncFromCloudOrLocal;

- (void)saveSharedPreferences;
- (void)reloadSharedPreferences;

@end

NS_ASSUME_NONNULL_END
