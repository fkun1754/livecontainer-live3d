#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, L3DDepthLoadState) {
    L3DDepthLoadStateUnloaded = 0,
    L3DDepthLoadStateLoading  = 1,
    L3DDepthLoadStateReady    = 2,
    L3DDepthLoadStateFailed   = 3,
};

@interface L3DDepthEngine : NSObject

+ (instancetype)shared;

// Explicit tri-state (+ Unloaded) load status for ANE depth model
@property (nonatomic, readonly) L3DDepthLoadState loadState;
// Returns YES when DepthAnythingV2Small.mlmodelc is loaded and ready for ANE inference
@property (nonatomic, readonly) BOOL isReady;
// Returns YES if DepthAnythingV2Small.mlmodelc exists on disk (even before lazy load completes)
@property (nonatomic, readonly) BOOL isModelInstalled;
@property (nonatomic, readonly) float depthFPS;
@property (nonatomic, readonly) NSInteger modelInputWidth;
@property (nonatomic, readonly) NSInteger modelInputHeight;
@property (nonatomic, readonly, copy) NSString *engineStatusName;

// Lazily loads DepthAnythingV2Small.mlmodelc + compiles Metal compute shaders on background queue
- (void)prepareWithDevice:(id<MTLDevice>)device;

// Resets temporal smoothing history (call on scene/window resize, orientation change, or 2D->3D restart)
- (void)resetTemporalHistory;

// Drains pending async ANE inference work (safe before calibration or shutdown)
- (void)drainAsyncWithCompletion:(void (^)(void))completion;

// Generates a Side-by-Side (SBS) stereo MTLTexture from a 2D inputTexture using:
//  1) Async CoreML Depth Anything V2-Small inference on Apple Neural Engine (518x294 or model native res)
//  2) Motion/edge-aware temporal smoothing filter + robust percentile EMA (zero depth flicker!)
//  3) GPU DIBR stereo warp with zero-cost optional left/right eye swap
// Returns nil if model is not ready yet (caller falls back to official S3dapi 2D->3D).
- (nullable id<MTLTexture>)synthesizeSBSTextureFromInput:(id<MTLTexture>)inputTexture
                                                  device:(id<MTLDevice>)device
                                                swapEyes:(BOOL)swapEyes
                                                plusMode:(BOOL)plusMode
                                           depthStrength:(float)depthStrength
                                         brightnessBoost:(float)brightnessBoost;

@end

NS_ASSUME_NONNULL_END
