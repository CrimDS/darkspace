// DarkSpaceSetup.cpp - modern x64 settings tool for DarkSpace.
//
// Pure Win32, no MFC.  Common Controls v6 manifest for themed (modern)
// look.  Three tab pages: Video / Audio / Options, each implemented as a
// child dialog of the main window; tab switching just toggles visibility.
//
// Settings persist via medusa's Settings class (config.ini, section
// "Client" in Release / "ClientD" in Debug), so the on-disk format and
// the registry-like API match what DarkSpaceClient.exe consumes at
// runtime.

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <commctrl.h>
#include <shlobj.h>

#include <stdio.h>
#include <string.h>

#include "Standard/Settings.h"
#include "Standard/CharString.h"
#include "Standard/Library.h"
#include "Display/DisplayDevice.h"

#include "resource.h"

#pragma comment( lib, "comctl32.lib" )
#pragma comment( lib, "shell32.lib"  )
#pragma comment( lib, "ole32.lib"    )

// Embed Common Controls v6 dependency.  Without this the dialog gets the
// classic Win95-era unthemed look; with it, buttons / combos / sliders
// get the modern themed visuals.
#pragma comment( linker,                                                       \
    "\"/manifestdependency:type='win32' "                                      \
    "name='Microsoft.Windows.Common-Controls' "                                \
    "version='6.0.0.0' processorArchitecture='*' "                             \
    "publicKeyToken='6595b64144ccf1df' language='*'\"" )

// Preload DisplayDeviceD3D12 so its factory self-registers before the
// Video page tries to enumerate display modes via DisplayDevice::create.
// File-scope global → constructor runs at process startup, before WinMain.
#ifdef _DEBUG
Library LIB_DISPLAYD3D12( "DisplayD3D12D.dll" );
#else
Library LIB_DISPLAYD3D12( "DisplayD3D12.dll" );
#endif


// ===========================================================================
// Settings section.  Debug build uses ClientD so dev settings don't stomp
// on the release-build config.ini for the same user.
// ===========================================================================

#ifdef _DEBUG
    static const char * SETTINGS_SECTION = "ClientD";
#else
    static const char * SETTINGS_SECTION = "Client";
#endif


// ===========================================================================
// Globals for the three pages so the OK handler can read their controls.
// ===========================================================================

static HWND  g_hMain    = NULL;
static HWND  g_hTab     = NULL;
static HWND  g_hVideo   = NULL;
static HWND  g_hAudio   = NULL;
static HWND  g_hOptions = NULL;
static HICON g_hIcon    = NULL;


// ===========================================================================
// Helpers
// ===========================================================================

static void SetPercentSlider( HWND hPage, int sliderId, int textId, int value )
{
    SendDlgItemMessage( hPage, sliderId, TBM_SETRANGE, FALSE, MAKELPARAM(0, 100) );
    SendDlgItemMessage( hPage, sliderId, TBM_SETPOS, TRUE, value );
    char buf[16];
    sprintf_s( buf, sizeof(buf), "%d%%", value );
    SetDlgItemTextA( hPage, textId, buf );
}

static int GetSliderValue( HWND hPage, int sliderId )
{
    return (int)SendDlgItemMessage( hPage, sliderId, TBM_GETPOS, 0, 0 );
}

static void UpdatePercentText( HWND hPage, int sliderId, int textId )
{
    int v = GetSliderValue( hPage, sliderId );
    char buf[16];
    sprintf_s( buf, sizeof(buf), "%d%%", v );
    SetDlgItemTextA( hPage, textId, buf );
}

static int ComboAdd( HWND hPage, int id, const char * text )
{
    return (int)SendDlgItemMessageA( hPage, id, CB_ADDSTRING, 0, (LPARAM)text );
}

static void ComboSelectByText( HWND hPage, int id, const char * text )
{
    int n = (int)SendDlgItemMessage( hPage, id, CB_GETCOUNT, 0, 0 );
    for ( int i = 0; i < n; ++i ) {
        char buf[256];
        SendDlgItemMessageA( hPage, id, CB_GETLBTEXT, i, (LPARAM)buf );
        if ( _stricmp( buf, text ) == 0 ) {
            SendDlgItemMessage( hPage, id, CB_SETCURSEL, i, 0 );
            return;
        }
    }
    SendDlgItemMessage( hPage, id, CB_SETCURSEL, 0, 0 );
}

static void ComboGetSelectedText( HWND hPage, int id, char * out, int outSize )
{
    int i = (int)SendDlgItemMessage( hPage, id, CB_GETCURSEL, 0, 0 );
    if ( i < 0 ) {
        out[0] = 0;
        return;
    }
    int len = (int)SendDlgItemMessage( hPage, id, CB_GETLBTEXTLEN, i, 0 );
    if ( len < 0 || len >= outSize ) {
        out[0] = 0;
        return;
    }
    SendDlgItemMessageA( hPage, id, CB_GETLBTEXT, i, (LPARAM)out );
}

static bool BrowseForFolder( HWND hOwner, const char * title, char * outPath )
{
    BROWSEINFOA bi = {};
    bi.hwndOwner    = hOwner;
    bi.pszDisplayName = outPath;
    bi.lpszTitle    = title;
    bi.ulFlags      = BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE;

    LPITEMIDLIST pidl = SHBrowseForFolderA( &bi );
    if ( !pidl )
        return false;

    bool ok = !!SHGetPathFromIDListA( pidl, outPath );

    IMalloc * pMalloc = NULL;
    if ( SUCCEEDED( SHGetMalloc( &pMalloc ) ) ) {
        pMalloc->Free( pidl );
        pMalloc->Release();
    }
    return ok;
}


// ===========================================================================
// VIDEO PAGE
// ===========================================================================

static INT_PTR CALLBACK VideoPageProc( HWND hDlg, UINT msg, WPARAM wp, LPARAM lp )
{
    switch ( msg )
    {
    case WM_INITDIALOG:
    {
        Settings settings( SETTINGS_SECTION );

        // Resolution combo — populated from DisplayDeviceD3D12's mode list.
        DisplayDevice::Ref device = DisplayDevice::create( "DisplayDeviceD3D12" );
        if ( device.valid() ) {
            CharString currentMode = settings.get( "displayMode", "" );
            for ( int i = 0; i < device->modeCount(); ++i ) {
                const DisplayDevice::Mode * pMode = device->mode( i );
                if ( pMode->colorFormat == ColorFormat::INVALID ) continue;
                if ( pMode->screenSize.width < 800 ) continue;
                if ( pMode->screenSize.height < 600 ) continue;
                ComboAdd( hDlg, IDC_VID_RESOLUTION, pMode->modeDescription );
            }
            if ( currentMode.length() > 0 )
                ComboSelectByText( hDlg, IDC_VID_RESOLUTION, currentMode );
            else
                SendDlgItemMessage( hDlg, IDC_VID_RESOLUTION, CB_SETCURSEL, 0, 0 );
        }

        // Auto Configure preset.  Index 0 = no preset (display only); the
        // others apply a bundle of settings on selection.
        ComboAdd( hDlg, IDC_VID_AUTOCONFIG, "(none)" );
        ComboAdd( hDlg, IDC_VID_AUTOCONFIG, "Highest" );
        ComboAdd( hDlg, IDC_VID_AUTOCONFIG, "Fast"    );
        ComboAdd( hDlg, IDC_VID_AUTOCONFIG, "Medium"  );
        ComboAdd( hDlg, IDC_VID_AUTOCONFIG, "Slow"    );
        SendDlgItemMessage( hDlg, IDC_VID_AUTOCONFIG, CB_SETCURSEL, 0, 0 );

        // Detail combos.  EXTREME is only meaningful for shadow/shader —
        // texture and graphics detail bottom out at HIGH:
        //   * textureDetail: LOW=1024 / MEDIUM=2048 / HIGH=4096 cap; the
        //     catch-all in DarkSpaceClient.cpp lands EXTREME on HIGH.
        //   * graphicsDetail: 3-entry enum (LOW/MEDIUM/HIGH), stored as
        //     index, no EXTREME variant.
        //   * shadowDetail: LOW=512 / MEDIUM=1024 / HIGH=2048 / EXTREME=4096
        //   * shaderDetail: LOW/MEDIUM/HIGH/EXTREME tiers all distinct.
        ComboAdd( hDlg, IDC_VID_TEXTUREDETAIL,  "LOW"     );
        ComboAdd( hDlg, IDC_VID_TEXTUREDETAIL,  "MEDIUM"  );
        ComboAdd( hDlg, IDC_VID_TEXTUREDETAIL,  "HIGH"    );
        ComboAdd( hDlg, IDC_VID_GRAPHICSDETAIL, "LOW"     );
        ComboAdd( hDlg, IDC_VID_GRAPHICSDETAIL, "MEDIUM"  );
        ComboAdd( hDlg, IDC_VID_GRAPHICSDETAIL, "HIGH"    );
        const char * tiers4[] = { "LOW", "MEDIUM", "HIGH", "EXTREME" };
        for ( int i = 0; i < 4; ++i ) {
            ComboAdd( hDlg, IDC_VID_SHADOWDETAIL, tiers4[i] );
            ComboAdd( hDlg, IDC_VID_SHADERDETAIL, tiers4[i] );
        }

        ComboSelectByText( hDlg, IDC_VID_TEXTUREDETAIL, settings.get( "textureDetail", "HIGH" ) );
        ComboSelectByText( hDlg, IDC_VID_SHADOWDETAIL,  settings.get( "shadowDetail",  "HIGH" ) );
        ComboSelectByText( hDlg, IDC_VID_SHADERDETAIL,  settings.get( "shaderDetail",  "HIGH" ) );
        SendDlgItemMessage( hDlg, IDC_VID_GRAPHICSDETAIL, CB_SETCURSEL,
            (int)settings.get( "graphicsDetail", (dword)1 ), 0 );

        // AA combo (Off / FXAA / SMAA).  Maps to the FSAA enum strings the
        // engine recognises via DisplayDevice::findFSAA.
        ComboAdd( hDlg, IDC_VID_AA, "Off"  );
        ComboAdd( hDlg, IDC_VID_AA, "FXAA" );
        ComboAdd( hDlg, IDC_VID_AA, "SMAA" );
        CharString fsaa = settings.get( "FSAA", "FSAA_NONE" );
        int aaIdx = 2;
        if      ( strcmp( fsaa, "FSAA_NONE" )        == 0 ) aaIdx = 0;
        else if ( strcmp( fsaa, "FSAA_NONMASKABLE" ) == 0 ) aaIdx = 1;
        SendDlgItemMessage( hDlg, IDC_VID_AA, CB_SETCURSEL, aaIdx, 0 );

        // Checkboxes.
        CheckDlgButton( hDlg, IDC_VID_WINDOWED,       settings.get( "windowed",        (dword)0 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_VID_HDR,            settings.get( "HDR",             (dword)1 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_VID_SPECULAR,       settings.get( "enableSpecular",  (dword)1 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_VID_LIGHTMAPS,      settings.get( "enableLightmap",  (dword)1 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_VID_SHADOWS,        settings.get( "enableShadows",   (dword)1 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_VID_VSYNC,          settings.get( "waitVB",          (dword)0 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_VID_SOFTCURSOR,     settings.get( "softwareCursor",  (dword)0 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_VID_ALPHAFONTS,     settings.get( "alphaFonts",      (dword)1 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_VID_DISABLESHADERS, settings.get( "useFixedFunction",(dword)0 ) ? BST_CHECKED : BST_UNCHECKED );

        // Sliders.
        SetPercentSlider( hDlg, IDC_VID_BLOOM,        IDC_VID_BLOOM_TXT,        (int)settings.get( "bloomScale",      (dword)100 ) );
        SetPercentSlider( hDlg, IDC_VID_SHIPTRAIL,    IDC_VID_SHIPTRAIL_TXT,    (int)settings.get( "shipTrails",      (dword)100 ) );
        SetPercentSlider( hDlg, IDC_VID_MISSILETRAIL, IDC_VID_MISSILETRAIL_TXT, (int)settings.get( "missileTrails",   (dword)100 ) );
        SetPercentSlider( hDlg, IDC_VID_PARTICLES,    IDC_VID_PARTICLES_TXT,    (int)settings.get( "particleEffects", (dword)100 ) );
        return TRUE;
    }

    case WM_HSCROLL:
    {
        int id = GetDlgCtrlID( (HWND)lp );
        switch ( id ) {
        case IDC_VID_BLOOM:        UpdatePercentText( hDlg, IDC_VID_BLOOM,        IDC_VID_BLOOM_TXT        ); break;
        case IDC_VID_SHIPTRAIL:    UpdatePercentText( hDlg, IDC_VID_SHIPTRAIL,    IDC_VID_SHIPTRAIL_TXT    ); break;
        case IDC_VID_MISSILETRAIL: UpdatePercentText( hDlg, IDC_VID_MISSILETRAIL, IDC_VID_MISSILETRAIL_TXT ); break;
        case IDC_VID_PARTICLES:    UpdatePercentText( hDlg, IDC_VID_PARTICLES,    IDC_VID_PARTICLES_TXT    ); break;
        }
        return TRUE;
    }

    case WM_COMMAND:
        if ( HIWORD(wp) == CBN_SELCHANGE && LOWORD(wp) == IDC_VID_AUTOCONFIG ) {
            int sel = (int)SendDlgItemMessage( hDlg, IDC_VID_AUTOCONFIG, CB_GETCURSEL, 0, 0 );
            if ( sel <= 0 ) return TRUE;

            const char * tex = "HIGH";
            const char * gfx = "HIGH";
            const char * shadow = "HIGH";
            const char * shader = "HIGH";
            int trails = 100;
            BOOL hdr = TRUE, specular = TRUE, lightmaps = TRUE;

            switch ( sel ) {
            case 1: // Highest
                shadow = "EXTREME"; shader = "EXTREME";
                break;
            case 2: // Fast
                gfx = "MEDIUM"; trails = 75;
                break;
            case 3: // Medium
                tex = "MEDIUM"; gfx = "MEDIUM"; shadow = "MEDIUM"; shader = "MEDIUM";
                hdr = FALSE; specular = FALSE; trails = 50;
                break;
            case 4: // Slow
                tex = "LOW"; gfx = "LOW"; shadow = "LOW"; shader = "LOW";
                hdr = FALSE; specular = FALSE; lightmaps = FALSE; trails = 25;
                break;
            }

            ComboSelectByText( hDlg, IDC_VID_TEXTUREDETAIL, tex );
            ComboSelectByText( hDlg, IDC_VID_GRAPHICSDETAIL, gfx );
            ComboSelectByText( hDlg, IDC_VID_SHADOWDETAIL, shadow );
            ComboSelectByText( hDlg, IDC_VID_SHADERDETAIL, shader );
            CheckDlgButton( hDlg, IDC_VID_HDR,       hdr       ? BST_CHECKED : BST_UNCHECKED );
            CheckDlgButton( hDlg, IDC_VID_SPECULAR,  specular  ? BST_CHECKED : BST_UNCHECKED );
            CheckDlgButton( hDlg, IDC_VID_LIGHTMAPS, lightmaps ? BST_CHECKED : BST_UNCHECKED );
            SetPercentSlider( hDlg, IDC_VID_BLOOM,        IDC_VID_BLOOM_TXT,        100 );
            SetPercentSlider( hDlg, IDC_VID_SHIPTRAIL,    IDC_VID_SHIPTRAIL_TXT,    trails );
            SetPercentSlider( hDlg, IDC_VID_MISSILETRAIL, IDC_VID_MISSILETRAIL_TXT, trails );
            SetPercentSlider( hDlg, IDC_VID_PARTICLES,    IDC_VID_PARTICLES_TXT,    trails );
        }
        return TRUE;
    }
    return FALSE;
}


// ===========================================================================
// AUDIO PAGE
// ===========================================================================

static INT_PTR CALLBACK AudioPageProc( HWND hDlg, UINT msg, WPARAM wp, LPARAM lp )
{
    switch ( msg )
    {
    case WM_INITDIALOG:
    {
        Settings settings( SETTINGS_SECTION );
        SetPercentSlider( hDlg, IDC_AUD_SFX,   IDC_AUD_SFX_TXT,   (int)settings.get( "sfxVolume",   (dword)100 ) );
        SetPercentSlider( hDlg, IDC_AUD_MUSIC, IDC_AUD_MUSIC_TXT, (int)settings.get( "musicVolume", (dword)100 ) );
        SetDlgItemTextA( hDlg, IDC_AUD_MUSICDIR, settings.get( "music", ".\\Music\\" ) );
        CheckDlgButton( hDlg, IDC_AUD_MUTE,
            settings.get( "MuteOnFocusLoss", (dword)1 ) ? BST_CHECKED : BST_UNCHECKED );
        return TRUE;
    }

    case WM_HSCROLL:
    {
        int id = GetDlgCtrlID( (HWND)lp );
        if ( id == IDC_AUD_SFX   ) UpdatePercentText( hDlg, IDC_AUD_SFX,   IDC_AUD_SFX_TXT );
        if ( id == IDC_AUD_MUSIC ) UpdatePercentText( hDlg, IDC_AUD_MUSIC, IDC_AUD_MUSIC_TXT );
        return TRUE;
    }

    case WM_COMMAND:
        if ( LOWORD(wp) == IDC_AUD_BROWSE && HIWORD(wp) == BN_CLICKED ) {
            char path[MAX_PATH] = "";
            if ( BrowseForFolder( hDlg, "Select the music directory", path ) ) {
                // Match the engine's convention of trailing backslash.
                size_t len = strlen( path );
                if ( len > 0 && path[len-1] != '\\' && len + 1 < sizeof(path) ) {
                    path[len] = '\\';
                    path[len+1] = 0;
                }
                SetDlgItemTextA( hDlg, IDC_AUD_MUSICDIR, path );
            }
            return TRUE;
        }
        return FALSE;
    }
    return FALSE;
}


// ===========================================================================
// OPTIONS PAGE
// ===========================================================================

struct BpsEntry { const char * label; int bps; };
static const BpsEntry s_BpsEntries[] = {
    { "Auto Detect",      0 },
    { "Modem 28.8k",      3 * 1024 },
    { "Modem 56k",        5 * 1024 },
    { "ISDN/DSL",        16 * 1024 },
    { "Cable/T1",        32 * 1024 },
};
static const int s_BpsCount = sizeof(s_BpsEntries) / sizeof(s_BpsEntries[0]);

static INT_PTR CALLBACK OptionsPageProc( HWND hDlg, UINT msg, WPARAM, LPARAM )
{
    switch ( msg )
    {
    case WM_INITDIALOG:
    {
        Settings settings( SETTINGS_SECTION );

        // Connection speed combo with associated bytes/sec ItemData.
        int bpsVal = (int)settings.get( "bps", (dword)0 );
        for ( int i = 0; i < s_BpsCount; ++i ) {
            int item = ComboAdd( hDlg, IDC_OPT_BPS, s_BpsEntries[i].label );
            SendDlgItemMessage( hDlg, IDC_OPT_BPS, CB_SETITEMDATA, item, s_BpsEntries[i].bps );
            if ( s_BpsEntries[i].bps == bpsVal )
                SendDlgItemMessage( hDlg, IDC_OPT_BPS, CB_SETCURSEL, item, 0 );
        }
        if ( SendDlgItemMessage( hDlg, IDC_OPT_BPS, CB_GETCURSEL, 0, 0 ) == CB_ERR )
            SendDlgItemMessage( hDlg, IDC_OPT_BPS, CB_SETCURSEL, 0, 0 );

        // FPS limit combo with quick presets.
        ComboAdd( hDlg, IDC_OPT_FPSLIMIT, "Unlimited" );
        ComboAdd( hDlg, IDC_OPT_FPSLIMIT, "30"  );
        ComboAdd( hDlg, IDC_OPT_FPSLIMIT, "60"  );
        ComboAdd( hDlg, IDC_OPT_FPSLIMIT, "90"  );
        ComboAdd( hDlg, IDC_OPT_FPSLIMIT, "120" );
        dword fps = settings.get( "FPSLimit", (dword)0 );
        int fpsIdx = 0;
        if      ( fps == 30  ) fpsIdx = 1;
        else if ( fps == 60  ) fpsIdx = 2;
        else if ( fps == 90  ) fpsIdx = 3;
        else if ( fps == 120 ) fpsIdx = 4;
        SendDlgItemMessage( hDlg, IDC_OPT_FPSLIMIT, CB_SETCURSEL, fpsIdx, 0 );

        CheckDlgButton( hDlg, IDC_OPT_UDP,            settings.get( "EnableUDP",           (dword)1 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_OPT_YAW,            settings.get( "YawControl",          (dword)1 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_OPT_SHIELDSTATUS,   settings.get( "ShowShieldStatus",    (dword)1 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_OPT_TURNSTATUS,     settings.get( "ShowTurnStatus",      (dword)0 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_OPT_CONTACTS,       settings.get( "ShowContacts",        (dword)0 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_OPT_INVERTBUTTONS,  settings.get( "invertButtons",       (dword)0 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_OPT_RIGHTACTIONS,   settings.get( "disableRightActions", (dword)0 ) ? BST_CHECKED : BST_UNCHECKED );
        CheckDlgButton( hDlg, IDC_OPT_MULTICORE,      settings.get( "ForceMultiCore",      (dword)1 ) ? BST_CHECKED : BST_UNCHECKED );
        return TRUE;
    }
    }
    return FALSE;
}


// ===========================================================================
// Save everything on OK.
// ===========================================================================

static void SaveAllSettings()
{
    Settings settings( SETTINGS_SECTION );

    // -------- Video --------
    if ( g_hVideo ) {
        char buf[256];

        ComboGetSelectedText( g_hVideo, IDC_VID_RESOLUTION, buf, sizeof(buf) );
        if ( buf[0] ) settings.put( "displayMode", buf );

        ComboGetSelectedText( g_hVideo, IDC_VID_TEXTUREDETAIL, buf, sizeof(buf) );
        if ( buf[0] ) settings.put( "textureDetail", buf );

        ComboGetSelectedText( g_hVideo, IDC_VID_SHADOWDETAIL, buf, sizeof(buf) );
        if ( buf[0] ) settings.put( "shadowDetail", buf );

        ComboGetSelectedText( g_hVideo, IDC_VID_SHADERDETAIL, buf, sizeof(buf) );
        if ( buf[0] ) settings.put( "shaderDetail", buf );

        int gfx = (int)SendDlgItemMessage( g_hVideo, IDC_VID_GRAPHICSDETAIL, CB_GETCURSEL, 0, 0 );
        if ( gfx >= 0 && gfx <= 2 )
            settings.put( "graphicsDetail", (dword)gfx );

        // AA → FSAA enum string mapping.  Persist the lowest enum value
        // the engine maps onto AA_SMAA (FSAA_2_SAMPLES); higher values
        // also work but SMAA quality is driven by shaderDetail.
        int aa = (int)SendDlgItemMessage( g_hVideo, IDC_VID_AA, CB_GETCURSEL, 0, 0 );
        const char * fsaa = "FSAA_NONE";
        if      ( aa == 1 ) fsaa = "FSAA_NONMASKABLE";
        else if ( aa == 2 ) fsaa = "FSAA_2_SAMPLES";
        settings.put( "FSAA", fsaa );

        settings.put( "windowed",         (dword)( IsDlgButtonChecked( g_hVideo, IDC_VID_WINDOWED       ) == BST_CHECKED ) );
        settings.put( "HDR",              (dword)( IsDlgButtonChecked( g_hVideo, IDC_VID_HDR            ) == BST_CHECKED ) );
        settings.put( "enableSpecular",   (dword)( IsDlgButtonChecked( g_hVideo, IDC_VID_SPECULAR       ) == BST_CHECKED ) );
        settings.put( "enableLightmap",   (dword)( IsDlgButtonChecked( g_hVideo, IDC_VID_LIGHTMAPS      ) == BST_CHECKED ) );
        settings.put( "enableShadows",    (dword)( IsDlgButtonChecked( g_hVideo, IDC_VID_SHADOWS        ) == BST_CHECKED ) );
        settings.put( "waitVB",           (dword)( IsDlgButtonChecked( g_hVideo, IDC_VID_VSYNC          ) == BST_CHECKED ) );
        settings.put( "softwareCursor",   (dword)( IsDlgButtonChecked( g_hVideo, IDC_VID_SOFTCURSOR     ) == BST_CHECKED ) );
        settings.put( "alphaFonts",       (dword)( IsDlgButtonChecked( g_hVideo, IDC_VID_ALPHAFONTS     ) == BST_CHECKED ) );
        settings.put( "useFixedFunction", (dword)( IsDlgButtonChecked( g_hVideo, IDC_VID_DISABLESHADERS ) == BST_CHECKED ) );

        settings.put( "bloomScale",       (dword)GetSliderValue( g_hVideo, IDC_VID_BLOOM        ) );
        settings.put( "shipTrails",       (dword)GetSliderValue( g_hVideo, IDC_VID_SHIPTRAIL    ) );
        settings.put( "missileTrails",    (dword)GetSliderValue( g_hVideo, IDC_VID_MISSILETRAIL ) );
        settings.put( "particleEffects",  (dword)GetSliderValue( g_hVideo, IDC_VID_PARTICLES    ) );
    }

    // -------- Audio --------
    if ( g_hAudio ) {
        settings.put( "sfxVolume",   (dword)GetSliderValue( g_hAudio, IDC_AUD_SFX   ) );
        settings.put( "musicVolume", (dword)GetSliderValue( g_hAudio, IDC_AUD_MUSIC ) );

        char path[MAX_PATH] = "";
        GetDlgItemTextA( g_hAudio, IDC_AUD_MUSICDIR, path, sizeof(path) );
        if ( path[0] ) settings.put( "music", path );

        settings.put( "MuteOnFocusLoss",
            (dword)( IsDlgButtonChecked( g_hAudio, IDC_AUD_MUTE ) == BST_CHECKED ) );
    }

    // -------- Options --------
    if ( g_hOptions ) {
        int bpsSel = (int)SendDlgItemMessage( g_hOptions, IDC_OPT_BPS, CB_GETCURSEL, 0, 0 );
        if ( bpsSel >= 0 ) {
            int bps = (int)SendDlgItemMessage( g_hOptions, IDC_OPT_BPS, CB_GETITEMDATA, bpsSel, 0 );
            settings.put( "bps", (dword)bps );
        }

        int fpsSel = (int)SendDlgItemMessage( g_hOptions, IDC_OPT_FPSLIMIT, CB_GETCURSEL, 0, 0 );
        dword fps = 0;
        switch ( fpsSel ) {
            case 1: fps =  30; break;
            case 2: fps =  60; break;
            case 3: fps =  90; break;
            case 4: fps = 120; break;
        }
        settings.put( "FPSLimit", fps );

        settings.put( "EnableUDP",            (dword)( IsDlgButtonChecked( g_hOptions, IDC_OPT_UDP            ) == BST_CHECKED ) );
        settings.put( "YawControl",           (dword)( IsDlgButtonChecked( g_hOptions, IDC_OPT_YAW            ) == BST_CHECKED ) );
        settings.put( "ShowShieldStatus",     (dword)( IsDlgButtonChecked( g_hOptions, IDC_OPT_SHIELDSTATUS   ) == BST_CHECKED ) );
        settings.put( "ShowTurnStatus",       (dword)( IsDlgButtonChecked( g_hOptions, IDC_OPT_TURNSTATUS     ) == BST_CHECKED ) );
        settings.put( "ShowContacts",         (dword)( IsDlgButtonChecked( g_hOptions, IDC_OPT_CONTACTS       ) == BST_CHECKED ) );
        settings.put( "invertButtons",        (dword)( IsDlgButtonChecked( g_hOptions, IDC_OPT_INVERTBUTTONS  ) == BST_CHECKED ) );
        settings.put( "disableRightActions",  (dword)( IsDlgButtonChecked( g_hOptions, IDC_OPT_RIGHTACTIONS   ) == BST_CHECKED ) );
        settings.put( "ForceMultiCore",       (dword)( IsDlgButtonChecked( g_hOptions, IDC_OPT_MULTICORE      ) == BST_CHECKED ) );
    }

    // DarkSpaceClient.cpp:312 gates startup on this — must be 3 for the
    // client to consider setup "complete" and skip relaunching us.
    settings.put( "setup", (dword)3 );
}


// ===========================================================================
// Page positioning + tab switching.
// ===========================================================================

static void PositionPage( HWND hPage )
{
    if ( !hPage || !g_hTab ) return;
    RECT rc;
    GetClientRect( g_hTab, &rc );
    TabCtrl_AdjustRect( g_hTab, FALSE, &rc );
    MapWindowPoints( g_hTab, g_hMain, (POINT*)&rc, 2 );
    SetWindowPos( hPage, HWND_TOP,
        rc.left, rc.top,
        rc.right - rc.left, rc.bottom - rc.top,
        SWP_NOZORDER );
}

static void ShowPage( int index )
{
    ShowWindow( g_hVideo,   index == 0 ? SW_SHOW : SW_HIDE );
    ShowWindow( g_hAudio,   index == 1 ? SW_SHOW : SW_HIDE );
    ShowWindow( g_hOptions, index == 2 ? SW_SHOW : SW_HIDE );
}


// ===========================================================================
// MAIN HOST DIALOG
// ===========================================================================

static INT_PTR CALLBACK MainDlgProc( HWND hDlg, UINT msg, WPARAM wp, LPARAM lp )
{
    switch ( msg )
    {
    case WM_INITDIALOG:
    {
        g_hMain = hDlg;
        g_hTab  = GetDlgItem( hDlg, IDC_TAB );

        HINSTANCE hInst = (HINSTANCE)GetWindowLongPtr( hDlg, GWLP_HINSTANCE );

        // Window icon (taskbar + title-bar).
        g_hIcon = LoadIcon( hInst, MAKEINTRESOURCE(IDR_MAINFRAME) );
        if ( g_hIcon ) {
            SendMessage( hDlg, WM_SETICON, ICON_SMALL, (LPARAM)g_hIcon );
            SendMessage( hDlg, WM_SETICON, ICON_BIG,   (LPARAM)g_hIcon );
        }

        // Tab items.
        TCITEMA tie = {};
        tie.mask = TCIF_TEXT;
        tie.pszText = (char*)"Video";   TabCtrl_InsertItem( g_hTab, 0, &tie );
        tie.pszText = (char*)"Audio";   TabCtrl_InsertItem( g_hTab, 1, &tie );
        tie.pszText = (char*)"Options"; TabCtrl_InsertItem( g_hTab, 2, &tie );

        // Create three page dialogs as children of the main dialog.
        // Parent = main (not tab) so the WM_HSCROLL / WM_COMMAND routing
        // works naturally with the page-specific dialog proc handling.
        g_hVideo   = CreateDialogA( hInst, MAKEINTRESOURCEA(IDD_PAGE_VIDEO),   hDlg, VideoPageProc   );
        g_hAudio   = CreateDialogA( hInst, MAKEINTRESOURCEA(IDD_PAGE_AUDIO),   hDlg, AudioPageProc   );
        g_hOptions = CreateDialogA( hInst, MAKEINTRESOURCEA(IDD_PAGE_OPTIONS), hDlg, OptionsPageProc );

        PositionPage( g_hVideo );
        PositionPage( g_hAudio );
        PositionPage( g_hOptions );
        ShowPage( 0 );
        return TRUE;
    }

    case WM_NOTIFY:
    {
        LPNMHDR hdr = (LPNMHDR)lp;
        if ( hdr->idFrom == IDC_TAB && hdr->code == TCN_SELCHANGE ) {
            int sel = TabCtrl_GetCurSel( g_hTab );
            ShowPage( sel );
            return TRUE;
        }
        return FALSE;
    }

    case WM_COMMAND:
        switch ( LOWORD(wp) ) {
        case IDOK:
            SaveAllSettings();
            EndDialog( hDlg, IDOK );
            return TRUE;
        case IDCANCEL:
            EndDialog( hDlg, IDCANCEL );
            return TRUE;
        }
        return FALSE;

    case WM_CLOSE:
        EndDialog( hDlg, IDCANCEL );
        return TRUE;

    case WM_DESTROY:
        if ( g_hIcon ) {
            DestroyIcon( g_hIcon );
            g_hIcon = NULL;
        }
        return TRUE;
    }
    return FALSE;
}


// ===========================================================================
// WinMain
// ===========================================================================

int APIENTRY WinMain( HINSTANCE hInst, HINSTANCE, LPSTR, int )
{
    // Settings writes to "./config.ini" (CWD-relative).  Launched from VS,
    // CWD = project dir, so config.ini lands somewhere surprising.  Force
    // CWD to the EXE's directory so the file always lands next to
    // DarkSpaceSetup.exe — same place DarkSpaceClient expects to find it.
    char exeDir[MAX_PATH];
    if ( GetModuleFileNameA( NULL, exeDir, MAX_PATH ) > 0 ) {
        char * pSlash = strrchr( exeDir, '\\' );
        if ( pSlash ) {
            *pSlash = 0;
            SetCurrentDirectoryA( exeDir );
        }
    }

    INITCOMMONCONTROLSEX icc = { sizeof(icc),
        ICC_TAB_CLASSES | ICC_BAR_CLASSES | ICC_STANDARD_CLASSES };
    InitCommonControlsEx( &icc );

    DialogBoxA( hInst, MAKEINTRESOURCEA(IDD_MAIN), NULL, MainDlgProc );
    return 0;
}
