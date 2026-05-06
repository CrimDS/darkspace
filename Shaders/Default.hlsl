//-----------------------------------------------------------------------------
// File: Default.hlsl
// Desc: Medusa Uber Shader for DX12.
//       Single-light Phong shader with cascaded shadow mapping, bump mapping,
//       hemisphere ambient, Fresnel rim lighting, and lightmap support.
//       Geometry is rendered once per light.
// (c)2024 Palestar
//-----------------------------------------------------------------------------

#include "Common.hlsli"

//-----------------------------------------------------------------------------
// Shadow tuning
//-----------------------------------------------------------------------------

#define SHADOW_BIAS_WORLD       3.0f
#define NUM_CASCADES            4
#define CASCADE_BLEND_RANGE     0.15f   // fraction of cascade radius used for blending

//-----------------------------------------------------------------------------
// Vertex Shader
//-----------------------------------------------------------------------------

VS_OUTPUT vs_main(VS_INPUT v)
{
    VS_OUTPUT rv;

    rv.vWorldPos    = mul(v.vPosition, mWorld);
    rv.vPosition    = mul(rv.vWorldPos, mView);
    rv.vPosition    = mul(rv.vPosition, mProj);
    rv.vUV          = v.vUV;
    rv.vNormal      = mul(v.vNormal, (float3x3)mWorld);

    // Tangent & binormal only needed for bump mapping
    rv.vTangent  = float3(0, 0, 0);
    rv.vBinormal = float3(0, 0, 0);
    if (bEnableBumpMap)
    {
        float3 c1 = cross(v.vNormal, float3(0.0, 0.0, 1.0));
        float3 c2 = cross(v.vNormal, float3(0.0, 1.0, 0.0));
        float3 tangent = dot(c1, c1) > dot(c2, c2) ? c1 : c2;
        rv.vTangent  = mul(normalize(tangent), (float3x3)mWorld);
        rv.vBinormal = mul(normalize(cross(v.vNormal, tangent)), (float3x3)mWorld);
    }

    // vLightPos unused with CSM — projection done per-pixel in PS
    rv.vLightPos = float4(0, 0, 0, 1);

    return rv;
}

//-----------------------------------------------------------------------------
// Cascaded shadow map sampling
// Atlas layout: 2x2 grid, each quadrant = szShadowMap/2
//   Cascade 0: top-left     Cascade 1: top-right
//   Cascade 2: bottom-left  Cascade 3: bottom-right
//-----------------------------------------------------------------------------

// 16-tap Poisson disk for smooth soft shadows.  Order is significant —
// the first 4 / 8 / 16 entries each form a roughly-uniform sub-disk so
// the shadow PCF loop can scale tap count via SHADOW_PCF_TAPS_MAX without
// clustering the samples into one region of the disk.
#define SHADOW_PCF_TAPS_MAX 16
static const float2 poissonDisk[16] = {
    float2(-0.9420f, -0.3990f), float2( 0.9456f, -0.7685f),
    float2(-0.0942f, -0.9294f), float2( 0.3448f,  0.2935f),
    float2(-0.9159f,  0.4579f), float2(-0.8154f, -0.8796f),
    float2(-0.3826f,  0.2768f), float2( 0.9748f,  0.7562f),
    float2( 0.4432f, -0.4032f), float2(-0.5067f, -0.0876f),
    float2( 0.0592f,  0.8639f), float2(-0.2370f,  0.8855f),
    float2( 0.3942f,  0.7170f), float2( 0.7413f, -0.1150f),
    float2(-0.6667f,  0.6773f), float2( 0.1584f, -0.6624f)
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
        // SHADOW_PCF_TAPS_MAX = 16 = the size of poissonDisk; LOW takes the
        // first 4 entries, MEDIUM the first 8, HIGH/EXTREME all 16.  The
        // poisson set is pre-arranged so the first N samples form a reasonable
        // sub-disk (no clustering); see poissonDisk definition.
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

float calculateLightAmount(VS_OUTPUT input)
{
    float dist = distance(input.vWorldPos.xyz, vShadowFocus.xyz);
    float2 screenPos = input.vPosition.xy;

    // Select primary cascade
    int cascade = 3;
    if (dist < vCascadeSplits.x) cascade = 0;
    else if (dist < vCascadeSplits.y) cascade = 1;
    else if (dist < vCascadeSplits.z) cascade = 2;

    float shadowA = sampleShadowCascade(cascade, input.vWorldPos.xyz, screenPos);

    // Blend between cascades at boundaries for smooth transitions
    if (cascade < 3)
    {
        float splitDist = vCascadeSplits[cascade];
        float blendStart = splitDist * (1.0f - CASCADE_BLEND_RANGE);
        if (dist > blendStart)
        {
            float blendFactor = saturate((dist - blendStart) / (splitDist - blendStart));
            float shadowB = sampleShadowCascade(cascade + 1, input.vWorldPos.xyz, screenPos);
            shadowA = lerp(shadowA, shadowB, blendFactor);
        }
    }

    return shadowA;
}

//-----------------------------------------------------------------------------
// Celestial-body shadow test (Chunk 4.5).  Returns 1 if the ray from `origin`
// in direction `toSun` does NOT hit any of the submitted occluder spheres
// (i.e. the lit point can see the sun), 0 if any occluder is in the way.
// Origin is offset slightly along the normal before testing so the surface
// itself doesn't self-shadow.  Skips occluders the origin is already inside
// (the origin's own planet shouldn't shadow it).
//
// Defined ABOVE applyDiffuseSpecular because HLSL requires definition-
// before-use — calling forward into a later-defined function is a compile
// error in FXC and most DXC configurations, even when the call site is
// inside an `else if` that's runtime-conditional.
//-----------------------------------------------------------------------------
float celestialSunVisibility(float3 worldPos, float3 toSun, float3 normal)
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

        // Squared perpendicular distance from sphere centre to the ray.
        float perpSq = dCenterSq - t * t;
        if (perpSq < rSq)
        {
            fResult = 0.0f; // ray hits sphere: shadowed
            break;
        }
    }
    return fResult;
}

//-----------------------------------------------------------------------------
// Phong lighting with energy-conserving Blinn specular + Fresnel rim
//-----------------------------------------------------------------------------

float4 applyDiffuseSpecular(float fLightAmount, VS_OUTPUT input)
{
    float4 vPixel = 0.0f;

    float3 lightDir = vLightDirection.xyz;
    if (nLightType == LIGHT_POINT)
    {
        float3 vLightDelta = input.vWorldPos.xyz - vLightPosition.xyz;
        lightDir = normalize(vLightDelta);
        float fLightDistance = length(vLightDelta);
        fLightAmount *= 1.0f / (vAttenuation.x + (vAttenuation.y * fLightDistance));
    }

    // Chunk 4.5 — celestial-body shadow casting.  Ray-test from the lit point
    // toward the light against the submitted occluder spheres.  If anything's
    // in the way, this point is in 3D shadow and gets no direct light (ambient
    // / IBL still fills it).
    //
    // Applies to BOTH directional AND point lights because in DarkSpace the
    // sun is typically authored as a POINT NodeLight in the star's .prt scene
    // tree, not a global directional light.  The test direction is "toward
    // the light source" — for point lights that's -lightDir (we already
    // computed lightDir as surface→light), for directional that's also
    // -lightDir (lightDir = vLightDirection points light→surface).
    if (nNumOccluders > 0 && nLightType != LIGHT_SPOT)
    {
        fLightAmount *= celestialSunVisibility(input.vWorldPos.xyz, -lightDir, input.vNormal);
    }

    // Compute NdotL once, derive half-lambert from it
    float fRawNdotL = dot(input.vNormal, -lightDir);
    float NdotL = max(0.0f, fRawNdotL);
    float fHalfLambert = fRawNdotL * 0.5f + 0.5f;
    fHalfLambert *= fHalfLambert;
    float fWrappedDiffuse = fLightAmount * lerp(NdotL, fHalfLambert, 0.3f);

    // Compute view direction once for specular + rim
    float3 viewDir = normalize(vCameraPos - input.vWorldPos.xyz);

    if (bEnableDiffuse)
    {
        float4 vTexel = tDiffuse.Sample(sLinear, input.vUV);
        vPixel.xyz += (vTexel.xyz * vMatDiffuse.xyz * vLightDiffuse.xyz) * fWrappedDiffuse;
        vPixel.xyz += (vTexel.xyz * vMatEmissive.xyz);
        vPixel.w = vTexel.w * vMatDiffuse.w;
    }
    else
    {
        vPixel.xyz += (vMatDiffuse.xyz * vLightDiffuse.xyz) * fWrappedDiffuse;
        vPixel.xyz += vMatEmissive.xyz;
        vPixel.w = vMatDiffuse.w;
    }

    // Energy-conserving Blinn-Phong specular + Fresnel rim (combined)
    if (NdotL > 0.0f)
    {
        if (fMatSpecularPower > 0.0f)
        {
            float3 h = normalize(viewDir - lightDir);
            float NdotH = saturate(dot(h, input.vNormal));
            float normFactor = (fMatSpecularPower + 8.0f) * 0.039788736f;  // 1/25.13274
            float fSpecularLight = fLightAmount * normFactor * pow(NdotH, fMatSpecularPower);

            float VdotH = saturate(dot(viewDir, h));
            float fFresnel = 0.04f + 0.96f * pow(1.0f - VdotH, 5.0f);

            vPixel.xyz += (vMatSpecular.xyz * vLightSpecular.xyz) * fSpecularLight * fFresnel;
        }

        // Fresnel rim lighting
        float rim = 1.0f - saturate(dot(viewDir, input.vNormal));
        rim = rim * rim * rim * 0.25f;    // pow(rim, 3) * 0.25
        vPixel.xyz += vLightDiffuse.xyz * rim * fLightAmount * NdotL;
    }

    return vPixel;
}


//-----------------------------------------------------------------------------
// Normal mapping from bump texture
//-----------------------------------------------------------------------------

float3 getBumpedNormal(VS_OUTPUT input)
{
    float3 vBump = fBumpDepth * (tBumpMap.Sample(sLinear, input.vUV).xyz - 0.5f);
    return normalize(input.vNormal + (vBump.x * input.vTangent + vBump.y * input.vBinormal));
}

//-----------------------------------------------------------------------------
// Diffuse irradiance from L=2 Spherical Harmonics (Ramamoorthi 2001).
// vSHCoefs[9] are environment SH coefficients projected onto the L=2 basis
// CPU-side (see DisplayDeviceD3D12::computeDiffuseSH).  This polynomial
// form folds the cosine-convolution constants directly into the basis
// evaluation so the result is already a cosine-weighted irradiance for
// surface normal N — multiply by albedo / vMatAmbient to get the
// directional ambient diffuse term.
//
// Replaces the legacy hemisphere ambient (lerp on world-Y normal) with a
// proper directional fill: nebula colours influence shadow sides per
// direction, sun-fill tints the side facing the sun, etc.
//-----------------------------------------------------------------------------
float3 evalDiffuseSH(float3 N)
{
    const float c1 = 0.429043f;
    const float c2 = 0.511664f;
    const float c3 = 0.743125f;
    const float c4 = 0.886227f;
    const float c5 = 0.247708f;

    float3 r =  c1 * vSHCoefs[8].xyz * (N.x * N.x - N.y * N.y)
             +  c3 * vSHCoefs[6].xyz * (N.z * N.z)
             +  c4 * vSHCoefs[0].xyz
             -  c5 * vSHCoefs[6].xyz
             +  2.0f * c1 * (vSHCoefs[4].xyz * N.x * N.y
                           + vSHCoefs[7].xyz * N.x * N.z
                           + vSHCoefs[5].xyz * N.y * N.z)
             +  2.0f * c2 * (vSHCoefs[3].xyz * N.x
                           + vSHCoefs[1].xyz * N.y
                           + vSHCoefs[2].xyz * N.z);

    return max(r, 0.0f);    // SH can ring negative; clamp before output
}

//-----------------------------------------------------------------------------
// Pixel Shader
//-----------------------------------------------------------------------------

float4 ps_main(VS_OUTPUT input) : SV_TARGET
{
    input.vNormal = normalize(input.vNormal);

    if (bEnableBumpMap)
        input.vNormal = getBumpedNormal(input);

    float fLightAmount = 1.0f;
    if (bEnableShadowMap)
        fLightAmount = calculateLightAmount(input);

    float4 vPixel = applyDiffuseSpecular(fLightAmount, input);

    // Diffuse IBL ambient (Chunk 4) — replaces the legacy hemisphere term
    // (which lerped UNIVERSE_AMBIENT on world-Y normal).  evalDiffuseSH gives
    // a cosine-weighted irradiance from the procedural environment SH that
    // varies per-direction, so shadow-side hulls pick up nebula tint and
    // surfaces facing the sun get a soft warm fill on top of direct lighting.
    if (bEnableAmbient)
    {
        float3 irradiance = evalDiffuseSH(input.vNormal);

        if (bEnableDiffuse)
        {
            float4 vTexel = tDiffuse.Sample(sLinear, input.vUV);
            vPixel.xyz += vTexel.xyz * vMatAmbient.xyz * irradiance;
        }
        else
        {
            vPixel.xyz += vMatAmbient.xyz * irradiance;
        }
    }

    // Lightmap — additive
    if (bEnableLightMap)
        vPixel.xyz += tLightMap.Sample(sLinear, input.vUV).xyz;

    // Ordered dither to break up DXT-compressed source banding (atmosphere
    // halos, glow sprites, soft alpha gradients).  Same fix that was applied
    // to PassThrough.hlsl/PassThroughL.hlsl for the sun sprite — bring all
    // lit-material sprite output up to the same standard.  See
    // orderedDither4x4 in Common.hlsli.
    float d = orderedDither4x4( input.vPosition.xy );
    vPixel.rgba += d;

    return saturate(vPixel);
}
