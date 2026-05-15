//-----------------------------------------------------------------------------
// File: PBRCommon.hlsli
// Desc: Shared PBR helpers — Cook-Torrance GGX-Smith microfacet model with
//       Schlick Fresnel, Fdez-Aguera multi-scatter compensation, and
//       Mikkelsen-style screen-space derivative tangent reconstruction
//       (no vertex tangent attribute required, so existing meshes work
//       without reimport).  Consumed by PBR.hlsl and any future PBR-mode
//       shader.
// (c)2026 Palestar
//-----------------------------------------------------------------------------

#ifndef PBR_COMMON_HLSLI
#define PBR_COMMON_HLSLI

#include "Common.hlsli"

static const float PBR_PI = 3.14159265358979f;
static const float PBR_INV_PI = 0.31830988618f;
static const float PBR_MIN_ROUGHNESS = 0.045f;   // floor: total mirrors are numerically unstable

//-----------------------------------------------------------------------------
// GGX/Trowbridge-Reitz normal distribution.  Takes Burley's perceptual α
// (= roughness²) and does the internal α² squaring itself, so callers pass
// the same parameter to D and V and don't have to track which raised power
// each one wants.  Walter et al. 2007 GGX form.
//-----------------------------------------------------------------------------
float distributionGGX( float NdotH, float alpha )
{
    float alpha2 = alpha * alpha;
    float denom = ( NdotH * NdotH ) * ( alpha2 - 1.0f ) + 1.0f;
    return alpha2 / ( PBR_PI * denom * denom + 1e-7f );
}

//-----------------------------------------------------------------------------
// Smith correlated visibility (height-correlated form, Heitz 2014).  Takes
// Burley's α (= roughness²), does internal α² squaring.  Already includes
// the 1/(4*NdotV*NdotL) factor so the BRDF assembly is:
//   spec = D * V * F     (no extra denominator)
//-----------------------------------------------------------------------------
float geometrySmithCorrelated( float NdotV, float NdotL, float alpha )
{
    float alpha2 = alpha * alpha;
    float ggxV = NdotL * sqrt( NdotV * NdotV * ( 1.0f - alpha2 ) + alpha2 );
    float ggxL = NdotV * sqrt( NdotL * NdotL * ( 1.0f - alpha2 ) + alpha2 );
    return 0.5f / ( ggxV + ggxL + 1e-7f );
}

//-----------------------------------------------------------------------------
// Schlick approximation of Fresnel.  Takes the angle between half-vector and
// view (VdotH) for direct lighting, or NdotV for environment lookups.
//-----------------------------------------------------------------------------
float3 fresnelSchlick( float VdotH, float3 F0 )
{
    return F0 + ( 1.0f - F0 ) * pow( saturate( 1.0f - VdotH ), 5.0f );
}

//-----------------------------------------------------------------------------
// Roughness-aware Schlick Fresnel for environment IBL.  Without this the
// indirect-specular term at grazing angles on rough surfaces is too bright;
// see Sébastien Lagarde, "Adopting a physically based shading model" 2011.
//-----------------------------------------------------------------------------
float3 fresnelSchlickRoughness( float NdotV, float3 F0, float roughness )
{
    float3 Fr = max( F0, float3( 1.0f - roughness, 1.0f - roughness, 1.0f - roughness ) ) - F0;
    return F0 + Fr * pow( saturate( 1.0f - NdotV ), 5.0f );
}

//-----------------------------------------------------------------------------
// Mikkelsen / Schüler derivative-tangent-frame.  Reconstructs a tangent
// basis from screen-space derivatives of worldPos and UV, so existing
// meshes (which carry no authored tangent attribute) can sample tangent-
// space normal maps.  Reference: http://www.thetenthplanet.de/archives/1180
//
// UV-mirror handling: when a mesh uses mirrored UVs (left/right hull
// sharing texels), the parametric handedness of the UV triangle flips
// across the mirror seam.  The naive derivative TBN inherits that flip,
// producing visibly inverted bump direction on one side of the seam.
// Detecting the flip via sign(duv-determinant) and applying the sign to
// the binormal restores consistent handedness on both sides — not as
// good as proper authored MikkTSpace tangents but eliminates the seam
// from "obviously wrong" to "barely-visible artifact at the discontinuity
// in the derivative function itself".
//-----------------------------------------------------------------------------
float3 perturbNormalDerivative( float3 N, float3 worldPos, float2 uv, float3 nTS )
{
    float3 dp1  = ddx( worldPos );
    float3 dp2  = ddy( worldPos );
    float2 duv1 = ddx( uv );
    float2 duv2 = ddy( uv );

    float3 dp2perp = cross( dp2, N );
    float3 dp1perp = cross( N, dp1 );
    float3 T = dp2perp * duv1.x + dp1perp * duv2.x;
    float3 B = dp2perp * duv1.y + dp1perp * duv2.y;

    // Parametric handedness from UV derivatives — sign flips across a
    // UV-mirror seam.  Multiply B by the sign to keep the basis right-
    // handed (or consistently left-handed) on both sides of the seam.
    float uvDet = duv1.x * duv2.y - duv1.y * duv2.x;
    B *= sign( uvDet + 1e-8f );    // tiny bias avoids sign(0) = 0 degenerating B

    float invMax = rsqrt( max( dot( T, T ), dot( B, B ) ) );
    float3x3 TBN = float3x3( T * invMax, B * invMax, N );
    return normalize( mul( nTS, TBN ) );
}

//-----------------------------------------------------------------------------
// Vlachos specular anti-aliasing.  Adjusts roughness to absorb screen-space
// normal variance, so high-frequency normal maps don't sparkle on distant
// ships in fleet zoom-out.  Reference: Vlachos 2015 GDC talk.
//-----------------------------------------------------------------------------
float adjustRoughnessForSpecularAA( float roughness, float3 N )
{
    float3 dndu = ddx( N );
    float3 dndv = ddy( N );
    float variance = max( dot( dndu, dndu ), dot( dndv, dndv ) );
    // The 0.25 falls out of Vlachos' GGX-tuned constant; cap so we never
    // pull roughness below the input value.
    float alphaInc = saturate( variance * 0.25f );
    float alpha = roughness * roughness;
    return sqrt( saturate( alpha + alphaInc ) );
}

//-----------------------------------------------------------------------------
// Fdez-Aguera multi-scatter compensation.  Without this, IBL on rough
// dielectrics loses energy.  Returns the (single-scatter, multi-scatter)
// pair as components; caller assembles the final IBL response.  Reference:
// "A Multiple-Scattering Microfacet Model for Real-Time Image-Based
// Lighting", Fdez-Aguera 2019.
// The split-sum LUT samples should be (Fr_x, Fr_y) = (E, F) in the standard
// (Karis 2013) decomposition.
//-----------------------------------------------------------------------------
float3 multiScatterIBL( float3 F0, float2 envBRDF )
{
    float3 FssEss = F0 * envBRDF.x + envBRDF.y;
    float Ess = envBRDF.x + envBRDF.y;
    float Ems = 1.0f - Ess;
    float3 Favg = F0 + ( 1.0f - F0 ) * 0.047619047f;  // 1/21 = Schlick avg
    float3 Fms = FssEss * Favg / ( 1.0f - Ems * Favg );
    return FssEss + Fms * Ems;
}

//-----------------------------------------------------------------------------
// Diffuse irradiance from L=2 SH.  Identical body to evalDiffuseSH() in
// Default.hlsl — copy here so PBR.hlsl doesn't need to include Default.
// Replaces the duplicate when both shaders are in flight.
//-----------------------------------------------------------------------------
float3 evalDiffuseSH_PBR( float3 N )
{
    const float c1 = 0.429043f;
    const float c2 = 0.511664f;
    const float c3 = 0.743125f;
    const float c4 = 0.886227f;
    const float c5 = 0.247708f;

    float3 r =  c1 * vSHCoefs[8].xyz * ( N.x * N.x - N.y * N.y )
             +  c3 * vSHCoefs[6].xyz * ( N.z * N.z )
             +  c4 * vSHCoefs[0].xyz
             -  c5 * vSHCoefs[6].xyz
             +  2.0f * c1 * ( vSHCoefs[4].xyz * N.x * N.y
                            + vSHCoefs[7].xyz * N.x * N.z
                            + vSHCoefs[5].xyz * N.y * N.z )
             +  2.0f * c2 * ( vSHCoefs[3].xyz * N.x
                            + vSHCoefs[1].xyz * N.y
                            + vSHCoefs[2].xyz * N.z );

    return max( r, 0.0f );
}

#endif // PBR_COMMON_HLSLI
