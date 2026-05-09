//-----------------------------------------------------------------------------
// File: Star.hlsl
// Desc: Procedural stellar surface — Worley-based granulation with fbm
//       domain warping for convection, Fresnel limb brightening, and HDR-
//       bright angular prominences at the silhouette that drive bloom.
//
//       Design rules (learned the hard way):
//         - large uniform regions of the disc stay BELOW the bloom
//           threshold (~0.65) so bloom doesn't produce chunky bilinear-
//           upscale blobs.  A small tight hot core IS allowed to exceed
//           the threshold — it blooms into a clean halo and gives the
//           sun a clip-saturated centre that downstream additive post
//           (lens flare anamorphic streak) integrates with naturally.
//         - bright contributors are: the small central hot core, the
//           narrow Fresnel limb ring, and the sparse flare spikes.
//           Everything else stays in the colour-modulated mid range.
//         - no tDiffuse sampling — fully procedural
//         - material is bound with LightEnable=false so the renderer takes
//           the no-light single-draw path (no per-light loop, no shadow
//           map binding)
//
//       Animation uses three independent time rates (slow granulation,
//       medium prominence flicker, fast temperature drift) so the surface
//       reads as alive without any layer locking to another.
//
// (c)2026 Palestar
//-----------------------------------------------------------------------------

#include "Common.hlsli"

//-----------------------------------------------------------------------------
// Vertex shader
//-----------------------------------------------------------------------------

struct VS_STAR_OUTPUT
{
    float4 vPosition    : SV_POSITION;
    float3 vWorldNormal : TEXCOORD0;
    float3 vViewDir     : TEXCOORD1;    // from pixel toward camera, world space
};

VS_STAR_OUTPUT vs_main( VS_INPUT v )
{
    VS_STAR_OUTPUT output;

    float4 worldPos     = mul( v.vPosition, mWorld );
    float4 viewPos      = mul( worldPos, mView );
    output.vPosition    = mul( viewPos, mProj );

    // Compute the surface normal from POSITION rather than reading the
    // authored v.vNormal channel.  The star mesh is a sphere centred on
    // the model origin, so the true model-space normal at every vertex IS
    // the unit position vector.  Using v.vNormal directly leaks through
    // any pre-subdivision authored normals that don't exactly match
    // normalize(position) — those discontinuities at the original
    // triangle boundaries read as visible polygon-facet seams across the
    // disc, even though the subdivided mesh is otherwise smooth.
    float3 modelN       = normalize( v.vPosition.xyz );
    output.vWorldNormal = normalize( mul( float4( modelN, 0 ), mWorld ).xyz );

    output.vViewDir     = normalize( vCameraPos - worldPos.xyz );

    return output;
}

//-----------------------------------------------------------------------------
// Noise primitives.  3D hashes / noise so the pattern is view-stable on the
// sphere normal and doesn't smear when the camera moves.
//-----------------------------------------------------------------------------

float3 hash33( float3 p )
{
    p = float3( dot( p, float3( 127.1f, 311.7f,  74.7f ) ),
                dot( p, float3( 269.5f, 183.3f, 246.1f ) ),
                dot( p, float3( 113.5f, 271.9f, 124.6f ) ) );
    return -1.0f + 2.0f * frac( sin( p ) * 43758.5453123f );
}

// Gradient-style 3D value noise with smoothstep falloff.
float vnoise3( float3 p )
{
    float3 i = floor( p );
    float3 f = frac( p );
    float3 u = f * f * ( 3.0f - 2.0f * f );

    float n000 = dot( hash33( i + float3( 0, 0, 0 ) ), f - float3( 0, 0, 0 ) );
    float n100 = dot( hash33( i + float3( 1, 0, 0 ) ), f - float3( 1, 0, 0 ) );
    float n010 = dot( hash33( i + float3( 0, 1, 0 ) ), f - float3( 0, 1, 0 ) );
    float n110 = dot( hash33( i + float3( 1, 1, 0 ) ), f - float3( 1, 1, 0 ) );
    float n001 = dot( hash33( i + float3( 0, 0, 1 ) ), f - float3( 0, 0, 1 ) );
    float n101 = dot( hash33( i + float3( 1, 0, 1 ) ), f - float3( 1, 0, 1 ) );
    float n011 = dot( hash33( i + float3( 0, 1, 1 ) ), f - float3( 0, 1, 1 ) );
    float n111 = dot( hash33( i + float3( 1, 1, 1 ) ), f - float3( 1, 1, 1 ) );

    float nx00 = lerp( n000, n100, u.x );
    float nx10 = lerp( n010, n110, u.x );
    float nx01 = lerp( n001, n101, u.x );
    float nx11 = lerp( n011, n111, u.x );
    float nxy0 = lerp( nx00, nx10, u.y );
    float nxy1 = lerp( nx01, nx11, u.y );
    return lerp( nxy0, nxy1, u.z );
}

// 4-octave fbm.  Used for both the base turbulence AND the domain-warp
// displacement applied to the Worley cell lookup.
float fbm4( float3 p )
{
    float v = 0.0f;
    float a = 0.5f;
    [unroll] for ( int o = 0; o < 4; ++o )
    {
        v += a * vnoise3( p );
        p *= 2.13f;     // non-integer ratio breaks octave alignment
        a *= 0.5f;
    }
    return v;
}

// Worley (cellular) noise — returns the *inverted* distance to the closest
// feature point in the 3x3x3 neighbourhood, so cell centres are BRIGHT and
// edges are DARK.  This is the convection-cell look.
float worley3( float3 p )
{
    float3 i = floor( p );
    float3 f = frac( p );

    float minDist2 = 100.0f;
    [unroll] for ( int dz = -1; dz <= 1; ++dz )
    [unroll] for ( int dy = -1; dy <= 1; ++dy )
    [unroll] for ( int dx = -1; dx <= 1; ++dx )
    {
        float3 neighbor = float3( dx, dy, dz );
        float3 h = 0.5f + 0.5f * hash33( i + neighbor );    // point in [0,1] per cell
        float3 r = neighbor + h - f;
        float d2 = dot( r, r );
        minDist2 = min( minDist2, d2 );
    }
    // Convert distance-to-feature to a 0..1 "cell intensity" — bright at
    // the cell centre, dark at the boundary.
    return saturate( 1.0f - sqrt( minDist2 ) );
}

//-----------------------------------------------------------------------------
// Pixel shader
//-----------------------------------------------------------------------------

float4 ps_main( VS_STAR_OUTPUT input ) : SV_TARGET
{
    float3 N     = normalize( input.vWorldNormal );
    float3 V     = normalize( input.vViewDir );
    float  NdotV = saturate( dot( N, V ) );
    float  limb  = 1.0f - NdotV;

    float t = fTime;

    // ---- Surface: domain-warped Worley granulation -------------------------
    // Three independent time axes drive independent behaviours so the star
    // reads as alive without any layer locking to another.
    float tSlow = t * 0.04f;    // cell morphing
    float tMed  = t * 0.15f;    // temperature drift
    float tFast = t * 0.45f;    // fine flicker

    // Coarse turbulent flow used to warp the cell lookup coordinates — this
    // is iq-style domain warping, the trick that makes cells feel like
    // they're boiling instead of just sliding.
    float3 pBase = N * 3.5f;
    float3 warp  = float3(
        fbm4( pBase + float3( 0.0f,  0.0f,  tSlow ) ),
        fbm4( pBase + float3( 5.2f,  1.3f,  tSlow ) ),
        fbm4( pBase + float3( 9.1f,  7.7f,  tSlow ) ) );

    // Two Worley octaves at different scales, co-warped.  The coarser layer
    // provides the big convection cells, the finer layer adds the filamentary
    // detail you see at the boundaries.
    float cellBig   = worley3( N * 6.0f  + warp * 0.9f );
    float cellFine  = worley3( N * 14.0f + warp * 0.5f + float3( tFast, 0.0f, 0.0f ) );

    // Combine — big cells dominate, fine cells carve detail into them.
    float cells = cellBig * 0.7f + cellFine * 0.45f;

    // A separate low-frequency noise field drives the "temperature" —
    // patches that drift slowly relative to the cell geometry, so colour
    // doesn't feel locked to the surface structure.
    float temperature = fbm4( N * 2.0f + float3( tMed, 0.0f, tMed * 0.5f ) ) * 0.5f + 0.5f;

    // Colour blend between two points on a blackbody-ish gradient:
    //   cool = deep orange plasma
    //   hot  = bright yellow-white
    // Keep BOTH points below the bloom threshold (~0.65) so the disc body
    // never triggers bloom — that's what caused the chunky bilinear-upscale
    // blobs in every prior iteration.  Bloom comes from the limb / flares.
    float3 kCool = float3( 0.45f, 0.15f, 0.05f );       // deep red-orange, well below threshold
    float3 kHot  = float3( 0.62f, 0.52f, 0.28f );       // bright yellow, just below threshold

    // Modulate hot/cool mix by BOTH cell intensity (bright at cell centres,
    // dark at boundaries) AND the independent temperature field.
    float heat = saturate( cells * 0.7f + temperature * 0.4f );
    float3 plasma = lerp( kCool, kHot, heat );

    // ---- Hot saturated central core --------------------------------------
    // Pre-clips the very centre of the disc to white at HDR brightness ~2.0,
    // matching how a real bright source clips a camera sensor.  Reasons:
    //
    //  - Downstream additive post effects (lens flare anamorphic streak,
    //    HDR bloom) layer onto an already-white centre instead of drawing
    //    visible artefacts over the coloured disc body.  A streak crossing
    //    a yellow-orange disc reads as "a bright stripe through the sun";
    //    a streak crossing a clipped-white centre reads as "the streak is
    //    OF the sun".  This is the trick Elite Dangerous / Star Citizen
    //    use — bright source pre-saturates, post effects merge naturally.
    //  - pow(NdotV, 8) keeps the hot region tightly concentrated to the
    //    inner ~25% of the projected disc — at NdotV=0.7 contribution is
    //    already down to 5%.  So bloom triggers on a small bright spot
    //    (clean halo) rather than on a large uniform region (chunky
    //    bilinear-upscale blob — the failure mode the disc-body design
    //    explicitly avoids).
    //  - Brightness 1.2 keeps the centre a clip-saturated white spot
    //    without overpowering the surface detail underneath.  Higher
    //    values (2.0+) drowned the Worley granulation across the disc
    //    once bloom amplified the bright spot outward.
    //  - Per-star tint at the bottom of this shader applies to this layer
    //    too — a red-giant material tints the white-clip warm, a blue-
    //    giant material tints it cool, matching the rest of the surface.
    float coreFalloff = pow( NdotV, 12.0f );
    plasma += float3( 1.2f, 1.2f, 1.2f ) * coreFalloff;

    // ---- Limb brightening: narrow Fresnel halo ---------------------------
    // pow(limb, 6) keeps the bright band tight to the silhouette — at the
    // very edge contribution peaks near 2.0 (HDR, drives bloom into a clean
    // halo ring), but two-three pixels in toward the disc the contribution
    // collapses to ~0.5 (invisible against disc body).  The narrow profile
    // is critical: a wide Fresnel ring would bloom-blur across the whole
    // disc and wash the surface to white (failure mode of every previous
    // iteration).
    float rim = pow( limb, 6.0f );
    plasma += float3( 1.20f, 0.80f, 0.30f ) * rim * 1.8f;

    // ---- Soft outer corona -----------------------------------------------
    // Wider lower-intensity Fresnel layer that extends a warm halo past
    // the narrow limb peak — reads as the stellar atmosphere / corona.
    // pow(limb, 2) is much wider than the rim's pow(limb, 6), so this
    // contributes meaningfully across the outer ~50% of the disc rather
    // than the outer ~20%.  Peak weight 0.2 keeps it as a subtle warm
    // gradient bleeding into the disc edge — higher (0.5+) reinforced
    // the rim's silhouette peak instead of softening between it and the
    // disc body, and bloom amplified the doubled-up rim outward across
    // the disc and washed out the surface detail underneath.
    float corona = pow( limb, 2.0f );
    plasma += float3( 1.00f, 0.65f, 0.25f ) * corona * 0.2f;

    // ---- Sparse flare prominences ---------------------------------------
    // Two layers of angular noise keyed on (N.x, N.z) — approximately the
    // longitude position around the star's vertical axis.  Steep pow() on
    // the saturated noise leaves only a few discrete peaks per layer; the
    // rest of each angular sector outputs zero.  At the silhouette the
    // peaks reach HDR ~5.0, which the bloom pyramid then smears outward
    // into the visible "ejection ray" extensions past the disc edge.
    //
    // Time animates the noise on one axis only, so individual prominences
    // brighten and fade at different rates — gives the surface a sense of
    // unpredictable activity.
    //
    // The smoothstep limb mask hard-confines flares to the outer ~35% of
    // the projected disc.  Anything leaking deeper would show up as
    // angular streaks across the surface (failure mode from before the
    // smoothstep mask was added).
    float2 angular  = float2( N.x, N.z );
    float  flareN1  = fbm4( float3( angular *  5.0f,           t * 0.30f ) );
    float  flares1  = pow( saturate( flareN1 * 0.5f + 0.5f ), 8.0f  );

    float  flareN2  = fbm4( float3( angular * 11.0f + 4.7f,    t * 0.65f ) );
    float  flares2  = pow( saturate( flareN2 * 0.5f + 0.5f ), 12.0f );

    float  flareMask = smoothstep( 0.65f, 1.0f, limb );

    plasma += float3( 5.0f, 2.6f, 0.7f ) * flares1 * flareMask;
    plasma += float3( 4.0f, 2.0f, 0.5f ) * flares2 * flareMask;

    // ---- Per-star tint from material diffuse -------------------------------
    // Red-class star sets vMatDiffuse to warm; blue giant sets cool.
    // Default (1,1,1) preserves the authored orange-yellow gradient.
    plasma *= vMatDiffuse.rgb;

    return float4( plasma, 1.0f );
}
