#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Installs UIApplicationDelegate / UISceneDelegate openURL hooks to intercept
// calibration parameters returned by 3DFan (tdconnect://getConfig).
void L3DInstallConnectSyncHooks(void);

// Launches 3DFan (tdconnect://getConfig) to read calibration parameters directly
// without recalibrating. Falls back to cloud/Keychain check if available.
void L3DRequest3DFanSync(UIViewController *presenter);

// Temporarily forces LandscapeRight orientation at the UIApplicationDelegate level
// during official 3D calibration (even in portrait-locked apps).
void L3DSetForceLandscapeForCalibration(BOOL forceLandscape);

NS_ASSUME_NONNULL_END
