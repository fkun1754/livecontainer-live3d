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
@property (nonatomic, assign) float offsetX;
@property (nonatomic, assign) int depthStrength; // 1..20, maps to setDepthDisCount:

@property (nonatomic, readonly) BOOL isActive;
@property (nonatomic, readonly) BOOL isS3DReady;
@property (nonatomic, readonly) int eyeTrackStatus; // 0=off/not found, >0=locked/distance
@property (nonatomic, readonly, nullable) NSString *lastErrorMessage;

// Ensure MS3DApi is initialized for the given Metal device (safe to call repeatedly)
- (BOOL)ensureInitializedWithDevice:(id<MTLDevice>)device;

// Render an input MTLTexture into a CAMetalDrawable using S3dapi's Metal 3D pipeline.
// Returns YES on success.
- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
            overrideMode:(L3DInputMode)overrideMode;

// Convenience using current inputMode
- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor;

// Calibration getters/setters (proxied to MS3DApi)
- (double)userMove;
- (void)setUserMove:(double)val;

- (double)userRotate;
- (double)userRotateStep;
- (void)setUserRotate:(double)val;

- (double)userWpFix;
- (double)userWpFixStep;
- (void)setUserWpFix:(double)val;

- (double)userDFix;
- (double)userDFixStep;
- (void)setUserDFix:(double)val;

- (double)handADCotFix;
- (void)setHandADCotFix:(double)val;

- (void)saveCalibration;
- (void)resetCalibration;

- (void)saveSharedPreferences;
- (void)reloadSharedPreferences;

@end

NS_ASSUME_NONNULL_END
