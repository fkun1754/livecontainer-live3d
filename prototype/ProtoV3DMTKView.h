#pragma once

#import "ProtoS3DCore.h"
#import <CoreVideo/CoreVideo.h>
#import <MetalKit/MetalKit.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 1:1 clean-room port of official 3DFan V3DMTKView (verified from Runner + S3dapi disassembly)
@interface ProtoV3DMTKView : UIView <MTKViewDelegate>

@property (nonatomic, strong, readonly) MTKView *mtkView;
@property (nonatomic, strong, readonly, nullable) id<ProtoMS3DApi> s3dapi;

// Official V3DMTKView / S3dapi parameters:
// outTextureType: 0 = 3D interlace output, 1 = 2D passthrough
@property (nonatomic, assign) int outTextureType;
// inTextureType:
//   0 = 2D (AI 2D->3D)
//   1 = 3D Left-Right (SBS)
//   2 = 3D Top-Bottom (TB)
//   4 = VR 180° Top-Bottom
//   5 = VR 180° Left-Right
//   6 = VR 360° Top-Bottom
//   7 = VR 360° Left-Right
@property (nonatomic, assign) int inTextureType;
// outscaleType (verified from TDSettingView + MS3DApi::SetTextureMixParam):
//   0 = 满屏 (Fill)
//   1 = 标准 (Standard / Fit)
//   2 = 3D 全宽 (Full Width)
@property (nonatomic, assign) int outscaleType;
// orientation: 0 = Landscape, 1 = Portrait
@property (nonatomic, assign) int s3dOrientation;
// When YES, drawInMTKView will NOT auto-override s3dOrientation (used for self-test)
@property (nonatomic, assign) BOOL lockOrientationForTest;

@property (nonatomic, assign) BOOL plusModeEnabled;
@property (nonatomic, assign) BOOL eyeTrackingEnabled;
@property (nonatomic, assign) int imageRotate;      // 0 = normal, 1 = 90° rotated
@property (nonatomic, assign) int depthDiscount;    // 2D->3D AI depth interval (default 1)
@property (nonatomic, assign) float offsetXValue;   // 3D parallax offset (default 0.0)

// Panorama & Zoom state
@property (nonatomic, assign, readonly) float vrRatioX;
@property (nonatomic, assign, readonly) float vrRatioY;
@property (nonatomic, assign, readonly) float vrFov;
@property (nonatomic, assign, readonly) float zoomScale;

@property (nonatomic, readonly) int eyeDistanceMM;
@property (nonatomic, readonly) float renderFPS;
@property (nonatomic, readonly) int initReturnCode;
@property (nonatomic, readonly) int lastMixParamRet;
@property (nonatomic, readonly) int lastRenderRet;
@property (nonatomic, readonly, copy) NSString *debugSummary;
@property (nonatomic, copy, nullable) void (^onEyeStatusChanged)(int distanceMM);

- (instancetype)initWithFrame:(CGRect)frame isManualCalibration:(BOOL)isManualCalibration;

// Format queries (1:1 with V3DMTKView)
- (BOOL)is180Format;
- (BOOL)is360Format;
- (BOOL)isPanoramaFormat;
+ (NSString *)nameForInTextureType:(int)inType;

// Feed media sources (1:1 with official V3DMTKView)
- (void)setupVideo:(CVPixelBufferRef)pixelBuffer;
- (void)showImage:(UIImage *)image;
- (void)setHandADImagePath:(NSString *)imagePath;

// Auto-detect 2D vs 3D using official +[S3DUtil is3DImage:] / is3DPixelBuffer:
- (BOOL)detectIs3DImage:(UIImage *)image;
- (BOOL)detectIs3DPixelBuffer:(CVPixelBufferRef)pixelBuffer;

// VR Panorama & Zoom/Pan controls
- (void)operatePanoramaRatioX:(float)ratioX ratioY:(float)ratioY fov:(float)fov;
- (void)setZoomScale:(float)scale centerX:(float)cx centerY:(float)cy;
- (void)panZoomOffsetX:(float)dx offsetY:(float)dy;
- (void)resetViewTransform;

// 3D Screenshot (official -[MS3DApi getVideoShotImage] with MTKView fallback)
- (nullable UIImage *)capture3DScreenshot;

// Captures the ACTUAL rendered GPU pixels from the live MTKView drawable.texture (exact on-screen output!)
- (void)captureNextLiveFrameAfterFrames:(int)skipFrames completion:(void (^)(UIImage * _Nullable image, int dw, int dh, int viewW, int viewH))completion;

// Calibration & Optical Lab helpers
- (void)reloadCalibrationParams;
- (void)resetCalibrationToDefaults;
- (NSString *)opticalParamsReport;
- (void)updateS3DParams;
- (void)shutdown;

@end

NS_ASSUME_NONNULL_END
