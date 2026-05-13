//-----------------------------------------------------------------------------
// File: Exposure.hlsl
// Desc: Auto-exposure adaptation — samples the scene RT at 64 stratified
//       UVs, computes geometric-mean luminance (mean of log2(luma)),
//       reads the previous frame's exposure value, and blends toward the
//       new target using an EMA (key/lerp) controlled by the adapt rate.
//
//       Output is a single R32F texel representing the exposure multiplier
//       that will be applied by the FXAA pass before ACES tonemap.  The
//       target exposure is the inverse of the geometric-mean luminance
//       divided by a grey-point key (Reinhard et al. 2002, 0.18 = middle
//       grey) — clamped to [minExposure, maxExposure] so a fully-black or
//       fully-white scene can't drive the value to infinity.
//
//       The stratified UV pattern is a 8×8 jittered grid; the jitter uses
//       interleaved-gradient noise driven by fTime so successive frames
//       average out the sampling noise.  64 taps @ 1×1 output = 64 texture
//       reads per frame, microsecond-level cost.
// (c)2024 Palestar
//-----------------------------------------------------------------------------

//-----------------------------------------------------------------------------
// Constant buffer
//-----------------------------------------------------------------------------

cbuffer CBExposure : register(b0)
{
    float   fAdaptRate;         // EMA blend coefficient per call (0..1; higher = faster adapt)
    float   fKey;               // target grey-point luminance (Reinhard key, ~0.18)
    float   fMinExposure;       // clamp floor (e.g. 0.05)
    float   fMaxExposure;       // clamp ceiling (e.g. 8.0)

    float   fTime;              // elapsed seconds, drives the per-frame sampling jitter
    float3  pad;
};

//-----------------------------------------------------------------------------
// Textures and samplers
//-----------------------------------------------------------------------------

Texture2D       tScene      : register(t0);    // HDR scene RT
Texture2D       tPrevExp    : register(t1);    // previous-frame exposure (1x1 R32F)
SamplerState    sLinear     : register(s0);

//-----------------------------------------------------------------------------
// Full-screen triangle VS (only rasterises a single pixel for the 1x1 target,
// but we keep the same shape for ABI symmetry with the other effects)
//-----------------------------------------------------------------------------

struct VS_PP_OUTPUT
{
    float4 vPosition    : SV_POSITION;
    float2 vUV          : TEXCOORD0;
};

VS_PP_OUTPUT vs_main(uint vertexID : SV_VertexID)
{
    VS_PP_OUTPUT output;
    output.vUV = float2((vertexID << 1) & 2, vertexID & 2);
    output.vPosition = float4(output.vUV * float2(2.0f, -2.0f) + float2(-1.0f, 1.0f), 0.0f, 1.0f);
    return output;
}

//-----------------------------------------------------------------------------
// Interleaved gradient noise (Jiménez 2014).
//-----------------------------------------------------------------------------
float ign( float2 p )
{
    return frac( 52.9829189f * frac( dot( p, float2(0.06711056f, 0.00583715f) ) ) );
}

//-----------------------------------------------------------------------------
// PS_AdaptExposure
//-----------------------------------------------------------------------------

#define EXPOSURE_TAPS_X 8
#define EXPOSURE_TAPS_Y 8
#define EXPOSURE_TAPS  (EXPOSURE_TAPS_X * EXPOSURE_TAPS_Y)

float4 PS_AdaptExposure(VS_PP_OUTPUT input) : SV_TARGET
{
    // Time-varied per-tap jitter so each frame hits a slightly different
    // sample set — the EMA smoothing below then averages these out.
    float jitterSeed = frac( fTime * 10.0f );
    float logLumSum = 0.0f;

    [unroll]
    for ( int y = 0; y < EXPOSURE_TAPS_Y; ++y )
    {
        [unroll]
        for ( int x = 0; x < EXPOSURE_TAPS_X; ++x )
        {
            float2 cell = float2( (float)x, (float)y ) / float2( (float)EXPOSURE_TAPS_X, (float)EXPOSURE_TAPS_Y );
            float  jx = ign( float2( (float)x + jitterSeed * 131.7f, (float)y + 19.3f ) );
            float  jy = ign( float2( (float)x + 7.1f, (float)y + jitterSeed * 233.1f ) );
            float2 uv = cell + float2( jx, jy ) / float2( (float)EXPOSURE_TAPS_X, (float)EXPOSURE_TAPS_Y );

            float3 c = tScene.SampleLevel( sLinear, uv, 0 ).rgb;
            // NaN-safe floor: !(x > 1e-4f) catches both NaN and tiny/negative
            // values.  A NaN in the scene RT (corrupt material, divide-by-zero
            // somewhere upstream) would otherwise poison the geometric mean →
            // exposure RT → screen, with no path to recover until process exit.
            float lum = dot( c, float3(0.2126f, 0.7152f, 0.0722f) );
            if ( !(lum > 1e-4f) ) lum = 1e-4f;
            logLumSum += log2( lum );
        }
    }

    float meanLogLum = logLumSum / (float)EXPOSURE_TAPS;
    float meanLum    = exp2( meanLogLum );                  // geometric mean, in linear

    // Target exposure: scale scene so geometric-mean lands at fKey.
    float target = clamp( fKey / max( meanLum, 1e-4f ), fMinExposure, fMaxExposure );

    float prev = tPrevExp.SampleLevel( sLinear, float2(0.5f, 0.5f), 0 ).r;
    // NaN-safe init: `NaN < anything` is false in IEEE-754, so the prior
    // `prev < 1e-4f` form silently let NaN propagate into the EMA forever.
    // Repro: alt-tab away from a windowed game; on some D3D12 swap-chain
    // transitions the exposure RT briefly contains garbage that includes
    // NaN bit patterns, the lerp below then writes NaN back, and every
    // subsequent frame reads NaN → screen blows pure white permanently.
    // `!(prev > 1e-4f)` catches NaN, zero, negative, and too-small.
    if ( !(prev > 1e-4f) ) prev = 1.0f;

    // EMA blend — fAdaptRate is per-call, not per-second.  The effect
    // caller computes it from dt × rate so scene changes adapt in a
    // consistent wall-clock time regardless of framerate.
    float curr = lerp( prev, target, saturate( fAdaptRate ) );

    return float4( curr, curr, curr, 1.0f );
}

//-----------------------------------------------------------------------------
// Default ps_main (satisfies loader)
//-----------------------------------------------------------------------------

float4 ps_main(VS_PP_OUTPUT input) : SV_TARGET
{
    return tScene.Sample(sLinear, input.vUV);
}
