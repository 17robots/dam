// App-agnostic Win32 + Edge WebView2 bridge for `kit/webview` on Windows.
// Dynamically loads WebView2Loader.dll (application dir or System32). If
// WebView2 is unavailable, opens the URL in the default browser cleanly.
#define UNICODE
#define _UNICODE
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <objbase.h>
#include <shellapi.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "kit_webview_native.h"

#ifndef LOAD_LIBRARY_SEARCH_APPLICATION_DIR
#define LOAD_LIBRARY_SEARCH_APPLICATION_DIR 0x00000200
#endif
#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif
#ifndef WM_XBUTTONDOWN
#define WM_XBUTTONDOWN 0x020B
#endif
#ifndef XBUTTON1
#define XBUTTON1 0x0001
#endif
#ifndef XBUTTON2
#define XBUTTON2 0x0002
#endif
#ifndef WM_APPCOMMAND
#define WM_APPCOMMAND 0x0319
#endif
#ifndef APPCOMMAND_BROWSER_BACKWARD
#define APPCOMMAND_BROWSER_BACKWARD 1
#endif
#ifndef APPCOMMAND_BROWSER_FORWARD
#define APPCOMMAND_BROWSER_FORWARD 2
#endif
#ifndef FAPPCOMMAND_MASK
#define FAPPCOMMAND_MASK 0xF000
#endif
#ifndef GET_APPCOMMAND_LPARAM
#define GET_APPCOMMAND_LPARAM(lParam) ((short)(HIWORD(lParam) & ~FAPPCOMMAND_MASK))
#endif

typedef struct ICoreWebView2 ICoreWebView2;
typedef struct ICoreWebView2Controller ICoreWebView2Controller;
typedef struct ICoreWebView2Environment ICoreWebView2Environment;
typedef struct ICoreWebView2Settings ICoreWebView2Settings;
typedef struct ICoreWebView2NavigationStartingEventArgs ICoreWebView2NavigationStartingEventArgs;
typedef struct ICoreWebView2NewWindowRequestedEventArgs ICoreWebView2NewWindowRequestedEventArgs;

typedef struct ICoreWebView2CreateCoreWebView2ControllerCompletedHandler
    ICoreWebView2CreateCoreWebView2ControllerCompletedHandler;
typedef struct ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler
    ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler;
typedef struct ICoreWebView2NavigationStartingEventHandler
    ICoreWebView2NavigationStartingEventHandler;
typedef struct ICoreWebView2NewWindowRequestedEventHandler
    ICoreWebView2NewWindowRequestedEventHandler;

static const GUID kIID_IUnknown = {
    0x00000000, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}};
static const GUID kIID_EnvCompletedHandler = {
    0x4E8A3389, 0xC9D8, 0x4BD2, {0xB6, 0xB5, 0x12, 0x4F, 0xEE, 0x6C, 0xC1, 0x4D}};
static const GUID kIID_CtrlCompletedHandler = {
    0x6C4819F3, 0xC9B7, 0x4260, {0x81, 0x27, 0xC9, 0xF5, 0xBD, 0xE7, 0xF6, 0x8C}};
static const GUID kIID_NavStartingHandler = {
    0x9ADBE429, 0xF36D, 0x432B, {0x9D, 0xDC, 0xF8, 0x88, 0x1F, 0xBD, 0x76, 0xE3}};
static const GUID kIID_NewWindowHandler = {
    0xD4C185FE, 0xC81C, 0x4989, {0x97, 0xAF, 0x2D, 0x3F, 0xA7, 0xAB, 0x56, 0x51}};

typedef struct {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(void *);
  ULONG(STDMETHODCALLTYPE *Release)(void *);
  HRESULT(STDMETHODCALLTYPE *get_Uri)(ICoreWebView2NavigationStartingEventArgs *, LPWSTR *);
  HRESULT(STDMETHODCALLTYPE *get_IsUserInitiated)(ICoreWebView2NavigationStartingEventArgs *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *get_IsRedirected)(ICoreWebView2NavigationStartingEventArgs *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *get_RequestHeaders)(ICoreWebView2NavigationStartingEventArgs *, void **);
  HRESULT(STDMETHODCALLTYPE *get_Cancel)(ICoreWebView2NavigationStartingEventArgs *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *put_Cancel)(ICoreWebView2NavigationStartingEventArgs *, BOOL);
  HRESULT(STDMETHODCALLTYPE *get_NavigationId)(ICoreWebView2NavigationStartingEventArgs *, uint64_t *);
} ICoreWebView2NavigationStartingEventArgsVtbl;

struct ICoreWebView2NavigationStartingEventArgs {
  const ICoreWebView2NavigationStartingEventArgsVtbl *lpVtbl;
};

typedef struct {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(void *);
  ULONG(STDMETHODCALLTYPE *Release)(void *);
  HRESULT(STDMETHODCALLTYPE *get_Uri)(ICoreWebView2NewWindowRequestedEventArgs *, LPWSTR *);
  HRESULT(STDMETHODCALLTYPE *put_NewWindow)(ICoreWebView2NewWindowRequestedEventArgs *, ICoreWebView2 *);
  HRESULT(STDMETHODCALLTYPE *get_NewWindow)(ICoreWebView2NewWindowRequestedEventArgs *, ICoreWebView2 **);
  HRESULT(STDMETHODCALLTYPE *put_Handled)(ICoreWebView2NewWindowRequestedEventArgs *, BOOL);
  HRESULT(STDMETHODCALLTYPE *get_Handled)(ICoreWebView2NewWindowRequestedEventArgs *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *get_IsUserInitiated)(ICoreWebView2NewWindowRequestedEventArgs *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *GetDeferral)(ICoreWebView2NewWindowRequestedEventArgs *, void **);
  HRESULT(STDMETHODCALLTYPE *get_WindowFeatures)(ICoreWebView2NewWindowRequestedEventArgs *, void **);
} ICoreWebView2NewWindowRequestedEventArgsVtbl;

struct ICoreWebView2NewWindowRequestedEventArgs {
  const ICoreWebView2NewWindowRequestedEventArgsVtbl *lpVtbl;
};

typedef struct {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(void *);
  ULONG(STDMETHODCALLTYPE *Release)(void *);
  HRESULT(STDMETHODCALLTYPE *get_IsScriptEnabled)(ICoreWebView2Settings *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *put_IsScriptEnabled)(ICoreWebView2Settings *, BOOL);
  HRESULT(STDMETHODCALLTYPE *get_IsWebMessageEnabled)(ICoreWebView2Settings *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *put_IsWebMessageEnabled)(ICoreWebView2Settings *, BOOL);
  HRESULT(STDMETHODCALLTYPE *get_AreDefaultScriptDialogsEnabled)(ICoreWebView2Settings *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *put_AreDefaultScriptDialogsEnabled)(ICoreWebView2Settings *, BOOL);
  HRESULT(STDMETHODCALLTYPE *get_IsStatusBarEnabled)(ICoreWebView2Settings *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *put_IsStatusBarEnabled)(ICoreWebView2Settings *, BOOL);
  HRESULT(STDMETHODCALLTYPE *get_AreDevToolsEnabled)(ICoreWebView2Settings *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *put_AreDevToolsEnabled)(ICoreWebView2Settings *, BOOL);
} ICoreWebView2SettingsVtbl;

struct ICoreWebView2Settings {
  const ICoreWebView2SettingsVtbl *lpVtbl;
};

typedef struct {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(void *);
  ULONG(STDMETHODCALLTYPE *Release)(void *);
  HRESULT(STDMETHODCALLTYPE *get_Settings)(ICoreWebView2 *, ICoreWebView2Settings **);
  HRESULT(STDMETHODCALLTYPE *get_Source)(ICoreWebView2 *, LPWSTR *);
  HRESULT(STDMETHODCALLTYPE *Navigate)(ICoreWebView2 *, LPCWSTR);
  HRESULT(STDMETHODCALLTYPE *NavigateToString)(ICoreWebView2 *, LPCWSTR);
  HRESULT(STDMETHODCALLTYPE *add_NavigationStarting)(
      ICoreWebView2 *, ICoreWebView2NavigationStartingEventHandler *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_NavigationStarting)(ICoreWebView2 *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_ContentLoading)(ICoreWebView2 *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_ContentLoading)(ICoreWebView2 *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_SourceChanged)(ICoreWebView2 *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_SourceChanged)(ICoreWebView2 *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_HistoryChanged)(ICoreWebView2 *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_HistoryChanged)(ICoreWebView2 *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_NavigationCompleted)(ICoreWebView2 *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_NavigationCompleted)(ICoreWebView2 *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_FrameNavigationStarting)(ICoreWebView2 *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_FrameNavigationStarting)(ICoreWebView2 *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_FrameNavigationCompleted)(ICoreWebView2 *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_FrameNavigationCompleted)(ICoreWebView2 *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_ScriptDialogOpening)(ICoreWebView2 *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_ScriptDialogOpening)(ICoreWebView2 *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_PermissionRequested)(ICoreWebView2 *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_PermissionRequested)(ICoreWebView2 *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_ProcessFailed)(ICoreWebView2 *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_ProcessFailed)(ICoreWebView2 *, int64_t);
  HRESULT(STDMETHODCALLTYPE *AddScriptToExecuteOnDocumentCreated)(ICoreWebView2 *, LPCWSTR, void *);
  HRESULT(STDMETHODCALLTYPE *RemoveScriptToExecuteOnDocumentCreated)(ICoreWebView2 *, LPCWSTR);
  HRESULT(STDMETHODCALLTYPE *ExecuteScript)(ICoreWebView2 *, LPCWSTR, void *);
  HRESULT(STDMETHODCALLTYPE *CapturePreview)(ICoreWebView2 *, int, void *, void *);
  HRESULT(STDMETHODCALLTYPE *Reload)(ICoreWebView2 *);
  HRESULT(STDMETHODCALLTYPE *PostWebMessageAsJson)(ICoreWebView2 *, LPCWSTR);
  HRESULT(STDMETHODCALLTYPE *PostWebMessageAsString)(ICoreWebView2 *, LPCWSTR);
  HRESULT(STDMETHODCALLTYPE *add_WebMessageReceived)(ICoreWebView2 *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_WebMessageReceived)(ICoreWebView2 *, int64_t);
  HRESULT(STDMETHODCALLTYPE *CallDevToolsProtocolMethod)(ICoreWebView2 *, LPCWSTR, LPCWSTR, void *);
  HRESULT(STDMETHODCALLTYPE *get_BrowserProcessId)(ICoreWebView2 *, UINT32 *);
  HRESULT(STDMETHODCALLTYPE *get_CanGoBack)(ICoreWebView2 *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *get_CanGoForward)(ICoreWebView2 *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *GoBack)(ICoreWebView2 *);
  HRESULT(STDMETHODCALLTYPE *GoForward)(ICoreWebView2 *);
  HRESULT(STDMETHODCALLTYPE *GetDevToolsProtocolEventReceiver)(ICoreWebView2 *, LPCWSTR, void **);
  HRESULT(STDMETHODCALLTYPE *Stop)(ICoreWebView2 *);
  HRESULT(STDMETHODCALLTYPE *add_NewWindowRequested)(
      ICoreWebView2 *, ICoreWebView2NewWindowRequestedEventHandler *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_NewWindowRequested)(ICoreWebView2 *, int64_t);
} ICoreWebView2Vtbl;

struct ICoreWebView2 {
  const ICoreWebView2Vtbl *lpVtbl;
};

typedef struct {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(void *);
  ULONG(STDMETHODCALLTYPE *Release)(void *);
  HRESULT(STDMETHODCALLTYPE *get_IsVisible)(ICoreWebView2Controller *, BOOL *);
  HRESULT(STDMETHODCALLTYPE *put_IsVisible)(ICoreWebView2Controller *, BOOL);
  HRESULT(STDMETHODCALLTYPE *get_Bounds)(ICoreWebView2Controller *, RECT *);
  HRESULT(STDMETHODCALLTYPE *put_Bounds)(ICoreWebView2Controller *, RECT);
  HRESULT(STDMETHODCALLTYPE *get_ZoomFactor)(ICoreWebView2Controller *, double *);
  HRESULT(STDMETHODCALLTYPE *put_ZoomFactor)(ICoreWebView2Controller *, double);
  HRESULT(STDMETHODCALLTYPE *add_ZoomFactorChanged)(ICoreWebView2Controller *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_ZoomFactorChanged)(ICoreWebView2Controller *, int64_t);
  HRESULT(STDMETHODCALLTYPE *SetBoundsAndZoomFactor)(ICoreWebView2Controller *, RECT, double);
  HRESULT(STDMETHODCALLTYPE *MoveFocus)(ICoreWebView2Controller *, int);
  HRESULT(STDMETHODCALLTYPE *add_MoveFocusRequested)(ICoreWebView2Controller *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_MoveFocusRequested)(ICoreWebView2Controller *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_GotFocus)(ICoreWebView2Controller *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_GotFocus)(ICoreWebView2Controller *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_LostFocus)(ICoreWebView2Controller *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_LostFocus)(ICoreWebView2Controller *, int64_t);
  HRESULT(STDMETHODCALLTYPE *add_AcceleratorKeyPressed)(ICoreWebView2Controller *, void *, int64_t *);
  HRESULT(STDMETHODCALLTYPE *remove_AcceleratorKeyPressed)(ICoreWebView2Controller *, int64_t);
  HRESULT(STDMETHODCALLTYPE *get_ParentWindow)(ICoreWebView2Controller *, HWND *);
  HRESULT(STDMETHODCALLTYPE *put_ParentWindow)(ICoreWebView2Controller *, HWND);
  HRESULT(STDMETHODCALLTYPE *NotifyParentWindowPositionChanged)(ICoreWebView2Controller *);
  HRESULT(STDMETHODCALLTYPE *Close)(ICoreWebView2Controller *);
  HRESULT(STDMETHODCALLTYPE *get_CoreWebView2)(ICoreWebView2Controller *, ICoreWebView2 **);
} ICoreWebView2ControllerVtbl;

struct ICoreWebView2Controller {
  const ICoreWebView2ControllerVtbl *lpVtbl;
};

typedef struct {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(void *);
  ULONG(STDMETHODCALLTYPE *Release)(void *);
  HRESULT(STDMETHODCALLTYPE *CreateCoreWebView2Controller)(
      ICoreWebView2Environment *,
      HWND,
      ICoreWebView2CreateCoreWebView2ControllerCompletedHandler *);
} ICoreWebView2EnvironmentVtbl;

struct ICoreWebView2Environment {
  const ICoreWebView2EnvironmentVtbl *lpVtbl;
};

typedef struct {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(void *);
  ULONG(STDMETHODCALLTYPE *Release)(void *);
  HRESULT(STDMETHODCALLTYPE *Invoke)(void *, HRESULT, ICoreWebView2Controller *);
} ControllerHandlerVtbl;

typedef struct {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(void *);
  ULONG(STDMETHODCALLTYPE *Release)(void *);
  HRESULT(STDMETHODCALLTYPE *Invoke)(void *, HRESULT, ICoreWebView2Environment *);
} EnvHandlerVtbl;

typedef struct {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(void *);
  ULONG(STDMETHODCALLTYPE *Release)(void *);
  HRESULT(STDMETHODCALLTYPE *Invoke)(void *, ICoreWebView2 *, ICoreWebView2NavigationStartingEventArgs *);
} NavStartingHandlerVtbl;

typedef struct {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(void *);
  ULONG(STDMETHODCALLTYPE *Release)(void *);
  HRESULT(STDMETHODCALLTYPE *Invoke)(void *, ICoreWebView2 *, ICoreWebView2NewWindowRequestedEventArgs *);
} NewWindowHandlerVtbl;

typedef struct {
  const NavStartingHandlerVtbl *lpVtbl;
  LONG ref_count;
  wchar_t *allowed_origin;
  int open_external_links;
} NavStartingHandler;

typedef struct {
  const NewWindowHandlerVtbl *lpVtbl;
  LONG ref_count;
  int open_external_links;
} NewWindowHandler;

typedef struct {
  const ControllerHandlerVtbl *lpVtbl;
  LONG ref_count;
  HWND hwnd;
  wchar_t *url;
  wchar_t *allowed_origin;
  wchar_t *html;
  int devtools;
  int open_external_links;
  ICoreWebView2Controller *controller;
} ControllerHandler;

typedef struct {
  const EnvHandlerVtbl *lpVtbl;
  LONG ref_count;
  ControllerHandler *ctrl_handler;
} EnvHandler;

typedef HRESULT(STDAPICALLTYPE *create_env_fn)(
    LPCWSTR browserExecutableFolder,
    LPCWSTR userDataFolder,
    void *environmentOptions,
    ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *handler);

static ControllerHandler *g_ctrl = NULL;
static kit_webview_check_exit_fn g_check_exit = NULL;
static void *g_check_ctx = NULL;
static wchar_t *g_mouse_nav_event = NULL;
static int g_exit_code = 0;

static int is_safe_http_url_utf8(const char *s) {
  if (!s) return 0;
  size_t len = strlen(s);
  if (len < 8) return 0;
  for (size_t i = 0; i < len; i++) {
    unsigned char c = (unsigned char)s[i];
    if (c < 0x20 || c == 0x7f || c == ' ' || c == '\t') return 0;
  }
  if (_strnicmp(s, "http://", 7) == 0) {
    char c = s[7];
    return c != '\0' && c != '/' && c != '?' && c != '#' && c != '\\';
  }
  if (_strnicmp(s, "https://", 8) == 0) {
    char c = s[8];
    return c != '\0' && c != '/' && c != '?' && c != '#' && c != '\\';
  }
  return 0;
}

static wchar_t *utf8_to_wide(const char *s) {
  if (!s || !s[0]) return NULL;
  int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
  if (n <= 0) return NULL;
  wchar_t *w = (wchar_t *)calloc((size_t)n, sizeof(wchar_t));
  if (!w) return NULL;
  MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n);
  return w;
}

static wchar_t *extract_origin_wide(LPCWSTR url) {
  if (!url) return NULL;
  size_t prefix = 0;
  if (_wcsnicmp(url, L"http://", 7) == 0) {
    prefix = 7;
  } else if (_wcsnicmp(url, L"https://", 8) == 0) {
    prefix = 8;
  } else {
    return NULL;
  }
  size_t i = prefix;
  while (url[i] != L'\0' && url[i] != L'/' && url[i] != L'?' && url[i] != L'#') {
    i++;
  }
  if (i == prefix) return NULL;
  wchar_t *out = (wchar_t *)calloc(i + 1, sizeof(wchar_t));
  if (!out) return NULL;
  memcpy(out, url, i * sizeof(wchar_t));
  out[i] = L'\0';
  return out;
}

static int is_safe_http_url_wide(LPCWSTR s) {
  if (!s) return 0;
  size_t len = wcslen(s);
  if (len < 8) return 0;
  for (size_t i = 0; i < len; i++) {
    wchar_t c = s[i];
    if (c < 0x20 || c == 0x7f || c == L' ' || c == L'\t') return 0;
  }
  if (_wcsnicmp(s, L"http://", 7) == 0) {
    wchar_t c = s[7];
    return c != L'\0' && c != L'/' && c != L'?' && c != L'#' && c != L'\\';
  }
  if (_wcsnicmp(s, L"https://", 8) == 0) {
    wchar_t c = s[8];
    return c != L'\0' && c != L'/' && c != L'?' && c != L'#' && c != L'\\';
  }
  return 0;
}

static int is_allowed_navigation_wide(LPCWSTR uri, LPCWSTR allowed_origin) {
  if (!uri || !uri[0]) return 0;
  if (_wcsnicmp(uri, L"about:blank", 11) == 0 &&
      (uri[11] == L'\0' || uri[11] == L'#' || uri[11] == L'?')) {
    return 1;
  }
  if (!allowed_origin || !allowed_origin[0]) return 0;
  size_t olen = wcslen(allowed_origin);
  if (_wcsnicmp(uri, allowed_origin, olen) == 0) {
    wchar_t next = uri[olen];
    return next == L'\0' || next == L'/' || next == L'?' || next == L'#';
  }
  if (_wcsnicmp(uri, L"blob:", 5) == 0 && _wcsnicmp(uri + 5, allowed_origin, olen) == 0) {
    wchar_t next = uri[5 + olen];
    return next == L'\0' || next == L'/' || next == L'?' || next == L'#';
  }
  return 0;
}

static ULONG STDMETHODCALLTYPE nav_addref(void *self) {
  NavStartingHandler *h = (NavStartingHandler *)self;
  return (ULONG)InterlockedIncrement(&h->ref_count);
}

static ULONG STDMETHODCALLTYPE nav_release(void *self) {
  NavStartingHandler *h = (NavStartingHandler *)self;
  ULONG r = (ULONG)InterlockedDecrement(&h->ref_count);
  if (r == 0) {
    free(h->allowed_origin);
    free(h);
  }
  return r;
}

static HRESULT STDMETHODCALLTYPE nav_qi(void *self, REFIID riid, void **ppv) {
  if (!ppv) return E_POINTER;
  *ppv = NULL;
  if (!riid) return E_NOINTERFACE;
  if (IsEqualIID(riid, &kIID_IUnknown) || IsEqualIID(riid, &kIID_NavStartingHandler)) {
    nav_addref(self);
    *ppv = self;
    return S_OK;
  }
  return E_NOINTERFACE;
}

static HRESULT STDMETHODCALLTYPE nav_invoke(
    void *self, ICoreWebView2 *sender, ICoreWebView2NavigationStartingEventArgs *args) {
  (void)sender;
  NavStartingHandler *h = (NavStartingHandler *)self;
  if (!args) return S_OK;
  LPWSTR uri = NULL;
  if (FAILED(args->lpVtbl->get_Uri(args, &uri)) || !uri) {
    args->lpVtbl->put_Cancel(args, TRUE);
    return S_OK;
  }
  if (!is_allowed_navigation_wide(uri, h->allowed_origin)) {
    args->lpVtbl->put_Cancel(args, TRUE);
    BOOL user_init = FALSE;
    args->lpVtbl->get_IsUserInitiated(args, &user_init);
    if (h->open_external_links && user_init && is_safe_http_url_wide(uri)) {
      ShellExecuteW(NULL, L"open", uri, NULL, NULL, SW_SHOWNORMAL);
    }
  }
  CoTaskMemFree(uri);
  return S_OK;
}

static const NavStartingHandlerVtbl kNavVtbl = {nav_qi, nav_addref, nav_release, nav_invoke};

static ULONG STDMETHODCALLTYPE newwin_addref(void *self) {
  NewWindowHandler *h = (NewWindowHandler *)self;
  return (ULONG)InterlockedIncrement(&h->ref_count);
}

static ULONG STDMETHODCALLTYPE newwin_release(void *self) {
  NewWindowHandler *h = (NewWindowHandler *)self;
  ULONG r = (ULONG)InterlockedDecrement(&h->ref_count);
  if (r == 0) free(h);
  return r;
}

static HRESULT STDMETHODCALLTYPE newwin_qi(void *self, REFIID riid, void **ppv) {
  if (!ppv) return E_POINTER;
  *ppv = NULL;
  if (!riid) return E_NOINTERFACE;
  if (IsEqualIID(riid, &kIID_IUnknown) || IsEqualIID(riid, &kIID_NewWindowHandler)) {
    newwin_addref(self);
    *ppv = self;
    return S_OK;
  }
  return E_NOINTERFACE;
}

static HRESULT STDMETHODCALLTYPE newwin_invoke(
    void *self, ICoreWebView2 *sender, ICoreWebView2NewWindowRequestedEventArgs *args) {
  (void)sender;
  NewWindowHandler *h = (NewWindowHandler *)self;
  if (!args) return S_OK;
  args->lpVtbl->put_Handled(args, TRUE);
  LPWSTR uri = NULL;
  if (SUCCEEDED(args->lpVtbl->get_Uri(args, &uri)) && uri) {
    if (h->open_external_links && is_safe_http_url_wide(uri)) {
      ShellExecuteW(NULL, L"open", uri, NULL, NULL, SW_SHOWNORMAL);
    }
    CoTaskMemFree(uri);
  }
  return S_OK;
}

static const NewWindowHandlerVtbl kNewWinVtbl = {newwin_qi, newwin_addref, newwin_release, newwin_invoke};

static ULONG STDMETHODCALLTYPE ctrl_addref(void *self) {
  ControllerHandler *h = (ControllerHandler *)self;
  return (ULONG)InterlockedIncrement(&h->ref_count);
}

static ULONG STDMETHODCALLTYPE ctrl_release(void *self) {
  ControllerHandler *h = (ControllerHandler *)self;
  ULONG r = (ULONG)InterlockedDecrement(&h->ref_count);
  if (r == 0) {
    if (h->controller) {
      h->controller->lpVtbl->Close(h->controller);
      h->controller->lpVtbl->Release(h->controller);
      h->controller = NULL;
    }
    free(h->url);
    free(h->allowed_origin);
    free(h->html);
    free(h);
  }
  return r;
}

static HRESULT STDMETHODCALLTYPE ctrl_qi(void *self, REFIID riid, void **ppv) {
  if (!ppv) return E_POINTER;
  *ppv = NULL;
  if (!riid) return E_NOINTERFACE;
  if (IsEqualIID(riid, &kIID_IUnknown) || IsEqualIID(riid, &kIID_CtrlCompletedHandler)) {
    ctrl_addref(self);
    *ppv = self;
    return S_OK;
  }
  return E_NOINTERFACE;
}

static HRESULT STDMETHODCALLTYPE ctrl_invoke(void *self, HRESULT hr, ICoreWebView2Controller *ctrl) {
  ControllerHandler *h = (ControllerHandler *)self;
  if (SUCCEEDED(hr) && ctrl) {
    if (!h->hwnd || !IsWindow(h->hwnd)) {
      ctrl->lpVtbl->Close(ctrl);
      return S_OK;
    }
    ctrl->lpVtbl->AddRef(ctrl);
    h->controller = ctrl;
    RECT rc;
    GetClientRect(h->hwnd, &rc);
    ctrl->lpVtbl->put_Bounds(ctrl, rc);
    ctrl->lpVtbl->put_IsVisible(ctrl, TRUE);
    ICoreWebView2 *wv = NULL;
    if (SUCCEEDED(ctrl->lpVtbl->get_CoreWebView2(ctrl, &wv)) && wv) {
      ICoreWebView2Settings *settings = NULL;
      if (SUCCEEDED(wv->lpVtbl->get_Settings(wv, &settings)) && settings) {
        settings->lpVtbl->put_IsWebMessageEnabled(settings, FALSE);
        settings->lpVtbl->put_AreDevToolsEnabled(settings, h->devtools ? TRUE : FALSE);
        settings->lpVtbl->Release(settings);
      }
      NavStartingHandler *nav_h = (NavStartingHandler *)calloc(1, sizeof(NavStartingHandler));
      if (nav_h) {
        nav_h->lpVtbl = &kNavVtbl;
        nav_h->ref_count = 1;
        nav_h->allowed_origin = h->allowed_origin ? _wcsdup(h->allowed_origin) : NULL;
        nav_h->open_external_links = h->open_external_links;
        int64_t tok = 0;
        wv->lpVtbl->add_NavigationStarting(wv, (ICoreWebView2NavigationStartingEventHandler *)nav_h, &tok);
        nav_release(nav_h);
      }
      NewWindowHandler *nw_h = (NewWindowHandler *)calloc(1, sizeof(NewWindowHandler));
      if (nw_h) {
        nw_h->lpVtbl = &kNewWinVtbl;
        nw_h->ref_count = 1;
        nw_h->open_external_links = h->open_external_links;
        int64_t tok = 0;
        wv->lpVtbl->add_NewWindowRequested(wv, (ICoreWebView2NewWindowRequestedEventHandler *)nw_h, &tok);
        newwin_release(nw_h);
      }
      if (h->html) {
        wv->lpVtbl->NavigateToString(wv, h->html);
      } else if (h->url) {
        wv->lpVtbl->Navigate(wv, h->url);
      }
      wv->lpVtbl->Release(wv);
    }
  } else if (h->hwnd && IsWindow(h->hwnd)) {
    g_exit_code = 1;
    DestroyWindow(h->hwnd);
  }
  return S_OK;
}

static const ControllerHandlerVtbl kCtrlVtbl = {ctrl_qi, ctrl_addref, ctrl_release, ctrl_invoke};

static ULONG STDMETHODCALLTYPE env_addref(void *self) {
  EnvHandler *h = (EnvHandler *)self;
  return (ULONG)InterlockedIncrement(&h->ref_count);
}

static ULONG STDMETHODCALLTYPE env_release(void *self) {
  EnvHandler *h = (EnvHandler *)self;
  ULONG r = (ULONG)InterlockedDecrement(&h->ref_count);
  if (r == 0) {
    if (h->ctrl_handler) {
      ctrl_release(h->ctrl_handler);
      h->ctrl_handler = NULL;
    }
    free(h);
  }
  return r;
}

static HRESULT STDMETHODCALLTYPE env_qi(void *self, REFIID riid, void **ppv) {
  if (!ppv) return E_POINTER;
  *ppv = NULL;
  if (!riid) return E_NOINTERFACE;
  if (IsEqualIID(riid, &kIID_IUnknown) || IsEqualIID(riid, &kIID_EnvCompletedHandler)) {
    env_addref(self);
    *ppv = self;
    return S_OK;
  }
  return E_NOINTERFACE;
}

static HRESULT STDMETHODCALLTYPE env_invoke(void *self, HRESULT hr, ICoreWebView2Environment *env) {
  EnvHandler *h = (EnvHandler *)self;
  if (SUCCEEDED(hr) && env && h->ctrl_handler && h->ctrl_handler->hwnd && IsWindow(h->ctrl_handler->hwnd)) {
    HRESULT chr = env->lpVtbl->CreateCoreWebView2Controller(
        env, h->ctrl_handler->hwnd, (ICoreWebView2CreateCoreWebView2ControllerCompletedHandler *)h->ctrl_handler);
    if (FAILED(chr)) {
      g_exit_code = 1;
      DestroyWindow(h->ctrl_handler->hwnd);
    }
  } else if (h->ctrl_handler && h->ctrl_handler->hwnd && IsWindow(h->ctrl_handler->hwnd)) {
    g_exit_code = 1;
    DestroyWindow(h->ctrl_handler->hwnd);
  }
  return S_OK;
}

static const EnvHandlerVtbl kEnvVtbl = {env_qi, env_addref, env_release, env_invoke};

static void dispatch_mouse_nav(int forward) {
  if (!g_ctrl || !g_ctrl->controller || !g_mouse_nav_event || !g_mouse_nav_event[0]) return;
  wchar_t safe_ev[192];
  size_t out_n = 0;
  for (const wchar_t *p = g_mouse_nav_event; *p && out_n + 2 < sizeof(safe_ev) / sizeof(safe_ev[0]); ++p) {
    wchar_t c = *p;
    if (c == L'\\' || c == L'\'') {
      safe_ev[out_n++] = L'\\';
      safe_ev[out_n++] = c;
    } else if (c >= 0x20 && c != 0x7f && c != L'<' && c != L'>') {
      safe_ev[out_n++] = c;
    }
  }
  safe_ev[out_n] = L'\0';
  if (out_n == 0) return;
  ICoreWebView2 *wv = NULL;
  if (SUCCEEDED(g_ctrl->controller->lpVtbl->get_CoreWebView2(g_ctrl->controller, &wv)) && wv) {
    wchar_t js[512];
    int written = _snwprintf(js, 512,
                             L"window.dispatchEvent(new CustomEvent('%ls',{detail:'%ls'}))",
                             safe_ev,
                             forward ? L"forward" : L"back");
    if (written > 0 && written < 512) {
      wv->lpVtbl->ExecuteScript(wv, js, NULL);
    }
    wv->lpVtbl->Release(wv);
  }
}

static LRESULT CALLBACK wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  switch (msg) {
    case WM_XBUTTONDOWN: {
      WORD btn = HIWORD(wp);
      if (btn == XBUTTON1) {
        dispatch_mouse_nav(0);
        return TRUE;
      }
      if (btn == XBUTTON2) {
        dispatch_mouse_nav(1);
        return TRUE;
      }
      break;
    }
    case WM_APPCOMMAND: {
      short cmd = GET_APPCOMMAND_LPARAM(lp);
      if (cmd == APPCOMMAND_BROWSER_BACKWARD) {
        dispatch_mouse_nav(0);
        return TRUE;
      }
      if (cmd == APPCOMMAND_BROWSER_FORWARD) {
        dispatch_mouse_nav(1);
        return TRUE;
      }
      break;
    }
    case WM_SIZE:
      if (g_ctrl && g_ctrl->controller) {
        RECT rc;
        GetClientRect(hwnd, &rc);
        g_ctrl->controller->lpVtbl->put_Bounds(g_ctrl->controller, rc);
      }
      return 0;
    case WM_TIMER:
      if (wp == 1 && g_check_exit && g_check_exit(g_check_ctx) != 0) {
        g_exit_code = 1;
        DestroyWindow(hwnd);
      }
      return 0;
    case WM_DESTROY:
      KillTimer(hwnd, 1);
      if (g_ctrl) {
        g_ctrl->hwnd = NULL;
        if (g_ctrl->controller) {
          g_ctrl->controller->lpVtbl->Close(g_ctrl->controller);
          g_ctrl->controller->lpVtbl->Release(g_ctrl->controller);
          g_ctrl->controller = NULL;
        }
      }
      PostQuitMessage(0);
      return 0;
  }
  return DefWindowProcW(hwnd, msg, wp, lp);
}

__declspec(dllexport) int kit_webview_win_self_exe(uint8_t *buf, int cap) {
  if (!buf || cap <= 1) return 0;
  wchar_t wpath[2048];
  DWORD n = GetModuleFileNameW(NULL, wpath, 2048);
  if (n == 0 || n >= 2048) return 0;
  int len = WideCharToMultiByte(CP_UTF8, 0, wpath, (int)n, (char *)buf, cap - 1, NULL, NULL);
  if (len <= 0) return 0;
  buf[len] = 0;
  return len;
}

__declspec(dllexport) int kit_webview_win_run(const KitWebviewNativeConfig *cfg) {
  if (!cfg) return 1;
  g_check_exit = cfg->check_exit;
  g_check_ctx = cfg->check_exit_ctx;
  g_exit_code = 0;
  free(g_mouse_nav_event);
  g_mouse_nav_event = utf8_to_wide(cfg->mouse_nav_event);

  HRESULT hr_co = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
  int should_uninit_com = (hr_co == S_OK || hr_co == S_FALSE);

  HMODULE loader = LoadLibraryExW(
      L"WebView2Loader.dll",
      NULL,
      LOAD_LIBRARY_SEARCH_APPLICATION_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
  create_env_fn create_env = loader
      ? (create_env_fn)GetProcAddress(loader, "CreateCoreWebView2EnvironmentWithOptions")
      : NULL;

  wchar_t *wtitle = utf8_to_wide((cfg->title && cfg->title[0]) ? cfg->title : "App");
  wchar_t *wapp_id = utf8_to_wide((cfg->app_id && cfg->app_id[0]) ? cfg->app_id : "app");
  wchar_t *wurl = (cfg->url && is_safe_http_url_utf8(cfg->url)) ? utf8_to_wide(cfg->url) : NULL;
  wchar_t *whtml = utf8_to_wide(cfg->html);

  if (!create_env) {
    if (wurl) {
      ShellExecuteW(NULL, L"open", wurl, NULL, NULL, SW_SHOWNORMAL);
      MessageBoxW(
          NULL,
          L"Opened in your browser (WebView2Loader.dll was not found).\n\nClick OK when done to stop the local server.",
          wtitle ? wtitle : L"App",
          MB_OK | MB_ICONINFORMATION);
    } else {
      MessageBoxW(NULL, L"Could not start desktop WebView.", wtitle ? wtitle : L"App", MB_OK | MB_ICONERROR);
      g_exit_code = 1;
    }
    free(wtitle);
    free(wapp_id);
    free(wurl);
    free(whtml);
    free(g_mouse_nav_event);
    g_mouse_nav_event = NULL;
    if (loader) FreeLibrary(loader);
    if (should_uninit_com) CoUninitialize();
    return g_exit_code;
  }

  WNDCLASSEXW wc = {0};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = wnd_proc;
  wc.hInstance = GetModuleHandleW(NULL);
  wc.hCursor = LoadCursorW(NULL, IDC_ARROW);
  wc.hbrBackground = (HBRUSH)GetStockObject(BLACK_BRUSH);
  wc.lpszClassName = L"KitWebviewDesktopWindow";
  RegisterClassExW(&wc);

  int w = cfg->width > 0 ? cfg->width : 1280;
  int h = cfg->height > 0 ? cfg->height : 820;

  HWND hwnd = CreateWindowExW(
      0,
      wc.lpszClassName,
      wtitle ? wtitle : L"App",
      WS_OVERLAPPEDWINDOW,
      CW_USEDEFAULT,
      CW_USEDEFAULT,
      w,
      h,
      NULL,
      NULL,
      wc.hInstance,
      NULL);

  ControllerHandler *ctrl = (ControllerHandler *)calloc(1, sizeof(ControllerHandler));
  EnvHandler *env = (EnvHandler *)calloc(1, sizeof(EnvHandler));
  if (!ctrl || !env || !hwnd) {
    free(ctrl);
    free(env);
    free(wtitle);
    free(wapp_id);
    free(wurl);
    free(whtml);
    free(g_mouse_nav_event);
    g_mouse_nav_event = NULL;
    if (hwnd) DestroyWindow(hwnd);
    if (loader) FreeLibrary(loader);
    if (should_uninit_com) CoUninitialize();
    return 1;
  }
  ctrl->lpVtbl = &kCtrlVtbl;
  ctrl->ref_count = 1;
  ctrl->hwnd = hwnd;
  ctrl->url = wurl;
  ctrl->allowed_origin = extract_origin_wide(wurl);
  ctrl->html = whtml;
  ctrl->devtools = cfg->devtools;
  ctrl->open_external_links = cfg->open_external_links;
  ctrl->controller = NULL;

  env->lpVtbl = &kEnvVtbl;
  env->ref_count = 1;
  ctrl_addref(ctrl);
  env->ctrl_handler = ctrl;
  g_ctrl = ctrl;

  wchar_t data_dir[MAX_PATH] = {0};
  DWORD env_len = GetEnvironmentVariableW(L"LOCALAPPDATA", data_dir, MAX_PATH);
  if (env_len > 0 && env_len < MAX_PATH && wapp_id &&
      (size_t)env_len + wcslen(wapp_id) + 12 < MAX_PATH) {
    wcscat(data_dir, L"\\");
    wcscat(data_dir, wapp_id);
    wcscat(data_dir, L"\\webview2");
  } else {
    data_dir[0] = L'\0';
  }
  HRESULT env_hr = create_env(NULL, data_dir[0] ? data_dir : NULL, NULL,
                              (ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *)env);
  if (FAILED(env_hr)) {
    g_exit_code = 1;
    DestroyWindow(hwnd);
  }

  if (cfg->check_exit && IsWindow(hwnd)) SetTimer(hwnd, 1, 500, NULL);
  if (IsWindow(hwnd)) {
    ShowWindow(hwnd, SW_SHOW);
    UpdateWindow(hwnd);

    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
    }
  }

  g_ctrl = NULL;
  env_release(env);
  ctrl_release(ctrl);
  free(wtitle);
  free(wapp_id);
  free(g_mouse_nav_event);
  g_mouse_nav_event = NULL;
  (void)loader; // Keep WebView2Loader pinned so late async COM releases stay valid.
  if (should_uninit_com) CoUninitialize();
  return g_exit_code;
}
