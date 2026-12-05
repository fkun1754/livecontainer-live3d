#import <Foundation/Foundation.h>
#import "L3DPathAndHooks.h"
#import "L3DMetalHook.h"
#import "L3DVideoHook.h"
#import "L3DFloatingUI.h"

__attribute__((constructor))
static void Live3DEntryInit(void) {
    @autoreleasepool {
        NSLog(@"[Live3D] Initializing LiveContainer 3D Tweak (Route B: S3dapi.framework)");
        // Install resource hooks (S3dapi.framework itself is lazy-loaded via dlopen RTLD_LOCAL
        // on first 3D activation or calibration so startup overhead is near zero).
        L3DInstallMetalHooks();
        L3DInstallVideoHooks();
        [[L3DFloatingUI shared] install];
    }
}
