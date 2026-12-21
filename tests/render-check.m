/*
 * Copyright (c) 2026 Simon Peter
 *
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * render-check: an application's use of the installed framework, with a
 * window on a display (a virtual one will do). A WebView loads a page that
 * paints a red square; a user script, added before the load, changes the
 * page's title; the check waits for the load to finish, reads the title back
 * through JavaScript, and looks at the frame that came to the view: it must
 * exist and have red where the square is. That exercises the engine and its
 * helper processes, the web process extension, the headless display, and the
 * way a frame gets into the view, whichever kind of buffer WebKit sends.
 *
 * Exits 0 on success, 1 on a wrong result, 2 on a timeout.
 */

#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>

static NSString *const kTitle = @"render-check";
static NSString *const kScriptTitle = @"render-check, script ran";

@interface RenderCheck : NSObject
{
@public
    WebView *view;
    BOOL finished;
    int result;
    NSDate *startedWaiting;   /* for the frame to show the page */
    BOOL reportedTitle;
}
@end

@implementation RenderCheck

- (void)fail:(NSString *)why
{
    printf("render-check: FAILED: %s\n", [why UTF8String]);
    result = 1;
    finished = YES;
}

/* The pixel at (x, y) of the frame in the view, as 0xRRGGBB, or -1. */
- (int)pixelAtX:(int)x y:(int)y
{
    NSBitmapImageRep *rep = [view currentFrameImageRep];
    NSUInteger pixel[4];

    if (!rep || x >= [rep pixelsWide] || y >= [rep pixelsHigh]) {
        return -1;
    }
    [rep getPixel:pixel atX:x y:y];
    return (int)((pixel[0] << 16) | (pixel[1] << 8) | pixel[2]);
}

- (void)check
{
    /* WebKit sends the frame after the load finished; give it a moment. */
    if (!startedWaiting) {
        startedWaiting = [[NSDate date] retain];
    }
    [view evaluateJavaScript:@"document.title"
           completionHandler:^(NSString *title, NSError *error) {
        int pixel = [self pixelAtX:40 y:40];

        if (error) {
            [self fail:[NSString stringWithFormat:@"JavaScript: %@", error]];
            return;
        }
        if (!reportedTitle) {
            printf("render-check: title \"%s\"\n", [title UTF8String]);
            reportedTitle = YES;
        }
        if (![title isEqualToString:kScriptTitle]) {
            [self fail:@"the user script did not run before the page's own"];
            return;
        }
        /* Red, give or take the color conversion. */
        BOOL red = pixel >= 0 && ((pixel >> 16) & 0xff) >= 0xc0 && ((pixel >> 8) & 0xff) <= 0x40
                   && (pixel & 0xff) <= 0x40;

        if (!red && [startedWaiting timeIntervalSinceNow] > -60) {
            /* No frame yet, or the page's first, blank one (a slow machine
               shows it for a while): look again shortly. */
            [self performSelector:@selector(check) withObject:nil afterDelay:0.5];
            return;
        }
        printf("render-check: pixel at 40,40 is %06x\n", pixel);
        if (!red) {
            [self fail:@"the red square is not in the frame"];
            return;
        }
        printf("render-check: ok\n");
        result = 0;
        finished = YES;
    }];
}

- (void)webView:(WebView *)sender didFinishLoadForFrame:(id)frame
{
    printf("render-check: loaded\n");
    [self performSelector:@selector(check) withObject:nil afterDelay:0.25];
}

- (void)webView:(WebView *)sender didFailLoadWithError:(NSError *)error forFrame:(id)frame
{
    [self fail:[NSString stringWithFormat:@"load failed: %@", error]];
}

@end

int
main(void)
{
    NSAutoreleasePool *pool = [NSAutoreleasePool new];
    RenderCheck *check = [RenderCheck new];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:240];
    NSWindow *window;
    WebUserScript *script;

    [NSApplication sharedApplication];
    window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 400, 300)
                                         styleMask:NSTitledWindowMask
                                           backing:NSBackingStoreBuffered
                                             defer:NO];
    check->view = [[WebView alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
    [check->view setFrameLoadDelegate:check];
    [window setContentView:check->view];
    [window orderFront:nil];

    /* Before the page's own scripts: the page sets its title to kTitle. */
    script = [[WebUserScript alloc]
        initWithSource:@"Object.defineProperty(window, '__renderCheck', {value: true});"
                        "document.addEventListener('DOMContentLoaded', function () {"
                        "  document.title += ', script ran'; });"
         injectionTime:WebUserScriptInjectAtDocumentStart
      forMainFrameOnly:YES
             worldName:nil];
    [[check->view userContentController] addUserScript:script];

    [check->view loadHTMLString:[NSString stringWithFormat:
        @"<!DOCTYPE html><html><head><title>%@</title></head>"
         "<body style='margin:0;background:white'>"
         "<div style='width:100px;height:100px;background:#ff0000'></div></body></html>", kTitle]
                        baseURL:nil];

    while (!check->finished && [deadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }
    if (!check->finished) {
        printf("render-check: timed out\n");
        return 2;
    }
    [pool release];
    return check->result;
}
