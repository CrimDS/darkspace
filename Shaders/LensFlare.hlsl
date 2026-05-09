//-----------------------------------------------------------------------------
// File: LensFlare.hlsl
// Desc: Anamorphic lens flare — wide horizontal streak + subtler vertical
//       secondary + tight central halo, rendered PER STAR (top-N from
//       DisplayDevice::getStar) so binary/trinary systems and any nearby
//       background stars all flare independently.  Adds the "AAA space sim"
//       cinematic streak you see in Elite / Star Citizen when the camera is
//       pointed near a star.
//
//       Per-star scaling has two pieces:
//         shapeScale (angularR/SMALL_ANG, floored)  — tightens the streak
//                    AND dims its intensity for distant stars, so far
//                    point sources flare as small dim pinpoints rather
//                    than full-size dim streaks.  No low-end cutoff.
//         fallScale  (1 - smoothstep(SMALL_ANG, LARGE_ANG))  — collapses
//                    the flare on close-approach so the star's surface
//                    + LimbGlow rim halo become the show.
//
//       Per-star depth gate at each star's UV — when a foreground body
//       covers it, that one star's flare drops out (LimbGlow takes over
//       at the silhouette).  Other stars in the list keep flaring.
//
//       Composited additively into the un-bloomed scene RT before HDR so
//       bloom amplifies the streak the same way it amplifies each star's
//       own emissive pixels.
// (c)2026 Palestar
//-----------------------------------------------------------------------------

// Must match DisplayDevice::MAX_STARS (Display/DisplayDevice.h) and the
// DisplayEffectLensFlare CB layout exactly.
#define LENSFLARE_MAX_STARS  4

cbuffer CBLensFlare : register(b0)
{
    float   fIntensity;     // overall flare brightness scale (applies to all stars)
    float   fProjNear;
    float   fProjFar;
    int     nNumStars;      // number of valid entries in vStars[] this frame

    // Packed per-star data:  xy = screen UV [0,1],  z = view-space Z (camera-
    // forward distance, world units; 0 = sentinel "skip"),  w = world radius.
    float4  vStars[ LENSFLARE_MAX_STARS ];
};

Texture2D       tDepth      : register(t1);    // for sun-visibility test at sunUV
SamplerState    sLinear     : register(s0);

// Minimum view-Z tolerance around each star that still counts as "this
// star is visible" in the depth gate.  The actual per-star tolerance is
//
//   max( LENSFLARE_SUN_TOLERANCE_WU,
//        starR * 1.2,
//        starViewZ * LENSFLARE_VIEWZ_TOL_FRAC )
//
// Three concerns layered together:
//   - LENSFLARE_SUN_TOLERANCE_WU: fixed floor so very small / very near
//     stars still get some slack against sampling noise.
//   - starR * 1.2: covers the star's own sphere — its near-facing surface
//     is at (starViewZ - starR), so without this the gate flickers as
//     starUV jitters between centre and limb texels.
//   - starViewZ * LENSFLARE_VIEWZ_TOL_FRAC: covers two sneakier cases —
//       (a) binary partners.  The other star in a pair is at nearly the
//           same view-Z; if its rasterized pixels land under our starUV,
//           the depth read returns *its* viewZ, slightly closer than
//           ours, and a too-tight tolerance fails the gate intermittently
//           as the two stars' screen positions drift past each other.
//       (b) far-star rasterization slop.  At long distances the per-pixel
//           interpolated depth-write can land slightly beyond the
//           geometric (starViewZ - starR) bound, so a fixed tolerance
//           sized only to starR is sometimes still tight.
//     5% is generous enough to absorb both yet still catches real
//     foreground occluders (planets, ships) which are dramatically closer
//     than any star — typically <10% of the star's viewZ.
#define LENSFLARE_SUN_TOLERANCE_WU  2000.0f
#define LENSFLARE_VIEWZ_TOL_FRAC    0.05f

// Apparent-size fade — handles the "close-up collapse" regime only.
// As the camera approaches a star, the disc grows to dominate the view
// and the streak/halo shape (UV-fixed) starts to read as artefacts
// overlaid on the surface.  Real-game pattern (Elite Dangerous, Star
// Citizen, X4): fade flare to zero past ~LARGE_ANG, let the star's
// surface + LimbGlow rim take over as the close-up presentation.
//
// angularR = atan2( starRadius, viewZ )  — radians of half-angle.
//
//   SMALL_ANG  0.05  rad (~2.9°)   — peak intensity reached at and below.
//   LARGE_ANG  0.35  rad (~20°)    — collapsed to zero at and above.
//
// There is intentionally NO low-end cutoff.  Distant stars beyond the
// "comfortably resolved" threshold still produce a flare — see
// LENSFLARE_SHAPE_FLOOR below for how their shape and intensity scale
// down with apparent size, so we get the "tiny dim pinpoint" look real
// cameras give for far point sources rather than the binary cutoff that
// makes the second-system star vanish.
#define LENSFLARE_FADE_SMALL_ANG   0.05f
#define LENSFLARE_FADE_LARGE_ANG   0.35f

// Streak/halo shape & intensity scaling — distant tiny stars get
// tighter/shorter streaks AND lower intensity, so they read as faint
// pinpoints instead of full-size dim streaks (which would look wrong).
// shapeScale ∈ (FLOOR,1] = clamp( angularR / SMALL_ANG, FLOOR, 1 ).
//   - invShape = 1/shapeScale multiplies falloff coefficients to TIGHTEN
//     the streak/halo shape (shapeScale=0.1 ⇒ ~10% of nominal length).
//   - shapeScale ALSO multiplies the per-star contribution amplitude, so
//     a far-away pinpoint is dim as well as small.  Without this, distant
//     flares would be dim full-size streaks — visually wrong.
// Floor at 0.05 so very distant stars still produce a visible (~5% peak)
// pinpoint with ~10-pixel streak length at 1080p, instead of vanishing.
#define LENSFLARE_SHAPE_FLOOR  0.05f

// Streak shaping.  Tuned for 1080p / 60° vertical FOV.  The horizontal
// streak is layered: a hot tight CORE with sharp falloff plus a wider
// dimmer HALO with gentler falloff that bleeds into the surrounding
// scene, giving the streak a dense bright centre and softer wings —
// reads as "real lens" rather than "single uniform stripe".
//
//   *_LONG  — falloff along the streak's long axis (lower = longer).
//   *_TIGHT — falloff perpendicular to the streak (higher = thinner).
#define STREAK_CORE_LONG    7.0f    // tight bright core (higher = shorter)
#define STREAK_CORE_TIGHT   90.0f
#define STREAK_HALO_LONG    2.8f    // wide soft halo — dominant length contributor (higher = shorter)
#define STREAK_HALO_TIGHT   30.0f
#define STREAK_HALO_WEIGHT  0.40f   // halo brightness relative to core

// Vertical secondary streak.  Real anamorphic lenses produce a *cool*-
// tinted vertical streak because the cylindrical element refracts
// shorter wavelengths through a different focal length than longer
// ones — the resulting chromatic dispersion is the signature look of
// 35mm anamorphic photography.  Weaker weight than horizontal so it
// reads as supporting character, not a co-equal cross.
#define VERT_LONG       5.0f
#define VERT_TIGHT      60.0f
#define VERT_WEIGHT     0.20f

// Central halo — three layers (pinpoint hot core / mid-bright halo /
// wide soft pre-bloom).  Bloom amplifies all three downstream, but the
// pre-stratification gives a richer falloff than a single exponential.
#define HALO_CORE_FALLOFF   80.0f   // pinpoint
#define HALO_MID_FALLOFF    20.0f   // mid
#define HALO_WIDE_FALLOFF    6.0f   // wide
// Halo core knocked back from 1.0 to 0.6 so the flare's pinpoint at sunUV
// doesn't stack additively on top of Star.hlsl's hot saturated centre —
// at 1.0 the two combined to a 2.6+ peak that drowned the sun's surface
// detail under bloom amplification.  0.6 lets the sun's clipped centre
// remain the dominant intensity and the flare halo just adds a soft tint.
#define HALO_CORE_WEIGHT    0.60f
#define HALO_MID_WEIGHT     0.50f
#define HALO_WIDE_WEIGHT    0.15f

// Colour identity.  Horizontal + halo are warm (matches LimbGlow's rim
// tint); vertical is cool blue for the chromatic-dispersion contrast.
static const float3 warmTint = float3( 1.00f, 0.92f, 0.78f );
static const float3 coolTint = float3( 0.70f, 0.85f, 1.00f );

//-----------------------------------------------------------------------------
// Convert NDC depth [0,1] to view-space Z (camera-forward distance, world
// units).  Same formula as LimbGlow.hlsl.
//-----------------------------------------------------------------------------
float ndcDepthToViewZ( float depth )
{
    return (fProjNear * fProjFar) / (fProjFar - depth * (fProjFar - fProjNear));
}

//-----------------------------------------------------------------------------
// Full-screen triangle VS — same pattern as the other post effects.
//-----------------------------------------------------------------------------
struct VS_PP_OUTPUT
{
    float4 vPosition    : SV_POSITION;
    float2 vUV          : TEXCOORD0;
};

VS_PP_OUTPUT vs_main( uint vertexID : SV_VertexID )
{
    VS_PP_OUTPUT output;
    output.vUV = float2( (vertexID << 1) & 2, vertexID & 2 );
    output.vPosition = float4( output.vUV * float2(2.0f, -2.0f) + float2(-1.0f, 1.0f), 0.0f, 1.0f );
    return output;
}

//-----------------------------------------------------------------------------
// Per-star flare contribution.  starInfo: xy=UV, z=viewZ (>0), w=worldRadius.
// Returns the additive RGB contribution this pixel takes from this one star,
// or 0 if the star is faded out / occluded.
//-----------------------------------------------------------------------------
float3 starFlareContribution( float4 starInfo, float2 pixelUV )
{
    float2 starUV   = starInfo.xy;
    float  starViewZ = starInfo.z;
    float  starR    = starInfo.w;

    // Skip-sentinel: viewZ=0 means projectStar() rejected this slot
    // (behind camera, off-screen, or simply unused — the empty trailing
    // entries in vStars[] when nNumStars < MAX_STARS).
    if ( starViewZ <= 0.0f )
        return 0.0f;

    // Apparent-size fade — close-up collapse only.  Distant stars do NOT
    // hit a low-end cutoff; their flare scales down via shapeScale below
    // (smaller AND dimmer as the apparent size shrinks), but never
    // disappears — matches how real cameras flare from far point sources.
    float angularR  = atan2( starR, max( starViewZ, 1.0f ) );
    float fallScale = 1.0f - smoothstep( LENSFLARE_FADE_SMALL_ANG, LENSFLARE_FADE_LARGE_ANG, angularR );
    if ( fallScale <= 0.0f )
        return 0.0f;

    // Per-star foreground-occlusion gate.  Tolerance must be at least the
    // star's world-space radius so its near surface (at starViewZ - starR)
    // passes the gate; without that, sub-pixel jitter of starUV between
    // frames causes the gate to oscillate and the flare flickers in/out.
    //
    // Use Load (point fetch) NOT SampleLevel (bilinear) — for a sub-pixel
    // star, bilinear blends the 4 nearest texels and the blended depth is
    // not a real geometric value.  ndcDepthToViewZ is highly nonlinear up
    // near depth=1, so tiny sub-pixel shifts in starUV (frame-to-frame
    // camera motion) make the reconstructed pixelZ swing wildly and the
    // gate flickers.  Point-fetch picks ONE texel — stable, geometric.
    uint dW, dH;
    tDepth.GetDimensions( dW, dH );
    int2 pixelCoord = clamp(
        int2( starUV * float2( dW, dH ) ),
        int2( 0, 0 ),
        int2( dW - 1, dH - 1 ) );
    float tolerance = max(
        max( LENSFLARE_SUN_TOLERANCE_WU, starR * 1.2f ),
        starViewZ * LENSFLARE_VIEWZ_TOL_FRAC );
    float depth     = tDepth.Load( int3( pixelCoord, 0 ) ).r;
    float pixelZ    = ndcDepthToViewZ( depth );
    if ( pixelZ < starViewZ - tolerance )
        return 0.0f;

    // Shape & intensity scale.  Distant stars get TIGHTER/SHORTER streaks
    // (invShape multiplies falloffs) AND dimmer overall (multiplied into
    // the final return).  Floor ensures even the most distant star still
    // produces a visible ~5% pinpoint instead of vanishing.
    float shapeScale = clamp( angularR / LENSFLARE_FADE_SMALL_ANG, LENSFLARE_SHAPE_FLOOR, 1.0f );
    float invShape   = 1.0f / shapeScale;

    // Pixel offset from the star in UV space.  No aspect correction —
    // pixels are square so equal UV distance ≈ equal pixel count.
    float2 d    = pixelUV - starUV;
    float  dLen = length( d );

    // Horizontal streak: hot tight core + wider soft halo, with subtle
    // chromatic-dispersion warm→cool tint along the long axis.
    float horizCore  = exp( -abs(d.x) * STREAK_CORE_LONG * invShape ) * exp( -abs(d.y) * STREAK_CORE_TIGHT * invShape );
    float horizHalo  = exp( -abs(d.x) * STREAK_HALO_LONG * invShape ) * exp( -abs(d.y) * STREAK_HALO_TIGHT * invShape ) * STREAK_HALO_WEIGHT;
    float dispersion = saturate( abs(d.x) * 3.5f * invShape );
    float3 streakTint = lerp( warmTint, coolTint, dispersion * 0.35f );
    float3 horizColor = streakTint * (horizCore + horizHalo);

    // Vertical secondary streak: cool-tinted (chromatic dispersion).
    float vert = exp( -abs(d.y) * VERT_LONG * invShape ) * exp( -abs(d.x) * VERT_TIGHT * invShape ) * VERT_WEIGHT;
    float3 vertColor = coolTint * vert;

    // Three-layer central halo: pinpoint + mid + wide bloom-feel.
    float halo = exp( -dLen * HALO_CORE_FALLOFF * invShape ) * HALO_CORE_WEIGHT
               + exp( -dLen * HALO_MID_FALLOFF  * invShape ) * HALO_MID_WEIGHT
               + exp( -dLen * HALO_WIDE_FALLOFF * invShape ) * HALO_WIDE_WEIGHT;
    float3 haloColor = warmTint * halo;

    // Combined per-star scale: shapeScale ramps brightness with apparent
    // size (so a tiny pinpoint is also dim), fallScale collapses close-up.
    return (horizColor + vertColor + haloColor) * shapeScale * fallScale;
}

//-----------------------------------------------------------------------------
// PS_LensFlare — additively accumulate per-star contributions.
//-----------------------------------------------------------------------------
float4 PS_LensFlare( VS_PP_OUTPUT input ) : SV_TARGET
{
    float3 flare = 0.0f;

    // Bounded loop — nNumStars is capped at LENSFLARE_MAX_STARS host-side,
    // and starFlareContribution short-circuits empty / faded slots.
    [loop] for ( int i = 0; i < nNumStars; ++i )
    {
        flare += starFlareContribution( vStars[ i ], input.vUV );
    }

    return float4( flare * fIntensity, 1.0f );
}

//-----------------------------------------------------------------------------
// Default ps_main — satisfies the shader loader; never invoked at runtime
// because PS_LensFlare is the only entry the C++ side compiles.
//-----------------------------------------------------------------------------
float4 ps_main( VS_PP_OUTPUT input ) : SV_TARGET
{
    return float4(0, 0, 0, 1);
}
