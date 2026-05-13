// DarkSpaceSetup resource IDs.
// Pure Win32 rewrite — no MFC, no ClassWizard.  IDs are organized by page
// for readability: 100-block = dialogs, 1000-block = main host, 1100-block
// = Video, 1200 = Audio, 1300 = Options.

#pragma once

// Dialog templates
#define IDD_MAIN                        100
#define IDD_PAGE_VIDEO                  101
#define IDD_PAGE_AUDIO                  102
#define IDD_PAGE_OPTIONS                103

// Icon
#define IDR_MAINFRAME                   200

// Main host
#define IDC_TAB                         1000

// Video page
#define IDC_VID_RESOLUTION              1100
#define IDC_VID_AUTOCONFIG              1101
#define IDC_VID_WINDOWED                1102
#define IDC_VID_HDR                     1103
#define IDC_VID_SPECULAR                1104
#define IDC_VID_LIGHTMAPS               1105
#define IDC_VID_SHADOWS                 1106
#define IDC_VID_VSYNC                   1107
#define IDC_VID_SOFTCURSOR              1108
#define IDC_VID_ALPHAFONTS              1109
#define IDC_VID_DISABLESHADERS          1110
#define IDC_VID_TEXTUREDETAIL           1111
#define IDC_VID_GRAPHICSDETAIL          1112
#define IDC_VID_SHADOWDETAIL            1113
#define IDC_VID_SHADERDETAIL            1114
#define IDC_VID_AA                      1115
#define IDC_VID_BLOOM                   1116
#define IDC_VID_BLOOM_TXT               1117
#define IDC_VID_SHIPTRAIL               1118
#define IDC_VID_SHIPTRAIL_TXT           1119
#define IDC_VID_MISSILETRAIL            1120
#define IDC_VID_MISSILETRAIL_TXT        1121
#define IDC_VID_PARTICLES               1122
#define IDC_VID_PARTICLES_TXT           1123

// Audio page
#define IDC_AUD_SFX                     1200
#define IDC_AUD_SFX_TXT                 1201
#define IDC_AUD_MUSIC                   1202
#define IDC_AUD_MUSIC_TXT               1203
#define IDC_AUD_MUSICDIR                1204
#define IDC_AUD_BROWSE                  1205
#define IDC_AUD_MUTE                    1206

// Options page
#define IDC_OPT_BPS                     1300
#define IDC_OPT_UDP                     1301
#define IDC_OPT_YAW                     1302
#define IDC_OPT_SHIELDSTATUS            1303
#define IDC_OPT_TURNSTATUS              1304
#define IDC_OPT_CONTACTS                1305
#define IDC_OPT_FPSLIMIT                1306
#define IDC_OPT_INVERTBUTTONS           1307
#define IDC_OPT_RIGHTACTIONS            1308
#define IDC_OPT_MULTICORE               1309
