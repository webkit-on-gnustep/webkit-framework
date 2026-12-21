/*
 * Copyright (c) 2026 Simon Peter
 *
 * SPDX-License-Identifier: BSD-2-Clause OR GPL-3.0-or-later
 */

#import <AppKit/AppKit.h>
#import <GNUstepGUI/GSDisplayServer.h>
#import "GSWebDMABuf.h"

#include <wpe/headless/wpe-headless.h>
#include <cairo/cairo-xlib.h>
#include <cairo/cairo-xlib-xrender.h>
#include <X11/Xlib-xcb.h>
#include <X11/extensions/Xrender.h>
#include <xcb/dri3.h>
#include <unistd.h>

#define FOURCC(a, b, c, d) ((guint32)(a) | ((guint32)(b) << 8) | ((guint32)(c) << 16) | ((guint32)(d) << 24))
static const guint32 kFormatXRGB8888 = FOURCC('X', 'R', '2', '4');
static const guint32 kFormatARGB8888 = FOURCC('A', 'R', '2', '4');
static const guint64 kModifierLinear = 0;

@interface GSDisplayServer (GSWebX11)
- (Display *)xDisplay;
@end

static BOOL sChecked;
static Display *sDisplay;     /* GNUstep's, once known to take dma-bufs */
static WPEDRMDevice *(*headlessDRMDevice)(WPEDisplay *);

static BOOL dmabufShowable(void)
{
    if (sChecked) {
        return sDisplay != NULL;
    }
    sChecked = YES;

    GSDisplayServer *server = GSCurrentServer();
    if (![server respondsToSelector:@selector(xDisplay)]) {
        NSLog(@"WebView: the GNUstep backend is not on X; frames come in shared memory");
        return NO;
    }
    Display *dpy = [server xDisplay];
    xcb_connection_t *c = XGetXCBConnection(dpy);
    const xcb_query_extension_reply_t *ext = xcb_get_extension_data(c, &xcb_dri3_id);
    if (!ext || !ext->present) {
        NSLog(@"WebView: the X server has no DRI3; frames come in shared memory");
        return NO;
    }
    xcb_dri3_query_version_reply_t *version =
        xcb_dri3_query_version_reply(c, xcb_dri3_query_version(c, 1, 0), NULL);
    if (!version) {
        NSLog(@"WebView: the X server's DRI3 does not answer; frames come in shared memory");
        return NO;
    }
    free(version);
    sDisplay = dpy;
    return YES;
}

/* WebKit shares frames on the GPU only with a display that has a DRM
 * device: without one it sends shared memory, which is what a process that
 * cannot show dma-bufs needs. */
static WPEDRMDevice *drmDeviceIfShowable(WPEDisplay *display)
{
    return dmabufShowable() ? headlessDRMDevice(display) : NULL;
}

/* Only what the X server takes. An X server that reports no layouts for
 * dma-bufs (glamor on most GPUs) imports them without one, which drivers
 * read as linear; the layouts the GPU would choose itself (tiled) then show
 * as garbage. */
static WPEBufferFormats *formatsXTakes(WPEDisplay *display)
{
    WPEDRMDevice *device = wpe_display_get_drm_device(display);
    if (!device) {
        return NULL;
    }
    WPEBufferFormatsBuilder *builder = wpe_buffer_formats_builder_new(device);
    wpe_buffer_formats_builder_append_group(builder, NULL, WPE_BUFFER_FORMAT_USAGE_RENDERING);
    wpe_buffer_formats_builder_append_format(builder, kFormatXRGB8888, kModifierLinear);
    wpe_buffer_formats_builder_append_format(builder, kFormatARGB8888, kModifierLinear);
    return wpe_buffer_formats_builder_end(builder);
}

void GSWebDMABufConfigureDisplay(WPEDisplay *display)
{
    WPEDisplayClass *displayClass = WPE_DISPLAY_GET_CLASS(display);
    if (!WPE_IS_DISPLAY_HEADLESS(display) || displayClass->get_drm_device == drmDeviceIfShowable) {
        return;
    }
    headlessDRMDevice = displayClass->get_drm_device;
    displayClass->get_drm_device = drmDeviceIfShowable;
    displayClass->get_preferred_buffer_formats = formatsXTakes;
}

typedef struct {
    Pixmap pixmap;
    cairo_surface_t *surface;
} GSWebDMABufImport;

static GQuark importQuark(void)
{
    static GQuark quark;
    if (!quark) {
        quark = g_quark_from_static_string("gs-webview-dmabuf-import");
    }
    return quark;
}

static void freeImport(gpointer data)
{
    GSWebDMABufImport *import = data;
    cairo_surface_destroy(import->surface);
    XFreePixmap(sDisplay, import->pixmap);
    g_free(import);
}

cairo_surface_t *GSWebDMABufSurface(WPEBufferDMABuf *buffer)
{
    GSWebDMABufImport *import = g_object_get_qdata(G_OBJECT(buffer), importQuark());
    if (import) {
        /* WebKit drew into it again: cairo must not keep what it read. */
        cairo_surface_mark_dirty(import->surface);
        return import->surface;
    }
    if (!sDisplay) {
        NSLog(@"WebView: a dma-buf frame came, but this process cannot show one");
        return NULL;
    }

    guint32 format = wpe_buffer_dma_buf_get_format(buffer);
    int depth;
    XRenderPictFormat *pictFormat;
    if (format == kFormatXRGB8888) {
        depth = 24;
        pictFormat = XRenderFindStandardFormat(sDisplay, PictStandardRGB24);
    } else if (format == kFormatARGB8888) {
        depth = 32;
        pictFormat = XRenderFindStandardFormat(sDisplay, PictStandardARGB32);
    } else {
        NSLog(@"WebView: dma-buf frame in format %.4s, which was not offered", (const char *)&format);
        return NULL;
    }
    if (wpe_buffer_dma_buf_get_n_planes(buffer) != 1 || wpe_buffer_dma_buf_get_modifier(buffer) != kModifierLinear) {
        NSLog(@"WebView: dma-buf frame in a layout that was not offered");
        return NULL;
    }

    int w = wpe_buffer_get_width(WPE_BUFFER(buffer)), h = wpe_buffer_get_height(WPE_BUFFER(buffer));
    guint32 stride = wpe_buffer_dma_buf_get_stride(buffer, 0);
    xcb_connection_t *c = XGetXCBConnection(sDisplay);
    /* The X server takes the descriptor over and closes it. */
    int fd = dup(wpe_buffer_dma_buf_get_fd(buffer, 0));
    if (fd < 0) {
        NSLog(@"WebView: cannot pass a dma-buf frame to the X server: %s", strerror(errno));
        return NULL;
    }
    xcb_pixmap_t pixmap = xcb_generate_id(c);
    /* Checked: a buffer the server refuses would otherwise show as nothing
     * at all. It costs a round trip per buffer, and WebKit keeps reusing
     * the few it has. */
    xcb_generic_error_t *error = xcb_request_check(c,
        xcb_dri3_pixmap_from_buffer_checked(c, pixmap, DefaultRootWindow(sDisplay),
                                            stride * h, w, h, stride, depth, 32, fd));
    if (error) {
        NSLog(@"WebView: the X server refused a dma-buf frame (X error %d)", error->error_code);
        free(error);
        return NULL;
    }

    import = g_new0(GSWebDMABufImport, 1);
    import->pixmap = pixmap;
    import->surface = cairo_xlib_surface_create_with_xrender_format(sDisplay, pixmap,
        DefaultScreenOfDisplay(sDisplay), pictFormat, w, h);
    g_object_set_qdata_full(G_OBJECT(buffer), importQuark(), import, freeImport);
    return import->surface;
}
