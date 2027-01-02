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
//  2. l3d_temporal_smooth    : 5x5 joint-bilateral + foreground-aware cliff conditioning + motion EMA
//  3. l3d_dibr_sbs           : 32-step refined DIBR stereo warp + smooth disocclusion blend -> SBS BGRA8Unorm
// ============================================================================
static const char *const kL3DDepthShadersMSL = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct PreprocessParams {
    float uMin;
    float vMin;
    float uSpan;
    float vSpan;
    float encodeSRGB;
};

struct TemporalParams {
    float normMin;
    float normInvRange;
    float baseAlpha;
    float motionGain;
    float sceneCut;     // 1.0 = reset history, 0.0 = normal temporal smoothing
    float uMin;         // Active cropped region inside rawDepth (aspect-preserving letterbox)
    float vMin;
    float uSpan;
    float vSpan;
    float edgeSoftness; // 0.0 for depthStrength <= 5.0, smoothly scales 0..1 across 5.0..10.0
};

struct FlatSBSParams {
    float brightnessBoost;
    float encodeSRGB;
};

struct DIBRParams {
    float maxDisparity;       // Normalized horizontal shift (soft-capped below 0.058 at 10.0x)
    float convergence;        // Zero-parallax depth plane (0.0=far .. 1.0=near, default 0.70)
    float swapSign;           // +1.0 normal L/R, -1.0 swapped R/L
    float edgeMargin;         // Slight zoom margin to hide border disocclusion
    float brightnessBoost;    // Clamped 1.0..1.25 soft perceptual lift
    float encodeSRGB;         // 1.0 when input is sRGB without PixelFormatView
    float highStrengthFactor; // 0.0 for depthStrength <= 5.0, smoothly scales 0..1 across 5.0..10.0
};

inline half3 l3d_apply_brightness(half3 rgb, float boost, float encodeSRGB) {
    float3 c = clamp(float3(rgb), 0.0f, 1.0f);
    if (encodeSRGB > 0.5f) {
        c = select(float3(0.0f), pow(max(c, float3(1e-6f)), float3(1.0f / 2.2f)), c > float3(0.0f));
    }
    if (boost > 1.005f) {
        float gammaExp = 1.0f / (1.0f + (boost - 1.0f) * 0.45f);
        c = select(float3(0.0f), pow(max(c, float3(1e-6f)), float3(gammaExp)), c > float3(0.0f));
        c = (c * boost) / (1.0f + (boost - 1.0f) * c);
    }
    return half3(clamp(c, 0.0f, 1.0f));
}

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
    half3 mcRGB = (p.encodeSRGB > 0.5f) ? l3d_apply_brightness(mc.rgb, 1.0f, 1.0f) : mc.rgb;
    outBGRA.write(half4(mcRGB, half(1.0)), gid);

    // Luma buffer always covers full [0..1] of inputTexture to guide full-frame temporal filter
    half4 lc = inTex.sample(s, uv);
    half3 lcRGB = (p.encodeSRGB > 0.5f) ? l3d_apply_brightness(lc.rgb, 1.0f, 1.0f) : lc.rgb;
    half luma = dot(lcRGB, half3(0.299h, 0.587h, 0.114h));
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

    // 5x5 joint-bilateral spatial denoising guided by input luma, plus local cliff &
    // foreground-aware edge conditioning to eliminate jagged single-texel depth cliffs
    float centerLuma = float(currLuma.read(gid).r);
    float sumD = 0.0f;
    float sumW = 0.0f;
    float softSumD = 0.0f;
    float softSumW = 0.0f;
    float fg3x3Max = 0.0f;
    float bg3x3Min = 1.0f;
    float nearLumaMax = 0.0f;
    bool hasNearLuma = false;
    float2 invSize = 1.0f / float2(w, h);

    for (int dy = -2; dy <= 2; dy++) {
        for (int dx = -2; dx <= 2; dx++) {
            int2 nb = clamp(int2(gid) + int2(dx, dy), int2(0), int2(int(w) - 1, int(h) - 1));
            float nbLuma = float(currLuma.read(uint2(nb)).r);
            float dl = nbLuma - centerLuma;
            float dist2 = float(dx * dx + dy * dy);

            float wRange = exp(-(dl * dl) * 24.0f);
            float wSpace = exp(-dist2 * 0.22f);
            float wt = wRange * wSpace;

            float2 nbUV = (float2(nb) + 0.5f) * invSize;
            float2 rawUV = float2(p.uMin, p.vMin) + nbUV * float2(p.uSpan, p.vSpan);
            float rawVal = rawDepth.sample(s, rawUV).r;
            if (!isfinite(rawVal)) rawVal = p.normMin;
            float normVal = clamp((rawVal - p.normMin) * p.normInvRange, 0.0f, 1.0f);

            sumD += normVal * wt;
            sumW += wt;

            float wSoft = exp(-dist2 * 0.35f);
            softSumD += normVal * wSoft;
            softSumW += wSoft;

            if (abs(dx) <= 1 && abs(dy) <= 1) {
                fg3x3Max = max(fg3x3Max, normVal);
                bg3x3Min = min(bg3x3Min, normVal);
                if (fabs(dl) < 0.12f) {
                    nearLumaMax = hasNearLuma ? max(nearLumaMax, normVal) : normVal;
                    hasNearLuma = true;
                }
            }
        }
    }
    float bilatD = (sumW > 1e-5f) ? clamp(sumD / sumW, 0.0f, 1.0f) : 0.5f;
    float soft5x5 = (softSumW > 1e-5f) ? clamp(softSumD / softSumW, 0.0f, 1.0f) : bilatD;

    // Gentle foreground-aware edge dilation + soft-clamping over ~1.5-2 texels at steep depth cliffs;
    // scales smoothly above 5.0x (edgeSoftness 0..1) to prevent hard edge tearing at up to 10.0x.
    float localSpan = max(0.0f, fg3x3Max - bg3x3Min);
    float cliffStrength = smoothstep(0.10f, 0.35f, localSpan);

    float conditionedD = bilatD;
    float nearMix = mix(0.28f, 0.36f, p.edgeSoftness);
    if (hasNearLuma && nearLumaMax > conditionedD) {
        conditionedD = mix(conditionedD, nearLumaMax, nearMix * cliffStrength);
    }
    float fgSoft = mix(0.18f, 0.30f, p.edgeSoftness);
    float bgSoft = mix(0.26f, 0.40f, p.edgeSoftness);
    float softMix = ((conditionedD >= soft5x5) ? fgSoft : bgSoft) * cliffStrength;
    conditionedD = mix(conditionedD, soft5x5, softMix);
    float cliffMaxStep = mix(0.28f, 0.20f, p.edgeSoftness);
    float maxStep = mix(0.45f, cliffMaxStep, cliffStrength);
    float currNorm = clamp(conditionedD, max(0.0f, soft5x5 - maxStep), min(1.0f, soft5x5 + maxStep));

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
    constant FlatSBSParams &p [[buffer(0)]],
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
    half3 rgb = l3d_apply_brightness(col.rgb, p.brightnessBoost, p.encodeSRGB);
    outSBS.write(half4(rgb, half(1.0)), gid);
}

inline float l3d_shaped_rel(float d, float convergence) {
    float rel = d - convergence;
    // Gently damp positive (out-of-screen) parallax vs negative (into-screen) parallax to cut lenticular crosstalk
    return (rel > 0.0f) ? (rel * 0.72f) : rel;
}

inline float l3d_sample_depth(texture2d<half, access::sample> depthTex, float2 uv, float fallback) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float d = float(depthTex.sample(s, uv).r);
    return isfinite(d) ? clamp(d, 0.0f, 1.0f) : fallback;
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
    // Forward projection: x_dst = x_src - shapedRel(d) * halfDisp
    // Inverse lookup:     x_src = uv.x + shapedRel(d) * halfDisp
    float eyeDir = (isRightEye ? 1.0f : -1.0f) * p.swapSign;
    float halfDisp = p.maxDisparity * 0.5f * eyeDir;

    // High-precision occlusion-aware ray march (32 steps + 2-step safeguarded secant/binary refinement)
    // with continuous disocclusion blending and multi-tap background-side hole filling (sub-texel stride even at 10.0x).
    constexpr int kSteps = 32;
    const float dt = 1.0f / float(kSteps);

    bool hasCandidate = false;
    float hitD = p.convergence;
    float hitDisocc = 1.0f;

    float prevT = 1.0f;
    float prevShift = l3d_shaped_rel(prevT, p.convergence) * halfDisp;
    float prevX = clamp(uv.x + prevShift, 0.0f, 1.0f);
    float prevD = l3d_sample_depth(depthTex, float2(prevX, uv.y), p.convergence);
    float prevDiff = prevD - prevT;

    float minDepth = prevD;
    float minDepthX = prevX;

    if (prevDiff >= -0.015f) {
        hasCandidate = true;
        hitD = prevD;
        hitDisocc = 0.0f;
    }

    for (int i = 1; i <= kSteps && !hasCandidate; i++) {
        float currT = 1.0f - float(i) * dt;
        float currShift = l3d_shaped_rel(currT, p.convergence) * halfDisp;
        float currX = clamp(uv.x + currShift, 0.0f, 1.0f);
        float currD = l3d_sample_depth(depthTex, float2(currX, uv.y), prevD);
        float currDiff = currD - currT;

        if (currD < minDepth) {
            minDepth = currD;
            minDepthX = currX;
        } else if (currD <= minDepth + 0.015f) {
            // Prefer background sample closest to the disocclusion boundary
            minDepthX = currX;
        }

        if (prevDiff <= 0.0f && currDiff >= 0.0f) {
            float stepRise = max(0.0f, currD - prevD);

            // 2-step safeguarded secant/binary refinement inside [currT, prevT]
            float loT = currT;
            float hiT = prevT;
            float loD = currD;
            float hiD = prevD;
            float loDiff = currDiff;
            float hiDiff = prevDiff;
            for (int r = 0; r < 2; r++) {
                float denom = hiDiff - loDiff;
                float secFrac = (fabs(denom) > 1e-5f) ? clamp(hiDiff / denom, 0.15f, 0.85f) : 0.5f;
                float midT = mix(hiT, loT, secFrac);
                float midX = clamp(uv.x + l3d_shaped_rel(midT, p.convergence) * halfDisp, 0.0f, 1.0f);
                float midD = l3d_sample_depth(depthTex, float2(midX, uv.y), mix(hiD, loD, secFrac));
                float midDiff = midD - midT;
                if (midDiff >= 0.0f) {
                    loT = midT;
                    loD = midD;
                    loDiff = midDiff;
                } else {
                    hiT = midT;
                    hiD = midD;
                    hiDiff = midDiff;
                }
            }

            float finalDenom = hiDiff - loDiff;
            float finalFrac = (fabs(finalDenom) > 1e-5f) ? clamp(hiDiff / finalDenom, 0.0f, 1.0f) : 0.5f;
            hitD = clamp(mix(hiT, loT, finalFrac), 0.0f, 1.0f);

            // Continuous disocclusion weight based on coarse and refined cliff steepness;
            // slightly earlier onset above 5.0x prevents rubber-sheet stretching on wide 10.0x holes.
            float refinedRise = max(0.0f, loD - hiD);
            float cliffMetric = max(stepRise * 0.75f, refinedRise);
            float disoccLo = mix(0.06f, 0.045f, p.highStrengthFactor);
            float disoccHi = mix(0.20f, 0.16f, p.highStrengthFactor);
            hitDisocc = smoothstep(disoccLo, disoccHi, cliffMetric);
            hasCandidate = true;
        }

        prevT = currT;
        prevD = currD;
        prevDiff = currDiff;
    }

    float disoccWeight = hasCandidate ? hitDisocc : 1.0f;
    float hitX = uv.x;
    if (hasCandidate) {
        float hitShift = l3d_shaped_rel(hitD, p.convergence) * halfDisp;
        hitX = clamp(uv.x + hitShift, 0.0f, 1.0f);
        float hitCheckD = l3d_sample_depth(depthTex, float2(hitX, uv.y), hitD);
        float edgeMismatch = smoothstep(0.05f, 0.18f, fabs(hitCheckD - hitD));
        disoccWeight = clamp(max(disoccWeight, edgeMismatch), 0.0f, 1.0f);
    }

    half3 rawRGB;
    if (disoccWeight < 0.005f) {
        rawRGB = inColor.sample(s, float2(hitX, uv.y)).rgb;
    } else {
        // Multi-tap background-side weighted fill: step further into the background side
        // (direction +sign(halfDisp), away from foreground cliff) and weight 3 taps by d <= minDepth + 0.05
        float bgShift = l3d_shaped_rel(minDepth, p.convergence) * halfDisp;
        float bgCandX = clamp(uv.x + bgShift, 0.0f, 1.0f);
        float bgCheckD = l3d_sample_depth(depthTex, float2(bgCandX, uv.y), minDepth + 0.1f);
        float bgBaseX = (bgCheckD <= minDepth + 0.06f) ? bgCandX : minDepthX;

        float bgDir = (halfDisp >= 0.0f) ? 1.0f : -1.0f;
        float depthTexelX = 1.0f / float(max(1u, depthTex.get_width()));
        float bgStep = max(depthTexelX * 1.25f, fabs(halfDisp) * mix(0.14f, 0.18f, p.highStrengthFactor));

        float3 bgSum = float3(0.0f);
        float bgW = 0.0f;
        for (int k = 0; k < 3; k++) {
            float offsetMul = (k == 0) ? 0.5f : ((k == 1) ? 1.5f : 2.75f);
            float spatialW  = (k == 0) ? 1.0f : ((k == 1) ? 0.75f : 0.50f);
            float tapX = clamp(bgBaseX + bgDir * bgStep * offsetMul, 0.0f, 1.0f);
            float tapD = l3d_sample_depth(depthTex, float2(tapX, uv.y), minDepth + 0.1f);
            float wDepth = 1.0f - smoothstep(0.015f, 0.055f, max(0.0f, tapD - minDepth));
            float w = spatialW * wDepth;
            if (w > 1e-4f) {
                bgSum += float3(inColor.sample(s, float2(tapX, uv.y)).rgb) * w;
                bgW += w;
            }
        }
        half3 bgColor = (bgW > 1e-4f)
            ? half3(bgSum / bgW)
            : inColor.sample(s, float2(bgBaseX, uv.y)).rgb;

        if (disoccWeight >= 0.995f) {
            rawRGB = bgColor;
        } else {
            half3 hitColor = inColor.sample(s, float2(hitX, uv.y)).rgb;
            rawRGB = mix(hitColor, bgColor, half(disoccWeight));
        }
    }

    half3 rgb = l3d_apply_brightness(rawRGB, p.brightnessBoost, p.encodeSRGB);
    outSBS.write(half4(rgb, half(1.0)), gid);
}
)MSL";

struct L3DPreprocessParamsCPU {
    float uMin;
    float vMin;
    float uSpan;
    float vSpan;
    float encodeSRGB;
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
    float edgeSoftness;
};

struct L3DFlatSBSParamsCPU {
    float brightnessBoost;
    float encodeSRGB;
};

struct L3DDIBRParamsCPU {
    float maxDisparity;
    float convergence;
    float swapSign;
    float edgeMargin;
    float brightnessBoost;
    float encodeSRGB;
    float highStrengthFactor;
};

@interface L3DDepthEngine ()
@property (nonatomic, strong) dispatch_queue_t depthQueue;
@property (nonatomic, strong) dispatch_group_t inflightGroup;
@property (nonatomic, strong) NSLock *synthLock;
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
@property (nonatomic, assign) float emaInferMs;
@property (nonatomic, copy) NSString *modelDisplayTag;
@property (nonatomic, copy, nullable) NSString *cachedModelPath;
@property (nonatomic, assign) BOOL modelPathChecked;
@property (nonatomic, assign) CFTimeInterval lastModelPathCheckTime;
@property (nonatomic, assign) NSUInteger consecutiveInferFailures;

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

namespace {
struct L3DScopedNSLock {
    NSLock *lock;
    explicit L3DScopedNSLock(NSLock *l) : lock(l) { [lock lock]; }
    ~L3DScopedNSLock() { [lock unlock]; }
    L3DScopedNSLock(const L3DScopedNSLock &) = delete;
    L3DScopedNSLock &operator=(const L3DScopedNSLock &) = delete;
};

static inline __fp16 l3dFloatToClampedFP16(float v) {
    if (!std::isfinite(v)) return (__fp16)0.0f;
    if (v > 65504.0f) v = 65504.0f;
    else if (v < -65504.0f) v = -65504.0f;
    return (__fp16)v;
}

static inline MTLSize L3DMakeThreadgroupSize(id<MTLComputePipelineState> pso) {
    NSUInteger maxThreads = pso ? pso.maxTotalThreadsPerThreadgroup : 256;
    if (maxThreads == 0) maxThreads = 1;
    NSUInteger execW = pso ? pso.threadExecutionWidth : 16;
    if (execW == 0) execW = 1;
    NSUInteger w = MIN(execW, (NSUInteger)16);
    if (w > maxThreads) w = maxThreads;
    if (w == 0) w = 1;
    NSUInteger h = MIN(maxThreads / w, (NSUInteger)16);
    if (h == 0) h = 1;
    return MTLSizeMake(w, h, 1);
}

static inline MTLSize L3DMakeThreadgroupGrid(NSUInteger width, NSUInteger height, MTLSize tg) {
    NSUInteger gx = (width + tg.width - 1) / tg.width;
    NSUInteger gy = (height + tg.height - 1) / tg.height;
    return MTLSizeMake(MAX((NSUInteger)1, gx), MAX((NSUInteger)1, gy), 1);
}
} // namespace

@implementation L3DDepthEngine {
    std::atomic<int> _loadState;
    std::atomic<double> _loadStartTime;
    std::atomic<bool> _loadAttempted;
    std::atomic<bool> _inferInFlight;
    std::atomic<double> _lastInferSubmitTime;
    std::atomic<bool> _needsHistoryReset;
    std::atomic<uint64_t> _historyGeneration;
    std::atomic<float> _depthFPS;
    std::atomic<float> _highStrengthFactor;
    NSString *_statusNameStorage;
    L3DPreprocessParamsCPU _inflightCrop;
    std::vector<float> _sampleBuf;
    std::vector<__fp16> _uploadHalfBuf;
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
        _inflightGroup = dispatch_group_create();
        _synthLock = [[NSLock alloc] init];
        _depthSwapLock = [[NSLock alloc] init];
        _shaderLock = [[NSLock alloc] init];
        _loadState.store((int)L3DDepthLoadStateUnloaded, std::memory_order_relaxed);
        _loadStartTime.store(0.0, std::memory_order_relaxed);
        _loadAttempted.store(false, std::memory_order_relaxed);
        _inferInFlight.store(false, std::memory_order_relaxed);
        _lastInferSubmitTime.store(0.0, std::memory_order_relaxed);
        _needsHistoryReset.store(true, std::memory_order_relaxed);
        _historyGeneration.store(1, std::memory_order_relaxed);
        _depthFPS.store(0.0f, std::memory_order_relaxed);
        _highStrengthFactor.store(0.0f, std::memory_order_relaxed);
        _modelInputWidth = 518;
        _modelInputHeight = 294;
        _emaMin = 0.0f;
        _emaMax = 1.0f;
        _emaInferMs = 0.0f;
        _modelDisplayTag = @"ANE";
        _statusNameStorage = @"未加载";
    }
    return self;
}

- (L3DDepthLoadState)loadState {
    return (L3DDepthLoadState)_loadState.load(std::memory_order_acquire);
}

- (BOOL)isReady {
    return (_loadState.load(std::memory_order_acquire) == (int)L3DDepthLoadStateReady);
}

- (float)depthFPS {
    return _depthFPS.load(std::memory_order_relaxed);
}

- (NSString *)engineStatusName {
    [self.depthSwapLock lock];
    NSString *s = _statusNameStorage ?: @"未加载";
    [self.depthSwapLock unlock];
    return s;
}

- (void)setEngineStatusNameSafe:(NSString *)status {
    NSString *copied = [status copy] ?: @"";
    [self.depthSwapLock lock];
    _statusNameStorage = copied;
    [self.depthSwapLock unlock];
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

- (nullable NSString *)scanModelPathOnDisk {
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

- (nullable NSString *)resolvedModelPath {
    [self.depthSwapLock lock];
    if (self.cachedModelPath) {
        NSString *cached = self.cachedModelPath;
        [self.depthSwapLock unlock];
        return cached;
    }
    CFTimeInterval now = CACurrentMediaTime();
    if (self.modelPathChecked && (now - self.lastModelPathCheckTime) < 10.0) {
        [self.depthSwapLock unlock];
        return nil;
    }
    [self.depthSwapLock unlock];

    NSString *found = [self scanModelPathOnDisk];

    [self.depthSwapLock lock];
    self.cachedModelPath = found;
    self.modelPathChecked = YES;
    self.lastModelPathCheckTime = CACurrentMediaTime();
    [self.depthSwapLock unlock];
    return found;
}

- (BOOL)isModelInstalled {
    return ([self resolvedModelPath] != nil);
}

- (void)resetTemporalHistory {
    _needsHistoryReset.store(true, std::memory_order_release);
    _historyGeneration.fetch_add(1, std::memory_order_acq_rel);
    [self.depthSwapLock lock];
    self.activeDepthTex = nil;
    [self.depthSwapLock unlock];
}

- (void)drainAsyncWithCompletion:(void (^)(void))completion {
    [self resetTemporalHistory];
    dispatch_group_t grp = self.inflightGroup;
    dispatch_queue_t dq = self.depthQueue;
    dispatch_group_notify(grp, dq, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion();
        });
    });
}

- (void)prepareWithDevice:(id<MTLDevice>)device {
    if (!device) device = MTLCreateSystemDefaultDevice();
    if (!device) return;
    if (self.isReady) return;
    bool expected = false;
    if (!_loadAttempted.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        return;
    }
    _loadStartTime.store(CACurrentMediaTime(), std::memory_order_release);
    _loadState.store((int)L3DDepthLoadStateLoading, std::memory_order_release);
    [self setEngineStatusNameSafe:@"模型加载中..."];

    dispatch_group_t grp = self.inflightGroup;
    dispatch_group_enter(grp);
    dispatch_async(self.depthQueue, ^{
        [self loadModelAndPipelinesOnDepthQueue:device];
        dispatch_group_leave(grp);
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
        [self setEngineStatusNameSafe:@"Shader编译失败"];
        L3DDiagLog(@"DepthEngine: Metal shader compile failed: %@", err.localizedDescription);
        [self.shaderLock unlock];
        return NO;
    }

    id<MTLFunction> fnPre  = [lib newFunctionWithName:@"l3d_preprocess_resize"];
    id<MTLFunction> fnTmp  = [lib newFunctionWithName:@"l3d_temporal_smooth"];
    id<MTLFunction> fnFlat = [lib newFunctionWithName:@"l3d_flat_sbs"];
    id<MTLFunction> fnDibr = [lib newFunctionWithName:@"l3d_dibr_sbs"];
    if (!fnPre || !fnTmp || !fnFlat || !fnDibr) {
        [self setEngineStatusNameSafe:@"Shader入口缺失"];
        [self.shaderLock unlock];
        return NO;
    }

    self.preprocessPSO = [device newComputePipelineStateWithFunction:fnPre error:&err];
    self.temporalPSO   = [device newComputePipelineStateWithFunction:fnTmp error:&err];
    self.flatSbsPSO    = [device newComputePipelineStateWithFunction:fnFlat error:&err];
    self.dibrPSO       = [device newComputePipelineStateWithFunction:fnDibr error:&err];
    if (!self.preprocessPSO || !self.temporalPSO || !self.flatSbsPSO || !self.dibrPSO) {
        [self setEngineStatusNameSafe:@"管线创建失败"];
        L3DDiagLog(@"DepthEngine: PSO creation failed: %@", err.localizedDescription);
        [self.shaderLock unlock];
        return NO;
    }
    self.device = device;
    if (!self.cmdQueue || self.cmdQueue.device != device) {
        self.cmdQueue = [device newCommandQueue];
    }
    BOOL ok = (self.cmdQueue != nil);
    if (!ok) {
        [self setEngineStatusNameSafe:@"命令队列创建失败"];
    }
    [self.shaderLock unlock];
    return ok;
}

- (void)loadModelAndPipelinesOnDepthQueue:(id<MTLDevice>)device {
    NSString *modelPath = [self resolvedModelPath];
    if (!modelPath) {
        [self setEngineStatusNameSafe:@"官方TFLite(未装DA-V2)"];
        _loadState.store((int)L3DDepthLoadStateFailed, std::memory_order_release);
        L3DDiagLog(@"DepthEngine: DepthAnythingV2Small.mlmodelc not found in %@ -> fallback to official S3dapi", L3DGetResourceDir());
        return;
    }

    if (![self ensureShadersReadyForDevice:device]) {
        _loadState.store((int)L3DDepthLoadStateFailed, std::memory_order_release);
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
        [self setEngineStatusNameSafe:@"CoreML加载失败"];
        _loadState.store((int)L3DDepthLoadStateFailed, std::memory_order_release);
        L3DDiagLog(@"DepthEngine: MLModel load failed at %@: %@", modelPath, err.localizedDescription);
        return;
    }

    // Introspect model input & output descriptions dynamically
    MLModelDescription *desc = m.modelDescription;
    NSString *inName = desc.inputDescriptionsByName.allKeys.firstObject;
    NSString *outName = desc.outputDescriptionsByName.allKeys.firstObject;
    if (!inName || !outName) {
        [self setEngineStatusNameSafe:@"模型描述无效"];
        _loadState.store((int)L3DDepthLoadStateFailed, std::memory_order_release);
        return;
    }

    MLFeatureDescription *inDesc = desc.inputDescriptionsByName[inName];
    MLFeatureDescription *outDesc = desc.outputDescriptionsByName[outName];
    if (inDesc.type != MLFeatureTypeImage) {
        [self setEngineStatusNameSafe:@"模型输入不支持(需Image)"];
        _loadState.store((int)L3DDepthLoadStateFailed, std::memory_order_release);
        L3DDiagLog(@"DepthEngine: unsupported input type=%ld for '%@' (MultiArray input not supported) -> fallback to official S3dapi",
                   (long)inDesc.type, inName);
        return;
    }
    if (outDesc.type != MLFeatureTypeMultiArray && outDesc.type != MLFeatureTypeImage) {
        [self setEngineStatusNameSafe:@"模型输出格式不支持"];
        _loadState.store((int)L3DDepthLoadStateFailed, std::memory_order_release);
        L3DDiagLog(@"DepthEngine: unsupported output type=%ld for '%@' -> fallback to official S3dapi",
                   (long)outDesc.type, outName);
        return;
    }

    NSInteger inW = 518, inH = 294;
    if (inDesc.imageConstraint) {
        inW = inDesc.imageConstraint.pixelsWide;
        inH = inDesc.imageConstraint.pixelsHigh;
    }
    if (inW < 64 || inH < 64) {
        inW = 518;
        inH = 294;
    }

    self.device = device;
    if (!self.cmdQueue || self.cmdQueue.device != device) {
        self.cmdQueue = [device newCommandQueue];
    }
    if (!self.cmdQueue) {
        [self setEngineStatusNameSafe:@"命令队列创建失败"];
        _loadState.store((int)L3DDepthLoadStateFailed, std::memory_order_release);
        return;
    }
    self.model = m;
    self.inputFeatureName = inName;
    self.outputFeatureName = outName;
    self.inputIsImage = YES;
    self.outputIsImage = (outDesc.type == MLFeatureTypeImage);
    self.modelInputWidth = inW;
    self.modelInputHeight = inH;
    self.consecutiveInferFailures = 0;

    if (![self allocateBuffersForWidth:(NSUInteger)inW height:(NSUInteger)inH device:device]) {
        [self setEngineStatusNameSafe:@"纹理分配失败"];
        _loadState.store((int)L3DDepthLoadStateFailed, std::memory_order_release);
        return;
    }

    NSString *fname = modelPath.lastPathComponent;
    if ([fname containsString:@"Distill"]) self.modelDisplayTag = @"Distill-AD";
    else if ([fname containsString:@"MiDaS"]) self.modelDisplayTag = @"MiDaS";
    else if ([fname containsString:@"DepthAnything"]) self.modelDisplayTag = @"DA-V2";
    else self.modelDisplayTag = [fname stringByDeletingPathExtension];
    [self setEngineStatusNameSafe:[NSString stringWithFormat:@"%@ ANE (%ldx%ld)", self.modelDisplayTag, (long)inW, (long)inH]];
    _loadState.store((int)L3DDepthLoadStateReady, std::memory_order_release);
    L3DDiagLog(@"DepthEngine READY: %@ units=%ld input='%@'(%ldx%ld,img=1) output='%@'(img=%d)",
               fname, (long)cfg.computeUnits, inName, (long)inW, (long)inH, outName, (int)self.outputIsImage);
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

    NSDictionary *texAttrs = @{
        (id)kCVMetalTextureUsage: @(MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite),
    };
    cr = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _texCache, _inputPixelBuffer,
                                                   (__bridge CFDictionaryRef)texAttrs,
                                                   MTLPixelFormatBGRA8Unorm, w, h, 0, &_inputCVMetalTex);
    if (cr != kCVReturnSuccess || !_inputCVMetalTex) return NO;
    self.inputMetalTex = CVMetalTextureGetTexture(_inputCVMetalTex);
    if (!self.inputMetalTex || (self.inputMetalTex.usage & MTLTextureUsageShaderWrite) == 0) {
        L3DDiagLog(@"DepthEngine: inputMetalTex missing MTLTextureUsageShaderWrite (usage=0x%lx)",
                   (unsigned long)self.inputMetalTex.usage);
        self.inputMetalTex = nil;
        CFRelease(_inputCVMetalTex);
        _inputCVMetalTex = NULL;
        return NO;
    }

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
    [self.depthSwapLock lock];
    self.activeDepthTex = nil;
    [self.depthSwapLock unlock];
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

- (void)runInferenceOnDepthQueueWithGroup:(dispatch_group_t)grp generation:(uint64_t)gen {
    @autoreleasepool {
        __block CVMetalTextureRef outCVTex = NULL;
        __block CVPixelBufferRef outPB = NULL;
        void (^finishEarly)(void) = ^{
            if (outCVTex) {
                CFRelease(outCVTex);
                outCVTex = NULL;
                if (self.texCache) {
                    CVMetalTextureCacheFlush(self.texCache, 0);
                }
            }
            if (outPB) {
                CVPixelBufferRelease(outPB);
                outPB = NULL;
            }
            self->_inferInFlight.store(false, std::memory_order_release);
            dispatch_group_leave(grp);
        };

        if (!self.isReady || !self.model || !self.cmdQueue || !self.inputMetalTex || !self.inputPixelBuffer) {
            finishEarly();
            return;
        }

        NSUInteger mw = (NSUInteger)self.modelInputWidth;
        NSUInteger mh = (NSUInteger)self.modelInputHeight;
        MTLSize tg = L3DMakeThreadgroupSize(self.temporalPSO);
        MTLSize grid = L3DMakeThreadgroupGrid(mw, mh, tg);

        // 1. CoreML ANE Inference (CPU+ANE dedicated, zero GPU contention!)
        // inputPixelBuffer & currLumaTex were already populated by the combined render CB before dispatching!
        CFTimeInterval inferT0 = CACurrentMediaTime();
        NSError *err = nil;
        id<MLFeatureProvider> outProvider = nil;
        BOOL caughtException = NO;
        NSException *caughtEx = nil;
        @try {
            MLFeatureValue *inVal = [MLFeatureValue featureValueWithPixelBuffer:self.inputPixelBuffer];
            if (inVal && self.inputFeatureName) {
                MLDictionaryFeatureProvider *provider = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{self.inputFeatureName: inVal} error:&err];
                if (provider && !err) {
                    outProvider = [self.model predictionFromFeatures:provider error:&err];
                }
            }
        } @catch (NSException *ex) {
            caughtException = YES;
            caughtEx = ex;
        }
        if (caughtException) {
            self.consecutiveInferFailures += 1;
            if (self.consecutiveInferFailures <= 3) {
                L3DDiagLog(@"DepthEngine prediction exception (%lu): %@ - %@",
                           (unsigned long)self.consecutiveInferFailures, caughtEx.name, caughtEx.reason);
            }
            if (self.consecutiveInferFailures >= 5) {
                [self setEngineStatusNameSafe:@"ANE推理异常(回退官方)"];
                _loadState.store((int)L3DDepthLoadStateFailed, std::memory_order_release);
            }
            finishEarly();
            return;
        }
        float inferMs = (float)((CACurrentMediaTime() - inferT0) * 1000.0);
        if (!outProvider || err) {
            self.consecutiveInferFailures += 1;
            if (self.consecutiveInferFailures <= 3) {
                L3DDiagLog(@"DepthEngine prediction error (%lu): %@", (unsigned long)self.consecutiveInferFailures, err.localizedDescription);
            }
            if (self.consecutiveInferFailures >= 5) {
                [self setEngineStatusNameSafe:@"ANE推理失败(回退官方)"];
                _loadState.store((int)L3DDepthLoadStateFailed, std::memory_order_release);
            }
            finishEarly();
            return;
        }
        self.consecutiveInferFailures = 0;
        if (self.emaInferMs <= 0.0f) {
            self.emaInferMs = inferMs;
        } else {
            self.emaInferMs = self.emaInferMs * 0.85f + inferMs * 0.15f;
        }

        MLFeatureValue *outFeat = [outProvider featureValueForName:self.outputFeatureName];
        if (!outFeat) {
            finishEarly();
            return;
        }

        // 2. Extract raw depth (stride-aware + ANE-coherent getBytesWithHandler) + 2%-98% percentile norm
        NSUInteger outW = mw, outH = mh;
        id<MTLTexture> rawDepthForShader = nil;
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
                // Always store MultiArray depth in R16Float so l3d_temporal_smooth's filter::linear is 100% valid on Apple7/8 GPUs!
                if (!self.rawDepthTex || self.rawDepthTex.width != outW || self.rawDepthTex.height != outH ||
                    self.rawDepthTex.pixelFormat != MTLPixelFormatR16Float) {
                    MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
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
                    if (!rawBytes || !self.rawDepthTex || byteSize < 0) return;
                    if ((outH > 1 && rowStride > (NSUIntegerMax / (outH - 1))) ||
                        (outW > 1 && colStride > (NSUIntegerMax / (outW - 1)))) {
                        return;
                    }
                    uint64_t maxRowOff = (uint64_t)(outH - 1) * (uint64_t)rowStride;
                    uint64_t maxColOff = (uint64_t)(outW - 1) * (uint64_t)colStride;
                    if (maxRowOff > (UINT64_MAX - maxColOff - 1)) return;
                    uint64_t neededElems = maxRowOff + maxColOff + 1;
                    if (neededElems > (UINT64_MAX / sizeof(float))) return;
                    uint64_t neededFP16Bytes = neededElems * sizeof(__fp16);
                    uint64_t neededFP32Bytes = neededElems * sizeof(float);
                    BOOL canDirect = (fastDirectFP16 && (byteSize == 0 || (uint64_t)byteSize >= neededFP16Bytes));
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
                        size_t total = outW * outH;
                        self->_uploadHalfBuf.resize(total);
                        if (isFP16) {
                            if (byteSize > 0 && (uint64_t)byteSize < neededFP16Bytes) {
                                L3DDiagLog(@"DepthEngine: FP16 MLMultiArray byteSize=%ld < needed=%llu -> skipping frame",
                                           (long)byteSize, (unsigned long long)neededFP16Bytes);
                                return;
                            }
                            const __fp16 *src = (const __fp16 *)rawBytes;
                            for (NSUInteger y = 0; y < outH; y++) {
                                const __fp16 *sRow = src + y * rowStride;
                                __fp16 *dRow = self->_uploadHalfBuf.data() + y * outW;
                                for (NSUInteger x = 0; x < outW; x++) {
                                    dRow[x] = l3dFloatToClampedFP16((float)sRow[x * colStride]);
                                }
                            }
                        } else if (arr.dataType == MLMultiArrayDataTypeFloat32) {
                            if (byteSize > 0 && (uint64_t)byteSize < neededFP32Bytes) {
                                L3DDiagLog(@"DepthEngine: FP32 MLMultiArray byteSize=%ld < needed=%llu -> skipping frame",
                                           (long)byteSize, (unsigned long long)neededFP32Bytes);
                                return;
                            }
                            const float *src = (const float *)rawBytes;
                            for (NSUInteger y = 0; y < outH; y++) {
                                const float *sRow = src + y * rowStride;
                                __fp16 *dRow = self->_uploadHalfBuf.data() + y * outW;
                                for (NSUInteger x = 0; x < outW; x++) {
                                    dRow[x] = l3dFloatToClampedFP16(sRow[x * colStride]);
                                }
                            }
                        } else {
                            if ((size_t)arr.count < total) {
                                return;
                            }
                            for (size_t i = 0; i < total; i++) {
                                self->_uploadHalfBuf[i] = l3dFloatToClampedFP16([arr[i] floatValue]);
                            }
                        }
                        for (NSUInteger y = yStart; y < yEnd; y += stepY) {
                            const __fp16 *row = self->_uploadHalfBuf.data() + y * outW;
                            for (NSUInteger x = xStart; x < xEnd; x += stepX) {
                                float v = (float)row[x];
                                if (std::isfinite(v)) self->_sampleBuf.push_back(v);
                            }
                        }
                        [self.rawDepthTex replaceRegion:MTLRegionMake2D(0, 0, outW, outH)
                                            mipmapLevel:0
                                              withBytes:self->_uploadHalfBuf.data()
                                            bytesPerRow:outW * sizeof(__fp16)];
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

            enum class L3DImageDepthFormat { Unsupported, Float16, Float32, UInt8 };
            L3DImageDepthFormat fmtKind = L3DImageDepthFormat::Unsupported;
            switch (fmt) {
                case kCVPixelFormatType_OneComponent16Half:
                case kCVPixelFormatType_DepthFloat16:
                case kCVPixelFormatType_DisparityFloat16:
                    fmtKind = L3DImageDepthFormat::Float16;
                    break;
                case kCVPixelFormatType_OneComponent32Float:
                case kCVPixelFormatType_DepthFloat32:
                case kCVPixelFormatType_DisparityFloat32:
                    fmtKind = L3DImageDepthFormat::Float32;
                    break;
                case kCVPixelFormatType_OneComponent8:
                    fmtKind = L3DImageDepthFormat::UInt8;
                    break;
                default:
                    fmtKind = L3DImageDepthFormat::Unsupported;
                    break;
            }

            if (fmtKind == L3DImageDepthFormat::Unsupported) {
                static int unsupportedFmtLogCnt = 0;
                if (unsupportedFmtLogCnt++ < 3) {
                    L3DDiagLog(@"DepthEngine: unsupported output CVPixelBuffer pixelFormat 0x%08x -> skipping frame", (unsigned int)fmt);
                }
            } else if (outW >= 32 && outH >= 32) {
                NSUInteger xStart = (NSUInteger)floor(_inflightCrop.uMin * outW);
                NSUInteger xEnd   = (NSUInteger)ceil((_inflightCrop.uMin + _inflightCrop.uSpan) * outW);
                NSUInteger yStart = (NSUInteger)floor(_inflightCrop.vMin * outH);
                NSUInteger yEnd   = (NSUInteger)ceil((_inflightCrop.vMin + _inflightCrop.vSpan) * outH);
                xStart = MIN(xStart, outW - 1); xEnd = MAX(xStart + 1, MIN(outW, xEnd));
                yStart = MIN(yStart, outH - 1); yEnd = MAX(yStart + 1, MIN(outH, yEnd));
                NSUInteger stepX = MAX((NSUInteger)1, (xEnd - xStart) / 32);
                NSUInteger stepY = MAX((NSUInteger)1, (yEnd - yStart) / 18);

                CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                const void *base = CVPixelBufferGetBaseAddress(pb);
                size_t bpr = CVPixelBufferGetBytesPerRow(pb);
                _sampleBuf.clear();
                _sampleBuf.reserve(600);

                if (base) {
                    if (fmtKind == L3DImageDepthFormat::Float16) {
                        if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, self.texCache, pb, NULL,
                                                                      MTLPixelFormatR16Float, outW, outH, 0, &outCVTex) == kCVReturnSuccess && outCVTex) {
                            rawDepthForShader = CVMetalTextureGetTexture(outCVTex);
                            if (rawDepthForShader) {
                                outPB = CVPixelBufferRetain(pb);
                            } else {
                                CFRelease(outCVTex);
                                outCVTex = NULL;
                            }
                        }
                        for (NSUInteger y = yStart; y < yEnd; y += stepY) {
                            const __fp16 *rowPtr = (const __fp16 *)((const uint8_t *)base + y * bpr);
                            for (NSUInteger x = xStart; x < xEnd; x += stepX) {
                                float v = (float)rowPtr[x];
                                if (std::isfinite(v)) _sampleBuf.push_back(v);
                            }
                        }
                    } else if (fmtKind == L3DImageDepthFormat::UInt8) {
                        if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, self.texCache, pb, NULL,
                                                                      MTLPixelFormatR8Unorm, outW, outH, 0, &outCVTex) == kCVReturnSuccess && outCVTex) {
                            rawDepthForShader = CVMetalTextureGetTexture(outCVTex);
                            if (rawDepthForShader) {
                                outPB = CVPixelBufferRetain(pb);
                            } else {
                                CFRelease(outCVTex);
                                outCVTex = NULL;
                            }
                        }
                        for (NSUInteger y = yStart; y < yEnd; y += stepY) {
                            const uint8_t *rowPtr = (const uint8_t *)base + y * bpr;
                            for (NSUInteger x = xStart; x < xEnd; x += stepX) {
                                _sampleBuf.push_back((float)rowPtr[x] / 255.0f);
                            }
                        }
                    } else if (fmtKind == L3DImageDepthFormat::Float32) {
                        if (!self.rawDepthTex || self.rawDepthTex.width != outW || self.rawDepthTex.height != outH ||
                            self.rawDepthTex.pixelFormat != MTLPixelFormatR16Float) {
                            MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                                                                          width:outW
                                                                                                         height:outH
                                                                                                      mipmapped:NO];
                            rd.usage = MTLTextureUsageShaderRead;
                            rd.storageMode = MTLStorageModeShared;
                            self.rawDepthTex = [self.device newTextureWithDescriptor:rd];
                        }
                        if (self.rawDepthTex) {
                            _uploadHalfBuf.resize(outW * outH);
                            for (NSUInteger y = 0; y < outH; y++) {
                                const float *sRow = (const float *)((const uint8_t *)base + y * bpr);
                                __fp16 *dRow = _uploadHalfBuf.data() + y * outW;
                                for (NSUInteger x = 0; x < outW; x++) {
                                    dRow[x] = l3dFloatToClampedFP16(sRow[x]);
                                }
                            }
                            for (NSUInteger y = yStart; y < yEnd; y += stepY) {
                                const __fp16 *rowPtr = _uploadHalfBuf.data() + y * outW;
                                for (NSUInteger x = xStart; x < xEnd; x += stepX) {
                                    float v = (float)rowPtr[x];
                                    if (std::isfinite(v)) _sampleBuf.push_back(v);
                                }
                            }
                            [self.rawDepthTex replaceRegion:MTLRegionMake2D(0, 0, outW, outH)
                                                mipmapLevel:0
                                                  withBytes:_uploadHalfBuf.data()
                                                bytesPerRow:outW * sizeof(__fp16)];
                            rawDepthForShader = self.rawDepthTex;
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
        }

        if (!rawDepthForShader) {
            finishEarly();
            return;
        }

        // 4. Temporal EMA on normalization bounds (prevents depth range "breathing" / pumping!)
        BOOL resetHist = _needsHistoryReset.exchange(false, std::memory_order_acq_rel) || !self.hasHistory;
        // Detect global scene cut via rapid range shift (>65% jump)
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
        tp.edgeSoftness = _highStrengthFactor.load(std::memory_order_relaxed);

        id<MTLCommandBuffer> tmpCB = [self.cmdQueue commandBuffer];
        id<MTLComputeCommandEncoder> tmpEnc = [tmpCB computeCommandEncoder];
        if (!tmpCB || !tmpEnc) {
            finishEarly();
            return;
        }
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
        if (lumaCopy) {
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
        }

        // Async GPU completion handler (no blocking waitUntilCompleted on depthQueue!)
        __weak L3DDepthEngine *weakSelf = self;
        id<MTLTexture> capturedSmooth = outSmooth;
        CVMetalTextureRef capturedCVTex = outCVTex;
        outCVTex = NULL;
        CVPixelBufferRef capturedPB = outPB;
        outPB = NULL;
        [tmpCB addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull completedCB) {
            L3DDepthEngine *strongSelf = weakSelf;
            if (capturedCVTex) {
                CFRelease(capturedCVTex);
                if (strongSelf && strongSelf.texCache) {
                    CVMetalTextureCacheFlush(strongSelf.texCache, 0);
                }
            }
            if (capturedPB) {
                CVPixelBufferRelease(capturedPB);
            }
            if (strongSelf) {
                if (completedCB.status != MTLCommandBufferStatusError) {
                    if (strongSelf->_historyGeneration.load(std::memory_order_acquire) == gen) {
                        [strongSelf.depthSwapLock lock];
                        strongSelf.activeDepthTex = capturedSmooth;
                        [strongSelf.depthSwapLock unlock];

                        strongSelf.usePingA = !strongSelf.usePingA;
                        strongSelf.hasHistory = YES;
                    }

                    // Track actual ANE depth FPS & latency
                    strongSelf.fpsCount += 1;
                    CFTimeInterval now = CACurrentMediaTime();
                    if (strongSelf.fpsLastTime == 0.0) {
                        strongSelf.fpsLastTime = now;
                    } else if (now - strongSelf.fpsLastTime >= 1.0) {
                        float fps = (float)(strongSelf.fpsCount / (now - strongSelf.fpsLastTime));
                        strongSelf->_depthFPS.store(fps, std::memory_order_relaxed);
                        [strongSelf setEngineStatusNameSafe:[NSString stringWithFormat:@"%@ (%ldx%ld %.0fms %.0fHz)",
                                                             strongSelf.modelDisplayTag,
                                                             (long)strongSelf.modelInputWidth,
                                                             (long)strongSelf.modelInputHeight,
                                                             strongSelf.emaInferMs,
                                                             fps]];
                        strongSelf.fpsCount = 0;
                        strongSelf.fpsLastTime = now;
                    }
                }
                strongSelf->_inferInFlight.store(false, std::memory_order_release);
            }
            dispatch_group_leave(grp);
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
                                           depthStrength:(float)depthStrength
                                         brightnessBoost:(float)brightnessBoost {
    if (!inputTexture || !device) return nil;

    L3DScopedNSLock synthGuard(self.synthLock);

    L3DDepthLoadState state = self.loadState;
    if (state == L3DDepthLoadStateFailed) {
        return nil;
    }
    if (state == L3DDepthLoadStateUnloaded) {
        if (!self.isModelInstalled) {
            return nil;
        }
        [self prepareWithDevice:device];
        state = self.loadState;
    }
    if (state == L3DDepthLoadStateLoading) {
        // ONLY emit warm-up l3d_flat_sbs while Loading and within 15.0s of load start
        double startT = _loadStartTime.load(std::memory_order_acquire);
        double elapsed = (startT > 0.0) ? (CACurrentMediaTime() - startT) : 0.0;
        if (elapsed > 15.0) {
            return nil;
        }
        if (![self ensureShadersReadyForDevice:device]) {
            return nil;
        }
    } else if (state != L3DDepthLoadStateReady) {
        return nil;
    }

    // Reset temporal depth history & clear stale depth whenever input aspect/resolution switches
    if (self.lastInputTexW != inputTexture.width || self.lastInputTexH != inputTexture.height) {
        self.lastInputTexW = inputTexture.width;
        self.lastInputTexH = inputTexture.height;
        [self resetTemporalHistory];
    }

    // Fix sRGB 2.2x double-gamma crush: sample raw sRGB bits via non-sRGB view when supported,
    // otherwise encode linear -> sRGB in shader before writing to non-sRGB BGRA8Unorm outputs.
    id<MTLTexture> sampleTexture = inputTexture;
    float encodeSRGB = 0.0f;
    MTLPixelFormat inFmt = inputTexture.pixelFormat;
    if (inFmt == MTLPixelFormatBGRA8Unorm_sRGB || inFmt == MTLPixelFormatRGBA8Unorm_sRGB) {
        MTLPixelFormat nonSRGBFmt = (inFmt == MTLPixelFormatBGRA8Unorm_sRGB)
            ? MTLPixelFormatBGRA8Unorm
            : MTLPixelFormatRGBA8Unorm;
        if ((inputTexture.usage & MTLTextureUsagePixelFormatView) != 0) {
            id<MTLTexture> viewTex = [inputTexture newTextureViewWithPixelFormat:nonSRGBFmt];
            if (viewTex) {
                sampleTexture = viewTex;
            } else {
                encodeSRGB = 1.0f;
            }
        } else {
            encodeSRGB = 1.0f;
        }
    }

    float clampedBoost = std::isfinite(brightnessBoost) ? fmaxf(1.0f, fminf(1.25f, brightnessBoost)) : 1.0f;
    float clampedStrength = std::isfinite(depthStrength) ? fmaxf(0.5f, fminf(10.0f, depthStrength)) : 1.0f;
    float highStrengthFactor = fmaxf(0.0f, fminf(1.0f, (clampedStrength - 5.0f) / 5.0f));
    _highStrengthFactor.store(highStrengthFactor, std::memory_order_relaxed);

    // 1. Decide if ANE depth estimation should run on this frame (encoded into the SAME command buffer
    // as DIBR below to eliminate the extra preCB submission + waitUntilCompleted stall!)
    BOOL shouldRunPreprocess = NO;
    uint64_t inferGen = 0;
    L3DPreprocessParamsCPU pp = {0.0f, 0.0f, 1.0f, 1.0f, encodeSRGB};
    if (state == L3DDepthLoadStateReady && self.inputMetalTex && self.currLumaTex) {
        double now = CACurrentMediaTime();
        double minInterval = [self currentMinInferInterval];
        if ((now - _lastInferSubmitTime.load(std::memory_order_relaxed)) >= minInterval) {
            bool expected = false;
            if (_inferInFlight.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
                _lastInferSubmitTime.store(now, std::memory_order_relaxed);
                inferGen = _historyGeneration.load(std::memory_order_acquire);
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
                pp.encodeSRGB = encodeSRGB;
                _inflightCrop = pp;
                shouldRunPreprocess = YES;
            }
        }
    }

    // 2. Grab latest temporally-smoothed depth texture
    id<MTLTexture> depthTex = nil;
    [self.depthSwapLock lock];
    depthTex = self.activeDepthTex;
    [self.depthSwapLock unlock];

    // 3. Allocate/reuse 3-slot SBS output texture ring (capped to 960px max per eye for AI 2D->3D)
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

    // Single combined command buffer: optional preprocess + DIBR stereo warp
    id<MTLCommandBuffer> cb = [self.cmdQueue commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!cb || !enc) {
        if (shouldRunPreprocess) _inferInFlight.store(false, std::memory_order_release);
        return nil;
    }

    if (shouldRunPreprocess) {
        NSUInteger mw = (NSUInteger)self.modelInputWidth;
        NSUInteger mh = (NSUInteger)self.modelInputHeight;
        MTLSize preTG = L3DMakeThreadgroupSize(self.preprocessPSO);
        MTLSize preGrid = L3DMakeThreadgroupGrid(mw, mh, preTG);
        [enc setComputePipelineState:self.preprocessPSO];
        [enc setTexture:sampleTexture atIndex:0];
        [enc setTexture:self.inputMetalTex atIndex:1];
        [enc setTexture:self.currLumaTex atIndex:2];
        [enc setBytes:&pp length:sizeof(pp) atIndex:0];
        [enc dispatchThreadgroups:preGrid threadsPerThreadgroup:preTG];
    }

    if (!depthTex) {
        // Warm-up pass (during Loading <=15.0s or first Ready frame awaiting ANE depth): clean flat Full-SBS
        L3DFlatSBSParamsCPU fp;
        fp.brightnessBoost = clampedBoost;
        fp.encodeSRGB = encodeSRGB;
        MTLSize flatTG = L3DMakeThreadgroupSize(self.flatSbsPSO);
        MTLSize flatGrid = L3DMakeThreadgroupGrid(sbsW, sbsH, flatTG);
        [enc setComputePipelineState:self.flatSbsPSO];
        [enc setTexture:sampleTexture atIndex:0];
        [enc setTexture:outTex atIndex:1];
        [enc setBytes:&fp length:sizeof(fp) atIndex:0];
        [enc dispatchThreadgroups:flatGrid threadsPerThreadgroup:flatTG];
    } else {
        // 4. GPU DIBR Stereo Synthesis (~0.18ms on A18 GPU!)
        // Soft-saturating tanh disparity curve keeps 0.5x..5.0x natural while scaling smoothly up to 10.0x:
        //   5.0x -> 0.0256 (Plus 0.0287), 10.0x -> 0.0429 (Plus 0.0463), soft ceiling 0.058.
        // Edge margin scales up to 0.024 so max background shift (~0.0162 at 10x+Plus) never exposes border clamping.
        float rawDisparity = 0.0055f * clampedStrength * (plusMode ? 1.15f : 1.0f);
        const float kSoftMaxDisparity = 0.058f;
        L3DDIBRParamsCPU dp;
        dp.maxDisparity       = kSoftMaxDisparity * tanhf(rawDisparity / kSoftMaxDisparity);
        dp.convergence        = 0.70f;
        dp.swapSign           = swapEyes ? -1.0f : 1.0f;
        dp.edgeMargin         = fminf(0.024f, dp.maxDisparity * 0.45f);
        dp.brightnessBoost    = clampedBoost;
        dp.encodeSRGB         = encodeSRGB;
        dp.highStrengthFactor = highStrengthFactor;

        MTLSize dibrTG = L3DMakeThreadgroupSize(self.dibrPSO);
        MTLSize dibrGrid = L3DMakeThreadgroupGrid(sbsW, sbsH, dibrTG);
        [enc setComputePipelineState:self.dibrPSO];
        [enc setTexture:sampleTexture atIndex:0];
        [enc setTexture:depthTex atIndex:1];
        [enc setTexture:outTex atIndex:2];
        [enc setBytes:&dp length:sizeof(dp) atIndex:0];
        [enc dispatchThreadgroups:dibrGrid threadsPerThreadgroup:dibrTG];
    }

    [enc endEncoding];
    if (shouldRunPreprocess) {
        dispatch_group_t grp = self.inflightGroup;
        dispatch_group_enter(grp);
        __weak L3DDepthEngine *weakSelf = self;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull completedCB) {
            L3DDepthEngine *strongSelf = weakSelf;
            if (!strongSelf || completedCB.status == MTLCommandBufferStatusError) {
                if (strongSelf) strongSelf->_inferInFlight.store(false, std::memory_order_release);
                dispatch_group_leave(grp);
                return;
            }
            dispatch_async(strongSelf.depthQueue, ^{
                [strongSelf runInferenceOnDepthQueueWithGroup:grp generation:inferGen];
            });
        }];
    }
    [cb commit];
    [cb waitUntilCompleted];

    return outTex;
}

@end
