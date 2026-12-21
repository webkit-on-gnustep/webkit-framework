/*
 * Copyright (C) 2026 Joseph Maloney
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* WebBackForwardList - the back/forward history of a WebView.
 *
 * A thin view onto WebKit's own list: applications use it to enable and
 * disable their Back and Forward buttons, and to show the pages behind
 * them (a menu under Back, say) and go straight to one.
 */
#import <Foundation/Foundation.h>

@class WebView;

/* One page in the list. */
@interface WebHistoryItem : NSObject
{
    void *_item;   /* WebKitBackForwardListItem, a reference */
}
- (NSString *)URLString;
- (NSString *)originalURLString;
/* nil when the page had none. */
- (NSString *)title;
@end

@interface WebBackForwardList : NSObject
{
    WebView *_webView;   /* unretained: the view owns its list */
}

- (int)backListCount;
- (int)forwardListCount;

- (void)goBack;
- (void)goForward;

/* Up to limit pages behind the current one, the nearest first. Apple's
 * WebKit orders them oldest first; nearest first is the order a Back
 * menu shows. */
- (NSArray *)backListWithLimit:(int)limit;
/* Up to limit pages ahead of the current one, the nearest first. */
- (NSArray *)forwardListWithLimit:(int)limit;
- (WebHistoryItem *)currentItem;
/* Loads item, which must be in this list. */
- (void)goToItem:(WebHistoryItem *)item;

@end
