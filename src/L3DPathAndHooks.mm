#import "L3DPathAndHooks.h"
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <pthread.h>

static NSString *gTweakRootDir = nil;
static NSString *gResourceDir = nil;
static NSString *gSharedConfigDir = nil;
static void *gS3DHandle = NULL;
static BOOL gHooksInstalled = NO;
static BOOL gUtilHooked = NO;
static __thread BOOL tlsSpoofBundleID = NO;

static void L3DAnchorSymbol(void) {}

void L3DSetSpoofBundleIDOnCurrentThread(BOOL spoof) {
    tlsSpoofBundleID = spoof;
}

static void L3DInitDirectoriesIfNeeded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Dl_info info;
        if (dladdr((const void *)&L3DAnchorSymbol, &info) && info.dli_fname) {
            NSString *dylibPath = [NSString stringWithUTF8String:info.dli_fname];
            gTweakRootDir = [dylibPath stringByDeletingLastPathComponent];
        } else {
            NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            gTweakRootDir = [docs stringByAppendingPathComponent:@"Live3D"];
        }

        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *candidate1 = [gTweakRootDir stringByAppendingPathComponent:@"Live3DResources"];
        NSString *candidate2 = [[gTweakRootDir stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Live3DResources"];
        if ([fm fileExistsAtPath:candidate1]) {
            gResourceDir = candidate1;
        } else if ([fm fileExistsAtPath:candidate2]) {
            gResourceDir = candidate2;
        } else {
            gResourceDir = candidate1;
        }

        gSharedConfigDir = [gTweakRootDir stringByAppendingPathComponent:@"Live3DConfig"];
        NSError *err = nil;
        if (![fm fileExistsAtPath:gSharedConfigDir]) {
            [fm createDirectoryAtPath:gSharedConfigDir withIntermediateDirectories:YES attributes:nil error:&err];
            if (err) {
                NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
                gSharedConfigDir = [docs stringByAppendingPathComponent:@"Live3DConfig"];
                [fm createDirectoryAtPath:gSharedConfigDir withIntermediateDirectories:YES attributes:nil error:nil];
            }
        }
        NSString *bootInfo = [NSString stringWithFormat:@"Loaded in %@ at %@\nRoot=%@\nRes=%@\n",
                              [NSBundle mainBundle].bundleIdentifier ?: @"unknown",
                              [NSDate date],
                              gTweakRootDir,
                              gResourceDir];
        [bootInfo writeToFile:[gSharedConfigDir stringByAppendingPathComponent:@"live3d_boot.log"]
                   atomically:YES
                     encoding:NSUTF8StringEncoding
                        error:nil];
        NSLog(@"[Live3D] %@", bootInfo);
    });
}

NSString *L3DGetTweakRootDir(void) {
    L3DInitDirectoriesIfNeeded();
    return gTweakRootDir;
}

NSString *L3DGetResourceDir(void) {
    L3DInitDirectoriesIfNeeded();
    return gResourceDir;
}

NSString *L3DGetSharedConfigDir(void) {
    L3DInitDirectoriesIfNeeded();
    return gSharedConfigDir;
}

void L3DDiagLog(NSString *fmt, ...) {
    static dispatch_queue_t logQ = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logQ = dispatch_queue_create("com.live3d.diaglog", DISPATCH_QUEUE_SERIAL);
    });
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[Live3D] %@", msg);
    dispatch_async(logQ, ^{
        NSString *logPath = [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"live3d_diag.log"];
        NSString *line = [NSString stringWithFormat:@"[%.2f] %@\n", CACurrentMediaTime(), msg];
        NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:logPath]) {
            [d writeToFile:logPath atomically:YES];
        } else {
            NSDictionary *attrs = [fm attributesOfItemAtPath:logPath error:nil];
            if ([attrs fileSize] > 65536) {
                [d writeToFile:logPath atomically:YES];
            } else {
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
                [fh seekToEndOfFile];
                [fh writeData:d];
                [fh closeFile];
            }
        }
    });
}

NSString * _Nullable L3DPathForResourceFile(NSString *filename) {
    if (!filename.length) return nil;
    NSString *resDir = L3DGetResourceDir();
    NSFileManager *fm = [NSFileManager defaultManager];

    NSString *p1 = [resDir stringByAppendingPathComponent:filename];
    if ([fm fileExistsAtPath:p1]) return p1;

    NSString *base = [filename lastPathComponent];
    NSString *p2 = [resDir stringByAppendingPathComponent:base];
    if ([fm fileExistsAtPath:p2]) return p2;

    NSString *p3 = [[resDir stringByAppendingPathComponent:@"TDBundle.bundle"] stringByAppendingPathComponent:base];
    if ([fm fileExistsAtPath:p3]) return p3;

    return nil;
}

static BOOL L3DIsDefaultMetallibRequest(NSString *name, NSString *ext) {
    if (!name.length) return NO;
    NSString *base = [name lastPathComponent];
    if ([base isEqualToString:@"default"] && [ext isEqualToString:@"metallib"]) return YES;
    if ([base isEqualToString:@"default.metallib"] && !ext.length) return YES;
    return NO;
}

static BOOL L3DIsS3DResourceRequest(NSString *name, NSString *ext) {
    if (!name.length) return NO;
    NSString *base = [name lastPathComponent];
    if ([base isEqualToString:@"v3dstar"] && (!ext.length || [ext isEqualToString:@"metallib"])) return YES;
    if ([base isEqualToString:@"fdsr"] && (!ext.length || [ext isEqualToString:@"tflite"])) return YES;
    if ([base isEqualToString:@"flwa"] && (!ext.length || [ext isEqualToString:@"tflite"])) return YES;
    if ([base isEqualToString:@"model"] && (!ext.length || [ext isEqualToString:@"bmd"])) return YES;
    if ([name hasPrefix:@"S3dApi.framework/"] || [name hasPrefix:@"S3dapi.framework/"]) return YES;
    return NO;
}

static BOOL L3DIsS3DBundleOrMainFallback(NSBundle *bundle) {
    if (!bundle) return NO;
    if (bundle == [NSBundle mainBundle]) return YES;
    NSString *bp = bundle.bundlePath;
    return ([bp containsString:@"S3dapi"] || [bp containsString:@"S3dApi"] || [bp containsString:@"Live3D"]);
}

// MARK: - NSBundle Swizzles

static IMP orig_pathForResourceOfType = NULL;
static NSString *swizzled_pathForResourceOfType(NSBundle *self, SEL _cmd, NSString *name, NSString *ext) {
    if (L3DIsS3DResourceRequest(name, ext)) {
        NSString *base = [name lastPathComponent];
        NSString *full = ext.length ? [NSString stringWithFormat:@"%@.%@", base, ext] : base;
        NSString *resolved = L3DPathForResourceFile(full);
        if (resolved) {
            return resolved;
        }
    }
    NSString *origRes = ((NSString *(*)(id, SEL, NSString *, NSString *))orig_pathForResourceOfType)(self, _cmd, name, ext);
    if (!origRes && L3DIsDefaultMetallibRequest(name, ext) && L3DIsS3DBundleOrMainFallback(self)) {
        NSString *resolved = L3DPathForResourceFile(@"default.metallib");
        if (resolved) return resolved;
    }
    return origRes;
}

static IMP orig_URLForResourceWithExt = NULL;
static NSURL *swizzled_URLForResourceWithExt(NSBundle *self, SEL _cmd, NSString *name, NSString *ext) {
    if (L3DIsS3DResourceRequest(name, ext)) {
        NSString *base = [name lastPathComponent];
        NSString *full = ext.length ? [NSString stringWithFormat:@"%@.%@", base, ext] : base;
        NSString *resolved = L3DPathForResourceFile(full);
        if (resolved) {
            return [NSURL fileURLWithPath:resolved];
        }
    }
    NSURL *origRes = ((NSURL *(*)(id, SEL, NSString *, NSString *))orig_URLForResourceWithExt)(self, _cmd, name, ext);
    if (!origRes && L3DIsDefaultMetallibRequest(name, ext) && L3DIsS3DBundleOrMainFallback(self)) {
        NSString *resolved = L3DPathForResourceFile(@"default.metallib");
        if (resolved) return [NSURL fileURLWithPath:resolved];
    }
    return origRes;
}

static IMP orig_infoDictionary = NULL;
static NSDictionary *swizzled_infoDictionary(NSBundle *self, SEL _cmd) {
    NSDictionary *dict = ((NSDictionary *(*)(id, SEL))orig_infoDictionary)(self, _cmd);
    if (tlsSpoofBundleID && self == [NSBundle mainBundle] && dict) {
        NSMutableDictionary *copy = [dict mutableCopy];
        copy[@"CFBundleIdentifier"] = @"com.vstar3d.ddd";
        return copy;
    }
    return dict;
}

// MARK: - S3DUtil Swizzle

static NSString *swizzled_getConfigPath(id self, SEL _cmd) {
    return L3DGetSharedConfigDir();
}

static void L3DInstallBundleHooks(void) {
    Class bundleCls = [NSBundle class];

    Method m1 = class_getInstanceMethod(bundleCls, @selector(pathForResource:ofType:));
    if (m1) {
        orig_pathForResourceOfType = method_setImplementation(m1, (IMP)swizzled_pathForResourceOfType);
    }
    Method m2 = class_getInstanceMethod(bundleCls, @selector(URLForResource:withExtension:));
    if (m2) {
        orig_URLForResourceWithExt = method_setImplementation(m2, (IMP)swizzled_URLForResourceWithExt);
    }
    Method m3 = class_getInstanceMethod(bundleCls, @selector(infoDictionary));
    if (m3) {
        orig_infoDictionary = method_setImplementation(m3, (IMP)swizzled_infoDictionary);
    }
}

static void L3DHookS3DUtilIfNeeded(void) {
    if (gUtilHooked) return;
    Class utilCls = NSClassFromString(@"S3DUtil");
    if (utilCls) {
        Method mCfg = class_getClassMethod(utilCls, NSSelectorFromString(@"getConfigPath"));
        if (mCfg) {
            method_setImplementation(mCfg, (IMP)swizzled_getConfigPath);
            gUtilHooked = YES;
            NSLog(@"[Live3D] Redirected +[S3DUtil getConfigPath] -> %@", L3DGetSharedConfigDir());
        }
    }
}

BOOL L3DLoadS3DApiAndInstallResourceHooks(void) {
    L3DInitDirectoriesIfNeeded();

    if (!gHooksInstalled) {
        L3DInstallBundleHooks();
        gHooksInstalled = YES;
    }

    // Case 1: LiveContainer's TweakLoader already loaded S3dapi.framework (recommended, auto-signed!)
    if (NSClassFromString(@"MS3DApi") != nil) {
        L3DHookS3DUtilIfNeeded();
        return YES;
    }

    // Case 2: Load S3dapi.framework dynamically from Tweaks/ or Live3DResources/
    if (gS3DHandle == NULL) {
        NSArray<NSString *> *candidates = @[
            [[L3DGetTweakRootDir() stringByAppendingPathComponent:@"S3dapi.framework"] stringByAppendingPathComponent:@"S3dapi"],
            [[L3DGetResourceDir() stringByAppendingPathComponent:@"S3dapi.framework"] stringByAppendingPathComponent:@"S3dapi"],
        ];
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *s3dPath in candidates) {
            if ([fm fileExistsAtPath:s3dPath]) {
                gS3DHandle = dlopen(s3dPath.UTF8String, RTLD_LAZY | RTLD_LOCAL);
                if (gS3DHandle) {
                    NSLog(@"[Live3D] Loaded S3dapi via dlopen(%@)", s3dPath);
                    break;
                } else {
                    NSLog(@"[Live3D] dlopen(%@) failed: %s", s3dPath, dlerror());
                }
            }
        }
    }

    L3DHookS3DUtilIfNeeded();
    return (NSClassFromString(@"MS3DApi") != nil);
}

Class _Nullable L3DGetMS3DApiClass(void) {
    return NSClassFromString(@"MS3DApi");
}

Class _Nullable L3DGetS3DUtilClass(void) {
    return NSClassFromString(@"S3DUtil");
}
