//-----------------------------------------------------------------------------
// File: Default.hlsl
// Desc: Medusa Uber Shader for DX12.
//       Single-light Phong shader with cascaded shadow mapping, bump mapping,
//       hemisphere ambient, Fresnel rim lighting, and lightmap support.
//       Geometry is rendered once per light.
// (c)2024 Palestar
//-----------------------------------------------------------------------------

#include "Common.hlsli"
#include "ShadowSampling.hlsli"

//-----------------------------------------------------------------------------
// Vertex Shader
//-----------------------------------------------------------------------------

VS_OUTPUT vs_main(VS_INPUT v)
{
    VS_OUTPUT rv;

    rv.vWorldPos    = mul(v.vPosition, mWorld);
    rv.vPosition    = mul(rv.vWorldPos, mView);
    rv.vPosition    = mul(rv.vPosition, mProj);
    rv.vUV          = v.vUV;
    rv.vNormal      = mul(v.vNormal, (float3x3)mWorld);

    // Tangent & binormal only needed for bump mapping
    rv.vTangent  = float3(0, 0, 0);
    rv.vBinormal = float3(0, 0, 0);
    if (bEnableBumpMap)
    {
        float3 c1 = cross(v.vNormal, float3(0.0, 0.0, 1.0));
        float3 c2 = cross(v.vNormal, float3(0.0, 1.0, 0.0));
        float3 tangent = dot(c1, c1) > dot(c2, c2) ? c1 : c2;
        rv.vTangent  = mul(normalize(tangent), (float3x3)mWorld);
        rv.vBinormal = mul(normalize(cross(v.vNormal, tangent)), (float3x3)mWorld);
    }

    // vLightPos unused with CSM — projection done per-pixel in PS
    rv.vLightPos = float4(0, 0, 0, 1);

    return rv;
}

//-----------------------------------------------------------------------------
// Phong lighting with energy-conserving Blinn specular + Fresnel rim
// (sampleShadowCascade / calculateLightAmount / celestialSunVisibility now
// live in ShadowSampling.hlsli so Planet.hlsl can call into them too.)
//-----------------------------------------------------------------------------

float4 applyDiffuseSpecular(float fLightAmount, VS_OUTPUT input)
{
    float4 vPixel = 0.0f;

    float3 lightDir = vLightDirection.xyz;
    if (nLightType == LIGHT_POINT)
    {
        float3 vLightDelta = input.vWorldPos.xyz - vLightPosition.xyz;
        lightDir = normalize(vLightDelta);
        float fLightDistance = length(vLightDelta);
        fLightAmount *= 1.0f / (vAttenuation.x + (vAttenuation.y * fLightDistance));
    }

    // Chunk 4.5 — celestial-body shadow casting.  Ray-test from the lit point
    // toward the light against the submitted occluder spheres.  If anything's
    // in the way, this point is in 3D shadow and gets no direct light (ambient
    // / IBL still fills it).
    //
    // Applies to BOTH directional AND point lights because in DarkSpace the
    // sun is typically authored as a POINT NodeLight in the star's .prt scene
    // tree, not a global directional light.  The test direction is "toward
    // the light source" — for point lights that's -lightDir (we already
    // computed lightDir as surface→light), for directional that's also
    // -lightDir (lightDir = vLightDirection points light→surface).
    if (nNumOccluders > 0 && nLightType != LIGHT_SPOT)
    {
        // Bound the ray test as a SEGMENT (origin → sun) so planets BEYOND
        // the sun on the same ray don't falsely shadow this surface.  Point
        // light: the sun has a real position, use the actual distance.
        // Directional light: light at infinity, no upper bound.
        float fDistToSun = (nLightType == LIGHT_POINT)
            ? length(vLightPosition.xyz - input.vWorldPos.xyz)
            : 1.0e20f;
        fLightAmount *= celestialSunVisibility(input.vWorldPos.xyz, -lightDir, input.vNormal, fDistToSun);
    }

    // Compute NdotL once, derive half-lambert from it
    float fRawNdotL = dot(input.vNormal, -lightDir);
    float NdotL = max(0.0f, fRawNdotL);
    float fHalfLambert = fRawNdotL * 0.5f + 0.5f;
    fHalfLambert *= fHalfLambert;
    float fWrappedDiffuse = fLightAmount * lerp(NdotL, fHalfLambert, 0.3f);

    // Compute view direction once for specular + rim
    float3 viewDir = normalize(vCameraPos - input.vWorldPos.xyz);

    // Direct diffuse contribution.  For lightmapped materials, use the full
    // HDR-aware multiplier (vLightDiffuse can be sun ~2-3× white, lifts
    // dim materials into normal display range).  For un-lightmapped
    // materials we saturate the multiplier — without a lightmap to anchor
    // brightness, HDR sun on warm K'Luth carapace texels (~0.9 orange)
    // pushes the result well past saturation and crushes texture detail.
    // Clamping means lit side = albedo, shadow side = 0 for that subset
    // of materials.
    float3 fLitMul = bEnableLightMap
        ? (vLightDiffuse.xyz * fWrappedDiffuse)
        : saturate(vLightDiffuse.xyz * fWrappedDiffuse);
    if (bEnableDiffuse)
    {
        float4 vTexel = tDiffuse.Sample(sLinear, input.vUV);
        vPixel.xyz += vTexel.xyz * vMatDiffuse.xyz * fLitMul;
        vPixel.xyz += (vTexel.xyz * vMatEmissive.xyz);
        vPixel.w = vTexel.w * vMatDiffuse.w;
    }
    else
    {
        vPixel.xyz += vMatDiffuse.xyz * fLitMul;
        vPixel.xyz += vMatEmissive.xyz;
        vPixel.w = vMatDiffuse.w;
    }

    // Energy-conserving Blinn-Phong specular + Fresnel rim (combined)
    if (NdotL > 0.0f)
    {
        if (fMatSpecularPower > 0.0f)
        {
            float3 h = normalize(viewDir - lightDir);
            float NdotH = saturate(dot(h, input.vNormal));
            float normFactor = (fMatSpecularPower + 8.0f) * 0.039788736f;  // 1/25.13274
            float fSpecularLight = fLightAmount * normFactor * pow(NdotH, fMatSpecularPower);

            float VdotH = saturate(dot(viewDir, h));
            float fFresnel = 0.04f + 0.96f * pow(1.0f - VdotH, 5.0f);

            float3 specContrib = (vMatSpecular.xyz * vLightSpecular.xyz)
                                * fSpecularLight * fFresnel;

            // Cap the FINAL spec colour ONLY for un-lightmapped materials.
            // Lightmapped ships get original full HDR spec (assets were
            // tuned with this in mind).  Un-lightmapped K'Luth carapace
            // would otherwise dump 0.5+ white per channel via spec×Fresnel
            // and produce a chalky pink wash.
            vPixel.xyz += bEnableLightMap ? specContrib : min(specContrib, 0.4f);
        }

        // Fresnel rim — only for lightmapped materials.  On un-lightmapped
        // K'Luth, HDR vLightDiffuse * rim * 0.25 dumped up to 0.25 white per
        // channel onto every oblique-viewed pixel and produced wash on
        // leaf-shaped carapace geometry.  Lightmapped ships keep the rim
        // (intentional silhouette glow effect across the engine).
        if (bEnableLightMap)
        {
            float rim = 1.0f - saturate(dot(viewDir, input.vNormal));
            rim = rim * rim * rim * 0.25f;    // pow(rim, 3) * 0.25
            vPixel.xyz += vLightDiffuse.xyz * rim * fLightAmount * NdotL;
        }
    }

    return vPixel;
}


//-----------------------------------------------------------------------------
// Normal mapping from bump texture
//-----------------------------------------------------------------------------

float3 getBumpedNormal(VS_OUTPUT input)
{
    float3 vBump = fBumpDepth * (tBumpMap.Sample(sLinear, input.vUV).xyz - 0.5f);
    return normalize(input.vNormal + (vBump.x * input.vTangent + vBump.y * input.vBinormal));
}

//-----------------------------------------------------------------------------
// Diffuse irradiance from L=2 Spherical Harmonics (Ramamoorthi 2001).
// vSHCoefs[9] are environment SH coefficients projected onto the L=2 basis
// CPU-side (see DisplayDeviceD3D12::computeDiffuseSH).  This polynomial
// form folds the cosine-convolution constants directly into the basis
// evaluation so the result is already a cosine-weighted irradiance for
// surface normal N — multiply by albedo / vMatAmbient to get the
// directional ambient diffuse term.
//
// Replaces the legacy hemisphere ambient (lerp on world-Y normal) with a
// proper directional fill: nebula colours influence shadow sides per
// direction, sun-fill tints the side facing the sun, etc.
//-----------------------------------------------------------------------------
float3 evalDiffuseSH(float3 N)
{
    const float c1 = 0.429043f;
    const float c2 = 0.511664f;
    const float c3 = 0.743125f;
    const float c4 = 0.886227f;
    const float c5 = 0.247708f;

    float3 r =  c1 * vSHCoefs[8].xyz * (N.x * N.x - N.y * N.y)
             +  c3 * vSHCoefs[6].xyz * (N.z * N.z)
             +  c4 * vSHCoefs[0].xyz
             -  c5 * vSHCoefs[6].xyz
             +  2.0f * c1 * (vSHCoefs[4].xyz * N.x * N.y
                           + vSHCoefs[7].xyz * N.x * N.z
                           + vSHCoefs[5].xyz * N.y * N.z)
             +  2.0f * c2 * (vSHCoefs[3].xyz * N.x
                           + vSHCoefs[1].xyz * N.y
                           + vSHCoefs[2].xyz * N.z);

    return max(r, 0.0f);    // SH can ring negative; clamp before output
}

//-----------------------------------------------------------------------------
// Pixel Shader
//-----------------------------------------------------------------------------

// Guarded so Cloak.hlsl can #include "Default.hlsl" to reuse the helpers
// (applyDiffuseSpecular / evalDiffuseSH / getBumpedNormal) and vs_main
// without colliding on the ps_main entry point.  Cloak.hlsl defines
// CLOAK_OVERRIDE_PS before the include.
#ifndef CLOAK_OVERRIDE_PS
float4 ps_main(VS_OUTPUT input) : SV_TARGET
{
    input.vNormal = normalize(input.vNormal);

    if (bEnableBumpMap)
        input.vNormal = getBumpedNormal(input);

    float fLightAmount = 1.0f;
    if (bEnableShadowMap)
        fLightAmount = calculateLightAmount(input.vWorldPos.xyz, input.vPosition.xy);

    float4 vPixel = applyDiffuseSpecular(fLightAmount, input);

    // Diffuse IBL ambient (Chunk 4) — replaces the legacy hemisphere term
    // (which lerped UNIVERSE_AMBIENT on world-Y normal).  evalDiffuseSH gives
    // a cosine-weighted irradiance from the procedural environment SH that
    // varies per-direction, so shadow-side hulls pick up nebula tint and
    // surfaces facing the sun get a soft warm fill on top of direct lighting.
    if (bEnableAmbient)
    {
        // SH ambient — full HDR irradiance for lightmapped materials
        // (lightmap anchors the visual; SH adds soft directional tint).
        // Scaled to 0.4 for un-lightmapped: SH coefs encode bright HDR
        // sources (sun, nebulae), and on warm K'Luth carapace texels
        // with warm vMatAmbient the product would wash the surface
        // through the env-irradiance term.  Gating on bEnableLightMap
        // keeps lightmapped ships unaffected (they get original SH);
        // un-lightmapped get a soft fill instead of a competing primary.
        float ambientScale = bEnableLightMap ? 1.0f : 0.4f;
        float3 irradiance = evalDiffuseSH(input.vNormal) * ambientScale;

        if (bEnableDiffuse)
        {
            float4 vTexel = tDiffuse.Sample(sLinear, input.vUV);
            vPixel.xyz += vTexel.xyz * vMatAmbient.xyz * irradiance;
        }
        else
        {
            vPixel.xyz += vMatAmbient.xyz * irradiance;
        }
    }

    // Lightmap — additive
    if (bEnableLightMap)
        vPixel.xyz += tLightMap.Sample(sLinear, input.vUV).xyz;

    // Ordered dither to break up DXT-compressed source banding (atmosphere
    // halos, glow sprites, soft alpha gradients).  Same fix that was applied
    // to PassThrough.hlsl/PassThroughL.hlsl for the sun sprite — bring all
    // lit-material sprite output up to the same standard.  See
    // orderedDither4x4 in Common.hlsli.
    float d = orderedDither4x4( input.vPosition.xy );
    vPixel.rgba += d;

    return saturate(vPixel);
}
#endif // CLOAK_OVERRIDE_PS
