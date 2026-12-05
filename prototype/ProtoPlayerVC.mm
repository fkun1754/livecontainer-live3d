#import "ProtoPlayerVC.h"
#import "ProtoCalibrationVC.h"
#import "ProtoS3DCore.h"
#import "ProtoV3DMTKView.h"
#import <AVFoundation/AVFoundation.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface ProtoPlayerVC () <PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong) ProtoV3DMTKView *v3dView;

// Local video playback (exact 1:1 AVPlayer + AVPlayerItemVideoOutput -> V3DMTKView::setupVideo:)
@property (nonatomic, strong, nullable) AVPlayer *player;
@property (nonatomic, strong, nullable) AVPlayerItemVideoOutput *videoOutput;
@property (nonatomic, strong, nullable) CADisplayLink *videoLink;
@property (nonatomic, assign) BOOL isPlayingVideo;

// HUD overlay
@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UILabel *diagLabel;
@property (nonatomic, strong) UIView *bottomBar;
@property (nonatomic, strong) UIButton *playPauseBtn;
@property (nonatomic, strong) UISlider *progressSlider;
@property (nonatomic, strong) UILabel *timeLabel;
@property (nonatomic, strong) UIView *settingsDrawer;
@property (nonatomic, assign) BOOL hudVisible;
@property (nonatomic, assign) BOOL drawerVisible;
@property (nonatomic, assign) BOOL isSeeking;

// Settings controls
@property (nonatomic, strong) UISegmentedControl *displaySeg;
@property (nonatomic, strong) UISegmentedControl *sourceSeg;
@property (nonatomic, strong) UISegmentedControl *scaleSeg;
@property (nonatomic, strong) UISwitch *eyeSwitch;
@property (nonatomic, strong) UISwitch *plusSwitch;
@property (nonatomic, strong, nullable) NSTimer *hudTimer;
@end

@implementation ProtoPlayerVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.hudVisible = YES;
    self.drawerVisible = NO;

    // 1. Official 1:1 V3DMTKView
    self.v3dView = [[ProtoV3DMTKView alloc] initWithFrame:self.view.bounds isManualCalibration:NO];
    self.v3dView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.v3dView];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onToggleHUD)];
    [self.v3dView addGestureRecognizer:tap];

    // 2. Build clean HUD + Settings Drawer
    [self buildTopBar];
    [self buildBottomBar];
    [self buildSettingsDrawer];

    // 3. Load default official 3D SBS sample (preview1.png Giraffe!) so 3D works immediately on launch
    [self loadBuiltInSample:@"preview1.png" sourceType:1];

    self.hudTimer = [NSTimer scheduledTimerWithTimeInterval:0.4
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
    b.contentEdgeInsets = UIEdgeInsetsMake(6, 10, 6, 10);
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildTopBar {
    self.topBar = [[UIView alloc] init];
    self.topBar.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.65];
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
        [vStack.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],
        [vStack.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [vStack.bottomAnchor constraintEqualToAnchor:self.topBar.bottomAnchor constant:-8],
    ]];

    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 8;
    btnRow.distribution = UIStackViewDistributionFillProportionally;

    [btnRow addArrangedSubview:[self makeTopBtn:@"相册" color:[UIColor systemBlueColor] action:@selector(onPickPhotoOrVideo)]];
    [btnRow addArrangedSubview:[self makeTopBtn:@"文件" color:[UIColor systemIndigoColor] action:@selector(onPickFile)]];
    [btnRow addArrangedSubview:[self makeTopBtn:@"测试图" color:[UIColor colorWithWhite:0.25 alpha:0.9] action:@selector(onCycleSample)]];
    [btnRow addArrangedSubview:[self makeTopBtn:@"3D 设置" color:[UIColor systemTealColor] action:@selector(onToggleDrawer)]];
    [vStack addArrangedSubview:btnRow];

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
    self.bottomBar.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.65];
    self.bottomBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.bottomBar.hidden = YES; // Shown when playing a video
    [self.view addSubview:self.bottomBar];

    [NSLayoutConstraint activateConstraints:@[
        [self.bottomBar.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.bottomBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.bottomBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 10;
    row.alignment = UIStackViewAlignmentCenter;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self.bottomBar addSubview:row];

    [NSLayoutConstraint activateConstraints:@[
        [row.topAnchor constraintEqualToAnchor:self.bottomBar.topAnchor constant:8],
        [row.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:14],
        [row.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-14],
        [row.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8],
    ]];

    self.playPauseBtn = [self makeTopBtn:@"暂停" color:[UIColor colorWithWhite:0.25 alpha:0.9] action:@selector(onPlayPause)];
    [self.playPauseBtn.widthAnchor constraintEqualToConstant:58].active = YES;

    self.progressSlider = [[UISlider alloc] init];
    self.progressSlider.minimumValue = 0.0;
    self.progressSlider.maximumValue = 1.0;
    [self.progressSlider addTarget:self action:@selector(onSeekDown) forControlEvents:UIControlEventTouchDown];
    [self.progressSlider addTarget:self action:@selector(onSeekUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];

    self.timeLabel = [[UILabel alloc] init];
    self.timeLabel.textColor = [UIColor whiteColor];
    self.timeLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.timeLabel.text = @"00:00";
    [self.timeLabel.widthAnchor constraintEqualToConstant:88].active = YES;

    [row addArrangedSubview:self.playPauseBtn];
    [row addArrangedSubview:self.progressSlider];
    [row addArrangedSubview:self.timeLabel];
}

- (UISegmentedControl *)addSegTo:(UIStackView *)stack title:(NSString *)title items:(NSArray<NSString *> *)items selected:(NSInteger)sel action:(SEL)act {
    UILabel *l = [[UILabel alloc] init];
    l.text = title;
    l.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
    l.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    UISegmentedControl *s = [[UISegmentedControl alloc] initWithItems:items];
    s.selectedSegmentIndex = sel;
    [s addTarget:self action:act forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:l];
    [stack addArrangedSubview:s];
    return s;
}

- (UISwitch *)addSwitchTo:(UIStackView *)stack title:(NSString *)title on:(BOOL)on action:(SEL)act {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    UILabel *l = [[UILabel alloc] init];
    l.text = title;
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:13];
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    [sw addTarget:self action:act forControlEvents:UIControlEventValueChanged];
    [row addArrangedSubview:l];
    [row addArrangedSubview:sw];
    [stack addArrangedSubview:row];
    return sw;
}

- (void)buildSettingsDrawer {
    self.settingsDrawer = [[UIView alloc] init];
    self.settingsDrawer.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.93];
    self.settingsDrawer.layer.cornerRadius = 14;
    self.settingsDrawer.hidden = YES;
    self.settingsDrawer.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.settingsDrawer];

    [NSLayoutConstraint activateConstraints:@[
        [self.settingsDrawer.topAnchor constraintEqualToAnchor:self.topBar.bottomAnchor constant:8],
        [self.settingsDrawer.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-10],
        [self.settingsDrawer.widthAnchor constraintEqualToConstant:300],
        [self.settingsDrawer.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12],
    ]];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.settingsDrawer addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.settingsDrawer.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.settingsDrawer.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.settingsDrawer.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.settingsDrawer.trailingAnchor],
        [scroll.heightAnchor constraintLessThanOrEqualToConstant:430],
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-12],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-12],
    ]];

    self.displaySeg = [self addSegTo:stack title:@"显示模式" items:@[@"3D 合成", @"2D 原画"] selected:0 action:@selector(onDisplayChanged:)];
    self.sourceSeg  = [self addSegTo:stack title:@"片源格式" items:@[@"2D(AI)", @"3D 左右", @"3D 上下"] selected:1 action:@selector(onSourceChanged:)];
    self.scaleSeg   = [self addSegTo:stack title:@"画面比例" items:@[@"标准", @"满屏", @"3D 全宽"] selected:0 action:@selector(onScaleChanged:)];
    self.eyeSwitch  = [self addSwitchTo:stack title:@"人眼跟踪" on:YES action:@selector(onEyeChanged:)];
    self.plusSwitch = [self addSwitchTo:stack title:@"3D 效果增强模式" on:NO action:@selector(onPlusChanged:)];

    UIStackView *calibRow = [[UIStackView alloc] init];
    calibRow.axis = UILayoutConstraintAxisHorizontal;
    calibRow.spacing = 6;
    calibRow.distribution = UIStackViewDistributionFillEqually;
    [calibRow addArrangedSubview:[self makeTopBtn:@"自动校准" color:[UIColor systemIndigoColor] action:@selector(onAutoCalib)]];
    [calibRow addArrangedSubview:[self makeTopBtn:@"手动校准" color:[UIColor systemBlueColor] action:@selector(onManualCalib)]];
    [calibRow addArrangedSubview:[self makeTopBtn:@"3D饭同步" color:[UIColor systemTealColor] action:@selector(onSync3DFan)]];
    [stack addArrangedSubview:calibRow];
}

// MARK: - Built-in Samples & Local Media Picker

- (void)loadBuiltInSample:(NSString *)filename sourceType:(int)inType {
    [self stopVideoPlayback];
    NSString *p = ProtoPathForBundleResource(filename);
    if (!p) return;
    UIImage *img = [UIImage imageWithContentsOfFile:p];
    if (!img) return;
    self.v3dView.inTextureType = inType;
    self.sourceSeg.selectedSegmentIndex = inType;
    [self.v3dView showImage:img];
}

- (void)onCycleSample {
    static NSInteger idx = 0;
    NSArray<NSDictionary *> *samples = @[
        @{@"f": @"preview1.png", @"t": @1},
        @{@"f": @"adjust03.jpg", @"t": @1},
        @{@"f": @"adjust02.jpg", @"t": @1},
        @{@"f": @"adjust_bg.jpg", @"t": @0}, // 2D scene to test 2D->3D AI depth!
    ];
    idx = (idx + 1) % samples.count;
    NSDictionary *s = samples[idx];
    [self loadBuiltInSample:s[@"f"] sourceType:[s[@"t"] intValue]];
}

- (void)onPickPhotoOrVideo {
    PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
    cfg.selectionLimit = 1;
    cfg.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[PHPickerFilter.videosFilter, PHPickerFilter.imagesFilter]];
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:cfg];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)onPickFile {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeMovie, UTTypeVideo, UTTypeImage] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    PHPickerResult *res = results.firstObject;
    if (!res) return;

    NSItemProvider *prov = res.itemProvider;
    if ([prov hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
        [prov loadFileRepresentationForTypeIdentifier:UTTypeMovie.identifier completionHandler:^(NSURL * _Nullable url, NSError * _Nullable error) {
            if (!url) return;
            NSString *dst = [NSTemporaryDirectory() stringByAppendingPathComponent:url.lastPathComponent];
            [[NSFileManager defaultManager] removeItemAtPath:dst error:nil];
            [[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:dst] error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self playVideoAtURL:[NSURL fileURLWithPath:dst]];
            });
        }];
    } else if ([prov canLoadObjectOfClass:[UIImage class]]) {
        [prov loadObjectOfClass:[UIImage class] completionHandler:^(__kindof id<NSItemProviderReading> _Nullable object, NSError * _Nullable error) {
            if ([object isKindOfClass:[UIImage class]]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self stopVideoPlayback];
                    [self.v3dView showImage:(UIImage *)object];
                });
            }
        }];
    }
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    NSString *ext = url.pathExtension.lowercaseString;
    if ([@[@"png", @"jpg", @"jpeg", @"heic", @"webp"] containsObject:ext]) {
        UIImage *img = [UIImage imageWithContentsOfFile:url.path];
        if (img) {
            [self stopVideoPlayback];
            [self.v3dView showImage:img];
        }
    } else {
        [self playVideoAtURL:url];
    }
}

// MARK: - Local AVPlayer -> V3DMTKView::setupVideo: Pipeline (1:1 Official TDCusAVPlayer!)

- (void)stopVideoPlayback {
    self.isPlayingVideo = NO;
    [self.videoLink invalidate];
    self.videoLink = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [self.player pause];
    self.player = nil;
    self.videoOutput = nil;
    self.bottomBar.hidden = YES;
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
    self.bottomBar.hidden = !self.hudVisible;
    [self.playPauseBtn setTitle:@"暂停" forState:UIControlStateNormal];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onVideoDidEnd:)
                                                 name:AVPlayerItemDidPlayToEndTimeNotification
                                               object:item];

    self.videoLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onVideoTick:)];
    [self.videoLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    [player play];
}

- (void)onVideoDidEnd:(NSNotification *)note {
    [self.player seekToTime:kCMTimeZero];
    [self.player play];
}

- (void)onVideoTick:(CADisplayLink *)link {
    if (!self.videoOutput || !self.player) return;
    CMTime itemTime = [self.videoOutput itemTimeForHostTime:link.timestamp + link.duration];
    if ([self.videoOutput hasNewPixelBufferForItemTime:itemTime]) {
        CVPixelBufferRef pb = [self.videoOutput copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
        if (pb) {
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

// MARK: - HUD & Settings Actions

- (void)onToggleHUD {
    self.hudVisible = !self.hudVisible;
    self.topBar.hidden = !self.hudVisible;
    self.bottomBar.hidden = (!self.hudVisible || !self.isPlayingVideo);
    if (!self.hudVisible) {
        self.drawerVisible = NO;
        self.settingsDrawer.hidden = YES;
    }
    [self setNeedsStatusBarAppearanceUpdate];
}

- (void)onToggleDrawer {
    self.drawerVisible = !self.drawerVisible;
    self.settingsDrawer.hidden = !self.drawerVisible;
}

- (void)onDisplayChanged:(UISegmentedControl *)seg {
    self.v3dView.outTextureType = (int)seg.selectedSegmentIndex; // 0=3D, 1=2D
}

- (void)onSourceChanged:(UISegmentedControl *)seg {
    self.v3dView.inTextureType = (int)seg.selectedSegmentIndex; // 0=2D(AI), 1=SBS, 2=TB
    if (self.v3dView.outTextureType != 0) {
        self.v3dView.outTextureType = 0;
        self.displaySeg.selectedSegmentIndex = 0;
    }
}

- (void)onScaleChanged:(UISegmentedControl *)seg {
    self.v3dView.outscaleType = (int)seg.selectedSegmentIndex; // 0=Standard, 1=Fill, 2=FullWidth
}

- (void)onEyeChanged:(UISwitch *)sw {
    self.v3dView.eyeTrackingEnabled = sw.on;
}

- (void)onPlusChanged:(UISwitch *)sw {
    self.v3dView.plusModeEnabled = sw.on;
}

- (void)onManualCalib {
    self.v3dView.mtkView.paused = YES;
    ProtoManualCalibVC *vc = [[ProtoManualCalibVC alloc] init];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    __weak ProtoPlayerVC *weakSelf = self;
    vc.onCompleted = ^(BOOL saved) {
        weakSelf.v3dView.mtkView.paused = NO;
        if (saved) [weakSelf.v3dView reloadCalibrationParams];
    };
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)onAutoCalib {
    self.v3dView.mtkView.paused = YES;
    ProtoAutoCalibVC *vc = [[ProtoAutoCalibVC alloc] init];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    __weak ProtoPlayerVC *weakSelf = self;
    vc.onCompleted = ^(BOOL saved) {
        weakSelf.v3dView.mtkView.paused = NO;
        if (saved) [weakSelf.v3dView reloadCalibrationParams];
    };
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)onSync3DFan {
    // Use livecontainer scheme when running inside LiveContainer, else live3dproto
    NSString *scheme = (NSClassFromString(@"LCSharedUtils") != nil) ? @"livecontainer" : @"live3dproto";
    NSString *urlStr = [NSString stringWithFormat:@"tdconnect://getConfig?appid=3dconnect&ver=2.0&backurl=%@&appname=Live3DProto", scheme];
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:urlStr] options:@{} completionHandler:nil];
}

- (void)reloadAfter3DFanSync {
    [self.v3dView reloadCalibrationParams];
}

- (void)refreshHUD {
    Class cls = ProtoGetMS3DApiClass();
    BOOL calib = (cls && [cls respondsToSelector:@selector(checkADJustData)]) ? [(id)cls checkADJustData] : NO;
    self.diagLabel.text = [NSString stringWithFormat:@"%@ | 校:%@ ret:%d",
                           self.v3dView.debugSummary, calib ? @"✓" : @"✗", self.v3dView.initReturnCode];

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
