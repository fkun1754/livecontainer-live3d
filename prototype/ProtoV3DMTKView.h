#pragma once

#import "ProtoS3DCore.h"
#import <CoreVideo/CoreVideo.h>
#import <MetalKit/MetalKit.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 1:1 clean-room port of official 3DFan V3DMTKView (verified from Runner disassembly)
@interface ProtoV3DMTKView : UIView <MTKViewDelegate>

@property (nonatomic, strong, readonly) MTKView *mtkView;
@property (nonatomic, strong, readonly, nullable) id<ProtoMS3DApi> s3dapi;

// Official V3DMTKView parameters:
// outTextureType: 0 = 3D interlace output, 1 = 2D passthrough
@property (nonatomic, assign) int outTextureType;
// inTextureType:  0 = 2D (AI 2D->3D), 1 = 3D Left-Right (SBS), 2 = 3D Top-Bottom (TB)
@property (nonatomic, assign) int inTextureType;
// outscaleType:   0 = Standard (Fit), 1 = Fill, 2 = Full Width
@property (nonatomic, assign) int outscaleType;
// orientation:    0 = Landscape, 1 = Portrait
@property (nonatomic, assign) int s3dOrientation;

@property (nonatomic, assign) BOOL plusModeEnabled;
@property (nonatomic, assign) BOOL eyeTrackingEnabled;

@property (nonatomic, readonly) int eyeDistanceMM;
@property (nonatomic, readonly) float renderFPS;
@property (nonatomic, readonly) int initReturnCode;
@property (nonatomic, readonly, copy) NSString *debugSummary;
@property (nonatomic, copy, nullable) void (^onEyeStatusChanged)(int distanceMM);

- (instancetype)initWithFrame:(CGRect)frame isManualCalibration:(BOOL)isManualCalibration;

// Feed media sources (1:1 with official V3DMTKView)
- (void)setupVideo:(CVPixelBufferRef)pixelBuffer;
- (void)showImage:(UIImage *)image;
- (void)setHandADImagePath:(NSString *)imagePath;
- (void)reloadCalibrationParams;
- (void)updateS3DParams;
- (void)shutdown;

@end

NS_ASSUME_NONNULL_END
