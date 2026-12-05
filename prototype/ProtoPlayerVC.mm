#import "ProtoPlayerVC.h"
#import "ProtoCalibrationVC.h"
#import "ProtoS3DCore.h"
#import "ProtoSettingsVC.h"
#import "ProtoV3DMTKView.h"
#import <AVFoundation/AVFoundation.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// Simple playlist item representing either an image or a local/remote video URL
@interface ProtoMediaItem : NSObject
@property (nonatomic, assign) BOOL isVideo;
@property (nonatomic, strong, nullable) UIImage *image;
@property (nonatomic, strong, nullable) NSURL *videoURL;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, assign) int preferredInType; // -1 = auto/keep current
@end

@implementation ProtoMediaItem
@end

@interface ProtoPlayerVC () <PHPickerViewControllerDelegate, UIDocumentPickerDelegate, ProtoSettingsDelegate>
@property (nonatomic, strong) ProtoV3DMTKView *v3dView;

// Local / remote video playback (exact 1:1 AVPlayer + AVPlayerItemVideoOutput -> V3DMTKView::setupVideo:)
@property (nonatomic, strong, nullable) AVPlayer *player;
@property (nonatomic, strong, nullable) AVPlayerItemVideoOutput *videoOutput;
@property (nonatomic, strong, nullable) CADisplayLink *videoLink;
@property (nonatomic, assign) BOOL isPlayingVideo;
@property (nonatomic, assign) BOOL videoAutoDetectDone;

// Playlist
@property (nonatomic, strong) NSMutableArray<ProtoMediaItem *> *playlist;
@property (nonatomic, assign) NSInteger playlistIndex;

// Settings state (persisted across opening ProtoSettingsVC)
@property (nonatomic, assign) ProtoPlayControlMode playControlMode;
@property (nonatomic, assign) BOOL showEyeDistance;
@property (nonatomic, assign) BOOL showEyeDistanceAlert;
@property (nonatomic, assign) BOOL autoDetect3D;

// HUD overlay
@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UILabel *diagLabel;
@property (nonatomic, strong) UIView *bottomBar;
@property (nonatomic, strong) UIButton *prevItemBtn;
@property (nonatomic, strong) UIButton *playPauseBtn;
@property (nonatomic, strong) UIButton *nextItemBtn;
@property (nonatomic, strong) UISlider *progressSlider;
@property (nonatomic, strong) UILabel *timeLabel;
@property (nonatomic, strong) UILabel *playlistLabel;

// Official Eye-Tracking HUD indicators
@property (nonatomic, strong) UILabel *eyeDistPill;
@property (nonatomic, strong) UILabel *closeDistanceBanner;
@property (nonatomic, strong) UILabel *eyeNotFoundBanner;
@property (nonatomic, strong) UILabel *toastLabel;
@property (nonatomic, assign) CFTimeInterval lastEyeSeenTime;

@property (nonatomic, assign) BOOL hudVisible;
@property (nonatomic, assign) BOOL isSeeking;
@property (nonatomic, strong, nullable) NSTimer *hudTimer;

// Gesture tracking state
@property (nonatomic, assign) float gestureStartVrX;
@property (nonatomic, assign) float gestureStartVrY;
@property (nonatomic, assign) float gestureStartFov;
@property (nonatomic, assign) float gestureStartZoom;
@property (nonatomic, assign) CGPoint lastPanPoint;
@property (nonatomic, assign) NSInteger panMode; // 0=none, 1=vr, 2=zoomPan, 3=brightness, 4=seek
@property (nonatomic, assign) CGFloat panStartBrightness;
@property (nonatomic, assign) double panStartVideoSec;
@end

@implementation ProtoPlayerVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.hudVisible = YES;
    self.playlist = [NSMutableArray array];
    self.playlistIndex = 0;

    // Official defaults
    self.playControlMode = ProtoPlayControlSingleLoop;
    self.showEyeDistance = YES;
    self.showEyeDistanceAlert = YES;
    self.autoDetect3D = YES;
    self.lastEyeSeenTime = CACurrentMediaTime();

    // 1. Official 1:1 V3DMTKView
    self.v3dView = [[ProtoV3DMTKView alloc] initWithFrame:self.view.bounds isManualCalibration:NO];
    self.v3dView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.v3dView];

    __weak ProtoPlayerVC *weakSelf = self;
    self.v3dView.onEyeStatusChanged = ^(int distMM) {
        [weakSelf handleEyeDistanceUpdate:distMM];
    };

    // 2. Gestures (Tap, DoubleTap, Pan, Pinch)
    UITapGestureRecognizer *singleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onToggleHUD)];
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onDoubleTap)];
    doubleTap.numberOfTapsRequired = 2;
    [singleTap requireGestureRecognizerToFail:doubleTap];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPanGesture:)];
    pan.maximumNumberOfTouches = 1;
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(onPinchGesture:)];

    [self.v3dView addGestureRecognizer:singleTap];
    [self.v3dView addGestureRecognizer:doubleTap];
    [self.v3dView addGestureRecognizer:pan];
    [self.v3dView addGestureRecognizer:pinch];

    // 3. Build HUD + Official Eye Overlays + Toast
    [self buildTopBar];
    [self buildBottomBar];
    [self buildEyeAndToastOverlays];

    // 4. Load default official 3D SBS sample (preview1.png Giraffe!) so 3D works immediately on launch
    [self loadBuiltInSampleAtIndex:0];

    self.hudTimer = [NSTimer scheduledTimerWithTimeInterval:0.35
                                                     target:self
                                                   selector:@selector(refreshHUD)
                                                   userInfo:nil
                                                    repeats:YES];
}

- (void)dealloc {
    [self stopVideoPlayback];
    [self.hudTimer invalidate];
    [self.v3dView shutdown];
}

- (BOOL)prefersStatusBarHidden { return !self.hudVisible; }
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAllButUpsideDown; }

// MARK: - HUD Construction

- (UIButton *)makeTopBtn:(NSString *)title color:(UIColor *)color action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    b.backgroundColor = color;
    b.layer.cornerRadius = 8;
    b.contentEdgeInsets = UIEdgeInsetsMake(6, 11, 6, 11);
    [b setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [b setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildTopBar {
    self.topBar = [[UIView alloc] init];
    self.topBar.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];
    self.topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.topBar];

    [NSLayoutConstraint activateConstraints:@[
        [self.topBar.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.topBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.topBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    UIStackView *vStack = [[UIStackView alloc] init];
    vStack.axis = UILayoutConstraintAxisVertical;
    vStack.spacing = 6;
    vStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.topBar addSubview:vStack];

    [NSLayoutConstraint activateConstraints:@[
        [vStack.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:6],
        [vStack.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:10],
        [vStack.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-10],
        [vStack.bottomAnchor constraintEqualToAnchor:self.topBar.bottomAnchor constant:-8],
    ]];

    // Horizontally scrollable toolbar so all official actions fit neatly in both portrait & landscape
    UIScrollView *btnScroll = [[UIScrollView alloc] init];
    btnScroll.showsHorizontalScrollIndicator = NO;
    btnScroll.translatesAutoresizingMaskIntoConstraints = NO;
    [btnScroll.heightAnchor constraintEqualToConstant:34].active = YES;

    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 7;
    btnRow.translatesAutoresizingMaskIntoConstraints = NO;
    [btnScroll addSubview:btnRow];

    [NSLayoutConstraint activateConstraints:@[
        [btnRow.topAnchor constraintEqualToAnchor:btnScroll.contentLayoutGuide.topAnchor],
        [btnRow.bottomAnchor constraintEqualToAnchor:btnScroll.contentLayoutGuide.bottomAnchor],
        [btnRow.leadingAnchor constraintEqualToAnchor:btnScroll.contentLayoutGuide.leadingAnchor],
        [btnRow.trailingAnchor constraintEqualToAnchor:btnScroll.contentLayoutGuide.trailingAnchor],
        [btnRow.heightAnchor constraintEqualToAnchor:btnScroll.frameLayoutGuide.heightAnchor],
    ]];

    [btnRow addArrangedSubview:[self makeTopBtn:@"3D 设置" color:[UIColor systemTealColor] action:@selector(onOpenSettings)]];
    [btnRow addArrangedSubview:[self makeTopBtn:@"相册" color:[UIColor systemBlueColor] action:@selector(onPickPhotoOrVideo)]];
    [btnRow addArrangedSubview:[self makeTopBtn:@"文件" color:[UIColor systemIndigoColor] action:@selector(onPickFile)]];
    [btnRow addArrangedSubview:[self makeTopBtn:@"在线URL" color:[UIColor colorWithRed:0.25 green:0.45 blue:0.78 alpha:1.0] action:@selector(onOpenURLPrompt)]];
    [btnRow addArrangedSubview:[self makeTopBtn:@"3D相机" color:[UIColor systemPurpleColor] action:@selector(onOpen3DCamera)]];
    [btnRow addArrangedSubview:[self makeTopBtn:@"截屏" color:[UIColor colorWithWhite:0.26 alpha:0.95] action:@selector(onCaptureScreenshot)]];
    [btnRow addArrangedSubview:[self makeTopBtn:@"横竖屏" color:[UIColor colorWithWhite:0.26 alpha:0.95] action:@selector(onToggleOrientation)]];
    [btnRow addArrangedSubview:[self makeTopBtn:@"切换测试图" color:[UIColor colorWithWhite:0.26 alpha:0.95] action:@selector(onCycleSample)]];
    [vStack addArrangedSubview:btnScroll];

    self.diagLabel = [[UILabel alloc] init];
    self.diagLabel.textColor = [UIColor colorWithRed:0.65 green:0.95 blue:1.0 alpha:1.0];
    self.diagLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
    self.diagLabel.text = @"初始化中...";
    self.diagLabel.numberOfLines = 1;
    self.diagLabel.adjustsFontSizeToFitWidth = YES;
    [vStack addArrangedSubview:self.diagLabel];
}

- (void)buildBottomBar {
    self.bottomBar = [[UIView alloc] init];
    self.bottomBar.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];
    self.bottomBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.bottomBar.hidden = YES;
    [self.view addSubview:self.bottomBar];

    [NSLayoutConstraint activateConstraints:@[
        [self.bottomBar.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.bottomBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.bottomBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 8;
    row.alignment = UIStackViewAlignmentCenter;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self.bottomBar addSubview:row];

    [NSLayoutConstraint activateConstraints:@[
        [row.topAnchor constraintEqualToAnchor:self.bottomBar.topAnchor constant:8],
        [row.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],
        [row.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [row.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8],
    ]];

    self.prevItemBtn = [self makeTopBtn:@"⏮" color:[UIColor colorWithWhite:0.25 alpha:0.9] action:@selector(onPrevItem)];
    self.playPauseBtn = [self makeTopBtn:@"暂停" color:[UIColor colorWithWhite:0.25 alpha:0.9] action:@selector(onPlayPause)];
    self.nextItemBtn = [self makeTopBtn:@"⏭" color:[UIColor colorWithWhite:0.25 alpha:0.9] action:@selector(onNextItem)];

    self.progressSlider = [[UISlider alloc] init];
    self.progressSlider.minimumValue = 0.0;
    self.progressSlider.maximumValue = 1.0;
    self.progressSlider.minimumTrackTintColor = [UIColor systemTealColor];
    [self.progressSlider addTarget:self action:@selector(onSeekDown) forControlEvents:UIControlEventTouchDown];
    [self.progressSlider addTarget:self action:@selector(onSeekUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];

    self.timeLabel = [[UILabel alloc] init];
    self.timeLabel.textColor = [UIColor whiteColor];
    self.timeLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.timeLabel.text = @"00:00";
    [self.timeLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    self.playlistLabel = [[UILabel alloc] init];
    self.playlistLabel.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
    self.playlistLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightMedium];
    self.playlistLabel.text = @"";
    [self.playlistLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    [row addArrangedSubview:self.prevItemBtn];
    [row addArrangedSubview:self.playPauseBtn];
    [row addArrangedSubview:self.nextItemBtn];
    [row addArrangedSubview:self.progressSlider];
    [row addArrangedSubview:self.timeLabel];
    [row addArrangedSubview:self.playlistLabel];
}

- (void)buildEyeAndToastOverlays {
    // 1. Live Eye Distance Pill (top right below topBar)
    self.eyeDistPill = [[UILabel alloc] init];
    self.eyeDistPill.text = @"👁 -- mm";
    self.eyeDistPill.textColor = [UIColor colorWithRed:0.45 green:0.95 blue:0.75 alpha:1.0];
    self.eyeDistPill.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    self.eyeDistPill.textAlignment = NSTextAlignmentCenter;
    self.eyeDistPill.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.58];
    self.eyeDistPill.layer.cornerRadius = 12;
    self.eyeDistPill.clipsToBounds = YES;
    self.eyeDistPill.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.eyeDistPill];

    // 2. Official Close-Distance Protection Warning (< 300mm)
    self.closeDistanceBanner = [[UILabel alloc] init];
    self.closeDistanceBanner.text = @"  ⚠ 您的观看距离太近了，请保持健康用眼习惯，离屏幕远于 300mm 观看！  ";
    self.closeDistanceBanner.textColor = [UIColor whiteColor];
    self.closeDistanceBanner.font = [UIFont boldSystemFontOfSize:13];
    self.closeDistanceBanner.textAlignment = NSTextAlignmentCenter;
    self.closeDistanceBanner.numberOfLines = 0;
    self.closeDistanceBanner.backgroundColor = [UIColor colorWithRed:0.85 green:0.22 blue:0.16 alpha:0.90];
    self.closeDistanceBanner.layer.cornerRadius = 10;
    self.closeDistanceBanner.clipsToBounds = YES;
    self.closeDistanceBanner.hidden = YES;
    self.closeDistanceBanner.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.closeDistanceBanner];

    // 3. Official Eye-Not-Found Indicator
    self.eyeNotFoundBanner = [[UILabel alloc] init];
    self.eyeNotFoundBanner.text = @"  👁 未检测到人眼，请保持光线充足并正视屏幕  ";
    self.eyeNotFoundBanner.textColor = [UIColor colorWithRed:1.0 green:0.90 blue:0.55 alpha:1.0];
    self.eyeNotFoundBanner.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    self.eyeNotFoundBanner.textAlignment = NSTextAlignmentCenter;
    self.eyeNotFoundBanner.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];
    self.eyeNotFoundBanner.layer.cornerRadius = 10;
    self.eyeNotFoundBanner.clipsToBounds = YES;
    self.eyeNotFoundBanner.hidden = YES;
    self.eyeNotFoundBanner.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.eyeNotFoundBanner];

    // 4. Center Toast
    self.toastLabel = [[UILabel alloc] init];
    self.toastLabel.textColor = [UIColor whiteColor];
    self.toastLabel.font = [UIFont boldSystemFontOfSize:14];
    self.toastLabel.textAlignment = NSTextAlignmentCenter;
    self.toastLabel.numberOfLines = 0;
    self.toastLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.78];
    self.toastLabel.layer.cornerRadius = 12;
    self.toastLabel.clipsToBounds = YES;
    self.toastLabel.alpha = 0.0;
    self.toastLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.toastLabel];

    [NSLayoutConstraint activateConstraints:@[
        [self.eyeDistPill.topAnchor constraintEqualToAnchor:self.topBar.bottomAnchor constant:8],
        [self.eyeDistPill.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-10],
        [self.eyeDistPill.widthAnchor constraintGreaterThanOrEqualToConstant:92],
        [self.eyeDistPill.heightAnchor constraintEqualToConstant:26],

        [self.closeDistanceBanner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.closeDistanceBanner.topAnchor constraintEqualToAnchor:self.topBar.bottomAnchor constant:42],
        [self.closeDistanceBanner.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:16],
        [self.closeDistanceBanner.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [self.closeDistanceBanner.heightAnchor constraintGreaterThanOrEqualToConstant:36],

        [self.eyeNotFoundBanner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.eyeNotFoundBanner.topAnchor constraintEqualToAnchor:self.topBar.bottomAnchor constant:8],
        [self.eyeNotFoundBanner.heightAnchor constraintEqualToConstant:28],

        [self.toastLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.toastLabel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [self.toastLabel.widthAnchor constraintLessThanOrEqualToConstant:320],
        [self.toastLabel.heightAnchor constraintGreaterThanOrEqualToConstant:38],
    ]];
}

- (void)showToast:(NSString *)msg {
    self.toastLabel.text = [NSString stringWithFormat:@"  %@  ", msg];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(hideToast) object:nil];
    [UIView animateWithDuration:0.18 animations:^{ self.toastLabel.alpha = 1.0; }];
    [self performSelector:@selector(hideToast) withObject:nil afterDelay:2.0];
}

- (void)hideToast {
    [UIView animateWithDuration:0.25 animations:^{ self.toastLabel.alpha = 0.0; }];
}

// MARK: - Eye Status Handling (Official Distance Protection & Eye-Not-Found)

- (void)handleEyeDistanceUpdate:(int)distMM {
    if (!self.v3dView.eyeTrackingEnabled) {
        self.eyeDistPill.hidden = YES;
        self.closeDistanceBanner.hidden = YES;
        self.eyeNotFoundBanner.hidden = YES;
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    if (distMM > 0) {
        self.lastEyeSeenTime = now;
        self.eyeNotFoundBanner.hidden = YES;
        self.eyeDistPill.hidden = !self.showEyeDistance;
        self.eyeDistPill.text = [NSString stringWithFormat:@" 👁 %d mm ", distMM];
        if (distMM < 300) {
            self.eyeDistPill.textColor = [UIColor colorWithRed:1.0 green:0.42 blue:0.35 alpha:1.0];
            self.closeDistanceBanner.hidden = !self.showEyeDistanceAlert;
        } else {
            self.eyeDistPill.textColor = [UIColor colorWithRed:0.45 green:0.95 blue:0.75 alpha:1.0];
            self.closeDistanceBanner.hidden = YES;
        }
    } else {
        self.closeDistanceBanner.hidden = YES;
        self.eyeDistPill.hidden = !self.showEyeDistance;
        self.eyeDistPill.text = @" 👁 搜眼中 ";
        self.eyeDistPill.textColor = [UIColor colorWithRed:1.0 green:0.88 blue:0.45 alpha:1.0];
        self.eyeNotFoundBanner.hidden = ((now - self.lastEyeSeenTime) < 3.0);
    }
}

// MARK: - Gestures (1:1 Official TDPlayerViewGesture: VR Look, Zoom/Pan, Video Seek/Brightness)

- (void)onToggleHUD {
    self.hudVisible = !self.hudVisible;
    self.topBar.hidden = !self.hudVisible;
    BOOL showBottom = self.hudVisible && (self.isPlayingVideo || self.playlist.count > 1);
    self.bottomBar.hidden = !showBottom;
    [self setNeedsStatusBarAppearanceUpdate];
}

- (void)onDoubleTap {
    if ([self.v3dView isPanoramaFormat] || self.v3dView.zoomScale > 1.02f) {
        [self.v3dView resetViewTransform];
        [self showToast:@"已重置视角与缩放"];
    } else if (self.isPlayingVideo) {
        [self onPlayPause];
    } else {
        [self.v3dView resetViewTransform];
    }
}

- (void)onPanGesture:(UIPanGestureRecognizer *)pan {
    CGPoint pt = [pan locationInView:self.v3dView];
    CGPoint trans = [pan translationInView:self.v3dView];
    CGFloat W = MAX(1.0, self.v3dView.bounds.size.width);
    CGFloat H = MAX(1.0, self.v3dView.bounds.size.height);

    if (pan.state == UIGestureRecognizerStateBegan) {
        self.lastPanPoint = pt;
        if ([self.v3dView isPanoramaFormat]) {
            self.panMode = 1;
            self.gestureStartVrX = self.v3dView.vrRatioX;
            self.gestureStartVrY = self.v3dView.vrRatioY;
            self.gestureStartFov = self.v3dView.vrFov;
        } else if (self.v3dView.zoomScale > 1.02f) {
            self.panMode = 2;
        } else if (self.isPlayingVideo) {
            CGPoint vel = [pan velocityInView:self.v3dView];
            if (fabs(vel.x) >= fabs(vel.y)) {
                self.panMode = 4; // Seek
                self.panStartVideoSec = self.player.currentItem ? CMTimeGetSeconds(self.player.currentTime) : 0;
            } else if (pt.x < W * 0.5) {
                self.panMode = 3; // Left-half brightness
                self.panStartBrightness = [UIScreen mainScreen].brightness;
            } else {
                self.panMode = 0;
            }
        } else {
            self.panMode = 0;
        }
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        if (self.panMode == 1) {
            // VR 180°/360° panoramic rotation (radians)
            float dyaw = (float)(trans.x / W) * (float)M_PI;
            float dpitch = (float)(trans.y / H) * (float)M_PI_2;
            [self.v3dView operatePanoramaRatioX:(self.gestureStartVrX + dpitch)
                                         ratioY:(self.gestureStartVrY - dyaw)
                                            fov:self.gestureStartFov];
        } else if (self.panMode == 2) {
            // Zoomed viewport pan
            float dx = (float)((pt.x - self.lastPanPoint.x) / W) / MAX(1.0f, self.v3dView.zoomScale);
            float dy = (float)((pt.y - self.lastPanPoint.y) / H) / MAX(1.0f, self.v3dView.zoomScale);
            [self.v3dView panZoomOffsetX:dx offsetY:dy];
            self.lastPanPoint = pt;
        } else if (self.panMode == 3) {
            CGFloat nb = MAX(0.05, MIN(1.0, self.panStartBrightness - trans.y / H));
            [UIScreen mainScreen].brightness = nb;
            [self showToast:[NSString stringWithFormat:@"亮度 %.0f%%", nb * 100.0]];
        } else if (self.panMode == 4 && self.player.currentItem) {
            double dur = CMTimeGetSeconds(self.player.currentItem.duration);
            if (isfinite(dur) && dur > 1.0) {
                double target = MAX(0.0, MIN(dur, self.panStartVideoSec + (trans.x / W) * 90.0));
                [self showToast:[NSString stringWithFormat:@"跳转 %02d:%02d / %02d:%02d",
                                 (int)target / 60, (int)target % 60, (int)dur / 60, (int)dur % 60]];
            }
        }
    } else if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        if (self.panMode == 4 && self.player.currentItem) {
            double dur = CMTimeGetSeconds(self.player.currentItem.duration);
            if (isfinite(dur) && dur > 1.0) {
                double target = MAX(0.0, MIN(dur, self.panStartVideoSec + (trans.x / W) * 90.0));
                [self.player seekToTime:CMTimeMakeWithSeconds(target, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
            }
        }
        self.panMode = 0;
    }
}

- (void)onPinchGesture:(UIPinchGestureRecognizer *)pinch {
    if (pinch.state == UIGestureRecognizerStateBegan) {
        self.gestureStartFov = self.v3dView.vrFov;
        self.gestureStartZoom = self.v3dView.zoomScale;
    } else if (pinch.state == UIGestureRecognizerStateChanged) {
        if ([self.v3dView isPanoramaFormat]) {
            float newFov = self.gestureStartFov / MAX(0.3f, (float)pinch.scale);
            [self.v3dView operatePanoramaRatioX:self.v3dView.vrRatioX ratioY:self.v3dView.vrRatioY fov:newFov];
        } else {
            CGPoint c = [pinch locationInView:self.v3dView];
            float cx = (float)(c.x / MAX(1.0, self.v3dView.bounds.size.width));
            float cy = (float)(c.y / MAX(1.0, self.v3dView.bounds.size.height));
            float newZoom = self.gestureStartZoom * (float)pinch.scale;
            [self.v3dView setZoomScale:newZoom centerX:cx centerY:cy];
        }
    }
}

// MARK: - Built-in Multi-Mode Test Library (SBS, 2D AI, TB, VR 180°, VR 360°)

- (nullable UIImage *)repackSBSImageToTB:(UIImage *)sbs {
    if (!sbs.CGImage) return nil;
    CGFloat w = sbs.size.width;
    CGFloat h = sbs.size.height;
    CGFloat halfW = floor(w * 0.5);
    if (halfW < 4 || h < 4) return nil;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(halfW, h * 2.0) format:fmt];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        // Left eye on top, right eye on bottom
        CGImageRef leftCG = CGImageCreateWithImageInRect(sbs.CGImage, CGRectMake(0, 0, halfW * sbs.scale, h * sbs.scale));
        CGImageRef rightCG = CGImageCreateWithImageInRect(sbs.CGImage, CGRectMake(halfW * sbs.scale, 0, halfW * sbs.scale, h * sbs.scale));
        if (leftCG) {
            [[UIImage imageWithCGImage:leftCG] drawInRect:CGRectMake(0, 0, halfW, h)];
            CGImageRelease(leftCG);
        }
        if (rightCG) {
            [[UIImage imageWithCGImage:rightCG] drawInRect:CGRectMake(0, h, halfW, h)];
            CGImageRelease(rightCG);
        }
    }];
}

- (void)loadBuiltInSampleAtIndex:(NSInteger)sampleIdx {
    [self stopVideoPlayback];
    [self.v3dView resetViewTransform];

    NSString *p1 = ProtoPathForBundleResource(@"preview1.png");
    UIImage *giraffe = p1 ? [UIImage imageWithContentsOfFile:p1] : nil;

    NSInteger idx = sampleIdx % 7;
    UIImage *img = nil;
    int inType = 1;
    NSString *label = @"";

    switch (idx) {
        case 0:
            img = giraffe; inType = 1; label = @"测试 1/7：官方 3D 左右 (长颈鹿)"; break;
        case 1: {
            NSString *p = ProtoPathForBundleResource(@"adjust03.jpg");
            img = p ? [UIImage imageWithContentsOfFile:p] : giraffe;
            inType = 1; label = @"测试 2/7：官方 3D 左右 (测试图2)"; break;
        }
        case 2: {
            NSString *p = ProtoPathForBundleResource(@"adjust02.jpg");
            img = p ? [UIImage imageWithContentsOfFile:p] : giraffe;
            inType = 1; label = @"测试 3/7：官方 3D 左右 (测试图3)"; break;
        }
        case 3: {
            NSString *p = ProtoPathForBundleResource(@"adjust_bg.jpg");
            img = p ? [UIImage imageWithContentsOfFile:p] : giraffe;
            inType = 0; label = @"测试 4/7：2D 实景 (AI 实时转 3D)"; break;
        }
        case 4:
            img = [self repackSBSImageToTB:giraffe] ?: giraffe;
            inType = 2; label = @"测试 5/7：3D 上下 (TB 格式)"; break;
        case 5:
            img = giraffe; inType = 5; label = @"测试 6/7：VR 180° 左右 (单指拖视角)"; break;
        case 6:
            img = giraffe; inType = 7; label = @"测试 7/7：VR 360° 左右 (单指拖视角)"; break;
    }

    if (img) {
        self.v3dView.outTextureType = 0;
        self.v3dView.inTextureType = inType;
        [self.v3dView showImage:img];
        if (sampleIdx > 0) [self showToast:label];
    }
}

- (void)onCycleSample {
    static NSInteger sIdx = 0;
    sIdx = (sIdx + 1) % 7;
    [self loadBuiltInSampleAtIndex:sIdx];
}

// MARK: - Media Sources (Multi-Select Album, Files, Network URL, 3D Camera)

- (void)onPickPhotoOrVideo {
    PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
    cfg.selectionLimit = 20;
    cfg.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[PHPickerFilter.videosFilter, PHPickerFilter.imagesFilter]];
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:cfg];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)onPickFile {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeMovie, UTTypeVideo, UTTypeImage] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)onOpenURLPrompt {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"播放在线 3D/2D 视频 URL"
                                                                message:@"支持 MP4 / MOV / HLS (.m3u8) 音视频直链"
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://example.com/demo_3d_sbs.mp4";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"播放" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *txt = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSURL *u = [NSURL URLWithString:txt];
        if (u && u.scheme.length) {
            ProtoMediaItem *item = [[ProtoMediaItem alloc] init];
            item.isVideo = YES;
            item.videoURL = u;
            item.title = u.lastPathComponent ?: @"网络视频";
            item.preferredInType = -1;
            [self loadPlaylist:@[item] startAt:0];
        } else {
            [self showToast:@"URL 格式无效"];
        }
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onOpen3DCamera {
    BOOL wasEye = self.v3dView.eyeTrackingEnabled;
    self.v3dView.eyeTrackingEnabled = NO;
    self.v3dView.mtkView.paused = YES;
    Proto3DCameraVC *cam = [[Proto3DCameraVC alloc] init];
    cam.modalPresentationStyle = UIModalPresentationFullScreen;
    __weak ProtoPlayerVC *weakSelf = self;
    cam.onCapturedSBSImage = ^(UIImage * _Nullable sbsImage) {
        weakSelf.v3dView.mtkView.paused = NO;
        weakSelf.v3dView.eyeTrackingEnabled = wasEye;
        if (!sbsImage) return;
        ProtoMediaItem *item = [[ProtoMediaItem alloc] init];
        item.isVideo = NO;
        item.image = sbsImage;
        item.title = @"3D 相机拍摄";
        item.preferredInType = 1; // SBS
        [weakSelf loadPlaylist:@[item] startAt:0];
        [weakSelf showToast:@"已生成 3D 照片并保存到相册"];
    };
    [self presentViewController:cam animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (!results.count) return;

    NSMutableArray<ProtoMediaItem *> *loaded = [NSMutableArray arrayWithCapacity:results.count];
    for (NSUInteger i = 0; i < results.count; i++) [loaded addObject:(id)[NSNull null]];

    dispatch_group_t grp = dispatch_group_create();
    for (NSUInteger i = 0; i < results.count; i++) {
        NSItemProvider *prov = results[i].itemProvider;
        if ([prov hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
            dispatch_group_enter(grp);
            [prov loadFileRepresentationForTypeIdentifier:UTTypeMovie.identifier completionHandler:^(NSURL * _Nullable url, NSError * _Nullable error) {
                if (url) {
                    NSString *name = [NSString stringWithFormat:@"%lu_%@", (unsigned long)i, url.lastPathComponent];
                    NSString *dst = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
                    [[NSFileManager defaultManager] removeItemAtPath:dst error:nil];
                    [[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:dst] error:nil];
                    ProtoMediaItem *m = [[ProtoMediaItem alloc] init];
                    m.isVideo = YES;
                    m.videoURL = [NSURL fileURLWithPath:dst];
                    m.title = url.lastPathComponent;
                    m.preferredInType = -1;
                    @synchronized(loaded) { loaded[i] = m; }
                }
                dispatch_group_leave(grp);
            }];
        } else if ([prov canLoadObjectOfClass:[UIImage class]]) {
            dispatch_group_enter(grp);
            [prov loadObjectOfClass:[UIImage class] completionHandler:^(__kindof id<NSItemProviderReading> _Nullable object, NSError * _Nullable error) {
                if ([object isKindOfClass:[UIImage class]]) {
                    ProtoMediaItem *m = [[ProtoMediaItem alloc] init];
                    m.isVideo = NO;
                    m.image = (UIImage *)object;
                    m.title = [NSString stringWithFormat:@"相册图片 %lu", (unsigned long)(i + 1)];
                    m.preferredInType = -1;
                    @synchronized(loaded) { loaded[i] = m; }
                }
                dispatch_group_leave(grp);
            }];
        }
    }

    dispatch_group_notify(grp, dispatch_get_main_queue(), ^{
        NSMutableArray<ProtoMediaItem *> *clean = [NSMutableArray array];
        for (id obj in loaded) {
            if ([obj isKindOfClass:[ProtoMediaItem class]]) [clean addObject:obj];
        }
        if (clean.count) {
            [self loadPlaylist:clean startAt:0];
        }
    });
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSMutableArray<ProtoMediaItem *> *items = [NSMutableArray array];
    for (NSURL *url in urls) {
        NSString *ext = url.pathExtension.lowercaseString;
        if ([@[@"png", @"jpg", @"jpeg", @"heic", @"webp", @"bmp"] containsObject:ext]) {
            UIImage *img = [UIImage imageWithContentsOfFile:url.path];
            if (img) {
                ProtoMediaItem *m = [[ProtoMediaItem alloc] init];
                m.isVideo = NO;
                m.image = img;
                m.title = url.lastPathComponent;
                m.preferredInType = -1;
                [items addObject:m];
            }
        } else {
            ProtoMediaItem *m = [[ProtoMediaItem alloc] init];
            m.isVideo = YES;
            m.videoURL = url;
            m.title = url.lastPathComponent;
            m.preferredInType = -1;
            [items addObject:m];
        }
    }
    if (items.count) [self loadPlaylist:items startAt:0];
}

// MARK: - Playlist Playback

- (void)loadPlaylist:(NSArray<ProtoMediaItem *> *)items startAt:(NSInteger)index {
    [self.playlist removeAllObjects];
    [self.playlist addObjectsFromArray:items];
    self.playlistIndex = MAX(0, MIN((NSInteger)items.count - 1, index));
    [self playCurrentPlaylistItem];
}

- (void)playCurrentPlaylistItem {
    if (self.playlistIndex < 0 || self.playlistIndex >= (NSInteger)self.playlist.count) return;
    ProtoMediaItem *item = self.playlist[self.playlistIndex];
    [self.v3dView resetViewTransform];

    if (item.preferredInType >= 0) {
        self.v3dView.inTextureType = item.preferredInType;
    }

    if (item.isVideo && item.videoURL) {
        [self playVideoAtURL:item.videoURL];
    } else if (item.image) {
        [self stopVideoPlayback];
        if (item.preferredInType < 0 && self.autoDetect3D && ![self.v3dView isPanoramaFormat]) {
            BOOL is3D = [self.v3dView detectIs3DImage:item.image];
            self.v3dView.inTextureType = is3D ? 1 : 0;
            [self showToast:is3D ? @"自动识别：3D 左右片源" : @"自动识别：2D 片源 (AI转3D)"];
        }
        [self.v3dView showImage:item.image];
        [self updateBottomBarVisibility];
    }
    [self updatePlaylistUI];
}

- (void)updatePlaylistUI {
    BOOL multi = (self.playlist.count > 1);
    self.prevItemBtn.hidden = !multi;
    self.nextItemBtn.hidden = !multi;
    self.playlistLabel.text = multi ? [NSString stringWithFormat:@"%ld/%lu", (long)(self.playlistIndex + 1), (unsigned long)self.playlist.count] : @"";
    self.playPauseBtn.hidden = !self.isPlayingVideo;
    self.progressSlider.hidden = !self.isPlayingVideo;
    self.timeLabel.hidden = !self.isPlayingVideo;
    [self updateBottomBarVisibility];
}

- (void)updateBottomBarVisibility {
    self.bottomBar.hidden = (!self.hudVisible || (!self.isPlayingVideo && self.playlist.count <= 1));
}

- (void)onPrevItem {
    if (self.playlist.count <= 1) return;
    self.playlistIndex = (self.playlistIndex - 1 + (NSInteger)self.playlist.count) % (NSInteger)self.playlist.count;
    [self playCurrentPlaylistItem];
}

- (void)onNextItem {
    if (self.playlist.count <= 1) return;
    self.playlistIndex = (self.playlistIndex + 1) % (NSInteger)self.playlist.count;
    [self playCurrentPlaylistItem];
}

// MARK: - Local/Remote AVPlayer -> V3DMTKView::setupVideo: Pipeline (1:1 Official TDCusAVPlayer!)

- (void)stopVideoPlayback {
    self.isPlayingVideo = NO;
    self.videoAutoDetectDone = NO;
    [self.videoLink invalidate];
    self.videoLink = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [self.player pause];
    self.player = nil;
    self.videoOutput = nil;
    [self updateBottomBarVisibility];
}

- (void)playVideoAtURL:(NSURL *)url {
    [self stopVideoPlayback];

    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    NSDictionary *attrs = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) };
    AVPlayerItemVideoOutput *output = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:attrs];
    [item addOutput:output];

    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    self.player = player;
    self.videoOutput = output;
    self.isPlayingVideo = YES;
    self.videoAutoDetectDone = NO;
    [self.playPauseBtn setTitle:@"暂停" forState:UIControlStateNormal];
    [self updatePlaylistUI];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onVideoDidEnd:)
                                                 name:AVPlayerItemDidPlayToEndTimeNotification
                                               object:item];

    self.videoLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onVideoTick:)];
    [self.videoLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    [player play];
}

- (void)onVideoDidEnd:(NSNotification *)note {
    if (self.playControlMode == ProtoPlayControlSingleLoop) {
        [self.player seekToTime:kCMTimeZero];
        [self.player play];
    } else if (self.playControlMode == ProtoPlayControlListLoop && self.playlist.count > 1) {
        [self onNextItem];
    } else {
        // Single play: pause at end
        [self.playPauseBtn setTitle:@"重播" forState:UIControlStateNormal];
    }
}

- (void)onVideoTick:(CADisplayLink *)link {
    if (!self.videoOutput || !self.player) return;
    CMTime itemTime = [self.videoOutput itemTimeForHostTime:link.timestamp + link.duration];
    if ([self.videoOutput hasNewPixelBufferForItemTime:itemTime]) {
        CVPixelBufferRef pb = [self.videoOutput copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
        if (pb) {
            if (!self.videoAutoDetectDone && self.autoDetect3D && ![self.v3dView isPanoramaFormat]) {
                self.videoAutoDetectDone = YES;
                BOOL is3D = [self.v3dView detectIs3DPixelBuffer:pb];
                self.v3dView.inTextureType = is3D ? 1 : 0;
                [self showToast:is3D ? @"视频自动识别：3D 左右片源" : @"视频自动识别：2D 片源 (AI转3D)"];
            }
            [self.v3dView setupVideo:pb];
            CVPixelBufferRelease(pb);
        }
    }
}

- (void)onPlayPause {
    if (!self.player) return;
    if (self.player.rate > 0.01f) {
        [self.player pause];
        [self.playPauseBtn setTitle:@"播放" forState:UIControlStateNormal];
    } else {
        if (self.player.currentItem) {
            double cur = CMTimeGetSeconds(self.player.currentTime);
            double dur = CMTimeGetSeconds(self.player.currentItem.duration);
            if (isfinite(dur) && dur > 0.5 && cur >= dur - 0.3) {
                [self.player seekToTime:kCMTimeZero];
            }
        }
        [self.player play];
        [self.playPauseBtn setTitle:@"暂停" forState:UIControlStateNormal];
    }
}

- (void)onSeekDown { self.isSeeking = YES; }
- (void)onSeekUp {
    self.isSeeking = NO;
    if (!self.player.currentItem) return;
    double dur = CMTimeGetSeconds(self.player.currentItem.duration);
    if (isfinite(dur) && dur > 0.1) {
        CMTime t = CMTimeMakeWithSeconds(dur * self.progressSlider.value, 600);
        [self.player seekToTime:t toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    }
}

// MARK: - Top Bar Actions (Settings, Screenshot, Orientation)

- (void)onOpenSettings {
    ProtoSettingsVC *vc = [[ProtoSettingsVC alloc] init];
    vc.v3dView = self.v3dView;
    vc.delegate = self;
    vc.playControlMode = self.playControlMode;
    vc.showEyeDistance = self.showEyeDistance;
    vc.showEyeDistanceAlert = self.showEyeDistanceAlert;
    vc.autoDetect3D = self.autoDetect3D;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)onCaptureScreenshot {
    UIImage *shot = [self.v3dView capture3DScreenshot];
    if (shot) {
        UIImageWriteToSavedPhotosAlbum(shot, nil, nil, nil);
        [self showToast:@"已保存 3D 截屏到系统相册"];
    } else {
        [self showToast:@"截屏失败，请稍后重试"];
    }
}

- (void)onToggleOrientation {
    BOOL isLandscape = (self.view.bounds.size.width > self.view.bounds.size.height);
    UIInterfaceOrientationMask target = isLandscape ? UIInterfaceOrientationMaskPortrait : UIInterfaceOrientationMaskLandscapeRight;
    if (@available(iOS 16.0, *)) {
        UIWindowScene *ws = self.view.window.windowScene;
        if (ws) {
            UIWindowSceneGeometryPreferencesIOS *prefs = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:target];
            [ws requestGeometryUpdateWithPreferences:prefs errorHandler:nil];
        }
    }
}

// MARK: - ProtoSettingsDelegate

- (void)settingsDidChangePlayControl:(ProtoPlayControlMode)mode {
    self.playControlMode = mode;
}

- (void)settingsDidChangeShowEyeDistance:(BOOL)show {
    self.showEyeDistance = show;
    [self handleEyeDistanceUpdate:self.v3dView.eyeDistanceMM];
}

- (void)settingsDidChangeShowEyeDistanceAlert:(BOOL)show {
    self.showEyeDistanceAlert = show;
    [self handleEyeDistanceUpdate:self.v3dView.eyeDistanceMM];
}

- (void)settingsDidChangeAutoDetect3D:(BOOL)enabled {
    self.autoDetect3D = enabled;
}

- (void)settingsDidRequestAutoCalib {
    [self onAutoCalib];
}

- (void)settingsDidRequestManualCalib {
    [self onManualCalib];
}

- (void)settingsDidRequestSync3DFan {
    [self onSync3DFan];
}

- (void)settingsDidRequestResetTransform {
    [self showToast:@"已重置缩放与全景视角"];
}

- (void)settingsDidRequestToast:(NSString *)message {
    [self showToast:message];
}

// MARK: - Calibration & 3DFan Sync

- (void)onManualCalib {
    BOOL wasEye = self.v3dView.eyeTrackingEnabled;
    self.v3dView.eyeTrackingEnabled = NO;
    self.v3dView.mtkView.paused = YES;
    ProtoManualCalibVC *vc = [[ProtoManualCalibVC alloc] init];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    __weak ProtoPlayerVC *weakSelf = self;
    vc.onCompleted = ^(BOOL saved) {
        weakSelf.v3dView.mtkView.paused = NO;
        if (saved) {
            [weakSelf.v3dView reloadCalibrationParams];
            [weakSelf showToast:@"手动校准参数已保存并生效"];
        }
        weakSelf.v3dView.eyeTrackingEnabled = wasEye;
    };
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)onAutoCalib {
    BOOL wasEye = self.v3dView.eyeTrackingEnabled;
    self.v3dView.eyeTrackingEnabled = NO;
    self.v3dView.mtkView.paused = YES;
    ProtoAutoCalibVC *vc = [[ProtoAutoCalibVC alloc] init];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    __weak ProtoPlayerVC *weakSelf = self;
    vc.onCompleted = ^(BOOL saved) {
        weakSelf.v3dView.mtkView.paused = NO;
        if (saved) {
            [weakSelf.v3dView reloadCalibrationParams];
            [weakSelf showToast:@"自动校准参数已保存并生效"];
        }
        weakSelf.v3dView.eyeTrackingEnabled = wasEye;
    };
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)onSync3DFan {
    NSString *scheme = (NSClassFromString(@"LCSharedUtils") != nil) ? @"livecontainer" : @"live3dproto";
    NSString *urlStr = [NSString stringWithFormat:@"tdconnect://getConfig?appid=3dconnect&ver=2.0&backurl=%@&appname=Live3DProto", scheme];
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:urlStr] options:@{} completionHandler:nil];
}

- (void)reloadAfter3DFanSync {
    [self.v3dView reloadCalibrationParams];
    [self showToast:@"已加载 3D饭 同步参数"];
}

// MARK: - HUD Refresh Loop

- (void)refreshHUD {
    Class cls = ProtoGetMS3DApiClass();
    BOOL calib = (cls && [cls respondsToSelector:@selector(checkADJustData)]) ? [(id)cls checkADJustData] : NO;
    self.diagLabel.text = [NSString stringWithFormat:@"%@ | 校:%@ ret:%d",
                           self.v3dView.debugSummary, calib ? @"✓" : @"✗", self.v3dView.initReturnCode];

    [self handleEyeDistanceUpdate:self.v3dView.eyeDistanceMM];

    if (self.isPlayingVideo && self.player.currentItem && !self.isSeeking) {
        double cur = CMTimeGetSeconds(self.player.currentTime);
        double dur = CMTimeGetSeconds(self.player.currentItem.duration);
        if (isfinite(cur) && isfinite(dur) && dur > 0.1) {
            self.progressSlider.value = (float)(cur / dur);
            self.timeLabel.text = [NSString stringWithFormat:@"%02d:%02d/%02d:%02d",
                                   (int)cur / 60, (int)cur % 60, (int)dur / 60, (int)dur % 60];
        }
    }
}

@end
