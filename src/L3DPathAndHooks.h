#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Returns the directory containing Live3D.dylib (e.g. .../Documents/Tweaks/Live3D)
NSString *L3DGetTweakRootDir(void);

// Returns the directory containing Live3DResources (S3dapi.framework, v3dstar.metallib, models, adjust images)
NSString *L3DGetResourceDir(void);

// Returns the shared config directory across all LiveContainer guest apps
NSString *L3DGetSharedConfigDir(void);

// Dynamically loads S3dapi.framework/S3dapi with RTLD_LAZY | RTLD_LOCAL and installs
// NSBundle + S3DUtil + BundleID spoof hooks. Returns YES if S3dapi is ready.
BOOL L3DLoadS3DApiAndInstallResourceHooks(void);

// Dynamically loads FaceMeshIOSLib.framework + ptcore.framework (深AI幻境). Returns YES if PtCoreObjC is ready.
BOOL L3DLoadPtCoreFramework(void);

// Returns the runtime Class object for MS3DApi (or nil if not loaded)
Class _Nullable L3DGetMS3DApiClass(void);

// Returns the runtime Class object for S3DUtil (or nil if not loaded)
Class _Nullable L3DGetS3DUtilClass(void);

// Returns the runtime Class object for PtCoreObjC (or nil if not loaded)
Class _Nullable L3DGetPtCoreObjCClass(void);

// Syncs 深AI幻境 (com.zj.live3d) calibration JSON from LiveContainer Data/Application/*/Library/Preferences/com.zj.live3d.plist
// into Live3DConfig/ptcore_params.json. Returns the synced JSON string on success.
NSString * _Nullable L3DSyncShenAIParamsFromLiveContainer(NSString * _Nullable * _Nullable outSourceInfo);

// Thread-local flag to spoof CFBundleIdentifier -> @"com.vstar3d.ddd" while S3dapi initializes
void L3DSetSpoofBundleIDOnCurrentThread(BOOL spoof);

// Helper to resolve a file inside Live3DResources (or TDBundle.bundle)
NSString * _Nullable L3DPathForResourceFile(NSString *filename);

// Appends a diagnostic log line to Live3DConfig/live3d_diag.log (readable over USB!)
void L3DDiagLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);

NS_ASSUME_NONNULL_END
