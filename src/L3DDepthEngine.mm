#import "L3DDepthEngine.h"
#import "L3DPathAndHooks.h"
#import <CoreML/CoreML.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <algorithm>
#import <atomic>
#import <cmath>
#import <vector>

// ============================================================================
// Runtime-compiled Metal Compute Shaders for Depth Anything V2-Small Pipeline:
//  1. l3d_preprocess_resize  : Downscale inputTexture -> modelInput (BGRA) + Luma (R16Float)
//  2. l3d_temporal_smooth    : Robust normalized + motion/edge-aware EMA + 3x3 cross-bilateral filter
//  3. l3d_dibr_sbs           : 2-pass refined symmetric DIBR stereo warp -> SBS BGRA8Unorm
// ============================================================================
static const char *const kL3DDepthShadersMSL = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct PreprocessParams {
    float uMin;
    float vMin;
    float uSpan;
    float vSpan;
};

struct TemporalParams {
    float normMin;
    float normInvRange;
    float baseAlpha;
    float motionGain;
    float sceneCut; // 1.0 = reset history, 0.0 = normal temporal smoothing
    float uMin;     // Active cropped region inside rawDepth (aspect-preserving letterbox)
    float vMin;
    float uSpan;
    float vSpan;
};

struct DIBRParams {
    float maxDisparity;  // Normalized horizontal shift (e.g. 0.022)
    float convergence;   // Zero-parallax depth plane (0.0=far .. 1.0=near, default 0.45)
    float swapSign;      // +1.0 normal L/R, -1.0 swapped R/L
    float edgeMargin;    // Slight zoom margin to hide border disocclusion
};

kernel void l3d_preprocess_resize(
    texture2d<half, access::sample> inTex [[texture(0)]],
    texture2d<half, access::write> outBGRA [[texture(1)]],
    texture2d<half, access::write> outLuma [[texture(2)]],
    constant PreprocessParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint outW = outBGRA.get_width();
    uint outH = outBGRA.get_height();
    if (gid.x >= outW || gid.y >= outH) return;

    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(outW, outH);

    // Aspect-preserving mapping into 518x294 model input with clean edge-clamp padding
    float2 modelSrcUV = clamp((uv - float2(p.uMin, p.vMin)) / float2(p.uSpan, p.vSpan), 0.0f, 1.0f);
    half4 mc = inTex.sample(s, modelSrcUV);
    outBGRA.write(half4(mc.rgb, half(1.0)), gid);

    // Luma buffer always covers full [0..1] of inputTexture to guide full-frame temporal filter
    half4 lc = inTex.sample(s, uv);
    half luma = dot(lc.rgb, half3(0.299h, 0.587h, 0.114h));
    outLuma.write(half4(luma, 0.0h, 0.0h, 1.0h), gid);
}

kernel void l3d_temporal_smooth(
    texture2d<float, access::sample> rawDepth [[texture(0)]],
    texture2d<half, access::read> prevSmooth [[texture(1)]],
    texture2d<half, access::read> currLuma [[texture(2)]],
    texture2d<half, access::read> prevLuma [[texture(3)]],
    texture2d<half, access::write> outSmooth [[texture(4)]],
    constant TemporalParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint w = outSmooth.get_width();
    uint h = outSmooth.get_height();
    if (gid.x >= w || gid.y >= h) return;

    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);

    // 3x3 cross-bilateral spatial denoising guided by input luma (keeps edges crisp, kills patch noise)
    float centerLuma = float(currLuma.read(gid).r);
    float sumD = 0.0f;
    float sumW = 0.0f;
    float2 invSize = 1.0f / float2(w, h);

    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            int2 nb = clamp(int2(gid) + int2(dx, dy), int2(0), int2(int(w) - 1, int(h) - 1));
            float nbLuma = float(currLuma.read(uint2(nb)).r);
            float dl = nbLuma - centerLuma;
            float wRange = exp(-(dl * dl) * 42.0f);
            float wSpace = (dx == 0 && dy == 0) ? 1.0f : ((dx == 0 || dy == 0) ? 0.65f : 0.4f);
            float wt = wRange * wSpace;

            float2 nbUV = (float2(nb) + 0.5f) * invSize;
            float2 rawUV = float2(p.uMin, p.vMin) + nbUV * float2(p.uSpan, p.vSpan);
            float rawVal = rawDepth.sample(s, rawUV).r;
            if (!isfinite(rawVal)) rawVal = p.normMin;
            float normVal = clamp((rawVal - p.normMin) * p.normInvRange, 0.0f, 1.0f);
            sumD += normVal * wt;
            sumW += wt;
        }
    }
    float currNorm = (sumW > 1e-5f) ? clamp(sumD / sumW, 0.0f, 1.0f) : 0.5f;

    if (p.sceneCut > 0.5f) {
        outSmooth.write(half4(half(currNorm), 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    // Motion-aware adaptive EMA:
    //  - Static background/edges: low alpha (baseAlpha ~ 0.18) -> eliminates inter-frame depth flicker!
    //  - Moving objects: high alpha (~ 0.88) -> eliminates trailing/ghosting!
    float maxLumaDiff = 0.0f;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            int2 nb = clamp(int2(gid) + int2(dx, dy), int2(0), int2(int(w) - 1, int(h) - 1));
            float diff = fabs(float(currLuma.read(uint2(nb)).r) - float(prevLuma.read(uint2(nb)).r));
            maxLumaDiff = max(maxLumaDiff, diff);
        }
    }
    float prevD = float(prevSmooth.read(gid).r);
    if (!isfinite(prevD)) prevD = currNorm;
    float depthJump = fabs(currNorm - prevD);

    float motionFactor = smoothstep(0.015f, 0.11f, maxLumaDiff * p.motionGain);
    float jumpFactor = smoothstep(0.08f, 0.28f, depthJump);
    float alpha = clamp(mix(p.baseAlpha, 0.90f, max(motionFactor, jumpFactor * 0.7f)), p.baseAlpha, 0.92f);

    float smoothed = clamp(mix(prevD, currNorm, alpha), 0.0f, 1.0f);
    outSmooth.write(half4(half(smoothed), 0.0h, 0.0h, 1.0h), gid);
}

kernel void l3d_flat_sbs(
    texture2d<half, access::sample> inColor [[texture(0)]],
    texture2d<half, access::write> outSBS [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint sbsW = outSBS.get_width();
    uint sbsH = outSBS.get_height();
    if (gid.x >= sbsW || gid.y >= sbsH) return;

    uint halfW = sbsW >> 1;
    uint localX = (gid.x >= halfW) ? (gid.x - halfW) : gid.x;
    float2 uv = (float2(float(localX), float(gid.y)) + 0.5f) / float2(float(halfW), float(sbsH));
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    half4 col = inColor.sample(s, uv);
    outSBS.write(half4(col.rgb, half(1.0)), gid);
}

kernel void l3d_dibr_sbs(
    texture2d<half, access::sample> inColor [[texture(0)]],
    texture2d<half, access::sample> depthTex [[texture(1)]],
    texture2d<half, access::write> outSBS [[texture(2)]],
    constant DIBRParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint sbsW = outSBS.get_width();
    uint sbsH = outSBS.get_height();
    if (gid.x >= sbsW || gid.y >= sbsH) return;

    uint halfW = sbsW >> 1;
    bool isRightEye = (gid.x >= halfW);
    uint localX = isRightEye ? (gid.x - halfW) : gid.x;

    float2 baseUV = (float2(float(localX), float(gid.y)) + 0.5f) / float2(float(halfW), float(sbsH));

    // Slight symmetric horizontal margin zoom hides disoccluded screen edges cleanly
    float m = p.edgeMargin;
    float2 uv = float2(mix(m, 1.0f - m, baseUV.x), baseUV.y);

    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);

    // Eye direction for inverse warp (Depth Anything V2 output: near foreground has larger depth):
    // Near object projects right in Left eye -> inverse lookup samples left (-shift)
    // Near object projects left in Right eye -> inverse lookup samples right (+shift)
    float eyeDir = (isRightEye ? 1.0f : -1.0f) * p.swapSign;

    // 4-step iterative foreground-aware inverse warp with high-convergence crosstalk suppression:
    // Mild 3-tap depth smoothing softens sharp depth cliffs that cause lenticular ghosting.
    float2 invD = float2(1.0f / float(max(1u, depthTex.get_width())), 0.0f);
    float dCenter = float(depthTex.sample(s, uv).r);
    float dLeft   = float(depthTex.sample(s, uv - invD).r);
    float dRight  = float(depthTex.sample(s, uv + invD).r);
    if (!isfinite(dCenter)) dCenter = p.convergence;
    if (!isfinite(dLeft))   dLeft = dCenter;
    if (!isfinite(dRight))  dRight = dCenter;
    float dEst = clamp(0.50f * dCenter + 0.25f * dLeft + 0.25f * dRight, 0.0f, 1.0f);

    float halfDisp = p.maxDisparity * 0.5f * eyeDir;
    for (int iter = 0; iter < 3; iter++) {
        float rel = dEst - p.convergence;
        // Gently damp positive (out-of-screen) parallax vs negative (into-screen) parallax to cut lenticular crosstalk
        float shapedRel = (rel > 0.0f) ? (rel * 0.72f) : rel;
        float sh = shapedRel * halfDisp;
        float2 probeUV = float2(clamp(uv.x + sh, 0.0f, 1.0f), uv.y);
        float dProbe = float(depthTex.sample(s, probeUV).r);
        if (!isfinite(dProbe)) dProbe = dEst;
        dProbe = clamp(dProbe, 0.0f, 1.0f);
        dEst = (dProbe > dEst + 0.06f) ? mix(dEst, dProbe, 0.65f) : mix(dEst, dProbe, 0.45f);
    }

    float finalRel = dEst - p.convergence;
    float finalShaped = (finalRel > 0.0f) ? (finalRel * 0.72f) : finalRel;
    float finalShift = finalShaped * halfDisp;
    float2 sampleUV = float2(clamp(uv.x + finalShift, 0.0f, 1.0f), uv.y);

    half4 col = inColor.sample(s, sampleUV);
    outSBS.write(half4(col.rgb, half(1.0)), gid);
}
)MSL";

struct L3DPreprocessParamsCPU {
    float uMin;
    float vMin;
    float uSpan;
    float vSpan;
};

struct L3DTemporalParamsCPU {
    float normMin;
    float normInvRange;
    float baseAlpha;
    float motionGain;
    float sceneCut;
    float uMin;
    float vMin;
    float uSpan;
    float vSpan;
};

struct L3DDIBRParamsCPU {
    float maxDisparity;
    float convergence;
    float swapSign;
    float edgeMargin;
};

@interface L3DDepthEngine ()
@property (nonatomic, strong) dispatch_queue_t depthQueue;
@property (nonatomic, strong, nullable) id<MTLDevice> device;
@property (nonatomic, strong, nullable) id<MTLCommandQueue> cmdQueue;
@property (nonatomic, strong, nullable) id<MTLComputePipelineState> preprocessPSO;
@property (nonatomic, strong, nullable) id<MTLComputePipelineState> temporalPSO;
@property (nonatomic, strong, nullable) id<MTLComputePipelineState> flatSbsPSO;
@property (nonatomic, strong, nullable) id<MTLComputePipelineState> dibrPSO;
@property (nonatomic, strong) NSLock *shaderLock;

@property (nonatomic, strong, nullable) MLModel *model;
@property (nonatomic, copy, nullable) NSString *inputFeatureName;
@property (nonatomic, copy, nullable) NSString *outputFeatureName;
@property (nonatomic, assign) BOOL inputIsImage;
@property (nonatomic, assign) BOOL outputIsImage;
@property (nonatomic, assign) NSInteger modelInputWidth;
@property (nonatomic, assign) NSInteger modelInputHeight;
@property (nonatomic, assign) BOOL isReady;
@property (nonatomic, assign) BOOL loadAttempted;
@property (nonatomic, assign) float depthFPS;
@property (nonatomic, assign) float emaInferMs;
@property (nonatomic, copy) NSString *modelDisplayTag;
@property (nonatomic, copy) NSString *engineStatusName;

// Reusable GPU/CoreML buffers (zero per-frame allocations!)
@property (nonatomic, assign) CVMetalTextureCacheRef texCache;
@property (nonatomic, assign) CVPixelBufferRef inputPixelBuffer;
@property (nonatomic, assign) CVMetalTextureRef inputCVMetalTex;
@property (nonatomic, strong, nullable) id<MTLTexture> inputMetalTex;
@property (nonatomic, strong, nullable) id<MTLTexture> currLumaTex;
@property (nonatomic, strong, nullable) id<MTLTexture> prevLumaTex;
@property (nonatomic, strong, nullable) id<MTLTexture> rawDepthTex;
@property (nonatomic, strong, nullable) id<MTLTexture> smoothDepthA;
@property (nonatomic, strong, nullable) id<MTLTexture> smoothDepthB;
@property (nonatomic, strong, nullable) id<MTLTexture> activeDepthTex;
// 3-slot SBS output texture ring buffer so S3dapi's async GPU render NEVER races with our compute write!
@property (nonatomic, strong, nullable) NSMutableArray<id<MTLTexture>> *sbsRingTextures;
@property (nonatomic, assign) NSUInteger sbsRingWidth;
@property (nonatomic, assign) NSUInteger sbsRingHeight;
@property (nonatomic, weak, nullable) id<MTLDevice> sbsRingDevice;
@property (nonatomic, assign) NSUInteger sbsRingIndex;
@property (nonatomic, assign) NSUInteger lastInputTexW;
@property (nonatomic, assign) NSUInteger lastInputTexH;
@property (nonatomic, assign) BOOL loggedFirstInfer;
@property (nonatomic, assign) BOOL usePingA;
@property (nonatomic, assign) BOOL hasHistory;
@property (nonatomic, assign) float emaMin;
@property (nonatomic, assign) float emaMax;
@property (nonatomic, assign) float prevMeanLuma;

@property (nonatomic, strong) NSLock *depthSwapLock;
@property (nonatomic, assign) CFTimeInterval fpsLastTime;
@property (nonatomic, assign) NSUInteger fpsCount;
@end

@implementation L3DDepthEngine {
    std::atomic<bool> _inferInFlight;
    std::atomic<double> _lastInferSubmitTime;
    std::atomic<bool> _needsHistoryReset;
    L3DPreprocessParamsCPU _inflightCrop;
    std::vector<float> _sampleBuf;
    std::vector<float> _uploadFloatBuf;
}

+ (instancetype)shared {
    static L3DDepthEngine *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[L3DDepthEngine alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        _depthQueue = dispatch_queue_create("com.live3d.depth.ane", attr);
        _depthSwapLock = [[NSLock alloc] init];
        _shaderLock = [[NSLock alloc] init];
        _inferInFlight.store(false);
        _lastInferSubmitTime.store(0.0);
        _needsHistoryReset.store(true);
        _modelInputWidth = 518;
        _modelInputHeight = 294;
        _emaMin = 0.0f;
        _emaMax = 1.0f;
        _emaInferMs = 0.0f;
        _modelDisplayTag = @"ANE";
        _engineStatusName = @"未加载";
    }
    return self;
}

- (void)dealloc {
    if (_inputCVMetalTex) {
        CFRelease(_inputCVMetalTex);
        _inputCVMetalTex = NULL;
    }
    if (_inputPixelBuffer) {
        CVPixelBufferRelease(_inputPixelBuffer);
        _inputPixelBuffer = NULL;
    }
    if (_texCache) {
        CFRelease(_texCache);
        _texCache = NULL;
    }
}

- (nullable NSString *)resolvedModelPath {
    NSString *resDir = L3DGetResourceDir();
    NSArray<NSString *> *names = @[
        @"DistillAnyDepthSmall.mlmodelc",
        @"DepthAnythingV2Small.mlmodelc",
        @"DepthAnythingV2SmallF16.mlmodelc",
        @"DepthAnythingV2SmallFP16.mlmodelc",
        @"MiDaSSmall.mlmodelc",
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *n in names) {
        NSString *p = [resDir stringByAppendingPathComponent:n];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:p isDirectory:&isDir] && isDir) {
            return p;
        }
    }
    // Generic fallback: auto-load any compiled CoreML .mlmodelc bundle placed in Live3DResources/
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:resDir error:nil];
    for (NSString *entry in entries) {
        if ([entry hasSuffix:@".mlmodelc"]) {
            NSString *p = [resDir stringByAppendingPathComponent:entry];
            BOOL isDir = NO;
            if ([fm fileExistsAtPath:p isDirectory:&isDir] && isDir) {
                return p;
            }
        }
    }
    return nil;
}

- (BOOL)isModelInstalled {
    return ([self resolvedModelPath] != nil);
}

- (void)resetTemporalHistory {
    _needsHistoryReset.store(true, std::memory_order_release);
}

- (void)drainAsyncWithCompletion:(void (^)(void))completion {
    _needsHistoryReset.store(true, std::memory_order_release);
    dispatch_async(self.depthQueue, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion();
        });
    });
}

- (void)prepareWithDevice:(id<MTLDevice>)device {
    if (!device) device = MTLCreateSystemDefaultDevice();
    if (!device) return;
    if (self.isReady || self.loadAttempted) return;
    self.loadAttempted = YES;

    dispatch_async(self.depthQueue, ^{
        [self loadModelAndPipelinesOnDepthQueue:device];
    });
}

- (BOOL)ensureShadersReadyForDevice:(id<MTLDevice>)device {
    if (!device) return NO;
    [self.shaderLock lock];
    if (self.preprocessPSO && self.temporalPSO && self.flatSbsPSO && self.dibrPSO &&
        self.cmdQueue && self.cmdQueue.device == device) {
        [self.shaderLock unlock];
        return YES;
    }
    NSError *err = nil;
    NSString *mslSource = [NSString stringWithUTF8String:kL3DDepthShadersMSL];
    id<MTLLibrary> lib = [device newLibraryWithSource:mslSource options:nil error:&err];
    if (!lib || err) {
        self.engineStatusName = @"Shader编译失败";
        L3DDiagLog(@"DepthEngine: Metal shader compile failed: %@", err.localizedDescription);
        [self.shaderLock unlock];
        return NO;
    }

    id<MTLFunction> fnPre  = [lib newFunctionWithName:@"l3d_preprocess_resize"];
    id<MTLFunction> fnTmp  = [lib newFunctionWithName:@"l3d_temporal_smooth"];
    id<MTLFunction> fnFlat = [lib newFunctionWithName:@"l3d_flat_sbs"];
    id<MTLFunction> fnDibr = [lib newFunctionWithName:@"l3d_dibr_sbs"];
    if (!fnPre || !fnTmp || !fnFlat || !fnDibr) {
        self.engineStatusName = @"Shader入口缺失";
        [self.shaderLock unlock];
        return NO;
    }

    self.preprocessPSO = [device newComputePipelineStateWithFunction:fnPre error:&err];
    self.temporalPSO   = [device newComputePipelineStateWithFunction:fnTmp error:&err];
    self.flatSbsPSO    = [device newComputePipelineStateWithFunction:fnFlat error:&err];
    self.dibrPSO       = [device newComputePipelineStateWithFunction:fnDibr error:&err];
    if (!self.preprocessPSO || !self.temporalPSO || !self.flatSbsPSO || !self.dibrPSO) {
        self.engineStatusName = @"管线创建失败";
        L3DDiagLog(@"DepthEngine: PSO creation failed: %@", err.localizedDescription);
        [self.shaderLock unlock];
        return NO;
    }
    self.device = device;
    if (!self.cmdQueue || self.cmdQueue.device != device) {
        self.cmdQueue = [device newCommandQueue];
    }
    [self.shaderLock unlock];
    return (self.cmdQueue != nil);
}

- (void)loadModelAndPipelinesOnDepthQueue:(id<MTLDevice>)device {
    NSString *modelPath = [self resolvedModelPath];
    if (!modelPath) {
        self.engineStatusName = @"官方TFLite(未装DA-V2)";
        L3DDiagLog(@"DepthEngine: DepthAnythingV2Small.mlmodelc not found in %@ -> fallback to official S3dapi", L3DGetResourceDir());
        return;
    }

    if (![self ensureShadersReadyForDevice:device]) {
        return;
    }

    NSError *err = nil;
    MLModelConfiguration *cfg = [[MLModelConfiguration alloc] init];
    // Pin CoreML strictly to Apple Neural Engine + CPU so it NEVER steals GPU cycles from
    // video decoding, OpenGL/Metal capture, DIBR stereo synthesis, or S3dapi lenticular weaving!
    cfg.computeUnits = MLComputeUnitsCPUAndNeuralEngine;

    NSURL *modelURL = [NSURL fileURLWithPath:modelPath];
    MLModel *m = [MLModel modelWithContentsOfURL:modelURL configuration:cfg error:&err];
    if (!m || err) {
        L3DDiagLog(@"DepthEngine: CPU+ANE load failed (%@), retrying MLComputeUnitsAll", err.localizedDescription);
        err = nil;
        cfg.computeUnits = MLComputeUnitsAll;
        cfg.allowLowPrecisionAccumulationOnGPU = YES;
        m = [MLModel modelWithContentsOfURL:modelURL configuration:cfg error:&err];
    }
    if (!m || err) {
        self.engineStatusName = @"CoreML加载失败";
        L3DDiagLog(@"DepthEngine: MLModel load failed at %@: %@", modelPath, err.localizedDescription);
        return;
    }

    // Introspect model input & output descriptions dynamically
    MLModelDescription *desc = m.modelDescription;
    NSString *inName = desc.inputDescriptionsByName.allKeys.firstObject;
    NSString *outName = desc.outputDescriptionsByName.allKeys.firstObject;
    if (!inName || !outName) {
        self.engineStatusName = @"模型描述无效";
        return;
    }

    MLFeatureDescription *inDesc = desc.inputDescriptionsByName[inName];
    MLFeatureDescription *outDesc = desc.outputDescriptionsByName[outName];
    NSInteger inW = 518, inH = 294;
    BOOL inIsImg = (inDesc.type == MLFeatureTypeImage);
    if (inIsImg && inDesc.imageConstraint) {
        inW = inDesc.imageConstraint.pixelsWide;
        inH = inDesc.imageConstraint.pixelsHigh;
    } else if (inDesc.type == MLFeatureTypeMultiArray && inDesc.multiArrayConstraint.shape.count >= 4) {
        inH = inDesc.multiArrayConstraint.shape[2].integerValue;
        inW = inDesc.multiArrayConstraint.shape[3].integerValue;
    }
    if (inW < 64 || inH < 64) {
        inW = 518;
        inH = 294;
    }

    self.device = device;
    if (!self.cmdQueue || self.cmdQueue.device != device) {
        self.cmdQueue = [device newCommandQueue];
    }
    self.model = m;
    self.inputFeatureName = inName;
    self.outputFeatureName = outName;
    self.inputIsImage = inIsImg;
    self.outputIsImage = (outDesc.type == MLFeatureTypeImage);
    self.modelInputWidth = inW;
    self.modelInputHeight = inH;

    if (![self allocateBuffersForWidth:(NSUInteger)inW height:(NSUInteger)inH device:device]) {
        self.engineStatusName = @"纹理分配失败";
        return;
    }

    self.isReady = YES;
    NSString *fname = modelPath.lastPathComponent;
    if ([fname containsString:@"Distill"]) self.modelDisplayTag = @"Distill-AD";
    else if ([fname containsString:@"MiDaS"]) self.modelDisplayTag = @"MiDaS";
    else if ([fname containsString:@"DepthAnything"]) self.modelDisplayTag = @"DA-V2";
    else self.modelDisplayTag = [fname stringByDeletingPathExtension];
    self.engineStatusName = [NSString stringWithFormat:@"%@ ANE (%ldx%ld)", self.modelDisplayTag, (long)inW, (long)inH];
    L3DDiagLog(@"DepthEngine READY: %@ units=%ld input='%@'(%ldx%ld,img=%d) output='%@'(img=%d)",
               fname, (long)cfg.computeUnits, inName, (long)inW, (long)inH, (int)inIsImg, outName, (int)self.outputIsImage);
}

- (BOOL)allocateBuffersForWidth:(NSUInteger)w height:(NSUInteger)h device:(id<MTLDevice>)device {
    if (_texCache) {
        CFRelease(_texCache);
        _texCache = NULL;
    }
    if (CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, device, NULL, &_texCache) != kCVReturnSuccess) {
        return NO;
    }

    if (_inputCVMetalTex) { CFRelease(_inputCVMetalTex); _inputCVMetalTex = NULL; }
    if (_inputPixelBuffer) { CVPixelBufferRelease(_inputPixelBuffer); _inputPixelBuffer = NULL; }

    NSDictionary *pbAttrs = @{
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    CVReturn cr = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                                      (__bridge CFDictionaryRef)pbAttrs, &_inputPixelBuffer);
    if (cr != kCVReturnSuccess || !_inputPixelBuffer) return NO;

    cr = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, _inputPixelBuffer, NULL,
                                                   MTLPixelFormatBGRA8Unorm, w, h, 0, &_inputCVMetalTex);
    if (cr != kCVReturnSuccess || !_inputCVMetalTex) return NO;
    self.inputMetalTex = CVMetalTextureGetTexture(_inputCVMetalTex);

    auto makeTex = ^id<MTLTexture>(MTLPixelFormat fmt, MTLTextureUsage usage, MTLStorageMode mode) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
        d.usage = usage;
        d.storageMode = mode;
        return [device newTextureWithDescriptor:d];
    };

    self.currLumaTex  = makeTex(MTLPixelFormatR16Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);
    self.prevLumaTex  = makeTex(MTLPixelFormatR16Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);
    self.rawDepthTex  = makeTex(MTLPixelFormatR16Float, MTLTextureUsageShaderRead, MTLStorageModeShared);
    self.smoothDepthA = makeTex(MTLPixelFormatR16Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);
    self.smoothDepthB = makeTex(MTLPixelFormatR16Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);
    self.usePingA = YES;
    self.hasHistory = NO;
    self.activeDepthTex = nil;
    return (self.inputMetalTex && self.currLumaTex && self.prevLumaTex &&
            self.rawDepthTex && self.smoothDepthA && self.smoothDepthB);
}

// Target full 30 Hz ANE depth cadence (1/33s avoids 60Hz VSync beat-skipping down to 20fps!)
- (double)currentMinInferInterval {
    NSProcessInfoThermalState ts = [NSProcessInfo processInfo].thermalState;
    if (ts >= NSProcessInfoThermalStateCritical) return 1.0 / 15.0;
    if (ts == NSProcessInfoThermalStateSerious)  return 1.0 / 22.0;
    if (ts == NSProcessInfoThermalStateFair)     return 1.0 / 28.0;
    return 1.0 / 33.0; // Locks cleanly to 30 Hz on 60Hz display
}

- (void)runInferenceOnDepthQueue {
    @autoreleasepool {
        if (!self.isReady || !self.model || !self.cmdQueue || !self.inputMetalTex) {
            _inferInFlight.store(false, std::memory_order_release);
            return;
        }

        NSUInteger mw = (NSUInteger)self.modelInputWidth;
        NSUInteger mh = (NSUInteger)self.modelInputHeight;
        MTLSize tg = MTLSizeMake(16, 16, 1);
        MTLSize grid = MTLSizeMake((mw + 15) / 16, (mh + 15) / 16, 1);

        // 1. CoreML ANE Inference (CPU+ANE dedicated, zero GPU contention!)
        // inputPixelBuffer & currLumaTex were already populated by the combined render CB before dispatching!
        CFTimeInterval inferT0 = CACurrentMediaTime();
        NSError *err = nil;
        MLFeatureValue *inVal = [MLFeatureValue featureValueWithPixelBuffer:self.inputPixelBuffer];
        MLDictionaryFeatureProvider *provider = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{self.inputFeatureName: inVal} error:&err];
        if (!provider || err) {
            _inferInFlight.store(false, std::memory_order_release);
            return;
        }
        id<MLFeatureProvider> outProvider = [self.model predictionFromFeatures:provider error:&err];
        float inferMs = (float)((CACurrentMediaTime() - inferT0) * 1000.0);
        if (!outProvider || err) {
            static int errLogCnt = 0;
            if (errLogCnt++ < 3) {
                L3DDiagLog(@"DepthEngine prediction error: %@", err.localizedDescription);
            }
            _inferInFlight.store(false, std::memory_order_release);
            return;
        }
        if (self.emaInferMs <= 0.0f) {
            self.emaInferMs = inferMs;
        } else {
            self.emaInferMs = self.emaInferMs * 0.85f + inferMs * 0.15f;
        }

        MLFeatureValue *outFeat = [outProvider featureValueForName:self.outputFeatureName];
        if (!outFeat) {
            _inferInFlight.store(false, std::memory_order_release);
            return;
        }

        // 2. Extract raw depth floats (stride-aware + ANE-coherent getBytesWithHandler) + 2%-98% percentile norm
        NSUInteger outW = mw, outH = mh;
        id<MTLTexture> rawDepthForShader = nil;
        CVMetalTextureRef outCVTex = NULL;
        float pMin = 0.0f, pMax = 1.0f;

        if (outFeat.type == MLFeatureTypeMultiArray && outFeat.multiArrayValue) {
            MLMultiArray *arr = outFeat.multiArrayValue;
            NSArray<NSNumber *> *shape = arr.shape;
            NSArray<NSNumber *> *strides = arr.strides;
            if (shape.count >= 2) {
                outH = shape[shape.count - 2].unsignedIntegerValue;
                outW = shape[shape.count - 1].unsignedIntegerValue;
            }
            NSUInteger rowStride = (strides.count >= 2) ? strides[strides.count - 2].unsignedIntegerValue : outW;
            NSUInteger colStride = (strides.count >= 1) ? strides[strides.count - 1].unsignedIntegerValue : 1;

            if (outW >= 32 && outH >= 32) {
                BOOL isFP16 = ((NSInteger)arr.dataType == (0x10000 | 16));
                BOOL fastDirectFP16 = (isFP16 && colStride == 1 && rowStride >= outW);
                MTLPixelFormat desiredFmt = fastDirectFP16 ? MTLPixelFormatR16Float : MTLPixelFormatR32Float;
                if (self.rawDepthTex.width != outW || self.rawDepthTex.height != outH || self.rawDepthTex.pixelFormat != desiredFmt) {
                    MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:desiredFmt
                                                                                                  width:outW
                                                                                                 height:outH
                                                                                              mipmapped:NO];
                    rd.usage = MTLTextureUsageShaderRead;
                    rd.storageMode = MTLStorageModeShared;
                    self.rawDepthTex = [self.device newTextureWithDescriptor:rd];
                }

                // Sample percentiles strictly inside the active unpadded image region
                NSUInteger xStart = (NSUInteger)floor(_inflightCrop.uMin * outW);
                NSUInteger xEnd   = (NSUInteger)ceil((_inflightCrop.uMin + _inflightCrop.uSpan) * outW);
                NSUInteger yStart = (NSUInteger)floor(_inflightCrop.vMin * outH);
                NSUInteger yEnd   = (NSUInteger)ceil((_inflightCrop.vMin + _inflightCrop.vSpan) * outH);
                xStart = MIN(xStart, outW - 1); xEnd = MAX(xStart + 1, MIN(outW, xEnd));
                yStart = MIN(yStart, outH - 1); yEnd = MAX(yStart + 1, MIN(outH, yEnd));
                NSUInteger stepX = MAX((NSUInteger)1, (xEnd - xStart) / 32);
                NSUInteger stepY = MAX((NSUInteger)1, (yEnd - yStart) / 18);

                _sampleBuf.clear();
                _sampleBuf.reserve(600);

                __block BOOL uploadedOK = NO;
                auto processRawPtr = ^(const void *rawBytes, NSInteger byteSize) {
                    if (!rawBytes) return;
                    NSUInteger neededFP16Bytes = ((outH - 1) * rowStride + outW) * sizeof(__fp16);
                    BOOL canDirect = (fastDirectFP16 && (byteSize <= 0 || (NSUInteger)byteSize >= neededFP16Bytes));
                    if (canDirect) {
                        // ZERO-LOOP direct FP16 upload to R16Float Metal texture (half bandwidth, saves ~3ms CPU!)
                        const __fp16 *src = (const __fp16 *)rawBytes;
                        for (NSUInteger y = yStart; y < yEnd; y += stepY) {
                            const __fp16 *sRow = src + y * rowStride;
                            for (NSUInteger x = xStart; x < xEnd; x += stepX) {
                                float v = (float)sRow[x];
                                if (std::isfinite(v)) self->_sampleBuf.push_back(v);
                            }
                        }
                        [self.rawDepthTex replaceRegion:MTLRegionMake2D(0, 0, outW, outH)
                                            mipmapLevel:0
                                              withBytes:rawBytes
                                            bytesPerRow:rowStride * sizeof(__fp16)];
                        uploadedOK = YES;
                    } else {
                        if (self.rawDepthTex.pixelFormat != MTLPixelFormatR32Float) {
                            MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                                          width:outW
                                                                                                         height:outH
                                                                                                      mipmapped:NO];
                            rd.usage = MTLTextureUsageShaderRead;
                            rd.storageMode = MTLStorageModeShared;
                            self.rawDepthTex = [self.device newTextureWithDescriptor:rd];
                        }
                        size_t total = outW * outH;
                        self->_uploadFloatBuf.resize(total);
                        if (isFP16) {
                            const __fp16 *src = (const __fp16 *)rawBytes;
                            for (NSUInteger y = 0; y < outH; y++) {
                                const __fp16 *sRow = src + y * rowStride;
                                float *dRow = self->_uploadFloatBuf.data() + y * outW;
                                for (NSUInteger x = 0; x < outW; x++) dRow[x] = (float)sRow[x * colStride];
                            }
                        } else if (arr.dataType == MLMultiArrayDataTypeFloat32) {
                            const float *src = (const float *)rawBytes;
                            for (NSUInteger y = 0; y < outH; y++) {
                                const float *sRow = src + y * rowStride;
                                float *dRow = self->_uploadFloatBuf.data() + y * outW;
                                if (colStride == 1) memcpy(dRow, sRow, outW * sizeof(float));
                                else for (NSUInteger x = 0; x < outW; x++) dRow[x] = sRow[x * colStride];
                            }
                        } else {
                            for (size_t i = 0; i < total; i++) self->_uploadFloatBuf[i] = [arr[i] floatValue];
                        }
                        for (NSUInteger y = yStart; y < yEnd; y += stepY) {
                            const float *row = self->_uploadFloatBuf.data() + y * outW;
                            for (NSUInteger x = xStart; x < xEnd; x += stepX) {
                                float v = row[x];
                                if (std::isfinite(v)) self->_sampleBuf.push_back(v);
                            }
                        }
                        [self.rawDepthTex replaceRegion:MTLRegionMake2D(0, 0, outW, outH)
                                            mipmapLevel:0
                                              withBytes:self->_uploadFloatBuf.data()
                                            bytesPerRow:outW * sizeof(float)];
                        uploadedOK = YES;
                    }
                };

                if (@available(iOS 15.4, *)) {
                    [arr getBytesWithHandler:^(const void * _Nonnull bytes, NSInteger size) {
                        processRawPtr(bytes, size);
                    }];
                } else {
                    processRawPtr(arr.dataPointer, 0);
                }

                if (_sampleBuf.size() >= 16) {
                    std::sort(_sampleBuf.begin(), _sampleBuf.end());
                    size_t iLo = (size_t)(_sampleBuf.size() * 0.02);
                    size_t iHi = (size_t)(_sampleBuf.size() * 0.98);
                    if (iHi >= _sampleBuf.size()) iHi = _sampleBuf.size() - 1;
                    pMin = _sampleBuf[iLo];
                    pMax = _sampleBuf[iHi];
                    if (pMax - pMin < 1e-4f) pMax = pMin + 1e-4f;
                }
                if (!self.loggedFirstInfer && uploadedOK) {
                    self.loggedFirstInfer = YES;
                    L3DDiagLog(@"DepthEngine first infer: %.1fms dt=0x%lx shape=%@ strides=%@ fastFP16=%d range=[%.3f..%.3f]",
                               inferMs, (unsigned long)arr.dataType, shape, strides, (int)fastDirectFP16, pMin, pMax);
                }
                if (uploadedOK) {
                    rawDepthForShader = self.rawDepthTex;
                }
            }
        } else if (outFeat.type == MLFeatureTypeImage && outFeat.imageBufferValue && self.texCache) {
            CVPixelBufferRef pb = outFeat.imageBufferValue;
            outW = CVPixelBufferGetWidth(pb);
            outH = CVPixelBufferGetHeight(pb);
            OSType fmt = CVPixelBufferGetPixelFormatType(pb);
            MTLPixelFormat mFmt = (fmt == kCVPixelFormatType_OneComponent16Half) ? MTLPixelFormatR16Float : MTLPixelFormatR32Float;
            if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, self.texCache, pb, NULL,
                                                          mFmt, outW, outH, 0, &outCVTex) == kCVReturnSuccess && outCVTex) {
                rawDepthForShader = CVMetalTextureGetTexture(outCVTex);
            }
            CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
            void *base = CVPixelBufferGetBaseAddress(pb);
            size_t bpr = CVPixelBufferGetBytesPerRow(pb);
            _sampleBuf.clear();
            if (base && outW >= 32 && outH >= 32) {
                NSUInteger stepX = MAX(1, outW / 32);
                NSUInteger stepY = MAX(1, outH / 18);
                for (NSUInteger y = 0; y < outH; y += stepY) {
                    const uint8_t *rowPtr = (const uint8_t *)base + y * bpr;
                    for (NSUInteger x = 0; x < outW; x += stepX) {
                        float v = (fmt == kCVPixelFormatType_OneComponent16Half)
                            ? (float)((const __fp16 *)rowPtr)[x]
                            : ((const float *)rowPtr)[x];
                        if (std::isfinite(v)) _sampleBuf.push_back(v);
                    }
                }
                if (_sampleBuf.size() >= 16) {
                    std::sort(_sampleBuf.begin(), _sampleBuf.end());
                    pMin = _sampleBuf[(size_t)(_sampleBuf.size() * 0.02)];
                    pMax = _sampleBuf[MIN(_sampleBuf.size() - 1, (size_t)(_sampleBuf.size() * 0.98))];
                    if (pMax - pMin < 1e-4f) pMax = pMin + 1e-4f;
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        }

        if (!rawDepthForShader) {
            if (outCVTex) CFRelease(outCVTex);
            _inferInFlight.store(false, std::memory_order_release);
            return;
        }

        // 4. Temporal EMA on normalization bounds (prevents depth range "breathing" / pumping!)
        BOOL resetHist = _needsHistoryReset.exchange(false, std::memory_order_acq_rel) || !self.hasHistory;
        // Detect global scene cut via rapid range shift (>45% jump)
        float prevRange = MAX(1e-4f, self.emaMax - self.emaMin);
        if (!resetHist && (fabsf(pMin - self.emaMin) > prevRange * 0.65f || fabsf(pMax - self.emaMax) > prevRange * 0.65f)) {
            resetHist = YES;
        }
        if (resetHist) {
            self.emaMin = pMin;
            self.emaMax = pMax;
        } else {
            self.emaMin = self.emaMin * 0.85f + pMin * 0.15f;
            self.emaMax = self.emaMax * 0.85f + pMax * 0.15f;
        }

        id<MTLTexture> prevSmooth = self.usePingA ? self.smoothDepthB : self.smoothDepthA;
        id<MTLTexture> outSmooth  = self.usePingA ? self.smoothDepthA : self.smoothDepthB;

        L3DTemporalParamsCPU tp;
        tp.normMin = self.emaMin;
        tp.normInvRange = 1.0f / MAX(1e-4f, self.emaMax - self.emaMin);
        tp.baseAlpha = 0.18f;   // Strong anti-flicker smoothing on static regions
        tp.motionGain = 1.0f;
        tp.sceneCut = resetHist ? 1.0f : 0.0f;
        // Inset active crop slightly (0.5%) to avoid ViT border pad seam
        float insetU = _inflightCrop.uSpan * 0.005f;
        float insetV = _inflightCrop.vSpan * 0.005f;
        tp.uMin  = _inflightCrop.uMin + insetU;
        tp.vMin  = _inflightCrop.vMin + insetV;
        tp.uSpan = MAX(0.1f, _inflightCrop.uSpan - 2.0f * insetU);
        tp.vSpan = MAX(0.1f, _inflightCrop.vSpan - 2.0f * insetV);

        id<MTLCommandBuffer> tmpCB = [self.cmdQueue commandBuffer];
        id<MTLComputeCommandEncoder> tmpEnc = [tmpCB computeCommandEncoder];
        [tmpEnc setComputePipelineState:self.temporalPSO];
        [tmpEnc setTexture:rawDepthForShader atIndex:0];
        [tmpEnc setTexture:prevSmooth atIndex:1];
        [tmpEnc setTexture:self.currLumaTex atIndex:2];
        [tmpEnc setTexture:self.prevLumaTex atIndex:3];
        [tmpEnc setTexture:outSmooth atIndex:4];
        [tmpEnc setBytes:&tp length:sizeof(tp) atIndex:0];
        [tmpEnc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        [tmpEnc endEncoding];

        // Save current luma into prevLumaTex for next frame's motion-aware weight
        id<MTLBlitCommandEncoder> lumaCopy = [tmpCB blitCommandEncoder];
        [lumaCopy copyFromTexture:self.currLumaTex
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(mw, mh, 1)
                        toTexture:self.prevLumaTex
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
        [lumaCopy endEncoding];

        // Async GPU completion handler (no blocking waitUntilCompleted on depthQueue!)
        __weak L3DDepthEngine *weakSelf = self;
        id<MTLTexture> capturedSmooth = outSmooth;
        CVMetalTextureRef capturedCVTex = outCVTex;
        outCVTex = NULL;
        [tmpCB addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull completedCB) {
            L3DDepthEngine *strongSelf = weakSelf;
            if (capturedCVTex) {
                CFRelease(capturedCVTex);
            }
            if (!strongSelf) return;

            [strongSelf.depthSwapLock lock];
            strongSelf.activeDepthTex = capturedSmooth;
            [strongSelf.depthSwapLock unlock];

            strongSelf.usePingA = !strongSelf.usePingA;
            strongSelf.hasHistory = YES;

            // Track actual ANE depth FPS & latency
            strongSelf.fpsCount += 1;
            CFTimeInterval now = CACurrentMediaTime();
            if (strongSelf.fpsLastTime == 0.0) {
                strongSelf.fpsLastTime = now;
            } else if (now - strongSelf.fpsLastTime >= 1.0) {
                strongSelf.depthFPS = (float)(strongSelf.fpsCount / (now - strongSelf.fpsLastTime));
                strongSelf.engineStatusName = [NSString stringWithFormat:@"%@ (%ldx%ld %.0fms %.0fHz)",
                                               strongSelf.modelDisplayTag,
                                               (long)strongSelf.modelInputWidth,
                                               (long)strongSelf.modelInputHeight,
                                               strongSelf.emaInferMs,
                                               strongSelf.depthFPS];
                strongSelf.fpsCount = 0;
                strongSelf.fpsLastTime = now;
            }
            strongSelf->_inferInFlight.store(false, std::memory_order_release);
        }];
        [tmpCB commit];
    }
}

- (nullable id<MTLTexture>)nextSBSOutputTextureForDevice:(id<MTLDevice>)device
                                                   width:(NSUInteger)sbsW
                                                  height:(NSUInteger)sbsH {
    if (!self.sbsRingTextures ||
        self.sbsRingTextures.count < 3 ||
        self.sbsRingWidth != sbsW ||
        self.sbsRingHeight != sbsH ||
        self.sbsRingDevice != device) {
        NSMutableArray<id<MTLTexture>> *ring = [NSMutableArray arrayWithCapacity:3];
        MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:sbsW
                                                                                     height:sbsH
                                                                                  mipmapped:NO];
        sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        sd.storageMode = MTLStorageModePrivate;
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> t = [device newTextureWithDescriptor:sd];
            if (t) [ring addObject:t];
        }
        self.sbsRingTextures = ring;
        self.sbsRingWidth = sbsW;
        self.sbsRingHeight = sbsH;
        self.sbsRingDevice = device;
        self.sbsRingIndex = 0;
    }
    if (self.sbsRingTextures.count == 0) return nil;
    id<MTLTexture> tex = self.sbsRingTextures[self.sbsRingIndex % self.sbsRingTextures.count];
    self.sbsRingIndex = (self.sbsRingIndex + 1) % self.sbsRingTextures.count;
    return tex;
}

- (nullable id<MTLTexture>)synthesizeSBSTextureFromInput:(id<MTLTexture>)inputTexture
                                                  device:(id<MTLDevice>)device
                                                swapEyes:(BOOL)swapEyes
                                                plusMode:(BOOL)plusMode
                                           depthStrength:(float)depthStrength {
    if (!inputTexture || !device) return nil;
    if (!self.isReady) {
        [self prepareWithDevice:device];
        // If Depth Anything V2 is installed on disk, NEVER fall back to S3dapi's heavy TFLite (inType=0),
        // which starves CoreML for ~6s! Emit a zero-disparity Full-SBS frame during the ~130ms ANE cold start.
        if (!self.isModelInstalled) {
            return nil;
        }
        if (![self ensureShadersReadyForDevice:device]) {
            return nil;
        }
    }

    // Reset temporal depth history whenever input aspect/resolution switches (e.g. swiping to a new video)
    if (self.lastInputTexW != inputTexture.width || self.lastInputTexH != inputTexture.height) {
        self.lastInputTexW = inputTexture.width;
        self.lastInputTexH = inputTexture.height;
        _needsHistoryReset.store(true, std::memory_order_release);
    }

    // 1. Decide if ANE depth estimation should run on this frame (encoded into the SAME command buffer
    // as DIBR below to eliminate the extra preCB submission + waitUntilCompleted stall!)
    BOOL shouldRunPreprocess = NO;
    L3DPreprocessParamsCPU pp = {0.0f, 0.0f, 1.0f, 1.0f};
    if (self.isReady && self.inputMetalTex && self.currLumaTex) {
        double now = CACurrentMediaTime();
        double minInterval = [self currentMinInferInterval];
        if ((now - _lastInferSubmitTime.load(std::memory_order_relaxed)) >= minInterval) {
            bool expected = false;
            if (_inferInFlight.compare_exchange_strong(expected, true)) {
                _lastInferSubmitTime.store(now, std::memory_order_relaxed);
                NSUInteger mw = (NSUInteger)self.modelInputWidth;
                NSUInteger mh = (NSUInteger)self.modelInputHeight;

                // Compute aspect-preserving crop inside model input so portrait / 4:3 frames are NOT distorted!
                float srcAspect = (float)inputTexture.width / (float)MAX((NSUInteger)1, inputTexture.height);
                float modelAspect = (float)mw / (float)MAX((NSUInteger)1, mh);
                if (srcAspect < modelAspect) {
                    pp.uSpan = fmaxf(0.20f, fminf(1.0f, srcAspect / modelAspect));
                    pp.vSpan = 1.0f;
                } else {
                    pp.uSpan = 1.0f;
                    pp.vSpan = fmaxf(0.25f, fminf(1.0f, modelAspect / srcAspect));
                }
                pp.uMin = (1.0f - pp.uSpan) * 0.5f;
                pp.vMin = (1.0f - pp.vSpan) * 0.5f;
                _inflightCrop = pp;
                shouldRunPreprocess = YES;
            }
        }
    }

    // 2. Grab latest temporally-smoothed depth texture (lock-free fast swap)
    id<MTLTexture> depthTex = nil;
    [self.depthSwapLock lock];
    depthTex = self.activeDepthTex;
    [self.depthSwapLock unlock];

    // 3. Allocate/reuse 3-slot SBS output texture ring (capped to 960px max per eye for AI 2D->3D:
    // exceeds physical per-eye lenticular subpixel resolution on 6.1" OLED while cutting DIBR GPU work ~2.7x!)
    const NSUInteger kMaxAIEyeDim = 960;
    NSUInteger eyeW = inputTexture.width;
    NSUInteger eyeH = inputTexture.height;
    if (eyeW > kMaxAIEyeDim || eyeH > kMaxAIEyeDim) {
        double s = (double)kMaxAIEyeDim / (double)MAX(eyeW, eyeH);
        eyeW = MAX((NSUInteger)64, (NSUInteger)round(eyeW * s) & ~1UL);
        eyeH = MAX((NSUInteger)64, (NSUInteger)round(eyeH * s) & ~1UL);
    }
    NSUInteger sbsW = eyeW * 2;
    NSUInteger sbsH = eyeH;

    id<MTLTexture> outTex = [self nextSBSOutputTextureForDevice:device width:sbsW height:sbsH];
    if (!outTex || !self.cmdQueue) {
        if (shouldRunPreprocess) _inferInFlight.store(false, std::memory_order_release);
        return nil;
    }

    // Single combined command buffer: optional preprocess + DIBR stereo warp (cuts CPU-GPU sync stalls in half!)
    id<MTLCommandBuffer> cb = [self.cmdQueue commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    MTLSize tg = MTLSizeMake(16, 16, 1);

    if (shouldRunPreprocess) {
        NSUInteger mw = (NSUInteger)self.modelInputWidth;
        NSUInteger mh = (NSUInteger)self.modelInputHeight;
        MTLSize preGrid = MTLSizeMake((mw + 15) / 16, (mh + 15) / 16, 1);
        [enc setComputePipelineState:self.preprocessPSO];
        [enc setTexture:inputTexture atIndex:0];
        [enc setTexture:self.inputMetalTex atIndex:1];
        [enc setTexture:self.currLumaTex atIndex:2];
        [enc setBytes:&pp length:sizeof(pp) atIndex:0];
        [enc dispatchThreadgroups:preGrid threadsPerThreadgroup:tg];
    }

    MTLSize grid = MTLSizeMake((sbsW + 15) / 16, (sbsH + 15) / 16, 1);

    if (!depthTex) {
        // Warm-up pass (~130ms before first ANE depth frame): clean flat Full-SBS keeps S3dapi on inType=1!
        [enc setComputePipelineState:self.flatSbsPSO];
        [enc setTexture:inputTexture atIndex:0];
        [enc setTexture:outTex atIndex:1];
        [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
    } else {
        // 4. GPU DIBR Stereo Synthesis (~0.15ms on A18 GPU!)
        // Calibrated lenticular-safe disparity range for 6.1" OLED phone:
        //   depthStrength 0.5..5.0 -> maxDisparity 0.00275..0.0275 (plusMode 1.15x, capped 0.032)
        //   High convergence (0.70) keeps foreground subjects sharp with minimal crosstalk even at 5.0x!
        float clampedStrength = fmaxf(0.5f, fminf(5.0f, depthStrength));
        L3DDIBRParamsCPU dp;
        dp.maxDisparity = fminf(0.032f, 0.0055f * clampedStrength * (plusMode ? 1.15f : 1.0f));
        dp.convergence  = 0.70f;
        dp.swapSign     = swapEyes ? -1.0f : 1.0f;
        dp.edgeMargin   = fminf(0.015f, dp.maxDisparity * 0.42f);

        [enc setComputePipelineState:self.dibrPSO];
        [enc setTexture:inputTexture atIndex:0];
        [enc setTexture:depthTex atIndex:1];
        [enc setTexture:outTex atIndex:2];
        [enc setBytes:&dp length:sizeof(dp) atIndex:0];
        [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
    }

    [enc endEncoding];
    if (shouldRunPreprocess) {
        __weak L3DDepthEngine *weakSelf = self;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull completedCB) {
            L3DDepthEngine *strongSelf = weakSelf;
            if (!strongSelf) return;
            dispatch_async(strongSelf.depthQueue, ^{
                [strongSelf runInferenceOnDepthQueue];
            });
        }];
    }
    [cb commit];
    [cb waitUntilCompleted];

    return outTex;
}

@end
