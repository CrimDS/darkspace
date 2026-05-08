//-----------------------------------------------------------------------------
// File: LimbGlow.hlsl
// Desc: Cinematic limb-glow effect.  For each foreground celestial occluder,
//       the glow pass writes a halo into a half-res RT at the silhouette
//       edge, biased toward the sun-facing side; intensity ramps with how
//       close the sun's screen UV is to the disc.  PS_Composite then adds
//       it into the scene RT.
//
//       Sun candidate (world position) is supplied by C++: NounStar::render
//       submits it each frame, DisplayDevice picks the closest across all
//       submissions, DisplayEffectLimbGlowD3D12 projects it and packs the
//       result into CBLimbGlow.sunUV / fSunViewZ.
//
//       Two entry points:
//
//         PS_LimbGlow  — rim glow RT (half-res).  Walks the foreground
//                        occluder list and accumulates a rim contribution
//                        per occluder whose silhouette is at or near the
//                        sun in screen space.  Far-side bodies
//                        (vZ ≥ sunViewZ) excluded.  Returns 0 for
//                        foreground pixels (planet body, ship, station)
//                        so the halo only appears on sky.
//         PS_Composite — rim glow RT → scene RT (additive, ONE+ONE blend),
//                        with a full-res depth re-test so half-res
//                        bilinear filtering doesn't bleed glow onto
//                        foreground bodies.
// (c)2024-2026 Palestar
//-----------------------------------------------------------------------------

//-----------------------------------------------------------------------------
// Constant buffer
//-----------------------------------------------------------------------------

cbuffer CBLimbGlow : register(b0)
{
    float2  sunUV;              // screen-space sun position [0,1]; valid iff fSunVisible > 0.5
    float   fSunVisible;        // 0 = skip, 1 = render
    float   fWeight;            // rim glow intensity scale

    float   fExposure;          // final output scale
    float   fSunViewZ;          // sun's view-space Z (camera-forward distance, world units) — used for foreground/background classification
    float   fProjNear;          // projection near plane, world units
    float   fProjFar;           // projection far plane, world units

    // Projection matrix _11 / _22 diagonals so the shader can convert pixel
    // UV into tangent-plane (z=1) coordinates without inverse-projection.
    float   fProjM11;
    float   fProjM22;
    int     nNumOccluders;
    float   fPad0;

    // Celestial occluders packed as TANGENT-PLANE silhouette discs.  A
    // sphere at view-space (X,Y,Z) with radius R projects to a circle at
    // (X/Z, Y/Z) with radius R/Z on the z=1 image plane (the tangent
    // plane), so the per-pixel rim test is a clean 2D circle test.
    //   xy = disc centre (tangent-plane coords)
    //   z  = disc radius (tangent-plane units)
    //   w  = original view-space Z (used to filter foreground vs
    //        background: only occluders with 0 < w < fSunViewZ contribute
    //        rim glow; w == 0 is a sentinel for skip)
    float4  vOccluders[32];
};

//-----------------------------------------------------------------------------
// Textures and samplers
//-----------------------------------------------------------------------------

Texture2D       tSource     : register(t0);    // scene RT (or rays RT in composite)
Texture2D       tDepth      : register(t1);    // depth buffer — used to reject foreground samples in rays pass; unused by composite
SamplerState    sLinear     : register(s0);

//-----------------------------------------------------------------------------
// Full-screen triangle VS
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
// Convert NDC depth [0,1] to view-space Z (camera-forward distance, world
// units) for a standard DirectX perspective projection.  Comparing in
// view-Z is robust at any camera-to-sun distance — NDC depth values
// cluster within ~1e-7 of each other near the far plane and can't reliably
// distinguish a far foreground planet from the sun, but their view-Z
// values can differ by tens of thousands of world units.
//-----------------------------------------------------------------------------
float ndcDepthToViewZ( float depth )
{
    return (fProjNear * fProjFar) / (fProjFar - depth * (fProjFar - fProjNear));
}

// Tolerance (world units) below the sun's view-Z that still counts as
// "sky" — protects the sun's own rendered pixels (which span sun_centre ±
// sun_radius in view-Z) from being misclassified as foreground.  Any
// pixel closer to the camera than (sunViewZ - tolerance) is an occluder.
#define LIMBGLOW_SUN_TOLERANCE_WU  2000.0f

//-----------------------------------------------------------------------------
// Convert pixel UV to tangent-plane (z=1) coordinates.  In tangent-plane
// space a 3D sphere projects to a true circle, so the silhouette test
// against vOccluders (also packed in tangent-plane coords) is a clean 2D
// ray-circle intersection.  D3D y-flip applied so +Y is up.
//-----------------------------------------------------------------------------
float2 uvToTangent(float2 uv)
{
    float ndcX = uv.x * 2.0f - 1.0f;
    float ndcY = -(uv.y * 2.0f - 1.0f);
    return float2(ndcX / fProjM11, ndcY / fProjM22);
}

//-----------------------------------------------------------------------------
// PS_LimbGlow — cinematic rim glow.  For each foreground occluder, render a
// halo at sky pixels just outside the silhouette, biased toward the sun-
// facing side.  Models the lit-limb scattering you see when a star is
// partially or fully behind a planet from the camera's view.
//
// Naturally produces:
//   - Zero output when the sun is in clear sky (every contribution is 0)
//   - Bright lit rim when the sun is just behind a planet's edge
//   - Uniform halo when the sun is fully behind a planet
//   - Stronger glow as the camera gets close to a planet (occluder grows)
// Background bodies (vZ ≥ sunViewZ) are excluded from the loop.
//-----------------------------------------------------------------------------

// Iteration bound — at most 32 occluders are submitted.  Static cap so
// fxc can analyse register pressure on the dynamic loop.
#define LIMBGLOW_OCCLUDER_MAX  32

float4 PS_LimbGlow(VS_PP_OUTPUT input) : SV_TARGET
{
    if ( fSunVisible < 0.5f )
        return float4(0, 0, 0, 1);

    // Reject pixels that ARE the foreground (planet body, ship, station).
    // The rim glow goes onto sky pixels around a silhouette, not onto the
    // silhouette itself.  Sun-disc pixels (viewZ ≈ sunViewZ) and skybox
    // pixels (viewZ ≈ farPlane) both pass this test.
    float depth = tDepth.SampleLevel( sLinear, input.vUV, 0 ).r;
    float viewZ = ndcDepthToViewZ( depth );
    if ( viewZ < fSunViewZ - LIMBGLOW_SUN_TOLERANCE_WU )
        return float4(0, 0, 0, 1);

    // Pixel and sun both expressed in tangent-plane (z=1) coords so the
    // occluder discs (already packed in tangent-plane units) compare cleanly.
    float2 pixelT = uvToTangent( input.vUV );
    float2 sunT   = uvToTangent( sunUV );

    const float3 sunTint = float3( 1.00f, 0.92f, 0.78f );
    float3 totalGlow = float3(0, 0, 0);

    [loop]
    for ( int i = 0; i < nNumOccluders && i < LIMBGLOW_OCCLUDER_MAX; ++i )
    {
        float4 occ = vOccluders[i];
        if ( occ.w == 0.0f ) continue;             // sentinel
        if ( abs(occ.w) >= fSunViewZ ) continue;   // background — past the sun, no rim glow

        // Pixel offset from this occluder's projected centre.
        float2 toOcc = pixelT - occ.xy;
        float  distFromCenter = length( toOcc );
        float  occR = occ.z;

        // Pixel inside the silhouette — that's the planet body, not sky.
        // Skip; the in-loop accumulator stays at 0 for this pixel.
        if ( distFromCenter < occR ) continue;

        // Sun's offset from this occluder's centre, also in tangent units.
        float2 toSun = sunT - occ.xy;
        float  sunDist = length( toSun );

        // Engagement gate.  Rim glow only fires when the sun is at, or near,
        // this body's silhouette (camera is "close to behind" it).
        //   sun inside silhouette  → engage = 1
        //   sun > 3× silhouette R  → engage = 0
        // Smoothstep in between.  This is what makes "no rays in clear sky"
        // emergent: if no occluder is near the sun, every term is 0.
        float engage = 1.0f - smoothstep( occR, occR * 3.0f, sunDist );
        if ( engage <= 0.0f ) continue;

        // Distance from this pixel to the silhouette edge.
        float rimDist = distFromCenter - occR;

        // Rim falloff — exponential decay outward from the silhouette.
        // Scales with occR so larger / closer planets get proportionally
        // larger rim halos, but CAPPED at LIMBGLOW_RIM_MAX_T tangent units
        // so even a planet filling half the screen produces a tight halo
        // (~30-50 px at 1080p) rather than a screen-wide wash.  Floor
        // keeps sub-pixel discs from collapsing the halo to nothing.
        //
        // Initial tuning: 5% of silhouette radius, capped at 0.025 tangent
        // (~30 px), floored at 0.002 (~2 px).  Bias toward tight, sharp
        // rims; bump LIMBGLOW_RIM_MAX_T to widen across the board.
        const float LIMBGLOW_RIM_MIN_T = 0.002f;
        const float LIMBGLOW_RIM_MAX_T = 0.025f;
        float falloffScale = clamp( occR * 0.05f, LIMBGLOW_RIM_MIN_T, LIMBGLOW_RIM_MAX_T );
        float falloff = exp( -rimDist / falloffScale );

        // Sun-side bias.  alignment ∈ [-1, 1]: pixel directly toward sun
        // from occluder = +1; directly away = -1.  Bias as 0.5 + 0.5*α so
        // half of the rim has zero glow and the half facing the sun has
        // full.  When the sun is fully INSIDE the silhouette we want a
        // uniform rim instead, so blend in a constant 1.0 weighted by
        // "how deep is the sun inside the silhouette".
        float alignment = (sunDist > 1e-5f && distFromCenter > 1e-5f)
            ? dot( toOcc, toSun ) / (distFromCenter * sunDist)
            : 0.0f;
        float dirBias = saturate( 0.5f + 0.5f * alignment );
        float sunInside = 1.0f - smoothstep( occR * 0.5f, occR, sunDist );
        float sideFactor = lerp( dirBias, 1.0f, sunInside );

        totalGlow += sunTint * falloff * sideFactor * engage;
    }

    // Tunable overall intensity.  Output is composited additively into the
    // scene RT before HDR bloom, so bloom will amplify whatever we write
    // here ~2-3× through its mip chain.  Keep this conservative so a fully-
    // eclipsed planet doesn't whiteout the screen post-bloom.  fWeight (0.55
    // default) and fExposure (0.75 default) give the user a runtime tuning
    // knob via Constants.ini.
    const float RIM_BASE_INTENSITY = 1.0f;
    totalGlow *= RIM_BASE_INTENSITY * fWeight * fExposure;

    return float4( totalGlow, 1.0f );
}

//-----------------------------------------------------------------------------
// PS_Composite — rays RT → scene RT with ONE+ONE additive blend (PSO side).
//-----------------------------------------------------------------------------

float4 PS_Composite(VS_PP_OUTPUT input) : SV_TARGET
{
    if ( fSunVisible < 0.5f )
        return float4( 0, 0, 0, 1 );

    float3 rays = tSource.Sample( sLinear, input.vUV ).rgb;

    // Foreground depth gate.  PS_LimbGlow already returns 0 for foreground
    // pixels and outside-engagement-zone pixels, but the rays RT is half-
    // res — bilinear sampling here can pull non-zero glow onto a full-res
    // foreground pixel adjacent to a rim.  Re-test depth at full-res to
    // keep the halo tight to the actual silhouette edge.
    float depth = tDepth.SampleLevel( sLinear, input.vUV, 0 ).r;
    float viewZ = ndcDepthToViewZ( depth );
    if ( viewZ < fSunViewZ - LIMBGLOW_SUN_TOLERANCE_WU )
        return float4( 0, 0, 0, 1 );

    // Note: fExposure is already applied inside PS_LimbGlow, so the composite
    // is a straight additive write of the rays RT.
    return float4( rays, 1.0f );
}

//-----------------------------------------------------------------------------
// Default ps_main (satisfies shader loader)
//-----------------------------------------------------------------------------

float4 ps_main(VS_PP_OUTPUT input) : SV_TARGET
{
    return tSource.Sample(sLinear, input.vUV);
}
