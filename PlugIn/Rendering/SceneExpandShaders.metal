#include <metal_stdlib>
using namespace metal;

struct SceneExpandUniforms {
    // Active live-video rect in normalized [0..1] canvas coordinates (top-left origin).
    float4 activeRect;          // (minX, minY, maxX, maxY)
    // User framing transform applied to live video inside the target canvas.
    float2 videoOffset;         // normalized shift (-0.5..0.5)
    float  videoScale;          // default 1.0
    float  seamFeather;         // normalized feather width (0.0..0.15)

    // Realism & live matching parameters.
    float  exposureMatch;       // 0.0..1.0
    float  colorMatch;          // 0.0..1.0
    float  grainAmount;         // 0.0..1.0
    float  expandedBlur;        // 0.0..1.0 (soft blur in expanded zone for captions)

    // Reference border RGB captured when the AI plate was generated.
    float4 referenceBorderRGB;  // (r, g, b, validFlag)

    // Optional camera-tracked plate offset for handheld shots.
    float2 plateOffset;         // normalized translation
    float  plateRotation;       // radians
    float  frameTimeSeconds;    // drives animated sensor grain

    // Flags.
    uint   hasExpandedPlate;    // 0 = passthrough only, 1 = composite expanded plate
    uint   showSeamGuide;       // 1 = draw dashed seam alignment guide
    uint   tileOriginX;         // destination tile X offset in full canvas pixels
    uint   tileOriginY;         // destination tile Y offset in full canvas pixels
    uint   fullWidth;
    uint   fullHeight;
    uint   srcOriginX;
    uint   srcOriginY;
};

struct BorderStats {
    float4 meanRGB;             // (r, g, b, sampleCount)
};

// Fast hash for temporally varying, spatially uncorrelated camera sensor grain.
static inline float hash13(float3 p3) {
    p3 = fract(p3 * 0.1031f);
    p3 += dot(p3, p3.zyx + 31.32f);
    return fract((p3.x + p3.y) * p3.z);
}

static inline float3 srgbToLinear(float3 c) {
    return pow(max(c, float3(0.0f)), float3(2.2f));
}

static inline float3 linearToSrgb(float3 c) {
    return pow(max(c, float3(0.0f)), float3(1.0f / 2.2f));
}

/// Samples a thin strip just inside the active video border so the composite pass
/// can dynamically match exposure and color temperature every frame.
kernel void sampleBorderStatsKernel(
    texture2d<float, access::sample> sourceTex [[texture(0)]],
    constant SceneExpandUniforms& u            [[buffer(0)]],
    device BorderStats* outStats               [[buffer(1)]],
    uint tid                                   [[thread_index_in_threadgroup]]
) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    threadgroup float4 localSums[256];

    float minX = u.activeRect.x;
    float minY = u.activeRect.y;
    float maxX = u.activeRect.z;
    float maxY = u.activeRect.w;

    float inset = 0.012f;
    float t = (float(tid) + 0.5f) / 64.0f;
    float2 uv;
    if (tid < 64) {
        // Top border strip
        uv = float2(mix(minX + inset, maxX - inset, t), minY + inset);
    } else if (tid < 128) {
        // Bottom border strip
        float t2 = (float(tid - 64) + 0.5f) / 64.0f;
        uv = float2(mix(minX + inset, maxX - inset, t2), maxY - inset);
    } else if (tid < 192) {
        // Left border strip
        float t3 = (float(tid - 128) + 0.5f) / 64.0f;
        uv = float2(minX + inset, mix(minY + inset, maxY - inset, t3));
    } else {
        // Right border strip
        float t4 = (float(tid - 192) + 0.5f) / 64.0f;
        uv = float2(maxX - inset, mix(minY + inset, maxY - inset, t4));
    }

    float4 px = sourceTex.sample(linearSampler, clamp(uv, 0.001f, 0.999f));
    float valid = (px.a > 0.5f) ? 1.0f : 0.0f;
    localSums[tid] = float4(px.rgb * valid, valid);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Parallel reduction across 256 threads
    for (uint stride = 128; stride > 0; stride >>= 1) {
        if (tid < stride) {
            localSums[tid] += localSums[tid + stride];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (tid == 0) {
        float count = max(localSums[0].w, 1.0f);
        outStats[0].meanRGB = float4(localSums[0].rgb / count, localSums[0].w);
    }
}

/// Samples the AI-expanded plate with optional smooth disc blur (useful to subtly
/// soften expanded top/bottom regions behind captions).
static inline float4 samplePlateWithBlur(
    texture2d<float, access::sample> plateTex,
    sampler s,
    float2 uv,
    float blurStrength,
    float2 texelSize
) {
    if (blurStrength <= 0.001f) {
        return plateTex.sample(s, uv);
    }

    float radius = blurStrength * 14.0f;
    const float2 offsets[12] = {
        float2( 1.000f,  0.000f), float2( 0.500f,  0.866f),
        float2(-0.500f,  0.866f), float2(-1.000f,  0.000f),
        float2(-0.500f, -0.866f), float2( 0.500f, -0.866f),
        float2( 0.433f,  0.250f), float2( 0.000f,  0.500f),
        float2(-0.433f,  0.250f), float2(-0.433f, -0.250f),
        float2( 0.000f, -0.500f), float2( 0.433f, -0.250f)
    };

    float4 accum = plateTex.sample(s, uv) * 2.0f;
    float weightSum = 2.0f;
    for (int i = 0; i < 12; ++i) {
        float2 sampleUV = clamp(uv + offsets[i] * texelSize * radius, 0.001f, 0.999f);
        accum += plateTex.sample(s, sampleUV);
        weightSum += 1.0f;
    }
    return accum / weightSum;
}

/// Real-time 60fps compositor: blends live video over the AI-expanded plate with
/// dynamic border exposure/tint matching, feathered seams, and live matched grain.
kernel void compositeExpandedSceneKernel(
    texture2d<float, access::sample> sourceTex [[texture(0)]],
    texture2d<float, access::sample> plateTex  [[texture(1)]],
    texture2d<float, access::write>  destTex   [[texture(2)]],
    constant SceneExpandUniforms& u            [[buffer(0)]],
    constant BorderStats& stats                [[buffer(1)]],
    uint2 gid                                  [[thread_position_in_grid]]
) {
    if (gid.x >= destTex.get_width() || gid.y >= destTex.get_height()) {
        return;
    }

    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    // Compute normalized canvas coordinate in full output frame.
    float2 fullSize = float2(max(u.fullWidth, 1u), max(u.fullHeight, 1u));
    float2 canvasPx = float2(float(gid.x + u.tileOriginX) + 0.5f,
                             float(gid.y + u.tileOriginY) + 0.5f);
    float2 uv = canvasPx / fullSize;

    // Apply inverse framing transform to sample the live video layer.
    float2 center = float2(0.5f, 0.5f);
    float invScale = 1.0f / max(u.videoScale, 0.1f);
    float2 videoUV = (uv - center - u.videoOffset) * invScale + center;

    // Active rect transformed into current framed canvas space.
    float2 rMin = (u.activeRect.xy - center) * u.videoScale + center + u.videoOffset;
    float2 rMax = (u.activeRect.zw - center) * u.videoScale + center + u.videoOffset;

    float4 liveSample = float4(0.0f);
    bool insideSource = (videoUV.x >= 0.0f && videoUV.x <= 1.0f &&
                         videoUV.y >= 0.0f && videoUV.y <= 1.0f);
    if (insideSource) {
        liveSample = sourceTex.sample(linearSampler, videoUV);
    }

    float4 finalColor = liveSample;

    if (u.hasExpandedPlate != 0u) {
        // Signed inward distance from the active video edges (>0 inside active rect).
        float dLeft   = uv.x - rMin.x;
        float dRight  = rMax.x - uv.x;
        float dTop    = uv.y - rMin.y;
        float dBottom = rMax.y - uv.y;
        float minEdgeDist = min(min(dLeft, dRight), min(dTop, dBottom));

        float feather = max(u.seamFeather, 0.002f);
        // Smoothstep keeps the seam strictly inside the active rect so black bars never bleed.
        float liveWeight = smoothstep(0.0f, feather, minEdgeDist) * liveSample.a;

        // Transform UV for optional camera-tracked expanded plate.
        float2 plateCentered = uv - center - u.plateOffset;
        float c = cos(-u.plateRotation);
        float s = sin(-u.plateRotation);
        float2 plateUV = float2(
            plateCentered.x * c - plateCentered.y * s,
            plateCentered.x * s + plateCentered.y * c
        ) + center;
        plateUV = clamp(plateUV, 0.001f, 0.999f);

        // Ramp caption-safe blur smoothly outside the seam so edges stay razor sharp.
        float outsideFactor = smoothstep(0.0f, feather * 3.0f, -minEdgeDist);
        float2 plateTexel = 1.0f / float2(max(plateTex.get_width(), 1u), max(plateTex.get_height(), 1u));
        float4 plateSample = samplePlateWithBlur(
            plateTex,
            linearSampler,
            plateUV,
            u.expandedBlur * outsideFactor,
            plateTexel
        );

        // Dynamic exposure & color temperature match against current live video border.
        if (u.referenceBorderRGB.w > 0.5f && stats.meanRGB.w > 0.5f) {
            float3 refRGB = max(u.referenceBorderRGB.rgb, float3(0.02f));
            float3 curRGB = max(stats.meanRGB.rgb, float3(0.02f));

            float refLuma = dot(refRGB, float3(0.2126f, 0.7152f, 0.0722f));
            float curLuma = dot(curRGB, float3(0.2126f, 0.7152f, 0.0722f));
            float lumaGain = clamp(curLuma / max(refLuma, 0.02f), 0.65f, 1.50f);

            float3 chromaRatio = clamp((curRGB / max(curLuma, 0.02f)) /
                                       (refRGB / max(refLuma, 0.02f)),
                                       float3(0.80f), float3(1.25f));

            float3 combinedGain = mix(float3(1.0f), float3(lumaGain), u.exposureMatch) *
                                  mix(float3(1.0f), chromaRatio, u.colorMatch);
            plateSample.rgb *= combinedGain;
        }

        // Animated camera sensor grain in the expanded regions (weighted to midtones).
        if (u.grainAmount > 0.001f) {
            float timeQuantized = floor(u.frameTimeSeconds * 60.0f) * 0.017f;
            float nR = hash13(float3(canvasPx, timeQuantized + 1.13f)) - 0.5f;
            float nG = hash13(float3(canvasPx, timeQuantized + 7.31f)) - 0.5f;
            float nB = hash13(float3(canvasPx, timeQuantized + 13.7f)) - 0.5f;
            float luma = dot(plateSample.rgb, float3(0.2126f, 0.7152f, 0.0722f));
            float midtoneWeight = 1.0f - abs(luma - 0.5f) * 1.4f;
            float3 grain = mix(float3(nG), float3(nR, nG, nB), 0.35f);
            plateSample.rgb += grain * (u.grainAmount * 0.065f) * clamp(midtoneWeight, 0.25f, 1.0f);
        }

        finalColor = float4(
            mix(plateSample.rgb, liveSample.rgb, liveWeight),
            max(plateSample.a, liveWeight)
        );
    }

    // Optional alignment guide right along the active video border.
    if (u.showSeamGuide != 0u) {
        float2 pxToMin = abs(uv - rMin) * fullSize;
        float2 pxToMax = abs(uv - rMax) * fullSize;
        bool onH = ((pxToMin.y < 2.0f || pxToMax.y < 2.0f) && uv.x >= rMin.x && uv.x <= rMax.x);
        bool onV = ((pxToMin.x < 2.0f || pxToMax.x < 2.0f) && uv.y >= rMin.y && uv.y <= rMax.y);
        if (onH || onV) {
            float dash = fmod(canvasPx.x + canvasPx.y, 16.0f);
            if (dash < 9.0f) {
                finalColor.rgb = mix(finalColor.rgb, float3(1.0f, 0.15f, 0.65f), 0.85f);
                finalColor.a = 1.0f;
            }
        }
    }

    destTex.write(finalColor, gid);
}
