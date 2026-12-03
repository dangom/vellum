// vellum-module.m --- A WKWebView laid over an Emacs window
//
// The module is deliberately small.  It owns web views, places them over
// rectangles of an Emacs frame, runs JavaScript in them, and passes their
// messages back to Emacs through a pipe.  Everything about PDFs lives in
// web/ (the viewer) and vellum.el (the mode).
//
// The views never take keyboard focus: keys always belong to Emacs.

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#include <emacs-module.h>
#include <unistd.h>
#include <errno.h>

int plugin_is_GPL_compatible;

static NSString *const kScheme = @"vellum";
static NSString *const kOrigin = @"vellum://app";

// The viewer runs pdf.js on files that may come from anywhere, so whatever
// runs in it is held to what it needs: its own files, and no network, no
// eval, no plug-ins.  The policy comes with every response, the worker's too.
static NSString *const kPolicy =
  @"default-src 'none'; "
  @"script-src vellum: 'wasm-unsafe-eval'; worker-src vellum:; connect-src vellum:; "
  @"img-src vellum: data: blob:; font-src vellum: data: blob:; "
  @"style-src vellum: 'unsafe-inline'; base-uri 'none'; form-action 'none'";

#pragma mark - Serving the viewer and the PDFs

// vellum://app/<path>   a file of the viewer, under the assets directory
// vellum://file/<path>  a PDF Emacs has allowed this view to read
@interface VellumSchemeHandler : NSObject <WKURLSchemeHandler>
@property (copy) NSString *assets;
@property (strong) NSMutableSet<NSString *> *files;
@end

@implementation VellumSchemeHandler

static NSString *VellumMimeType(NSString *path) {
  static NSDictionary *types;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    types = @{
      @"html": @"text/html", @"css": @"text/css",
      @"js": @"text/javascript", @"mjs": @"text/javascript",
      @"json": @"application/json", @"svg": @"image/svg+xml",
      @"png": @"image/png", @"gif": @"image/gif",
      @"wasm": @"application/wasm", @"pdf": @"application/pdf",
      @"ftl": @"text/plain",
    };
  });
  return types[path.pathExtension.lowercaseString] ?: @"application/octet-stream";
}

- (void)webView:(WKWebView *)webView startURLSchemeTask:(id<WKURLSchemeTask>)task {
  NSURL *url = task.request.URL;
  NSString *path = nil;
  if ([url.host isEqualToString:@"app"]) {
    path = [[self.assets stringByAppendingPathComponent:url.path] stringByStandardizingPath];
    if (![path hasPrefix:self.assets]) path = nil;
  } else if ([url.host isEqualToString:@"file"]) {
    if ([self.files containsObject:url.path.stringByStandardizingPath]) path = url.path;
  }
  NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
  if (!data) {
    [task didFailWithError:[NSError errorWithDomain:NSURLErrorDomain
                                               code:NSURLErrorFileDoesNotExist
                                           userInfo:nil]];
    return;
  }
  NSDictionary *headers = @{
    @"Content-Type": VellumMimeType(path),
    @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)data.length],
    @"Access-Control-Allow-Origin": kOrigin,
    @"Content-Security-Policy": kPolicy,
    @"Cache-Control": @"no-store",
  };
  NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:url
                                                            statusCode:200
                                                           HTTPVersion:@"HTTP/1.1"
                                                          headerFields:headers];
  [task didReceiveResponse:response];
  [task didReceiveData:data];
  [task didFinish];
}

- (void)webView:(WKWebView *)webView stopURLSchemeTask:(id<WKURLSchemeTask>)task {
}

@end

#pragma mark - The view

@interface VellumWebView : WKWebView
@property NSTimeInterval lastClick;   // system uptime of the last real click
@end

@implementation VellumWebView
// Keys stay with Emacs; the mouse and the trackpad are all this view hears.
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)becomeFirstResponder { return NO; }
- (void)willOpenMenu:(NSMenu *)menu withEvent:(NSEvent *)event { [menu removeAllItems]; }
// Clicks are seen here, outside the page, where no script can make them up.
- (void)mouseUp:(NSEvent *)event {
  self.lastClick = event.timestamp;
  [super mouseUp:event];
}
@end

@interface VellumView : NSObject <WKScriptMessageHandler, WKNavigationDelegate>
@property (copy) NSString *ident;
@property (strong) VellumWebView *webView;
@property (strong) VellumSchemeHandler *handler;
@property int fd;
@property (strong) dispatch_queue_t writer;
@end

@implementation VellumView

// A message is written on a queue of its own, in order.  Emacs reads the
// pipe on the main thread, the thread this is called on: a message longer
// than the pipe holds, written here, would wait for a reader that is
// waiting for it.
- (void)send:(NSDictionary *)message {
  if (self.fd < 0) return;
  NSMutableDictionary *m = [message mutableCopy];
  m[@"id"] = self.ident;
  NSData *json = [NSJSONSerialization dataWithJSONObject:m options:0 error:nil];
  if (!json) return;
  NSMutableData *line = [json mutableCopy];
  [line appendBytes:"\n" length:1];
  int fd = self.fd;
  dispatch_async(self.writer, ^{
    const char *bytes = line.bytes;
    size_t left = line.length;
    while (left > 0) {
      ssize_t n = write(fd, bytes, left);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) break;
      bytes += n;
      left -= (size_t)n;
    }
  });
}

// The pipe is closed after whatever is still being written to it.
- (void)closeChannel {
  int fd = self.fd;
  self.fd = -1;
  if (fd >= 0) dispatch_async(self.writer, ^{ close(fd); });
}

// Only the viewer itself speaks, and not in the module's name: what the
// module alone reports (a link, a crash, a snapshot) a page cannot claim.
- (void)userContentController:(WKUserContentController *)controller
      didReceiveScriptMessage:(WKScriptMessage *)message {
  static NSSet *reserved;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ reserved = [NSSet setWithObjects:@"link", @"crashed", @"snapshot", nil]; });
  if (!message.frameInfo.isMainFrame) return;
  if (![message.frameInfo.request.URL.host isEqualToString:@"app"]) return;
  if (![message.body isKindOfClass:[NSDictionary class]]) return;
  id type = message.body[@"type"];
  if (![type isKindOfClass:[NSString class]] || [reserved containsObject:type]) return;
  [self send:message.body];
}

// The viewer is the only page this view shows.  A link out of it is Emacs's
// to open, but only a web or mail address, and only just after a real click:
// a page cannot send the browser anywhere by itself.
- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
  NSURL *url = action.request.URL;
  NSString *scheme = url.scheme.lowercaseString;
  if (([scheme isEqualToString:kScheme] && [url.host isEqualToString:@"app"])
      || [url.absoluteString isEqualToString:@"about:blank"]) {
    decide(WKNavigationActionPolicyAllow);
    return;
  }
  decide(WKNavigationActionPolicyCancel);
  NSTimeInterval since = NSProcessInfo.processInfo.systemUptime - self.webView.lastClick;
  if ([@[@"http", @"https", @"mailto"] containsObject:scheme] && since >= 0 && since < 2) {
    self.webView.lastClick = 0;
    [self send:@{@"type": @"link", @"url": url.absoluteString ?: @""}];
  }
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
  [self send:@{@"type": @"crashed"}];
}

@end

static NSMutableDictionary<NSString *, VellumView *> *views;

#pragma mark - Finding Emacs's own view

static NSView *VellumFindEmacsView(NSView *view) {
  if ([NSStringFromClass([view class]) isEqualToString:@"EmacsView"]) return view;
  for (NSView *sub in view.subviews) {
    NSView *found = VellumFindEmacsView(sub);
    if (found) return found;
  }
  return nil;
}

// The Emacs frame whose outer edges are nearest LEFT, TOP, WIDTH, HEIGHT
// (in Emacs's screen coordinates: origin at the primary display's top left).
static NSView *VellumEmacsViewAt(double left, double top, double width, double height) {
  CGFloat primary = NSScreen.screens.firstObject.frame.size.height;
  NSView *best = nil;
  double bestDistance = INFINITY;
  for (NSWindow *window in NSApp.windows) {
    if (!window.isVisible || window.parentWindow) continue;
    NSView *view = VellumFindEmacsView(window.contentView);
    if (!view) continue;
    NSRect f = window.frame;
    double distance = fabs(f.origin.x - left) + fabs((primary - NSMaxY(f)) - top)
      + fabs(f.size.width - width) + fabs(f.size.height - height);
    if (distance < bestDistance) {
      bestDistance = distance;
      best = view;
    }
  }
  return best;
}

#pragma mark - Lisp helpers

static NSString *VellumString(emacs_env *env, emacs_value value) {
  ptrdiff_t size = 0;
  if (!env->copy_string_contents(env, value, NULL, &size)) {
    env->non_local_exit_clear(env);
    return @"";
  }
  char *buffer = malloc((size_t)size);
  env->copy_string_contents(env, value, buffer, &size);
  NSString *string = [NSString stringWithUTF8String:buffer] ?: @"";
  free(buffer);
  return string;
}

static double VellumNumber(emacs_env *env, emacs_value value) {
  emacs_value type = env->type_of(env, value);
  if (env->eq(env, type, env->intern(env, "float"))) return env->extract_float(env, value);
  return (double)env->extract_integer(env, value);
}

static emacs_value Qnil(emacs_env *env) { return env->intern(env, "nil"); }
static emacs_value Qt(emacs_env *env) { return env->intern(env, "t"); }

#pragma mark - Lisp functions

// (vellum-module-create ID ASSETS URL CHANNEL)
static emacs_value Fcreate(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  @autoreleasepool {
    NSString *ident = VellumString(env, args[0]);
    NSString *assets = [VellumString(env, args[1]) stringByStandardizingPath];
    NSString *url = VellumString(env, args[2]);
    int fd = env->open_channel(env, args[3]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return) return Qnil(env);

    VellumView *view = [VellumView new];
    view.ident = ident;
    view.fd = fd;
    view.writer = dispatch_queue_create("vellum.writer", DISPATCH_QUEUE_SERIAL);
    view.handler = [VellumSchemeHandler new];
    view.handler.assets = assets;
    view.handler.files = [NSMutableSet new];

    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    [config setURLSchemeHandler:view.handler forURLScheme:kScheme];
    [config.userContentController addScriptMessageHandler:view name:@"vellum"];
    config.suppressesIncrementalRendering = YES;

    view.webView = [[VellumWebView alloc] initWithFrame:NSMakeRect(0, 0, 600, 800)
                                         configuration:config];
    view.webView.navigationDelegate = view;
    view.webView.allowsMagnification = NO;   // the viewer zooms the PDF itself
    view.webView.hidden = YES;
    // Nothing of the web view shows until the page has painted: Emacs's own
    // background stands in for it.
    [view.webView setValue:@NO forKey:@"drawsBackground"];
    if (@available(macOS 13.3, *)) view.webView.inspectable = YES;

    VellumView *old = views[ident];
    if (old) {
      [old.webView removeFromSuperview];
      [old closeChannel];
    }
    views[ident] = view;
    [view.webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:url]]];
    return Qt(env);
  }
}

// (vellum-module-place ID FRAME-LEFT FRAME-TOP FRAME-WIDTH FRAME-HEIGHT X Y WIDTH HEIGHT)
static emacs_value Fplace(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  @autoreleasepool {
    VellumView *view = views[VellumString(env, args[0])];
    if (!view) return Qnil(env);
    double n[8];
    for (int i = 0; i < 8; i++) n[i] = VellumNumber(env, args[i + 1]);
    NSView *emacs = VellumEmacsViewAt(n[0], n[1], n[2], n[3]);
    if (!emacs) return Qnil(env);
    NSRect rect = NSMakeRect(n[4], n[5], n[6], n[7]);
    if (!emacs.isFlipped) rect.origin.y = emacs.bounds.size.height - n[5] - n[7];
    if (view.webView.superview != emacs) {
      [view.webView removeFromSuperview];
      [emacs addSubview:view.webView];
    }
    if (!NSEqualRects(view.webView.frame, rect)) view.webView.frame = rect;
    view.webView.hidden = NO;
    return Qt(env);
  }
}

// (vellum-module-hide ID)
static emacs_value Fhide(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  @autoreleasepool {
    VellumView *view = views[VellumString(env, args[0])];
    if (!view) return Qnil(env);
    view.webView.hidden = YES;
    return Qt(env);
  }
}

// (vellum-module-destroy ID)
static emacs_value Fdestroy(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  @autoreleasepool {
    NSString *ident = VellumString(env, args[0]);
    VellumView *view = views[ident];
    if (!view) return Qnil(env);
    [view.webView.configuration.userContentController
        removeScriptMessageHandlerForName:@"vellum"];
    [view.webView removeFromSuperview];
    [view closeChannel];
    [views removeObjectForKey:ident];
    return Qt(env);
  }
}

// (vellum-module-allow ID FILE)
static emacs_value Fallow(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  @autoreleasepool {
    VellumView *view = views[VellumString(env, args[0])];
    if (!view) return Qnil(env);
    [view.handler.files addObject:VellumString(env, args[1]).stringByStandardizingPath];
    return Qt(env);
  }
}

// (vellum-module-eval ID JAVASCRIPT)
static emacs_value Feval(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  @autoreleasepool {
    VellumView *view = views[VellumString(env, args[0])];
    if (!view) return Qnil(env);
    NSString *script = VellumString(env, args[1]);
    __weak VellumView *weak = view;
    [view.webView evaluateJavaScript:script
                   completionHandler:^(id result, NSError *error) {
      if (error) {
        [weak send:@{@"type": @"error",
                     @"message": error.localizedDescription ?: @"JavaScript error",
                     @"detail": [error.userInfo[@"WKJavaScriptExceptionMessage"] description] ?: @""}];
      }
    }];
    return Qt(env);
  }
}

// (vellum-module-snapshot ID FILE)  -- a PNG of the view, for tests
static emacs_value Fsnapshot(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  @autoreleasepool {
    VellumView *view = views[VellumString(env, args[0])];
    if (!view) return Qnil(env);
    NSString *file = VellumString(env, args[1]);
    __weak VellumView *weak = view;
    [view.webView takeSnapshotWithConfiguration:nil
                              completionHandler:^(NSImage *image, NSError *error) {
      BOOL ok = NO;
      if (image) {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithData:image.TIFFRepresentation];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        ok = [png writeToFile:file atomically:YES];
      }
      [weak send:@{@"type": @"snapshot", @"file": file, @"ok": @(ok)}];
    }];
    return Qt(env);
  }
}

#pragma mark - Init

static void VellumDefun(emacs_env *env, const char *name, ptrdiff_t arity,
                        emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *),
                        const char *doc) {
  emacs_value args[] = {env->intern(env, name),
                        env->make_function(env, arity, arity, fn, doc, NULL)};
  env->funcall(env, env->intern(env, "defalias"), 2, args);
}

int emacs_module_init(struct emacs_runtime *runtime) {
  if (runtime->size < (ptrdiff_t)sizeof(*runtime)) return 1;
  emacs_env *env = runtime->get_environment(runtime);
  if (env->size < (ptrdiff_t)sizeof(struct emacs_env_28)) return 2;

  views = [NSMutableDictionary new];

  VellumDefun(env, "vellum-module-create", 4, Fcreate,
              "Create the web view ID showing URL.\n"
              "ASSETS is the viewer's directory; messages go to the pipe process CHANNEL.\n\n"
              "(fn ID ASSETS URL CHANNEL)");
  VellumDefun(env, "vellum-module-place", 9, Fplace,
              "Show the web view ID over a rectangle of an Emacs frame.\n"
              "The frame is the one whose outer edges are FRAME-LEFT, FRAME-TOP,\n"
              "FRAME-WIDTH and FRAME-HEIGHT; X, Y, WIDTH and HEIGHT are in the\n"
              "frame's native pixels.\n\n"
              "(fn ID FRAME-LEFT FRAME-TOP FRAME-WIDTH FRAME-HEIGHT X Y WIDTH HEIGHT)");
  VellumDefun(env, "vellum-module-hide", 1, Fhide, "Hide the web view ID.\n\n(fn ID)");
  VellumDefun(env, "vellum-module-destroy", 1, Fdestroy,
              "Destroy the web view ID.\n\n(fn ID)");
  VellumDefun(env, "vellum-module-allow", 2, Fallow,
              "Let the web view ID read FILE, as vellum://file/FILE.\n\n(fn ID FILE)");
  VellumDefun(env, "vellum-module-eval", 2, Feval,
              "Run JAVASCRIPT in the web view ID.\n\n(fn ID JAVASCRIPT)");
  VellumDefun(env, "vellum-module-snapshot", 2, Fsnapshot,
              "Write a PNG of the web view ID to FILE.\n\n(fn ID FILE)");

  emacs_value feature[] = {env->intern(env, "vellum-module")};
  env->funcall(env, env->intern(env, "provide"), 1, feature);
  return 0;
}
