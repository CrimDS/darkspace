//-----------------------------------------------------------------------------
// File: PBR.hlsl
// Desc: Metal-rough PBR shader.  Cook-Torrance GGX-Smith direct lighting +
//       Fresnel-Schlick (with multi-scatter compensation in IBL), diffuse
//       IBL via existing L=2 SH from CBPerFrame, specular IBL via
//       prefiltered env cube + split-sum BRDF LUT (Phase 3 — until those
//       textures are baked, the specular IBL term zeroes out and the
//       shader behaves as direct + diffuse IBL).
//
//       Bound by Material when m_sShader == "PBR.hlsl" (set either
//       explicitly by an artist or auto-promoted in createResource() when
//       an ORM or NORMAL texture is present).  Legacy materials (m_sShader
//       empty) bind Default.hlsl and never touch this file.
//
//       Per-light pass: renderer issues N draws for N lights, additively
//       blending after the first.  bEnableAmbient is set only on the first
//       pass so indirect lighting doesn't double-count.
// (c)2026 Palestar
//-----------------------------------------------------------------------------

#include "Common.hlsli"
#include "ShadowSampling.hlsli"
#include "PBRCommon.hlsli"

//-----------------------------------------------------------------------------
// Vertex Shader — identical to Default.hlsl's vs_main minus the bump
// tangent reconstruction.  PBR reconstructs the tangent frame from screen-
// space derivatives in the PS, so the VS doesn't need to compute it.
//-----------------------------------------------------------------------------
VS_OUTPUT vs_main( VS_INPUT v )
{
    VS_OUTPUT rv;

    rv.vWorldPos = mul( v.vPosition, mWorld );
    rv.vPosition = mul( rv.vWorldPos, mView );
    rv.vPosition = mul( rv.vPosition, mProj );
    rv.vUV       = v.vUV;
    rv.vNormal   = mul( v.vNormal, (float3x3)mWorld );
    rv.vTangent  = float3( 0.0f, 0.0f, 0.0f );  // unused
    rv.vBinormal = float3( 0.0f, 0.0f, 0.0f );  // unused
    rv.vLightPos = float4( 0.0f, 0.0f, 0.0f, 1.0f );

    return rv;
}

//-----------------------------------------------------------------------------
// Pixel Shader
//-----------------------------------------------------------------------------
float4 ps_main( VS_OUTPUT input ) : SV_TARGET
{
    //-------------------------------------------------------------------------
    // 1) Material inputs
    //-------------------------------------------------------------------------

    // Base colour (sRGB-decoded by the SRV view when the asset is a
    // perceptual-colour texture; vMatDiffuse is already linear from
    // PrimitiveMaterialD3D12::makeShaderFloat4).
    float3 baseColor = vMatDiffuse.rgb;
    float  alpha     = vMatDiffuse.a;
    if ( bEnableDiffuse )
    {
        float4 vTexel = tDiffuse.Sample( sLinear, input.vUV );
        baseColor *= vTexel.rgb;
        alpha     *= vTexel.a;
    }

    // PBR scalars.  When an ORM texture is present (Unreal convention:
    // R=AO, G=Roughness, B=Metallic), the texture drives the surface
    // directly — top-level scalars are ignored.  When no ORM texture
    // is bound, the top-level scalars are used uniformly across the
    // material.  This matches Unreal/glTF "texture takes over when
    // present" semantics; a multiply-mode with non-1.0 defaults would
    // silently zero out metallic when an artist authored an ORM with
    // metallic=1 but didn't notice the default m_Metallic=0 scalar.
    float roughness, metallic, ao;
    if ( bEnableORMMap )
    {
        float3 orm = tORMMap.Sample( sLinear, input.vUV ).rgb;
        ao        = orm.r;
        roughness = orm.g;
        metallic  = orm.b;
    }
    else
    {
        roughness = fMatRoughness;
        metallic  = fMatMetallic;
        ao        = fMatAO;
    }

    //-------------------------------------------------------------------------
    // 2) Normal mapping.  NORMALMAP (t4) takes priority — proper tangent-
    //    space PBR normal.  BUMPMAP (t2) is a legacy fallback so materials
    //    promoted from Default.hlsl don't lose their surface detail before
    //    an artist authors a proper normal map.  Both go through the same
    //    derivative-TBN reconstruction; only the texture decode differs.
    //-------------------------------------------------------------------------
    float3 N = normalize( input.vNormal );
    if ( bEnableNormalMap )
    {
        float3 nTS = tNormalMap.Sample( sLinear, input.vUV ).xyz * 2.0f - 1.0f;
        // Y-axis convention: OpenGL (+Y up, Substance default) vs DirectX
        // (-Y).  Per-texture flag — set via the NORMALMAP texture's
        // Params[0] in Resourcer.  Without the flip, a DX-convention
        // normal map looks "inverted" — recessed panel lines appear
        // raised and vice versa.
        if ( bFlipNormalY )
            nTS.y = -nTS.y;
        N = perturbNormalDerivative( N, input.vWorldPos.xyz, input.vUV, nTS );
    }
    else if ( bEnableBumpMap )
    {
        // Heightfield decode.  Only the X and Y channels of (sample - 0.5)
        // carry slope information; the Z channel of a grayscale heightmap
        // is identical to the others and shouldn't perturb the surface
        // normal's own contribution.  Build an explicit tangent-space
        // vector with Z=1 so the TBN application reduces to:
        //     N' ≈ T·bump.x + B·bump.y + N·1   (Default.hlsl's intent)
        // rather than letting bump.z attenuate N.
        float3 bump = fBumpDepth * ( tBumpMap.Sample( sLinear, input.vUV ).xyz - 0.5f );
        float3 nTS = float3( bump.x, bump.y, 1.0f );
        N = perturbNormalDerivative( N, input.vWorldPos.xyz, input.vUV, nTS );
    }

    // Vlachos specular AA — pulls roughness up to absorb screen-space
    // normal variance so high-frequency normal maps don't sparkle on
    // distant geometry.
    roughness = adjustRoughnessForSpecularAA( roughness, N );
    roughness = max( roughness, PBR_MIN_ROUGHNESS );

    // Burley α = roughness².  distributionGGX / geometrySmithCorrelated
    // square internally, so we pass α (not α²) to both.  Named alphaG to
    // avoid shadowing the diffuse-alpha (opacity) variable declared above.
    float alphaG = roughness * roughness;

    //-------------------------------------------------------------------------
    // 3) View direction & F0
    //-------------------------------------------------------------------------
    float3 V     = normalize( vCameraPos - input.vWorldPos.xyz );
    float  NdotV = saturate( dot( N, V ) );

    // Dielectric F0 ≈ 0.04; metallic F0 = baseColor.  Energy-conservation
    // for metals: no diffuse contribution (kD scaled by 1-metallic).
    float3 F0 = lerp( float3( 0.04f, 0.04f, 0.04f ), baseColor, metallic );

    //-------------------------------------------------------------------------
    // 4) Direct lighting (one light per draw; the renderer issues N draws
    //    additively for N lights — see PrimitiveMaterialD3D12::execute).
    //-------------------------------------------------------------------------
    float fLightAmount = 1.0f;
    if ( bEnableShadowMap )
        fLightAmount = calculateLightAmount( input.vWorldPos.xyz, input.vPosition.xy );

    float3 lightDir = vLightDirection.xyz;
    if ( nLightType == LIGHT_POINT )
    {
        float3 vLightDelta = input.vWorldPos.xyz - vLightPosition.xyz;
        lightDir = normalize( vLightDelta );
        float fLightDistance = length( vLightDelta );
        fLightAmount *= 1.0f / ( vAttenuation.x + ( vAttenuation.y * fLightDistance ) );
    }

    // Celestial-body sun shadow (same path as Default.hlsl Chunk 4.5).
    if ( nNumOccluders > 0 && nLightType != LIGHT_SPOT )
    {
        float fDistToSun = ( nLightType == LIGHT_POINT )
            ? length( vLightPosition.xyz - input.vWorldPos.xyz )
            : 1.0e20f;
        fLightAmount *= celestialSunVisibility( input.vWorldPos.xyz, -lightDir, N, fDistToSun );
    }

    // Direction to light (light→surface convention has vLightDirection
    // pointing AWAY from the light, so L = -lightDir).
    float3 L = -lightDir;
    float3 H = normalize( L + V );

    float NdotL = saturate( dot( N, L ) );
    float NdotH = saturate( dot( N, H ) );
    float VdotH = saturate( dot( V, H ) );

    // Cook-Torrance: spec = D * V * F.  V here is the correlated Smith
    // visibility term which already folds in 1/(4*NdotV*NdotL), so no
    // extra denominator.
    float  D  = distributionGGX( NdotH, alphaG );
    float  Vt = geometrySmithCorrelated( NdotV, NdotL, alphaG );
    float3 F  = fresnelSchlick( VdotH, F0 );

    float3 specular = D * Vt * F;

    // Diffuse: Lambertian, scaled by (1-F) for energy conservation and
    // (1-metallic) so metals have no diffuse term.
    //
    // Note: NO 1/PI division here.  Default.hlsl convention also omits it;
    // vLightDiffuse is tuned to deliver the expected visual contribution
    // without an explicit PI factor.  Keeping this convention so a PBR
    // material in the same scene as a Default-bound material doesn't look
    // dramatically dimmer.
    float3 kD       = ( 1.0f - F ) * ( 1.0f - metallic );
    float3 diffuse  = kD * baseColor;

    float3 directLight = ( diffuse + specular ) * vLightDiffuse.rgb * NdotL * fLightAmount;

    //-------------------------------------------------------------------------
    // 5) Indirect — diffuse IBL (Phase 2) + specular IBL (Phase 3 placeholder).
    //    Gated by bEnableAmbient so only the first per-light pass adds it.
    //-------------------------------------------------------------------------
    float3 indirectDiffuse  = float3( 0.0f, 0.0f, 0.0f );
    float3 indirectSpecular = float3( 0.0f, 0.0f, 0.0f );

    if ( bEnableAmbient )
    {
        // Roughness-aware Fresnel for IBL energy conservation.  Use NdotV
        // (not VdotH like the direct-light path) because the "view angle"
        // for the IBL hemisphere is the surface-to-camera angle, not the
        // half-vector against a specific light.  Karis 2013 / Lagarde 2011.
        float3 kS_ibl = fresnelSchlickRoughness( NdotV, F0, roughness );

        // Diffuse IBL — reuse the procedural-environment SH baked in
        // DisplayDeviceD3D12::computeDiffuseSH.  Cosine-weighted
        // irradiance already; modulate by base colour, ao, and the
        // energy NOT lost to specular reflection: kD = (1-kS)(1-metallic).
        // Without the (1-kS) factor, rough dielectrics double-count the
        // Fresnel-reflected energy as both diffuse and specular.
        float3 kD_ibl = ( 1.0f - kS_ibl ) * ( 1.0f - metallic );
        float3 irradiance = evalDiffuseSH_PBR( N );
        indirectDiffuse = kD_ibl * irradiance * baseColor * ao;

        // Specular IBL — split-sum (Karis 2013) with multi-scatter
        // compensation (Fdez-Aguera 2019).  Gated on bEnableSpecIBL,
        // which is set CPU-side only when the device-owned prefiltered
        // cube and BRDF LUT are baked and copied into the material's
        // t5/t6 slots.  When false, indirect specular stays at zero —
        // PBR materials degrade gracefully to direct+diffuse-IBL.
        if ( bEnableSpecIBL )
        {
            float3 R = reflect( -V, N );
            // 5 mips: 0 = mirror, 4 = fully rough.  Linear mapping is the
            // standard split-sum convention; trilinear sampling between
            // mips gives the smooth roughness lerp.
            float mip = roughness * 4.0f;
            float3 prefiltered = tEnvCube.SampleLevel( sLinear, R, mip ).rgb;

            // BRDF LUT is X=NdotV, Y=roughness; rg = (E, F) split-sum
            // components.  Use roughness (not the squared α) here —
            // that's how the LUT was baked CPU-side.
            float2 brdf = tBRDFLUT.SampleLevel( sLinear, float2( NdotV, roughness ), 0 ).rg;

            indirectSpecular = prefiltered * multiScatterIBL( F0, brdf ) * ao;
        }
    }

    //-------------------------------------------------------------------------
    // 6) Compose
    //-------------------------------------------------------------------------
    float3 color = directLight + indirectDiffuse + indirectSpecular;

    // Emissive — same convention as Default.hlsl (modulated by diffuse
    // texel when a diffuse map is bound).
    if ( bEnableDiffuse )
        color += tDiffuse.Sample( sLinear, input.vUV ).rgb * vMatEmissive.rgb;
    else
        color += vMatEmissive.rgb;

    // Lightmap — additive, same convention as Default.hlsl.  Carries
    // baked rim/glint info that artists tuned pre-PBR to anchor the
    // ship's look; preserving it lets a material promoted to PBR keep
    // the artist's intent until they hand-author a proper PBR lighting
    // setup.  Layered on top of the PBR direct+indirect pass, not
    // instead of it.
    if ( bEnableLightMap )
        color += tLightMap.Sample( sLinear, input.vUV ).rgb;

    // Ordered dither — same screen-space pattern Default.hlsl uses to
    // break compressed-texture banding on translucent gradients.
    color += orderedDither4x4( input.vPosition.xy );

    return saturate( float4( color, alpha ) );
}
