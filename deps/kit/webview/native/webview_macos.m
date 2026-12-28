// App-agnostic Cocoa + WKWebView bridge for `kit/webview` on macOS.
#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#include <mach-o/dyld.h>
#include <stdint.h>
#include <string.h>
#include "kit_webview_native.h"

static BOOL is_safe_http_url(NSURL *u) {
  if (!u) return NO;
  NSString *scheme = [[u scheme] lowercaseString];
  if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) {
    return NO;
  }
  return [u host].length > 0;
}

static NSString *ns_or_default(const char *s, NSString *fallback) {
  if (!s || s[0] == '\0') return fallback;
  NSString *out = [NSString stringWithUTF8String:s];
  return (out && out.length > 0) ? out : fallback;
}

static NSString *escape_js_single_quoted(NSString *s) {
  NSMutableString *out = [NSMutableString stringWithCapacity:s.length];
  for (NSUInteger i = 0; i < s.length; i++) {
    unichar c = [s characterAtIndex:i];
    if (c == '\\') {
      [out appendString:@"\\\\"];
    } else if (c == '\'') {
      [out appendString:@"\\'"];
    } else if (c >= 0x20 && c != 0x7f && c != '<' && c != '>') {
      [out appendFormat:@"%C", c];
    }
  }
  return out;
}

@interface KitWebviewAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, WKUIDelegate, WKNavigationDelegate
#if defined(__MAC_11_3)
    , WKDownloadDelegate
#endif
>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) WKWebView *webView;
@property(nonatomic, copy) NSString *appTitle;
@property(nonatomic, copy) NSString *allowedOrigin;
@property(nonatomic, copy) NSString *zoomDefaultsKey;
@property(nonatomic, copy) NSString *mouseNavEvent;
@property(nonatomic, assign) BOOL openExternalLinks;
@property(nonatomic, assign) BOOL persistState;
@property(nonatomic, assign) kit_webview_check_exit_fn checkExit;
@property(nonatomic, assign) void *checkCtx;
@property(nonatomic, assign) int exitCode;
@property(nonatomic, strong) NSTimer *watchTimer;
@property(nonatomic, strong) id mouseNavMonitor;
@end

static NSString *extract_origin_ns(NSURL *u) {
  if (!u) return nil;
  NSString *scheme = [[u scheme] lowercaseString];
  if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return nil;
  if (u.user.length > 0 || u.password.length > 0) return nil;
  NSString *host = [[u host] lowercaseString];
  if (host.length == 0) return nil;
  if ([host containsString:@":"] && ![host hasPrefix:@"["]) {
    host = [NSString stringWithFormat:@"[%@]", host];
  }
  NSNumber *port = [u port];
  if (port) {
    return [NSString stringWithFormat:@"%@://%@:%@", scheme, host, port];
  }
  return [NSString stringWithFormat:@"%@://%@", scheme, host];
}

static BOOL is_allowed_origin_url(NSURL *u, NSString *allowedOrigin) {
  if (!u) return NO;
  NSString *scheme = [[u scheme] lowercaseString];
  if ([scheme isEqualToString:@"about"]) {
    NSString *abs = [[u absoluteString] lowercaseString];
    return [abs isEqualToString:@"about:blank"] ||
           [abs hasPrefix:@"about:blank#"] ||
           [abs hasPrefix:@"about:blank?"];
  }
  if (allowedOrigin.length == 0) return NO;
  if ([scheme isEqualToString:@"blob"]) {
    NSString *abs = [u absoluteString];
    if (abs.length <= 5) return NO;
    NSURL *inner = [NSURL URLWithString:[abs substringFromIndex:5]];
    return is_allowed_origin_url(inner, allowedOrigin);
  }
  NSString *orig = extract_origin_ns(u);
  if (orig.length == 0) return NO;
  if ([orig isEqualToString:allowedOrigin]) return YES;
  if ([allowedOrigin hasPrefix:@"http://127.0.0.1:"]) {
    NSString *portPart = [allowedOrigin substringFromIndex:17];
    if ([orig isEqualToString:[@"http://localhost:" stringByAppendingString:portPart]]) return YES;
  } else if ([allowedOrigin hasPrefix:@"http://localhost:"]) {
    NSString *portPart = [allowedOrigin substringFromIndex:17];
    if ([orig isEqualToString:[@"http://127.0.0.1:" stringByAppendingString:portPart]]) return YES;
  }
  return NO;
}

static void post_wakeup_event(void) {
  NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                   location:NSZeroPoint
                              modifierFlags:0
                                  timestamp:0
                               windowNumber:0
                                    context:nil
                                    subtype:0
                                      data1:0
                                      data2:0];
  if (ev) {
    [NSApp postEvent:ev atStart:YES];
  }
}

@implementation KitWebviewAppDelegate

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
  (void)change;
  (void)context;
  if ([keyPath isEqualToString:@"title"] && object == self.webView) {
    NSString *title = self.webView.title;
    if (title && title.length > 0) {
      [self.window setTitle:title];
    } else {
      [self.window setTitle:self.appTitle];
    }
  }
}

- (void)zoomIn:(id)sender {
  (void)sender;
  if (!self.webView) return;
  CGFloat next = MIN(2.5, self.webView.pageZoom + 0.1);
  self.webView.pageZoom = next;
  if (self.persistState && self.zoomDefaultsKey.length > 0) {
    [[NSUserDefaults standardUserDefaults] setDouble:(double)next forKey:self.zoomDefaultsKey];
  }
}

- (void)zoomOut:(id)sender {
  (void)sender;
  if (!self.webView) return;
  CGFloat next = MAX(0.5, self.webView.pageZoom - 0.1);
  self.webView.pageZoom = next;
  if (self.persistState && self.zoomDefaultsKey.length > 0) {
    [[NSUserDefaults standardUserDefaults] setDouble:(double)next forKey:self.zoomDefaultsKey];
  }
}

- (void)zoomReset:(id)sender {
  (void)sender;
  if (!self.webView) return;
  self.webView.pageZoom = 1.0;
  if (self.persistState && self.zoomDefaultsKey.length > 0) {
    [[NSUserDefaults standardUserDefaults] setDouble:1.0 forKey:self.zoomDefaultsKey];
  }
}

- (void)windowWillClose:(NSNotification *)notification {
  (void)notification;
  if (self.mouseNavMonitor) {
    [NSEvent removeMonitor:self.mouseNavMonitor];
    self.mouseNavMonitor = nil;
  }
  @try {
    [self.webView removeObserver:self forKeyPath:@"title"];
  } @catch (__unused NSException *e) {}
  [self.watchTimer invalidate];
  [NSApp stop:nil];
  post_wakeup_event();
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
  (void)sender;
  // Return NO so [NSApp run] exits via [NSApp stop:nil] in windowWillClose:
  // and caller cleanup (e.g. removing desktop.url / stopping local server) runs.
  return NO;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
  (void)sender;
  if (self.window) {
    [self.window close];
  } else {
    [NSApp stop:nil];
    post_wakeup_event();
  }
  return NSTerminateCancel;
}

- (void)pollServer:(NSTimer *)timer {
  (void)timer;
  if (self.checkExit && self.checkExit(self.checkCtx) != 0) {
    self.exitCode = 1;
    [self.watchTimer invalidate];
    [self.window close];
    [NSApp stop:nil];
    post_wakeup_event();
  }
}

- (WKWebView *)webView:(WKWebView *)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)navigationAction
                    windowFeatures:(WKWindowFeatures *)windowFeatures {
  (void)webView;
  (void)configuration;
  (void)windowFeatures;
  NSURL *u = navigationAction.request.URL;
  if (self.openExternalLinks && is_safe_http_url(u)) {
    [[NSWorkspace sharedWorkspace] openURL:u];
  }
  return nil;
}

- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
  (void)webView;
  NSURL *u = navigationAction.request.URL;
  NSString *scheme = [[u scheme] lowercaseString];
#if defined(__MAC_11_3)
  if (@available(macOS 11.3, *)) {
    if (navigationAction.shouldPerformDownload &&
        (is_safe_http_url(u) || [scheme isEqualToString:@"blob"])) {
      decisionHandler(WKNavigationActionPolicyDownload);
      return;
    }
  }
#endif
  if (self.allowedOrigin.length == 0) {
    if ([scheme isEqualToString:@"about"]) {
      decisionHandler(WKNavigationActionPolicyAllow);
      return;
    }
    if (self.openExternalLinks && is_safe_http_url(u) &&
        navigationAction.navigationType == WKNavigationTypeLinkActivated) {
      [[NSWorkspace sharedWorkspace] openURL:u];
    }
    decisionHandler(WKNavigationActionPolicyCancel);
    return;
  }
  if (is_allowed_origin_url(u, self.allowedOrigin)) {
    decisionHandler(WKNavigationActionPolicyAllow);
    return;
  }
  if (self.openExternalLinks && is_safe_http_url(u) &&
      navigationAction.navigationType == WKNavigationTypeLinkActivated) {
    [[NSWorkspace sharedWorkspace] openURL:u];
  }
  decisionHandler(WKNavigationActionPolicyCancel);
}

#if defined(__MAC_11_3)
- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationResponse:(WKNavigationResponse *)navigationResponse
                      decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
  (void)webView;
  if (@available(macOS 11.3, *)) {
    if (!navigationResponse.canShowMIMEType) {
      decisionHandler(WKNavigationResponsePolicyDownload);
      return;
    }
    if ([navigationResponse.response isKindOfClass:[NSHTTPURLResponse class]]) {
      NSHTTPURLResponse *httpResp = (NSHTTPURLResponse *)navigationResponse.response;
      NSString *disp = [[httpResp valueForHTTPHeaderField:@"Content-Disposition"] lowercaseString];
      if (disp && [disp containsString:@"attachment"]) {
        decisionHandler(WKNavigationResponsePolicyDownload);
        return;
      }
    }
  }
  decisionHandler(WKNavigationResponsePolicyAllow);
}

- (void)webView:(WKWebView *)webView
    navigationAction:(WKNavigationAction *)navigationAction
    didBecomeDownload:(WKDownload *)download API_AVAILABLE(macos(11.3)) {
  (void)webView;
  (void)navigationAction;
  download.delegate = self;
}

- (void)webView:(WKWebView *)webView
    navigationResponse:(WKNavigationResponse *)navigationResponse
     didBecomeDownload:(WKDownload *)download API_AVAILABLE(macos(11.3)) {
  (void)webView;
  (void)navigationResponse;
  download.delegate = self;
}

- (void)download:(WKDownload *)download
    decideDestinationUsingResponse:(NSURLResponse *)response
                 suggestedFilename:(NSString *)suggestedFilename
                 completionHandler:(void (^)(NSURL * _Nullable destination))completionHandler
    API_AVAILABLE(macos(11.3)) {
  (void)download;
  (void)response;
  NSString *name = (suggestedFilename && suggestedFilename.length > 0) ? suggestedFilename : @"download";
  NSSavePanel *panel = [NSSavePanel savePanel];
  [panel setNameFieldStringValue:name];
  [panel setCanCreateDirectories:YES];
  if (self.window) {
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
      completionHandler(result == NSModalResponseOK ? [panel URL] : nil);
    }];
  } else {
    NSModalResponse result = [panel runModal];
    completionHandler(result == NSModalResponseOK ? [panel URL] : nil);
  }
}
#endif

- (void)webView:(WKWebView *)webView
    runJavaScriptAlertPanelWithMessage:(NSString *)message
                      initiatedByFrame:(WKFrameInfo *)frame
                     completionHandler:(void (^)(void))completionHandler {
  (void)webView;
  (void)frame;
  NSAlert *alert = [[NSAlert alloc] init];
  [alert setMessageText:self.appTitle];
  [alert setInformativeText:message ? message : @""];
  [alert addButtonWithTitle:@"OK"];
  [alert runModal];
  completionHandler();
}

- (void)webView:(WKWebView *)webView
    runJavaScriptConfirmPanelWithMessage:(NSString *)message
                        initiatedByFrame:(WKFrameInfo *)frame
                       completionHandler:(void (^)(BOOL result))completionHandler {
  (void)webView;
  (void)frame;
  NSAlert *alert = [[NSAlert alloc] init];
  [alert setMessageText:self.appTitle];
  [alert setInformativeText:message ? message : @""];
  [alert addButtonWithTitle:@"OK"];
  [alert addButtonWithTitle:@"Cancel"];
  NSModalResponse resp = [alert runModal];
  completionHandler(resp == NSAlertFirstButtonReturn);
}

@end

static void setup_main_menu(NSString *appTitle) {
  NSMenu *menubar = [[NSMenu alloc] init];

  NSMenuItem *appItem = [[NSMenuItem alloc] init];
  [menubar addItem:appItem];
  NSMenu *appMenu = [[NSMenu alloc] initWithTitle:appTitle];
  [appMenu addItemWithTitle:[NSString stringWithFormat:@"About %@", appTitle]
                     action:@selector(orderFrontStandardAboutPanel:)
              keyEquivalent:@""];
  [appMenu addItem:[NSMenuItem separatorItem]];
  [appMenu addItemWithTitle:[NSString stringWithFormat:@"Hide %@", appTitle]
                     action:@selector(hide:)
              keyEquivalent:@"h"];
  NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others"
                                              action:@selector(hideOtherApplications:)
                                       keyEquivalent:@"h"];
  [hideOthers setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagOption)];
  [appMenu addItemWithTitle:@"Show All"
                     action:@selector(unhideAllApplications:)
              keyEquivalent:@""];
  [appMenu addItem:[NSMenuItem separatorItem]];
  [appMenu addItemWithTitle:[NSString stringWithFormat:@"Quit %@", appTitle]
                     action:@selector(terminate:)
              keyEquivalent:@"q"];
  [appItem setSubmenu:appMenu];

  NSMenuItem *fileItem = [[NSMenuItem alloc] init];
  [menubar addItem:fileItem];
  NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
  NSMenuItem *closeWindow = [fileMenu addItemWithTitle:@"Close Window"
                                                action:@selector(performClose:)
                                         keyEquivalent:@"w"];
  [closeWindow setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagShift)];
  [fileItem setSubmenu:fileMenu];

  NSMenuItem *editItem = [[NSMenuItem alloc] init];
  [menubar addItem:editItem];
  NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
  [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
  [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
  [editMenu addItem:[NSMenuItem separatorItem]];
  [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
  [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
  [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
  [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
  [editItem setSubmenu:editMenu];

  NSMenuItem *viewItem = [[NSMenuItem alloc] init];
  [menubar addItem:viewItem];
  NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
  [viewMenu addItemWithTitle:@"Zoom In" action:@selector(zoomIn:) keyEquivalent:@"+"];
  [viewMenu addItemWithTitle:@"Zoom Out" action:@selector(zoomOut:) keyEquivalent:@"-"];
  [viewMenu addItemWithTitle:@"Actual Size" action:@selector(zoomReset:) keyEquivalent:@"0"];
  [viewItem setSubmenu:viewMenu];

  NSMenuItem *windowItem = [[NSMenuItem alloc] init];
  [menubar addItem:windowItem];
  NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
  [windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@""];
  [windowMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
  [windowMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *fullScreen = [windowMenu addItemWithTitle:@"Enter Full Screen"
                                                 action:@selector(toggleFullScreen:)
                                          keyEquivalent:@"f"];
  [fullScreen setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagControl)];
  [windowMenu addItem:[NSMenuItem separatorItem]];
  [windowMenu addItemWithTitle:@"Bring All to Front" action:@selector(arrangeInFront:) keyEquivalent:@""];
  [windowItem setSubmenu:windowMenu];
  [NSApp setWindowsMenu:windowMenu];

  [NSApp setMainMenu:menubar];
}

int kit_webview_macos_self_exe(uint8_t *buf, int cap) {
  if (!buf || cap <= 1) return 0;
  uint32_t size = (uint32_t)cap;
  if (_NSGetExecutablePath((char *)buf, &size) != 0) return 0;
  return (int)strlen((const char *)buf);
}

int kit_webview_macos_run(const KitWebviewNativeConfig *in_cfg) {
  if (!in_cfg) return 1;
  @autoreleasepool {
    NSString *appId = ns_or_default(in_cfg->app_id, @"app");
    NSString *appTitle = ns_or_default(in_cfg->title, appId);
    int w = in_cfg->width > 0 ? in_cfg->width : 1280;
    int h = in_cfg->height > 0 ? in_cfg->height : 820;

    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    setup_main_menu(appTitle);

    NSRect frame = NSMakeRect(0, 0, w, h);
    NSWindowStyleMask style =
        NSWindowStyleMaskTitled |
        NSWindowStyleMaskClosable |
        NSWindowStyleMaskMiniaturizable |
        NSWindowStyleMaskResizable;
    NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                   styleMask:style
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    [window setTitle:appTitle];
    if (in_cfg->min_width > 0 || in_cfg->min_height > 0) {
      [window setContentMinSize:NSMakeSize(in_cfg->min_width > 0 ? in_cfg->min_width : 320,
                                           in_cfg->min_height > 0 ? in_cfg->min_height : 240)];
    }
    [window center];
    if (in_cfg->persist_state) {
      [window setFrameAutosaveName:[NSString stringWithFormat:@"%@.MainWindow", appId]];
    }

    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    if (in_cfg->devtools) {
      [cfg.preferences setValue:@YES forKey:@"developerExtrasEnabled"];
    }
    WKWebView *view = [[WKWebView alloc] initWithFrame:frame configuration:cfg];
    if (in_cfg->user_agent && in_cfg->user_agent[0] != '\0') {
      NSString *ua = [NSString stringWithUTF8String:in_cfg->user_agent];
      if (ua) view.customUserAgent = ua;
    }
    NSString *zoomKey = [NSString stringWithFormat:@"%@.PageZoom", appId];
    if (in_cfg->persist_state) {
      if (@available(macOS 11.0, *)) {
        double savedZoom = [[NSUserDefaults standardUserDefaults] doubleForKey:zoomKey];
        if (savedZoom >= 0.5 && savedZoom <= 2.5) {
          view.pageZoom = (CGFloat)savedZoom;
        }
      }
    }
    [view setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    [window setContentView:view];

    KitWebviewAppDelegate *delegate = [[KitWebviewAppDelegate alloc] init];
    delegate.window = window;
    delegate.webView = view;
    delegate.appTitle = appTitle;
    if ((!in_cfg->html || in_cfg->html[0] == '\0') && in_cfg->url && in_cfg->url[0] != '\0') {
      NSString *uStr = [NSString stringWithUTF8String:in_cfg->url];
      NSURL *u = uStr ? [NSURL URLWithString:uStr] : nil;
      delegate.allowedOrigin = extract_origin_ns(u);
    }
    delegate.zoomDefaultsKey = zoomKey;
    delegate.mouseNavEvent = in_cfg->mouse_nav_event ? [NSString stringWithUTF8String:in_cfg->mouse_nav_event] : nil;
    delegate.openExternalLinks = in_cfg->open_external_links != 0;
    delegate.persistState = in_cfg->persist_state != 0;
    delegate.checkExit = in_cfg->check_exit;
    delegate.checkCtx = in_cfg->check_exit_ctx;
    delegate.exitCode = 0;

    [view addObserver:delegate forKeyPath:@"title" options:NSKeyValueObservingOptionNew context:NULL];
    [view setUIDelegate:delegate];
    [view setNavigationDelegate:delegate];
    [window setDelegate:delegate];
    [NSApp setDelegate:delegate];

    if (delegate.mouseNavEvent && delegate.mouseNavEvent.length > 0) {
      NSString *evSafe = escape_js_single_quoted(delegate.mouseNavEvent);
      __weak KitWebviewAppDelegate *weakDelegate = delegate;
      delegate.mouseNavMonitor = [NSEvent
          addLocalMonitorForEventsMatchingMask:(NSEventMaskOtherMouseDown | NSEventMaskOtherMouseUp)
                                       handler:^NSEvent *(NSEvent *event) {
                                         KitWebviewAppDelegate *strong = weakDelegate;
                                         if (!strong || !strong.webView || event.window != strong.window) {
                                           return event;
                                         }
                                         NSInteger btn = [event buttonNumber];
                                         if (btn != 3 && btn != 4) return event;
                                         if (event.type == NSEventTypeOtherMouseDown) {
                                           NSString *dir = btn == 3 ? @"back" : @"forward";
                                           NSString *js = [NSString stringWithFormat:
                                               @"window.dispatchEvent(new CustomEvent('%@',{detail:'%@'}))",
                                               evSafe, dir];
                                           [strong.webView evaluateJavaScript:js completionHandler:nil];
                                         }
                                         return nil;
                                       }];
    }

    if (in_cfg->html && in_cfg->html[0] != '\0') {
      NSString *s = [NSString stringWithUTF8String:in_cfg->html];
      if (s) {
        [view loadHTMLString:s baseURL:nil];
      }
    } else if (in_cfg->url && in_cfg->url[0] != '\0') {
      NSString *uStr = [NSString stringWithUTF8String:in_cfg->url];
      NSURL *u = uStr ? [NSURL URLWithString:uStr] : nil;
      if (is_safe_http_url(u)) {
        [view loadRequest:[NSURLRequest requestWithURL:u]];
      }
    }

    if (in_cfg->check_exit) {
      delegate.watchTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                             target:delegate
                                                           selector:@selector(pollServer:)
                                                           userInfo:nil
                                                            repeats:YES];
    }

    [window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [NSApp run];
    [view setUIDelegate:nil];
    [view setNavigationDelegate:nil];
    [window setDelegate:nil];
    [NSApp setDelegate:nil];
    return delegate.exitCode;
  }
}
