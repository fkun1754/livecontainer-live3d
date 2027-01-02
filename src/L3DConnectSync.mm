#import "L3DConnectSync.h"
#import "L3DEngine.h"
#import "L3DPathAndHooks.h"
#import <objc/runtime.h>

static UIWindow *L3DFindActiveWindow(void) {
    if (@available(iOS 13.0, *)) {
        UIWindow *fallback = nil;
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)s;
                for (UIWindow *w in ws.windows) {
                    if (w.isKeyWindow && !w.hidden) return w;
                    if (!fallback && !w.hidden && w.rootViewController) fallback = w;
                }
            }
        }
        if (fallback) return fallback;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [UIApplication sharedApplication].keyWindow ?: [UIApplication sharedApplication].windows.firstObject;
#pragma clang diagnostic pop
}

static NSString *L3DExtract3DConnectPayload(NSURL *url) {
    if (!url) return nil;
    NSString *abs = url.absoluteString;
    if (!abs.length) return nil;

    L3DDiagLog(@"Incoming URL callback: %@", abs);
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
    for (NSURLQueryItem *item in comps.queryItems) {
        if (item.value.length > 24 && ![item.name.lowercaseString isEqualToString:@"appid"]) {
            return item.value;
        }
    }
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
        L3DDiagLog(@"Synced calibration params from 3DFan URL callback!");
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"3DFan 参数同步成功"
                                                                        message:@"已自动读取 3DFan 校准参数并全局保存，容器内所有应用均可直接使用。"
                                                                 preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
            UIWindow *win = L3DFindActiveWindow();
            UIViewController *top = win.rootViewController;
            while (top.presentedViewController) top = top.presentedViewController;
            [top presentViewController:ac animated:YES completion:nil];
        });
    }
    return ok;
}

// MARK: - AppDelegate & SceneDelegate Swizzling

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

// CRITICAL CRASH FIX FOR AUTO CALIBRATION (verified from LiveProcess crash log + S3dapi @ 0xccda0):
// S3dapi's -[iOSMetalView drawRect:] calls [[[UIApplication sharedApplication] delegate] window].
// Modern SwiftUI / SceneDelegate apps (like LiLite / PiliNative) do NOT implement -window on
// UIApplication.delegate, causing an immediate unrecognized selector SIGABRT!
static UIWindow *l3d_synthesizedDelegateWindow(id self, SEL _cmd) {
    return L3DFindActiveWindow();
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

static NSMutableDictionary<NSString *, NSValue *> *L3DOrigSceneOpenURLMap(void) {
    static NSMutableDictionary<NSString *, NSValue *> *map = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        map = [NSMutableDictionary dictionary];
    });
    return map;
}

static void swizzled_sceneOpenURLContexts(id self, SEL _cmd, UIScene *scene, NSSet<UIOpenURLContext *> *URLContexts) API_AVAILABLE(ios(13.0)) {
    BOOL handled = NO;
    for (UIOpenURLContext *ctx in URLContexts) {
        if (L3DHandleIncomingURL(ctx.URL)) {
            handled = YES;
        }
    }
    if (!handled) {
        IMP orig = NULL;
        Class cur = object_getClass(self);
        NSMutableDictionary<NSString *, NSValue *> *map = L3DOrigSceneOpenURLMap();
        while (cur && !orig) {
            NSValue *v = map[NSStringFromClass(cur)];
            if (v) {
                orig = (IMP)v.pointerValue;
                break;
            }
            cur = class_getSuperclass(cur);
        }
        if (orig && orig != (IMP)swizzled_sceneOpenURLContexts) {
            ((void (*)(id, SEL, UIScene *, NSSet<UIOpenURLContext *> *))orig)(self, _cmd, scene, URLContexts);
        }
    }
}

static void L3DHookSceneDelegatesIfNeeded(void) {
    if (@available(iOS 13.0, *)) {
        static NSMutableSet<NSString *> *hookedSceneClasses = nil;
        if (!hookedSceneClasses) hookedSceneClasses = [NSMutableSet set];
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            id sd = s.delegate;
            if (!sd) continue;
            Class scls = object_getClass(sd);
            if (!scls) continue;
            NSString *cname = NSStringFromClass(scls);
            if ([hookedSceneClasses containsObject:cname]) continue;
            [hookedSceneClasses addObject:cname];

            SEL sel = @selector(scene:openURLContexts:);
            Method m = class_getInstanceMethod(scls, sel);
            if (m) {
                IMP prev = method_getImplementation(m);
                if (prev != (IMP)swizzled_sceneOpenURLContexts) {
                    if (!class_addMethod(scls, sel, (IMP)swizzled_sceneOpenURLContexts, method_getTypeEncoding(m))) {
                        prev = method_setImplementation(m, (IMP)swizzled_sceneOpenURLContexts);
                    }
                    if (prev && prev != (IMP)swizzled_sceneOpenURLContexts) {
                        L3DOrigSceneOpenURLMap()[cname] = [NSValue valueWithPointer:(void *)prev];
                    }
                }
            } else {
                class_addMethod(scls, sel, (IMP)swizzled_sceneOpenURLContexts, "v32@0:8@16@24");
            }
            L3DDiagLog(@"Hooked UISceneDelegate %@ for tdconnect callbacks", cname);
        }
    }
}

static void L3DHookDelegateObject(id delegate) {
    if (!delegate) return;
    Class cls = object_getClass(delegate);
    if (!cls) return;

    // ALWAYS ensure -window exists on UIApplicationDelegate (even if already swizzled earlier)
    if (![cls instancesRespondToSelector:@selector(window)]) {
        class_addMethod(cls, @selector(window), (IMP)l3d_synthesizedDelegateWindow, "@@:");
        L3DDiagLog(@"Synthesized -window on %@ to prevent S3dapi iOSMetalView crash", NSStringFromClass(cls));
    }

    if (gAppDelegateSwizzled) return;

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

void L3DEnsureAppDelegateWindowMethod(void) {
    id existing = [UIApplication sharedApplication].delegate;
    if (existing) {
        L3DHookDelegateObject(existing);
    }
    L3DHookSceneDelegatesIfNeeded();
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
            L3DEnsureAppDelegateWindowMethod();
        });
    });
}

static NSString *L3DPreferredCallbackScheme(void) {
    // Inside LiveContainer, ONLY livecontainer:// is registered with iOS SpringBoard!
    // Guest app schemes (like LiLite's Info.plist scheme) are NOT registered in SpringBoard
    // so 3DFan cannot jump back to them. Prefer livecontainer when running inside LiveContainer.
    NSString *tweakDir = L3DGetTweakRootDir().lowercaseString;
    if (NSClassFromString(@"LCSharedUtils") != nil || [tweakDir containsString:@"livecontainer"]) {
        return @"livecontainer";
    }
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
    L3DEnsureAppDelegateWindowMethod();

    // Official 3DFan protocol (verified from Runner TDConnectTools @ 0x1028db610):
    // ALWAYS jump to 3DFan app via tdconnect://getConfig so 3DFan reads its real parameters
    // and jumps back to our app via backurl!
    NSString *backScheme = L3DPreferredCallbackScheme();
    NSString *urlStr = [NSString stringWithFormat:@"tdconnect://getConfig?appid=3dconnect&ver=2.0&backurl=%@&appname=Live3D", backScheme];
    NSURL *url = [NSURL URLWithString:urlStr];
    L3DDiagLog(@"Opening 3DFan sync URL: %@", urlStr);

    __weak UIViewController *weakPresenter = presenter;
    UIApplication *app = [UIApplication sharedApplication];
    [app openURL:url options:@{} completionHandler:^(BOOL success) {
        L3DDiagLog(@"openURL tdconnect:// result=%d", (int)success);
        if (!success) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UIViewController *p = weakPresenter;
                if (!p || !p.view.window || p.isBeingDismissed) return;
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"未能唤起 3D饭 App"
                                                                            message:@"请确认手机上已安装官方 3D饭 App 并完成校准；若仍无法跳转，可点击「从剪贴板导入」或直接使用内置的「自动/手动校准」（校准一次即容器内全局共享）。"
                                                                     preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"从剪贴板导入参数" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
                    NSString *clip = [UIPasteboard generalPasteboard].string;
                    BOOL ok = [[L3DEngine shared] apply3DFanParamsString:clip];
                    UIViewController *p2 = weakPresenter;
                    if (!p2 || !p2.view.window || p2.isBeingDismissed) return;
                    UIAlertController *res = [UIAlertController alertControllerWithTitle:(ok ? @"导入成功" : @"导入失败")
                                                                                 message:(ok ? @"已全局保存校准参数！" : @"剪贴板中未找到有效的 3D饭 参数数据。")
                                                                          preferredStyle:UIAlertControllerStyleAlert];
                    [res addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
                    [p2 presentViewController:res animated:YES completion:nil];
                }]];
                [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
                [p presentViewController:ac animated:YES completion:nil];
            });
        }
    }];
}
