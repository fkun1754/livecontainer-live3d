#import "ProtoS3DCore.h"
#import <dlfcn.h>
#import <objc/runtime.h>

static void *gProtoS3DHandle = NULL;
static BOOL gBundleHooked = NO;
static __thread BOOL tlsProtoSpoof = NO;

void ProtoSetSpoofBundleID(BOOL spoof) {
    tlsProtoSpoof = spoof;
}

NSString *ProtoDocumentsDir(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
}

NSString * _Nullable ProtoPathForBundleResource(NSString *filename) {
    if (!filename.length) return nil;
    NSString *resRoot = [NSBundle mainBundle].resourcePath;
    NSFileManager *fm = [NSFileManager defaultManager];

    NSString *p1 = [resRoot stringByAppendingPathComponent:filename];
    if ([fm fileExistsAtPath:p1]) return p1;

    NSString *base = [filename lastPathComponent];
    NSString *p2 = [resRoot stringByAppendingPathComponent:base];
    if ([fm fileExistsAtPath:p2]) return p2;

    NSString *p3 = [[resRoot stringByAppendingPathComponent:@"TDBundle.bundle"] stringByAppendingPathComponent:base];
    if ([fm fileExistsAtPath:p3]) return p3;

    return nil;
}

static IMP orig_protoInfoDict = NULL;
static NSDictionary *swizzled_protoInfoDict(NSBundle *self, SEL _cmd) {
    NSDictionary *dict = ((NSDictionary *(*)(id, SEL))orig_protoInfoDict)(self, _cmd);
    if (tlsProtoSpoof && self == [NSBundle mainBundle] && dict) {
        NSMutableDictionary *copy = [dict mutableCopy];
        copy[@"CFBundleIdentifier"] = @"com.vstar3d.ddd";
        return copy;
    }
    return dict;
}

// Seed calibration files from app bundle's SeedConfig/ into Documents/ on first launch if Documents has none
static void ProtoSeedCalibrationIfNeeded(void) {
    NSString *docs = ProtoDocumentsDir();
    NSString *dstShow = [docs stringByAppendingPathComponent:@"showpara.json"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:dstShow]) return;

    NSString *seedDir = [[NSBundle mainBundle].resourcePath stringByAppendingPathComponent:@"SeedConfig"];
    if (![fm fileExistsAtPath:seedDir]) return;

    for (NSString *fn in @[@"showpara.json", @"para.json", @"words.json"]) {
        NSString *src = [seedDir stringByAppendingPathComponent:fn];
        NSString *dst = [docs stringByAppendingPathComponent:fn];
        if ([fm fileExistsAtPath:src] && ![fm fileExistsAtPath:dst]) {
            [fm copyItemAtPath:src toPath:dst error:nil];
        }
    }
}

BOOL ProtoLoadS3DApi(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ProtoSeedCalibrationIfNeeded();

        if (!gBundleHooked) {
            Method m = class_getInstanceMethod([NSBundle class], @selector(infoDictionary));
            if (m) orig_protoInfoDict = method_setImplementation(m, (IMP)swizzled_protoInfoDict);
            gBundleHooked = YES;
        }

        if (NSClassFromString(@"MS3DApi") == nil) {
            NSString *fwPath = [[[NSBundle mainBundle].privateFrameworksPath
                                 stringByAppendingPathComponent:@"S3dapi.framework"]
                                stringByAppendingPathComponent:@"S3dapi"];
            gProtoS3DHandle = dlopen(fwPath.UTF8String, RTLD_LAZY | RTLD_LOCAL);
            if (!gProtoS3DHandle) {
                NSLog(@"[Live3DProto] dlopen(%@) failed: %s", fwPath, dlerror());
            } else {
                NSLog(@"[Live3DProto] Loaded S3dapi.framework cleanly");
            }
        }
    });
    return (NSClassFromString(@"MS3DApi") != nil);
}

Class _Nullable ProtoGetMS3DApiClass(void) {
    return NSClassFromString(@"MS3DApi");
}

Class _Nullable ProtoGetS3DUtilClass(void) {
    return NSClassFromString(@"S3DUtil");
}

NSString * _Nullable ProtoReadSavedUUID(void) {
    NSString *docs = ProtoDocumentsDir();
    for (NSString *fn in @[@"showpara.json", @"para.json"]) {
        NSData *d = [NSData dataWithContentsOfFile:[docs stringByAppendingPathComponent:fn]];
        if (!d) continue;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([json isKindOfClass:[NSDictionary class]]) {
            NSDictionary *data = json[@"Data"];
            if ([data isKindOfClass:[NSDictionary class]]) {
                NSString *uuid = data[@"UUID"];
                if ([uuid isKindOfClass:[NSString class]] && uuid.length > 6) {
                    return uuid;
                }
            }
        }
    }
    return nil;
}

NSString * _Nullable ProtoExportCalibrationParams(void) {
    if (!ProtoLoadS3DApi()) return nil;
    Class cls = ProtoGetMS3DApiClass();
    if (!cls || ![cls respondsToSelector:@selector(getParams)]) return nil;
    ProtoSetSpoofBundleID(YES);
    NSString *p = [(id)cls getParams];
    ProtoSetSpoofBundleID(NO);
    return p;
}

int ProtoImportCalibrationParams(NSString *payload) {
    if (!payload.length || !ProtoLoadS3DApi()) return -1;
    Class cls = ProtoGetMS3DApiClass();
    if (!cls || ![cls respondsToSelector:@selector(flushParams:)]) return -1;
    ProtoSetSpoofBundleID(YES);
    int r = [(id)cls flushParams:payload];
    ProtoSetSpoofBundleID(NO);
    return r;
}
