# webkit-framework

`WebKit.framework` for GNUstep: a `WebView : NSView` backed by the WPE WebKit
engine, with the classic WebKit API (`WebView`, `WebFrame`, `WebPreferences`,
`WebBackForwardList`, `WebDataSource`, `WebDownload`), so GNUstep
applications written against Apple's API build unchanged. It's plain
Objective-C over WPE's public C API: WebKit renders headless, and each frame
it draws is shown in the view; AppKit events go back to it.

Source, a gnustep-make GNUmakefile and CI. No binaries: build it against the
engine SDK you installed.

## Building

Needs:

- GNUstep built with **clang and libobjc2** (WebView's API takes blocks):
  FreeBSD's and NextBSD's GNUstep, or Gershwin's. Debian's GNUstep packages
  use GCC and can't build it.
- An engine SDK from [webkit-engine](https://github.com/webkit-on-gnustep/webkit-engine)
  installed into a GNUstep domain (`gmake install` there), and what it leaves
  to the OS for building against it: pkg-config and the headers of
  xkbcommon, cairo, libX11, libxcb and libXrender (the last four draw a
  frame into a window; see `GSWebDMABuf.m`).

With `GNUstep.sh` sourced:

```sh
gmake
gmake install                          # LOCAL; or GNUSTEP_INSTALLATION_DOMAIN=...
```

The engine is found by its pkg-config files in the domains' `Libraries/pkgconfig`
(or `PKG_CONFIG_PATH`). They bring the engine's own GLib and libsoup, and
the framework records RUNPATHs to the engine's folder and its private
runtime, so it uses that engine even with another libWPEWebKit elsewhere on
the library path.

Applications link `-lWebKit` and import `<WebKit/WebKit.h>`, as on macOS.
[Browser](https://github.com/nextbsd/apps-browser) is the reference
application.

## Layout

| File | Purpose |
|---|---|
| `Sources/WebView.{h,m}` | The `NSView`. Owns a `WebKitWebView` on a headless `WPEDisplay`, turns each rendered frame into an `NSBitmapImageRep`, and turns `NSEvent`s into `WPEEvent`s. |
| `Sources/GSWebRunLoop.{h,m}` | Runs GLib's default main context from `NSRunLoop`. |
| `Sources/GSWebDMABuf.{h,m}` | Frames WebKit draws on the GPU (dma-bufs) go into the X server through DRI3 without a copy. WebKit sends them only when the engine was built with GBM; otherwise frames come in shared memory, which is drawn from WebKit's buffer as it is. |
| `Sources/GSWebProcessExtension.c` | Loaded into every web process: adds the headers an application asks for (`+additionalRequestHeaders`) to each request. Installed in `WebProcessExtensions`, next to libWebKit. |
| `Sources/WebUserContent.{h,m}` | User scripts, script message handlers and content rule lists (ad and tracker blocking). |
| `Sources/WebDataStore.{h,m}`, `WebCertificate.{h,m}` | Cookies and website data; a page's certificate. |
| `Sources/GSWebNotification.{h,m}` | Page notifications. |
| `Sources/WebFrame.{h,m}` | The main frame (WPE has no per-frame objects for applications). |
| `Sources/WebPreferences.{h,m}` | Settings, shared by identifier. |
| `Sources/WebBackForwardList.{h,m}`, `WebDataSource`, `WebDownload` | As in Apple's API. |
| `Sources/WebKit.h` | The umbrella header. |

Design notes:

- **Threading.** WebKit's UI side isn't thread-safe and its run loop owns
  GLib's default `GMainContext`, so every WebKit call is made on the AppKit
  main thread, and the GLib loop runs from `NSRunLoop`.
- **Pixels.** Frames arrive as premultiplied ARGB8888 (B, G, R, A in memory);
  `NSBitmapImageRep` wants R, G, B, A, so red and blue are swapped, row by
  row (the stride can be wider than the frame).
- **Coordinates.** The view is flipped so event coordinates match the web's;
  `-drawRect:` undoes the flip for the bitmap only.
- Don't call `wpe_view_buffer_rendered()` from a `buffer-rendered` handler:
  it emits that signal.
