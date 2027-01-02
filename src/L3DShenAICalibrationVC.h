#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Native manual optical calibration for 深AI幻境 (ptcore.framework):
// Drives an isolated PtCoreObjC Metal renderer with Red/Green fringes, Red/Blue OLED check,
// and a procedural SBS 3D preview texture, saving to Live3DConfig/ptcore_params.json.
@interface L3DShenAIManualCalibVC : UIViewController
@property (nonatomic, copy, nullable) void (^onFinished)(BOOL saved);
@end

// Offline two-stage mirror-box auto calibration for 深AI幻境 (ptcore.framework):
// Stage 1: Full-screen ChArUco chessboard + front-camera pose/homography (calibCameraWithJpeg:length:dx:dy:)
// Stage 2: 16-frame Red/Green fringe sweep + Ceres grating fit (calibStereoIndex:/calibStereoPush:/calibStereo)
@interface L3DShenAIAutoCalibVC : UIViewController
@property (nonatomic, copy, nullable) void (^onFinished)(BOOL saved);
@end

NS_ASSUME_NONNULL_END
