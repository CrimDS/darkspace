/*
	NounStar.cpp
	(c)1999 PaleStar, Richard Lyle
*/


#include "Debug/Assert.h"
#include "resource.h"
#include "NounStar.h"
#include "NounShip.h"
#include "NounPlanet.h"
#include "VerbDestroyShip.h"
#include "GameContext.h"
#include "Render3D/NodeMesh.h"
#include "Render3D/NodeComplexMesh.h"
#include "Render3D/NodeComplexMesh2.h"
#include "Render3D/NodeBoolean.h"
#include "Render3D/NodeSprite.h"
#include "Render3D/NodeGlare.h"

//----------------------------------------------------------------------------

const dword		STAR_UPDATE = TICKS_PER_SECOND * 5;

//----------------------------------------------------------------------------

IMPLEMENT_FACTORY( NounStar, NounBody );
REGISTER_FACTORY_KEY( NounStar, 4145260826753541950LL );

BEGIN_PROPERTY_LIST( NounStar, NounBody )
	ADD_TRANSMIT_PROPERTY( m_Name );
END_PROPERTY_LIST();

NounStar::NounStar() : m_nCheckFactionTick( 0 )
{
	m_nNodeFlags |= NF_AMBIENT|NF_NOSHADOW;
}

//----------------------------------------------------------------------------

void NounStar::render( RenderContext & context, const Matrix33 & frame, const Vector3 & position )
{
	// Submit our world position + radius to the per-frame star list.
	// Two consumers downstream:
	//   - DisplayEffectLimbGlow / CBPerFrame use the CLOSEST submission as
	//     the rim-glow origin and geometry-correct sun direction.
	//   - DisplayEffectLensFlare iterates the top-N submissions and renders
	//     a streak per star, with shape and intensity scaled by apparent
	//     angular size — distant stars produce tiny dim flares, mid-range
	//     stars produce full streaks, close stars collapse.
	// (distance² is cheap to compare against other candidates; no sqrt needed.)
	if ( DisplayDevice * pDisplay = context.display() )
	{
		const Vector3 delta = position - context.position();
		pDisplay->submitSunCandidate( position, radius(), delta.magnitude2() );
	}

	bool occlusion = false;
	if ( Noun::context() != NULL )
	{
		Vector3 positionVS( context.worldToView( position ) );
		if ( positionVS.z > 1.0f )
		{
			// test for occlusion from the viewer position, if blocked don't render the flare
			Vector3 destination( position );
			Vector3 origin( context.position() );
			Vector3 delta( destination - origin );
			float distance = delta.magnitude();

			if ( distance < 25000.0f )
			{
				// check for occlusion
				Array< GameContext::NounCollision > check;
				if ( Noun::context()->proximityCheck( origin, distance, check, CLASS_KEY(NounPlanet) ) )
				{
					for(int i=0;i<check.size();i++)
					{
						Noun * pCheck = check[i].pNoun;
						// planets are the only object that will occlude the lens flare from a star
						if ( WidgetCast<NounPlanet>( pCheck ) )
						{
							// object is close, final check
							Vector3 intersect;
							if ( pCheck->intersect( origin, delta, intersect ) )
							{
								occlusion = true;
								break;
							}
						}
					}
				}
			}
			else 
				occlusion = true;	// star is too far away!
		}
		else
			occlusion = true;	// star is behind the viewer
	}

	// Render the scene tree — mesh renders through the modified NodeBoolean gate.
	// RENDER_FLARE bit (0x1) re-enabled so the legacy NodeFlare lens-flare chain
	// renders.  HDR bloom alone is isotropic and can't produce directional ray
	// streaks, so without NodeFlare the star reads as a smooth halo with no
	// outward extensions.  NodeGlare (full-screen wash) is gated by the same
	// bit but is suppressed per-noun via setIntensity(0,0,0) in postInitialize.
	dword previousBits = context.bits();
	context.setBits( RENDER_FLARE );
	NounBody::render( context, frame, position );
	context.setBits( previousBits );
}

//----------------------------------------------------------------------------

CharString NounStar::displayName(bool a_bAllowTags) const
{
	// TODO: we may want to incorporate some sort of config.ini flag so we
	// can select whether we want this display scheme for singular servers
	CharString sName = name();
	if (serverName() != "")
		sName += CharString().format("\n%s", serverName());

	return sName;
}

NounType NounStar::nounType() const
{
	return TYPE_LANDMARK;
}

bool NounStar::collidable() const
{
	return true;
}

bool NounStar::canOrbit() const
{
	return true;
}

float NounStar::baseSignature() const
{
	return radius() * 1000.0f;
}

//----------------------------------------------------------------------------

const int CHECK_FACTION_TIME = (TICKS_PER_SECOND * 35);

void NounStar::simulate( dword nTick )
{
	if ( isServer() )
	{
		// check which faction/fleet controls this most planets in this star system
		if ( nTick >= m_nCheckFactionTick )
		{
			GameContext * pContext = (GameContext *)context();
			ASSERT( pContext );

			m_nCheckFactionTick = nTick + CHECK_FACTION_TIME;

			// find the top faction in this star system
			Hash< dword, int > factionPlanets;

			int topFactionId = 0;
			int topFactionPlanets = 0;

			for(int i=0;i<m_Planets.size();i++)
			{
				NounPlanet * pPlanet = m_Planets[ i ];

				int nFactionId = pPlanet->factionId();
				if (! factionPlanets.find( nFactionId ).valid() )
					factionPlanets[ nFactionId ] = 0;

				int & nCount = factionPlanets[ nFactionId ];
				if ( ++nCount > topFactionPlanets )
				{
					topFactionId = nFactionId;
					topFactionPlanets = nCount;
				}
			}

			if ( topFactionId > 0 )
			{
				int myTeamId = pContext->factionTeam( topFactionId );
				if ( myTeamId != teamId() )
				{
					const GameContext::Team & team = pContext->team( myTeamId );

					// post global chat messages
					globalChat( CharString().format( "<color;ffffff>NEWS: %s is now under %s control.</color>", name(), team.name.cstr() ) );
					// set the teamId on this star
					setTeamId( myTeamId );
					// force this noun to get resent to all clients..
					resync();
				}
			}
		}
	}

	NounBody::simulate( nTick );
}

void NounStar::collision( Noun * pCollide, const Vector3 & intersect )
{
	if ( WidgetCast<NounShip>( pCollide ) )
	{
		NounShip * pShip = (NounShip *)pCollide;
		if ( pShip->isLocal() && !pShip->isDestroyed() )
		{
			if ( (worldPosition() - pShip->worldPosition()).magnitude() < radius() )
				Verb::Ref( new VerbDestroyShip( pShip, this, true ) );		// ship to close, destroy them with no mercy
		}
	}
}

bool NounStar::postInitialize()
{
	if (! Noun::postInitialize() )
		return false;

	if ( m_NounContext.valid() )
	{
		// pre-load assets..
		Scene * pScene = m_NounContext->scene( false );
		if ( pScene == NULL )
			return false;

		// Modify scene tree so the star mesh always renders at all distances.
		// Remove ungated NodeSprite children that render dark billboards on top.
		if ( pScene->node() )
		{
			BaseNode * pRoot = pScene->node();

			for ( int c = pRoot->childCount() - 1; c >= 0; --c )
			{
				BaseNode * pChild = pRoot->child(c);

				// Make NodeBoolean gates containing meshes always pass
				NodeBoolean * pBool = WidgetCast<NodeBoolean>( pChild );
				if ( pBool )
				{
					std::vector< NodeComplexMesh2 * > boolMeshes2;
					FindNodeClasses<NodeComplexMesh2>( pBool, boolMeshes2 );
					std::vector< NodeComplexMesh * > boolMeshes1;
					FindNodeClasses<NodeComplexMesh>( pBool, boolMeshes1 );
					std::vector< NodeMesh * > boolMeshes0;
					FindNodeClasses<NodeMesh>( pBool, boolMeshes0 );

					if ( boolMeshes2.size() > 0 || boolMeshes1.size() > 0 || boolMeshes0.size() > 0 )
					{
						pBool->setType( NodeBoolean::NOT );
						pBool->setBits( 0 );
						pBool->setDistance( 0.0f, 1000000.0f );
					}
				}

				// Detach ungated NodeSprite children
				if ( WidgetCast<NodeSprite>( pChild ) )
					pRoot->detachNode( c );
			}

			// Suppress the bright white halo by zeroing every NodeSprite's
			// scale anywhere in the star scene tree.  NodeSprite renders an
			// unconditional textured quad (NodeSprite.cpp:59 — no
			// RENDER_FLARE gate, no sm_b… global toggle), so without this
			// the lone sprite per star draws a 100% opaque white halo that
			// occludes the actual mesh.
			//
			// Why setScale(0) and NOT detach: NounContext shares scene
			// assets across every NounStar instance — destructive detach on
			// a shared tree corrupts state for OTHER stars (and other
			// rendering paths reusing the same asset cache), which earlier
			// rendered the entire game black.  Zero-scale is non-
			// destructive: the node still exists, the quad has zero area,
			// no pixels.
			//
			// Idempotent: if the scale is already 0 from a previous
			// NounStar instance running postInit, setScale(0) is a no-op.
			//
			// glares=0, flares=1 (auto-disabled by sm_bFlareEnabled when
			// HDR is on), sprites=0-1 in current assets — sprite is the
			// only remaining halo source.
			std::vector< NodeSprite * > sprites;
			FindNodeClasses<NodeSprite>( pScene->node(), sprites );
			for ( size_t i = 0; i < sprites.size(); ++i )
				sprites[i]->setScale( 0.0f );

			// Suppress NodeGlare (full-screen ADDITIVE wash) but keep
			// NodeFlare (lens-flare ray chain) live.  Both nodes sit
			// under the same RENDER_FLARE-gated NodeBoolean in the asset,
			// so we can't disable Glare via the gate — we zero its
			// intensity instead, which short-circuits NodeGlare::render
			// (alpha clamps to 0, no quad drawn).  Idempotent: re-running
			// postInit on a shared scene asset just re-zeros zero.
			std::vector< NodeGlare * > glares;
			FindNodeClasses<NodeGlare>( pScene->node(), glares );
			for ( size_t i = 0; i < glares.size(); ++i )
				glares[i]->setIntensity( 0.0f, 0.0f, 0.0f );

			TRACE( CharString().format(
				"NounStar postInit: zeroed %d sprite halo(s), %d glare(s)",
				(int)sprites.size(), (int)glares.size() ) );

			// Subdivide-and-spherify any NodeComplexMesh2 sphere geometry in
			// the star scene (same fix as NounPlanet::postInitialize).  Stars
			// are very large on screen so the polygon facets at the
			// silhouette were especially obvious.  Idempotent — instances
			// of the same star type share the mesh asset.
			std::vector< NodeComplexMesh2 * > starMeshes2;
			FindNodeClasses<NodeComplexMesh2>( pScene->node(), starMeshes2 );
			for ( size_t i = 0; i < starMeshes2.size(); ++i )
				starMeshes2[i]->subdivideAndSpherify( 3 );

			// Wire up the procedural star shader (Bin/Shaders/Star.hlsl) on
			// EVERY material of EVERY mesh in the star scene, regardless of
			// node class.  Without this, any NodeMesh / NodeComplexMesh in
			// the scene falls back to the default mesh shader sampling its
			// baked diffuse — which is what produced the "pixelated black
			// blobs dancing on the surface": stale texture content rendered
			// behind/alongside the NodeComplexMesh2 we did override.
			std::vector< NodeComplexMesh * > starMeshes1;
			FindNodeClasses<NodeComplexMesh>( pScene->node(), starMeshes1 );
			std::vector< NodeMesh * > starMeshes0;
			FindNodeClasses<NodeMesh>( pScene->node(), starMeshes0 );

			TRACE( CharString().format(
				"NounStar postInit: meshes2=%d meshes1=%d meshes0=%d",
				(int)starMeshes2.size(), (int)starMeshes1.size(), (int)starMeshes0.size() ) );

			for ( size_t i = 0; i < starMeshes2.size(); ++i )
			{
				for ( int m = 0; m < starMeshes2[i]->materialCount(); ++m )
				{
					Material * pMat = starMeshes2[i]->material( m );
					// Idempotency guard: NounStar::postInitialize fires per
					// star instance, but star scene assets are shared via
					// NounContext.  Re-calling setShader() on an already-
					// configured Material races the render thread because
					// setShader nulls m_Material — caught a Reference null-
					// deref crash in Material::createDevicePrimitives at
					// startup before this guard was added.
					if ( pMat != NULL && CharString( pMat->shader() ) != "Shaders/Star.hlsl" )
					{
						pMat->setShader( "Shaders/Star.hlsl" );
						pMat->setLightEnable( false );
						// NONE blend = opaque + depth-write ON.  See
						// reference_ssao_skip_via_no_depth_write memory note
						// for why we don't use ALPHA here (orbit lines /
						// planets drawn AFTER the star drew on top of it
						// because there was no depth occluding them).
						pMat->setBlending( PrimitiveMaterial::NONE );
						// Force double-sided.  Different star .prt assets
						// have different mesh winding orders.  Single-sided
						// rendering on a reverse-wound asset culls the
						// outward face and draws the inside — visible as
						// "texture rotates opposite the camera" because
						// you're seeing the back of the surface.  With
						// NONE blend (depth-write on) double-sided is
						// safe: depth-test picks whichever face is closer
						// to the camera, which is always the outside of
						// the sphere regardless of winding.
						pMat->setDoubleSided( true );
					}
				}
			}
			for ( size_t i = 0; i < starMeshes1.size(); ++i )
			{
				for ( int m = 0; m < starMeshes1[i]->materialCount(); ++m )
				{
					Material * pMat = starMeshes1[i]->material( m );
					if ( pMat != NULL && CharString( pMat->shader() ) != "Shaders/Star.hlsl" )
					{
						pMat->setShader( "Shaders/Star.hlsl" );
						pMat->setLightEnable( false );
						pMat->setBlending( PrimitiveMaterial::NONE );
						pMat->setDoubleSided( true );
					}
				}
			}
			for ( size_t i = 0; i < starMeshes0.size(); ++i )
			{
				Material * pMat = starMeshes0[i]->material();
				if ( pMat != NULL && CharString( pMat->shader() ) != "Shaders/Star.hlsl" )
				{
					pMat->setShader( "Shaders/Star.hlsl" );
					pMat->setLightEnable( false );
					pMat->setBlending( PrimitiveMaterial::NONE );
					pMat->setDoubleSided( true );
				}
			}
		}

		// adjust hull of stars to be 1/8 the scene size..
		m_Hull = m_Hull *  0.125f;
		m_fRadius = m_Hull.radius();
		m_fRadius2 = m_fRadius * m_fRadius;
	}

	return true;
}

bool NounStar::canShipCollide() const
{
	return true;
}

void NounStar::addPlanet( NounPlanet * pPlanet )
{
	// only add this planet to the array if it's not already registered
	m_Planets.pushUnique( pPlanet );
}

void NounStar::removePlanet( NounPlanet * pPlanet )
{
	// remove this planet from the array
	m_Planets.removeSearch( pPlanet );
}

//----------------------------------------------------------------------------
// EOF
