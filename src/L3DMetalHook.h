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

NS_ASSUME_NONNULL_END
