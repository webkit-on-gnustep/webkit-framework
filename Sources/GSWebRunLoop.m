/*
 * Copyright (C) 2026 Joseph Maloney
 * SPDX-License-Identifier: BSD-2-Clause
 */

#import "GSWebRunLoop.h"
#include <glib.h>

static NSTimer *sTimer = nil;
/* What GLib last asked to poll, and what the run loop watches for it. */
static GPollFD *sFds = NULL;
static gint sFdsAllocated = 0;
static NSMutableSet *sWatched = nil;   /* NSNumber: fd * 2 + (1 for writing) */

static NSArray *runLoopModes(void)
{
    return [NSArray arrayWithObjects:NSDefaultRunLoopMode, NSModalPanelRunLoopMode,
                                     NSEventTrackingRunLoopMode, nil];
}

@implementation GSWebRunLoop

/* One pass of GLib's loop as g_main_context_iteration does it, except that
 * the poll only looks and never waits: NSRunLoop does the waiting, on the
 * same descriptors. Drains what is ready, bounded so a busy page cannot
 * starve AppKit's own events. */
+ (void)pump
{
    GMainContext *ctx = g_main_context_default();
    gint n = 0;
    int guard = 0;

    if (!g_main_context_acquire(ctx))
        return;
    do {
        gint priority, timeout;
        g_main_context_prepare(ctx, &priority);
        while ((n = g_main_context_query(ctx, priority, &timeout, sFds, sFdsAllocated))
               > sFdsAllocated) {
            sFdsAllocated = n;
            sFds = g_renew(GPollFD, sFds, sFdsAllocated);
        }
        if (n)
            g_poll(sFds, (guint)n, 0);
        if (!g_main_context_check(ctx, priority, sFds, n))
            break;
        g_main_context_dispatch(ctx);
    } while (++guard < 100);
    g_main_context_release(ctx);
    [self watch:n];
}

/* Watches the descriptors GLib polls, so that a message from a web page
 * (WebKit's IPC) is handled the moment it arrives instead of at the next
 * tick of the timer: Web MIDI's round trip waited up to a tick for it. */
+ (void)watch:(gint)n
{
    NSMutableSet *wanted = [NSMutableSet set];
    NSEnumerator *e;
    NSNumber *key;
    gint i;

    for (i = 0; i < n; i++) {
        if (sFds[i].events & (G_IO_IN | G_IO_PRI | G_IO_HUP | G_IO_ERR))
            [wanted addObject:[NSNumber numberWithInt:sFds[i].fd * 2]];
        if (sFds[i].events & G_IO_OUT)
            [wanted addObject:[NSNumber numberWithInt:sFds[i].fd * 2 + 1]];
    }
    if (!sWatched)
        sWatched = [[NSMutableSet alloc] init];
    e = [[[sWatched copy] autorelease] objectEnumerator];
    while ((key = [e nextObject])) {
        if (![wanted containsObject:key])
            [self setWatching:NO key:[key intValue]];
    }
    e = [wanted objectEnumerator];
    while ((key = [e nextObject])) {
        if (![sWatched containsObject:key])
            [self setWatching:YES key:[key intValue]];
    }
}

+ (void)setWatching:(BOOL)on key:(int)key
{
    NSRunLoop *loop = [NSRunLoop currentRunLoop];
    void *fd = (void *)(intptr_t)(key / 2);
    RunLoopEventType type = (key & 1) ? ET_WDESC : ET_RDESC;
    NSEnumerator *e = [runLoopModes() objectEnumerator];
    NSString *mode;

    while ((mode = [e nextObject])) {
        if (on)
            [loop addEvent:fd type:type watcher:(id<RunLoopEvents>)self forMode:mode];
        else
            [loop removeEvent:fd type:type forMode:mode all:NO];
    }
    if (on)
        [sWatched addObject:[NSNumber numberWithInt:key]];
    else
        [sWatched removeObject:[NSNumber numberWithInt:key]];
}

+ (void)receivedEvent:(void *)data type:(RunLoopEventType)type extra:(void *)extra
              forMode:(NSString *)mode
{
    (void)data; (void)type; (void)extra; (void)mode;
    [self pump];
}

/* GLib's timeouts (WebKit's timers) have no descriptor: they are still
 * met by the timer. */
+ (void)pumpOnTimer:(NSTimer *)t
{
    (void)t;
    [self pump];
}

+ (void)start
{
    if (sTimer)
        return;
    /* ~120 Hz: comfortably above the 60 Hz frame callback so we never add a
     * whole frame of latency to rendering. */
    sTimer = [[NSTimer scheduledTimerWithTimeInterval:1.0/120.0
                                               target:self
                                             selector:@selector(pumpOnTimer:)
                                             userInfo:nil
                                              repeats:YES] retain];
    [[NSRunLoop currentRunLoop] addTimer:sTimer forMode:NSModalPanelRunLoopMode];
    [[NSRunLoop currentRunLoop] addTimer:sTimer forMode:NSEventTrackingRunLoopMode];
    [self pump];
}

+ (void)stop
{
    NSEnumerator *e = [[[sWatched copy] autorelease] objectEnumerator];
    NSNumber *key;

    while ((key = [e nextObject]))
        [self setWatching:NO key:[key intValue]];
    [sTimer invalidate];
    [sTimer release];
    sTimer = nil;
}

@end
