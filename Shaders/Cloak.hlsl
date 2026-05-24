//-----------------------------------------------------------------------------
// File: Cloak.hlsl
// Desc: Material-only K'Luth cloak shader.
//
// The cloak does not sample scene color. Instead the hull fades into a dark,
// living false-space impostor with a thin biological silhouette. The only phase
// input is existing material alpha: phase = 1 - vMatDiffuse.a.
//-----------------------------------------------------------------------------

#define CLOAK_OVERRIDE_PS
#include "Default.hlsl"

static const float3 CLOAK_SPACE_DARK      = float3(0.0025f, 0.0045f, 0.0065f);
static const float3 CLOAK_SPACE_TINT      = float3(0.0180f, 0.0320f, 0.0260f);
static const float3 CLOAK_EDGE_TINT       = float3(0.42f, 0.060f, 0.035f);
static const float3 CLOAK_FLASH_TINT      = float3(0.72f, 0.16f, 0.090f);

static const float  CLOAK_PHASE_FULL      = 0.72f;
static const float  CLOAK_RIM_THIN_POWER  = 26.0f;
static const float  CLOAK_BODY_ALPHA      = 0.095f;
static const float  CLOAK_EDGE_ALPHA      = 0.30f;

float hash12(float2 p)
{
    float3 p3 = frac(float3(p.xyx) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return frac((p3.x + p3.y) * p3.z);
}

float valueNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    float2 u = f * f * (3.0f - 2.0f * f);

    float a = hash12(i + float2(0.0f, 0.0f));
    float b = hash12(i + float2(1.0f, 0.0f));
    float c = hash12(i + float2(0.0f, 1.0f));
    float d = hash12(i + float2(1.0f, 1.0f));

    return lerp(lerp(a, b, u.x), lerp(c, d, u.x), u.y);
}

float falseStarField(float2 screenPos, float2 uv, float phase)
{
    float2 cell = floor(screenPos * 0.32f + uv * 17.0f);
    float star = hash12(cell);
    star = smoothstep(0.985f, 1.0f, star);

    float twinkle = 0.65f + 0.35f * sin(fTime * 2.1f + hash12(cell + 19.7f) * 6.28318f);
    return star * twinkle * phase;
}

float4 ps_main(VS_OUTPUT input) : SV_TARGET
{
    input.vNormal = normalize(input.vNormal);

    if (bEnableBumpMap)
        input.vNormal = getBumpedNormal(input);

    float fLightAmount = 1.0f;
    if (bEnableShadowMap)
        fLightAmount = calculateLightAmount(input.vWorldPos.xyz, input.vPosition.xy);

    float4 litPixel = applyDiffuseSpecular(fLightAmount, input);

    if (bEnableAmbient)
    {
        float3 irradiance = evalDiffuseSH(input.vNormal);
        if (bEnableDiffuse)
        {
            float4 texel = tDiffuse.Sample(sLinear, input.vUV);
            litPixel.xyz += texel.xyz * vMatAmbient.xyz * irradiance;
        }
        else
        {
            litPixel.xyz += vMatAmbient.xyz * irradiance;
        }
    }

    if (bEnableLightMap)
        litPixel.xyz += tLightMap.Sample(sLinear, input.vUV).xyz;

    float rawPhase = saturate(1.0f - vMatDiffuse.a);
    if (rawPhase <= 0.001f)
    {
        litPixel.rgba += orderedDither4x4(input.vPosition.xy);
        return saturate(litPixel);
    }

    // Local-player ships are alpha-floored by runtime visibility, so remap
    // phase to reach a full cloak look before raw alpha reaches zero.
    float cloakPhase = smoothstep(0.02f, CLOAK_PHASE_FULL, rawPhase);

    float3 viewDir = normalize(vCameraPos - input.vWorldPos.xyz);
    float ndotv = saturate(dot(input.vNormal, viewDir));
    float rimBase = 1.0f - ndotv;
    float rimThin = pow(rimBase, CLOAK_RIM_THIN_POWER);
    float silhouette = smoothstep(0.82f, 0.955f, rimBase);

    float2 uvFlowA = input.vUV * 23.0f + float2(fTime * 0.045f, -fTime * 0.031f);
    float2 uvFlowB = input.vUV * 61.0f + float2(-fTime * 0.077f, fTime * 0.052f);
    float organicA = valueNoise(uvFlowA);
    float organicB = valueNoise(uvFlowB);
    float organic = saturate(organicA * 0.62f + organicB * 0.38f);

    float edgeBreak = lerp(0.86f, 1.10f, organic);
    float edgeMask = saturate((rimThin * 2.6f + silhouette * 0.54f) * edgeBreak);
    float bodyMask = saturate(1.0f - edgeMask);

    float4 diffuseTexel = bEnableDiffuse
        ? tDiffuse.Sample(sLinear, input.vUV)
        : float4(1.0f, 1.0f, 1.0f, 1.0f);

    float hullMemory = dot(diffuseTexel.rgb, float3(0.299f, 0.587f, 0.114f));
    float2 screenP = input.vPosition.xy;
    float screenNoise = valueNoise(screenP * 0.018f + fTime * float2(0.018f, -0.011f));
    float cellular = valueNoise(input.vUV * 97.0f + fTime * float2(-0.035f, 0.029f));
    float star = falseStarField(screenP, input.vUV, cloakPhase);

    float falseSpaceStrength = bodyMask * cloakPhase;
    float3 falseSpace = CLOAK_SPACE_DARK;
    falseSpace += CLOAK_SPACE_TINT * (0.16f + organic * 0.20f + screenNoise * 0.10f);
    falseSpace += diffuseTexel.rgb * (0.020f + hullMemory * 0.018f) * cellular;
    falseSpace += star.xxx * float3(0.62f, 0.74f, 0.68f);

    // A small phase-local flash sells "blink back" without requiring runtime
    // transition direction. It appears while crossing the visible/cloaked edge.
    float flashBand = 1.0f - saturate(abs(rawPhase - 0.16f) / 0.075f);
    flashBand = flashBand * flashBand * (3.0f - 2.0f * flashBand);

    float shimmer = 0.62f + 0.38f * sin(fTime * 7.0f + organic * 9.0f + input.vUV.x * 13.0f);
    float edgePulse = lerp(0.55f, 0.95f, shimmer);
    float3 edgeGlow = CLOAK_EDGE_TINT * edgeMask * cloakPhase * edgePulse;
    edgeGlow += CLOAK_FLASH_TINT * edgeMask * flashBand * 0.28f;

    float3 cloakColor = falseSpace * falseSpaceStrength + edgeGlow;
    float3 finalColor = lerp(litPixel.rgb, cloakColor, cloakPhase);

    float bodyAlpha = CLOAK_BODY_ALPHA * falseSpaceStrength;
    float edgeAlpha = CLOAK_EDGE_ALPHA * edgeMask * cloakPhase;
    float flashAlpha = 0.18f * edgeMask * flashBand;
    float cloakAlpha = max(bodyAlpha, max(edgeAlpha, flashAlpha));
    float finalAlpha = lerp(litPixel.a, cloakAlpha, cloakPhase);

    float dither = orderedDither4x4(input.vPosition.xy);
    finalColor += dither.xxx * (0.5f + edgeMask) * cloakPhase;
    finalAlpha += dither * 0.15f * cloakPhase;

    return float4(max(finalColor, 0.0f), saturate(finalAlpha));
}
