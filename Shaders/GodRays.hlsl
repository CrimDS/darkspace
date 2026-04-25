//-----------------------------------------------------------------------------
// File: GodRays.hlsl
// Desc: Volumetric light scattering ("god rays"), radial-blur approximation
//       after Mitchell 2007 (GPU Gems 3, "Volumetric Light Scattering as a
//       Post-Process").  The ray origin is the screen-space projection of
//       the nearest star's world position, supplied by the C++ side via
//       CBGodRays.sunUV / fSunVisible.  NounStar::render submits its world
//       position each frame; DisplayDevice picks the closest across all
//       submissions; DisplayEffectGodRaysD3D12 projects that world position
//       to screen space and puts the result in this shader's CB.
//
//       Three entry points:
//
//         PS_GodRays   — rays RT (half-res).  Marches from this pixel toward
//                        sunUV, integrating a procedural sun disc (at sunUV)
//                        gated by depth (foreground geometry occludes).  The
//                        scene RT is intentionally NOT sampled for emission:
//                        any scene-based emitter would leak lasers / particle
//                        FX into the rays since those render at far-plane
//                        depth without writing depth themselves.  Short-
//                        circuits to black when fSunVisible is 0.
//         PS_Eclipse   — scene RT, multiplicative darken (DST *= SRC blend).
//                        Foreground occluders near the sun are darkened
//                        proportional to local glow intensity so they read
//                        as silhouettes against the additive ray composite
//                        instead of being bleached by the subsequent HDR
//                        bloom bleed (bloom is isotropic and smears bright
//                        glow back across occluder edges).
//         PS_Composite — rays RT → scene RT (additive, ONE+ONE blend).
// (c)2024 Palestar
//-----------------------------------------------------------------------------

//-----------------------------------------------------------------------------
// Constant buffer
//-----------------------------------------------------------------------------

cbuffer CBGodRays : register(b0)
{
    float2  sunUV;              // screen-space sun position [0,1]; valid iff fSunVisible > 0.5
    float   fSunVisible;        // 0 = skip, 1 = render
    float   fDensity;           // step spacing along ray

    float   fWeight;            // per-sample weight
    float   fDecay;             // per-sample attenuation (0.9 - 0.99)
    float   fExposure;          // final output scale
    float   fEclipseStrength;   // PS_Eclipse darken amount; 0=disabled, 1=occluders at sunUV go fully black

    float2  texelSize;          // unused
    float   fSunViewZ;          // sun's view-space Z (world units along camera-forward) — occluder test compares per-sample view-Z against this
    float   fPadCBA;

    float   fProjNear;          // projection near plane, world units
    float   fProjFar;           // projection far plane, world units
    float   fPadCBB;
    float   fPadCBC;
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
// Interleaved gradient noise (Jiménez 2014) — deterministic per-pixel [0,1).
// Used at reduced amplitude to dither sample phase across pixels so the
// sun's sharp edge doesn't produce concentric aliasing rings from
// "N-samples-hit-sun → N-1-samples-hit-sun" transitions as you move across
// the screen.  Half-amplitude keeps dithering effective without producing
// visible pixel-level grain (the mistake was full-amplitude jitter at
// full-res; at quarter-res the upscale smoothed it).
//-----------------------------------------------------------------------------
float ign( float2 p )
{
    return frac( 52.9829189f * frac( dot( p, float2(0.06711056f, 0.00583715f) ) ) );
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
#define GODRAYS_SUN_TOLERANCE_WU  2000.0f

//-----------------------------------------------------------------------------
// PS_GodRays — 96-tap radial blur from this pixel toward the supplied sunUV.
//-----------------------------------------------------------------------------

#define GODRAYS_SAMPLES 96
#define JITTER_AMOUNT   0.5f

float4 PS_GodRays(VS_PP_OUTPUT input) : SV_TARGET
{
    if ( fSunVisible < 0.5f )
        return float4(0, 0, 0, 1);

    // Ray from this pixel's UV back toward sunUV.  Per-step offset is
    // (pixelUV - sunUV) / numSamples * density.
    float2 deltaUV = (input.vUV - sunUV) * (fDensity / (float)GODRAYS_SAMPLES);

    float  jitter = ign( input.vPosition.xy ) * JITTER_AMOUNT;
    float2 uv     = input.vUV - deltaUV * jitter;
    float3 col    = 0.0f;

    // Warm solar tint.  Not sampled from the scene — see loop comment for
    // why scene sampling is unsafe here.
    const float3 sunTint = float3( 1.00f, 0.92f, 0.78f );

    // Emission rate: how sharply emission falls off with distance-to-sun.
    // Lower values = longer rays reaching further across the screen, softer
    // falloff.  Higher values = tighter glow concentrated on the disc.
    // 3.5 gives ~30% emission at 0.33 UV and ~5% at 0.85 UV — rays visibly
    // reach across ~2/3 of the screen before dropping under perceptual
    // threshold against the scene.
    const float EMISSION_RATE = 3.5f;

    [unroll]
    for ( int i = 0; i < GODRAYS_SAMPLES; ++i )
    {
        uv -= deltaUV;

        // Emission source: exponential falloff centred at sunUV.  We do
        // NOT sample the scene RT: any scene-RT-based approach leaks
        // laser / particle FX into the rays, because translucent HDR
        // content writes no depth and so its pixels share the sun's far-
        // plane depth (~1.0) — a spatial + depth gate can't distinguish
        // them from the sun itself.
        //
        // Previously this was a hard smoothstep(0.10, 0.0) disc, which
        // concentrated all contribution in a 10% radius and produced a
        // compact bloom with no radiating streaks.  The wide exponential
        // kernel gives every pixel's march a non-zero contribution all
        // along its path, so streaks reach across the screen and
        // silhouette rays form where occluders interrupt the path.
        float distToSun = length( uv - sunUV );
        float emission  = exp( -distToSun * EMISSION_RATE );

        // Foreground-occluder reject in WORLD UNITS.  Recover view-space
        // Z from the depth buffer and compare against the sun's view-Z
        // (with a tolerance that protects the sun's own rendered pixels
        // — see GODRAYS_SUN_TOLERANCE_WU).  Comparing in view-Z rather
        // than NDC depth is robust at any camera-to-sun distance: NDC
        // depth values cluster within ~1e-7 of each other near the far
        // plane and can't reliably distinguish a far foreground planet
        // from the sun, but their view-Z values can differ by tens of
        // thousands of world units even at large distances.
        float depth = tDepth.SampleLevel( sLinear, uv, 0 ).r;
        float viewZ = ndcDepthToViewZ( depth );
    float sky   = step( fSunViewZ - GODRAYS_SUN_TOLERANCE_WU, viewZ );

        col += emission * sky;
    }

    // Normalize so output is independent of sample count; scale by tint,
    // per-sample weight, and final exposure.  Mitchell-style illum decay
    // is intentionally omitted — it modelled atmospheric attenuation of
    // a scene-RT emitter and added nothing to a procedural source.
    col *= sunTint * fWeight * (1.0f / (float)GODRAYS_SAMPLES);
    return float4( col * fExposure, 1.0f );
}

//-----------------------------------------------------------------------------
// PS_Eclipse — multiplicative darken on the scene RT before the additive ray
// composite.  The PSO uses BLEND ZERO/SRC_COLOR so this shader's output IS
// the multiplier applied to scene RT (DST_new = DST * SRC, output 1.0 = no
// change, 0.0 = fully black).
//
// Why this exists: the additive ray composite produces a bright sun glow,
// and HDR bloom (run after god rays) is an isotropic blur — it spreads the
// glow's brightness OUTWARD into adjacent occluder pixels, which makes
// foreground objects in front of the sun look wash-y instead of like
// silhouettes.  Eclipse pre-darkens the occluder scene pixels so that even
// after bloom bleed, they still read as dark.  Strength scales with local
// glow intensity (matches the PS_GodRays emission kernel) so darkening is
// only meaningful where bloom bleed will actually be a problem.
//
// Sky pixels (depth ≥ sunDepth) are exempt — output stays at 1.0.
//-----------------------------------------------------------------------------

float4 PS_Eclipse(VS_PP_OUTPUT input) : SV_TARGET
{
    if ( fSunVisible < 0.5f )
        return float4( 1, 1, 1, 1 );

    // Same emission kernel as PS_GodRays — keeps darkening localised to where
    // the glow actually appears.
    float dist = length( input.vUV - sunUV );
    float glow = exp( -dist * 3.5f );

    // Occluder iff this pixel is closer than the sun.  Same world-space
    // view-Z comparison as the rays-pass sky reject so the two passes
    // agree on what counts as an occluder.
    float depth    = tDepth.SampleLevel( sLinear, input.vUV, 0 ).r;
    float viewZ    = ndcDepthToViewZ( depth );
    float occluder = 1.0f - step( fSunViewZ - GODRAYS_SUN_TOLERANCE_WU, viewZ );

    // Darken factor in [1 - fEclipseStrength, 1].  At an occluder right on
    // sunUV, scene multiplied by (1 - fEclipseStrength).  At sky, or far
    // from the sun, multiplier ≈ 1 (no visible change).
    float k = occluder * glow * fEclipseStrength;
    float d = 1.0f - k;
    return float4( d, d, d, 1.0f );
}

//-----------------------------------------------------------------------------
// PS_Composite — rays RT → scene RT with ONE+ONE additive blend (PSO side).
//-----------------------------------------------------------------------------

float4 PS_Composite(VS_PP_OUTPUT input) : SV_TARGET
{
    if ( fSunVisible < 0.5f )
        return float4( 0, 0, 0, 1 );

    float3 rays = tSource.Sample( sLinear, input.vUV ).rgb;

    // Destination-depth gate.  PS_GodRays correctly rejects occluded
    // SAMPLES during the march, but a pixel on a foreground occluder
    // (planet, ship hull, station) STILL ends up with a non-zero rays
    // RT value because the march from that pixel passed through clear
    // sky before terminating at sunUV.  Adding that value to the
    // occluder's scene pixel paints rays ON TOP of the foreground,
    // making distant moons "shine" through nearer planets.
    //
    // Gate by destination depth: rays composite onto sky / sun-plane
    // pixels only.  Anything closer than the sun gets zero rays added,
    // matching the foreground-reject logic in the rays-pass kernel.
    float depth = tDepth.SampleLevel( sLinear, input.vUV, 0 ).r;
    float viewZ = ndcDepthToViewZ( depth );
    float sky   = step( fSunViewZ - GODRAYS_SUN_TOLERANCE_WU, viewZ );

    return float4( rays * fExposure * sky, 1.0f );
}

//-----------------------------------------------------------------------------
// Default ps_main (satisfies shader loader)
//-----------------------------------------------------------------------------

float4 ps_main(VS_PP_OUTPUT input) : SV_TARGET
{
    return tSource.Sample(sLinear, input.vUV);
}
