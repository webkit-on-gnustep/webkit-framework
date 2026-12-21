/*
 * Copyright (C) 2026 Joseph Maloney
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* WebView — a real WebKit web view for GNUstep.
 * Backed by WPE WebKit; frames arrive as shared-memory buffers and are
 * blitted into this NSView. */
#import <AppKit/AppKit.h>

@class WebView;
@class WebFrame;
@class WebPreferences;
@class WebBackForwardList;
@class WebDownload;
@class WebCertificate;
@class WebUserContentController;

extern NSString * const WebViewProgressStartedNotification;
extern NSString * const WebViewProgressFinishedNotification;

/* Load errors. didFailLoadWithError: gets WebKitErrorDomain errors with
 * these codes (as in Apple's WebKit), NSURLErrorDomain's NSURLErrorCancelled
 * for a load that was stopped, and -1 for any other failure. A load
 * interrupted by a policy change became something else, usually a download:
 * nothing failed, so applications show no error for it. */
extern NSString * const WebKitErrorDomain;
enum {
    WebKitErrorFrameLoadInterruptedByPolicyChange = 102
};

@protocol WebFrameLoadDelegate <NSObject>
@optional
- (void)webView:(WebView *)sender didStartProvisionalLoadForFrame:(id)frame;
- (void)webView:(WebView *)sender didCommitLoadForFrame:(id)frame;
- (void)webView:(WebView *)sender didFinishLoadForFrame:(id)frame;
- (void)webView:(WebView *)sender didFailLoadWithError:(NSError *)error forFrame:(id)frame;
- (void)webView:(WebView *)sender didReceiveTitle:(NSString *)title forFrame:(id)frame;
/* The site's icon for the page (its favicon), as soon as WebKit has it:
 * for a site visited before often before the page has loaded. */
- (void)webView:(WebView *)sender didReceiveIcon:(NSImage *)image forFrame:(id)frame;
- (void)webView:(WebView *)sender didChangeProgress:(double)progress;
/* The page changed its address without loading a new one: a fragment link,
 * or history.pushState/replaceState, as single-page sites such as GitHub
 * navigate. mainFrameURL is the new address. */
- (void)webView:(WebView *)sender didChangeLocationWithinPageForFrame:(id)frame;
/* The site's certificate was not good enough (WebCertificateError... bits
 * in errors), so the page at url was not loaded. WebView's
 * -allowCertificate:forHost: lets a load go ahead regardless. Without this
 * method the load fails as any other does (didFailLoadWithError:). */
- (void)webView:(WebView *)sender didFailLoadWithCertificate:(WebCertificate *)certificate
         errors:(NSUInteger)errors forURL:(NSString *)url;
@end

/* The answer to a page's file input: the files the user chose, or none.
 * Answer once; an answer never given counts as cancel. */
@protocol WebOpenPanelResultListener <NSObject>
- (void)chooseFilename:(NSString *)fileName;
- (void)chooseFilenames:(NSArray *)fileNames;
- (void)cancel;
@end

/* What a page asks to use. A page asking for the camera and the microphone
 * at once asks for both in one request. WebKit has no Web MIDI: WebView
 * never asks for the MIDI ones itself. They are here for an application
 * that gives pages Web MIDI (through its userContentController), so that
 * it asks its users through the same delegate method as WebView does.
 * MIDISysEx is the right to send and receive system exclusive messages,
 * which can change the settings and firmware of a device, as well as
 * MIDI; it is asked together with MIDI. */
enum {
    WebPermissionCamera        = 1 << 0,
    WebPermissionMicrophone    = 1 << 1,
    WebPermissionNotifications = 1 << 2,
    WebPermissionMIDI          = 1 << 3,
    WebPermissionMIDISysEx     = 1 << 4
};
typedef NSUInteger WebPermissions;

/* The answer to a permission request; one of these, once, now or later.
 * A request never answered is denied when the listener goes. */
@protocol WebPermissionDecisionListener <NSObject>
- (void)allow;
- (void)deny;
@end

/* Whether a page uses the camera or the microphone at the moment. */
typedef enum {
    WebMediaCaptureNone,
    WebMediaCaptureActive,
    WebMediaCaptureMuted   /* the page has it, and paused it */
} WebMediaCaptureState;

/* Why the process that ran a view's page has gone. */
typedef enum {
    WebProcessCrashed,
    WebProcessExceededMemoryLimit,
    WebProcessTerminatedByApplication   /* -terminateWebProcess */
} WebProcessTerminationReason;

/* Sent when the page asks for a new window (window.open, target=_blank).
 * The application creates the view and the window that shows it. */
@protocol WebUIDelegate <NSObject>
@optional
- (WebView *)webView:(WebView *)sender createWebViewWithRequest:(NSURLRequest *)request;
- (void)webViewShow:(WebView *)sender;
/* The page in this view called window.close(). Close the window or tab that
 * shows it, as Apple's WebKit leaves to the application. */
- (void)webViewClose:(WebView *)sender;
/* A page asks for the camera and/or the microphone (getUserMedia), or to
 * show notifications. origin is the page's, not that of a frame in it.
 * Answer through listener, now or later (from a sheet, say); without this
 * method the answer is no. Sent from the run loop. Sharing the screen
 * (getDisplayMedia) isn't asked here: the window server asks the user
 * itself, before anything is captured. Location isn't asked either: there
 * is no location provider, so pages are told no. */
- (void)webView:(WebView *)sender decidePermissions:(WebPermissions)permissions
      forOrigin:(NSString *)origin decisionListener:(id<WebPermissionDecisionListener>)listener;
/* With cross-site tracking prevented, a frame from another site (a sign-in
 * box, a comment section) asks to use its cookies and storage while the
 * user is on site (document.requestStorageAccess). domain and site are
 * registrable domains. Answer through listener; without this method the
 * answer is no. WebKit remembers what was allowed. Sent from the run loop. */
- (void)webView:(WebView *)sender decideStorageAccessForDomain:(NSString *)domain
         onSite:(NSString *)site decisionListener:(id<WebPermissionDecisionListener>)listener;
/* alert(), confirm() and prompt(), and the question a page may ask before it
 * is left (onbeforeunload). The page's script waits for the answer. These
 * are sent from the run loop, never from inside WebKit, so they may run a
 * modal panel. Without them the page gets WebKit's own answer. */
- (void)webView:(WebView *)sender runJavaScriptAlertPanelWithMessage:(NSString *)message
    initiatedByFrame:(WebFrame *)frame;
- (BOOL)webView:(WebView *)sender runJavaScriptConfirmPanelWithMessage:(NSString *)message
    initiatedByFrame:(WebFrame *)frame;
/* nil when the user cancelled. */
- (NSString *)webView:(WebView *)sender runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt
          defaultText:(NSString *)defaultText initiatedByFrame:(WebFrame *)frame;
/* YES lets the page be left. */
- (BOOL)webView:(WebView *)sender runBeforeUnloadConfirmPanelWithMessage:(NSString *)message
    initiatedByFrame:(WebFrame *)frame;
/* A site, or a proxy, asks for a user name and password (HTTP
 * authentication). Return the credential to log in with, or nil to cancel.
 * previousFailureCount is not 0 when the last answer was refused. Sent from
 * the run loop, like the dialogs above. Without this method nothing is sent
 * and the site's refusal is shown. */
- (NSURLCredential *)webView:(WebView *)sender
    credentialForAuthenticationChallengeOnHost:(NSString *)host
                                          port:(NSInteger)port
                                         realm:(NSString *)realm
                                       isProxy:(BOOL)isProxy
                          previousFailureCount:(NSUInteger)previousFailureCount;
/* A file input was clicked. Answer through resultListener, now or later
 * (from a sheet, say). Without this method no file can be chosen. */
- (void)webView:(WebView *)sender
    runOpenPanelForFileButtonWithResultListener:(id<WebOpenPanelResultListener>)resultListener
                             allowMultipleFiles:(BOOL)allowMultipleFiles;
/* The process that ran the page has gone, so nothing on the page works any
 * more and the view shows only what was last drawn. Loading a page, or
 * -reload:, starts a new process. Sent from the run loop, so the
 * application may load or show something right away. */
- (void)webView:(WebView *)sender webProcessDidTerminate:(WebProcessTerminationReason)reason;
/* The page's process stopped answering (a script that never ends keeps it
 * busy), or answers again. -terminateWebProcess ends one that does not. */
- (void)webView:(WebView *)sender webProcessDidBecomeResponsive:(BOOL)responsive;
/* The page started or stopped using the camera or the microphone; see
 * -cameraCaptureState and -microphoneCaptureState. Sent from the run loop. */
- (void)webViewMediaCaptureStateDidChange:(WebView *)sender;
/* The page started or stopped playing sound, or was muted or unmuted; see
 * -isPlayingAudio and -isMuted. Sent from the run loop. */
- (void)webViewAudioStateDidChange:(WebView *)sender;
/* The page went full screen (element.requestFullscreen(), a video's full
 * screen button): what it asked for now fills the view. Show the view
 * alone on the whole screen. Sent from the run loop. */
- (void)webViewEnterFullScreen:(WebView *)sender;
/* The page left full screen, on its own or after -exitFullScreen; give
 * the view its place back. Sent from the run loop. */
- (void)webViewExitFullScreen:(WebView *)sender;
@end

/* Downloads: a link or page that leads to a file WebKit does not display
 * itself (an attachment, a disk image, an archive) is downloaded instead.
 * Without a delegate it goes into the user's Downloads folder, under the name
 * the server suggests, numbered if that name is taken. */
/* How a page is about to be left for another, for the policy delegate. */
typedef enum {
    WebNavigationTypeLinkClicked,
    WebNavigationTypeFormSubmitted,
    WebNavigationTypeBackForward,
    WebNavigationTypeReload,
    WebNavigationTypeFormResubmitted,
    WebNavigationTypeOther
} WebNavigationType;

/* Keys of the action information the policy delegate gets. */
extern NSString *const WebActionNavigationTypeKey;   /* NSNumber, WebNavigationType */
extern NSString *const WebActionModifierFlagsKey;    /* NSNumber, NSEvent modifier flags */
extern NSString *const WebActionButtonNumberKey;     /* NSNumber, 0 for none or the left */
extern NSString *const WebActionOriginalURLKey;      /* NSURL */
/* NSNumber, YES when the user caused it (a click, a key) rather than a
 * script or a redirect on its own. Not in Apple's WebKit. */
extern NSString *const WebActionIsUserGestureKey;
/* NSNumber, YES for a server's redirect. Not in Apple's WebKit. */
extern NSString *const WebActionIsRedirectKey;

/* The answer to a policy question; one of these, once, now or later. */
@protocol WebPolicyDecisionListener <NSObject>
- (void)use;
- (void)ignore;
- (void)download;
@end

/* Asked before the main frame goes to another page. Without it, or
 * without this method, every navigation goes ahead. Sent from the run
 * loop, so the delegate may load another page in the view in place of the
 * one asked about. */
@protocol WebPolicyDelegate <NSObject>
@optional
- (void)webView:(WebView *)webView decidePolicyForNavigationAction:(NSDictionary *)actionInformation
        request:(NSURLRequest *)request frame:(WebFrame *)frame
        decisionListener:(id<WebPolicyDecisionListener>)listener;
@end

@protocol WebDownloadDelegate <NSObject>
@optional
/* Where to save it; nil for the Downloads folder. */
- (NSString *)webView:(WebView *)sender destinationForDownload:(WebDownload *)download
    suggestedFilename:(NSString *)filename;
- (void)webView:(WebView *)sender downloadDidBegin:(WebDownload *)download;
- (void)webView:(WebView *)sender downloadDidChangeProgress:(WebDownload *)download;
- (void)webView:(WebView *)sender downloadDidFinish:(WebDownload *)download;
- (void)webView:(WebView *)sender download:(WebDownload *)download didFailWithError:(NSError *)error;
@end

@interface WebView : NSView
{
    void *_impl;   /* opaque: GSWebViewImpl* */
}

/* Prevent cross-site tracking for every view of the application: cookies
 * and storage of third parties are not shared across sites, and those of
 * sites classified as trackers expire. Off by default, as in WebKit. */
+ (void)setPreventsCrossSiteTracking:(BOOL)flag;
+ (BOOL)preventsCrossSiteTracking;

/* Refuse cookies from sites other than the page's own, for every view of
 * the application. A site that asks with the Storage Access API may still
 * get its own. Off by default, as in WebKit. */
+ (void)setBlocksThirdPartyCookies:(BOOL)flag;
+ (BOOL)blocksThirdPartyCookies;

/* HTTP headers added to every request of every page, such as DNT: 1. They
 * apply from the next request on, also in pages already open. */
+ (void)setAdditionalRequestHeaders:(NSDictionary *)headers;
+ (NSDictionary *)additionalRequestHeaders;

/* A view whose pages leave nothing behind: cookies, storage and cache live
 * in memory only, shared by all private views of the application and gone
 * when the last of them goes. A view a private page opens (window.open) is
 * private too. */
- (id)initWithFrame:(NSRect)frame usesPrivateBrowsing:(BOOL)usesPrivateBrowsing;
- (BOOL)usesPrivateBrowsing;

/* The main frame. WPE exposes no per-frame objects, so this is the only frame;
 * it is what frame-load delegates are passed. */
- (WebFrame *)mainFrame;

/* Navigation */
- (void)setMainFrameURL:(NSString *)urlString;
- (NSString *)mainFrameURL;
/* The page's icon, nil until the site has given one. */
- (NSImage *)mainFrameIcon;
- (NSString *)mainFrameTitle;
- (void)loadHTMLString:(NSString *)html baseURL:(NSString *)baseURL;
- (void)reload:(id)sender;
- (void)stopLoading:(id)sender;
- (void)goBack:(id)sender;
- (void)goForward:(id)sender;
- (BOOL)canGoBack;
- (BOOL)canGoForward;
- (double)estimatedProgress;
- (BOOL)isLoading;

/* How the page was loaded: the certificate the site presented (nil when the
 * page did not come over TLS), what is wrong with it (WebCertificateError...
 * bits; 0 when nothing is), and whether the page loaded anything without
 * encryption, which an attacker could have read or changed. */
- (WebCertificate *)serverCertificate;
- (NSUInteger)certificateErrors;
- (BOOL)hasInsecureContent;
/* Loads from host go ahead with this certificate, whatever is wrong with it,
 * until the application quits: the user decided to trust it. */
- (void)allowCertificate:(WebCertificate *)certificate forHost:(NSString *)host;

/* Whether the process running the page answers. */
- (BOOL)isWebProcessResponsive;
/* Ends the process running the page, for one that no longer answers; the
 * UI delegate hears webView:webProcessDidTerminate: as after a crash. */
- (void)terminateWebProcess;

- (WebMediaCaptureState)cameraCaptureState;
- (WebMediaCaptureState)microphoneCaptureState;
/* Takes the camera and the microphone away from the page; it has to ask
 * for them again. */
- (void)stopMediaCapture;

/* Whether the page plays sound now (muted or not), and whether its sound
 * is muted. */
- (BOOL)isPlayingAudio;
- (BOOL)isMuted;
- (void)setMuted:(BOOL)muted;

/* Whether the page is in full screen (see -webViewEnterFullScreen:), and
 * taking it out, as Escape does on the page. */
- (BOOL)isInFullScreen;
- (void)exitFullScreen;

/* Classic WebKit spellings of the above, for applications written against
 * Apple's API. */
- (BOOL)goBack;
- (BOOL)goForward;
- (void)takeStringURLFrom:(id)sender;   /* target of a URL text field */

/* The main page's source as the server sent it, handed to handler on the
 * main thread; nil when there is none (an empty view, a page that failed).
 * The page's document.characterSet tells its encoding. */
- (void)fetchMainResourceData:(void (^)(NSData *data))handler;

/* JavaScript */
- (void)evaluateJavaScript:(NSString *)script
         completionHandler:(void (^)(NSString *result, NSError *error))handler;
/* Scripts the view runs in every page, and the handlers they send messages
 * to (WebUserContent.h). */
- (WebUserContentController *)userContentController;

/* Current rendered frame, or nil if nothing has been painted yet.
 * Useful for snapshots and for tests. */
- (NSBitmapImageRep *)currentFrameImageRep;

/* Editing. The page and the AppKit pasteboard are kept in step: copy and cut
 * put the selection on the general pasteboard, and paste inserts what is on
 * it into the page. Menu items sending these to the first responder work
 * without the application doing anything. */
- (void)copy:(id)sender;
- (void)cut:(id)sender;
- (void)paste:(id)sender;
- (void)selectAll:(id)sender;
- (void)delete:(id)sender;
- (NSString *)selectedText;   /* empty when nothing is selected */

/* The page's zoom: 1.0 is its own size. It lays the page out again in
 * fewer (or more) CSS pixels, as browsers zoom; it stays with the view
 * from page to page until set again. */
- (void)setPageZoom:(double)zoom;
- (double)pageZoom;

/* Text zoom */
- (void)makeTextLarger:(id)sender;
- (void)makeTextSmaller:(id)sender;
- (void)makeTextStandardSize:(id)sender;

/* Settings, shared by identifier. */
- (WebPreferences *)preferences;
- (void)setPreferences:(WebPreferences *)preferences;
- (void)setPreferencesIdentifier:(NSString *)identifier;
- (NSString *)preferencesIdentifier;

/* History */
- (WebBackForwardList *)backForwardList;
- (void)setMaintainsBackForwardList:(BOOL)flag;

/* Accepted for source compatibility; WPE has no view groups. */
- (void)setGroupName:(NSString *)groupName;
- (NSString *)groupName;

/* Delegates */
- (void)setFrameLoadDelegate:(id)delegate;   /* WebFrameLoadDelegate */
- (id)frameLoadDelegate;
- (void)setUIDelegate:(id)delegate;          /* WebUIDelegate */
- (id)uiDelegate;
- (void)setDownloadDelegate:(id)delegate;    /* WebDownloadDelegate */
- (void)setPolicyDelegate:(id)delegate;      /* WebPolicyDelegate */
- (id)policyDelegate;
- (id)downloadDelegate;

@end
