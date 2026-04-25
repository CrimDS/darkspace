//-----------------------------------------------------------------------------
// File: PostProcess.hlsl
// Desc: Bloom post-process pipeline for DX12.
//
//       Progressive mip-chain bloom (Karis / Unreal / "Next Generation Post
//       Processing in Call of Duty", Jiménez 2014).  Five entry points:
//
//         PS_BrightPass  — scene → mip[0], soft-knee luminance threshold.
//         PS_Downsample  — mip[i-1] → mip[i], 13-tap filtered 5-box average
//                          with partial-Karis firefly suppression.
//         PS_Upsample    — mip[j+1] → mip[j], 3×3 tent filter, ONE+ONE blend
//                          so each upsample level ADDS into the higher mip.
//         PS_Scale       — mip[0] → scene RT, ONE+ONE blend scaled by slider.
//         ps_main        — pass-through (satisfies the shader loader).
//
//       After the HDR scene RT pivot the bloom mips are R11G11B10_FLOAT;
//       values above 1.0 survive the chain so bloom response is genuinely
//       energy-preserving instead of saturating at white like the previous
//       R8G8B8A8 ping-pong did.  The Karis firefly-damped 5-box downsample
//       is what prevents a single bright sub-pixel highlight from producing
//       a visible ball-of-light after blur.
//
//       Downsample / upsample read their own source dimensions via
//       GetDimensions(); the CB's texelSize field is kept for API symmetry
//       with PS_BrightPass / PS_Scale but is not consulted by the filters.
// (c)2024 Palestar
//-----------------------------------------------------------------------------

//-----------------------------------------------------------------------------
// Post-process constant buffer (b0 in post-process root signature)
//-----------------------------------------------------------------------------

cbuffer CBPostProcess : register(b0)
{
    float2  texelSize;
    float   fScale;
    float   fBrightThreshold;
};

//-----------------------------------------------------------------------------
// Textures and Samplers
//-----------------------------------------------------------------------------

Texture2D       tSource     : register(t0);
SamplerState    sLinear     : register(s0);

//-----------------------------------------------------------------------------
// Full-screen triangle vertex shader (no vertex buffer needed)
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
// Rec.709 luminance — used by brightpass and by the Karis firefly weighting.
//-----------------------------------------------------------------------------
float luma709( float3 c )
{
    return dot( c, float3(0.2126f, 0.7152f, 0.0722f) );
}

//-----------------------------------------------------------------------------
// PS_BrightPass — extract bright pixels for bloom.
//   Soft-knee threshold: smooth ramp from 0 at fBrightThreshold to full
//   above (fBrightThreshold + knee).  With HDR input, values > 1.0 drive
//   strong, well-defined halos (star flares, emissive highlights).
//-----------------------------------------------------------------------------

float4 PS_BrightPass(VS_PP_OUTPUT input) : SV_TARGET
{
    float3 color = tSource.Sample(sLinear, input.vUV).rgb;
    float  lum   = luma709( color );

    float knee = 0.1f;
    float brightness = max( 0.0f, lum - fBrightThreshold );
    brightness = brightness / (brightness + knee);

    return float4( color * brightness * fScale, 1.0f );
}

//-----------------------------------------------------------------------------
// Partial-Karis firefly weighting.  Each 2×2 block's contribution to the
// downsample average is weighted by 1/(1+luma) — so a single rogue bright
// pixel gets a small weight and can't dominate its block.  Equivalent to
// the "anti-flicker" term in Karis SIGGRAPH 2013 ("Tone Mapping" slide
// deck, re-used by Jiménez in the CoD talk).  Applied on every downsample
// level, not just the first — the cost is ~5 dot-products and the quality
// bump on bright moving content (star flares, muzzle flashes against
// nebulae) is worth it.
//-----------------------------------------------------------------------------
float KarisWeight( float3 c )
{
    return 1.0f / (1.0f + luma709( c ));
}

//-----------------------------------------------------------------------------
// PS_Downsample — 13-tap filtered 5-box average.
//
//   Pattern (positions in source-texel units, centred on dest pixel):
//       A . B . C          outer TL = (A+B+D+E)/4 ,  weight 0.125
//       . J . K .          outer TR = (B+C+E+F)/4 ,  weight 0.125
//       D . E . F          outer BL = (D+E+G+H)/4 ,  weight 0.125
//       . L . M .          outer BR = (E+F+H+I)/4 ,  weight 0.125
//       G . H . I          inner    = (J+K+L+M)/4 ,  weight 0.5
//
//   Weights sum to 1.0.  Inner block gets 4× the contribution of any one
//   outer block, giving a tight but anti-aliased downsample.  Partial-
//   Karis re-weighting (above) reshuffles the budget toward darker blocks
//   so fireflies don't fight the filter.
//-----------------------------------------------------------------------------

float4 PS_Downsample(VS_PP_OUTPUT input) : SV_TARGET
{
    float2 srcDim; tSource.GetDimensions( srcDim.x, srcDim.y );
    float2 t = 1.0f / srcDim;

    float3 A = tSource.Sample(sLinear, input.vUV + t * float2(-2,-2)).rgb;
    float3 B = tSource.Sample(sLinear, input.vUV + t * float2( 0,-2)).rgb;
    float3 C = tSource.Sample(sLinear, input.vUV + t * float2( 2,-2)).rgb;
    float3 D = tSource.Sample(sLinear, input.vUV + t * float2(-2, 0)).rgb;
    float3 E = tSource.Sample(sLinear, input.vUV + t * float2( 0, 0)).rgb;
    float3 F = tSource.Sample(sLinear, input.vUV + t * float2( 2, 0)).rgb;
    float3 G = tSource.Sample(sLinear, input.vUV + t * float2(-2, 2)).rgb;
    float3 H = tSource.Sample(sLinear, input.vUV + t * float2( 0, 2)).rgb;
    float3 I = tSource.Sample(sLinear, input.vUV + t * float2( 2, 2)).rgb;
    float3 J = tSource.Sample(sLinear, input.vUV + t * float2(-1,-1)).rgb;
    float3 K = tSource.Sample(sLinear, input.vUV + t * float2( 1,-1)).rgb;
    float3 L = tSource.Sample(sLinear, input.vUV + t * float2(-1, 1)).rgb;
    float3 M = tSource.Sample(sLinear, input.vUV + t * float2( 1, 1)).rgb;

    float3 inner   = (J + K + L + M) * 0.25f;
    float3 outerTL = (A + B + D + E) * 0.25f;
    float3 outerTR = (B + C + E + F) * 0.25f;
    float3 outerBL = (D + E + G + H) * 0.25f;
    float3 outerBR = (E + F + H + I) * 0.25f;

    float wI  = 0.5f   * KarisWeight( inner   );
    float wTL = 0.125f * KarisWeight( outerTL );
    float wTR = 0.125f * KarisWeight( outerTR );
    float wBL = 0.125f * KarisWeight( outerBL );
    float wBR = 0.125f * KarisWeight( outerBR );
    float wSum = max( wI + wTL + wTR + wBL + wBR, 1e-5f );

    float3 bloom = (inner*wI + outerTL*wTL + outerTR*wTR + outerBL*wBL + outerBR*wBR) / wSum;
    return float4( bloom, 1.0f );
}

//-----------------------------------------------------------------------------
// PS_Upsample — 3×3 tent filter (1-2-1 / 2-4-2 / 1-2-1, ÷16).
//
//   Reads the SOURCE mip (smaller) at its own texel scale so the tent is a
//   tight blur of the already-small image.  The upsample PSO has ONE+ONE
//   additive blending enabled, so writing this into the higher-resolution
//   destination produces a progressive accumulation down the chain —
//   each level widens the halo by 2× vs. the level below it.
//-----------------------------------------------------------------------------

float4 PS_Upsample(VS_PP_OUTPUT input) : SV_TARGET
{
    float2 srcDim; tSource.GetDimensions( srcDim.x, srcDim.y );
    float2 t = 1.0f / srcDim;

    float3 s = tSource.Sample(sLinear, input.vUV + t * float2(-1,-1)).rgb * 1.0f
             + tSource.Sample(sLinear, input.vUV + t * float2( 0,-1)).rgb * 2.0f
             + tSource.Sample(sLinear, input.vUV + t * float2( 1,-1)).rgb * 1.0f
             + tSource.Sample(sLinear, input.vUV + t * float2(-1, 0)).rgb * 2.0f
             + tSource.Sample(sLinear, input.vUV + t * float2( 0, 0)).rgb * 4.0f
             + tSource.Sample(sLinear, input.vUV + t * float2( 1, 0)).rgb * 2.0f
             + tSource.Sample(sLinear, input.vUV + t * float2(-1, 1)).rgb * 1.0f
             + tSource.Sample(sLinear, input.vUV + t * float2( 0, 1)).rgb * 2.0f
             + tSource.Sample(sLinear, input.vUV + t * float2( 1, 1)).rgb * 1.0f;
    return float4( s / 16.0f, 1.0f );
}

//-----------------------------------------------------------------------------
// PS_Scale — final composite, mip[0] → scene RT.
//   PSO has ONE+ONE additive blending; fScale is the user-facing bloom
//   intensity slider (Settings "bloomScale", re-read per-frame in the
//   effect).  Writes HDR float into the HDR scene RT — no dither needed
//   (the float format has far more dynamic range than any banding step).
//-----------------------------------------------------------------------------

float4 PS_Scale(VS_PP_OUTPUT input) : SV_TARGET
{
    float3 vBloom = tSource.Sample(sLinear, input.vUV).rgb * fScale;
    return float4( vBloom, 1.0f );
}

//-----------------------------------------------------------------------------
// Default PS entry point (pass-through) — satisfies the shader loader
//-----------------------------------------------------------------------------

float4 ps_main(VS_PP_OUTPUT input) : SV_TARGET
{
    return tSource.Sample(sLinear, input.vUV);
}
