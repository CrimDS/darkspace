//-----------------------------------------------------------------------------
// File: Common.hlsli
// Desc: Shared structures and constant buffer declarations for DX12 shaders.
//       Replaces the per-shader globals from the DX9 .fx files.
// (c)2024 Palestar
//-----------------------------------------------------------------------------

#ifndef COMMON_HLSLI
#define COMMON_HLSLI

//-----------------------------------------------------------------------------
// Light types - must match D3DLIGHTTYPE enum
//-----------------------------------------------------------------------------
#define LIGHT_POINT         1
#define LIGHT_SPOT          2
#define LIGHT_DIRECTIONAL   3

//-----------------------------------------------------------------------------
// Constant Buffers
//-----------------------------------------------------------------------------

cbuffer CBPerFrame : register(b0)
{
    float4x4    mView;
    float4x4    mProj;
    float4x4    mProjOrtho;     // ortho matrix for screen-space (TL) vertices
    float3      vCameraPos;
    float       fTime;          // elapsed seconds since engine start
    float4      vGlobalAmbient;
    float2      szShadowMap;
    float       fShadowDistance;
    float       fShadowDepthRange;  // far - near of shadow projection (world units)
    float4      vShadowFocus;       // xyz = world-space shadow focus position

    // Chunk 4 — diffuse IBL via L=2 Spherical Harmonics (9 coefficients).
    // [0]=L00, [1]=L1-1, [2]=L10, [3]=L11, [4]=L2-2, [5]=L2-1, [6]=L20,
    // [7]=L21, [8]=L22.  CPU integrates a procedural environment (sky
    // colour + sun fill) into these once per frame; shader evaluates
    // diffuse irradiance via Ramamoorthi 2001's polynomial form below.
    float4      vSHCoefs[9];

    // Chunk 4.5 — celestial occluders for sun shadow-casting.  xyz =
    // world position, w = radius.  nNumOccluders ∈ [0,32].  See
    // raySphereOcclude() helper in Default.hlsl.
    float4      vOccluders[32];
    int         nNumOccluders;
    // PCF tap count for sampleShadowCascade in Default.hlsl, set per-frame
    // from DisplayDevice::sm_nShaderDetail (LOW=4, MEDIUM=8, HIGH=16,
    // EXTREME=32).  Bounded by SHADOW_PCF_TAPS_MAX in the loop so the
    // compiler still knows the static cap.
    int         nShadowPCFTaps;
    int2        pad_occ;

    // Chunk 5 — primary directional sun.  vSunDir.xyz is the direction the
    // LIGHT POINTS (away from the sun); direction TOWARD the sun is
    // -vSunDir.xyz.  vSunDir.w = 1 when a directional light is bound this
    // frame, 0 otherwise.  vSunColor.xyz = linear sun RGB.  Filled CPU-side
    // from the same m_Lights scan that drives the SH bake.
    float4      vSunDir;
    float4      vSunColor;

    // Chunk 5.5 — visible sun's world position (NOT the directional light's
    // hint vector — see vSunDir).  .w = 1 when a sun was submitted this
    // frame.  Use for geometry-correct sun direction:
    //     toSun = normalize(vSunWorldPos.xyz - worldPos)
    float4      vSunWorldPos;
};

cbuffer CBPerObject : register(b1)
{
    float4x4    mWorld;
};

cbuffer CBPerMaterial : register(b2)
{
    float4      vMatDiffuse;
    float4      vMatSpecular;
    float4      vMatAmbient;
    float4      vMatEmissive;
    float       fMatSpecularPower;
    int         bEnableDiffuse;
    int         bEnableLightMap;
    int         bEnableBumpMap;
    float       fBumpDepth;
    int         bEnableShadowMap;
    int         bEnableAmbient;
    float       pad2;

    // PBR (metal-rough).  fMatRoughness/Metallic/AO are top-level material
    // scalars; the ORM map (t3) multiplies them per-texel when bound.
    // bEnablePBR is a CPU-side gate set when the bound shader is PBR.hlsl —
    // Default.hlsl ignores these fields entirely.
    float       fMatRoughness;
    float       fMatMetallic;
    float       fMatAO;
    int         bEnablePBR;

    int         bEnableORMMap;          // t3 — packed AO/Roughness/Metallic
    int         bEnableNormalMap;       // t4 — tangent-space PBR normal
    int         bEnableSpecIBL;         // device-owned t5 (BRDF LUT) + t6 (env cube)
    int         bFlipNormalY;           // 1 = DirectX convention (-Y), 0 = OpenGL (+Y, Substance default)
};

cbuffer CBPerLight : register(b3)
{
    int         nLightType;
    float3      lightPad;
    float4      vLightDiffuse;
    float4      vLightSpecular;
    float4      vLightAmbient;
    float4      vLightPosition;
    float4      vLightDirection;
    float4      vAttenuation;
    float4      vSpot;
    float4x4    mCascadeViewProj[4];    // combined view*proj per shadow cascade
    float4      vCascadeSplits;         // cascade split distances (world units)
};

//-----------------------------------------------------------------------------
// Textures and Samplers
//-----------------------------------------------------------------------------

Texture2D           tDiffuse    : register(t0);
Texture2D           tLightMap   : register(t1);
Texture2D           tBumpMap    : register(t2);
Texture2D           tORMMap     : register(t3);     // PBR: R=AO, G=Roughness, B=Metallic
Texture2D           tNormalMap  : register(t4);     // PBR: tangent-space normal
Texture2D           tBRDFLUT    : register(t5);     // PBR: split-sum BRDF LUT (device-owned)
TextureCube         tEnvCube    : register(t6);     // PBR: prefiltered env cube (device-owned)
Texture2D<float>    tShadowMap  : register(t7);

SamplerState                sLinear     : register(s0);
SamplerState                sPoint      : register(s1);
SamplerComparisonState      sShadowCmp  : register(s2);

//-----------------------------------------------------------------------------
// Ordered-dither helper.  Adds screen-space-correlated noise to a pixel value
// so visible banding on translucent gradients (concentric rings) is broken up
// into a stable spatial pattern.  4x4 Bayer matrix — deterministic (no
// temporal flicker) and free.  Sized to mask ~4-bit alpha quantisation
// (DXT3-compressed sprite alpha shows 16 levels), which is the dominant
// banding source on translucent SECONDARY-pass sprites.  At ~±2/255 amplitude
// the noise is statistically perfect (averages to 0) and below grain
// threshold on typical displays.  Apply via:
//   vPixel.rgba += orderedDither4x4( input.vPosition.xy );
//-----------------------------------------------------------------------------
float orderedDither4x4( float2 screenPos )
{
    static const float kBayer4x4[16] = {
         0.0,  8.0,  2.0, 10.0,
        12.0,  4.0, 14.0,  6.0,
         3.0, 11.0,  1.0,  9.0,
        15.0,  7.0, 13.0,  5.0
    };
    uint2 p = (uint2)screenPos;
    uint  i = (p.x & 3u) + (p.y & 3u) * 4u;
    // Bayer / 16 → [0, 15/16].  Subtract 0.5 to centre, multiply by ~4/255
    // so the dither magnitude is large enough to span source-texture alpha
    // bands (DXT3 = 1/16 ≈ 16/255 steps) — purely 8-bit framebuffer dither
    // would be invisible against that.  ~±2/255 amplitude is the practical
    // upper bound before the pattern becomes noticeable.
    return ( kBayer4x4[i] / 16.0 - 0.5 ) * (4.0 / 255.0);
}

//-----------------------------------------------------------------------------
// Vertex Shader Input / Output structures
//-----------------------------------------------------------------------------

// Standard vertex (position + normal + UV)
struct VS_INPUT
{
    float4 vPosition    : POSITION;
    float3 vNormal      : NORMAL;
    float2 vUV          : TEXCOORD0;
};

struct VS_OUTPUT
{
    float4 vPosition    : SV_POSITION;
    float2 vUV          : TEXCOORD0;
    float3 vNormal      : TEXCOORD1;
    float3 vTangent     : TEXCOORD2;
    float3 vBinormal    : TEXCOORD3;
    float4 vWorldPos    : TEXCOORD4;
    float4 vLightPos    : TEXCOORD5;
};

// Lit vertex (position + normal + diffuse color + UV)
struct VSL_INPUT
{
    float4 vPosition    : POSITION;
    float3 vNormal      : NORMAL;
    float4 vDiffuse     : COLOR0;
    float2 vUV          : TEXCOORD0;
};

struct VSL_OUTPUT
{
    float4 vPosition    : SV_POSITION;
    float4 vDiffuse     : COLOR0;
    float2 vUV          : TEXCOORD0;
};

// Transformed-lit vertex (pre-transformed position + diffuse color + UV)
struct VSTL_INPUT
{
    float4 vPosition    : POSITION;
    float4 vDiffuse     : COLOR0;
    float2 vUV          : TEXCOORD0;
};

struct VSTL_OUTPUT
{
    float4 vPosition    : SV_POSITION;
    float4 vDiffuse     : COLOR0;
    float2 vUV          : TEXCOORD0;
};

#endif // COMMON_HLSLI
