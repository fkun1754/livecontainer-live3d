#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Direct factory constructors for 1:1 Official Auto (Mirror) & Manual (V2 3-Step) Calibration
UIViewController *L3DCreateAutoCalibrationVC(void);
UIViewController *L3DCreateManualCalibrationVC(void);

@interface L3DCalibrationVC : UIViewController
@end

NS_ASSUME_NONNULL_END
