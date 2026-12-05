#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 1:1 Official Manual Calibration V2 (Landscape, TDHandAdjust1ViewV2 notice + 3-step TDHandAdjust2ViewV2)
@interface ProtoManualCalibVC : UIViewController
@property (nonatomic, copy, nullable) void (^onCompleted)(BOOL saved);
@end

// 1:1 Official Auto Calibration (AJAtViewController mirror calibration + official autoadjust_box.png guide)
@interface ProtoAutoCalibVC : UIViewController
@property (nonatomic, copy, nullable) void (^onCompleted)(BOOL saved);
@end

// 3D Dual-Shot Stereo Camera (capture left eye -> ghost alignment -> shift right -> capture right eye -> SBS 3D photo)
@interface Proto3DCameraVC : UIViewController
@property (nonatomic, copy, nullable) void (^onCapturedSBSImage)(UIImage * _Nullable sbsImage);
@end

NS_ASSUME_NONNULL_END
