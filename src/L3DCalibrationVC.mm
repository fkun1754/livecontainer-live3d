#import "L3DCalibrationVC.h"
#import "L3DEngine.h"
#import "L3DMetalHook.h"
#import "L3DPathAndHooks.h"
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>

@interface L3DCalibrationVC () <MTKViewDelegate>
@property (nonatomic, strong) MTKView *mtkView;
@property (nonatomic, strong, nullable) id<MTLTexture> patternTexture;
@property (nonatomic, strong) NSArray<NSString *> *patternFiles;
@property (nonatomic, assign) NSInteger patternIndex;

@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *moveLabel;
@property (nonatomic, strong) UILabel *rotateLabel;
@property (nonatomic, strong) UILabel *wpLabel;
@property (nonatomic, strong) UILabel *dLabel;
@property (nonatomic, strong) UILabel *cotLabel;
@end

@implementation L3DCalibrationVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];

    self.patternFiles = @[
        @"newredblue.png",
        @"adjust00.jpg",
        @"adjust02.jpg",
        @"adjust03.jpg",
        @"adjust05.jpg",
        @"adjust06.jpg",
    ];
    self.patternIndex = 0;

    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    self.mtkView = [[MTKView alloc] initWithFrame:self.view.bounds device:device];
    self.mtkView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.mtkView.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    self.mtkView.framebufferOnly = NO;
    self.mtkView.contentScaleFactor = [UIScreen mainScreen].nativeScale;
    self.mtkView.preferredFramesPerSecond = 30;
    self.mtkView.delegate = self;
    if ([self.mtkView.layer isKindOfClass:[CAMetalLayer class]]) {
        L3DMarkOwnMetalLayer((CAMetalLayer *)self.mtkView.layer);
    }
    [self.view addSubview:self.mtkView];

    [[L3DEngine shared] ensureInitializedWithDevice:device];
    [self loadCurrentPatternTexture];
    [self buildOverlayUI];
    [self refreshLabels];
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (void)loadCurrentPatternTexture {
    id<MTLDevice> dev = self.mtkView.device;
    if (!dev) return;

    NSString *fname = self.patternFiles[self.patternIndex % self.patternFiles.count];
    NSString *path = L3DPathForResourceFile(fname);
    if (path) {
        MTKTextureLoader *loader = [[MTKTextureLoader alloc] initWithDevice:dev];
        NSError *err = nil;
        NSDictionary *opts = @{
            MTKTextureLoaderOptionSRGB: @NO,
            MTKTextureLoaderOptionTextureUsage: @(MTLTextureUsageShaderRead),
        };
        id<MTLTexture> tex = [loader newTextureWithContentsOfURL:[NSURL fileURLWithPath:path] options:opts error:&err];
        if (tex) {
            self.patternTexture = tex;
            return;
        }
    }

    // Fallback: procedural Red (Left) / Blue (Right) SBS calibration texture (1024x512)
    NSUInteger w = 1024, h = 512;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:w
                                                                                   height:h
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:desc];
    NSMutableData *pixels = [NSMutableData dataWithLength:w * h * 4];
    uint8_t *buf = (uint8_t *)pixels.mutableBytes;
    for (NSUInteger y = 0; y < h; y++) {
        for (NSUInteger x = 0; x < w; x++) {
            NSUInteger idx = (y * w + x) * 4;
            if (x < w / 2) {
                // Left eye: Red
                buf[idx + 0] = 30;  // B
                buf[idx + 1] = 30;  // G
                buf[idx + 2] = 240; // R
                buf[idx + 3] = 255; // A
            } else {
                // Right eye: Blue
                buf[idx + 0] = 240; // B
                buf[idx + 1] = 80;  // G
                buf[idx + 2] = 30;  // R
                buf[idx + 3] = 255; // A
            }
        }
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:buf bytesPerRow:w * 4];
    self.patternTexture = tex;
}

- (void)buildOverlayUI {
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark];
    UIVisualEffectView *blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
    blurView.layer.cornerRadius = 16;
    blurView.clipsToBounds = YES;
    blurView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:blurView];
    self.panelView = blurView;

    [NSLayoutConstraint activateConstraints:@[
        [blurView.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:14],
        [blurView.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-14],
        [blurView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-14],
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [blurView.contentView addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:blurView.contentView.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:blurView.contentView.bottomAnchor constant:-12],
        [stack.leadingAnchor constraintEqualToAnchor:blurView.contentView.leadingAnchor constant:14],
        [stack.trailingAnchor constraintEqualToAnchor:blurView.contentView.trailingAnchor constant:-14],
    ]];

    // Header row
    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.distribution = UIStackViewDistributionEqualSpacing;

    UILabel *title = [[UILabel alloc] init];
    title.text = @"裸眼 3D 光学膜校准 (全局共享)";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:15];
    [header addArrangedSubview:title];

    UIButton *nextImgBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [nextImgBtn setTitle:@"切换校准图" forState:UIControlStateNormal];
    [nextImgBtn setTitleColor:[UIColor systemTealColor] forState:UIControlStateNormal];
    nextImgBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [nextImgBtn addTarget:self action:@selector(onNextPattern) forControlEvents:UIControlEventTouchUpInside];
    [header addArrangedSubview:nextImgBtn];

    [stack addArrangedSubview:header];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.textColor = [UIColor lightGrayColor];
    self.statusLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.statusLabel.numberOfLines = 1;
    [stack addArrangedSubview:self.statusLabel];

    self.moveLabel = [self addStepperRowTo:stack title:@"相位 (Move)" decAction:@selector(onMoveDec) incAction:@selector(onMoveInc)];
    self.rotateLabel = [self addStepperRowTo:stack title:@"倾角 (Rotate)" decAction:@selector(onRotateDec) incAction:@selector(onRotateInc)];
    self.wpLabel = [self addStepperRowTo:stack title:@"节距 (WpFix)" decAction:@selector(onWpDec) incAction:@selector(onWpInc)];
    self.dLabel = [self addStepperRowTo:stack title:@"视距 (DFix)" decAction:@selector(onDDec) incAction:@selector(onDInc)];
    self.cotLabel = [self addStepperRowTo:stack title:@"斜率 (CotFix)" decAction:@selector(onCotDec) incAction:@selector(onCotInc)];

    // Footer buttons
    UIStackView *footer = [[UIStackView alloc] init];
    footer.axis = UILayoutConstraintAxisHorizontal;
    footer.spacing = 10;
    footer.distribution = UIStackViewDistributionFillEqually;

    UIButton *resetBtn = [self makeActionButton:@"重置" color:[UIColor systemOrangeColor] action:@selector(onReset)];
    UIButton *saveBtn = [self makeActionButton:@"保存全局配置" color:[UIColor systemGreenColor] action:@selector(onSave)];
    UIButton *closeBtn = [self makeActionButton:@"完成返回" color:[UIColor systemBlueColor] action:@selector(onClose)];
    [footer addArrangedSubview:resetBtn];
    [footer addArrangedSubview:saveBtn];
    [footer addArrangedSubview:closeBtn];
    [stack addArrangedSubview:footer];
}

- (UILabel *)addStepperRowTo:(UIStackView *)parent title:(NSString *)title decAction:(SEL)dec incAction:(SEL)inc {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 8;
    row.alignment = UIStackViewAlignmentCenter;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title;
    lbl.textColor = [UIColor whiteColor];
    lbl.font = [UIFont systemFontOfSize:13];
    [lbl setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *valLbl = [[UILabel alloc] init];
    valLbl.textColor = [UIColor systemYellowColor];
    valLbl.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    valLbl.textAlignment = NSTextAlignmentRight;
    [valLbl.widthAnchor constraintGreaterThanOrEqualToConstant:74].active = YES;

    UIButton *btnDec = [self makeStepButton:@"−" action:dec];
    UIButton *btnInc = [self makeStepButton:@"+" action:inc];

    [row addArrangedSubview:lbl];
    [row addArrangedSubview:valLbl];
    [row addArrangedSubview:btnDec];
    [row addArrangedSubview:btnInc];
    [parent addArrangedSubview:row];
    return valLbl;
}

- (UIButton *)makeStepButton:(NSString *)title action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    b.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    b.layer.cornerRadius = 8;
    [b.widthAnchor constraintEqualToConstant:44].active = YES;
    [b.heightAnchor constraintEqualToConstant:32].active = YES;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton *)makeActionButton:(NSString *)title color:(UIColor *)color action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    b.backgroundColor = [color colorWithAlphaComponent:0.85];
    b.layer.cornerRadius = 10;
    [b.heightAnchor constraintEqualToConstant:36].active = YES;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)refreshLabels {
    L3DEngine *e = [L3DEngine shared];
    NSString *fname = self.patternFiles[self.patternIndex % self.patternFiles.count];
    CGSize ds = self.mtkView.drawableSize;
    self.statusLabel.text = [NSString stringWithFormat:@"图:%@ | 物理像素:%.0fx%.0f | S3D:%@",
                             fname, ds.width, ds.height, e.isS3DReady ? @"就绪" : (e.lastErrorMessage ?: @"未加载")];
    self.moveLabel.text = [NSString stringWithFormat:@"%.3f", e.userMove];
    self.rotateLabel.text = [NSString stringWithFormat:@"%.4f", e.userRotate];
    self.wpLabel.text = [NSString stringWithFormat:@"%.5f", e.userWpFix];
    self.dLabel.text = [NSString stringWithFormat:@"%.4f", e.userDFix];
    self.cotLabel.text = [NSString stringWithFormat:@"%.5f", e.handADCotFix];
}

// MARK: - Actions

- (void)onNextPattern {
    self.patternIndex = (self.patternIndex + 1) % self.patternFiles.count;
    [self loadCurrentPatternTexture];
    [self refreshLabels];
}

- (void)onMoveDec { L3DEngine *e = [L3DEngine shared]; [e setUserMove:e.userMove - 0.1]; [self refreshLabels]; }
- (void)onMoveInc { L3DEngine *e = [L3DEngine shared]; [e setUserMove:e.userMove + 0.1]; [self refreshLabels]; }

- (void)onRotateDec { L3DEngine *e = [L3DEngine shared]; [e setUserRotate:e.userRotate - e.userRotateStep]; [self refreshLabels]; }
- (void)onRotateInc { L3DEngine *e = [L3DEngine shared]; [e setUserRotate:e.userRotate + e.userRotateStep]; [self refreshLabels]; }

- (void)onWpDec { L3DEngine *e = [L3DEngine shared]; [e setUserWpFix:e.userWpFix - e.userWpFixStep]; [self refreshLabels]; }
- (void)onWpInc { L3DEngine *e = [L3DEngine shared]; [e setUserWpFix:e.userWpFix + e.userWpFixStep]; [self refreshLabels]; }

- (void)onDDec { L3DEngine *e = [L3DEngine shared]; [e setUserDFix:e.userDFix - e.userDFixStep]; [self refreshLabels]; }
- (void)onDInc { L3DEngine *e = [L3DEngine shared]; [e setUserDFix:e.userDFix + e.userDFixStep]; [self refreshLabels]; }

- (void)onCotDec { L3DEngine *e = [L3DEngine shared]; [e setHandADCotFix:e.handADCotFix - 0.0005]; [self refreshLabels]; }
- (void)onCotInc { L3DEngine *e = [L3DEngine shared]; [e setHandADCotFix:e.handADCotFix + 0.0005]; [self refreshLabels]; }

- (void)onReset {
    [[L3DEngine shared] resetCalibration];
    [self refreshLabels];
}

- (void)onSave {
    [[L3DEngine shared] saveCalibration];
    self.statusLabel.text = @"已保存到 LiveContainer 全局共享目录！";
}

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

// MARK: - MTKViewDelegate

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    [self refreshLabels];
}

- (void)drawInMTKView:(MTKView *)view {
    if (!self.patternTexture) return;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *rpd = view.currentRenderPassDescriptor;
    if (!drawable || !rpd) return;

    // Render calibration image in SBS (Left/Right) 3D mode directly via MS3DApi
    [[L3DEngine shared] renderTexture:self.patternTexture
                           toDrawable:drawable
                 renderPassDescriptor:rpd
                         overrideMode:L3DInputModeSBS];
}

@end
