#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Fullscreen 1:1 native-scale lenticular 3D calibration view controller.
// Renders official test patterns (adjust00..06 / newredblue) through MS3DApi and
// persists calibration into LiveContainer's shared config directory.
@interface L3DCalibrationVC : UIViewController
@end

NS_ASSUME_NONNULL_END
