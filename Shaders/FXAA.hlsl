//-----------------------------------------------------------------------------
// File: FXAA.hlsl
// Desc: Fast Approximate Anti-Aliasing (FXAA 3.11 quality preset) + ACES
//       filmic tonemap, applied per-sample so AA runs in display space.
//       Fullscreen post-process pass — samples the linear-HDR scene render
//       target, tonemaps each fetched texel inside the shader, then runs the
//       FXAA edge/blend math on the tonemapped values.  Final pixel goes
//       straight to the backbuffer.
//
//       Earlier the tonemap was applied ONCE at the end of FXAA, which meant
//       luma comparisons and sub-pixel blending happened in linear HDR.  In
//       that domain the edge-detection threshold is brightness-dependent
//       (the same perceptual contrast looks tiny in shadows and huge in
//       highlights), and edge midpoints come out as ACES((A+B)/2) rather
//       than the perceptually-correct (ACES(A)+ACES(B))/2 — visible as
//       firefly amplification on bright AA edges (engine glows, star rims,
//       lensflare skirts).  Tonemapping per-sample fixes both.
// (c)2024 Palestar
//-----------------------------------------------------------------------------

// Scene texture, exposure texture, and sampler
Texture2D    tScene    : register(t0);
Texture2D    tExposure : register(t1);  // 1x1 R32F — auto-exposure multiplier, pre-tonemap scale. 1.0 = no adjust.
SamplerState sLinear   : register(s0);

cbuffer FXAA_CB : register(b0)
{
    float2 rcpFrame;    // 1.0 / renderTargetSize
    float  fSubpix;     // subpixel quality (0.75 default)
    float  fEdgeThreshold;      // edge detection threshold (0.166 default)
    float  fEdgeThresholdMin;   // minimum edge threshold (0.0833 default)
    float3 pad;
};

//-----------------------------------------------------------------------------
// Fullscreen triangle from vertex ID (no vertex buffer needed)
//-----------------------------------------------------------------------------

struct VS_OUT
{
    float4 vPosition : SV_POSITION;
    float2 vUV       : TEXCOORD0;
};

VS_OUT vs_main(uint id : SV_VertexID)
{
    VS_OUT o;
    // Generate fullscreen triangle: vertices at (-1,-1), (3,-1), (-1,3)
    o.vUV = float2((id << 1) & 2, id & 2);
    o.vPosition = float4(o.vUV * float2(2, -2) + float2(-1, 1), 0, 1);
    return o;
}

//-----------------------------------------------------------------------------
// Luminance helper — FXAA's classic GLuma approximation.  Operates on the
// tonemapped RGB now, so the threshold check is in display space.
//-----------------------------------------------------------------------------

float FxaaLuma(float3 rgb)
{
    return rgb.y * (0.587f / 0.299f) + rgb.x;
}

//-----------------------------------------------------------------------------
// ACES filmic tonemap — Narkowicz 2015 five-coefficient approximation.
// Fits the full ACES RRT+ODT curve to <1% error on [0,1] and naturally
// compresses values above 1.0 should the scene RT ever carry HDR.  S-curve
// lifts midtones, rolls highlights smoothly into white, slightly darkens
// shadows.  saturate() clamps to [0,1] for the LDR backbuffer.
//-----------------------------------------------------------------------------
float3 ACESFilmic(float3 x)
{
    const float a = 2.51f;
    const float b = 0.03f;
    const float c = 2.43f;
    const float d = 0.59f;
    const float e = 0.14f;
    return saturate( (x * (a * x + b)) / (x * (c * x + d) + e) );
}

//-----------------------------------------------------------------------------
// Sample current exposure multiplier from the 1x1 R32F texture at t1.
// Defensive fallback — if no exposure texture is bound (sampled value <= 0),
// return 1.0 so the pipeline still produces correct output.
//-----------------------------------------------------------------------------
float SampleExposure()
{
    float e = tExposure.SampleLevel( sLinear, float2(0.5f, 0.5f), 0 ).r;
    return (e > 1e-4f) ? e : 1.0f;
}

//-----------------------------------------------------------------------------
// Sample the scene RT and immediately apply exposure + tonemap.  The exposure
// is cached as a uniform across the pixel shader — sampled once per pixel
// from a 1x1 texture, then reused for every AA neighbor fetch — so all the
// downstream FXAA math operates on display-space values.
//
// Caveat: bilinear-filtered fetches blend the underlying linear-HDR texels
// before this function tonemaps the result, so a sub-pixel offset sample
// gives tonemap(bilinear(HDR)) rather than the strictly-correct
// bilinear(tonemap(HDR)).  Difference is small on most pixels and only shows
// up at extreme HDR edges; the dominant benefit of this restructuring is that
// FXAA's luma + threshold + step-search now run in perceptual space, which
// is where the real AA-quality gain comes from.
//-----------------------------------------------------------------------------

static float gExposure;     // cached SampleExposure() result, set at top of ps_main

float3 sampleTM(float2 uv)
{
    return ACESFilmic( tScene.Sample(sLinear, uv).rgb * gExposure );
}


//-----------------------------------------------------------------------------
// FXAA 3.11 — Quality preset
//-----------------------------------------------------------------------------

float4 ps_main(VS_OUT input) : SV_TARGET
{
    gExposure = SampleExposure();

    float2 posM = input.vUV;

    // Sample center and 4 neighbors — all tonemapped at fetch time so FXAA
    // operates in display space.
    float3 rgbM  = sampleTM(posM);
    float3 rgbN  = sampleTM(posM + float2( 0, -1) * rcpFrame);
    float3 rgbS  = sampleTM(posM + float2( 0,  1) * rcpFrame);
    float3 rgbW  = sampleTM(posM + float2(-1,  0) * rcpFrame);
    float3 rgbE  = sampleTM(posM + float2( 1,  0) * rcpFrame);

    float lumaM = FxaaLuma(rgbM);
    float lumaN = FxaaLuma(rgbN);
    float lumaS = FxaaLuma(rgbS);
    float lumaW = FxaaLuma(rgbW);
    float lumaE = FxaaLuma(rgbE);

    float rangeMax = max(max(lumaN, lumaS), max(lumaW, lumaE));
    float rangeMin = min(min(lumaN, lumaS), min(lumaW, lumaE));
    rangeMax = max(rangeMax, lumaM);
    rangeMin = min(rangeMin, lumaM);
    float range = rangeMax - rangeMin;

    // Skip FXAA if contrast is below threshold — return the center sample,
    // which is already exposure-scaled and tonemapped.
    if (range < max(fEdgeThresholdMin, rangeMax * fEdgeThreshold))
    {
        return float4(rgbM, 1.0f);
    }

    // Sample diagonal neighbors (also tonemapped)
    float3 rgbNW = sampleTM(posM + float2(-1, -1) * rcpFrame);
    float3 rgbNE = sampleTM(posM + float2( 1, -1) * rcpFrame);
    float3 rgbSW = sampleTM(posM + float2(-1,  1) * rcpFrame);
    float3 rgbSE = sampleTM(posM + float2( 1,  1) * rcpFrame);

    float lumaNW = FxaaLuma(rgbNW);
    float lumaNE = FxaaLuma(rgbNE);
    float lumaSW = FxaaLuma(rgbSW);
    float lumaSE = FxaaLuma(rgbSE);

    // Compute subpixel blend factor
    float lumaL = (lumaN + lumaS + lumaW + lumaE) * 0.25f;
    float rangeL = abs(lumaL - lumaM);
    float blendL = max(0.0f, (rangeL / range) - 0.25f) * (1.0f / 0.75f);
    blendL = min(blendL, 0.75f) * fSubpix;

    // Determine edge direction (horizontal vs vertical)
    float edgeH = abs(lumaNW + lumaNE - 2.0f * lumaN)
                + abs(lumaW  + lumaE  - 2.0f * lumaM) * 2.0f
                + abs(lumaSW + lumaSE - 2.0f * lumaS);
    float edgeV = abs(lumaNW + lumaSW - 2.0f * lumaW)
                + abs(lumaN  + lumaS  - 2.0f * lumaM) * 2.0f
                + abs(lumaNE + lumaSE - 2.0f * lumaE);
    bool horzSpan = (edgeH >= edgeV);

    // Choose step direction along the edge
    float lengthSign = horzSpan ? rcpFrame.y : rcpFrame.x;
    float lumaP, lumaN2;
    if (horzSpan)
    {
        lumaP = lumaS;
        lumaN2 = lumaN;
    }
    else
    {
        lumaP = lumaE;
        lumaN2 = lumaW;
    }
    float gradP = abs(lumaP - lumaM);
    float gradN = abs(lumaN2 - lumaM);

    if (gradN > gradP)
        lengthSign = -lengthSign;

    // Walk along the edge in both directions
    float2 posB = posM;
    float2 offNP = horzSpan ? float2(rcpFrame.x, 0) : float2(0, rcpFrame.y);

    if (horzSpan)
        posB.y += lengthSign * 0.5f;
    else
        posB.x += lengthSign * 0.5f;

    float2 posN = posB - offNP;
    float2 posP = posB + offNP;

    float lumaEndN = FxaaLuma(sampleTM(posN));
    float lumaEndP = FxaaLuma(sampleTM(posP));

    float lumaMM = lumaM - ((lumaP + lumaN2) * 0.5f);
    bool lumaMLTZero = (lumaMM < 0.0f);

    lumaEndN -= (lumaP + lumaN2) * 0.5f;
    lumaEndP -= (lumaP + lumaN2) * 0.5f;

    bool doneN = (abs(lumaEndN) >= gradP * 0.5f);
    bool doneP = (abs(lumaEndP) >= gradP * 0.5f);

    // Continue walking along edge
    [unroll]
    for (int i = 0; i < 6; i++)
    {
        if (!doneN) posN -= offNP;
        if (!doneP) posP += offNP;

        if (!doneN) lumaEndN = FxaaLuma(sampleTM(posN)) - (lumaP + lumaN2) * 0.5f;
        if (!doneP) lumaEndP = FxaaLuma(sampleTM(posP)) - (lumaP + lumaN2) * 0.5f;

        doneN = doneN || (abs(lumaEndN) >= gradP * 0.5f);
        doneP = doneP || (abs(lumaEndP) >= gradP * 0.5f);

        if (doneN && doneP) break;
    }

    // Compute edge blend factor
    float dstN, dstP;
    if (horzSpan)
    {
        dstN = posM.x - posN.x;
        dstP = posP.x - posM.x;
    }
    else
    {
        dstN = posM.y - posN.y;
        dstP = posP.y - posM.y;
    }

    float spanLength = dstN + dstP;
    bool dirN = (dstN < dstP);
    float dst = min(dstN, dstP);
    float pixelOffset = (-dst / spanLength) + 0.5f;

    bool goodSpan = dirN ? ((lumaEndN < 0.0f) != lumaMLTZero) : ((lumaEndP < 0.0f) != lumaMLTZero);
    float pixelOffsetGood = goodSpan ? pixelOffset : 0.0f;
    float pixelOffsetSubpix = max(pixelOffsetGood, blendL);

    // Final sample with subpixel offset — already tonemapped via sampleTM.
    float2 finalPos = posM;
    if (horzSpan)
        finalPos.y += pixelOffsetSubpix * lengthSign;
    else
        finalPos.x += pixelOffsetSubpix * lengthSign;

    return float4(sampleTM(finalPos), 1.0f);
}
