// The countdown before a timed capture, and the temporary Esc hot key.
#import "bs_capture.h"
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>

static BSPanel *g_panel;
static NSTimer *g_timer;
static void (^g_then)(void);
static void (^g_esc)(void);
static EventHotKeyRef g_key;
static EventHandlerRef g_handler;
static const OSType kSign = 'BSCE';

static OSStatus on_key(EventHandlerCallRef next, EventRef e, void *ctx) {
    EventHotKeyID id = {0, 0};
    GetEventParameter(e, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof id, NULL, &id);
    if (id.signature != kSign) return eventNotHandledErr; // another package owns it
    if (g_esc) dispatch_async(dispatch_get_main_queue(), g_esc);
    return noErr;
}

// Our panels do not take the keyboard from the user's app, so Esc comes through a hot key.
// It needs no permission, and it exists only while a countdown or a scroll capture runs.
void bs_capture_esc(void (^on_esc)(void)) {
    if (g_key) { UnregisterEventHotKey(g_key); g_key = NULL; }
    if (g_handler) { RemoveEventHandler(g_handler); g_handler = NULL; }
    g_esc = [on_esc copy];
    if (!g_esc) return;
    EventTypeSpec t = {kEventClassKeyboard, kEventHotKeyPressed};
    InstallEventHandler(GetApplicationEventTarget(), on_key, 1, &t, NULL, &g_handler);
    RegisterEventHotKey(kVK_Escape, 0, (EventHotKeyID){kSign, 1}, GetApplicationEventTarget(), 0, &g_key);
}

@interface BSCountView : NSView
@property int left;
@end
@implementation BSCountView
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)mouseUp:(NSEvent *)e { bs_capture_countdown_stop(); bs_capture_cancelled(); }
- (void)drawRect:(NSRect)r {
    [[NSColor colorWithSRGBRed:0.08 green:0.07 blue:0.09 alpha:0.9] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:26 yRadius:26] fill];
    NSString *n = [NSString stringWithFormat:@"%d", self.left];
    NSDictionary *big = @{NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:76 weight:NSFontWeightBold], NSForegroundColorAttributeName: [NSColor colorWithSRGBRed:0.93 green:0.25 blue:0.33 alpha:1]};
    NSDictionary *small = @{NSFontAttributeName: [NSFont systemFontOfSize:12 weight:NSFontWeightMedium], NSForegroundColorAttributeName: [NSColor colorWithWhite:0.85 alpha:1]};
    NSSize a = [n sizeWithAttributes:big];
    [n drawAtPoint:NSMakePoint((self.bounds.size.width - a.width) / 2, 46) withAttributes:big];
    NSString *t = @"Click or Esc to cancel";
    NSSize b = [t sizeWithAttributes:small];
    [t drawAtPoint:NSMakePoint((self.bounds.size.width - b.width) / 2, 22) withAttributes:small];
}
@end

BOOL bs_capture_countdown_stop(void) {
    BOOL was = g_timer != nil;
    [g_timer invalidate];
    g_timer = nil;
    g_then = nil;
    bs_capture_esc(nil);
    if (g_panel) {
        bs_capture_register_overlay(g_panel, NO);
        [g_panel orderOut:nil];
        [g_panel close];
    }
    g_panel = nil;
    return was;
}

static void tick(int left) { bs_post("capture.tick", [NSString stringWithFormat:@"%d", left].UTF8String); }

void bs_capture_countdown(int seconds, CGDirectDisplayID display, void (^then)(void)) {
    bs_capture_countdown_stop();
    CGRect d = CGDisplayBounds(display);
    CGFloat s = 170;
    g_panel = bs_capture_panel(bs_capture_cocoa_from_quartz(CGRectMake(CGRectGetMidX(d) - s / 2, CGRectGetMidY(d) - s / 2, s, s)), NO);
    BSCountView *v = [[BSCountView alloc] initWithFrame:NSMakeRect(0, 0, s, s)];
    v.left = seconds;
    g_panel.contentView = v;
    [g_panel orderFrontRegardless];
    bs_capture_register_overlay(g_panel, YES);
    g_then = [then copy];
    bs_capture_esc(^{ bs_capture_countdown_stop(); bs_capture_cancelled(); });
    tick(seconds);
    g_timer = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
        v.left -= 1;
        v.needsDisplay = YES;
        tick(v.left);
        if (v.left > 0) return;
        void (^go)(void) = g_then;
        bs_capture_countdown_stop();
        if (go) go();
    }];
    [NSRunLoop.mainRunLoop addTimer:g_timer forMode:NSRunLoopCommonModes]; // also while a menu is open
}
