// Scrolling capture: takes a picture, scrolls, and repeats until the page stops or the user stops it.
#import "bs_capture.h"

enum { RUN = 0, KEEP = 1, DROP = 2 };
static _Atomic int g_state, g_auto;
static BSPanel *g_frame, *g_control;
static NSTextField *g_text;
static NSButton *g_mode;

@interface BSScrollTarget : NSObject
@end
@implementation BSScrollTarget
- (void)done:(id)s { bs_capture_scroll_stop(YES); }
- (void)drop:(id)s { bs_capture_scroll_stop(NO); }
- (void)mode:(NSButton *)s { atomic_store(&g_auto, s.state == NSControlStateValueOn); }
@end
static BSScrollTarget *g_target;

@interface BSRoundView : NSView
@property BOOL outline;
@end
@implementation BSRoundView
- (void)drawRect:(NSRect)r {
    if (self.outline) {
        [[NSColor colorWithSRGBRed:0.93 green:0.25 blue:0.33 alpha:1] setStroke];
        NSBezierPath *p = [NSBezierPath bezierPathWithRect:NSInsetRect(self.bounds, 1, 1)];
        p.lineWidth = 2;
        [p stroke];
    } else {
        [[NSColor colorWithSRGBRed:0.08 green:0.07 blue:0.09 alpha:0.94] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:12 yRadius:12] fill];
    }
}
@end

BOOL bs_capture_scroll_stop(BOOL keep) {
    atomic_store(&g_state, keep ? KEEP : DROP);
    return g_control != nil;
}

static void show_panels(CGDirectDisplayID display, CGRect local, BOOL can_post) {
    CGRect d = CGDisplayBounds(display);
    CGRect area = CGRectOffset(local, d.origin.x, d.origin.y);
    g_frame = bs_capture_panel(bs_capture_cocoa_from_quartz(CGRectInset(area, -3, -3)), NO);
    g_frame.ignoresMouseEvents = YES;
    BSRoundView *o = [[BSRoundView alloc] initWithFrame:NSZeroRect];
    o.outline = YES;
    g_frame.contentView = o;

    const CGFloat w = 372, h = 44;
    double a[4] = {local.origin.x, local.origin.y, local.size.width, local.size.height}, at[4];
    bs_capture_geom_place(a, 4, w, h, d.size.width, d.size.height, 12, at, 4);
    g_control = bs_capture_panel(bs_capture_cocoa_from_quartz(CGRectMake(d.origin.x + at[0], d.origin.y + at[1], w, h)), NO);
    BSRoundView *box = [[BSRoundView alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
    box.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    g_target = [BSScrollTarget new];
    g_text = [NSTextField labelWithString:@"Starting"];
    g_text.frame = NSMakeRect(14, 13, 116, 18);
    g_mode = [NSButton checkboxWithTitle:@"Auto-scroll" target:g_target action:@selector(mode:)];
    g_mode.frame = NSMakeRect(132, 12, 100, 20);
    g_mode.enabled = can_post;
    g_mode.state = atomic_load(&g_auto) ? NSControlStateValueOn : NSControlStateValueOff;
    if (!can_post) g_mode.toolTip = @"Allow Accessibility access in System Settings to scroll automatically";
    NSButton *drop = [NSButton buttonWithTitle:@"Cancel" target:g_target action:@selector(drop:)];
    drop.frame = NSMakeRect(230, 7, 72, 30);
    NSButton *done = [NSButton buttonWithTitle:@"Done" target:g_target action:@selector(done:)];
    done.frame = NSMakeRect(304, 7, 62, 30);
    done.bezelColor = [NSColor colorWithSRGBRed:0.93 green:0.25 blue:0.33 alpha:1];
    for (NSView *v in @[g_text, g_mode, drop, done]) [box addSubview:v];
    g_control.contentView = box;
    for (BSPanel *p in @[g_frame, g_control]) {
        [p orderFrontRegardless];
        bs_capture_register_overlay(p, YES);
    }
    bs_capture_esc(^{ bs_capture_scroll_stop(NO); });
}

static void hide_panels(void) {
    bs_capture_esc(nil);
    for (BSPanel *p in @[g_frame ?: (id)NSNull.null, g_control ?: (id)NSNull.null]) {
        if (![p isKindOfClass:BSPanel.class]) continue;
        bs_capture_register_overlay(p, NO);
        [p orderOut:nil];
        [p close];
    }
    g_frame = g_control = nil;
    g_text = nil; g_mode = nil; g_target = nil;
}

static void status(NSString *s) { dispatch_async(dispatch_get_main_queue(), ^{ g_text.stringValue = s; g_mode.state = atomic_load(&g_auto) ? NSControlStateValueOn : NSControlStateValueOff; }); }

// Scrolls the content at `at` down by `points`.
static void scroll_by(CGPoint at, double points, BOOL own) {
    while (points > 0.5) {
        double part = MIN(points, 120);
        points -= part;
        CGEventRef e = CGEventCreateScrollWheelEvent2(NULL, kCGScrollEventUnitPixel, 1, -(int32_t)lround(part), 0, 0);
        if (!e) return;
        CGEventSetLocation(e, at);
        if (own) {
            // A window of this process gets the event directly. The system would drop it here.
            NSEvent *n = [NSEvent eventWithCGEvent:e];
            dispatch_sync(dispatch_get_main_queue(), ^{
                NSPoint p = bs_capture_cocoa_from_quartz((CGRect){at, CGSizeZero}).origin;
                for (NSWindow *w in NSApp.windows) {
                    if (!w.visible || [bs_capture_overlay_ids() containsObject:@(w.windowNumber)] || !NSPointInRect(p, w.frame)) continue;
                    NSView *v = [w.contentView hitTest:[w.contentView.superview convertPoint:[w convertPointFromScreen:p] fromView:nil]];
                    [v scrollWheel:n];
                    break;
                }
            });
        } else {
            CGEventPost(kCGHIDEventTap, e);
        }
        CFRelease(e);
        usleep(8000);
    }
}

typedef struct { int64_t w, h, skip, limit; } Compare;
static BOOL differs(NSData *a, NSData *b, Compare c) {
    int64_t n = bs_capture_geom_changed(a.bytes, a.length, b.bytes, b.length, c.w, c.h, c.skip);
    return n < 0 || n > c.limit;
}

static void run(CGDirectDisplayID display, CGRect local, NSString *folder, BSOptions opt, NSSet *skip, BOOL own) {
    NSError *err = nil;
    double scale = bs_capture_scale(display);
    SCContentFilter *filter = bs_capture_filter_sync(display, skip, opt.hide_app, opt.hide_icons, &err);
    if (!filter) { bs_capture_fail(err.localizedDescription); return; }
    CGRect d = CGDisplayBounds(display);
    CGPoint mid = CGPointMake(d.origin.x + CGRectGetMidX(local), d.origin.y + CGRectGetMidY(local));
    CGPoint home = CGPointZero;
    BOOL warped = NO;
    NSMutableArray<NSString *> *files = [NSMutableArray array];
    NSData *saved = nil;
    Compare cmp = {llround(local.size.width * scale), llround(local.size.height * scale), 0, 0};
    cmp.skip = local.size.width > 100 ? llround(18 * scale) : 0; // the scroll bar
    cmp.limit = MAX(cmp.w * cmp.h / 5000, 8);                      // a blinking caret is not a scroll

    NSData *(^grab)(void) = ^NSData *(void) {
        NSError *e = nil;
        CGImageRef i = bs_capture_grab_filter_sync(filter, local, scale, NO, &e);
        if (!i) return nil;
        NSData *px = bs_capture_rgba(i);
        CGImageRelease(i);
        return px;
    };
    BOOL (^save)(NSData *) = ^BOOL(NSData *px) {
        NSString *p = [folder stringByAppendingPathComponent:[NSString stringWithFormat:@"frame-%04lu.png", (unsigned long)files.count + 1]];
        CGImageRef i = bs_capture_image(px, (size_t)cmp.w, (size_t)cmp.h);
        NSError *e = nil;
        BOOL ok = bs_capture_write_png(i, scale, p, &e);
        CGImageRelease(i);
        if (ok) [files addObject:p];
        return ok;
    };

    NSString *bad = nil;
    int still = 0;
    while (atomic_load(&g_state) == RUN && (int)files.count < opt.max_frames) {
        @autoreleasepool {
            BOOL automatic = atomic_load(&g_auto);
            if (saved && automatic) {
                if (!own && !warped) {
                    // Applications scroll the view under the pointer, so the pointer must be in the area.
                    CGEventRef e = CGEventCreate(NULL);
                    if (e) { home = CGEventGetLocation(e); CFRelease(e); }
                    CGWarpMouseCursorPosition(mid);
                    CGAssociateMouseAndMouseCursorPosition(true);
                    warped = YES;
                    usleep(60000);
                }
                scroll_by(mid, local.size.height * 0.6, own);
            }
            usleep(saved ? (automatic ? 180000 : 120000) : 0);
            NSData *now = grab();
            // Let smooth scrolling come to rest.
            for (int i = 0; now && saved && automatic && i < 12; i++) {
                usleep(70000);
                NSData *next = grab();
                if (!next) { now = nil; break; }
                BOOL moving = differs(now, next, cmp);
                now = next;
                if (!moving) break;
            }
            if (!now) { bad = @"The screen picture failed during the scroll"; break; }
            if (!saved || differs(saved, now, cmp)) {
                if (!save(now)) { bad = @"A frame could not be written"; break; }
                saved = now;
                still = 0;
                status([NSString stringWithFormat:@"%lu %@", (unsigned long)files.count, files.count == 1 ? @"frame" : @"frames"]);
            } else if (automatic && ++still >= 2) { // the second try covers content that loads late
                if (files.count > 1) break;
                // The first scroll did nothing: let the user scroll.
                atomic_store(&g_auto, 0);
                still = 0;
                status(@"Scroll by hand");
            }
        }
    }
    if (warped) CGWarpMouseCursorPosition(home);
    BOOL drop = atomic_load(&g_state) == DROP;
    if (drop || bad) for (NSString *p in files) [NSFileManager.defaultManager removeItemAtPath:p error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        hide_panels();
        if (drop) bs_capture_cancelled();
        else if (bad) bs_capture_fail(bad);
        else bs_capture_finish(@"capture.frames", [NSString stringWithFormat:@"%@\t%lu", folder, (unsigned long)files.count]);
    });
}

void bs_capture_scroll(CGDirectDisplayID display, CGRect local) {
    // Whole pixels, so each frame has the same grid.
    double k = bs_capture_scale(display);
    CGFloat x = round(local.origin.x * k) / k, y = round(local.origin.y * k) / k;
    local = CGRectMake(x, y, MAX(floor(local.size.width * k), 1) / k, MAX(floor(local.size.height * k), 1) / k);
    BSOptions opt = g_bs_opt;
    NSString *folder = g_bs_path;
    CGRect d = CGDisplayBounds(display);
    CGPoint mid = CGPointMake(d.origin.x + CGRectGetMidX(local), d.origin.y + CGRectGetMidY(local));
    BOOL own = NO;
    if (!opt.hide_app)
        for (BSWindowInfo *w in bs_capture_window_list(NO))
            if (w.layer < NSScreenSaverWindowLevel && CGRectContainsPoint(w.frame, mid)) { own = w.pid == getpid(); break; }
    BOOL can_post = own || CGPreflightPostEventAccess();
    atomic_store(&g_state, RUN);
    atomic_store(&g_auto, opt.auto_scroll && can_post);
    show_panels(display, local, can_post);
    NSSet *skip = bs_capture_overlay_ids();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ run(display, local, folder, opt, skip, own); });
}
