#import <Foundation/Foundation.h>
#import "L3DPathAndHooks.h"
#import "L3DMetalHook.h"
#import "L3DVideoHook.h"
#import "L3DPtCoreHook.h"
#import "L3DConnectSync.h"
#import "L3DFloatingUI.h"

__attribute__((constructor))
static void Live3DEntryInit(void) {
    @autoreleasepool {
        NSLog(@"[Live3D] Initializing LiveContainer 3D Tweak (Route B: S3dapi.framework)");
        L3DInstallConnectSyncHooks();
        if ([[NSBundle mainBundle].bundleIdentifier isEqualToString:@"com.zj.live3d"]) {
            L3DInstallPtCoreHooks();
        }
        L3DInstallMetalHooks();
        L3DInstallVideoHooks();
        [[L3DFloatingUI shared] install];
    }
}
