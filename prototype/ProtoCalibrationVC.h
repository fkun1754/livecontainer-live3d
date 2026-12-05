#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 1:1 Official Manual Calibration V2 (TDHandAdjustVCV2 + TDHandAdjust2ViewV2)
@interface ProtoManualCalibVC : UIViewController
@property (nonatomic, copy, nullable) void (^onCompleted)(BOOL saved);
@end

// 1:1 Official Auto Calibration (TDAutoAdjustVC + AJAtViewController)
@interface ProtoAutoCalibVC : UIViewController
@property (nonatomic, copy, nullable) void (^onCompleted)(BOOL saved);
@end

NS_ASSUME_NONNULL_END
