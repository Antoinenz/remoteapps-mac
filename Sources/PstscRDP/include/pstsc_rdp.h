#ifndef PSTSC_RDP_H
#define PSTSC_RDP_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PstscClient PstscClient;

typedef enum
{
	PSTSC_STATE_CONNECTING = 0,
	PSTSC_STATE_CONNECTED = 1,
	PSTSC_STATE_DISCONNECTED = 2,
	PSTSC_STATE_FAILED = 3,
	/* RemoteApp mode only: the first program was launched, pstsc_exec may be used now. */
	PSTSC_STATE_READY = 4,
	/* Windows Pro allows one signed-in user: another user is signed in on the remote PC and is
	 * being asked there whether to let us take over. Logon fails after about 30 s if nobody answers. */
	PSTSC_STATE_OTHER_USER_SIGNED_IN = 5,
} PstscState;

/* Merged state of one RemoteApp window. Coordinates are remote desktop pixels. */
typedef struct
{
	uint32_t windowId;
	uint32_t ownerWindowId;
	uint32_t style;
	uint32_t extendedStyle;
	uint32_t showState; /* 0 hide, 2 minimized, 3 maximized, 5 show */
	const char* title;  /* UTF-8, never NULL */
	int32_t x;
	int32_t y;
	uint32_t width;
	uint32_t height;
	/* Bounding box of the visible part, relative to the window origin.
	 * Excludes the invisible resize border Windows 10/11 puts around windows.
	 * visibleWidth == 0 means the whole window is visible. */
	int32_t visibleX;
	int32_t visibleY;
	uint32_t visibleWidth;
	uint32_t visibleHeight;
} PstscWindowInfo;

/* All callbacks run on the RDP thread. */
typedef struct
{
	void* user;
	/* errorCode: FreeRDP's last error (freerdp_get_last_error), 0 when none. */
	void (*stateChanged)(void* user, PstscState state, uint32_t errorCode, const char* message);
	void (*windowChanged)(void* user, const PstscWindowInfo* info);
	void (*windowRemoved)(void* user, uint32_t windowId);
	/* buffer is BGRX32 for the whole desktop and is only valid during the call. */
	void (*frameUpdated)(void* user, const uint8_t* buffer, uint32_t stride, uint32_t desktopWidth,
	                     uint32_t desktopHeight, int32_t x, int32_t y, int32_t width,
	                     int32_t height);
	void (*execResult)(void* user, uint16_t result, uint32_t rawResult, const char* program);
	/* Graphics pipeline (GFX): the server sends each window as its own surface, BGRA32,
	 * origin at the window's top-left. buffer is only valid during the call.
	 * hasAlpha: the server created the surface as ARGB, so the alpha byte is real transparency
	 * (rounded popups, drop shadows); otherwise it is meaningless and the pixels are opaque. */
	void (*windowSurfaceUpdated)(void* user, uint32_t windowId, const uint8_t* buffer,
	                             uint32_t stride, uint32_t surfaceWidth, uint32_t surfaceHeight,
	                             int32_t x, int32_t y, int32_t width, int32_t height,
	                             bool hasAlpha);
	/* Window icon as BGRA32 (straight alpha), top-down, stride width * 4. */
	void (*windowIcon)(void* user, uint32_t windowId, uint32_t width, uint32_t height,
	                   const uint8_t* pixels);
	/* Answer to pstsc_request_app_id: which program owns the window.
	 * imageName is the full exe path (may be empty on older servers),
	 * applicationId the AppUserModelID or exe path Windows uses for taskbar grouping. */
	void (*windowAppId)(void* user, uint32_t windowId, uint32_t processId, const char* imageName,
	                    const char* applicationId);
	/* The user started (start = true) or ended dragging/resizing a window's frame on the remote
	 * side; the client should move or size it locally. moveSizeType: 1-8 resize edges
	 * (left, right, top, top-left, top-right, bottom, bottom-left, bottom-right), 9 move. */
	void (*localMoveSize)(void* user, uint32_t windowId, bool start, uint16_t moveSizeType);
	/* A notification-area (tray) icon showed a balloon tip. windowId owns the tray icon. */
	void (*trayBalloon)(void* user, uint32_t windowId, uint32_t iconId, const char* title,
	                    const char* text);
	/* The remote cursor changed: RGBA32 top-down, straight alpha, hotspot in pixels.
	 * pixels == NULL means "system default arrow". */
	void (*cursorUpdated)(void* user, uint32_t width, uint32_t height, uint32_t hotX,
	                      uint32_t hotY, const uint8_t* rgba);
	/* Text copied on the remote PC (UTF-16, no trailing NUL). Only fires when the remote
	 * clipboard changes, and only for CF_UNICODETEXT. */
	void (*clipboardText)(void* user, const uint16_t* text, uint32_t length);
	/* false: Windows switched to a desktop RemoteApp can't follow (the UAC prompt's secure
	 * desktop, the lock screen); its pixels arrive in the desktop framebuffer until true. */
	void (*desktopMonitored)(void* user, bool monitored);
} PstscCallbacks;

/* One local display, in Windows screen coordinates: primary at (0, 0), others relative to it. */
typedef struct
{
	int32_t x;
	int32_t y;
	uint32_t width;
	uint32_t height;
	bool primary;
} PstscMonitor;

typedef struct
{
	const char* host;
	const char* username;
	const char* password;
	/* true: RemoteApp (one Mac window per remote window); false: whole remote desktop. */
	bool remoteApp;
	const char* program;          /* RemoteApp mode: first program, e.g. C:\Windows\notepad.exe */
	const char* programArguments; /* optional */
	/* Optional local folder shown to the remote PC as \\tsclient\pstsc */
	const char* sharedFolder;
	/* Optional second local folder shown in the remote Explorer as a drive (file exchange). */
	const char* userDriveName;
	const char* userDrivePath;
	uint32_t desktopWidth;
	uint32_t desktopHeight;
	/* Remote pixels per Mac point (2 on Retina displays): announced to the server as the
	 * desktop scale factor so it renders at that DPI. 0 or 1 means 100%. */
	uint32_t displayScale;
	/* Area remote windows may maximize into (excludes macOS menu bar and Dock). */
	int32_t workAreaX;
	int32_t workAreaY;
	uint32_t workAreaWidth;
	uint32_t workAreaHeight;
	/* Optional monitor layout (RemoteApp across several displays). With more than one monitor,
	 * desktopWidth/Height must be the size of their bounding box. */
	const PstscMonitor* monitors;
	uint32_t monitorCount;
	/* Offer H.264 (AVC420/AVC444) to the server: it then sends video and fast-changing areas as
	 * a video stream, which is far smoother than still-picture codecs. */
	bool smoothVideo;
} PstscConnectOptions;

typedef enum
{
	PSTSC_MOUSE_LEFT = 1,
	PSTSC_MOUSE_RIGHT = 2,
	PSTSC_MOUSE_MIDDLE = 3,
} PstscMouseButton;

PstscClient* pstsc_client_new(PstscCallbacks callbacks);
/* Starts the connection on a background thread. */
bool pstsc_client_start(PstscClient* client, const PstscConnectOptions* options);
/* Disconnects and waits for the RDP thread to finish. */
void pstsc_client_stop(PstscClient* client);

/* Performance counters since the last call (then reset). */
typedef struct
{
	uint64_t frames;         /* graphics frames decoded */
	uint64_t frameMicros;    /* total time from a frame's start to its acknowledgement */
	uint64_t frameMaxMicros; /* slowest frame */
	uint64_t videoCommands;  /* H.264 updates */
	uint64_t otherCommands;  /* other codecs (still pictures, caches, ...) */
	uint64_t commandBytes;   /* compressed bytes received for those updates */
	uint64_t copyMicros;     /* time spent handing pixels to the app */
	uint32_t averageRTT;     /* ms, as measured by the server (0 = unknown) */
	uint32_t bandwidthKbps;  /* as measured by the server (0 = unknown) */
	/* Per codec id (RDPGFX_CODECID_*, 15 = anything higher): updates, decode time, bytes. */
	uint64_t codecCount[16];
	uint64_t codecMicros[16];
	uint64_t codecBytes[16];
} PstscStats;
void pstsc_client_take_stats(PstscClient* client, PstscStats* stats);
void pstsc_client_free(PstscClient* client);

void pstsc_mouse_move(PstscClient* client, int32_t x, int32_t y);
void pstsc_mouse_button(PstscClient* client, PstscMouseButton button, bool down, int32_t x,
                        int32_t y);
/* delta in wheel units (120 = one notch); positive scrolls up / right. */
void pstsc_mouse_wheel(PstscClient* client, bool horizontal, int32_t delta, int32_t x, int32_t y);
/* macOS virtual key code (NSEvent.keyCode). */
void pstsc_key(PstscClient* client, uint16_t macKeyCode, bool down);
void pstsc_unicode_key(PstscClient* client, uint16_t codeUnit, bool down);
/* Korean 한/영 toggle (VK_HANGUL); Mac keyboards have no such key. */
void pstsc_hangul_key(PstscClient* client, bool down);
/* Presses and releases the Windows key (opens the remote Start menu). */
void pstsc_windows_key(PstscClient* client);

void pstsc_activate_window(PstscClient* client, uint32_t windowId, bool active);
/* command: SC_MINIMIZE 0xF020, SC_MAXIMIZE 0xF030, SC_CLOSE 0xF060, SC_RESTORE 0xF120 */
void pstsc_window_command(PstscClient* client, uint32_t windowId, uint16_t command);
/* Reports a window's new frame (whole window, desktop coordinates) after a local move/resize. */
void pstsc_window_move(PstscClient* client, uint32_t windowId, int32_t left, int32_t top, int32_t right,
                       int32_t bottom);
/* Sends a mouse message to a remote tray icon, e.g. NIN_BALLOONUSERCLICK (0x0405). */
void pstsc_notify_event(PstscClient* client, uint32_t windowId, uint32_t iconId, uint32_t message);
/* Asks the server which program owns the window; answered via windowAppId. */
void pstsc_request_app_id(PstscClient* client, uint32_t windowId);
/* arguments may be NULL. */
void pstsc_exec(PstscClient* client, const char* program, const char* arguments);

/* Announces local clipboard text (UTF-16) to the remote PC. Sent on the next clipboard request. */
void pstsc_set_clipboard_text(PstscClient* client, const uint16_t* text, uint32_t length);

#ifdef __cplusplus
}
#endif

#endif /* PSTSC_RDP_H */
