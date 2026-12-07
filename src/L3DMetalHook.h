#pragma once

#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>

NS_ASSUME_NONNULL_BEGIN

// Marks a CAMetalLayer as owned by Live3D (e.g. video overlay or calibration view)
// so the Metal hook will never recursively intercept it.
void L3DMarkOwnMetalLayer(CAMetalLayer *layer);
BOOL L3DIsOwnMetalLayer(CAMetalLayer *layer);

// Installs CAMetalLayer & MTLCommandBuffer hooks for games, emulators, and Metal players.
void L3DInstallMetalHooks(void);

// Drains MetalHook's background 3D render queue before launching calibration.
void L3DDrainMetalHookQueue(void (^completion)(void));

// Returns YES if any hooked Metal CAMetalLayer is currently visible on screen.
BOOL L3DHasVisibleMetalSurface(void);

NS_ASSUME_NONNULL_END
