#pragma once

#import <UIKit/UIKit.h>

@class ProtoV3DMTKView;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, ProtoPlayControlMode) {
    ProtoPlayControlSingleLoop = 0,
    ProtoPlayControlSinglePlay = 1,
    ProtoPlayControlListLoop   = 2,
};

@protocol ProtoSettingsDelegate <NSObject>
- (void)settingsDidChangePlayControl:(ProtoPlayControlMode)mode;
- (void)settingsDidChangeShowEyeDistance:(BOOL)show;
- (void)settingsDidChangeShowEyeDistanceAlert:(BOOL)show;
- (void)settingsDidChangeAutoDetect3D:(BOOL)enabled;
- (void)settingsDidRequestAutoCalib;
- (void)settingsDidRequestManualCalib;
- (void)settingsDidRequestSync3DFan;
- (void)settingsDidRequestResetTransform;
- (void)settingsDidRequestToast:(NSString *)message;
@end

@interface ProtoSettingsVC : UIViewController

@property (nonatomic, weak, nullable) ProtoV3DMTKView *v3dView;
@property (nonatomic, weak, nullable) id<ProtoSettingsDelegate> delegate;

@property (nonatomic, assign) ProtoPlayControlMode playControlMode;
@property (nonatomic, assign) BOOL showEyeDistance;
@property (nonatomic, assign) BOOL showEyeDistanceAlert;
@property (nonatomic, assign) BOOL autoDetect3D;

@end

NS_ASSUME_NONNULL_END
