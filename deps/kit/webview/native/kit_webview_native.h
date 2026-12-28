#ifndef KIT_WEBVIEW_NATIVE_H
#define KIT_WEBVIEW_NATIVE_H

#include <stdint.h>

typedef int (*kit_webview_check_exit_fn)(void *ctx);

typedef struct {
  const char *app_id;
  const char *title;
  const char *url;
  const char *html;
  const char *background_hex;
  const char *user_agent;
  const char *mouse_nav_event;
  int width;
  int height;
  int min_width;
  int min_height;
  int devtools;
  int allow_clipboard;
  int open_external_links;
  int persist_state;
  kit_webview_check_exit_fn check_exit;
  void *check_exit_ctx;
} KitWebviewNativeConfig;

#endif
