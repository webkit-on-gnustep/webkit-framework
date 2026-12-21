/*
 * Copyright (c) 2026 Simon Peter
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* Internal to the framework: not installed. */
#import "WebUserContent.h"

#include <wpe/webkit.h>

@interface WebUserContentController (Internal)
- (id)_initWithManager:(WebKitUserContentManager *)manager webView:(WebView *)webView;
/* The view is going: no more messages, and the handlers are let go, since
 * they may hold what holds the view. */
- (void)_webViewWillGo;
@end
