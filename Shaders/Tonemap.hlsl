//-----------------------------------------------------------------------------
// File: Tonemap.hlsl
// Desc: Minimal post-process pass — sample the linear-HDR scene RT, apply
//       auto-exposure, run ACES filmic tonemap, write the LDR result to the
//       backbuffer.  No anti-aliasing.  Used when the AA mode is AA_NONE
//       (FSAA=FSAA_NONE in the launcher/config).
//
//       Root signature + CB layout match FXAA's exactly so the same root
//       sig + descriptor heap setup in applyTonemap() / applyFXAA() is
//       interchangeable; only the bound PSO and PS bytecode differ.
// (c)2026 Palestar
//-----------------------------------------------------------------------------

Texture2D    tScene    : register(t0);
Texture2D    tExposure : register(t1);  // 1x1 R32F — auto-exposure multiplier.  1.0 = no adjust.
SamplerState sLinear   : register(s0);

cbuffer Tonemap_CB : register(b0)
{
    // Same layout as FXAA's CB so the device-side root sig + CB upload can
    // be reused unchanged.  Only rcpFrame is read; the FXAA-specific knobs
    // are ignored here.
    float2 rcpFrame;
    float  fSubpix;
    float  fEdgeThreshold;
    float  fEdgeThresholdMin;
    float3 pad;
};

struct VS_OUT
{
    float4 vPosition : SV_POSITION;
    float2 vUV       : TEXCOORD0;
};

VS_OUT vs_main(uint id : SV_VertexID)
{
    VS_OUT o;
    o.vUV = float2((id << 1) & 2, id & 2);
    o.vPosition = float4(o.vUV * float2(2, -2) + float2(-1, 1), 0, 1);
    return o;
}

float3 ACESFilmic(float3 x)
{
    const float a = 2.51f;
    const float b = 0.03f;
    const float c = 2.43f;
    const float d = 0.59f;
    const float e = 0.14f;
    return saturate( (x * (a * x + b)) / (x * (c * x + d) + e) );
}

float SampleExposure()
{
    float e = tExposure.SampleLevel( sLinear, float2(0.5f, 0.5f), 0 ).r;
    return (e > 1e-4f) ? e : 1.0f;
}

float4 ps_main(VS_OUT input) : SV_TARGET
{
    float3 hdr = tScene.Sample(sLinear, input.vUV).rgb * SampleExposure();
    return float4( ACESFilmic(hdr), 1.0f );
}
