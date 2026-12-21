/*
 * Copyright (C) 2026 Joseph Maloney
 * SPDX-License-Identifier: BSD-2-Clause
 */

#import "WebBackForwardListInternal.h"
#import "WebView.h"

#include <wpe/webkit.h>

@implementation WebHistoryItem

- (id)_initWithItem:(void *)item
{
    if ((self = [super init]))
        _item = g_object_ref(item);
    return self;
}

- (void)dealloc
{
    g_object_unref(_item);
    [super dealloc];
}

- (void *)_item { return _item; }

static NSString *stringOrNil(const char *s)
{
    return (s && *s) ? [NSString stringWithUTF8String:s] : nil;
}

- (NSString *)URLString
{
    return stringOrNil(webkit_back_forward_list_item_get_uri(WEBKIT_BACK_FORWARD_LIST_ITEM(_item)));
}

- (NSString *)originalURLString
{
    return stringOrNil(webkit_back_forward_list_item_get_original_uri(
        WEBKIT_BACK_FORWARD_LIST_ITEM(_item)));
}

- (NSString *)title
{
    return stringOrNil(webkit_back_forward_list_item_get_title(WEBKIT_BACK_FORWARD_LIST_ITEM(_item)));
}

@end

@implementation WebBackForwardList

- (id)_initWithWebView:(WebView *)webView
{
    self = [super init];
    if (!self)
        return nil;
    _webView = webView;   /* unretained, the view owns us */
    return self;
}

- (int)backListCount    { return [_webView _backListCount]; }
- (int)forwardListCount { return [_webView _forwardListCount]; }

- (void)goBack    { [_webView goBack:nil]; }
- (void)goForward { [_webView goForward:nil]; }

- (NSArray *)backListWithLimit:(int)limit
{
    return [_webView _historyItemsFrom:-1 step:-1 limit:limit];
}

- (NSArray *)forwardListWithLimit:(int)limit
{
    return [_webView _historyItemsFrom:1 step:1 limit:limit];
}

- (WebHistoryItem *)currentItem
{
    NSArray *items = [_webView _historyItemsFrom:0 step:1 limit:1];
    return [items count] ? [items objectAtIndex:0] : nil;
}

- (void)goToItem:(WebHistoryItem *)item { [_webView _goToHistoryItem:item]; }

@end
