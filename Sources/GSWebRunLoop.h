/*
 * Copyright (C) 2026 Joseph Maloney
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* Pumps the GLib default GMainContext from the AppKit NSRunLoop.
 *
 * WebKit's UIProcess is not thread-safe and WTF's RunLoopGLib owns the default
 * GMainContext, so every WebKit call must happen on the AppKit main thread.
 * We therefore drive GLib's loop from inside NSRunLoop rather than running it
 * on a thread of its own.
 *
 * GLib's descriptors are watched by NSRunLoop (-addEvent:type:watcher:forMode:),
 * so input from WebKit is handled as it arrives; a timer meets GLib's
 * timeouts, which have none.
 */
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>

@interface GSWebRunLoop : NSObject
+ (void)start;    /* idempotent */
+ (void)stop;
@end
