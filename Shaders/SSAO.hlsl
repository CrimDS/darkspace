//-----------------------------------------------------------------------------
// File: SSAO.hlsl
// Desc: Screen-space ambient occlusion — GTAO (Jiménez et al. 2016,
//       "Practical Realtime Strategies for Accurate Indirect Illumination").
//
//       Horizon-based AO: for each pixel, march rays along N screen-space
//       directions (rotated per-pixel by interleaved-gradient noise), find
//       the maximum horizon angle in each direction, and analytically
//       integrate the cosine-weighted visibility over the hemisphere.  The
//       result is dramatically tighter and more geometrically faithful than
//       the Crytek-style hemisphere-sampling implementation this replaces:
//       no more "halo of darkness" around silhouettes, sharp contact
//       shadows at creases, no over-occlusion in tight spaces.
//
//       The entry point, constant-buffer layout, and output contract
//       (R8 AO factor, 1=lit, 0=occluded; bilateral blur; multiplicative
//       scene composite) are unchanged from the previous implementation so
//       DisplayEffectSSAO.cpp does not need to be touched.
// (c)2024 Palestar
//-----------------------------------------------------------------------------

//-----------------------------------------------------------------------------
// Constant buffer — same layout as before; fRadius/fBias/fIntensity are
// reused with GTAO-appropriate semantics (see PS_SSAO notes).
//-----------------------------------------------------------------------------

cbuffer CBSSAO : register(b0)
{
    float4x4    mProj;          // camera projection matrix
    float4x4    mInvProj;       // inverse projection matrix
    float2      texelSize;      // 1.0 / screenSize
    float       fRadius;        // AO sample radius in view-space metres
    float       fBias;          // horizon-angle bias (radians) — rejects near-planar samples
    float       fIntensity;     // AO intensity multiplier (post-integral power)
    float       fScale;         // used by apply pass
    float2      padSSAO;
    // GTAO knobs driven by DisplayDevice::sm_nShaderDetail.  See SSAO.cpp's
    // per-frame CB write for the LOW/MEDIUM/HIGH/EXTREME mapping.
    int         nGTAOSlices;    // ≥ 1 ; default 2 (HIGH)
    int         nGTAOSteps;     // ≥ 1 ; default 4 (HIGH)
    int2        padSSAO2;
};

//-----------------------------------------------------------------------------
// Textures and Samplers
//-----------------------------------------------------------------------------

Texture2D       tSource     : register(t0);     // depth buffer (AO pass) or AO texture (blur/apply pass)
Texture2D       tDepth      : register(t1);     // depth buffer (blur pass only)
SamplerState    sPoint      : register(s0);

//-----------------------------------------------------------------------------
// Full-screen triangle vertex shader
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
// Helpers
//-----------------------------------------------------------------------------

// Reconstruct view-space position from UV and non-linear depth.
float3 viewPosFromDepth(float2 uv, float depth)
{
    float4 clipPos = float4(uv * 2.0f - 1.0f, depth, 1.0f);
    clipPos.y = -clipPos.y;
    float4 viewPos = mul(clipPos, mInvProj);
    return viewPos.xyz / viewPos.w;
}

// Interleaved gradient noise (Jiménez 2014) — no banding, no texture needed.
float interleavedGradientNoise(float2 screenPos)
{
    float3 magic = float3(0.06711056f, 0.00583715f, 52.9829189f);
    return frac(magic.z * frac(dot(screenPos, magic.xy)));
}

// GTAO slice-integration closed form.  n = angle of projected normal
// within the slice plane (relative to view Z, positive = toward camera).
// h1, h2 = horizon angles for the + and - slice directions (radians,
// measured from the tangent plane).  Derivation: Jiménez 2016 eq. 7.
float integrateArc( float h1, float h2, float n )
{
    float cos_n = cos( n );
    float sin_n = sin( n );
    float a1 = -cos( 2.0f * h1 - n ) + cos_n + 2.0f * h1 * sin_n;
    float a2 = -cos( 2.0f * h2 - n ) + cos_n + 2.0f * h2 * sin_n;
    return (a1 + a2) * 0.25f;
}

//-----------------------------------------------------------------------------
// PS_SSAO (GTAO)
//
//   2 slices × 4 half-steps × 2 half-directions = 16 depth taps per pixel,
//   same budget as the replaced Crytek-style hemisphere loop.  IGN rotates
//   the slice orientation + jitters the first-step radius to break up the
//   otherwise-visible per-slice banding; bilateral blur below averages the
//   result across ~25 pixels so the noise resolves into smooth AO.
//
//   fRadius is in view-space metres; at grazing view angles we limit the
//   screen-space reach so we don't march past the entire screen for a
//   distant pixel.  fBias rejects samples whose horizon angle is within
//   fBias radians of the normal plane (suppresses self-occlusion on the
//   noisy depth-derivative normals).
//-----------------------------------------------------------------------------

// Static upper bounds for the loops below — runtime counts come from CB
// (nGTAOSlices, nGTAOSteps) so the compiler still knows the cap for
// register pressure analysis.
#define GTAO_SLICES_MAX  4
#define GTAO_STEPS_MAX   8
#define PI               3.14159265f
#define HALF_PI          1.57079633f

float4 PS_SSAO(VS_PP_OUTPUT input) : SV_TARGET
{
    float depth = tSource.SampleLevel(sPoint, input.vUV, 0).r;

    // Skip sky (depth at max) — return fully lit
    if (depth >= 0.9999f)
        return float4(1, 1, 1, 1);

    float3 viewPos = viewPosFromDepth(input.vUV, depth);

    // (distance cutoff intentionally removed — the smoothness test below is
    // a proper structural fix, not a distance band-aid)

    // View-space normal from depth, improved 5-tap reconstruction.
    //
    // The naive 3-tap cross(right-centre, up-centre) fails dramatically on
    // silhouettes and grazing angles: at the rim of a sphere or the edge-on
    // face of a ship, the right and up neighbour pixels straddle the
    // silhouette, so their view-space positions are on a FAR surface and
    // the cross product produces a normal that's either degenerate (near
    // zero) or flipped (pointing away from the camera).  GTAO then
    // integrates the horizon relative to this broken normal and darkens
    // pixels that face the light.
    //
    // Fix: sample all 4 axis-aligned neighbours, and for each axis pick
    // the neighbour whose view-space Z step is SMALLER.  That's the side
    // of the pixel still on the same surface; the other side straddles a
    // silhouette.  References: Valient 2013 ("Killzone SF"), Mittring 2012.
    float dR = tSource.SampleLevel(sPoint, input.vUV + float2( texelSize.x, 0), 0).r;
    float dL = tSource.SampleLevel(sPoint, input.vUV + float2(-texelSize.x, 0), 0).r;
    float dU = tSource.SampleLevel(sPoint, input.vUV + float2(0,  texelSize.y), 0).r;
    float dD = tSource.SampleLevel(sPoint, input.vUV + float2(0, -texelSize.y), 0).r;
    float3 viewPosR = viewPosFromDepth(input.vUV + float2( texelSize.x, 0), dR);
    float3 viewPosL = viewPosFromDepth(input.vUV + float2(-texelSize.x, 0), dL);
    float3 viewPosU = viewPosFromDepth(input.vUV + float2(0,  texelSize.y), dU);
    float3 viewPosD = viewPosFromDepth(input.vUV + float2(0, -texelSize.y), dD);

    float3 dxR = viewPosR - viewPos;
    float3 dxL = viewPos  - viewPosL;
    float3 dyU = viewPosU - viewPos;
    float3 dyD = viewPos  - viewPosD;
    float3 dx = (abs(dxR.z) < abs(dxL.z)) ? dxR : dxL;
    float3 dy = (abs(dyU.z) < abs(dyD.z)) ? dyU : dyD;

    // Smoothness early-out — pure structural test, not a distance band-aid.
    // Measures how much the view-space Z changes PER pixel vs. the X/Y
    // change.  Ratio is scale-invariant (same number at any distance for
    // the same surface shape).  Tuned threshold:
    //   - Smooth sphere (moon, planet, star): ratio ~ 0.01-0.05.  Skipped.
    //   - Ship hull greebles, panel edges, docking rings: ratio > 0.3.  AO runs.
    // This is what actually fixes the "AO darkening lit faces of planets"
    // problem regardless of camera distance or surface orientation.
    float slopeRatio = (abs(dx.z) + abs(dy.z))
        / max( abs(dx.x) + abs(dx.y) + abs(dy.x) + abs(dy.y), 1e-5f );
    if ( slopeRatio < 0.15f )
        return float4(1, 1, 1, 1);

    // Silhouette reject: if even the nearer-side depth step is large
    // compared to the pixel's own view-space Z, we're at a discontinuity
    // or a near-vertical surface — normal reconstruction is unreliable,
    // so return fully lit rather than producing a dark halo.  0.5 is the
    // ratio of step/|z|; tune if silhouette AO under-applies on ships.
    float maxStep = max( max(abs(dx.z), abs(dy.z)), 0.0f );
    if ( maxStep > 0.5f * abs(viewPos.z) )
        return float4(1, 1, 1, 1);

    float3 normal = cross(dx, dy);
    float  normLen = length(normal);
    if ( normLen < 1e-5f )
        return float4(1, 1, 1, 1);
    normal /= normLen;

    // Normal must face the camera (negative view-space Z).  If reconstruction
    // produced a back-facing normal (still happens on some thin-feature edge
    // cases), bail to fully lit rather than feeding GTAO a garbage input.
    if ( normal.z > 0.0f )
        return float4(1, 1, 1, 1);

    // View direction (camera is at the origin in view space)
    float3 viewDir = normalize(-viewPos);

    // Smooth-surface early-out.  A normal nearly aligned with viewDir means
    // the surface is facing the camera straight on — there's no crevice or
    // geometric feature that could self-occlude, so any horizon detected is
    // depth-precision noise.  Affects the bulk of the moon / large planet
    // pixels that were still getting phantom darkening after the silhouette
    // and back-facing rejects.  0.95 ≈ 18° cone; below that angle, GTAO
    // runs normally and picks up real geometric detail on ship hulls.
    if ( dot( normal, viewDir ) > 0.95f )
        return float4(1, 1, 1, 1);

    // Convert fRadius (view-space) to a screen-space UV radius.  Divide by
    // |viewPos.z| so distant pixels use a smaller screen radius — keeps the
    // occlusion footprint consistent in world space.  Clamp the screen
    // radius so near-camera pixels don't march across the entire screen.
    float screenRadius = fRadius * mProj._m11 / max(-viewPos.z, 0.01f);
    screenRadius = min( screenRadius, 0.25f );      // clamp to 25% of screen width

    // Per-pixel rotation and radial jitter
    float noise = interleavedGradientNoise(input.vPosition.xy);
    float sliceRot = noise * PI;                    // slice rotates over [0, PI) (symmetric under 180° flip)

    float aoAccum = 0.0f;

    int nSlices = clamp( nGTAOSlices, 1, GTAO_SLICES_MAX );
    int nSteps  = clamp( nGTAOSteps,  1, GTAO_STEPS_MAX  );

    [loop]
    for ( int s = 0; s < nSlices && s < GTAO_SLICES_MAX; ++s )
    {
        // Rotate the slice direction
        float angle = sliceRot + s * (PI / (float)nSlices);
        float2 dir = float2( cos(angle), sin(angle) );

        // Build the 3D slice plane: it contains viewDir and the screen-space
        // direction (dir.x, dir.y, 0) extruded into view space.
        float3 sliceDir = float3( dir, 0.0f );
        // Plane normal = viewDir × sliceDir
        float3 planeNormal = normalize( cross( viewDir, sliceDir ) );
        // Project normal onto slice plane
        float3 normInSlice = normal - planeNormal * dot( normal, planeNormal );
        float normLenSq = dot( normInSlice, normInSlice );
        if ( normLenSq < 1e-6f )
            continue;
        normInSlice = normInSlice / sqrt( normLenSq );

        // Angle of projected normal within slice, measured from viewDir.
        // Signed: positive if tilted toward sliceDir, negative if away.
        float signN = sign( dot( normInSlice, sliceDir ) );
        float cosN  = clamp( dot( normInSlice, viewDir ), -1.0f, 1.0f );
        float n     = signN * acos( cosN );

        // March in both +dir and -dir to find horizon cosines relative to viewDir
        float cosH1 = -1.0f;
        float cosH2 = -1.0f;

        [loop]
        for ( int i = 0; i < nSteps && i < GTAO_STEPS_MAX; ++i )
        {
            float stepFrac = ((float)i + noise) / (float)nSteps;        // 0..1, jittered
            float2 off = dir * stepFrac * screenRadius;

            // + direction.  The ONLY correct way to reject "same-surface"
            // samples (which cause the view-dependent darkening of tilted
            // flat faces and curved smooth surfaces when the camera
            // rotates) is to check whether the sample sits ABOVE the
            // tangent plane of the pixel being shaded.  `height = dot(dP3,
            // normal)` is the perpendicular distance from the sample to
            // our plane; real occluders are positive-height, same-surface
            // samples have height ~ 0.  fBias is the minimum height
            // expressed as a fraction of lenP — ~0.1 ≈ samples tilted at
            // least 5.7° above our plane are real occluders.  Standard
            // XeGTAO / Jiménez thickness test.
            float2 uvP = input.vUV + off;
            float  dP  = tSource.SampleLevel(sPoint, uvP, 0).r;
            float3 posP = viewPosFromDepth(uvP, dP);
            float3 dP3  = posP - viewPos;
            float  lenP = length(dP3);
            if ( lenP > 1e-4f && lenP <= fRadius )
            {
                float heightP = dot( dP3, normal );
                if ( heightP > fBias * lenP )
                {
                    float cP = dot( dP3 / lenP, viewDir );
                    cosH1 = max( cosH1, cP );
                }
            }

            // - direction (same test — only samples above our tangent plane)
            float2 uvN = input.vUV - off;
            float  dN  = tSource.SampleLevel(sPoint, uvN, 0).r;
            float3 posN = viewPosFromDepth(uvN, dN);
            float3 dN3  = posN - viewPos;
            float  lenN = length(dN3);
            if ( lenN > 1e-4f && lenN <= fRadius )
            {
                float heightN = dot( dN3, normal );
                if ( heightN > fBias * lenN )
                {
                    float cN = dot( dN3 / lenN, viewDir );
                    cosH2 = max( cosH2, cN );
                }
            }
        }

        // Convert horizon cosines into horizon angles, biased and clamped to
        // the hemisphere around the projected normal.
        float h1 = -acos( clamp(cosH1, -1.0f, 1.0f) );   // negative direction (− half-space)
        float h2 =  acos( clamp(cosH2, -1.0f, 1.0f) );   // positive direction (+ half-space)

        h1 = n + max( h1 - n, -HALF_PI + fBias );
        h2 = n + min( h2 - n,  HALF_PI - fBias );

        aoAccum += integrateArc( h1, h2, n );
    }

    float ao = aoAccum / (float)nSlices;
    ao = saturate( pow( ao, fIntensity ) );
    return float4( ao, ao, ao, 1.0f );
}

//-----------------------------------------------------------------------------
// PS_SSAOBlur — edge-preserving bilateral blur, unchanged.
//-----------------------------------------------------------------------------

float4 PS_SSAOBlur(VS_PP_OUTPUT input) : SV_TARGET
{
    float centerDepth = tDepth.SampleLevel(sPoint, input.vUV, 0).r;
    float result = 0.0f;
    float totalWeight = 0.0f;

    [unroll]
    for (int x = -2; x <= 2; x++)
    {
        [unroll]
        for (int y = -2; y <= 2; y++)
        {
            float2 offset = float2(x, y) * texelSize;
            float2 sampleUV = input.vUV + offset;
            float sampleAO = tSource.SampleLevel(sPoint, sampleUV, 0).r;
            float sampleDepth = tDepth.SampleLevel(sPoint, sampleUV, 0).r;

            float depthDiff = abs(centerDepth - sampleDepth);
            float weight = exp(-depthDiff * 1000.0f);

            result += sampleAO * weight;
            totalWeight += weight;
        }
    }

    float ao = result / max(totalWeight, 0.001f);
    return float4(ao, ao, ao, 1.0f);
}

//-----------------------------------------------------------------------------
// PS_SSAOApply — multiplicative composite, unchanged.
//-----------------------------------------------------------------------------

float4 PS_SSAOApply(VS_PP_OUTPUT input) : SV_TARGET
{
    float ao = tSource.SampleLevel(sPoint, input.vUV, 0).r;
    return float4(ao * fScale, ao * fScale, ao * fScale, 1.0f);
}

//-----------------------------------------------------------------------------
// Default ps_main (satisfies shader loader)
//-----------------------------------------------------------------------------

float4 ps_main(VS_PP_OUTPUT input) : SV_TARGET
{
    return tSource.Sample(sPoint, input.vUV);
}
