#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Installs AVPlayerLayer & AVPlayer hooks for native iOS video apps.
void L3DInstallVideoHooks(void);

// Immediately hides all 3D CAMetalLayer overlays (passthrough native 2D during transitions/calibration).
void L3DHideAllVideoOverlays(void);

// Drains VideoToolbox decode queue & video Metal render queue before launching calibration.
void L3DDrainVideoHookQueues(void (^completion)(void));

// Returns YES if any tracked AVPlayer is actively playing (rate > 0.01).
BOOL L3DHasActivePlayingAVPlayer(void);

// Returns YES if any tracked AVPlayerLayer / AVSampleBufferDisplayLayer / CAEAGLLayer is visibly on screen.
BOOL L3DHasVisibleVideoSurface(void);

NS_ASSUME_NONNULL_END
