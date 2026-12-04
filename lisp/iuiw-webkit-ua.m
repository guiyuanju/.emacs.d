/* iuiw-webkit-ua.m --- Emacs module: give xwidget's WKWebViews a current UA.

   nsxwidget.m sets every webview's customUserAgent to Safari 11, with no
   way to change it from Lisp.  Google refuses to sign in such an old
   browser, and YouTube and Instagram warn about it.  This module replaces
   -[WKWebView setCustomUserAgent:] so webviews created later get the UA
   given here, and sets it on the webviews already shown in a window
   (hidden ones are not in any view tree; set it again once shown).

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

int
emacs_module_init (struct emacs_runtime *runtime)
{
  if (runtime->size < sizeof (*runtime))
    return 1;
  emacs_env *env = runtime->get_environment (runtime);
  if (env->size < sizeof (*env))
    return 2;
  emacs_value fn = env->make_function
    (env, 1, 1, Fset_user_agent,
     "Make xwidget webviews send user agent UA.\n"
     "Applies to webviews created later and to those shown now;\n"
     "returns how many shown ones it set.\n\n(fn UA)", NULL);
  emacs_value args[] = { env->intern (env, "iuiw-webkit-set-user-agent"), fn };
  env->funcall (env, env->intern (env, "defalias"), 2, args);
  emacs_value feature = env->intern (env, "iuiw-webkit-ua");
  env->funcall (env, env->intern (env, "provide"), 1, &feature);
  return 0;
}
