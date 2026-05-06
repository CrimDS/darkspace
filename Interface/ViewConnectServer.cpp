/*
	ViewConnectServer.cpp
	(c)2000 Palestar, Richard Lyle
*/

#include "Debug/Assert.h"
#include "Debug/Trace.h"
#include "Factory/Broker.h"
#include "Gui3d/InterfaceContext.h"
#include "Render3D/NodeSound.h"
#include "Render3D/NodeLight.h"
#include "DarkSpace/NounStar.h"
#include "Interface/GameDocument.h"
#include "Interface/ViewConnectServer.h"

// Login is sent immediately on first tick (the old PRECACHE_DELAY=5.0f
// cosmetic stall has been removed).  Splash is held at the *end* until the
// Broker pool's pending load count drains and fonts have been warmed, so
// the splash stays up for as long as work is actually happening.

//----------------------------------------------------------------------------

IMPLEMENT_FACTORY( ViewConnectServer, WindowView::View );
REGISTER_FACTORY_KEY( ViewConnectServer, 4137065806977686835 );

// Number of consecutive zero-pending frames required before dismissing the
// splash.  At 60fps this is ~0.5s of confirmed quiet — enough that a worker
// finishing a Material whose deserializer prefetches children gets caught
// (those land within a frame), without padding the experience much.
const int DRAIN_STABLE_THRESHOLD = 30;

ViewConnectServer::ViewConnectServer()
	: m_PreCacheIndex( 0 )
	, m_fPreCacheTime( 0.0f )
	, m_bCacheInitialized( false )
	, m_bLoginPending( false )
	, m_nDrainPeakPending( 0 )
	, m_nDrainStableFrames( 0 )
{
	// Construct your view class
}

//----------------------------------------------------------------------------

void ViewConnectServer::onActivate()
{
	GameDocument * pDoc = (GameDocument *)document();
	ASSERT( pDoc );

	//{{BEGIN_DATA_INIT
	m_pProgress = WidgetCast<WindowBar>( window()->findNode( "Progress" ) );
	m_pStatus = WidgetCast<WindowText>( window()->findNode( "Status" ) );
	//END_DATA_INIT}}

	// called when this view is created
	m_pStatus->setText( CharString().format("Connected to %s...\nLoading Objects...", pDoc->client()->address() ) );
	m_pProgress->setPosition( 0.0f );

	m_bCacheInitialized = false;
	m_bLoginPending = false;
	m_fPreCacheTime = 0.0f;
	m_nDrainPeakPending = 0;
	m_nDrainStableFrames = 0;
}

void ViewConnectServer::onDeactivate()
{}

void ViewConnectServer::onUpdate( float t )
{
	GameDocument * pDoc = (GameDocument *)document();
	ASSERT( pDoc );
	GameClient * pClient = pDoc->client();
	ASSERT( pClient );

	if (! pClient->connected() )
	{
		pDoc->setGameState( GameDocument::GS_DISCONNECTED );
		return;
	}

	// State machine, advanced once per frame:
	//   1. send login (immediately on first tick)
	//   2. wait for login to complete (server replies with CONTEXT_INIT)
	//   3. build precache list (one per unique NounContext)
	//   4. render-trigger one item per frame to fan out prefetched loads
	//   5. wait for the Broker pool to drain (no queued / no active loads)
	//   6. transition to GS_MAIN
	if (! pClient->loggedIn() )
	{
		if (! m_bLoginPending )
		{
			// send login message now..
			pClient->login( pDoc->sessionId() );
			m_bLoginPending = true;
		}
	}
	else if (! m_bCacheInitialized )
	{
		GameContext * pContext = pDoc->context();
		ASSERT( pContext );

		m_PreCache.release();
		m_PreCacheIndex = 0;

		// Precache one instance per unique NounContext across the whole zone
		// graph.  Without this, ships/structures/etc fire their first-render
		// PSO/texture work after splash dismiss, producing a multi-second
		// hitch on entry.  Deduping by NounContext::key keeps the list
		// bounded to unique visual templates regardless of instance count.
		SortedArray< WidgetKey > cacheOnce;
		for(int z=0;z<pContext->zoneCount();z++)
		{
			NodeZone * pRoot = pContext->zone( z );
			for(int i=0;i<pRoot->childCount();i++)
			{
				Noun * pNoun = WidgetCast<Noun>( pRoot->child(i) );
				if ( pNoun == NULL )
					continue;

				NounContext * pNounContext = pNoun->nounContext();
				if ( pNounContext == NULL )
					continue;
				if ( cacheOnce.find( pNounContext->key() ) >= 0 )
					continue;
				cacheOnce.insert( pNounContext->key() );

				m_PreCache.push( pNoun );
			}
		}

		if ( m_PreCache.size() > 0 )
			m_bCacheInitialized = true;
	}
	else if ( m_PreCacheIndex < m_PreCache.size() )
	{
		BaseNode * pLoad = m_PreCache[ m_PreCacheIndex++ ];
		ASSERT( pLoad );

		// Reserve the second half of the progress bar for the drain wait —
		// this phase only fills it to 0.5 so the user sees continued movement
		// while the pool finishes outstanding loads.
		m_pProgress->setPosition( 0.5f * float( m_PreCacheIndex ) / m_PreCache.size() );

		// disable sound nodes
		NodeSound::sm_bDisable = true;
		NodeLight::sm_bDisable = true;

		DisplayDevice * pDisplay = context()->display();
		ASSERT( pDisplay );

		// create a render context
		RenderContext renderContext;
		renderContext.setDisplay( pDisplay );
		renderContext.setAudio( context()->audio() );
		renderContext.setProjection( RectInt( 0, 0, 100, 100 ), PI / 4, 1.0f, 32768.0f );
		renderContext.setPosition( Vector3( 0.0f, 0.0f, -100.0f ) );
		renderContext.beginScene();
		pLoad->render( renderContext, Matrix33::IDENTITY, Vector3::ZERO );
		// endScene() (not abortScene) so primitives ACTUALLY submit to the
		// GPU; otherwise shader binds + PSO creates don't happen until the
		// first real frame after splash dismiss, landing the compile stall
		// on the player.  100x100 viewport stays invisible because the
		// full-screen splash overdraws it later in the same frame.
		renderContext.endScene();

		// renable sound nodes
		NodeSound::sm_bDisable = false;
		NodeLight::sm_bDisable = false;
	}
	else
	{
		// All universe-object renders dispatched; their dep trees are still
		// being chewed through by the worker pool.  Hold the splash until the
		// pool drains AND has stayed drained for DRAIN_STABLE_THRESHOLD
		// consecutive frames — pendingLoadCount can momentarily hit zero
		// between worker bursts when a Material finishes deserializing and is
		// about to queue its children, and we don't want to fall through that
		// transient.  Frame-based threshold rather than time-based so it
		// scales with the actual game loop cadence.
		int pending = Broker::pendingLoadCount();

		if ( pending > 0 )
		{
			// Reset stability counter; we're not drained.
			m_nDrainStableFrames = 0;

			if ( pending > m_nDrainPeakPending )
				m_nDrainPeakPending = pending;

			// Progress bar fills 0.5 → 1.0 over the drain phase.  Use the
			// monotonic peak so the bar never goes backwards when new loads
			// get prefetched mid-drain.
			if ( m_nDrainPeakPending > 0 )
			{
				float drainProgress = 1.0f - ( float(pending) / float(m_nDrainPeakPending) );
				m_pProgress->setPosition( 0.5f + 0.5f * drainProgress );
			}

			m_pStatus->setText( CharString().format(
				"Connected to %s...\nLoading Objects... (%d remaining)",
				pDoc->client()->address(), pending ) );
		}
		else if ( ++m_nDrainStableFrames < DRAIN_STABLE_THRESHOLD )
		{
			// Drained but not yet stable.  Keep the splash up; let the
			// progress bar sit at the top and update status to show we're
			// finalizing.  Workers may still be doing wrap-up that hasn't
			// re-queued anything (shader compile on first real material use,
			// etc.) — give them time to fire and get caught by either
			// pending>0 again or by elapsing the threshold.
			m_pProgress->setPosition( 1.0f );
			m_pStatus->setText( CharString().format(
				"Connected to %s...\nFinalizing... (%d/%d)",
				pDoc->client()->address(),
				m_nDrainStableFrames, DRAIN_STABLE_THRESHOLD ) );
		}
		else
		{
			m_pProgress->setPosition( 1.0f );

			if ( pDoc->isConnected() )
				pDoc->setGameState( GameDocument::GS_MAIN );
			else
				pDoc->setGameState( GameDocument::GS_DISCONNECTED );

			// release the array
			m_PreCache.release();
		}
	}
}

bool ViewConnectServer::onMessage( const Message & msg )
{
	//{{BEGIN_MSG_MAP
	//END_MSG_MAP}}

	switch( msg.message )
	{
	case HM_KEYDOWN:
		switch( msg.wparam )
		{
		case HK_ESCAPE:
			// abort return to select server screen
			((GameDocument *)document())->client()->close();
			((GameDocument *)document())->setGameState( GameDocument::GS_LOBBY );
			return true;
		case HK_SPACE:
			// skip precache, and jump to main screen
			//if ( ((GameDocument *)document())->client()->loggedIn() )
			//{
			//	((GameDocument *)document())->setScene( "Main" );
			//	m_PreCache.release();
			//}
			return true;
		}
	}

	return false;
}

void ViewConnectServer::onDocumentUpdate()
{
	// document data has changed, update this view if needed
}

//----------------------------------------------------------------------------


