#import "AppDelegate.h"
#import "ProtoPlayerVC.h"
#import "ProtoS3DCore.h"

@interface ProtoAppDelegate ()
@property (nonatomic, strong) ProtoPlayerVC *playerVC;
@end

@implementation ProtoAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    ProtoLoadS3DApi();

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.playerVC = [[ProtoPlayerVC alloc] init];
    self.window.rootViewController = self.playerVC;
    [self.window makeKeyAndVisible];
    return YES;
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey,id> *)options {
    if (!url) return NO;
    NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSString *payload = nil;
    for (NSURLQueryItem *item in comps.queryItems) {
        NSString *k = item.name.lowercaseString;
        if ([@[@"data", @"params", @"config", @"3ddata", @"s3d", @"result"] containsObject:k] && item.value.length > 8) {
            payload = item.value;
            break;
        }
    }
    if (!payload) {
        for (NSURLQueryItem *item in comps.queryItems) {
            if (item.value.length > 24) { payload = item.value; break; }
        }
    }
    if (payload.length && ProtoLoadS3DApi()) {
        Class cls = ProtoGetMS3DApiClass();
        if (cls && [cls respondsToSelector:@selector(flushParams:)]) {
            ProtoSetSpoofBundleID(YES);
            int r = [(id)cls flushParams:payload];
            ProtoSetSpoofBundleID(NO);
            if (r > 0) {
                [self.playerVC reloadAfter3DFanSync];
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"3D饭参数同步成功"
                                                                            message:@"已读取并加载官方 3D饭 校准参数！"
                                                                     preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
                [self.playerVC presentViewController:ac animated:YES completion:nil];
                return YES;
            }
        }
    }
    return NO;
}

@end
