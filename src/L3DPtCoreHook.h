#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Installs seamless rendering integration into third-party ptcore.framework
// apps (e.g. com.zj.live3d) by intercepting PtCoreObjC media textures and drawFrame calls.
// Automatically no-ops in apps that do not link ptcore.framework.
void L3DInstallPtCoreHooks(void);

// Thread-local reentrancy guard when Live3D itself drives PtCoreObjC for 深AI幻境 film rendering.
void L3DSetInLive3DPtCoreRender(BOOL inRender);

NS_ASSUME_NONNULL_END
