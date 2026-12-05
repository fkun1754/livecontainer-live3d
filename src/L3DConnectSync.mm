#import "L3DConnectSync.h"
#import "L3DEngine.h"
#import "L3DPathAndHooks.h"
#import <objc/runtime.h>

static NSString *L3DExtract3DConnectPayload(NSURL *url) {
    if (!url) return nil;
    NSString *abs = url.absoluteString;
    if (!abs.length) return nil;

    // Log raw callback URL for diagnostics
    [abs writeToFile:[L3DGetSharedConfigDir() stringByAppendingPathComponent:@"last_tdconnect_url.txt"]
          atomically:YES
            encoding:NSUTF8StringEncoding
               error:nil];

    NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSArray<NSString *> *knownKeys = @[@"data", @"params", @"config", @"3ddata", @"s3d", @"result", @"uuid"];
    for (NSURLQueryItem *item in comps.queryItems) {
        NSString *k = item.name.lowercaseString;
        if ([knownKeys containsObject:k] && item.value.length > 8) {
            return item.value;
        }
    }
    // Check if any query item looks like JSON or a long encoded calibration token
    for (NSURLQueryItem *item in comps.queryItems) {
        if (item.value.length > 24 && ![item.name.lowercaseString isEqualToString:@"appid"]) {
            return item.value;
        }
    }
    // Fallback: if host/query contains 3dconnect / s3d
    if ([abs.lowercaseString containsString:@"3dconnect"] || [abs.lowercaseString containsString:@"tdconnect"]) {
        if (comps.query.length > 16) return comps.query;
    }
    return nil;
}

static BOOL L3DHandleIncomingURL(NSURL *url) {
    NSString *payload = L3DExtract3DConnectPayload(url);
    if (!payload.length) return NO;

    BOOL ok = [[L3DEngine shared] apply3DFanParamsString:payload];
    if (ok) {
        NSLog(@"[Live3D] Successfully synced calibration parameters from 3DFan callback!");
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"3DFan 参数同步成功"
                                                                        message:@"已自动读取 3DFan 校准参数并全局保存，容器内所有应用均可直接使用。"
                                                                 preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
            UIWindow *win = nil;
            if (@available(iOS 13.0, *)) {
                for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
                    if ([s isKindOfClass:[UIWindowScene class]] && s.activationState == UISceneActivationStateForegroundActive) {
                        for (UIWindow *w in ((UIWindowScene *)s).windows) {
                            if (w.rootViewController) { win = w; break; }
                        }
                    }
                }
            }
            UIViewController *top = win.rootViewController;
            while (top.presentedViewController) top = top.presentedViewController;
            [top presentViewController:ac animated:YES completion:nil];
        });
    }
    return ok;
}

// MARK: - Delegate Swizzling

static BOOL gAppDelegateSwizzled = NO;
static BOOL gForceLandscapeForCalib = NO;

void L3DSetForceLandscapeForCalibration(BOOL forceLandscape) {
    gForceLandscapeForCalib = forceLandscape;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (@available(iOS 16.0, *)) {
            UIInterfaceOrientationMask mask = forceLandscape
                ? UIInterfaceOrientationMaskLandscapeRight
                : UIInterfaceOrientationMaskAllButUpsideDown;
            UIWindowSceneGeometryPreferencesIOS *prefs = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:mask];
            for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    UIWindowScene *ws = (UIWindowScene *)s;
                    [ws requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError * _Nonnull error) {
                        if (error) {
                            L3DDiagLog(@"Geometry update warning: %@", error.localizedDescription);
                        }
                    }];
                    for (UIWindow *w in ws.windows) {
                        [w.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
                        UIViewController *p = w.rootViewController.presentedViewController;
                        while (p) {
                            [p setNeedsUpdateOfSupportedInterfaceOrientations];
                            p = p.presentedViewController;
                        }
                    }
                }
            }
        }
    });
}

static IMP orig_appOpenURL = NULL;
static BOOL swizzled_appOpenURL(id self, SEL _cmd, UIApplication *app, NSURL *url, NSDictionary *options) {
    if (L3DHandleIncomingURL(url)) {
        return YES;
    }
    if (orig_appOpenURL) {
        return ((BOOL (*)(id, SEL, UIApplication *, NSURL *, NSDictionary *))orig_appOpenURL)(self, _cmd, app, url, options);
    }
    return NO;
}

static IMP orig_supportedOrientationsForWindow = NULL;
static UIInterfaceOrientationMask swizzled_supportedOrientationsForWindow(id self, SEL _cmd, UIApplication *app, UIWindow *window) {
    if (gForceLandscapeForCalib) {
        return UIInterfaceOrientationMaskLandscapeRight;
    }
    if (orig_supportedOrientationsForWindow) {
        return ((UIInterfaceOrientationMask (*)(id, SEL, UIApplication *, UIWindow *))orig_supportedOrientationsForWindow)(self, _cmd, app, window);
    }
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

static void L3DHookDelegateObject(id delegate) {
    if (!delegate || gAppDelegateSwizzled) return;
    Class cls = object_getClass(delegate);
    if (!cls) return;

    SEL sel = @selector(application:openURL:options:);
    Method m = class_getInstanceMethod(cls, sel);
    if (m) {
        orig_appOpenURL = method_setImplementation(m, (IMP)swizzled_appOpenURL);
    } else {
        class_addMethod(cls, sel, (IMP)swizzled_appOpenURL, "B40@0:8@16@24@32");
    }

    SEL selOri = @selector(application:supportedInterfaceOrientationsForWindow:);
    Method mOri = class_getInstanceMethod(cls, selOri);
    if (mOri) {
        orig_supportedOrientationsForWindow = method_setImplementation(mOri, (IMP)swizzled_supportedOrientationsForWindow);
    } else {
        class_addMethod(cls, selOri, (IMP)swizzled_supportedOrientationsForWindow, "Q32@0:8@16@24");
    }

    gAppDelegateSwizzled = YES;
}

static IMP orig_setDelegate = NULL;
static void swizzled_setDelegate(UIApplication *self, SEL _cmd, id<UIApplicationDelegate> delegate) {
    ((void (*)(id, SEL, id))orig_setDelegate)(self, _cmd, delegate);
    L3DHookDelegateObject(delegate);
}

void L3DInstallConnectSyncHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class appCls = [UIApplication class];
        Method m = class_getInstanceMethod(appCls, @selector(setDelegate:));
        if (m) {
            orig_setDelegate = method_setImplementation(m, (IMP)swizzled_setDelegate);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            id existing = [UIApplication sharedApplication].delegate;
            if (existing) {
                L3DHookDelegateObject(existing);
            }
        });
    });
}

static NSString *L3DPreferredCallbackScheme(void) {
    // Inside LiveContainer, iOS SpringBoard routes livecontainer:// back to LiveContainer
    // (which hosts the currently active guest app). Also check host Info.plist URL schemes.
    NSArray *urlTypes = [NSBundle mainBundle].infoDictionary[@"CFBundleURLTypes"];
    if ([urlTypes isKindOfClass:[NSArray class]]) {
        for (NSDictionary *entry in urlTypes) {
            NSArray *schemes = entry[@"CFBundleURLSchemes"];
            if ([schemes isKindOfClass:[NSArray class]] && schemes.count > 0) {
                NSString *s = schemes.firstObject;
                if ([s isKindOfClass:[NSString class]] && s.length > 0 && ![s hasPrefix:@"fb"] && ![s hasPrefix:@"wx"]) {
                    return s;
                }
            }
        }
    }
    return @"livecontainer";
}

void L3DRequest3DFanSync(UIViewController *presenter) {
    // Step 1: Check if cloud/Keychain/shared config already has 3DFan calibration data
    if ([[L3DEngine shared] trySyncFromCloudOrLocal]) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"校准参数已同步"
                                                                    message:@"已自动读取并加载当前设备的 3DFan 校准参数，无需重新校准。"
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
        [presenter presentViewController:ac animated:YES completion:nil];
        return;
    }

    // Step 2: Open official 3DFan app via tdconnect://getConfig protocol
    NSString *backScheme = L3DPreferredCallbackScheme();
    NSString *urlStr = [NSString stringWithFormat:@"tdconnect://getConfig?appid=3dconnect&ver=2.0&backurl=%@&appname=Live3D", backScheme];
    NSURL *url = [NSURL URLWithString:urlStr];

    UIApplication *app = [UIApplication sharedApplication];
    [app openURL:url options:@{} completionHandler:^(BOOL success) {
        if (!success) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"未能唤起 3DFan App"
                                                                            message:@"请确认手机上已安装官方 3DFan App 并完成校准；或者直接点击下方「粘贴参数」导入，或使用内置「自动/手动校准」（校准一次即全局共享）。"
                                                                     preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"从剪贴板导入参数" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
                    NSString *clip = [UIPasteboard generalPasteboard].string;
                    BOOL ok = [[L3DEngine shared] apply3DFanParamsString:clip];
                    UIAlertController *res = [UIAlertController alertControllerWithTitle:(ok ? @"导入成功" : @"导入失败")
                                                                                 message:(ok ? @"已全局保存校准参数！" : @"剪贴板中未找到有效的 3DFan 参数数据。")
                                                                          preferredStyle:UIAlertControllerStyleAlert];
                    [res addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
                    [presenter presentViewController:res animated:YES completion:nil];
                }]];
                [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
                [presenter presentViewController:ac animated:YES completion:nil];
            });
        }
    }];
}
