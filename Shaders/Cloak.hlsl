//-----------------------------------------------------------------------------
// File: Cloak.hlsl
// Desc: Cinematic K'Luth ship cloak — bioluminescent yellow-green tint,
//       Fresnel silhouette rim, animated 3D shimmer, layered ON TOP of
//       Default.hlsl's full lighting so the engage/disengage transition
//       reads as a smooth fade from "lit ship" to "ghosted cloak" rather
//       than a hard shader swap.
//
//       Bound on a per-ship basis via RenderContext::setShaderOverride()
//       in NounShip::preRender while a cloak gadget is active.
//
//       Cloak phase is encoded by the existing alpha plumbing — vMatDiffuse.a
//       is set by Material.cpp from RenderContext::alpha(), which NounShip
//       drives off the cloak gadget's m_fSubVisibility.  fPhase = 1 - alpha
//       so high cloak = low alpha = high phase.  No new state plumbing.
//
//       Per-faction visibility (enemy viewers see nothing once FLAG_CLOAKED
//       is set) is gated host-side in NounShip::preRender — by the time
//       this shader runs, the viewer is self or same-faction.
// (c)2026 Palestar
//-----------------------------------------------------------------------------

// Pull in Default.hlsl's helpers + vs_main without redefining its ps_main.
#define CLOAK_OVERRIDE_PS
#include "Default.hlsl"

//-----------------------------------------------------------------------------
// Pixel Shader — full Default lighting blended toward cloak look by phase.
//-----------------------------------------------------------------------------

float4 ps_main( VS_OUTPUT input ) : SV_TARGET
{
    // ---- Default.hlsl's lighting baseline (mirrors the original ps_main) ----
    input.vNormal = normalize( input.vNormal );

    if ( bEnableBumpMap )
        input.vNormal = getBumpedNormal( input );

    float fLightAmount = 1.0f;
    if ( bEnableShadowMap )
        fLightAmount = calculateLightAmount( input.vWorldPos.xyz, input.vPosition.xy );

    float4 vPixel = applyDiffuseSpecular( fLightAmount, input );

    if ( bEnableAmbient )
    {
        float3 irradiance = evalDiffuseSH( input.vNormal );
        if ( bEnableDiffuse )
        {
            float4 vTexel = tDiffuse.Sample( sLinear, input.vUV );
            vPixel.xyz += vTexel.xyz * vMatAmbient.xyz * irradiance;
        }
        else
        {
            vPixel.xyz += vMatAmbient.xyz * irradiance;
        }
    }

    if ( bEnableLightMap )
        vPixel.xyz += tLightMap.Sample( sLinear, input.vUV ).xyz;

    // saturate before the cloak blend so the lit baseline is in normal range
    vPixel = saturate( vPixel );

    // ---- Cloak overlay ----
    // Phase derived from vMatDiffuse.a (= context.alpha plumbed by
    // Material.cpp).  At phase 0 the result is the default lit pixel
    // unchanged.  As phase ramps the body fades toward fully transparent
    // — no colour tint applied to the body, so it just disappears
    // rather than turning green.  At full phase only the silhouette
    // remains, and that silhouette is a screen-space-animated rippling
    // shimmer suggesting "something is bending light here" without
    // actual scene-RT refraction.
    float fPhase = saturate( 1.0f - vMatDiffuse.a );
    if ( fPhase > 0.0f )
    {
        // Fresnel — narrow silhouette band.  pow 6 keeps it tight.
        float3 viewDir = normalize( vCameraPos - input.vWorldPos.xyz );
        float  NdotV   = saturate( dot( input.vNormal, viewDir ) );
        float  fRim    = pow( 1.0f - NdotV, 6.0f );

        // Screen-space animated noise.  Sampling on input.vPosition.xy
        // anchors the pattern to the screen rather than the hull, so
        // the shimmer reads as optical (light-bending) rather than
        // surface texture — closer to the visual feel of refraction
        // through the cloak field.
        float2 screenP = input.vPosition.xy * 0.012f;
        float  fDistort = sin( screenP.x *  7.0f + fTime * 1.7f )
                        * cos( screenP.y *  5.0f + fTime * 1.3f )
                        + sin( screenP.x * 13.0f - fTime * 0.9f )
                        * cos( screenP.y * 11.0f + fTime * 0.6f ) * 0.5f;
        fDistort = saturate( fDistort * 0.5f + 0.5f );

        // Modulate rim by the noise so the silhouette ripples in width
        // along its length — visible distortion-feel of the edge.
        fRim *= 0.4f + fDistort * 0.6f;

        // Faint cool-white shimmer at the edge, very subtle bioluminescent
        // green hint.  Stays well under bloom threshold so it doesn't
        // bloom into a bright halo.  Body has NO colour contribution —
        // surface lighting just fades to transparent.
        const float3 edgeTint   = float3( 0.85f, 0.95f, 0.80f );
        float fEdgeStrength = fRim * fPhase;

        // Apply: body alpha fades to 0 with phase, edge gets its own
        // alpha + colour added on top.  Result at full phase: invisible
        // body + thin rippling silhouette.
        float fBodyAlpha = vPixel.a * ( 1.0f - fPhase );
        float fEdgeAlpha = fEdgeStrength * 0.45f;

        // Tint output toward edge tint at the rim, leave body untouched
        // (it's fading to transparent anyway).
        vPixel.rgb = lerp( vPixel.rgb, edgeTint, fEdgeStrength * 0.6f );
        vPixel.a   = max( fBodyAlpha, fEdgeAlpha );
    }

    // Dither (same as Default.hlsl) to break up DXT banding.
    float d = orderedDither4x4( input.vPosition.xy );
    vPixel.rgba += d;

    return saturate( vPixel );
}
