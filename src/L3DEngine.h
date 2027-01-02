#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

#define L3D_MODULE_VERSION @"v1.0.8"

// Supported naked-eye 3D film / SDK brands (select brand first before calibration/sync)
typedef NS_ENUM(NSInteger, L3DFilmBrand) {
    L3DFilmBrand3DFan  = 0, // 3D饭 / 立体通 (S3dapi.framework)
    L3DFilmBrandShenAI = 1, // 深AI幻境 (ptcore.framework)
};

// Exact official 3DFan S3dapi inTextureType enum (verified from Runner + VRInput disassembly)
typedef NS_ENUM(NSInteger, L3DSourceFormat) {
    L3DSourceFormat2D       = 0, // 2D片源 (AI 2D->3D)
    L3DSourceFormatLR       = 1, // 3D 左右 (SBS)
    L3DSourceFormatTB       = 2, // 3D 上下 (TB)
    L3DSourceFormatVR180TB  = 4, // VR 180° 上下
    L3DSourceFormatVR180LR  = 5, // VR 180° 左右
    L3DSourceFormatVR360TB  = 6, // VR 360° 上下
    L3DSourceFormatVR360LR  = 7, // VR 360° 左右
};

// Matches official 3DFan display toggle (2D passthrough vs 3D interlace)
typedef NS_ENUM(NSInteger, L3DDisplayFormat) {
    L3DDisplayFormat2D = 0, // 2D 原画 (关闭3D叠加)
    L3DDisplayFormat3D = 1, // 3D 合成 (裸眼3D交织)
};

// Exact official 3DFan TDSettingView + MS3DApi outscaleType enum:
// 0 = 满屏 (k_full -> SetDisplayMode(0))
// 1 = 标准 (k_standard -> SetDisplayMode(2))
// 2 = 3D全宽 (k_full_width -> SetDisplayMode(3))
typedef NS_ENUM(NSInteger, L3DScaleMode) {
    L3DScaleModeFill      = 0, // 满屏
    L3DScaleModeStandard  = 1, // 标准 (默认，保持纵横比)
    L3DScaleModeFullWidth = 2, // 3D 全宽
};


extern NSNotificationName const L3DEngineStateDidChangeNotification;
extern NSNotificationName const L3DEngineEyeStatusDidChangeNotification;

// Thread-safe physical screen orientation query (uses UIWindowScene.interfaceOrientation cache)
BOOL L3DCurrentScreenIsLandscape(CGFloat fallbackW, CGFloat fallbackH);
void L3DRefreshCachedScreenOrientation(void);
BOOL L3DOpenDetectEyesSafely(id _Nullable api);

@interface L3DEngine : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) L3DFilmBrand filmBrand;
@property (nonatomic, assign, readonly) BOOL filmBrandConfirmed;
@property (nonatomic, assign, readonly) L3DFilmBrand activeSessionFilmBrand;
@property (nonatomic, assign, readonly) BOOL filmBrandRestartPending;
@property (nonatomic, assign) L3DDisplayFormat displayFormat;
@property (nonatomic, assign) L3DSourceFormat sourceFormat;
@property (nonatomic, assign) L3DScaleMode scaleMode;
@property (nonatomic, assign) BOOL fullWidthZoom2x;      // 3D全宽模式下画面放大两倍 (默认关闭)
@property (nonatomic, assign) BOOL swapEyes;             // 左右眼交换 (GPU硬件Blit零延迟交换左右/上下半幅)
@property (nonatomic, assign) BOOL autoStopWhenNoSurface;// 无可合成画面时自动关闭3D合成（默认关闭=保持合成）
@property (nonatomic, assign) BOOL eyeTrackingEnabled;
@property (nonatomic, assign) BOOL showEyeDistance;
@property (nonatomic, assign) BOOL showEyeDistanceAlert;
@property (nonatomic, assign) BOOL plusModeEnabled;      // 官方3D效果增强模式 (默认关闭以保持高亮度，与官方ProtoV3DMTKView一致)
@property (nonatomic, assign) float aiDepthStrength;     // AI 2D->3D 深度强度调节 (0.5 ~ 10.0)
@property (nonatomic, assign) float brightnessBoost;     // 3D亮度补偿 (1.0 ~ 1.25, 默认1.15)
@property (nonatomic, assign) BOOL autoBrightnessEnabled;// 3D开启时自动提亮背光，关闭时恢复 (默认开启)

// When YES, normal app video/game hooks pause S3dapi rendering so calibration has exclusive access
@property (nonatomic, assign) BOOL isCalibrating;

@property (nonatomic, readonly) BOOL isActive;
@property (nonatomic, readonly) BOOL hasSynthesizableSurface;
@property (nonatomic, readonly) BOOL isS3DReady;
@property (nonatomic, readonly) BOOL isPtCoreReady;
@property (nonatomic, readonly) BOOL isCalibrated;
@property (nonatomic, readonly) int initReturnCode;
@property (nonatomic, readonly) int eyeTrackStatus; // <=0 not locked, >0 distance in mm
@property (nonatomic, readonly) float renderFPS;
@property (nonatomic, readonly, nullable) NSString *lastErrorMessage;
@property (nonatomic, readonly, copy) NSString *lastRenderBackend;
@property (nonatomic, readonly, copy) NSString *ai2D3DStatusString;
@property (nonatomic, readonly) NSUInteger renderedFrameCount;
@property (nonatomic, readonly) int lastInputWidth;
@property (nonatomic, readonly) int lastInputHeight;

+ (NSString *)nameForFilmBrand:(L3DFilmBrand)brand;
+ (NSString *)nameForSourceFormat:(L3DSourceFormat)fmt;
- (BOOL)isPanoramaFormat;
- (BOOL)isCalibratedForBrand:(L3DFilmBrand)brand;
- (BOOL)selectFilmBrand:(L3DFilmBrand)brand needsRestart:(BOOL * _Nullable)outNeedsRestart;

- (BOOL)ensureInitializedWithDevice:(id<MTLDevice>)device;
- (void)reloadAfterCalibrationSync;
- (nullable NSString *)readUUIDFromLocalConfig;

// 深AI幻境 (ptcore.framework) calibration sync, import/export & fine-tune
- (BOOL)syncShenAIParamsWithStatus:(NSString * _Nullable * _Nullable)outStatus;
- (BOOL)applyShenAIParamsString:(NSString *)jsonStr;
- (nullable NSString *)exportShenAIParamsString;
- (nullable NSDictionary<NSString *, id> *)readShenAIParamsDict;
- (BOOL)updateShenAIFineTuneXoffAdd:(double)xoffAdd pitchAdd:(double)pitchAdd decross:(double)decross;
- (void)resetShenAIFineTune;

// Called by Video/Metal/PtCore hooks whenever a synthesizable video or 3D surface is active
- (void)noteSynthesizableSurfaceActivity;

// Attempts to enable 3D synthesis; returns NO if no synthesizable UI surface is currently detected
- (BOOL)tryEnable3DSynthesis;

// Safely turns OFF 3D synthesis, stops eye tracking, hides overlays, and drains all render/decode queues
// before launching Auto/Manual calibration (prevents crashes when opening calibration while 3D is active).
- (void)stopSynthesisAndDrainWithCompletion:(void (^)(void))completion;

// Updates AI depth strength without writing disk on every drag tick (call saveSharedPreferences on touch up)
- (void)setAiDepthStrength:(float)aiDepthStrength persist:(BOOL)persist;
- (void)setBrightnessBoost:(float)brightnessBoost persist:(BOOL)persist;
- (void)updateEyeTrackingState;
void L3DSetCalibrationIdleTimerOverride(BOOL active, BOOL * _Nullable outSavedHostState);

// Render an input BGRA8Unorm MTLTexture into a CAMetalDrawable using verified 1:1 V3DMTKView params:
// - displaywidth/displayHeight = ALWAYS MAX/MIN of nativeBounds (NEVER swapped in portrait!)
// - texturewidth/textureHeight = drawable.texture.width/height
// - Automatically busts S3dapi's portrait/landscape vertex-buffer cache bug on orientation change
// - Automatically attaches Depth32Float_Stencil8 if missing on renderPassDescriptor
// - Automatically performs GPU hardware left/right (or top/bottom) eye swap when swapEyes == YES
- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
           viewRectPx:(CGRect)viewRectPx
          isLandscape:(BOOL)isLandscape
       overrideSource:(L3DSourceFormat)sourceFmt
         forCalibMode:(BOOL)forCalibMode
              backend:(NSString *)backendName;

// VR Panorama & Screenshot & Optical Report
- (void)operatePanoramaRatioX:(float)rx ratioY:(float)ry fov:(float)fov;
- (nullable UIImage *)capture3DScreenshot;
- (NSString *)opticalParamsReport;

// Official Manual Calibration V2 (matching TDHandAdjustVCV2)
- (void)beginManualAdjustStep:(int)step; // 1=step1 stripes, 2=step2 fine stripes, 0=step3/normal
- (nullable id<MTLTexture>)createHandAdjustTextureWithPath:(NSString *)imagePath device:(id<MTLDevice>)device;
- (double)userRotate;
- (double)userRotateStep;
- (void)setUserRotate:(double)val;
- (double)handADCotFix;
- (void)setHandADCotFix:(double)val;
- (double)userMove;
- (void)setUserMove:(double)val;
- (void)saveCalibration;
- (void)resetCalibration;

// Official Auto Calibration (AJAtViewController 1:1)
- (int)autoAdjustInitWithView:(UIView *)containerView;
- (int)autoAdjustProcessImage:(UIImage *)cameraImage;

// 3DFan parameter sync
- (BOOL)apply3DFanParamsString:(NSString *)paramsStr;
- (nullable NSString *)exportCurrentParamsString;
- (BOOL)trySyncFromCloudOrLocal;

- (void)saveSharedPreferences;
- (void)reloadSharedPreferences;

@end

NS_ASSUME_NONNULL_END
