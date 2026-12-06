#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Installs seamless S3dapi (Lititong) rendering integration into third-party ptcore.framework
// apps (e.g. com.zj.live3d) by intercepting PtCoreObjC media textures and drawFrame calls.
// Automatically no-ops in apps that do not link ptcore.framework.
void L3DInstallPtCoreHooks(void);

NS_ASSUME_NONNULL_END
