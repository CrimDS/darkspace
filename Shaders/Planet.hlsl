//-----------------------------------------------------------------------------
// File: Planet.hlsl
// Desc: Planet rendering — spherical UV reprojection, day/night terminator,
//       fresnel limb darkening, sun-side edge glint, polar brightness bias,
//       lightmap (city lights / atmospheric night-side glow), and faint
//       earthshine.
//
//       Wired up by NounPlanet::postInitialize on every NodeComplexMesh2
//       in the planet scene — terrain AND the cloud shell.  Per-pixel
//       alpha (vTex.a * vMatDiffuse.a) is propagated to the output so
//       the cloud shell's existing alpha-blend fade still works.
//       Renders unlit (planet materials have LightEnable=false), so this
//       binds in the passthrough single-draw path in
//       PrimitiveMaterialD3D12.
//
//       Components:
//         1. Spherical UV — authored .prt UVs are chart-islands; reproject
//            from object-space normalized position to (longitude, latitude).
//            Wrap-aware ddx/ddy folds the antimeridian seam into [-0.5, 0.5].
//            Polar cap blend: at the pole, atan2(z, x) is unstable because
//            both n.x and n.z are near zero — tiny precision errors that
//            vary linearly across each mesh triangle become large u-value
//            swings inside each triangle, producing visible wedges of
//            different texture content meeting at the pole.  Mitigated by
//            blending toward a fixed polar-cap sample (u=0.5, v at the
//            polar row, high LOD) as |n.y| → 1.  Same blend applied to the
//            lightmap so its pole doesn't show wedges either.
//         2. Day/night — smoothstep(-0.1, 0.3, NdotL) gives a soft
//            terminator.  Sun direction comes from vSunWorldPos (visible
//            sun's world position) so it agrees with where the sun is
//            actually drawn; falls back to -vSunDir when no sun was
//            submitted (first frame).
//         3. Earthshine — tiny dark-blue tint on the night side so the
//            unlit hemisphere isn't pure black; emulates moonlight +
//            starlight + thermal IR.
//         4. Lightmap — sampled with the same spherical UV when
//            bEnableLightMap.  Faded smoothly so it only contributes on
//            the dark side (city lights wouldn't be visible through full
//            sunlight anyway).
//         5. Polar brightness bias — multiplicative lift in the last
//            ~15° of latitude.  Suggests snow / ice / frost without a
//            colour cast that wouldn't suit non-Earth planets.
//         6. Fresnel limb darkening — gentle lerp from 0.55 (silhouette)
//            to 1.0 (centre) on the lit hemisphere only.  Reads the disc
//            as a sphere at any zoom level.
//         7. Sun-side edge glint — Fresnel pow(1-NdotV, 4) brightening
//            tinted by sun colour.  Two angular weights: sunSideRim
//            kills any contribution past the terminator (dark limb
//            stays clean), sideness=(1 - V·toSun) damps the face-on
//            case where the rim would otherwise wrap the entire disc.
//            Side-on views (most cinematic) keep the full intensity.
//            Replaces the earlier Phong specular which produced an
//            obvious central blob.
//
// (c)2026 Palestar
//-----------------------------------------------------------------------------

#include "Common.hlsli"
#include "ShadowSampling.hlsli"

//-----------------------------------------------------------------------------

struct VS_PLANET_OUTPUT
{
    float4 vPosition    : SV_POSITION;
    float3 vObjPos      : TEXCOORD0;
    float3 vWorldPos    : TEXCOORD1;
    float3 vWorldNormal : TEXCOORD2;
};

VS_PLANET_OUTPUT vs_main(VS_INPUT v)
{
    VS_PLANET_OUTPUT output;

    float4 worldPos  = mul(v.vPosition, mWorld);
    float4 viewPos   = mul(worldPos,    mView);
    output.vPosition = mul(viewPos,     mProj);
    output.vWorldPos = worldPos.xyz;

    output.vObjPos   = v.vPosition.xyz;

    // Compute world-space normal from POSITION rather than reading
    // v.vNormal — same trick as NounStar's vs_main.  The .prt geometry
    // is authored at low poly and runs through subdivideAndSpherify(3)
    // at load time; pre-subdivision authored normals don't agree with
    // the smoothed surface, so reading them leaks visible facet seams
    // through the otherwise-smooth lighting term.  For a sphere centred
    // at object origin the model-space normal IS the unit position.
    float3 nObj          = normalize(v.vPosition.xyz);
    output.vWorldNormal  = normalize(mul(float4(nObj, 0.0f), mWorld).xyz);

    return output;
}

//-----------------------------------------------------------------------------

#define INV_2PI 0.15915494309189535f
#define INV_PI  0.31830988618379067f

float4 ps_main(VS_PLANET_OUTPUT input) : SV_TARGET
{
    // ---- Spherical UV reprojection ----
    float3 nObj = normalize(input.vObjPos);
    float2 uv = float2(
        atan2(nObj.z, nObj.x) * INV_2PI + 0.5f,
        acos(clamp(nObj.y, -1.0f, 1.0f)) * INV_PI );

    float2 dx = ddx(uv);
    float2 dy = ddy(uv);

    // Antimeridian seam: ddx(u) jumps ±1.0 across u=0/u=1.  Fold into
    // [-0.5, 0.5] so SampleGrad picks the right LOD at the seam.
    if (dx.x >  0.5f) dx.x -= 1.0f;
    if (dx.x < -0.5f) dx.x += 1.0f;
    if (dy.x >  0.5f) dy.x -= 1.0f;
    if (dy.x < -0.5f) dy.x += 1.0f;

    // Belt-and-braces derivative clamp for moderate-latitude shimmer.
    // Doesn't fix the polar singularity (that's a UV-VALUE problem, not
    // a derivative problem) — see the polar-cap blend below.
    const float MAX_DUV = 0.05f;
    dx = clamp(dx, -MAX_DUV, MAX_DUV);
    dy = clamp(dy, -MAX_DUV, MAX_DUV);

    // Polar singularity mitigation.  At the pole, n.x and n.z are both
    // near zero, so atan2(z, x) is dominated by floating-point noise.
    // Tiny precision errors that vary linearly across each mesh triangle
    // (because vObjPos is linearly interpolated) become large u-value
    // swings inside each triangle — that's what produces the visible
    // wedge-of-different-texture-content pattern at the pole.
    //
    // No derivative trick can fix this because the UV VALUE itself is
    // unstable.  The fix is to blend toward a stable polar-cap sample
    // as we approach |n.y|=1: pick a fixed (u, v) at the polar row and
    // a high LOD so we sample the averaged polar color.  Smoothstep
    // fade across the last ~10° of latitude hides the transition.
    float poleness = abs(nObj.y);
    float poleFade = smoothstep(0.90f, 0.995f, poleness);
    float  poleV   = nObj.y > 0.0f ? 0.001f : 0.999f;        // just inside polar row
    // float4 (RGBA) so the cloud-shell mesh's per-pixel alpha (which gates
    // where clouds appear vs the transparent gaps between them) makes it
    // through to the output.  Without this, clouds render as opaque white
    // everywhere there's mesh, blocking the planet surface.
    float4 sphericalSample = tDiffuse.SampleGrad(sLinear, uv, dx, dy);
    float4 polarCapSample  = tDiffuse.SampleLevel(sLinear, float2(0.5f, poleV), 7.0f);
    float4 diffuseTexel    = lerp(sphericalSample, polarCapSample, poleFade);

    float3 surface      = bEnableDiffuse ? diffuseTexel.rgb * vMatDiffuse.rgb : vMatDiffuse.rgb;
    float  surfaceAlpha = bEnableDiffuse ? diffuseTexel.a   * vMatDiffuse.a   : vMatDiffuse.a;

    // ---- Polar brightness bias ----
    // Subtle multiplicative lift near the poles (last ~15° of latitude)
    // suggests snow / ice / frost without forcing a colour cast that
    // wouldn't suit non-Earth-like planets.  Just brighter, not whiter.
    float polarBoost = smoothstep(0.85f, 1.0f, poleness) * 0.20f;
    surface *= (1.0f + polarBoost);

    // ---- Sun direction (geometry-correct via visible sun's world pos) ----
    float3 toSun;
    if (vSunWorldPos.w > 0.5f)
    {
        toSun = normalize(vSunWorldPos.xyz - input.vWorldPos);
    }
    else
    {
        float3 sunDirRaw = vSunDir.xyz;
        float  sunDirLen = length(sunDirRaw);
        toSun = (sunDirLen > 1e-3f) ? (-sunDirRaw / sunDirLen) : float3(0, 1, 0);
    }
    float  bSun   = saturate(max(vSunDir.w, vSunWorldPos.w));
    float3 sunRGB = lerp(float3(1, 1, 1), saturate(vSunColor.rgb), bSun);

    float3 N     = normalize(input.vWorldNormal);
    float3 V     = normalize(vCameraPos.xyz - input.vWorldPos);
    float  NdotL = dot(N, toSun);
    float  NdotV = saturate(dot(N, V));

    // ---- Day / night with soft terminator ----
    float  lit    = smoothstep(-0.1f, 0.3f, NdotL);

    // ---- Shadows ----
    // Cascaded shadow map: ships/structures (and other planets if they're
    // within the cascade range around the player focus) write depth into
    // tShadowMap; sampling it here lets their silhouettes fall on the planet
    // surface.
    // Celestial-body ray test (Chunk 4.5): occluder spheres for planets are
    // submitted into vOccluders, so any planet/moon between this point and
    // the sun blocks direct light regardless of cascade coverage.
    // Both factor into `lit`, so a fully-shadowed daytime patch falls back
    // to the night side (earthshine + lightmap) — same character of shadow
    // the rest of the engine uses.
    float fShadowAmount = 1.0f;
    if (bEnableShadowMap)
        fShadowAmount *= calculateLightAmount(input.vWorldPos, input.vPosition.xy);
    if (nNumOccluders > 0)
    {
        // Segment bound: origin → sun.  Without this, a planet BEYOND the
        // sun on the same ray would falsely shadow the surface.
        float fDistToSun = (vSunWorldPos.w > 0.5f)
            ? length(vSunWorldPos.xyz - input.vWorldPos)
            : 1.0e20f;
        fShadowAmount *= celestialSunVisibility(input.vWorldPos, toSun, N, fDistToSun);
    }
    lit *= fShadowAmount;

    float3 dayLit = surface * sunRGB * lit;

    // ---- Fresnel limb darkening ----
    // Real planets dim slightly toward their visible silhouette because
    // surface elements there are at grazing angle to the sun.  Lerp from
    // 0.55 (silhouette) to 1.0 (centre) using a sqrt curve keeps the
    // darkening gentle.  Applied only to dayLit so the night side and
    // earthshine remain unaffected — the limb effect is a *lit-side*
    // phenomenon.
    float limbDark = lerp(0.55f, 1.0f, sqrt(NdotV));
    dayLit *= limbDark;

    // ---- Cinematic sun-side edge glint ----
    // Fresnel-driven brightening that concentrates at the visible
    // silhouette.  pow(1-NdotV, 4) keeps the band tight (~10° from the
    // limb) so the disc body stays clean.
    //
    // Two angular weights:
    //   sunSideRim — bright on the lit limb, zero past the terminator
    //                (no contribution to the unlit hemisphere)
    //   sideness   — full when the sun is to the side relative to the
    //                camera (best cinematic angle); fades to a subtle
    //                base when looking face-on through the planet
    //                toward the sun-behind-camera direction.
    // Without the sideness damp, face-on views get a halo all the way
    // around the disc (because the entire visible silhouette is on the
    // lit hemisphere) — too "8-ball" / too saturated.  Tapering by
    // (1 - V·toSun) keeps the dramatic side-on look while calming the
    // straight-on view.
    float fresnel    = 1.0f - NdotV;
    float rim        = pow(fresnel, 4.0f);
    float sunSideRim = saturate(NdotL * 0.5f + 0.5f);
    float VdotL      = saturate(dot(V, toSun));
    float sideness   = 1.0f - VdotL;
    dayLit          += sunRGB * rim * sunSideRim * (0.245f + 0.84f * sideness);

    // ---- Earthshine on the night side ----
    float3 nightTint = float3(0.015f, 0.030f, 0.060f);
    float3 nightLit  = surface * nightTint;

    float3 baseColor = lerp(nightLit, dayLit, lit);

    // ---- Lightmap (city lights / atmospheric night-side glow) ----
    // Faded by the inverse of the day-night factor so lights only show
    // on the dark side, where they'd be visible against the unlit
    // hemisphere.  Same spherical UV + clamped derivatives so the
    // lightmap matches the diffuse texture's polar handling.
    if (bEnableLightMap)
    {
        // Same polar-cap blend as the diffuse texture so the lightmap's
        // polar region doesn't show its own wedge-of-different-content
        // pattern.  Reuses the poleFade / poleV from above.
        float3 lmSpherical = tLightMap.SampleGrad(sLinear, uv, dx, dy).rgb;
        float3 lmPolar     = tLightMap.SampleLevel(sLinear, float2(0.5f, poleV), 7.0f).rgb;
        float3 lightMapTexel = lerp(lmSpherical, lmPolar, poleFade);
        baseColor += lightMapTexel * (1.0f - lit);
    }

    return float4(baseColor, surfaceAlpha);
}
