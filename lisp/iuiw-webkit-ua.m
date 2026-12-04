/* iuiw-webkit-ua.m --- Emacs module: give xwidget's WKWebViews a current UA.

   nsxwidget.m sets every webview's customUserAgent to Safari 11, with no
   way to change it from Lisp.  Google refuses to sign in such an old
   browser, and YouTube and Instagram warn about it.  This module replaces
   -[WKWebView setCustomUserAgent:] so webviews created later get the UA
   given here, and sets it on the webviews already shown in a window
   (hidden ones are not in any view tree; set it again once shown).
   It also gives pages real popups (see "Popups" below) and
   real clicks (`iuiw-webkit-click').

   Build: see `iuiw-webapp--ua-module' in iuiw-webapp.el.  */

#include <emacs-module.h>
#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

int plugin_is_GPL_compatible;

static NSString *user_agent = nil;
static IMP original_setter = NULL;

static void
set_custom_user_agent (id self, SEL cmd, NSString *value)
{
  ((void (*) (id, SEL, NSString *)) original_setter)
    (self, cmd, user_agent ? user_agent : value);
}

static void
set_in_view (NSView *view, intmax_t *count)
{
  if ([view isKindOfClass:[WKWebView class]])
    {
      [(WKWebView *) view setCustomUserAgent:user_agent];
      (*count)++;
    }
  for (NSView *sub in view.subviews)
    set_in_view (sub, count);
}

static emacs_value
Fset_user_agent (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  ptrdiff_t size = 0;
  if (!env->copy_string_contents (env, args[0], NULL, &size))
    return env->intern (env, "nil");
  char *buffer = malloc (size);
  env->copy_string_contents (env, args[0], buffer, &size);
  NSString *ua = [[NSString alloc] initWithUTF8String:buffer];
  free (buffer);
  [user_agent release];
  user_agent = ua;

  if (!original_setter)
    {
      Method m = class_getInstanceMethod ([WKWebView class],
                                          @selector (setCustomUserAgent:));
      original_setter = method_setImplementation (m, (IMP) set_custom_user_agent);
    }

  intmax_t count = 0;
  for (NSWindow *window in [NSApp windows])
    if (window.contentView)
      set_in_view (window.contentView, &count);
  return env->make_integer (env, count);
}

static WKWebView *
webview_at (NSWindow *window, NSPoint point)
{
  NSView *hit = [window.contentView hitTest:point];
  for (; hit; hit = hit.superview)
    if ([hit isKindOfClass:[WKWebView class]])
      return (WKWebView *) hit;
  return nil;
}

static double
number (emacs_env *env, emacs_value value)
{
  if (env->eq (env, env->type_of (env, value), env->intern (env, "integer")))
    return (double) env->extract_integer (env, value);
  return env->extract_float (env, value);
}

/* A click a page can't tell from the mouse's (isTrusted), for pages that
   ignore element.click(), as YouTube's skip button.  Given straight to
   the webview: through the window, a click on an inactive Emacs only
   activates it.  Does not move the pointer.  */
static emacs_value
Fclick (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  double x = number (env, args[0]), y = number (env, args[1]);
  if (env->non_local_exit_check (env) != emacs_funcall_exit_return)
    return env->intern (env, "nil");
  for (NSWindow *window in [NSApp windows])
    {
      if (!window.visible || !window.contentView)
        continue;
      NSPoint point = NSMakePoint (x, window.contentView.frame.size.height - y);
      WKWebView *view = webview_at (window, point);
      if (!view)
        continue;
      NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
      NSEvent *down = [NSEvent
        mouseEventWithType:NSEventTypeLeftMouseDown location:point modifierFlags:0
                 timestamp:now windowNumber:window.windowNumber context:nil
               eventNumber:0 clickCount:1 pressure:1];
      NSEvent *up = [NSEvent
        mouseEventWithType:NSEventTypeLeftMouseUp location:point modifierFlags:0
                 timestamp:now windowNumber:window.windowNumber context:nil
               eventNumber:0 clickCount:1 pressure:0];
      [view mouseDown:down];
      [view mouseUp:up];
      return env->intern (env, "t");
    }
  return env->intern (env, "nil");
}

/* Popups.  XwWebView's createWebView loads every new window into itself
   and returns nil, so a popup has no window.opener: "Sign in with Google"
   on X (ux_mode=popup) goes blank after picking the account, as the
   popup can't hand the result back.  Here a window a script opens
   (window.open) gets a real webview, with WebKit's configuration so the
   opener link holds, in its own window that closes with window.close().
   Link clicks (target=_blank) still go to XwWebView, which keeps
   external links going to `browse-url'.  */

static IMP original_create = NULL;
static NSMutableArray *popup_windows = nil;

@interface IuiwPopup : NSObject <WKUIDelegate, NSWindowDelegate>
@end

static WKWebView *open_popup (WKWebViewConfiguration *configuration,
                              WKWindowFeatures *features);

@implementation IuiwPopup
- (WKWebView *)webView:(WKWebView *)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)action
                    windowFeatures:(WKWindowFeatures *)features
{
  return open_popup (configuration, features);
}

- (void)webViewDidClose:(WKWebView *)webView
{
  [webView.window close];
}

- (void)windowWillClose:(NSNotification *)notification
{
  NSWindow *window = notification.object;
  window.delegate = nil;
  ((WKWebView *) window.contentView).UIDelegate = nil;
  [popup_windows removeObject:window];
  [self release];
}
@end

static WKWebView *
open_popup (WKWebViewConfiguration *configuration, WKWindowFeatures *features)
{
  CGFloat width = features.width ? features.width.doubleValue : 500;
  CGFloat height = features.height ? features.height.doubleValue : 650;
  NSWindow *window = [[NSWindow alloc]
    initWithContentRect:NSMakeRect (0, 0, width, height)
              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                         | NSWindowStyleMaskResizable)
                backing:NSBackingStoreBuffered defer:NO];
  window.releasedWhenClosed = NO;
  WKWebView *view = [[WKWebView alloc] initWithFrame:NSMakeRect (0, 0, width, height)
                                       configuration:configuration];
  if (user_agent)
    view.customUserAgent = user_agent;
  IuiwPopup *delegate = [[IuiwPopup alloc] init];
  view.UIDelegate = delegate;
  window.delegate = delegate;
  window.contentView = view;
  [view release];
  [window bind:NSTitleBinding toObject:view withKeyPath:@"title" options:nil];
  NSWindow *parent = [NSApp keyWindow] ? [NSApp keyWindow] : [NSApp mainWindow];
  if (parent)
    {
      NSRect p = parent.frame;
      [window setFrameOrigin:NSMakePoint (NSMidX (p) - width / 2,
                                          NSMidY (p) - height / 2)];
    }
  else
    [window center];
  if (!popup_windows)
    popup_windows = [[NSMutableArray alloc] init];
  [popup_windows addObject:window];
  [window release];
  [NSApp activateIgnoringOtherApps:YES];
  [window makeKeyAndOrderFront:nil];
  return view;
}

static WKWebView *
xw_create (id self, SEL cmd, WKWebView *webView,
           WKWebViewConfiguration *configuration,
           WKNavigationAction *action, WKWindowFeatures *features)
{
  if (action.navigationType != WKNavigationTypeLinkActivated)
    return open_popup (configuration, features);
  if (original_create)
    return ((WKWebView *(*) (id, SEL, WKWebView *, WKWebViewConfiguration *,
                             WKNavigationAction *, WKWindowFeatures *))
            original_create) (self, cmd, webView, configuration, action, features);
  [webView loadRequest:action.request];
  return nil;
}

static void
install_popups (void)
{
  Class xw = objc_getClass ("XwWebView");
  if (!xw)
    return;
  SEL sel = @selector (webView:createWebViewWithConfiguration:forNavigationAction:windowFeatures:);
  Method m = class_getInstanceMethod (xw, sel);
  if (m)
    original_create = method_setImplementation (m, (IMP) xw_create);
  else
    class_addMethod (xw, sel, (IMP) xw_create, "@@:@@@@");
}

int
emacs_module_init (struct emacs_runtime *runtime)
{
  if (runtime->size < sizeof (*runtime))
    return 1;
  emacs_env *env = runtime->get_environment (runtime);
  if (env->size < sizeof (*env))
    return 2;
  install_popups ();
  emacs_value fn = env->make_function
    (env, 1, 1, Fset_user_agent,
     "Make xwidget webviews send user agent UA.\n"
     "Applies to webviews created later and to those shown now;\n"
     "returns how many shown ones it set.\n\n(fn UA)", NULL);
  emacs_value args[] = { env->intern (env, "iuiw-webkit-set-user-agent"), fn };
  env->funcall (env, env->intern (env, "defalias"), 2, args);
  emacs_value click = env->make_function
    (env, 2, 2, Fclick,
     "Click the webview at X, Y, pixels from the frame's top left.\n"
     "The page sees a real click.  Returns nil when no webview is there.\n\n"
     "(fn X Y)", NULL);
  emacs_value click_args[] = { env->intern (env, "iuiw-webkit-click"), click };
  env->funcall (env, env->intern (env, "defalias"), 2, click_args);
  emacs_value feature = env->intern (env, "iuiw-webkit-ua");
  env->funcall (env, env->intern (env, "provide"), 1, &feature);
  return 0;
}
