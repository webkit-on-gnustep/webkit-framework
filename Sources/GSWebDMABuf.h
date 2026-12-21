/*
 * Copyright (c) 2026 Simon Peter
 *
 * SPDX-License-Identifier: BSD-2-Clause OR GPL-3.0-or-later
 */

/* Internal to the framework: not installed.
 *
 * Frames from WebKit's GPU as dma-bufs, shown through the X server.
 *
 * Shared memory frames are copied on the CPU: from WebKit into the view,
 * from the view into the X server, and from there into the GPU. A dma-buf
 * is imported into the X server as a pixmap (DRI3) instead, and the view
 * composites it into the window there, on the GPU, without touching a pixel.
 *
 * Whether frames come as dma-bufs is decided once, by what this process can
 * show: the GNUstep backend must be on X, the X server must take dma-bufs
 * with a layout (DRI3 1.2), and WebKit must have a GPU. Otherwise WebKit is
 * told there is no GPU to share, and it sends shared memory as before.
 */
#include <cairo/cairo.h>
#include <wpe/wpe-platform.h>

/* Makes display, and every headless display, offer what this process can
 * show. To be called before the first web page is made. */
void GSWebDMABufConfigureDisplay(WPEDisplay *display);

/* A cairo surface showing buffer, kept as long as the buffer, or NULL with
 * a message logged when the X server does not take it. */
cairo_surface_t *GSWebDMABufSurface(WPEBufferDMABuf *buffer);
