//-----------------------------------------------------------------------------
// File: ShadowSampling.hlsli
// Desc: Cascaded shadow map sampling + celestial-body ray test, shared by
//       lit shaders that need to receive shadows.  Factored out of
//       Default.hlsl so Planet.hlsl (and any other per-mesh shader override)
//       can call into the same helpers — without this, NounPlanet's shader
//       override silently dropped both shadow mechanisms when planets
//       stopped going through the Default.hlsl lighting path.
//
//       Required CB members (defined in Common.hlsli):
//         CBPerFrame:  vShadowFocus, fShadowDistance, fShadowDepthRange,
//                      szShadowMap, nShadowPCFTaps, vOccluders[32],
//                      nNumOccluders
//         CBPerLight:  mCascadeViewProj[4], vCascadeSplits
//       Required textures: tShadowMap (t7), sLinear (s0)
// (c)2026 Palestar
//-----------------------------------------------------------------------------

#ifndef SHADOW_SAMPLING_HLSLI
#define SHADOW_SAMPLING_HLSLI

#include "Common.hlsli"

#define SHADOW_BIAS_WORLD       3.0f
#define NUM_CASCADES            4
#define CASCADE_BLEND_RANGE     0.15f   // fraction of cascade radius used for blending
#define SHADOW_PCF_TAPS_MAX     32

//-----------------------------------------------------------------------------
// Cascaded shadow map sampling
// Atlas layout: 2x2 grid, each quadrant = szShadowMap/2
//   Cascade 0: top-left     Cascade 1: top-right
//   Cascade 2: bottom-left  Cascade 3: bottom-right
//-----------------------------------------------------------------------------

// 32-tap Poisson disk for smooth soft shadows.  Order is significant —
// the first 4 / 8 / 16 / 32 entries each form a roughly-uniform sub-disk
// so the shadow PCF loop can scale tap count via SHADOW_PCF_TAPS_MAX
// without clustering the samples into one region of the disk.
//   LOW (4 taps), MEDIUM (8), HIGH (16): use the original 16-point set in
//   slots 0-15 — those positions are unchanged for back-compat.
//   EXTREME (32 taps): adds 16 hand-picked gap-filler points in slots
//   16-31.  Combined 32-point distribution covers the disk densely
//   enough for smoother penumbra gradients without the clusters that
//   would come from a uniform random fill.
static const float2 poissonDisk[32] = {
    // Slots 0-15 — original 16-point set, unchanged
    float2(-0.9420f, -0.3990f), float2( 0.9456f, -0.7685f),
    float2(-0.0942f, -0.9294f), float2( 0.3448f,  0.2935f),
    float2(-0.9159f,  0.4579f), float2(-0.8154f, -0.8796f),
    float2(-0.3826f,  0.2768f), float2( 0.9748f,  0.7562f),
    float2( 0.4432f, -0.4032f), float2(-0.5067f, -0.0876f),
    float2( 0.0592f,  0.8639f), float2(-0.2370f,  0.8855f),
    float2( 0.3942f,  0.7170f), float2( 0.7413f, -0.1150f),
    float2(-0.6667f,  0.6773f), float2( 0.1584f, -0.6624f),
    // Slots 16-31 — gap-fill points placed in the larger voids of the
    // first 16, walking around the disk to avoid clustering.
    float2( 0.8500f,  0.3000f), float2(-0.0500f,  0.0500f),
    float2( 0.6500f, -0.5500f), float2( 0.6200f,  0.4500f),
    float2(-0.1000f, -0.3500f), float2(-0.7000f,  0.1000f),
    float2( 0.2000f,  0.5500f), float2(-0.5500f, -0.5500f),
    float2( 0.2500f, -0.2000f), float2( 0.5500f,  0.0500f),
    float2(-0.3500f, -0.4000f), float2( 0.1000f,  0.3000f),
    float2(-0.0500f, -0.5500f), float2( 0.7500f,  0.4000f),
    float2(-0.5000f,  0.5000f), float2( 0.4000f, -0.8500f)
};

// Interleaved gradient noise for per-pixel rotation (no banding)
float interleavedGradientNoise(float2 screenPos)
{
    float3 magic = float3(0.06711056f, 0.00583715f, 52.9829189f);
    return frac(magic.z * frac(dot(screenPos, magic.xy)));
}

float sampleShadowCascade(int cascade, float3 worldPos, float2 screenPos)
{
    static const float2 cascadeOffsets[NUM_CASCADES] = {
        float2(0.0f, 0.0f), float2(0.5f, 0.0f),
        float2(0.0f, 0.5f), float2(0.5f, 0.5f)
    };

    // Default = "fully lit" (no shadow).  Single-return-at-end pattern keeps
    // fxc's uniform-flow analysis happy; an early `return 1.0f` from the
    // out-of-cascade branch tripped X4000 ("use of potentially uninitialized
    // variable").  Behaviour is identical.
    float fResult = 1.0f;

    // Project to cascade's light space
    float4 lightPos = mul(float4(worldPos, 1.0f), mCascadeViewProj[cascade]);
    float2 vLocalUV = (lightPos.xy / lightPos.w) * float2(0.5f, -0.5f) + 0.5f;

    if (!any(vLocalUV < 0.0f) && !any(vLocalUV > 1.0f))
    {
        // Map to atlas quadrant
        float2 vAtlasUV = vLocalUV * 0.5f + cascadeOffsets[cascade];

        float fRefDepth = lightPos.z / lightPos.w;
        float fBiasNDC = (fShadowDepthRange > 0.0f) ? (SHADOW_BIAS_WORLD / fShadowDepthRange) : 0.001f;
        float fInvShadowDist = 1.0f / max(fShadowDistance, 0.001f);

        float2 vTexel = 1.0f / szShadowMap;

        // PCF bounds clamped to cascade quadrant
        float2 quadMin = cascadeOffsets[cascade] + vTexel;
        float2 quadMax = cascadeOffsets[cascade] + 0.5f - vTexel;

        // Per-pixel rotation angle from interleaved gradient noise
        float angle = interleavedGradientNoise(screenPos) * 6.2831853f;
        float sa = sin(angle);
        float ca = cos(angle);

        // Poisson disk PCF — N taps with per-pixel rotation.  N comes from
        // CB.nShadowPCFTaps (set per-frame from DisplayDevice::sm_nShaderDetail).
        // SHADOW_PCF_TAPS_MAX = 32 = the size of poissonDisk; LOW takes the
        // first 4 entries, MEDIUM the first 8, HIGH the first 16, EXTREME all
        // 32.  The poisson set is pre-arranged so the first N samples form a
        // reasonable sub-disk (no clustering); see poissonDisk definition.
        float fShadow = 0.0f;
        float filterRadius = 2.5f;     // in texels
        int nTaps = clamp(nShadowPCFTaps, 1, SHADOW_PCF_TAPS_MAX);

        [loop]
        for (int i = 0; i < nTaps && i < SHADOW_PCF_TAPS_MAX; i++)
        {
            // Rotate the Poisson sample
            float2 offset = float2(
                poissonDisk[i].x * ca - poissonDisk[i].y * sa,
                poissonDisk[i].x * sa + poissonDisk[i].y * ca
            );
            float2 sampleUV = clamp(vAtlasUV + offset * filterRadius * vTexel, quadMin, quadMax);
            float fStoredDepth = tShadowMap.SampleLevel(sLinear, sampleUV, 0).r;

            if (fStoredDepth < 0.999f)
            {
                float fBiasedDepth = fStoredDepth + fBiasNDC;
                float fDepthDiff = fRefDepth - fBiasedDepth;
                if (fDepthDiff > 0.0f)
                {
                    float fDistanceScale = 1.0f - (fDepthDiff * fShadowDepthRange * fInvShadowDist);
                    fShadow += max(fDistanceScale, 0.0f);
                }
            }
        }

        fResult = saturate(1.0f - fShadow / (float)nTaps);
    }

    return fResult;
}

// Pick a primary cascade based on distance from shadow focus, sample it,
// optionally blend toward the next cascade at the boundary.  Takes the
// world position and screen-space position directly so non-VS_OUTPUT
// shaders (e.g. Planet.hlsl with its own VS_PLANET_OUTPUT) can call in.
float calculateLightAmount(float3 worldPos, float2 screenPos)
{
    float dist = distance(worldPos, vShadowFocus.xyz);

    // Select primary cascade
    int cascade = 3;
    if (dist < vCascadeSplits.x) cascade = 0;
    else if (dist < vCascadeSplits.y) cascade = 1;
    else if (dist < vCascadeSplits.z) cascade = 2;

    float shadowA = sampleShadowCascade(cascade, worldPos, screenPos);

    // Blend between cascades at boundaries for smooth transitions
    if (cascade < 3)
    {
        float splitDist = vCascadeSplits[cascade];
        float blendStart = splitDist * (1.0f - CASCADE_BLEND_RANGE);
        if (dist > blendStart)
        {
            float blendFactor = saturate((dist - blendStart) / (splitDist - blendStart));
            float shadowB = sampleShadowCascade(cascade + 1, worldPos, screenPos);
            shadowA = lerp(shadowA, shadowB, blendFactor);
        }
    }

    return shadowA;
}

//-----------------------------------------------------------------------------
// Celestial-body shadow test (Chunk 4.5).  Returns 1 if the ray from `worldPos`
// in direction `toSun` does NOT hit any of the submitted occluder spheres
// (i.e. the lit point can see the sun), 0 if any occluder is in the way.
// Origin is offset slightly along the normal before testing so the surface
// itself doesn't self-shadow.  Skips occluders the origin is already inside
// (the origin's own planet shouldn't shadow it).
//
// `fDistToSun` bounds the test as a SEGMENT (origin → sun) rather than an
// infinite ray.  Without this bound a planet BEYOND the sun on the same ray
// would falsely shadow the surface — the ray-hit test fires regardless of
// whether the sphere is between origin and the light or past the light.  In
// DarkSpace the sun is a POINT light so the caller can pass the actual
// origin→sun distance; for true directional lights pass a very large value
// (e.g. 1e20) to disable the bound.
//-----------------------------------------------------------------------------
float celestialSunVisibility(float3 worldPos, float3 toSun, float3 normal, float fDistToSun)
{
    // Push origin off the surface to avoid self-intersection from precision
    // slop on the sphere we're sitting on.
    float3 origin = worldPos + normal * 1.0f;

    // Single-return-at-end pattern: fxc's [unroll] flow analysis flags multi-
    // return functions with X4000 even when every path is reachable.  Same
    // semantics, no warning.
    float fResult = 1.0f;

    [unroll]
    for (int i = 0; i < 32; ++i)
    {
        if (i >= nNumOccluders)
            break;

        float4 occ = vOccluders[i];     // xyz = world centre, w = radius
        float3 oc  = occ.xyz - origin;
        float  dCenterSq = dot(oc, oc);
        float  rSq = occ.w * occ.w;

        // Skip: origin is INSIDE this occluder (e.g. surface point on its own
        // planet).  Shouldn't shadow itself.
        if (dCenterSq < rSq)
            continue;

        // Closest-approach distance from ray to sphere centre.
        float t = dot(oc, toSun);
        if (t <= 0.0f)
            continue;       // sphere is behind the origin along the sun ray
        if (t >= fDistToSun)
            continue;       // sphere is BEYOND the sun on the ray — light from
                            // the sun reaches origin without intersecting it

        // Squared perpendicular distance from sphere centre to the ray.
        float perpSq = dCenterSq - t * t;
        if (perpSq < rSq)
        {
            fResult = 0.0f; // segment hits sphere: shadowed
            break;
        }
    }
    return fResult;
}

#endif // SHADOW_SAMPLING_HLSLI
