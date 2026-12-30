/*
 * Copyright (C) 2026 Joseph Maloney
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* dladdr is glibc's GNU extension; the BSDs declare it anyway. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE 1
#endif
#include <dlfcn.h>

#import "WebView.h"
#import "GSWebRunLoop.h"
#import "WebFrameInternal.h"
#import "WebBackForwardListInternal.h"
#import "WebPreferences.h"
#import "WebCertificateInternal.h"
#import "WebDownloadInternal.h"
#import "GSWebNotification.h"
#import "WebUserContentInternal.h"
#import "GSWebDMABuf.h"
#import <GNUstepGUI/GSTheme.h>

#include <wpe/webkit.h>
#include <wpe/wpe-platform.h>
#include <wpe/headless/wpe-headless.h>
#include <xkbcommon/xkbcommon-keysyms.h>
#include <cairo/cairo.h>
#include <objc/runtime.h>
#include <dlfcn.h>

NSString * const WebViewProgressStartedNotification  = @"WebViewProgressStartedNotification";
NSString * const WebViewProgressFinishedNotification = @"WebViewProgressFinishedNotification";
NSString * const WebKitErrorDomain = @"WebKitErrorDomain";

typedef struct GSWebViewImpl {
    WPEDisplay      *display;
    WebKitWebView   *webView;
    BOOL             relatedPending;      /* made for window.open(), not yet handed to WebKit */
    BOOL             isPrivate;           /* uses sPrivateSession */
    NSInteger        optionChosen;        /* in the open <select> list; -1 for none */
    WebKitColorChooserRequest *colorRequest;   /* the <input type=color> being chosen */
    WPEView         *wpeView;
    cairo_surface_t *frame;     /* current frame: ARGB32 copy, or a dma-buf's pixmap */
    WPEBuffer       *frameBuffer; /* the dma-buf frame is, kept while shown */
    int              frameWidth, frameHeight;
    double           deviceScale;   /* what WebKit was last told; 0 before the first time */
    WebView         *owner;     /* unretained back-pointer */
    id               frameLoadDelegate;  /* unretained, per AppKit convention */
    WebFrame        *mainFrame;
    WebBackForwardList *backForwardList;
    WebPreferences  *preferences;
    NSString        *groupName;
    id               uiDelegate;          /* unretained, per AppKit convention */
    id               downloadDelegate;    /* unretained, per AppKit convention */
    id               policyDelegate;      /* unretained, per AppKit convention */
    NSMutableArray  *downloads;           /* the ones still running */
    BOOL             insecureContent;     /* since the last load started */
    BOOL             fullScreen;          /* the page is in full screen */
    NSImage         *icon;                /* the page's favicon */
    WebUserContentController *userContent;
    /* The page's own scroll bars, drawn by AppKit (see "Native scrollers"). */
    BOOL             nativeScrolling;     /* AppKit scrollers stand in for WebKit's */
    BOOL             scrollerOnLeft;      /* as NSScrollView places them */
    BOOL             horizontalShown;     /* the page is wider than the view */
    NSScroller      *vScroller, *hScroller;
    double           scrollX, scrollY;    /* the page's scroll position, CSS px */
    double           scrollWidth, scrollHeight, clientWidth, clientHeight;
    BOOL             scrollHandlerRegistered;
    WebKitUserScript *scrollScript;
    WebKitUserStyleSheet *scrollStyleSheet;
} GSWebViewImpl;

#define IMPL ((GSWebViewImpl *)_impl)

/* ---- SHM buffer -> frame ----------------------------------------------
 * WPE hands us premultiplied ARGB8888 little-endian, which is what cairo's
 * ARGB32 is on a little-endian machine: rows are copied as they are and the
 * frame is painted with cairo directly. Going through an NSBitmapImageRep
 * meant swapping red and blue here and swapping them back in the backend for
 * every pixel drawn, which kept a small machine busy while scrolling.
 */
#if G_BYTE_ORDER != G_LITTLE_ENDIAN
#error "WPE's ARGB8888 is cairo's ARGB32 only on little-endian machines"
#endif

static cairo_surface_t *newFrameSurface(int w, int h)
{
    return cairo_image_surface_create(CAIRO_FORMAT_ARGB32, w, h);
}

/* Copies rectangle r of the buffer into the frame. */
static BOOL copyFromSHM(WPEBufferSHM *shm, cairo_surface_t *frame, WPERectangle r)
{
    GBytes *bytes = wpe_buffer_shm_get_data(shm);
    gsize srcLen = 0;
    const unsigned char *src = bytes ? (const unsigned char *)g_bytes_get_data(bytes, &srcLen) : NULL;
    guint stride = wpe_buffer_shm_get_stride(shm);
    int h = cairo_image_surface_get_height(frame);
    int dstStride = cairo_image_surface_get_stride(frame);
    unsigned char *dst;

    if (!src || (gsize)stride * h > srcLen)
        return NO;
    cairo_surface_flush(frame);
    dst = cairo_image_surface_get_data(frame);
    for (int y = r.y; y < r.y + r.height; y++) {
        memcpy(dst + (size_t)y * dstStride + (size_t)r.x * 4,
               src + (size_t)y * stride + (size_t)r.x * 4, (size_t)r.width * 4);
    }
    cairo_surface_mark_dirty_rectangle(frame, r.x, r.y, r.width, r.height);
    return YES;
}

/* The bounding box of the pixels in which the buffer differs from the
 * frame on screen; NO when none does. For frames WebKit sends without
 * damage: a composited animation (a pulsing dot on Wikipedia) recomposites
 * the page sixty times a second without telling what moved, and copying and
 * drawing the whole view for it kept a small machine busy. Comparing costs
 * one pass over the frame; drawing it would cost several. */
static BOOL changedRectFromSHM(WPEBufferSHM *shm, cairo_surface_t *frame, WPERectangle *changed)
{
    GBytes *bytes = wpe_buffer_shm_get_data(shm);
    gsize srcLen = 0;
    const unsigned char *src = bytes ? (const unsigned char *)g_bytes_get_data(bytes, &srcLen) : NULL;
    guint stride = wpe_buffer_shm_get_stride(shm);
    int w = cairo_image_surface_get_width(frame), h = cairo_image_surface_get_height(frame);
    int dstStride = cairo_image_surface_get_stride(frame);
    const unsigned char *dst;
    int top = -1, bottom = -1, left = w, right = -1;

    if (!src || (gsize)stride * h > srcLen) {
        /* Unreadable: the whole frame, as without this check. */
        *changed = (WPERectangle){0, 0, w, h};
        return YES;
    }
    cairo_surface_flush(frame);
    dst = cairo_image_surface_get_data(frame);
    for (int y = 0; y < h; y++) {
        const uint32_t *s = (const uint32_t *)(src + (size_t)y * stride);
        const uint32_t *d = (const uint32_t *)(dst + (size_t)y * dstStride);
        int x = 0, last = w - 1;

        while (x < w && s[x] == d[x]) {
            x++;
        }
        if (x == w) {
            continue;
        }
        /* From the right, only as far as what is known to change. */
        while (last > MAX(x, right) && s[last] == d[last]) {
            last--;
        }
        if (top < 0) {
            top = y;
        }
        bottom = y;
        left = MIN(left, x);
        right = MAX(right, last);
    }
    if (top < 0) {
        return NO;
    }
    *changed = (WPERectangle){left, top, right - left + 1, bottom - top + 1};
    return YES;
}

/* Takes over surface; keeps buffer, when the frame is one of WebKit's, for
 * as long as it is shown: its pixmap goes with it. */
static void setFrame(GSWebViewImpl *impl, cairo_surface_t *surface, WPEBuffer *buffer, int w, int h)
{
    if (buffer) {
        g_object_ref(buffer);
    }
    if (impl->frame) {
        cairo_surface_destroy(impl->frame);
    }
    if (impl->frameBuffer) {
        g_object_unref(impl->frameBuffer);
    }
    impl->frame = surface;
    impl->frameBuffer = buffer;
    impl->frameWidth = w;
    impl->frameHeight = h;
}

/* The cairo context the backend draws the current view with, or NULL when
 * the current context is not a cairo one (a PostScript print job). The
 * backend has no public accessor for it: its graphics state keeps it in the
 * public ivar _ct. */
@interface NSGraphicsContext (GSWebBackendGState)
- (id)currentGState;
@end

static cairo_t *currentCairo(NSGraphicsContext *ctx)
{
    if (![ctx respondsToSelector:@selector(currentGState)]) {
        return NULL;
    }
    id gstate = [ctx currentGState];
    Ivar ct = gstate ? class_getInstanceVariable(object_getClass(gstate), "_ct") : NULL;
    if (!ct) {
        return NULL;
    }
    return *(cairo_t **)((char *)gstate + ivar_getOffset(ct));
}

/* ---- What changed in a frame ----
 * A page that animates a few pixels (a blinking cursor, a meter) still
 * sends whole frames, many a second; converting and drawing all of each
 * made Browser and the X server busy enough on a small machine to starve a
 * page's audio. WebKit tells the view which rectangles changed, but only
 * through the view class's render_buffer, not the buffer-rendered signal:
 * the class's method is wrapped to keep them for -_bufferRendered:. */

static GQuark damageQuark(void)
{
    static GQuark quark;
    if (!quark)
        quark = g_quark_from_static_string("gs-webview-damage");
    return quark;
}

static gboolean (*classRenderBuffer)(WPEView *, WPEBuffer *, const WPERectangle *, guint, GError **);

static gboolean renderBufferKeepingDamage(WPEView *view, WPEBuffer *buffer,
                                          const WPERectangle *damage, guint count, GError **error)
{
    /* None given means the whole frame. */
    GArray *rects = NULL;
    if (count) {
        rects = g_array_sized_new(FALSE, FALSE, sizeof(WPERectangle), count);
        g_array_append_vals(rects, damage, count);
    }
    g_object_set_qdata_full(G_OBJECT(view), damageQuark(), rects,
                            (GDestroyNotify)g_array_unref);
    return classRenderBuffer(view, buffer, damage, count, error);
}

static void keepDamageOf(WPEView *view)
{
    WPEViewClass *viewClass = WPE_VIEW_GET_CLASS(view);
    if (viewClass->render_buffer != renderBufferKeepingDamage) {
        classRenderBuffer = viewClass->render_buffer;
        viewClass->render_buffer = renderBufferKeepingDamage;
    }
}

/* ---- Cookie storage ----------------------------------------------------
 * WebKit keeps cookies only in memory unless told where to store them, so
 * every launch would look like a new browser to websites. Persist them per
 * application at <user Library>/WebKit/<bundle id or process name>/, mirroring
 * Apple's ~/Library/WebKit/<bundle id>/. The Library directory comes from the
 * active GNUstep filesystem layout rather than a hardcoded path.
 */
static void setUpPersistentCookieStorage(void)
{
    static BOOL done = NO;
    if (done)
        return;
    done = YES;

    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
    if (![dirs count])
        return;
    NSString *app = [[NSBundle mainBundle] bundleIdentifier];
    if (![app length])
        app = [[NSProcessInfo processInfo] processName];
    NSString *dir = [[[dirs objectAtIndex:0] stringByAppendingPathComponent:@"WebKit"]
                                             stringByAppendingPathComponent:app];

    /* Cookies hold login sessions, so keep the directory private. */
    NSDictionary *attrs = [NSDictionary dictionaryWithObject:[NSNumber numberWithShort:0700]
                                                      forKey:NSFilePosixPermissions];
    NSError *error = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                   withIntermediateDirectories:YES
                                                    attributes:attrs
                                                         error:&error]) {
        NSLog(@"WebView: cannot create cookie directory %@: %@", dir, error);
        return;
    }

    WebKitCookieManager *cookies = webkit_network_session_get_cookie_manager(webkit_network_session_get_default());
    webkit_cookie_manager_set_persistent_storage(cookies,
        [[dir stringByAppendingPathComponent:@"Cookies.sqlite"] fileSystemRepresentation],
        WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE);
}

/* What every use of the network session needs first; WebDataStore uses it
 * too, as it may be asked before any view exists. */
static void setUpWebProcessExtension(void);

void GSWebSetUpNetworkSession(void);
void GSWebSetUpNetworkSession(void)
{
    static BOOL done;

    [GSWebRunLoop start];
    setUpPersistentCookieStorage();
    /* Kept with the cookies; off in WebKit until asked for. */
    if (!done) {
        done = YES;
        setUpWebProcessExtension();
        webkit_website_data_manager_set_favicons_enabled(
            webkit_network_session_get_website_data_manager(webkit_network_session_get_default()), TRUE);
    }
}

/* Shared by every view: WebKit's tracking prevention belongs to the network
 * session, which all views of the application use. */
static BOOL sPreventsCrossSiteTracking;
static BOOL sBlocksThirdPartyCookies;
static NSDictionary *sRequestHeaders;

static GVariant *requestHeadersVariant(void)
{
    GVariantBuilder builder;
    NSEnumerator *e = [sRequestHeaders keyEnumerator];
    NSString *name;

    g_variant_builder_init(&builder, G_VARIANT_TYPE("a{ss}"));
    while ((name = [e nextObject])) {
        g_variant_builder_add(&builder, "{ss}", [name UTF8String],
                              [[sRequestHeaders objectForKey:name] UTF8String]);
    }
    return g_variant_builder_end(&builder);
}

/* The web process extension (GSWebProcessExtension.c) is installed next to
 * this library, in WebProcessExtensions. A bundle that holds several
 * architectures keeps each binary in <arch>/<library-combo>/ below the
 * folder it would otherwise be in: the library in
 * Versions/0/<arch>/<combo>/, and the extension in
 * Versions/0/WebProcessExtensions/<arch>/<combo>/. Look there too. */
static void setUpWebProcessExtension(void)
{
    Dl_info info;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *libDir, *dir, *combo, *arch;

    if (!dladdr((void *)setUpWebProcessExtension, &info) || !info.dli_fname) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"WebView: cannot find the WebKit library's own path"];
    }
    /* The library may have been loaded through a link to it. */
    libDir = [[[NSString stringWithUTF8String:info.dli_fname] stringByResolvingSymlinksInPath]
                 stringByDeletingLastPathComponent];
    dir = [libDir stringByAppendingPathComponent:@"WebProcessExtensions"];
    if (![fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"libGSWebProcessExtension.so"]]) {
        combo = [libDir lastPathComponent];
        arch = [[libDir stringByDeletingLastPathComponent] lastPathComponent];
        NSString *perArch = [[[[[libDir stringByDeletingLastPathComponent]
                                  stringByDeletingLastPathComponent]
                                 stringByAppendingPathComponent:@"WebProcessExtensions"]
                                stringByAppendingPathComponent:arch]
                               stringByAppendingPathComponent:combo];
        if (![fm fileExistsAtPath:[perArch stringByAppendingPathComponent:@"libGSWebProcessExtension.so"]]) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"WebView: the web process extension is missing from %@ and %@",
                               dir, perArch];
        }
        dir = perArch;
    }
    webkit_web_context_set_web_process_extensions_directory(webkit_web_context_get_default(),
                                                            [dir fileSystemRepresentation]);
    webkit_web_context_set_web_process_extensions_initialization_user_data(
        webkit_web_context_get_default(), requestHeadersVariant());
}

static void applyCookiePolicy(WebKitNetworkSession *session)
{
    webkit_cookie_manager_set_accept_policy(webkit_network_session_get_cookie_manager(session),
        sBlocksThirdPartyCookies ? WEBKIT_COOKIE_POLICY_ACCEPT_NO_THIRD_PARTY
                                 : WEBKIT_COOKIE_POLICY_ACCEPT_ALWAYS);
}

/* Private methods, declared so the C callbacks below can reference them. */
@interface WebView (GSPrivate)
- (void)_setUpWebView;
- (void)_applyPreferences;
- (void)_runFileChooser:(NSValue *)request;
- (WebKitWebView *)_createWebViewRelatedTo:(WebKitWebView *)related URI:(const char *)uri;
- (void)_readyToShow;
- (void)_close;
- (void)_bufferRendered:(void *)bufferPtr;
- (void)_concatFlipForHeight:(CGFloat)height atY:(CGFloat)y;
- (void)_loadChanged:(int)event;
- (void)_loadFailed:(const char *)uri message:(const char *)msg code:(NSInteger)code;
- (void)_titleChanged;
- (void)_locationChangedWithinPage;
- (BOOL)_decidePermissions:(WebPermissions)permissions request:(WebKitPermissionRequest *)request;
- (void)_askPermission:(NSArray *)question;
- (BOOL)_decideStorageAccess:(WebKitPermissionRequest *)request;
- (void)_askStorageAccess:(NSArray *)question;
- (BOOL)_scriptDialog:(WebKitScriptDialog *)dialog;
- (void)_showOptionMenu:(NSArray *)question;
- (void)_optionChosen:(id)sender;
- (void)_runColorChooser:(NSValue *)value;
- (void)_colorChosen:(id)sender;
- (void)_colorPanelWillClose:(NSNotification *)note;
- (void)_endColorChooser:(BOOL)finish;
- (BOOL)_fileChooser:(WebKitFileChooserRequest *)request;
- (BOOL)_authenticate:(WebKitAuthenticationRequest *)request;
- (BOOL)_failedWithCertificate:(GTlsCertificate *)certificate errors:(GTlsCertificateFlags)errors
                        forURI:(const char *)uri;
- (void)_noteInsecureContent;
- (void)_iconsChanged:(WebKitImageList *)icons;
- (BOOL)_decideNavigation:(WebKitPolicyDecision *)decision;
- (void)_askPolicyDelegate:(NSArray *)question;
- (void)_webProcessTerminated:(NSNumber *)reason;
- (void)_responsivenessChanged:(NSNumber *)responsive;
- (void)_captureStateChanged;
- (void)_audioStateChanged;
- (void)_fullScreenChanged:(NSNumber *)on;
- (void)_progressChanged;
- (void)_downloadStarted:(WebDownload *)download;
- (NSString *)_destinationForDownload:(WebDownload *)download suggestedFilename:(NSString *)name;
- (void)_downloadProgressed:(WebDownload *)download;
- (void)_downloadFinished:(WebDownload *)download;
- (void)_download:(WebDownload *)download failedWithError:(NSError *)error;
- (void)_applyPageBackground;
- (NSRect)_contentRect;
- (void)_layoutScrollers;
- (void)_scrollMetrics:(const double *)m;
- (void)_scrollerTrackingEnded:(NSScroller *)scroller;
- (void)_reinstallScrollScript;
@end

NSString *const WebActionNavigationTypeKey = @"WebActionNavigationTypeKey";
NSString *const WebActionModifierFlagsKey = @"WebActionModifierFlagsKey";
NSString *const WebActionButtonNumberKey = @"WebActionButtonNumberKey";
NSString *const WebActionOriginalURLKey = @"WebActionOriginalURLKey";
NSString *const WebActionIsUserGestureKey = @"WebActionIsUserGestureKey";
NSString *const WebActionIsRedirectKey = @"WebActionIsRedirectKey";

/* Holds WebKit's decision until the delegate answers; one that is never
   answered goes ahead when the listener goes. */
@interface GSWebPolicyListener : NSObject <WebPolicyDecisionListener>
{
    WebKitPolicyDecision *_decision;
}
- (id)initWithDecision:(WebKitPolicyDecision *)decision;
@end

@implementation GSWebPolicyListener

- (id)initWithDecision:(WebKitPolicyDecision *)decision
{
    if ((self = [super init])) {
        _decision = WEBKIT_POLICY_DECISION(g_object_ref(decision));
    }
    return self;
}

- (void)dealloc
{
    if (_decision) {
        webkit_policy_decision_use(_decision);
        g_object_unref(_decision);
    }
    [super dealloc];
}

- (void)_answer:(void (*)(WebKitPolicyDecision *))answer
{
    if (_decision) {
        answer(_decision);
        g_object_unref(_decision);
        _decision = NULL;
    }
}

- (void)use      { [self _answer:webkit_policy_decision_use]; }
- (void)ignore   { [self _answer:webkit_policy_decision_ignore]; }
- (void)download { [self _answer:webkit_policy_decision_download]; }

@end

/* Holds a permission request until the delegate answers; one never
   answered is denied when the listener goes. */
@interface GSWebPermissionListener : NSObject <WebPermissionDecisionListener>
{
    WebKitPermissionRequest *_request;
}
- (id)initWithRequest:(WebKitPermissionRequest *)request;
@end

@implementation GSWebPermissionListener

- (id)initWithRequest:(WebKitPermissionRequest *)request
{
    if ((self = [super init]))
        _request = WEBKIT_PERMISSION_REQUEST(g_object_ref(request));
    return self;
}

- (void)dealloc
{
    [self deny];
    [super dealloc];
}

- (void)_answer:(void (*)(WebKitPermissionRequest *))answer
{
    if (_request) {
        answer(_request);
        g_object_unref(_request);
        _request = NULL;
    }
}

- (void)allow { [self _answer:webkit_permission_request_allow]; }
- (void)deny  { [self _answer:webkit_permission_request_deny]; }

@end

static NSDictionary *actionInformation(WebKitNavigationAction *action)
{
    WebNavigationType type;
    guint m = webkit_navigation_action_get_modifiers(action);
    NSUInteger flags = 0;
    const char *uri = webkit_uri_request_get_uri(webkit_navigation_action_get_request(action));

    switch (webkit_navigation_action_get_navigation_type(action)) {
    case WEBKIT_NAVIGATION_TYPE_LINK_CLICKED:     type = WebNavigationTypeLinkClicked; break;
    case WEBKIT_NAVIGATION_TYPE_FORM_SUBMITTED:   type = WebNavigationTypeFormSubmitted; break;
    case WEBKIT_NAVIGATION_TYPE_BACK_FORWARD:     type = WebNavigationTypeBackForward; break;
    case WEBKIT_NAVIGATION_TYPE_RELOAD:           type = WebNavigationTypeReload; break;
    case WEBKIT_NAVIGATION_TYPE_FORM_RESUBMITTED: type = WebNavigationTypeFormResubmitted; break;
    default:                                      type = WebNavigationTypeOther; break;
    }
    if (m & WPE_MODIFIER_KEYBOARD_CONTROL) flags |= NSControlKeyMask;
    if (m & WPE_MODIFIER_KEYBOARD_SHIFT)   flags |= NSShiftKeyMask;
    if (m & WPE_MODIFIER_KEYBOARD_ALT)     flags |= NSAlternateKeyMask;
    if (m & WPE_MODIFIER_KEYBOARD_META)    flags |= NSCommandKeyMask;
    return [NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithInt:type], WebActionNavigationTypeKey,
        [NSNumber numberWithUnsignedInteger:flags], WebActionModifierFlagsKey,
        [NSNumber numberWithUnsignedInt:webkit_navigation_action_get_mouse_button(action)],
            WebActionButtonNumberKey,
        [NSURL URLWithString:[NSString stringWithUTF8String:uri ?: ""]], WebActionOriginalURLKey,
        [NSNumber numberWithBool:webkit_navigation_action_is_user_gesture(action)],
            WebActionIsUserGestureKey,
        [NSNumber numberWithBool:webkit_navigation_action_is_redirect(action)],
            WebActionIsRedirectKey,
        nil];
}

/* ---- GObject callbacks ------------------------------------------------- */

static void onBufferRendered(WPEView *view, WPEBuffer *buffer, gpointer data)
{
    (void)view;
    [(WebView *)data _bufferRendered:buffer];
}

static void onLoadChanged(WebKitWebView *v, WebKitLoadEvent e, gpointer data)
{
    (void)v;
    [(WebView *)data _loadChanged:(int)e];
}

static void onLoadFailed(WebKitWebView *v, WebKitLoadEvent e, const char *uri,
                         GError *err, gpointer data)
{
    (void)v; (void)e;
    /* The codes of Apple's WebKit, so applications can tell a load that
     * became a download, or was stopped, from one that failed. */
    NSInteger code = -1;
    if (g_error_matches(err, WEBKIT_POLICY_ERROR, WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE))
        code = WebKitErrorFrameLoadInterruptedByPolicyChange;
    else if (g_error_matches(err, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_CANCELLED))
        code = NSURLErrorCancelled;
    [(WebView *)data _loadFailed:uri message:(err ? err->message : "unknown error") code:code];
}

/* The address changed. During a load, the load's own callbacks report
 * it; otherwise the page changed it in place (pushState, a fragment). */
/* Camera, microphone, screen and notification requests. Others (location,
 * device names, ...) are left to WebKit, which denies them. */
static gboolean onPermissionRequest(WebKitWebView *v, WebKitPermissionRequest *request, gpointer data)
{
    WebPermissions permissions = 0;
    (void)v;
    if (WEBKIT_IS_USER_MEDIA_PERMISSION_REQUEST(request)) {
        WebKitUserMediaPermissionRequest *media = WEBKIT_USER_MEDIA_PERMISSION_REQUEST(request);
        if (webkit_user_media_permission_is_for_display_device(media)) {
            /* The window server asks the user before a single frame. */
            webkit_permission_request_allow(request);
            return TRUE;
        }
        if (webkit_user_media_permission_is_for_video_device(media))
            permissions |= WebPermissionCamera;
        if (webkit_user_media_permission_is_for_audio_device(media))
            permissions |= WebPermissionMicrophone;
    } else if (WEBKIT_IS_NOTIFICATION_PERMISSION_REQUEST(request)) {
        permissions = WebPermissionNotifications;
    } else if (WEBKIT_IS_WEBSITE_DATA_ACCESS_PERMISSION_REQUEST(request)) {
        return [(WebView *)data _decideStorageAccess:request];
    }
    if (!permissions)
        return FALSE;
    return [(WebView *)data _decidePermissions:permissions request:request];
}

static gboolean onShowNotification(WebKitWebView *v, WebKitNotification *notification, gpointer data)
{
    (void)data;
    const char *uri = webkit_web_view_get_uri(v);
    NSString *site = uri ? [[NSURL URLWithString:[NSString stringWithUTF8String:uri]] host] : nil;
    GSWebShowNotification(notification, site);
    return TRUE;
}

/* A <select> asks for its list. WPE leaves showing it to the embedder;
 * without this the page's drop-down lists never opened. Shown from the run
 * loop: the menu tracks the mouse in a loop of its own. */
static gboolean onShowOptionMenu(WebKitWebView *v, WebKitOptionMenu *menu, WebKitRectangle *rect,
                                 gpointer data)
{
    (void)v;
    NSRect frame = NSMakeRect(rect->x, rect->y, rect->width, rect->height);
    NSRect content = [(WebView *)data _contentRect];
    frame = NSOffsetRect(frame, NSMinX(content), NSMinY(content));
    g_object_ref(menu);
    [(WebView *)data performSelector:@selector(_showOptionMenu:)
                          withObject:[NSArray arrayWithObjects:
                                         [NSValue valueWithPointer:menu],
                                         [NSValue valueWithRect:frame], nil]
                          afterDelay:0];
    return TRUE;
}

static void onOptionMenuClose(WebKitOptionMenu *menu, gpointer data)
{
    (void)data;
    /* The page took the list away (it removed the <select>, say): a choice
       made after this would go nowhere. */
    g_object_set_data(G_OBJECT(menu), "gs-closed", GINT_TO_POINTER(1));
}

/* The view the shared color panel is choosing for. */
static WebView *sColorPanelOwner;

/* An <input type=color> asks for a color: the color panel answers. */
static gboolean onRunColorChooser(WebKitWebView *v, WebKitColorChooserRequest *request, gpointer data)
{
    (void)v;
    g_object_ref(request);
    [(WebView *)data performSelector:@selector(_runColorChooser:)
                          withObject:[NSValue valueWithPointer:request]
                          afterDelay:0];
    return TRUE;
}

static void onColorChooserFinished(WebKitColorChooserRequest *request, gpointer data)
{
    (void)request;
    /* The page is done with it (the input went away, say). */
    [(WebView *)data _endColorChooser:NO];
}

static gboolean onScriptDialog(WebKitWebView *v, WebKitScriptDialog *dialog, gpointer data)
{
    (void)v;
    return [(WebView *)data _scriptDialog:dialog];
}

static gboolean onRunFileChooser(WebKitWebView *v, WebKitFileChooserRequest *request, gpointer data)
{
    (void)v;
    return [(WebView *)data _fileChooser:request];
}

static gboolean onTLSErrors(WebKitWebView *v, const char *uri, GTlsCertificate *certificate,
                            GTlsCertificateFlags errors, gpointer data)
{
    (void)v;
    return [(WebView *)data _failedWithCertificate:certificate errors:errors forURI:uri];
}

static void onInsecureContent(WebKitWebView *v, WebKitInsecureContentEvent event, gpointer data)
{
    (void)v;
    (void)event;
    [(WebView *)data _noteInsecureContent];
}

/* WebKit has the page's icons, from its database for a site visited
   before or from the page itself. */
static void onPageIcons(GObject *o, GParamSpec *p, gpointer data)
{
    (void)p;
    [(WebView *)data _iconsChanged:webkit_web_view_get_page_icons(WEBKIT_WEB_VIEW(o))];
}

/* WebKit's images hold 32-bit pixels, alpha premultiplied, blue first in
   memory; AppKit's bitmaps red first. */
static NSImage *imageFromWebKitImage(WebKitImage *image)
{
    int w = webkit_image_get_width(image), h = webkit_image_get_height(image);
    guint stride = webkit_image_get_stride(image);
    /* The image's own bytes, not a reference for us to drop. */
    GBytes *bytes = webkit_image_as_bytes(image);
    gsize length = 0;
    const unsigned char *src = g_bytes_get_data(bytes, &length);
    NSBitmapImageRep *rep;
    unsigned char *dst;
    NSImage *result;

    if (w <= 0 || h <= 0 || length < (gsize)stride * h) {
        return nil;
    }
    rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:w pixelsHigh:h
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
        colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:w * 4 bitsPerPixel:32];
    dst = [rep bitmapData];
    for (int y = 0; y < h; y++) {
        const unsigned char *s = src + (gsize)y * stride;
        unsigned char *d = dst + (gsize)y * w * 4;
        for (int x = 0; x < w; x++, s += 4, d += 4) {
            d[0] = s[2];
            d[1] = s[1];
            d[2] = s[0];
            d[3] = s[3];
        }
    }
    result = [[[NSImage alloc] initWithSize:NSMakeSize(w, h)] autorelease];
    [result addRepresentation:rep];
    [rep release];
    return result;
}

/* Told from the run loop, not from inside WebKit's signal, so the
   application may load a page into the view at once. */
static void onWebProcessTerminated(WebKitWebView *v, WebKitWebProcessTerminationReason reason,
                                   gpointer data)
{
    WebProcessTerminationReason r;

    (void)v;
    switch (reason) {
    case WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT:
        r = WebProcessExceededMemoryLimit;
        break;
    case WEBKIT_WEB_PROCESS_TERMINATED_BY_API:
        r = WebProcessTerminatedByApplication;
        break;
    default:
        r = WebProcessCrashed;
        break;
    }
    [(WebView *)data performSelector:@selector(_webProcessTerminated:)
                          withObject:[NSNumber numberWithInt:r] afterDelay:0];
}

static void onResponsivenessChanged(GObject *o, GParamSpec *p, gpointer data)
{
    (void)p;
    [(WebView *)data performSelector:@selector(_responsivenessChanged:)
                          withObject:[NSNumber numberWithBool:
                              webkit_web_view_get_is_web_process_responsive(WEBKIT_WEB_VIEW(o))]
                          afterDelay:0];
}

static void onAudioStateChanged(GObject *o, GParamSpec *p, gpointer data)
{
    (void)o;
    (void)p;
    [(WebView *)data performSelector:@selector(_audioStateChanged) withObject:nil afterDelay:0];
}

/* Not handled here, so the view's headless toplevel takes the page to full
 * screen at once; the window is the application's to change, later, from
 * the run loop. */
static gboolean onEnterFullScreen(WebKitWebView *v, gpointer data)
{
    (void)v;
    [(WebView *)data performSelector:@selector(_fullScreenChanged:)
                          withObject:[NSNumber numberWithBool:YES] afterDelay:0];
    return FALSE;
}

static gboolean onLeaveFullScreen(WebKitWebView *v, gpointer data)
{
    (void)v;
    [(WebView *)data performSelector:@selector(_fullScreenChanged:)
                          withObject:[NSNumber numberWithBool:NO] afterDelay:0];
    return FALSE;
}

static void onCaptureStateChanged(GObject *o, GParamSpec *p, gpointer data)
{
    (void)o;
    (void)p;
    [(WebView *)data performSelector:@selector(_captureStateChanged) withObject:nil afterDelay:0];
}

static gboolean onAuthenticate(WebKitWebView *v, WebKitAuthenticationRequest *request, gpointer data)
{
    (void)v;
    return [(WebView *)data _authenticate:request];
}

/* Answers one file chooser request, once; dropped unanswered, it cancels. */
@interface GSWebOpenPanelListener : NSObject <WebOpenPanelResultListener>
{
    WebKitFileChooserRequest *_request;
}
- (id)initWithRequest:(WebKitFileChooserRequest *)request;
- (BOOL)allowsMultipleFiles;
@end

@implementation GSWebOpenPanelListener

- (id)initWithRequest:(WebKitFileChooserRequest *)request
{
    if ((self = [super init]))
        _request = g_object_ref(request);
    return self;
}

- (BOOL)allowsMultipleFiles
{
    return _request && webkit_file_chooser_request_get_select_multiple(_request);
}

- (void)_finish
{
    g_object_unref(_request);
    _request = NULL;
}

- (void)chooseFilenames:(NSArray *)fileNames
{
    if (!_request)
        return;
    NSUInteger n = [fileNames count], i;
    const gchar **files = g_new0(const gchar *, n + 1);
    for (i = 0; i < n; i++)
        files[i] = [[fileNames objectAtIndex:i] fileSystemRepresentation];
    webkit_file_chooser_request_select_files(_request, files);
    g_free(files);
    [self _finish];
}

- (void)chooseFilename:(NSString *)fileName
{
    [self chooseFilenames:fileName ? [NSArray arrayWithObject:fileName] : [NSArray array]];
}

- (void)cancel
{
    if (!_request)
        return;
    webkit_file_chooser_request_cancel(_request);
    [self _finish];
}

- (void)dealloc
{
    [self cancel];
    [super dealloc];
}

@end

static void onURIChanged(GObject *o, GParamSpec *p, gpointer data)
{
    (void)p;
    [(WebView *)data _applyPageBackground];
    if (webkit_web_view_is_loading(WEBKIT_WEB_VIEW(o)))
        return;
    [(WebView *)data _locationChangedWithinPage];
}

static void onTitleChanged(GObject *o, GParamSpec *p, gpointer data)
{
    (void)o; (void)p;
    [(WebView *)data _titleChanged];
}

/* The page asked for a new window (window.open, target=_blank). The
 * application makes the view; while it does, WebView's set-up creates the
 * new WebKitWebView as a related view of this one, so it shares this view's
 * web process and session and WebKit loads the request into it itself. The
 * page then gets a real window: window.opener, postMessage back to it and
 * window.close() all work, as sign-in pop-ups (OAuth) need. */
static WebKitWebView *creatingRelatedTo;

static WebKitWebView *onCreate(WebKitWebView *v, WebKitNavigationAction *action, gpointer data)
{
    WebKitURIRequest *request = action ? webkit_navigation_action_get_request(action) : NULL;
    return [(WebView *)data _createWebViewRelatedTo:v
                                                URI:(request ? webkit_uri_request_get_uri(request) : NULL)];
}

static void onReadyToShow(WebKitWebView *v, gpointer data)
{
    (void)v;
    [(WebView *)data _readyToShow];
}

static void onClose(WebKitWebView *v, gpointer data)
{
    (void)v;
    [(WebView *)data _close];
}

static void onProgressChanged(GObject *o, GParamSpec *p, gpointer data)
{
    (void)o; (void)p;
    [(WebView *)data _progressChanged];
}

/* A response WebKit cannot display (a disk image, an archive) is downloaded,
 * not dropped. WebKit's own default downloads attachments but ignores the
 * rest. */
static gboolean onDecidePolicy(WebKitWebView *v, WebKitPolicyDecision *decision,
                               WebKitPolicyDecisionType type, gpointer data)
{
    (void)v;
    if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION)
        return [(WebView *)data _decideNavigation:decision];
    if (type != WEBKIT_POLICY_DECISION_TYPE_RESPONSE)
        return FALSE;
    WebKitResponsePolicyDecision *response = WEBKIT_RESPONSE_POLICY_DECISION(decision);
    if (webkit_response_policy_decision_is_mime_type_supported(response))
        return FALSE;
    WebKitURIResponse *r = webkit_response_policy_decision_get_response(response);
    if (r && webkit_uri_response_get_status_code(r) == 204)
        return FALSE;
    webkit_policy_decision_download(decision);
    return TRUE;
}

/* ---- Downloads ---------------------------------------------------------
 * Downloads belong to the network session, which every view shares, so one
 * handler sees them all and hands each to the view that started it (found
 * through the "gs-webview" pointer each view leaves on its WebKitWebView).
 * WPE's 2.0 API has no default destination: without one a download fails,
 * so a view always chooses one, the delegate's or the Downloads folder.
 */
static void releaseObject(gpointer object)
{
    [(id)object release];
}

static WebView *viewForDownload(WebKitDownload *download)
{
    WebKitWebView *v = webkit_download_get_web_view(download);
    return v ? (WebView *)g_object_get_data(G_OBJECT(v), "gs-webview") : nil;
}

static WebDownload *wrapperForDownload(WebKitDownload *download)
{
    return (WebDownload *)g_object_get_data(G_OBJECT(download), "gs-download");
}

/* name, "name 2", "name 3" ... before the extension, whichever is free. */
static NSString *uniquePath(NSString *dir, NSString *name)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = [dir stringByAppendingPathComponent:name];
    NSString *base = [name stringByDeletingPathExtension];
    NSString *ext = [name pathExtension];
    for (int n = 2; [fm fileExistsAtPath:path] && n < 10000; n++) {
        NSString *candidate = [NSString stringWithFormat:@"%@ %d", base, n];
        if ([ext length])
            candidate = [candidate stringByAppendingPathExtension:ext];
        path = [dir stringByAppendingPathComponent:candidate];
    }
    return path;
}

static NSString *downloadsDirectory(void)
{
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDownloadsDirectory, NSUserDomainMask, YES);
    NSString *dir = [dirs count] ? [dirs objectAtIndex:0]
                                 : [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    return dir;
}

static gboolean onDownloadDecideDestination(WebKitDownload *download, const char *suggested, gpointer data)
{
    (void)data;
    NSString *name = suggested && *suggested ? [NSString stringWithUTF8String:suggested] : nil;
    if (![name length])
        name = @"Download";
    /* Never a path from the server: only its last part. */
    name = [[name lastPathComponent] stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    if ([name hasPrefix:@"."])
        name = [@"_" stringByAppendingString:name];

    WebDownload *wrapper = wrapperForDownload(download);
    WebView *view = viewForDownload(download);
    NSString *path = nil;
    [wrapper _setSuggestedFilename:name];
    if (view && wrapper)
        path = [view _destinationForDownload:wrapper suggestedFilename:name];
    if (![path length])
        path = uniquePath(downloadsDirectory(), name);
    [wrapper _setDestinationPath:path];
    webkit_download_set_allow_overwrite(download, FALSE);
    webkit_download_set_destination(download, [path fileSystemRepresentation]);
    return TRUE;
}

static void onDownloadReceivedData(WebKitDownload *download, guint64 length, gpointer data)
{
    (void)length; (void)data;
    WebDownload *wrapper = wrapperForDownload(download);
    [wrapper _updateLengths];
    [[wrapper webView] _downloadProgressed:wrapper];
}

static void onDownloadFailed(WebKitDownload *download, GError *error, gpointer data)
{
    (void)data;
    WebDownload *wrapper = wrapperForDownload(download);
    if (!wrapper || [wrapper isFailed])
        return;
    [wrapper _setFailed];
    NSString *domain = error ? [NSString stringWithUTF8String:g_quark_to_string(error->domain)]
                             : @"WebKitDownloadError";
    NSString *message = error && error->message ? [NSString stringWithUTF8String:error->message]
                                                : @"The download failed.";
    NSError *nsError = [NSError errorWithDomain:domain
                                           code:(error ? error->code : 0)
                                       userInfo:[NSDictionary dictionaryWithObject:message
                                                                            forKey:NSLocalizedDescriptionKey]];
    [[wrapper webView] _download:wrapper failedWithError:nsError];
}

/* Sent after "failed" too: only a download that didn't fail has finished. */
static void onDownloadFinished(WebKitDownload *download, gpointer data)
{
    (void)data;
    WebDownload *wrapper = wrapperForDownload(download);
    if (!wrapper || [wrapper isFailed])
        return;
    [wrapper _setFinished];
    [[wrapper webView] _downloadFinished:wrapper];
}

static void onDownloadStarted(WebKitNetworkSession *session, WebKitDownload *download, gpointer data)
{
    (void)session; (void)data;
    WebView *view = viewForDownload(download);
    WebDownload *wrapper = [[WebDownload alloc] _initWithDownload:download webView:view];
    /* The download keeps the wrapper (one reference, released with it). */
    g_object_set_data_full(G_OBJECT(download), "gs-download", wrapper, releaseObject);
    g_signal_connect(download, "decide-destination", G_CALLBACK(onDownloadDecideDestination), NULL);
    g_signal_connect(download, "received-data", G_CALLBACK(onDownloadReceivedData), NULL);
    g_signal_connect(download, "failed", G_CALLBACK(onDownloadFailed), NULL);
    g_signal_connect(download, "finished", G_CALLBACK(onDownloadFinished), NULL);
    [view _downloadStarted:wrapper];
}

static void watchDownloads(void)
{
    static BOOL done = NO;
    if (done)
        return;
    done = YES;
    g_signal_connect(webkit_network_session_get_default(), "download-started",
                     G_CALLBACK(onDownloadStarted), NULL);
}

/* Media plugins a system adds for WebKit (screen sharing, cameras or sound
 * through its own services) live in the GNUstep domains, outside the engine
 * SDK, so an SDK update leaves them alone:
 *   Library/WebKit/Plugins    plugins for the engine's libav media
 *                             (wkmedia-plugin.h), found on WKMEDIA_PLUGIN_PATH
 *   Library/WebKit/GStreamer  GStreamer plugins, for an engine still built
 *                             with GStreamer, found on GST_PLUGIN_PATH_1_0
 * Media runs in WebKit's web processes, which inherit this process's
 * environment, so the folders that exist go on those variables (after
 * anything already there) before the first page starts one.
 *
 * A domain that holds plugins for more than one architecture (NextBSD's
 * Software.app installs them so, for computers of either kind sharing it)
 * has them in <folder>/<cpu>-<os>: then that folder, this computer's, goes
 * on the path instead, so the other kind's are never loaded. */
#if defined(__x86_64__)
#define PLUGIN_CPU "x86_64"
#elif defined(__aarch64__)
#define PLUGIN_CPU "aarch64"
#else
#define PLUGIN_CPU "unknown"
#endif
#if defined(__FreeBSD__)
#define PLUGIN_OS "freebsd"
#elif defined(__linux__)
#define PLUGIN_OS "linux-gnu"
#else
#define PLUGIN_OS "unknown"
#endif

static void addDomainFolders(NSString *subfolder, const char *variable)
{
    NSArray *libraries = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                             NSAllDomainsMask, YES);
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray *folders = [NSMutableArray array];
    const char *current = g_getenv(variable);
    NSEnumerator *e = [libraries objectEnumerator];
    NSString *library;
    BOOL isDir;

    if (current != NULL && current[0] != '\0')
        [folders addObject:[NSString stringWithUTF8String:current]];
    while ((library = [e nextObject]) != nil) {
        NSString *folder = [library stringByAppendingPathComponent:subfolder];
        NSString *mine = [folder stringByAppendingPathComponent:@PLUGIN_CPU "-" PLUGIN_OS];
        if ([fm fileExistsAtPath:mine isDirectory:&isDir] && isDir)
            folder = mine;
        if ([fm fileExistsAtPath:folder isDirectory:&isDir] && isDir
            && ![folders containsObject:folder])
            [folders addObject:folder];
    }
    if ([folders count] > 0)
        g_setenv(variable, [[folders componentsJoinedByString:@":"] fileSystemRepresentation], TRUE);
}

static void addDomainPluginFolders(void)
{
    addDomainFolders(@"WebKit/Plugins", "WKMEDIA_PLUGIN_PATH");
    addDomainFolders(@"WebKit/GStreamer", "GST_PLUGIN_PATH_1_0");
}

/* Web pages have their own clipboard in WPE, which nothing else on the desktop
 * can see. It is mirrored to and from AppKit's general pasteboard so a page's
 * own copy buttons, and pasting into a page, work.
 *
 * Every view in the process shares the one WPE clipboard, so one object does
 * this for all of them. When each view did it for itself, with counts of its
 * own, one view's copy to WPE's clipboard looked like a page's copy to the
 * next, which put it back on the pasteboard, which the first then saw as
 * another program's: two tabs rewrote the pasteboard for ever, and put old
 * text back over what had just been copied. */
@interface GSWebClipboard : NSObject
+ (void)keepInStep:(WPEClipboard *)clipboard;
@end

static WPEClipboard *sClipboard;
static gint64 sLastWPECount;
static NSInteger sLastPasteboardCount;

@implementation GSWebClipboard

+ (void)keepInStep:(WPEClipboard *)clipboard
{
    static NSTimer *timer;

    if (!clipboard || clipboard == sClipboard)
        return;
    g_set_object(&sClipboard, clipboard);
    sLastWPECount = wpe_clipboard_get_change_count(clipboard);
    /* What is on the pasteboard already goes to the page's clipboard too. */
    sLastPasteboardCount = -1;
    if (!timer)
        timer = [[NSTimer scheduledTimerWithTimeInterval:0.25
                                                  target:self
                                                selector:@selector(sync:)
                                                userInfo:nil
                                                 repeats:YES] retain];
}

+ (NSString *)pageText
{
    /* Content set by a page in this process is held locally, where
     * wpe_clipboard_read_text() does not see it, so ask for the content
     * object first and only then fall back to reading a format. */
    WPEClipboardContent *content = wpe_clipboard_get_content(sClipboard);
    const char *local = content ? wpe_clipboard_content_get_text(content) : NULL;
    if (local && *local)
        return [NSString stringWithUTF8String:local];

    char *readBack = wpe_clipboard_read_text(sClipboard, "text/plain;charset=utf-8", NULL);
    if (!readBack)
        readBack = wpe_clipboard_read_text(sClipboard, "text/plain", NULL);
    NSString *text = readBack ? [NSString stringWithUTF8String:readBack] : nil;
    g_free(readBack);
    return text;
}

/* Only one direction runs per tick, so the two cannot chase each other. */
+ (void)sync:(NSTimer *)timer
{
    (void)timer;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    gint64 wpeCount = wpe_clipboard_get_change_count(sClipboard);

    if (wpeCount != sLastWPECount) {
        NSString *text = [self pageText];

        sLastWPECount = wpeCount;
        /* Already there: Copy in the menu puts the text on both. */
        if ([text length] && ![text isEqualToString:[pb stringForType:NSStringPboardType]]) {
            [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
            [pb setString:text forType:NSStringPboardType];
        }
        sLastPasteboardCount = [pb changeCount];
        return;
    }

    NSInteger pbCount = [pb changeCount];
    if (pbCount != sLastPasteboardCount) {
        NSString *text = [pb stringForType:NSStringPboardType];

        sLastPasteboardCount = pbCount;
        if ([text length]) {
            WPEClipboardContent *content = wpe_clipboard_content_new();
            wpe_clipboard_content_set_text(content, [text UTF8String]);
            wpe_clipboard_set_content(sClipboard, content);
            wpe_clipboard_content_unref(content);
            sLastWPECount = wpe_clipboard_get_change_count(sClipboard);
        }
    }
}

@end

/* ---- Private browsing ----
 * One session in memory for all private views, so a private window's tabs
 * and the pages they open share a sign-in, as in other browsers; made with
 * the first private view and dropped with the last, so the next private
 * window starts with nothing. */
static WebKitNetworkSession *sPrivateSession;
static unsigned sPrivateViews;
static BOOL sCreatingPrivate;   /* for -_setUpWebView, from the initializer */

static WebKitNetworkSession *retainPrivateSession(void)
{
    if (!sPrivateSession) {
        sPrivateSession = webkit_network_session_new_ephemeral();
        webkit_network_session_set_itp_enabled(sPrivateSession, sPreventsCrossSiteTracking);
        applyCookiePolicy(sPrivateSession);
        g_signal_connect(sPrivateSession, "download-started", G_CALLBACK(onDownloadStarted), NULL);
    }
    sPrivateViews++;
    return sPrivateSession;
}

static void releasePrivateSession(void)
{
    if (--sPrivateViews == 0) {
        g_object_unref(sPrivateSession);
        sPrivateSession = NULL;
    }
}

/* A scroller that tells the view when the mouse lets go of it, so that the
 * page's reports do not move its knob from under the mouse. */
@interface GSWebScroller : NSScroller
{
@public
    BOOL tracking;
}
@end

@implementation GSWebScroller
- (void)mouseDown:(NSEvent *)e
{
    tracking = YES;
    [super mouseDown:e];
    tracking = NO;
    [(WebView *)[self target] _scrollerTrackingEnded:self];
}
@end

@implementation WebView

+ (void)initialize
{
    if (self == [WebView class])
        addDomainPluginFolders();
}

+ (void)setPreventsCrossSiteTracking:(BOOL)flag
{
    sPreventsCrossSiteTracking = flag;
    webkit_network_session_set_itp_enabled(webkit_network_session_get_default(), flag ? TRUE : FALSE);
    if (sPrivateSession)
        webkit_network_session_set_itp_enabled(sPrivateSession, flag ? TRUE : FALSE);
}

+ (BOOL)preventsCrossSiteTracking
{
    return sPreventsCrossSiteTracking;
}

+ (void)setBlocksThirdPartyCookies:(BOOL)flag
{
    sBlocksThirdPartyCookies = flag;
    GSWebSetUpNetworkSession();
    applyCookiePolicy(webkit_network_session_get_default());
    if (sPrivateSession)
        applyCookiePolicy(sPrivateSession);
}

+ (BOOL)blocksThirdPartyCookies
{
    return sBlocksThirdPartyCookies;
}

+ (void)setAdditionalRequestHeaders:(NSDictionary *)headers
{
    WebKitWebContext *context = webkit_web_context_get_default();

    ASSIGN(sRequestHeaders, [[headers copy] autorelease]);
    GSWebSetUpNetworkSession();
    /* For web processes still to come, and for those already running. */
    webkit_web_context_set_web_process_extensions_initialization_user_data(context,
                                                                           requestHeadersVariant());
    webkit_web_context_send_message_to_all_extensions(context,
        webkit_user_message_new("GSWebRequestHeaders", requestHeadersVariant()));
}

+ (NSDictionary *)additionalRequestHeaders
{
    return sRequestHeaders ? sRequestHeaders : [NSDictionary dictionary];
}

- (id)initWithFrame:(NSRect)frameRect
{
    self = [super initWithFrame:frameRect];
    if (!self)
        return nil;
    [self _setUpWebView];
    return self;
}

- (id)initWithFrame:(NSRect)frameRect usesPrivateBrowsing:(BOOL)usesPrivateBrowsing
{
    self = [super initWithFrame:frameRect];
    if (!self)
        return nil;
    sCreatingPrivate = usesPrivateBrowsing;
    [self _setUpWebView];
    sCreatingPrivate = NO;
    return self;
}

- (BOOL)usesPrivateBrowsing
{
    return IMPL && IMPL->isPrivate;
}

/* Gorm and Interface Builder archives instantiate the view this way. */
- (id)initWithCoder:(NSCoder *)coder
{
    self = [super initWithCoder:coder];
    if (!self)
        return nil;
    [self _setUpWebView];
    return self;
}

- (void)_setUpWebView
{
    NSRect frameRect = [self frame];

    GSWebSetUpNetworkSession();

    _impl = calloc(1, sizeof(GSWebViewImpl));
    IMPL->owner = self;

    /* A view made for a page's window.open() is related to the opener's
     * view: WebKit gives it the opener's display, web process and session. */
    WebKitWebView *related = creatingRelatedTo;
    creatingRelatedTo = NULL;

    IMPL->display = related ? WPE_DISPLAY(g_object_ref(webkit_web_view_get_display(related)))
                            : wpe_display_headless_new();
    if (!IMPL->display) {
        NSLog(@"WebView: failed to create WPE headless display");
        return;
    }
    GSWebDMABufConfigureDisplay(IMPL->display);
    /* The headless display reports no input devices, so pages would see
     * (pointer: none) and (hover: none). This view is driven by AppKit's
     * mouse and keyboard. */
    wpe_display_set_available_input_devices(IMPL->display,
        (WPEAvailableInputDevices)(WPE_AVAILABLE_INPUT_DEVICE_MOUSE | WPE_AVAILABLE_INPUT_DEVICE_KEYBOARD));

    /* The autoplay policy can only be given when the view is made. */
    WebKitAutoplayPolicy autoplay;
    switch ([[self preferences] autoplayPolicy]) {
    case WebAutoplayAllowedWithoutSound:
        autoplay = WEBKIT_AUTOPLAY_ALLOW_WITHOUT_SOUND;
        break;
    case WebAutoplayDenied:
        autoplay = WEBKIT_AUTOPLAY_DENY;
        break;
    default:
        autoplay = WEBKIT_AUTOPLAY_ALLOW;
        break;
    }
    WebKitWebsitePolicies *policies = webkit_website_policies_new_with_policies("autoplay", autoplay, NULL);
    /* A related view gets the opener's session from WebKit. */
    IMPL->isPrivate = related ? webkit_web_view_get_network_session(related) == sPrivateSession
                              : sCreatingPrivate;
    if (IMPL->isPrivate)
        retainPrivateSession();
    if (related)
        IMPL->webView = WEBKIT_WEB_VIEW(g_object_new(WEBKIT_TYPE_WEB_VIEW,
                                                    "related-view", related,
                                                    "website-policies", policies, NULL));
    else if (IMPL->isPrivate)
        IMPL->webView = WEBKIT_WEB_VIEW(g_object_new(WEBKIT_TYPE_WEB_VIEW,
                                                    "display", IMPL->display,
                                                    "network-session", sPrivateSession,
                                                    "website-policies", policies, NULL));
    else
        IMPL->webView = WEBKIT_WEB_VIEW(g_object_new(WEBKIT_TYPE_WEB_VIEW,
                                                    "display", IMPL->display,
                                                    "website-policies", policies, NULL));
    g_object_unref(policies);
    IMPL->relatedPending = related != NULL;
    IMPL->userContent = [[WebUserContentController alloc]
        _initWithManager:webkit_web_view_get_user_content_manager(IMPL->webView) webView:self];
    IMPL->wpeView = webkit_web_view_get_wpe_view(IMPL->webView);
    if (!IMPL->wpeView) {
        NSLog(@"WebView: failed to obtain WPEView");
        return;
    }
    keepDamageOf(IMPL->wpeView);

    int w = (int)NSWidth(frameRect), h = (int)NSHeight(frameRect);
    if (w > 0 && h > 0)
        wpe_toplevel_resize(wpe_view_get_toplevel(IMPL->wpeView), w, h);
    wpe_view_focus_in(IMPL->wpeView);

    g_signal_connect(IMPL->wpeView, "buffer-rendered",
                     G_CALLBACK(onBufferRendered), self);
    g_signal_connect(IMPL->webView, "load-changed",
                     G_CALLBACK(onLoadChanged), self);
    g_signal_connect(IMPL->webView, "load-failed",
                     G_CALLBACK(onLoadFailed), self);
    g_signal_connect(IMPL->webView, "notify::title",
                     G_CALLBACK(onTitleChanged), self);
    g_signal_connect(IMPL->webView, "notify::uri",
                     G_CALLBACK(onURIChanged), self);
    g_signal_connect(IMPL->webView, "permission-request",
                     G_CALLBACK(onPermissionRequest), self);
    g_signal_connect(IMPL->webView, "show-notification",
                     G_CALLBACK(onShowNotification), self);
    g_signal_connect(IMPL->webView, "show-option-menu",
                     G_CALLBACK(onShowOptionMenu), self);
    g_signal_connect(IMPL->webView, "run-color-chooser",
                     G_CALLBACK(onRunColorChooser), self);
    g_signal_connect(IMPL->webView, "script-dialog",
                     G_CALLBACK(onScriptDialog), self);
    g_signal_connect(IMPL->webView, "run-file-chooser",
                     G_CALLBACK(onRunFileChooser), self);
    g_signal_connect(IMPL->webView, "authenticate",
                     G_CALLBACK(onAuthenticate), self);
    g_signal_connect(IMPL->webView, "load-failed-with-tls-errors",
                     G_CALLBACK(onTLSErrors), self);
    g_signal_connect(IMPL->webView, "insecure-content-detected",
                     G_CALLBACK(onInsecureContent), self);
    g_signal_connect(IMPL->webView, "notify::estimated-load-progress",
                     G_CALLBACK(onProgressChanged), self);
    g_signal_connect(IMPL->webView, "create",
                     G_CALLBACK(onCreate), self);
    g_signal_connect(IMPL->webView, "ready-to-show",
                     G_CALLBACK(onReadyToShow), self);
    g_signal_connect(IMPL->webView, "close",
                     G_CALLBACK(onClose), self);
    g_signal_connect(IMPL->webView, "notify::page-icons",
                     G_CALLBACK(onPageIcons), self);
    g_signal_connect(IMPL->webView, "web-process-terminated",
                     G_CALLBACK(onWebProcessTerminated), self);
    g_signal_connect(IMPL->webView, "notify::is-web-process-responsive",
                     G_CALLBACK(onResponsivenessChanged), self);
    g_signal_connect(IMPL->webView, "notify::is-playing-audio",
                     G_CALLBACK(onAudioStateChanged), self);
    g_signal_connect(IMPL->webView, "notify::is-muted",
                     G_CALLBACK(onAudioStateChanged), self);
    g_signal_connect(IMPL->webView, "enter-fullscreen",
                     G_CALLBACK(onEnterFullScreen), self);
    g_signal_connect(IMPL->webView, "leave-fullscreen",
                     G_CALLBACK(onLeaveFullScreen), self);
    g_signal_connect(IMPL->webView, "notify::camera-capture-state",
                     G_CALLBACK(onCaptureStateChanged), self);
    g_signal_connect(IMPL->webView, "notify::microphone-capture-state",
                     G_CALLBACK(onCaptureStateChanged), self);
    g_signal_connect(IMPL->webView, "decide-policy",
                     G_CALLBACK(onDecidePolicy), self);
    g_object_set_data(G_OBJECT(IMPL->webView), "gs-webview", self);
    IMPL->downloads = [[NSMutableArray alloc] init];
    watchDownloads();

    /* WebKit's pasteboard proxy uses the primary display's clipboard, which is
     * not always this view's display, so watch that one. */
    [GSWebClipboard keepInStep:wpe_display_get_clipboard(wpe_display_get_primary() ?: IMPL->display)];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_preferencesChanged:)
                                                 name:WebPreferencesChangedNotification
                                               object:nil];
    [self _applyPreferences];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_themeChanged:)
                                                 name:GSThemeDidActivateNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_themeChanged:)
                                                 name:NSSystemColorsDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_defaultsChanged:)
                                                 name:NSUserDefaultsDidChangeNotification
                                               object:nil];
    [self _applyTheme];
}

- (void)dealloc
{
    if (_impl) {
        [self _endColorChooser:YES];
        [NSObject cancelPreviousPerformRequestsWithTarget:self
                                                 selector:@selector(_layoutScrollers)
                                                   object:nil];
        if (IMPL->webView) {
            g_signal_handlers_disconnect_by_data(IMPL->webView, self);
            g_signal_handlers_disconnect_by_data(
                webkit_web_view_get_user_content_manager(IMPL->webView), self);
            g_object_set_data(G_OBJECT(IMPL->webView), "gs-webview", NULL);
        }
        [IMPL->vScroller setTarget:nil];
        [IMPL->hScroller setTarget:nil];
        [IMPL->vScroller release];
        [IMPL->hScroller release];
        if (IMPL->scrollScript)
            webkit_user_script_unref(IMPL->scrollScript);
        if (IMPL->scrollStyleSheet)
            webkit_user_style_sheet_unref(IMPL->scrollStyleSheet);
        /* Downloads outlive the view: they carry on into the Downloads
         * folder, with nobody to tell. */
        [IMPL->downloads makeObjectsPerformSelector:@selector(_forgetWebView)];
        [IMPL->downloads release];
        if (IMPL->wpeView)
            g_signal_handlers_disconnect_by_data(IMPL->wpeView, self);
        [IMPL->icon release];
        [[NSNotificationCenter defaultCenter] removeObserver:self];
        setFrame(IMPL, NULL, NULL, 0, 0);
        [IMPL->mainFrame release];
        [IMPL->backForwardList release];
        [IMPL->preferences release];
        [IMPL->groupName release];
        [IMPL->userContent _webViewWillGo];
        [IMPL->userContent release];
        if (IMPL->webView)
            g_object_unref(IMPL->webView);
        if (IMPL->isPrivate)
            releasePrivateSession();
        if (IMPL->display)
            g_object_unref(IMPL->display);
        free(_impl);
        _impl = NULL;
    }
    [super dealloc];
}

/* ---- internal callbacks ---- */

- (void)_bufferRendered:(void *)bufferPtr
{
    WPEBuffer *buffer = (WPEBuffer *)bufferPtr;
    int w = wpe_buffer_get_width(buffer), h = wpe_buffer_get_height(buffer);
    GArray *damage = g_object_steal_qdata(G_OBJECT(IMPL->wpeView), damageQuark());
    WPERectangle whole = {0, 0, w, h};
    const WPERectangle *rects = &whole;
    guint count = 1;
    BOOL shm = WPE_IS_BUFFER_SHM(buffer);
    NSRect content = [self _contentRect];
    /* A new size, or a frame of the other kind, needs the whole frame;
     * otherwise only what changed. */
    BOOL whollyNew = !IMPL->frame || IMPL->frameWidth != w || IMPL->frameHeight != h
                     || shm != (IMPL->frameBuffer == NULL);

    if (WPE_IS_BUFFER_DMA_BUF(buffer)) {
        /* Shown where WebKit drew it: the buffer holds the whole frame. */
        cairo_surface_t *surface = GSWebDMABufSurface(WPE_BUFFER_DMA_BUF(buffer));
        if (!surface) {
            if (damage) {
                g_array_unref(damage);
            }
            return;
        }
        setFrame(IMPL, cairo_surface_reference(surface), buffer, w, h);
        if (!whollyNew && damage) {
            rects = (const WPERectangle *)damage->data;
            count = damage->len;
        }
    } else if (!shm) {
        NSLog(@"WebView: frame of unknown kind %s", G_OBJECT_TYPE_NAME(buffer));
        if (damage) {
            g_array_unref(damage);
        }
        return;
    } else if (whollyNew) {
        setFrame(IMPL, newFrameSurface(w, h), NULL, w, h);
    } else if (damage) {
        rects = (const WPERectangle *)damage->data;
        count = damage->len;
    } else if (!changedRectFromSHM(WPE_BUFFER_SHM(buffer), IMPL->frame, &whole)) {
        return;
    }
    for (guint i = 0; i < count; i++) {
        /* Damage is clipped to the frame: WebKit may round outward. */
        WPERectangle r = rects[i];
        int x1 = MAX(r.x, 0), y1 = MAX(r.y, 0);
        int x2 = MIN(r.x + r.width, w), y2 = MIN(r.y + r.height, h);
        if (x2 <= x1 || y2 <= y1)
            continue;
        r.x = x1; r.y = y1; r.width = x2 - x1; r.height = y2 - y1;
        if (shm && !copyFromSHM(WPE_BUFFER_SHM(buffer), IMPL->frame, r)) {
            break;
        }
        /* The view is flipped: web coordinates are view coordinates moved
         * by where the page sits (beside the scrollers). */
        [self setNeedsDisplayInRect:NSMakeRect(r.x + NSMinX(content), r.y + NSMinY(content),
                                               r.width, r.height)];
    }
    if (damage)
        g_array_unref(damage);
    /* NOTE: do NOT call wpe_view_buffer_rendered() here — that function is what
     * *emits* this signal (WPEView.cpp:983), so calling it would recurse until
     * the stack overflows. We are an observer; the headless WPEView already
     * completed the frame before emitting. */
}

- (void)_loadChanged:(int)event
{
    id d = IMPL->frameLoadDelegate;
    switch (event) {
    case WEBKIT_LOAD_STARTED:
        IMPL->insecureContent = NO;
        [[NSNotificationCenter defaultCenter]
            postNotificationName:WebViewProgressStartedNotification object:self];
        if ([d respondsToSelector:@selector(webView:didStartProvisionalLoadForFrame:)])
            [d webView:self didStartProvisionalLoadForFrame:[self mainFrame]];
        break;
    case WEBKIT_LOAD_COMMITTED:
        [IMPL->icon release];
        IMPL->icon = nil;
        if ([d respondsToSelector:@selector(webView:didCommitLoadForFrame:)])
            [d webView:self didCommitLoadForFrame:[self mainFrame]];
        break;
    case WEBKIT_LOAD_FINISHED:
        [[NSNotificationCenter defaultCenter]
            postNotificationName:WebViewProgressFinishedNotification object:self];
        if ([d respondsToSelector:@selector(webView:didFinishLoadForFrame:)])
            [d webView:self didFinishLoadForFrame:[self mainFrame]];
        break;
    default:
        break;
    }
}

- (void)_loadFailed:(const char *)uri message:(const char *)msg code:(NSInteger)code
{
    id d = IMPL->frameLoadDelegate;
    if ([d respondsToSelector:@selector(webView:didFailLoadWithError:forFrame:)]) {
        NSDictionary *info = [NSDictionary dictionaryWithObjectsAndKeys:
            [NSString stringWithUTF8String:msg ?: "unknown"], NSLocalizedDescriptionKey,
            [NSString stringWithUTF8String:uri ?: ""], @"WebViewFailingURL", nil];
        NSError *err = [NSError errorWithDomain:(code == NSURLErrorCancelled ? NSURLErrorDomain : WebKitErrorDomain)
                                           code:code userInfo:info];
        [d webView:self didFailLoadWithError:err forFrame:[self mainFrame]];
    }
}

- (BOOL)_decidePermissions:(WebPermissions)permissions request:(WebKitPermissionRequest *)request
{
    if (![IMPL->uiDelegate respondsToSelector:
            @selector(webView:decidePermissions:forOrigin:decisionListener:)])
        return FALSE;   /* WebKit denies it */
    NSString *origin = @"";
    const char *uri = webkit_web_view_get_uri(IMPL->webView);
    if (uri) {
        NSURL *url = [NSURL URLWithString:[NSString stringWithUTF8String:uri]];
        origin = [url host] ? [NSString stringWithFormat:@"%@://%@", [url scheme], [url host]]
                            : [NSString stringWithUTF8String:uri];
    }
    GSWebPermissionListener *listener =
        [[[GSWebPermissionListener alloc] initWithRequest:request] autorelease];
    /* The delegate may run a panel; it must not from inside WebKit. */
    [self performSelector:@selector(_askPermission:)
               withObject:[NSArray arrayWithObjects:[NSNumber numberWithUnsignedInteger:permissions],
                              origin, listener, nil]
               afterDelay:0];
    return TRUE;
}

- (void)_askPermission:(NSArray *)question
{
    id d = IMPL->uiDelegate;
    if (![d respondsToSelector:@selector(webView:decidePermissions:forOrigin:decisionListener:)])
        return;   /* the listener denies when it goes */
    [d webView:self decidePermissions:[[question objectAtIndex:0] unsignedIntegerValue]
        forOrigin:[question objectAtIndex:1] decisionListener:[question objectAtIndex:2]];
}

- (BOOL)_decideStorageAccess:(WebKitPermissionRequest *)request
{
    WebKitWebsiteDataAccessPermissionRequest *access =
        WEBKIT_WEBSITE_DATA_ACCESS_PERMISSION_REQUEST(request);
    const char *domain = webkit_website_data_access_permission_request_get_requesting_domain(access);
    const char *site = webkit_website_data_access_permission_request_get_current_domain(access);

    if (![IMPL->uiDelegate respondsToSelector:
            @selector(webView:decideStorageAccessForDomain:onSite:decisionListener:)])
        return FALSE;   /* WebKit denies it */
    /* The delegate may run a sheet; it must not from inside WebKit. */
    [self performSelector:@selector(_askStorageAccess:)
               withObject:[NSArray arrayWithObjects:
                              [NSString stringWithUTF8String:domain ? domain : ""],
                              [NSString stringWithUTF8String:site ? site : ""],
                              [[[GSWebPermissionListener alloc] initWithRequest:request] autorelease],
                              nil]
               afterDelay:0];
    return TRUE;
}

- (void)_askStorageAccess:(NSArray *)question
{
    id d = IMPL->uiDelegate;
    if (![d respondsToSelector:@selector(webView:decideStorageAccessForDomain:onSite:decisionListener:)])
        return;   /* the listener denies when it goes */
    [d webView:self decideStorageAccessForDomain:[question objectAtIndex:0]
        onSite:[question objectAtIndex:1] decisionListener:[question objectAtIndex:2]];
}

static SEL selectorForDialog(WebKitScriptDialogType type)
{
    switch (type) {
    case WEBKIT_SCRIPT_DIALOG_ALERT:
        return @selector(webView:runJavaScriptAlertPanelWithMessage:initiatedByFrame:);
    case WEBKIT_SCRIPT_DIALOG_CONFIRM:
        return @selector(webView:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:);
    case WEBKIT_SCRIPT_DIALOG_PROMPT:
        return @selector(webView:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:);
    case WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM:
        return @selector(webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:);
    }
    return NULL;
}

/* Kept and answered from the run loop: the delegate may run a modal panel,
 * which must not happen inside WebKit's own signal. */
/* The list as an AppKit menu under the element, its current choice checked.
 * Group labels are shown but cannot be chosen. Shown as a context menu: a
 * pop-up button cell's menu tracks the event that opened it, and by the
 * time the run loop gets here that event is gone, so it closed at once. */
- (void)_showOptionMenu:(NSArray *)question
{
    WebKitOptionMenu *menu = [[question objectAtIndex:0] pointerValue];
    NSRect frame = [[question objectAtIndex:1] rectValue];
    NSMenu *list = [[[NSMenu alloc] initWithTitle:@""] autorelease];
    guint n = webkit_option_menu_get_n_items(menu), i;
    NSPoint corner;
    NSEvent *event;

    g_signal_connect(menu, "close", G_CALLBACK(onOptionMenuClose), NULL);
    [list setAutoenablesItems:NO];
    for (i = 0; i < n; i++) {
        WebKitOptionMenuItem *item = webkit_option_menu_get_item(menu, i);
        const char *label = webkit_option_menu_item_get_label(item);
        NSString *title = [NSString stringWithUTF8String:label ? label : ""];
        NSMenuItem *mi;
        if (webkit_option_menu_item_is_group_child(item))
            title = [@"    " stringByAppendingString:title];
        mi = (NSMenuItem *)[list addItemWithTitle:title action:@selector(_optionChosen:)
                                    keyEquivalent:@""];
        [mi setTarget:self];
        [mi setTag:(NSInteger)i];
        [mi setEnabled:webkit_option_menu_item_is_enabled(item)
                       && !webkit_option_menu_item_is_group_label(item)];
        [mi setState:webkit_option_menu_item_is_selected(item) ? NSOnState : NSOffState];
    }
    /* The view is flipped: the element's bottom is its maximum y. */
    corner = [self convertPoint:NSMakePoint(NSMinX(frame), NSMaxY(frame)) toView:nil];
    event = [NSEvent mouseEventWithType:NSLeftMouseDown location:corner modifierFlags:0
                              timestamp:[[NSProcessInfo processInfo] systemUptime]
                           windowNumber:[[self window] windowNumber] context:nil
                            eventNumber:0 clickCount:1 pressure:1.0];
    IMPL->optionChosen = -1;
    [NSMenu popUpContextMenu:list withEvent:event forView:self];
    if (!g_object_get_data(G_OBJECT(menu), "gs-closed")) {
        if (IMPL->optionChosen >= 0)
            webkit_option_menu_activate_item(menu, (guint)IMPL->optionChosen);
        else
            webkit_option_menu_close(menu);
    }
    g_signal_handlers_disconnect_by_func(menu, onOptionMenuClose, NULL);
    g_object_unref(menu);
}

- (void)_optionChosen:(id)sender
{
    IMPL->optionChosen = [sender tag];
}

/* The shared color panel shows the input's color and hands every change to
 * the page as it is made, as other browsers do; closing the panel ends the
 * choice. One input at a time: a new one ends the last. */
- (void)_runColorChooser:(NSValue *)value
{
    WebKitColorChooserRequest *request = [value pointerValue];
    NSColorPanel *panel = [NSColorPanel sharedColorPanel];
    WebKitColor c;

    [self _endColorChooser:YES];
    IMPL->colorRequest = request;   /* the reference taken for the run loop */
    g_signal_connect(request, "finished", G_CALLBACK(onColorChooserFinished), self);
    webkit_color_chooser_request_get_color(request, &c);
    [panel setShowsAlpha:webkit_color_chooser_request_get_supports_alpha(request)];
    [panel setColor:[NSColor colorWithCalibratedRed:c.red green:c.green blue:c.blue alpha:c.alpha]];
    sColorPanelOwner = self;
    [panel setTarget:self];
    [panel setAction:@selector(_colorChosen:)];
    [panel setContinuous:YES];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_colorPanelWillClose:)
                                                 name:NSWindowWillCloseNotification
                                               object:panel];
    [panel orderFront:nil];
}

- (void)_colorChosen:(id)sender
{
    NSColor *color = [[sender color] colorUsingColorSpaceName:NSCalibratedRGBColorSpace];
    WebKitColor c;

    if (!IMPL->colorRequest || !color)
        return;
    c.red = [color redComponent];
    c.green = [color greenComponent];
    c.blue = [color blueComponent];
    c.alpha = [color alphaComponent];
    webkit_color_chooser_request_set_color(IMPL->colorRequest, &c);
}

- (void)_colorPanelWillClose:(NSNotification *)note
{
    (void)note;
    [self _endColorChooser:YES];
}

/* finish: tell the page the choice is made; not when the page ended it. */
- (void)_endColorChooser:(BOOL)finish
{
    NSColorPanel *panel;
    WebKitColorChooserRequest *request = IMPL ? IMPL->colorRequest : NULL;

    if (!request)
        return;
    IMPL->colorRequest = NULL;
    panel = [NSColorPanel sharedColorPanel];
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:NSWindowWillCloseNotification
                                                  object:panel];
    if (sColorPanelOwner == self) {
        sColorPanelOwner = nil;
        [panel setTarget:nil];
    }
    g_signal_handlers_disconnect_by_func(request, onColorChooserFinished, self);
    if (finish)
        webkit_color_chooser_request_finish(request);
    else
        [panel orderOut:nil];
    g_object_unref(request);
}

- (BOOL)_scriptDialog:(WebKitScriptDialog *)dialog
{
    SEL sel = selectorForDialog(webkit_script_dialog_get_dialog_type(dialog));
    if (!sel || ![IMPL->uiDelegate respondsToSelector:sel])
        return NO;
    webkit_script_dialog_ref(dialog);
    [self performSelector:@selector(_answerScriptDialog:)
               withObject:[NSValue valueWithPointer:dialog]
               afterDelay:0];
    return YES;
}

- (void)_answerScriptDialog:(NSValue *)value
{
    WebKitScriptDialog *dialog = [value pointerValue];
    WebKitScriptDialogType type = webkit_script_dialog_get_dialog_type(dialog);
    id d = IMPL->uiDelegate;
    const char *m = webkit_script_dialog_get_message(dialog);
    NSString *message = m ? [NSString stringWithUTF8String:m] : @"";

    /* The delegate may have changed since: then WebKit's answer stands. */
    if ([d respondsToSelector:selectorForDialog(type)]) {
        switch (type) {
        case WEBKIT_SCRIPT_DIALOG_ALERT:
            [d webView:self runJavaScriptAlertPanelWithMessage:message initiatedByFrame:[self mainFrame]];
            break;
        case WEBKIT_SCRIPT_DIALOG_CONFIRM:
            webkit_script_dialog_confirm_set_confirmed(dialog,
                [d webView:self runJavaScriptConfirmPanelWithMessage:message
                    initiatedByFrame:[self mainFrame]]);
            break;
        case WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM:
            webkit_script_dialog_confirm_set_confirmed(dialog,
                [d webView:self runBeforeUnloadConfirmPanelWithMessage:message
                    initiatedByFrame:[self mainFrame]]);
            break;
        case WEBKIT_SCRIPT_DIALOG_PROMPT: {
            const char *def = webkit_script_dialog_prompt_get_default_text(dialog);
            NSString *text = [d webView:self runJavaScriptTextInputPanelWithPrompt:message
                            defaultText:def ? [NSString stringWithUTF8String:def] : @""
                       initiatedByFrame:[self mainFrame]];
            /* Left unset, prompt() returns null, as for Cancel. */
            if (text)
                webkit_script_dialog_prompt_set_text(dialog, [text UTF8String]);
            break;
        }
        }
    }
    webkit_script_dialog_close(dialog);
    webkit_script_dialog_unref(dialog);
}

- (BOOL)_fileChooser:(WebKitFileChooserRequest *)request
{
    SEL sel = @selector(webView:runOpenPanelForFileButtonWithResultListener:allowMultipleFiles:);
    if (![IMPL->uiDelegate respondsToSelector:sel]) {
        /* An application that does not choose the files itself gets the
         * framework's own open panel; WPE would cancel the request. */
        [self performSelector:@selector(_runFileChooser:)
                   withObject:[NSValue valueWithPointer:g_object_ref(request)]
                   afterDelay:0];
        return YES;
    }
    GSWebOpenPanelListener *listener = [[GSWebOpenPanelListener alloc] initWithRequest:request];
    [self performSelector:@selector(_runOpenPanel:) withObject:listener afterDelay:0];
    [listener release];
    return YES;
}

- (void)_runOpenPanel:(GSWebOpenPanelListener *)listener
{
    id d = IMPL->uiDelegate;
    if (![d respondsToSelector:@selector(webView:runOpenPanelForFileButtonWithResultListener:allowMultipleFiles:)])
        return;   /* the listener cancels when it goes */
    [d webView:self runOpenPanelForFileButtonWithResultListener:listener
        allowMultipleFiles:[listener allowsMultipleFiles]];
}

- (BOOL)_failedWithCertificate:(GTlsCertificate *)certificate errors:(GTlsCertificateFlags)errors
                        forURI:(const char *)uri
{
    id d = IMPL->frameLoadDelegate;
    if (![d respondsToSelector:@selector(webView:didFailLoadWithCertificate:errors:forURL:)])
        return NO;
    [d webView:self didFailLoadWithCertificate:[WebCertificate _certificateWithTLSCertificate:certificate]
        errors:(NSUInteger)errors
        forURL:uri ? [NSString stringWithUTF8String:uri] : @""];
    return YES;
}

- (WebCertificate *)serverCertificate
{
    GTlsCertificate *certificate = NULL;
    GTlsCertificateFlags errors = 0;
    if (!IMPL->webView || !webkit_web_view_get_tls_info(IMPL->webView, &certificate, &errors))
        return nil;
    return [WebCertificate _certificateWithTLSCertificate:certificate];
}

- (NSUInteger)certificateErrors
{
    GTlsCertificate *certificate = NULL;
    GTlsCertificateFlags errors = 0;
    if (!IMPL->webView || !webkit_web_view_get_tls_info(IMPL->webView, &certificate, &errors))
        return 0;
    return (NSUInteger)errors;
}

- (void)_noteInsecureContent
{
    IMPL->insecureContent = YES;
}

- (BOOL)hasInsecureContent
{
    return IMPL->insecureContent;
}

- (BOOL)_decideNavigation:(WebKitPolicyDecision *)decision
{
    WebKitNavigationAction *action;
    GSWebPolicyListener *listener;
    NSURLRequest *request;
    const char *uri;

    if (![IMPL->policyDelegate respondsToSelector:
            @selector(webView:decidePolicyForNavigationAction:request:frame:decisionListener:)])
        return FALSE;
    action = webkit_navigation_policy_decision_get_navigation_action(
        WEBKIT_NAVIGATION_POLICY_DECISION(decision));
    /* The delegate is asked about the page, as its protocol says; frames
       inside it go their way. */
    WebKitFrameInfo *target = webkit_navigation_action_get_target_frame_info(action);
    if (target && !webkit_frame_info_is_main_frame(target))
        return FALSE;
    uri = webkit_uri_request_get_uri(webkit_navigation_action_get_request(action));
    request = [NSURLRequest requestWithURL:
        [NSURL URLWithString:[NSString stringWithUTF8String:uri ?: ""]]];
    listener = [[[GSWebPolicyListener alloc] initWithDecision:decision] autorelease];
    /* From the run loop: the delegate may load a page in place of this
       one, which WebKit does not take from inside its own signal. */
    [self performSelector:@selector(_askPolicyDelegate:)
               withObject:[NSArray arrayWithObjects:actionInformation(action), request, listener, nil]
               afterDelay:0];
    return TRUE;
}

- (void)_askPolicyDelegate:(NSArray *)question
{
    id d = IMPL->policyDelegate;
    id listener = [question objectAtIndex:2];

    if ([d respondsToSelector:@selector(webView:decidePolicyForNavigationAction:request:frame:decisionListener:)]) {
        [d webView:self decidePolicyForNavigationAction:[question objectAtIndex:0]
            request:[question objectAtIndex:1] frame:[self mainFrame] decisionListener:listener];
    } else {
        [listener use];
    }
}

- (NSImage *)mainFrameIcon
{
    return IMPL ? IMPL->icon : nil;
}

/* Of the sizes a site offers, the smallest that is still sharp at 32
   pixels, the size the largest uses of it need. */
- (void)_iconsChanged:(WebKitImageList *)icons
{
    WebKitImage *best = NULL;
    id d;

    if (!IMPL || !icons)
        return;
    for (gsize i = 0; i < webkit_image_list_get_length(icons); i++) {
        WebKitImage *image = webkit_image_list_get(icons, i);
        int w = webkit_image_get_width(image), bw = best ? webkit_image_get_width(best) : 0;
        if (!best || (bw < 32 && w > bw) || (w >= 32 && w < bw))
            best = image;
    }
    if (!best)
        return;
    [IMPL->icon release];
    IMPL->icon = [imageFromWebKitImage(best) retain];
    d = IMPL->frameLoadDelegate;
    if (IMPL->icon && [d respondsToSelector:@selector(webView:didReceiveIcon:forFrame:)])
        [d webView:self didReceiveIcon:IMPL->icon forFrame:[self mainFrame]];
}

- (BOOL)isWebProcessResponsive
{
    return IMPL->webView ? webkit_web_view_get_is_web_process_responsive(IMPL->webView) : NO;
}

- (void)terminateWebProcess
{
    if (IMPL->webView) {
        webkit_web_view_terminate_web_process(IMPL->webView);
    }
}

static WebMediaCaptureState captureState(WebKitMediaCaptureState state)
{
    switch (state) {
    case WEBKIT_MEDIA_CAPTURE_STATE_ACTIVE:
        return WebMediaCaptureActive;
    case WEBKIT_MEDIA_CAPTURE_STATE_MUTED:
        return WebMediaCaptureMuted;
    default:
        return WebMediaCaptureNone;
    }
}

- (WebMediaCaptureState)cameraCaptureState
{
    return IMPL->webView ? captureState(webkit_web_view_get_camera_capture_state(IMPL->webView))
                         : WebMediaCaptureNone;
}

- (WebMediaCaptureState)microphoneCaptureState
{
    return IMPL->webView ? captureState(webkit_web_view_get_microphone_capture_state(IMPL->webView))
                         : WebMediaCaptureNone;
}

- (void)stopMediaCapture
{
    if (!IMPL->webView)
        return;
    webkit_web_view_set_camera_capture_state(IMPL->webView, WEBKIT_MEDIA_CAPTURE_STATE_NONE);
    webkit_web_view_set_microphone_capture_state(IMPL->webView, WEBKIT_MEDIA_CAPTURE_STATE_NONE);
}

- (BOOL)isPlayingAudio
{
    return IMPL->webView && webkit_web_view_is_playing_audio(IMPL->webView);
}

- (BOOL)isMuted
{
    return IMPL->webView && webkit_web_view_get_is_muted(IMPL->webView);
}

- (void)setMuted:(BOOL)muted
{
    if (IMPL->webView)
        webkit_web_view_set_is_muted(IMPL->webView, muted ? TRUE : FALSE);
}

- (void)_audioStateChanged
{
    id d = IMPL->uiDelegate;

    if ([d respondsToSelector:@selector(webViewAudioStateDidChange:)])
        [d webViewAudioStateDidChange:self];
}

- (BOOL)isInFullScreen
{
    return IMPL->fullScreen;
}

/* Taking the headless toplevel out of full screen is what WebKit reads as
 * the window leaving it: it takes the page out and says so through
 * leave-fullscreen. */
- (void)exitFullScreen
{
    if (IMPL->webView && IMPL->fullScreen) {
        wpe_toplevel_unfullscreen(wpe_view_get_toplevel(IMPL->wpeView));
    }
}

- (void)_fullScreenChanged:(NSNumber *)on
{
    id d = IMPL->uiDelegate;

    if (IMPL->fullScreen == [on boolValue]) {
        return;
    }
    IMPL->fullScreen = [on boolValue];
    [self _layoutScrollers];
    if (IMPL->fullScreen) {
        if ([d respondsToSelector:@selector(webViewEnterFullScreen:)]) {
            [d webViewEnterFullScreen:self];
        }
    } else if ([d respondsToSelector:@selector(webViewExitFullScreen:)]) {
        [d webViewExitFullScreen:self];
    }
}

- (void)_captureStateChanged
{
    id d = IMPL->uiDelegate;

    if ([d respondsToSelector:@selector(webViewMediaCaptureStateDidChange:)])
        [d webViewMediaCaptureStateDidChange:self];
}

- (void)_webProcessTerminated:(NSNumber *)reason
{
    id d = IMPL->uiDelegate;

    if ([d respondsToSelector:@selector(webView:webProcessDidTerminate:)]) {
        [d webView:self webProcessDidTerminate:(WebProcessTerminationReason)[reason intValue]];
    }
}

- (void)_responsivenessChanged:(NSNumber *)responsive
{
    id d = IMPL->uiDelegate;

    if ([d respondsToSelector:@selector(webView:webProcessDidBecomeResponsive:)]) {
        [d webView:self webProcessDidBecomeResponsive:[responsive boolValue]];
    }
}

- (void)allowCertificate:(WebCertificate *)certificate forHost:(NSString *)host
{
    if (!IMPL->webView || !certificate || ![host length])
        return;
    webkit_network_session_allow_tls_certificate_for_host(
        webkit_web_view_get_network_session(IMPL->webView),
        (GTlsCertificate *)[certificate _tlsCertificate], [host UTF8String]);
}

static SEL credentialSelector(void)
{
    return @selector(webView:credentialForAuthenticationChallengeOnHost:port:realm:isProxy:previousFailureCount:);
}

/* Client certificates have no API here: WebKit's default (none) stands. */
- (BOOL)_authenticate:(WebKitAuthenticationRequest *)request
{
    if (webkit_authentication_request_get_scheme(request)
            == WEBKIT_AUTHENTICATION_SCHEME_CLIENT_CERTIFICATE_REQUESTED
        || ![IMPL->uiDelegate respondsToSelector:credentialSelector()])
        return NO;
    g_object_ref(request);
    [self performSelector:@selector(_answerAuthentication:)
               withObject:[NSValue valueWithPointer:request]
               afterDelay:0];
    return YES;
}

- (void)_answerAuthentication:(NSValue *)value
{
    WebKitAuthenticationRequest *request = [value pointerValue];
    id d = IMPL->uiDelegate;
    NSURLCredential *credential = nil;

    if ([d respondsToSelector:credentialSelector()]) {
        const char *host = webkit_authentication_request_get_host(request);
        const char *realm = webkit_authentication_request_get_realm(request);
        credential = [d webView:self
            credentialForAuthenticationChallengeOnHost:host ? [NSString stringWithUTF8String:host] : @""
                                                  port:webkit_authentication_request_get_port(request)
                                                 realm:realm ? [NSString stringWithUTF8String:realm] : @""
                                               isProxy:webkit_authentication_request_is_for_proxy(request)
                                  previousFailureCount:webkit_authentication_request_is_retry(request) ? 1 : 0];
    }
    if (credential) {
        WebKitCredentialPersistence persistence =
            [credential persistence] == NSURLCredentialPersistenceNone
                ? WEBKIT_CREDENTIAL_PERSISTENCE_NONE
                : [credential persistence] == NSURLCredentialPersistencePermanent
                    ? WEBKIT_CREDENTIAL_PERSISTENCE_PERMANENT
                    : WEBKIT_CREDENTIAL_PERSISTENCE_FOR_SESSION;
        WebKitCredential *c = webkit_credential_new([[credential user] UTF8String],
                                                    [[credential password] UTF8String],
                                                    persistence);
        webkit_authentication_request_authenticate(request, c);
        webkit_credential_free(c);
    } else {
        webkit_authentication_request_cancel(request);
    }
    g_object_unref(request);
}

- (void)_locationChangedWithinPage
{
    id d = IMPL->frameLoadDelegate;
    if ([d respondsToSelector:@selector(webView:didChangeLocationWithinPageForFrame:)])
        [d webView:self didChangeLocationWithinPageForFrame:[self mainFrame]];
}

- (void)_titleChanged
{
    id d = IMPL->frameLoadDelegate;
    if ([d respondsToSelector:@selector(webView:didReceiveTitle:forFrame:)])
        [d webView:self didReceiveTitle:[self mainFrameTitle] forFrame:[self mainFrame]];
}

- (void)_progressChanged
{
    id d = IMPL->frameLoadDelegate;
    if ([d respondsToSelector:@selector(webView:didChangeProgress:)])
        [d webView:self didChangeProgress:[self estimatedProgress]];
}

/* ---- The theme ---- */

/* What a page shows where it draws nothing (an empty tab, the moment before
 * the first frame): the theme's text background, the color AppKit puts
 * behind a document. */
static NSColor *themeDocumentBackground(void)
{
    NSColor *c = [[NSColor textBackgroundColor] colorUsingColorSpaceName:NSCalibratedRGBColorSpace];

    return c ? c : [NSColor whiteColor];
}

/* A dark theme is one whose document background is dark. */
static BOOL themeIsDark(void)
{
    NSColor *c = themeDocumentBackground();

    return 0.2126 * [c redComponent] + 0.7152 * [c greenComponent]
         + 0.0722 * [c blueComponent] < 0.5;
}

/* Where no page is loaded (an empty tab, about:blank) WebKit shows the
 * theme's document background. A loaded page keeps WebKit's own white
 * behind it: a page that never asked for dark colors (color-scheme) draws
 * black text on that white, as in every browser. Pages that do ask get
 * their dark colors through dark mode below. */
- (void)_applyPageBackground
{
    const char *uri;
    WebKitColor color = { 1.0, 1.0, 1.0, 1.0 };

    if (!IMPL || !IMPL->webView)
        return;
    uri = webkit_web_view_get_uri(IMPL->webView);
    if (!uri || !*uri || strcmp(uri, "about:blank") == 0) {
        NSColor *bg = themeDocumentBackground();

        color.red = [bg redComponent];
        color.green = [bg greenComponent];
        color.blue = [bg blueComponent];
    }
    webkit_web_view_set_background_color(IMPL->webView, &color);
}

/* Gives WebKit the theme's look for what it draws itself: the background
 * where no page is loaded, dark mode (prefers-color-scheme, and WebKit's
 * own scroll bars and form controls), and overlay or classic scroll bars,
 * as NSScroller's preferred style says. Again whenever the theme changes. */
- (void)_applyTheme
{
    WPESettings *settings;

    if (!IMPL || !IMPL->webView)
        return;
    [self _applyPageBackground];
    [self _layoutScrollers];

    settings = IMPL->display ? wpe_display_get_settings(IMPL->display) : NULL;
    if (settings) {
        GError *error = NULL;

        if (!wpe_settings_set_value(settings, WPE_SETTING_DARK_MODE,
                                    g_variant_new_boolean(themeIsDark()),
                                    WPE_SETTINGS_SOURCE_APPLICATION, &error)) {
            NSLog(@"WebView: cannot set dark mode: %s", error ? error->message : "?");
            g_clear_error(&error);
        }
        if (!wpe_settings_set_value(settings, WPE_SETTING_OVERLAY_SCROLLBARS,
                                    g_variant_new_boolean([NSScroller preferredScrollerStyle]
                                                          == NSScrollerStyleOverlay),
                                    WPE_SETTINGS_SOURCE_APPLICATION, &error)) {
            NSLog(@"WebView: cannot set the scroll bar style: %s", error ? error->message : "?");
            g_clear_error(&error);
        }
    }
    [self setNeedsDisplay:YES];
}

- (void)_defaultsChanged:(NSNotification *)note
{
    (void)note;
    /* After GNUstep has read the new defaults and forgotten its interface
     * styles: the scrollers' side may have changed. */
    [self performSelector:@selector(_layoutScrollers) withObject:nil afterDelay:0];
}

- (void)_themeChanged:(NSNotification *)note
{
    [self _applyTheme];
}

/* ---- Native scrollers -------------------------------------------------
 * The page's own scroll bars are AppKit's: NSScrollers beside the page,
 * placed and drawn as the theme draws every scroll view's, as on macOS,
 * where WebView keeps the page in an NSScrollView. WebKit lays out and
 * scrolls the page in its web process, so a script there reports the
 * page's size and scroll position, which set the scrollers, and moving a
 * scroller scrolls the page. WebKit's own scroll bars for the page are
 * hidden; boxes that scroll inside a page keep them, as in Safari.
 *
 * Only for classic scroll bars: when the theme prefers overlay scroll bars
 * WebKit draws its own, which overlay the page as they should.
 */

#define GS_SCROLL_WORLD   "gnustep-webview"
#define GS_SCROLL_HANDLER "gnustepScroll"

/* Reports scrollX, scrollY, scrollWidth, scrollHeight, clientWidth and
 * clientHeight of the top frame, once per animation frame while they
 * change. Runs in a world of its own: the page cannot see it or send
 * messages to it. */
static const char *scrollScriptSource =
    "(function () {\n"
    "  var handler = window.webkit && window.webkit.messageHandlers\n"
    "                && window.webkit.messageHandlers." GS_SCROLL_HANDLER ";\n"
    "  if (!handler) return;\n"
    "  var pending = false, last = '';\n"
    "  function send() {\n"
    "    pending = false;\n"
    "    var e = document.scrollingElement || document.documentElement;\n"
    "    if (!e) return;\n"
    "    var m = [Math.round(window.scrollX), Math.round(window.scrollY),\n"
    "             e.scrollWidth, e.scrollHeight, e.clientWidth, e.clientHeight].join(',');\n"
    "    if (m !== last) { last = m; handler.postMessage(m); }\n"
    "  }\n"
    "  function changed() {\n"
    "    if (!pending) { pending = true; requestAnimationFrame(send); }\n"
    "  }\n"
    "  addEventListener('scroll', changed, { passive: true });\n"
    "  addEventListener('resize', changed);\n"
    "  addEventListener('load', changed);\n"
    "  var watch = new ResizeObserver(changed);\n"
    "  watch.observe(document.documentElement);\n"
    "  if (document.body) watch.observe(document.body);\n"
    "  else addEventListener('DOMContentLoaded', function () {\n"
    "    if (document.body) watch.observe(document.body); changed(); });\n"
    "  changed();\n"
    "})();\n";

/* Hides WebKit's scroll bars for the page itself, from the user level so
 * that a page's own scroll bar styles do not bring them back. */
static const char *scrollStyleSource =
    "html::-webkit-scrollbar, body::-webkit-scrollbar {\n"
    "  width: 0 !important; height: 0 !important;\n"
    "}\n"
    "html { scrollbar-width: none !important; }\n";

static void onScrollMessage(WebKitUserContentManager *m, JSCValue *value, gpointer data)
{
    double v[6];
    char *s;

    (void)m;
    s = jsc_value_to_string(value);
    if (s && sscanf(s, "%lf,%lf,%lf,%lf,%lf,%lf", &v[0], &v[1], &v[2], &v[3], &v[4], &v[5]) == 6)
        [(WebView *)data _scrollMetrics:v];
    g_free(s);
}

/* Classic scroll bars, not in full screen, and not turned off with the
 * GSWebViewNativeScrollers default. */
- (BOOL)_wantsNativeScrollers
{
    id off = [[NSUserDefaults standardUserDefaults] objectForKey:@"GSWebViewNativeScrollers"];

    if (!IMPL || !IMPL->webView || IMPL->fullScreen)
        return NO;
    if (off && ![off boolValue])
        return NO;
    return [NSScroller preferredScrollerStyle] != NSScrollerStyleOverlay;
}

/* Where the page is: the view but for the scrollers. */
- (NSRect)_contentRect
{
    NSRect b = [self bounds];
    CGFloat sw;

    if (!IMPL || !IMPL->nativeScrolling)
        return b;
    sw = [NSScroller scrollerWidth];
    if (IMPL->scrollerOnLeft)
        b.origin.x += sw;
    b.size.width = MAX(NSWidth(b) - sw, 1.0);
    if (IMPL->horizontalShown)
        b.size.height = MAX(NSHeight(b) - sw, 1.0);
    return b;
}

- (void)_reinstallScrollScript
{
    WebKitUserContentManager *manager;

    if (!IMPL || !IMPL->webView || !IMPL->nativeScrolling || !IMPL->scrollScript)
        return;
    manager = webkit_web_view_get_user_content_manager(IMPL->webView);
    webkit_user_content_manager_remove_script(manager, IMPL->scrollScript);
    webkit_user_content_manager_add_script(manager, IMPL->scrollScript);
}

/* Starts or stops the page's reports and hides or shows WebKit's own
 * scroll bars for the page; pages already loaded get them on reload. */
- (void)_setNativeScrolling:(BOOL)on
{
    WebKitUserContentManager *manager = webkit_web_view_get_user_content_manager(IMPL->webView);

    IMPL->nativeScrolling = on;
    if (!IMPL->scrollScript) {
        IMPL->scrollScript = webkit_user_script_new_for_world(scrollScriptSource,
            WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_END,
            GS_SCROLL_WORLD, NULL, NULL);
        IMPL->scrollStyleSheet = webkit_user_style_sheet_new(scrollStyleSource,
            WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, WEBKIT_USER_STYLE_LEVEL_USER, NULL, NULL);
    }
    if (!IMPL->scrollHandlerRegistered) {
        IMPL->scrollHandlerRegistered = webkit_user_content_manager_register_script_message_handler(
            manager, GS_SCROLL_HANDLER, GS_SCROLL_WORLD);
        if (IMPL->scrollHandlerRegistered)
            g_signal_connect(manager, "script-message-received::" GS_SCROLL_HANDLER,
                             G_CALLBACK(onScrollMessage), self);
        else
            NSLog(@"WebView: cannot receive the page's scroll position");
    }
    if (on) {
        webkit_user_content_manager_add_script(manager, IMPL->scrollScript);
        webkit_user_content_manager_add_style_sheet(manager, IMPL->scrollStyleSheet);
        /* The page that is showing gets them now, not at its next load. */
        webkit_web_view_evaluate_javascript(IMPL->webView, scrollScriptSource, -1,
                                            GS_SCROLL_WORLD, NULL, NULL, NULL, NULL);
    } else {
        webkit_user_content_manager_remove_script(manager, IMPL->scrollScript);
        webkit_user_content_manager_remove_style_sheet(manager, IMPL->scrollStyleSheet);
        IMPL->horizontalShown = NO;
    }
}

/* Places the scrollers as NSScrollView does: on the right for the
 * Macintosh and Windows interface styles, on the left otherwise (NeXT). */
- (void)_layoutScrollers
{
    NSRect b;
    CGFloat sw;
    BOOL on, left;
    NSInterfaceStyle style;

    if (!IMPL)
        return;
    on = [self _wantsNativeScrollers];
    if (on != IMPL->nativeScrolling)
        [self _setNativeScrolling:on];
    style = NSInterfaceStyleForKey(@"NSScrollViewInterfaceStyle", nil);
    left = !(style == NSMacintoshInterfaceStyle || style == NSWindows95InterfaceStyle);
    IMPL->scrollerOnLeft = left;

    b = [self bounds];
    sw = [NSScroller scrollerWidth];
    if (on && !IMPL->vScroller) {
        IMPL->vScroller = [[GSWebScroller alloc] initWithFrame:NSMakeRect(0, 0, sw, 4 * sw)];
        [IMPL->vScroller setTarget:self];
        [IMPL->vScroller setAction:@selector(_scrollerMoved:)];
        [IMPL->vScroller setEnabled:NO];
        [self addSubview:IMPL->vScroller];
        IMPL->hScroller = [[GSWebScroller alloc] initWithFrame:NSMakeRect(0, 0, 4 * sw, sw)];
        [IMPL->hScroller setTarget:self];
        [IMPL->hScroller setAction:@selector(_scrollerMoved:)];
        [IMPL->hScroller setEnabled:NO];
        [self addSubview:IMPL->hScroller];
    }
    if (IMPL->vScroller) {
        CGFloat hh = (on && IMPL->horizontalShown) ? sw : 0.0;

        [IMPL->vScroller setHidden:!on];
        [IMPL->hScroller setHidden:!(on && IMPL->horizontalShown)];
        /* The view is flipped: its bottom is its maximum y. */
        [IMPL->vScroller setFrame:NSMakeRect(left ? 0.0 : NSWidth(b) - sw, 0.0,
                                             sw, MAX(NSHeight(b) - hh, 0.0))];
        [IMPL->hScroller setFrame:NSMakeRect(left ? sw : 0.0, NSHeight(b) - sw,
                                             MAX(NSWidth(b) - sw, 0.0), sw)];
        [IMPL->vScroller setNeedsDisplay:YES];
        [IMPL->hScroller setNeedsDisplay:YES];
    }
    [self _resizeWebContent];
    [self setNeedsDisplay:YES];
}

static void setScroller(GSWebScroller *s, double pos, double total, double visible, BOOL keepValue)
{
    if (total > visible + 1.0 && visible > 0.0) {
        double range = total - visible;

        [s setEnabled:YES];
        [s setKnobProportion:(float)(visible / total)];
        if (!keepValue)
            [s setFloatValue:(float)MIN(MAX(pos / range, 0.0), 1.0)];
    } else {
        [s setEnabled:NO];
        [s setKnobProportion:1.0];
        [s setFloatValue:0.0];
    }
}

/* scrollX, scrollY, scrollWidth, scrollHeight, clientWidth, clientHeight */
- (void)_scrollMetrics:(const double *)m
{
    BOOL wide;

    if (!IMPL || !IMPL->nativeScrolling)
        return;
    IMPL->scrollX = m[0];
    IMPL->scrollY = m[1];
    IMPL->scrollWidth = m[2];
    IMPL->scrollHeight = m[3];
    IMPL->clientWidth = m[4];
    IMPL->clientHeight = m[5];
    wide = m[2] > m[4] + 1.0;
    if (wide != IMPL->horizontalShown) {
        IMPL->horizontalShown = wide;
        [self _layoutScrollers];
    }
    setScroller((GSWebScroller *)IMPL->vScroller, m[1], m[3], m[5],
                ((GSWebScroller *)IMPL->vScroller)->tracking);
    setScroller((GSWebScroller *)IMPL->hScroller, m[0], m[2], m[4],
                ((GSWebScroller *)IMPL->hScroller)->tracking);
}

- (void)_scrollerTrackingEnded:(NSScroller *)scroller
{
    (void)scroller;
    if (!IMPL)
        return;
    setScroller((GSWebScroller *)IMPL->vScroller, IMPL->scrollY, IMPL->scrollHeight,
                IMPL->clientHeight, NO);
    setScroller((GSWebScroller *)IMPL->hScroller, IMPL->scrollX, IMPL->scrollWidth,
                IMPL->clientWidth, NO);
}

/* A scroller moved: scroll the page there, a line (an arrow) or a page
 * (the slot, or an arrow with Alt) at a time, or to where the knob is. */
- (void)_scrollerMoved:(NSScroller *)s
{
    BOOL vertical = (s == IMPL->vScroller);
    double pos = vertical ? IMPL->scrollY : IMPL->scrollX;
    double total = vertical ? IMPL->scrollHeight : IMPL->scrollWidth;
    double visible = vertical ? IMPL->clientHeight : IMPL->clientWidth;
    double range = MAX(total - visible, 0.0), line = 40.0, page = MAX(visible - line, line);
    double to;
    char js[160];

    switch ([s hitPart]) {
    case NSScrollerDecrementLine: to = pos - line; break;
    case NSScrollerIncrementLine: to = pos + line; break;
    case NSScrollerDecrementPage: to = pos - page; break;
    case NSScrollerIncrementPage: to = pos + page; break;
    default:                      to = [s floatValue] * range; break;
    }
    to = MIN(MAX(to, 0.0), range);
    /* Held arrows repeat before the page reports back: count from here. */
    if (vertical)
        IMPL->scrollY = to;
    else
        IMPL->scrollX = to;
    if ([s hitPart] != NSScrollerKnob && [s hitPart] != NSScrollerKnobSlot)
        [s setFloatValue:range > 0.0 ? (float)(to / range) : 0.0f];
    snprintf(js, sizeof js, "window.scrollTo({ left: %d, top: %d, behavior: 'instant' });",
             (int)IMPL->scrollX, (int)IMPL->scrollY);
    webkit_web_view_evaluate_javascript(IMPL->webView, js, -1, GS_SCROLL_WORLD,
                                        NULL, NULL, NULL, NULL);
}

/* ---- NSView ---- */

- (BOOL)isFlipped        { return YES; }   /* match web coordinates */
- (BOOL)isOpaque         { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }

- (void)drawRect:(NSRect)dirty
{
    if (!IMPL || !IMPL->frame) {
        [themeDocumentBackground() set];
        NSRectFill(dirty);
        return;
    }

    /* The page fills the view but for the scrollers; the corner where
     * two scrollers meet is the window's. */
    NSRect b = [self _contentRect];
    int w = IMPL->frameWidth, h = IMPL->frameHeight;
    NSGraphicsContext *ctx = [NSGraphicsContext currentContext];
    cairo_t *ct = currentCairo(ctx);

    if (IMPL->nativeScrolling && IMPL->horizontalShown) {
        CGFloat sw = [NSScroller scrollerWidth];
        NSRect all = [self bounds];
        [[NSColor windowBackgroundColor] set];
        NSRectFill(NSMakeRect(IMPL->scrollerOnLeft ? 0.0 : NSMaxX(all) - sw,
                              NSMaxY(all) - sw, sw, sw));
    }
    if (!ct) {
        /* A context without cairo gets the frame as an image. */
        [ctx saveGraphicsState];
        [self _concatFlipForHeight:NSHeight(b) atY:NSMinY(b)];
        [[self currentFrameImageRep] drawInRect:NSMakeRect(NSMinX(b), 0.0, NSWidth(b), NSHeight(b))];
        [ctx restoreGraphicsState];
        return;
    }

    /* The backend keeps the view's transform to itself and applies it per
     * operation, as for its own images. The view is flipped, so in its
     * coordinates the frame's rows run top to bottom as they do in memory. */
    NSAffineTransformStruct m = [[ctx GSCurrentCTM] transformStruct];
    cairo_matrix_t ctm;
    cairo_matrix_init(&ctm, m.m11, m.m12, m.m21, m.m22, m.tX, m.tY);
    cairo_save(ct);
    cairo_transform(ct, &ctm);
    cairo_new_path(ct);
    /* Only what needs drawing: a small change costs a small upload. */
    const NSRect *rects;
    NSInteger count;
    [self getRectsBeingDrawn:&rects count:&count];
    for (NSInteger i = 0; i < count; i++) {
        NSRect r = NSIntersectionRect(rects[i], b);
        if (!NSIsEmptyRect(r))
            cairo_rectangle(ct, NSMinX(r), NSMinY(r), NSWidth(r), NSHeight(r));
    }
    cairo_translate(ct, NSMinX(b), NSMinY(b));
    /* While the view is being resized the frame of the old size is shown
     * stretched until WebKit sends one of the new size. */
    if (w != (int)NSWidth(b) || h != (int)NSHeight(b)) {
        cairo_scale(ct, NSWidth(b) / w, NSHeight(b) / h);
    }
    cairo_set_source_surface(ct, IMPL->frame, 0.0, 0.0);
    cairo_set_operator(ct, CAIRO_OPERATOR_SOURCE);
    cairo_fill(ct);
    cairo_restore(ct);
}

/* This view is flipped so that AppKit event coordinates line up with web
 * coordinates (origin top-left). A bitmap draws bottom-up, so the flip is
 * undone for a blit of height rows whose top is at y. */
- (void)_concatFlipForHeight:(CGFloat)height atY:(CGFloat)y
{
    if ([self isFlipped]) {
        NSAffineTransform *t = [NSAffineTransform transform];
        [t translateXBy:0.0 yBy:y + height];
        [t scaleXBy:1.0 yBy:-1.0];
        [t concat];
    }
}

/* Keep the web content the same size as the view. Otherwise the frame is
 * stretched to fit in -drawRect: while input stays in view coordinates, so
 * clicks land away from what is drawn. */
- (void)_resizeWebContent
{
    NSSize size = [self _contentRect].size;
    if (IMPL && IMPL->wpeView && size.width > 0 && size.height > 0) {
        wpe_toplevel_resize(wpe_view_get_toplevel(IMPL->wpeView),
                            (int)size.width, (int)size.height);
    }
}

- (void)setFrameSize:(NSSize)size
{
    [super setFrameSize:size];
    [self _layoutScrollers];
}

/* GNUstep's -setFrame: does not go through -setFrameSize:, and containers
 * such as NSTabView size their views with it. */
- (void)setFrame:(NSRect)frame
{
    [super setFrame:frame];
    [self _layoutScrollers];
}

/* ---- Input ------------------------------------------------------------
 * NSEvent -> WPEEvent. The view is flipped, so our y already matches web
 * coordinates (origin top-left) and no flip is needed here.
 */

static WPEModifiers modifiersFromNSEvent(NSEvent *e)
{
    NSUInteger f = [e modifierFlags];
    int m = 0;
    if (f & NSControlKeyMask)  m |= WPE_MODIFIER_KEYBOARD_CONTROL;
    if (f & NSShiftKeyMask)    m |= WPE_MODIFIER_KEYBOARD_SHIFT;
    if (f & NSAlternateKeyMask) m |= WPE_MODIFIER_KEYBOARD_ALT;
    if (f & NSCommandKeyMask)  m |= WPE_MODIFIER_KEYBOARD_META;
    if (f & NSAlphaShiftKeyMask) m |= WPE_MODIFIER_KEYBOARD_CAPS_LOCK;
    /* WebKit reads which buttons are held from the modifiers. Like the Wayland
     * backend, include the button on press and while dragging, and drop it on
     * release; otherwise pages see buttons == 0 and drags (sliders, text
     * selection) do nothing. */
    switch ([e type]) {
    case NSLeftMouseDown:
    case NSLeftMouseDragged:  m |= WPE_MODIFIER_POINTER_BUTTON1; break;
    case NSOtherMouseDown:
    case NSOtherMouseDragged: m |= WPE_MODIFIER_POINTER_BUTTON2; break;
    case NSRightMouseDown:
    case NSRightMouseDragged: m |= WPE_MODIFIER_POINTER_BUTTON3; break;
    default: break;
    }
    return (WPEModifiers)m;
}

static guint32 timeFromNSEvent(NSEvent *e)
{
    return (guint32)([e timestamp] * 1000.0);
}

/* Map an NSEvent key to an xkb keysym. Printable ASCII maps to itself;
 * everything else needs an explicit XKB_KEY_* constant.
 *
 * A key typed without Command or Control uses the character it produces
 * ([e characters]): GNUstep's charactersIgnoringModifiers drops Shift as
 * well, so Shift-2 came through as "2" instead of "@" (and Shift-1 as "1",
 * and so on). Shortcuts keep the unmodified key, as WebKit expects. */
static guint keysymForNSEvent(NSEvent *e)
{
    NSString *chars = nil;
    if (!([e modifierFlags] & (NSCommandKeyMask | NSControlKeyMask))) {
        chars = [e characters];
        if ([chars length] && [chars characterAtIndex:0] < 0x20)
            chars = nil;
    }
    if (![chars length])
        chars = [e charactersIgnoringModifiers];
    if ([chars length] == 0)
        return 0;
    unichar c = [chars characterAtIndex:0];

    switch (c) {
    case NSUpArrowFunctionKey:    return XKB_KEY_Up;
    case NSDownArrowFunctionKey:  return XKB_KEY_Down;
    case NSLeftArrowFunctionKey:  return XKB_KEY_Left;
    case NSRightArrowFunctionKey: return XKB_KEY_Right;
    case NSPageUpFunctionKey:     return XKB_KEY_Page_Up;
    case NSPageDownFunctionKey:   return XKB_KEY_Page_Down;
    case NSHomeFunctionKey:       return XKB_KEY_Home;
    case NSEndFunctionKey:        return XKB_KEY_End;
    case NSDeleteFunctionKey:     return XKB_KEY_Delete;
    case NSInsertFunctionKey:     return XKB_KEY_Insert;
    case NSF1FunctionKey:         return XKB_KEY_F1;
    case NSF2FunctionKey:         return XKB_KEY_F2;
    case NSF3FunctionKey:         return XKB_KEY_F3;
    case NSF4FunctionKey:         return XKB_KEY_F4;
    case NSF5FunctionKey:         return XKB_KEY_F5;
    case NSF6FunctionKey:         return XKB_KEY_F6;
    case NSF7FunctionKey:         return XKB_KEY_F7;
    case NSF8FunctionKey:         return XKB_KEY_F8;
    case NSF9FunctionKey:         return XKB_KEY_F9;
    case NSF10FunctionKey:        return XKB_KEY_F10;
    case NSF11FunctionKey:        return XKB_KEY_F11;
    case NSF12FunctionKey:        return XKB_KEY_F12;
    case 0x7F: case 0x08:         return XKB_KEY_BackSpace;
    case 0x1B:                    return XKB_KEY_Escape;
    case '\r': case 0x03:         return XKB_KEY_Return;
    case '\t':                    return XKB_KEY_Tab;
    default: break;
    }
    if (c >= 0x20 && c < 0x7F)
        return (guint)c;              /* ASCII keysyms are the ASCII value */
    if (c >= 0x100)
        return (guint)c + 0x01000000; /* Unicode -> keysym */
    return 0;
}

/* Where an event is on the page: in view coordinates, less where the page
 * sits beside the scrollers, and kept on the page (a wheel over a scroller
 * scrolls the page at its edge). */
- (NSPoint)_pagePointForEvent:(NSEvent *)e
{
    NSPoint p = [self convertPoint:[e locationInWindow] fromView:nil];
    NSRect c = [self _contentRect];

    p.x = MIN(MAX(p.x, NSMinX(c)), NSMaxX(c) - 1.0) - NSMinX(c);
    p.y = MIN(MAX(p.y, NSMinY(c)), NSMaxY(c) - 1.0) - NSMinY(c);
    return p;
}

- (void)_sendPointer:(NSEvent *)e type:(int)type button:(guint)button
{
    if (!IMPL || !IMPL->wpeView) return;
    NSPoint p = [self _pagePointForEvent:e];
    /* WPE asserts press_count is zero for anything but a DOWN event. */
    guint pressCount = (type == WPE_EVENT_POINTER_DOWN) ? (guint)[e clickCount] : 0;
    WPEEvent *ev = wpe_event_pointer_button_new((WPEEventType)type, IMPL->wpeView,
        WPE_INPUT_SOURCE_MOUSE, timeFromNSEvent(e), modifiersFromNSEvent(e),
        button, p.x, p.y, pressCount);
    if (!ev) return;
    wpe_view_event(IMPL->wpeView, ev);
    wpe_event_unref(ev);
}

- (void)mouseDown:(NSEvent *)e        { [self _sendPointer:e type:WPE_EVENT_POINTER_DOWN button:1]; }
- (void)mouseUp:(NSEvent *)e          { [self _sendPointer:e type:WPE_EVENT_POINTER_UP   button:1]; }
- (void)rightMouseDown:(NSEvent *)e   { [self _sendPointer:e type:WPE_EVENT_POINTER_DOWN button:3]; }
- (void)rightMouseUp:(NSEvent *)e     { [self _sendPointer:e type:WPE_EVENT_POINTER_UP   button:3]; }
- (void)otherMouseDown:(NSEvent *)e   { [self _sendPointer:e type:WPE_EVENT_POINTER_DOWN button:2]; }
- (void)otherMouseUp:(NSEvent *)e     { [self _sendPointer:e type:WPE_EVENT_POINTER_UP   button:2]; }

- (void)_sendMove:(NSEvent *)e
{
    if (!IMPL || !IMPL->wpeView) return;
    NSPoint p = [self _pagePointForEvent:e];
    WPEEvent *ev = wpe_event_pointer_move_new(WPE_EVENT_POINTER_MOVE, IMPL->wpeView,
        WPE_INPUT_SOURCE_MOUSE, timeFromNSEvent(e), modifiersFromNSEvent(e),
        p.x, p.y, [e deltaX], [e deltaY]);
    if (!ev) return;
    wpe_view_event(IMPL->wpeView, ev);
    wpe_event_unref(ev);
}

- (void)mouseMoved:(NSEvent *)e       { [self _sendMove:e]; }
- (void)mouseDragged:(NSEvent *)e     { [self _sendMove:e]; }
- (void)rightMouseDragged:(NSEvent *)e { [self _sendMove:e]; }
- (void)otherMouseDragged:(NSEvent *)e { [self _sendMove:e]; }

- (void)scrollWheel:(NSEvent *)e
{
    if (!IMPL || !IMPL->wpeView) return;
    NSPoint p = [self _pagePointForEvent:e];
    /* The X11 backend reports a wheel as clicks (one per notch). Sent as
     * clicks rather than as precise pixels, WebKit scrolls by its own line
     * step for the view's size and animates the scroll, as with a wheel in
     * other browsers; precise deltas are meant for touchpads and are
     * applied at once, which jumps. WPE counts wheel clicks the way
     * AppKit does, so the deltas pass unchanged and a page scrolls the way
     * the desktop's scroll views do for the same wheel, whatever direction
     * the system sets. */
    WPEEvent *ev = wpe_event_scroll_new(IMPL->wpeView, WPE_INPUT_SOURCE_MOUSE,
        timeFromNSEvent(e), modifiersFromNSEvent(e),
        [e deltaX], [e deltaY],
        FALSE /* precise */, FALSE /* is_stop */, p.x, p.y);
    if (!ev) return;
    wpe_view_event(IMPL->wpeView, ev);
    wpe_event_unref(ev);
}

- (void)_sendKey:(NSEvent *)e type:(int)type
{
    if (!IMPL || !IMPL->wpeView) return;
    guint keysym = keysymForNSEvent(e);
    if (!keysym) return;
    /* X11 keycodes are evdev codes + 8; AppKit gives us the hardware code. */
    WPEEvent *ev = wpe_event_keyboard_new((WPEEventType)type, IMPL->wpeView,
        WPE_INPUT_SOURCE_KEYBOARD, timeFromNSEvent(e), modifiersFromNSEvent(e),
        (guint)[e keyCode] + 8, keysym);
    if (!ev) return;
    wpe_view_event(IMPL->wpeView, ev);
    wpe_event_unref(ev);
}

- (void)keyDown:(NSEvent *)e { [self _sendKey:e type:WPE_EVENT_KEYBOARD_KEY_DOWN]; }
- (void)keyUp:(NSEvent *)e   { [self _sendKey:e type:WPE_EVENT_KEYBOARD_KEY_UP]; }

- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }

/* A point is more than a device pixel when the screen is scaled
 * (GSScaleFactor). WebKit draws the page at the scale it is told, so that
 * the frame has a pixel for every device pixel and is not stretched when it
 * is drawn into the view. Page and input coordinates stay in points. */
- (void)_updateDeviceScale
{
    NSWindow *window = [self window];
    double scale = window ? [window userSpaceScaleFactor] : 1.0;

    if (!IMPL || !IMPL->wpeView || scale <= 0.0 || scale == IMPL->deviceScale) {
        return;
    }
    IMPL->deviceScale = scale;
    wpe_toplevel_scale_changed(wpe_view_get_toplevel(IMPL->wpeView), scale);
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:NSWindowDidChangeScreenNotification object:nil];
    if ([self window]) {
        [[self window] setAcceptsMouseMovedEvents:YES];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_updateDeviceScale)
                                                     name:NSWindowDidChangeScreenNotification
                                                   object:[self window]];
        [self _updateDeviceScale];
    }
}

/* ---- Navigation ---- */

- (WebFrame *)mainFrame
{
    if (!IMPL)
        return nil;
    if (!IMPL->mainFrame)
        IMPL->mainFrame = [[WebFrame alloc] _initWithWebView:self name:@""];
    return IMPL->mainFrame;
}

- (void)setMainFrameURL:(NSString *)urlString
{
    if (IMPL && IMPL->webView)
        webkit_web_view_load_uri(IMPL->webView, [urlString UTF8String]);
}

- (NSString *)mainFrameURL
{
    if (!IMPL || !IMPL->webView) return nil;
    const char *u = webkit_web_view_get_uri(IMPL->webView);
    return u ? [NSString stringWithUTF8String:u] : nil;
}

- (NSString *)mainFrameTitle
{
    if (!IMPL || !IMPL->webView) return nil;
    const char *t = webkit_web_view_get_title(IMPL->webView);
    return t ? [NSString stringWithUTF8String:t] : @"";
}

- (void)loadHTMLString:(NSString *)html baseURL:(NSString *)baseURL
{
    if (IMPL && IMPL->webView)
        webkit_web_view_load_html(IMPL->webView, [html UTF8String],
                                  baseURL ? [baseURL UTF8String] : NULL);
}

- (void)reload:(id)sender      { (void)sender; if (IMPL->webView) webkit_web_view_reload(IMPL->webView); }
- (void)stopLoading:(id)sender { (void)sender; if (IMPL->webView) webkit_web_view_stop_loading(IMPL->webView); }
- (void)goBack:(id)sender      { (void)sender; if (IMPL->webView) webkit_web_view_go_back(IMPL->webView); }
- (void)goForward:(id)sender   { (void)sender; if (IMPL->webView) webkit_web_view_go_forward(IMPL->webView); }
/* Classic WebKit spellings: these return whether the move happened. */
- (BOOL)goBack
{
    if (![self canGoBack])
        return NO;
    [self goBack:nil];
    return YES;
}

- (BOOL)goForward
{
    if (![self canGoForward])
        return NO;
    [self goForward:nil];
    return YES;
}

/* Target of a URL text field: load whatever it holds. */
- (void)takeStringURLFrom:(id)sender
{
    NSString *url = [sender respondsToSelector:@selector(stringValue)] ? [sender stringValue] : nil;
    if ([url length])
        [self setMainFrameURL:url];
}

- (BOOL)canGoBack     { return IMPL->webView ? webkit_web_view_can_go_back(IMPL->webView) : NO; }
- (BOOL)canGoForward  { return IMPL->webView ? webkit_web_view_can_go_forward(IMPL->webView) : NO; }
- (BOOL)isLoading     { return IMPL->webView ? webkit_web_view_is_loading(IMPL->webView) : NO; }
- (double)estimatedProgress
{
    return IMPL->webView ? webkit_web_view_get_estimated_load_progress(IMPL->webView) : 0.0;
}

/* ---- JavaScript ---- */

static void onResourceData(GObject *src, GAsyncResult *res, gpointer data)
{
    void (^handler)(NSData *) = data;
    gsize length = 0;
    guchar *bytes = webkit_web_resource_get_data_finish(WEBKIT_WEB_RESOURCE(src), res, &length, NULL);

    handler(bytes ? [NSData dataWithBytes:bytes length:length] : nil);
    g_free(bytes);
    Block_release(handler);
}

- (void)fetchMainResourceData:(void (^)(NSData *data))handler
{
    WebKitWebResource *resource = (IMPL && IMPL->webView)
        ? webkit_web_view_get_main_resource(IMPL->webView) : NULL;

    if (!resource) {
        handler(nil);
        return;
    }
    webkit_web_resource_get_data(resource, NULL, onResourceData, Block_copy(handler));
}

typedef struct JSCallCtx { void (^handler)(NSString *, NSError *); } JSCallCtx;

static void onJSFinished(GObject *src, GAsyncResult *res, gpointer data)
{
    JSCallCtx *ctx = (JSCallCtx *)data;
    GError *error = NULL;
    JSCValue *value = webkit_web_view_evaluate_javascript_finish(
        WEBKIT_WEB_VIEW(src), res, &error);
    if (!value) {
        NSError *e = [NSError errorWithDomain:@"WebKitJavaScriptErrorDomain"
                                         code:-1
                                     userInfo:[NSDictionary dictionaryWithObject:
                                        [NSString stringWithUTF8String:
                                            error ? error->message : "unknown"]
                                        forKey:NSLocalizedDescriptionKey]];
        if (error) g_error_free(error);
        if (ctx->handler) ctx->handler(nil, e);
    } else {
        char *str = jsc_value_to_string(value);
        if (ctx->handler) ctx->handler(str ? [NSString stringWithUTF8String:str] : @"", nil);
        g_free(str);
        g_object_unref(value);
    }
    if (ctx->handler) Block_release(ctx->handler);
    free(ctx);
}

- (void)evaluateJavaScript:(NSString *)script
         completionHandler:(void (^)(NSString *, NSError *))handler
{
    if (!IMPL || !IMPL->webView) {
        if (handler) handler(nil, nil);
        return;
    }
    /* The completion handler is optional: scripts are often run for effect. */
    JSCallCtx *ctx = malloc(sizeof(JSCallCtx));
    ctx->handler = handler ? Block_copy(handler) : NULL;
    webkit_web_view_evaluate_javascript(IMPL->webView,
        [script UTF8String], -1, NULL, NULL, NULL, onJSFinished, ctx);
}

- (WebUserContentController *)userContentController
{
    return IMPL ? IMPL->userContent : nil;
}

- (NSBitmapImageRep *)currentFrameImageRep
{
    if (!IMPL || !IMPL->frame) {
        return nil;
    }
    int w = IMPL->frameWidth, h = IMPL->frameHeight;
    /* Read back through cairo: a dma-buf frame is in the X server. */
    cairo_surface_t *image = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, w, h);
    cairo_t *cr = cairo_create(image);
    cairo_set_source_surface(cr, IMPL->frame, 0.0, 0.0);
    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_paint(cr);
    cairo_destroy(cr);
    cairo_surface_flush(image);
    int stride = cairo_image_surface_get_stride(image);
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:w
                      pixelsHigh:h
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSDeviceRGBColorSpace
                     bytesPerRow:w * 4
                    bitsPerPixel:32];
    const unsigned char *src;
    unsigned char *dst = [rep bitmapData];

    /* AppKit's bitmaps are R,G,B,A in memory; the frame is B,G,R,A. */
    src = cairo_image_surface_get_data(image);
    for (int y = 0; y < h; y++) {
        const unsigned char *s = src + (size_t)y * stride;
        unsigned char *d = dst + (size_t)y * w * 4;
        for (int x = 0; x < w; x++, s += 4, d += 4) {
            d[0] = s[2];
            d[1] = s[1];
            d[2] = s[0];
            d[3] = s[3];
        }
    }
    cairo_surface_destroy(image);
    return [rep autorelease];
}

/* ---- Editing and the pasteboard ------------------------------------------
 * WPE has its own clipboard, which on a headless display is not connected to
 * anything the rest of the desktop can see, so the selection is moved through
 * AppKit's general pasteboard instead: -copy:/-cut: read the page's selection
 * and write it there, -paste: inserts the pasteboard's text into the page.
 */

- (NSString *)selectedText
{
    __block NSString *text = nil;
    __block BOOL done = NO;

    if (!IMPL || !IMPL->webView)
        return @"";

    [self evaluateJavaScript:@"window.getSelection ? String(window.getSelection()) : ''"
           completionHandler:^(NSString *result, NSError *error) {
        (void)error;
        text = [result copy];
        done = YES;
    }];

    /* The web process replies on the GLib loop, which GSWebRunLoop pumps from
     * this run loop, so wait briefly rather than returning nothing. */
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while (!done && [until timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return text ? [text autorelease] : @"";
}

- (void)_putSelectionOnPasteboard
{
    NSString *text = [self selectedText];

    if (![text length])
        return;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
    [pb setString:text forType:NSStringPboardType];
}

- (void)copy:(id)sender
{
    (void)sender;
    if (!IMPL || !IMPL->webView)
        return;
    [self _putSelectionOnPasteboard];
    webkit_web_view_execute_editing_command(IMPL->webView, WEBKIT_EDITING_COMMAND_COPY);
}

- (void)cut:(id)sender
{
    (void)sender;
    if (!IMPL || !IMPL->webView)
        return;
    [self _putSelectionOnPasteboard];
    webkit_web_view_execute_editing_command(IMPL->webView, WEBKIT_EDITING_COMMAND_CUT);
}

- (void)paste:(id)sender
{
    (void)sender;
    if (!IMPL || !IMPL->webView)
        return;

    NSString *text = [[NSPasteboard generalPasteboard] stringForType:NSStringPboardType];
    if ([text length]) {
        /* Insert the pasteboard's own text: WPE's clipboard is separate from
         * AppKit's, so WEBKIT_EDITING_COMMAND_PASTE alone would paste whatever
         * was last copied inside the page. */
        webkit_web_view_execute_editing_command_with_argument(IMPL->webView,
            "InsertText", [text UTF8String]);
    } else {
        webkit_web_view_execute_editing_command(IMPL->webView, WEBKIT_EDITING_COMMAND_PASTE);
    }
}

- (void)selectAll:(id)sender
{
    (void)sender;
    if (IMPL && IMPL->webView)
        webkit_web_view_execute_editing_command(IMPL->webView, WEBKIT_EDITING_COMMAND_SELECT_ALL);
}

- (void)delete:(id)sender
{
    (void)sender;
    if (IMPL && IMPL->webView)
        webkit_web_view_execute_editing_command(IMPL->webView, "Delete");
}

/* ---- Uploads ---- */

- (void)_runFileChooser:(NSValue *)value
{
    WebKitFileChooserRequest *request = WEBKIT_FILE_CHOOSER_REQUEST([value pointerValue]);
    NSOpenPanel *panel = [NSOpenPanel openPanel];

    [panel setCanChooseFiles:YES];
    [panel setCanChooseDirectories:NO];
    [panel setAllowsMultipleSelection:webkit_file_chooser_request_get_select_multiple(request)];
    /* The page checks the types it asked for (accept=) itself. */
    if ([panel runModalForTypes:nil] == NSOKButton && [[panel filenames] count] > 0) {
        GPtrArray *files = g_ptr_array_new();
        g_ptr_array_set_free_func(files, g_free);
        for (NSString *file in [panel filenames]) {
            /* The name's own bytes, with % escaped: WebKit decodes %xx. */
            gchar **parts = g_strsplit([file fileSystemRepresentation], "%", -1);
            g_ptr_array_add(files, g_strjoinv("%25", parts));
            g_strfreev(parts);
        }
        g_ptr_array_add(files, NULL);
        webkit_file_chooser_request_select_files(request, (const gchar * const *)files->pdata);
        g_ptr_array_free(files, TRUE);
    } else
        webkit_file_chooser_request_cancel(request);
    g_object_unref(request);
}

- (void)setPageZoom:(double)zoom
{
    if (IMPL && IMPL->webView)
        webkit_web_view_set_zoom_level(IMPL->webView, zoom);
}

- (double)pageZoom
{
    return (IMPL && IMPL->webView) ? webkit_web_view_get_zoom_level(IMPL->webView) : 1.0;
}

/* ---- Text zoom ---- */

- (void)makeTextLarger:(id)sender
{
    (void)sender;
    if (IMPL && IMPL->webView)
        webkit_web_view_set_zoom_level(IMPL->webView, webkit_web_view_get_zoom_level(IMPL->webView) * 1.1);
}

- (void)makeTextSmaller:(id)sender
{
    (void)sender;
    if (IMPL && IMPL->webView)
        webkit_web_view_set_zoom_level(IMPL->webView, webkit_web_view_get_zoom_level(IMPL->webView) / 1.1);
}

- (void)makeTextStandardSize:(id)sender
{
    (void)sender;
    if (IMPL && IMPL->webView)
        webkit_web_view_set_zoom_level(IMPL->webView, 1.0);
}

/* ---- Preferences ---- */

- (WebPreferences *)preferences
{
    if (!IMPL)
        return nil;
    if (!IMPL->preferences)
        IMPL->preferences = [[WebPreferences standardPreferences] retain];
    return IMPL->preferences;
}

- (void)setPreferences:(WebPreferences *)preferences
{
    if (!IMPL || IMPL->preferences == preferences)
        return;
    [IMPL->preferences release];
    IMPL->preferences = [preferences retain];
    [self _applyPreferences];
}

- (void)setPreferencesIdentifier:(NSString *)identifier
{
    WebPreferences *prefs = [[WebPreferences alloc] initWithIdentifier:identifier];
    [self setPreferences:prefs];
    [prefs release];
}

- (NSString *)preferencesIdentifier { return [[self preferences] identifier]; }

- (void)_preferencesChanged:(NSNotification *)note
{
    if ([note object] == [self preferences])
        [self _applyPreferences];
}

- (void)_applyPreferences
{
    if (!IMPL || !IMPL->webView)
        return;
    WebPreferences *p = [self preferences];
    WebKitSettings *settings = webkit_web_view_get_settings(IMPL->webView);
    g_object_set(settings,
        "enable-javascript", [p isJavaScriptEnabled] ? TRUE : FALSE,
        "auto-load-images", [p loadsImagesAutomatically] ? TRUE : FALSE,
        "default-font-family", [[p standardFontFamily] UTF8String],
        "serif-font-family", [[p serifFontFamily] UTF8String],
        "sans-serif-font-family", [[p sansSerifFontFamily] UTF8String],
        "monospace-font-family", [[p fixedFontFamily] UTF8String],
        "default-font-size", (guint32)[p defaultFontSize],
        "default-monospace-font-size", (guint32)[p defaultFixedFontSize],
        "minimum-font-size", (guint32)[p minimumFontSize],
        "enable-smooth-scrolling", TRUE,
        NULL);
    /* For debugging pages: with WEBKIT_CONSOLE_STDOUT set, their console
     * messages (errors included) are printed on the application's stdout. */
    if (getenv("WEBKIT_CONSOLE_STDOUT"))
        g_object_set(settings, "enable-write-console-messages-to-stdout", TRUE, NULL);
    /* For testing pages that capture on a machine without a camera or
     * microphone: with WEBKIT_MOCK_CAPTURE_DEVICES set, WebKit offers
     * pretend ones. */
    if (getenv("WEBKIT_MOCK_CAPTURE_DEVICES"))
        g_object_set(settings, "enable-mock-capture-devices", TRUE, NULL);
}

/* ---- History ---- */

- (WebBackForwardList *)backForwardList
{
    if (!IMPL)
        return nil;
    if (!IMPL->backForwardList)
        IMPL->backForwardList = [[WebBackForwardList alloc] _initWithWebView:self];
    return IMPL->backForwardList;
}

/* WPE always keeps a back/forward list. */
- (void)setMaintainsBackForwardList:(BOOL)flag { (void)flag; }

- (int)_backListCount
{
    if (!IMPL || !IMPL->webView)
        return 0;
    GList *list = webkit_back_forward_list_get_back_list(webkit_web_view_get_back_forward_list(IMPL->webView));
    int count = (int)g_list_length(list);
    g_list_free(list);
    return count;
}

- (NSArray *)_historyItemsFrom:(int)first step:(int)step limit:(int)limit
{
    NSMutableArray *items = [NSMutableArray array];
    WebKitBackForwardList *list;
    int i;

    if (!IMPL || !IMPL->webView)
        return items;
    list = webkit_web_view_get_back_forward_list(IMPL->webView);
    for (i = 0; i < limit; i++) {
        WebKitBackForwardListItem *item =
            webkit_back_forward_list_get_nth_item(list, first + i * step);
        if (!item)
            break;
        [items addObject:[[[WebHistoryItem alloc] _initWithItem:item] autorelease]];
    }
    return items;
}

- (void)_goToHistoryItem:(WebHistoryItem *)item
{
    if (IMPL && IMPL->webView && item)
        webkit_web_view_go_to_back_forward_list_item(IMPL->webView,
            WEBKIT_BACK_FORWARD_LIST_ITEM([item _item]));
}

- (int)_forwardListCount
{
    if (!IMPL || !IMPL->webView)
        return 0;
    GList *list = webkit_back_forward_list_get_forward_list(webkit_web_view_get_back_forward_list(IMPL->webView));
    int count = (int)g_list_length(list);
    g_list_free(list);
    return count;
}

- (void)setGroupName:(NSString *)groupName
{
    if (!IMPL)
        return;
    [IMPL->groupName release];
    IMPL->groupName = [groupName copy];
}

- (NSString *)groupName { return IMPL ? IMPL->groupName : nil; }

/* ---- New windows ---- */

- (WebKitWebView *)_createWebViewRelatedTo:(WebKitWebView *)related URI:(const char *)uri
{
    id d = IMPL ? IMPL->uiDelegate : nil;
    if (![d respondsToSelector:@selector(webView:createWebViewWithRequest:)])
        return NULL;

    NSURLRequest *request = nil;
    if (uri && *uri) {
        NSURL *url = [NSURL URLWithString:[NSString stringWithUTF8String:uri]];
        if (url)
            request = [NSURLRequest requestWithURL:url];
    }

    creatingRelatedTo = related;
    WebView *created = [d webView:self createWebViewWithRequest:request];
    creatingRelatedTo = NULL;
    if (!created || !created->_impl)
        return NULL;

    GSWebViewImpl *c = (GSWebViewImpl *)created->_impl;
    if (!c->relatedPending) {
        /* The application handed back a view it already had, or made the
         * view some other way: it isn't related, so WebKit can't use it.
         * Load the request there instead; the page opens without an opener. */
        if (request)
            [[created mainFrame] loadRequest:request];
        if ([d respondsToSelector:@selector(webViewShow:)])
            [d webViewShow:created];
        return NULL;
    }

    /* WebKit loads the request into the new view and asks for it to be
     * shown (ready-to-show) once the page's window features are known. The
     * new view stays owned by its WebView, which keeps the reference. */
    c->relatedPending = NO;
    return c->webView;
}

- (void)_readyToShow
{
    id d = IMPL->uiDelegate;
    if ([d respondsToSelector:@selector(webViewShow:)])
        [d webViewShow:self];
}

- (void)_close
{
    id d = IMPL->uiDelegate;
    if ([d respondsToSelector:@selector(webViewClose:)])
        [d webViewClose:self];
}

/* ---- Delegates ---- */

- (void)setFrameLoadDelegate:(id)delegate { IMPL->frameLoadDelegate = delegate; }
- (id)frameLoadDelegate                   { return IMPL->frameLoadDelegate; }
- (void)setUIDelegate:(id)delegate        { IMPL->uiDelegate = delegate; }
- (id)uiDelegate                          { return IMPL->uiDelegate; }
- (void)setPolicyDelegate:(id)delegate    { IMPL->policyDelegate = delegate; }
- (id)policyDelegate                      { return IMPL->policyDelegate; }
- (void)setDownloadDelegate:(id)delegate  { IMPL->downloadDelegate = delegate; }
- (id)downloadDelegate                    { return IMPL->downloadDelegate; }

/* ---- downloads, from the callbacks above ---- */

- (void)_downloadStarted:(WebDownload *)download
{
    [IMPL->downloads addObject:download];
    id d = IMPL->downloadDelegate;
    if ([d respondsToSelector:@selector(webView:downloadDidBegin:)])
        [d webView:self downloadDidBegin:download];
}

- (NSString *)_destinationForDownload:(WebDownload *)download suggestedFilename:(NSString *)name
{
    id d = IMPL->downloadDelegate;
    if ([d respondsToSelector:@selector(webView:destinationForDownload:suggestedFilename:)])
        return [d webView:self destinationForDownload:download suggestedFilename:name];
    return nil;
}

- (void)_downloadProgressed:(WebDownload *)download
{
    id d = IMPL->downloadDelegate;
    if ([d respondsToSelector:@selector(webView:downloadDidChangeProgress:)])
        [d webView:self downloadDidChangeProgress:download];
}

- (void)_downloadFinished:(WebDownload *)download
{
    [[download retain] autorelease];
    [IMPL->downloads removeObjectIdenticalTo:download];
    id d = IMPL->downloadDelegate;
    if ([d respondsToSelector:@selector(webView:downloadDidFinish:)])
        [d webView:self downloadDidFinish:download];
}

- (void)_download:(WebDownload *)download failedWithError:(NSError *)error
{
    [[download retain] autorelease];
    [IMPL->downloads removeObjectIdenticalTo:download];
    id d = IMPL->downloadDelegate;
    if ([d respondsToSelector:@selector(webView:download:didFailWithError:)])
        [d webView:self download:download didFailWithError:error];
}

@end
