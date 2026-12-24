#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Installs the draggable floating "3D" pill button and 3-finger double-tap shortcut
// onto the active application key window.
@interface L3DFloatingUI : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)install;
- (void)showControlPanel;
- (nullable UIView *)keepAwakeHostView;
@end

NS_ASSUME_NONNULL_END
