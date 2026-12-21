/*
 * Copyright (c) 2026 Simon Peter
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

#import <Foundation/Foundation.h>

#include <wpe/webkit.h>

/* Shows a page's notification on the desktop, through the notification
 * server on the session bus (org.freedesktop.Notifications), as WebKitGTK
 * does; WPE leaves showing it to the embedder. site names the page that
 * sent it, since a page may claim anything in its title. Clicking it is
 * passed to the page, and the page closing it removes it from the desktop. */
void GSWebShowNotification(WebKitNotification *notification, NSString *site);
