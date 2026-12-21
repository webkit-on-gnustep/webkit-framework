/*
 * Copyright (C) 2026 Joseph Maloney
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* Internal to the framework: not installed. */
#import "WebBackForwardList.h"
#import "WebView.h"

@interface WebBackForwardList (Internal)
- (id)_initWithWebView:(WebView *)webView;
@end

@interface WebHistoryItem (Internal)
- (id)_initWithItem:(void *)item;   /* WebKitBackForwardListItem */
- (void *)_item;
@end

@interface WebView (GSBackForwardInternal)
- (int)_backListCount;
- (int)_forwardListCount;
/* The items at offsets from the current one: -1 back, 1 forward, 0 the
 * current; up to limit of them, stepping by step (-1 or 1). */
- (NSArray *)_historyItemsFrom:(int)first step:(int)step limit:(int)limit;
- (void)_goToHistoryItem:(WebHistoryItem *)item;
@end
