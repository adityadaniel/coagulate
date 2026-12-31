// The C functions that Blood calls, and the state of the one running session.
#import "bs_capture.h"
#import <ApplicationServices/ApplicationServices.h>

_Atomic int g_bs_active, g_bs_cancel;
BSOptions g_bs_opt;
NSString *g_bs_label, *g_bs_path;
static NSArray<NSWindow *> *g_hidden;

static dispatch_queue_t work(void) { return dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0); }

// Tabs and line ends would break the payload.
static NSString *clean(NSString *s) {
    return [[s componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\t\n\r"]] componentsJoinedByString:@" "];
}

void bs_capture_hide_own(void) {
    if (g_hidden) return;
    NSMutableArray *out = [NSMutableArray array];
    NSSet *overlays = bs_capture_overlay_ids();
    for (NSWindow *w in NSApp.windows)
        if (w.visible && w.level == NSNormalWindowLevel && ![overlays containsObject:@(w.windowNumber)]) [out addObject:w];
    [out sortUsingComparator:^NSComparisonResult(NSWindow *a, NSWindow *b) { return [@(b.orderedIndex) compare:@(a.orderedIndex)]; }];
    for (NSWindow *w in out) [w orderOut:nil];
    g_hidden = out;
}
void bs_capture_show_own(void) {
    for (NSWindow *w in g_hidden) [w orderFront:nil]; // back to front, so the order stays
    g_hidden = nil;
}

void bs_capture_finish(NSString *kind, NSString *payload) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *k = kind, *p = payload;
        if (atomic_load(&g_bs_cancel) && [kind isEqualToString:@"capture.done"]) {
            [NSFileManager.defaultManager removeItemAtPath:g_bs_path error:nil];
            k = @"capture.cancel"; p = g_bs_label;
        }
        bs_capture_show_own();
        atomic_store(&g_bs_cancel, 0);
        atomic_store(&g_bs_active, 0);
        bs_post(k.UTF8String, p.UTF8String);
    });
}
void bs_capture_fail(NSString *message) {
    bs_capture_finish(@"capture.error", [NSString stringWithFormat:@"%@\t%@", g_bs_label, clean(message ?: @"Unknown error")]);
}
void bs_capture_cancelled(void) { bs_capture_finish(@"capture.cancel", g_bs_label); }

static NSString *rect_text(CGRect r) {
    return [NSString stringWithFormat:@"%.10g\t%.10g\t%.10g\t%.10g", r.origin.x, r.origin.y, r.size.width, r.size.height];
}

// Lasso corners, moved from display points to pixels of the picture.
static NSString *points_text(NSArray<NSValue *> *points, double scale, int64_t ox, int64_t oy, int64_t w, int64_t h) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSValue *v in points) {
        long x = lround(v.pointValue.x * scale) - (long)ox, y = lround(v.pointValue.y * scale) - (long)oy;
        [out addObject:[NSString stringWithFormat:@"%ld,%ld", MIN(MAX(x, 0), (long)w), MIN(MAX(y, 0), (long)h)]];
    }
    return [out componentsJoinedByString:@";"];
}

static void write_done(CGImageRef img, double scale, CGRect global, NSString *points, NSString *label) {
    NSError *err = nil;
    if (!bs_capture_write_png(img, scale, g_bs_path, &err)) { bs_capture_fail(err.localizedDescription); return; }
    bs_capture_finish(@"capture.done", [NSString stringWithFormat:@"%@\t%@\t%@\t%@", label, g_bs_path, rect_text(global), points ?: @""]);
}

static CGImageRef grab_all(BOOL cursor, NSSet *skip, BOOL skip_own, BOOL hide_icons, double *scale, CGRect *bounds, NSError **err) CF_RETURNS_RETAINED {
    CGDirectDisplayID ids[16];
    uint32_t n = 0;
    CGGetActiveDisplayList(16, ids, &n);
    CGRect u = CGRectNull;
    double k = 1;
    for (uint32_t i = 0; i < n; i++) { u = CGRectUnion(u, CGDisplayBounds(ids[i])); k = MAX(k, bs_capture_scale(ids[i])); }
    if (CGRectIsNull(u)) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, (size_t)llround(u.size.width * k), (size_t)llround(u.size.height * k), 8, 0, cs,
                                           (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    BOOL ok = c != NULL;
    for (uint32_t i = 0; ok && i < n; i++) {
        CGRect b = CGDisplayBounds(ids[i]);
        CGImageRef img = bs_capture_grab_rect_sync(ids[i], (CGRect){CGPointZero, b.size}, cursor, skip, skip_own, hide_icons, err);
        if (!img) { ok = NO; break; }
        CGContextDrawImage(c, CGRectMake((b.origin.x - u.origin.x) * k, (CGRectGetMaxY(u) - CGRectGetMaxY(b)) * k, b.size.width * k, b.size.height * k), img);
        CGImageRelease(img);
    }
    CGImageRef out = ok ? CGBitmapContextCreateImage(c) : NULL;
    CGContextRelease(c);
    *scale = k; *bounds = u;
    return out;
}

// Takes the picture from the live screen.
void bs_capture_live(BSMode mode, CGDirectDisplayID display, CGRect global, CGWindowID window, NSArray<NSValue *> *points) {
    BSOptions o = g_bs_opt;
    NSSet *skip = bs_capture_overlay_ids();
    dispatch_async(work(), ^{
        NSError *err = nil;
        CGImageRef img = NULL;
        CGRect at = global;
        double k = bs_capture_scale(display);
        NSString *pts = nil;
        if (mode == BSModeAll) {
            img = grab_all(o.cursor, skip, o.hide_app, o.hide_icons, &k, &at, &err);
        } else if (window) {
            img = bs_capture_grab_window_sync(window, o.shadow, o.cursor, &err);
        } else {
            CGRect d = CGDisplayBounds(display);
            double r[4] = {global.origin.x - d.origin.x, global.origin.y - d.origin.y, global.size.width, global.size.height};
            int64_t px[4];
            if (bs_capture_geom_pixels(r, 4, k, llround(d.size.width * k), llround(d.size.height * k), px, 4) != 0) {
                bs_capture_fail(@"The area is not on a display");
                return;
            }
            CGRect local = CGRectMake(px[0] / k, px[1] / k, px[2] / k, px[3] / k);
            at = CGRectOffset(local, d.origin.x, d.origin.y);
            img = bs_capture_grab_rect_sync(display, local, o.cursor, skip, o.hide_app, o.hide_icons, &err);
            if (points) pts = points_text(points, k, px[0], px[1], px[2], px[3]);
        }
        if (!img) { bs_capture_fail(err.localizedDescription); return; }
        // A window picked with Space in the area overlay is a window capture, also when the mode is Area.
        write_done(img, k, at, pts, window ? @"window" : g_bs_label);
        CGImageRelease(img);
    });
}

static void after_delay(CGDirectDisplayID display, void (^then)(void)) {
    if (g_bs_opt.delay <= 0) { then(); return; }
    if (g_bs_opt.hide_app) bs_capture_hide_own();
    bs_capture_countdown(g_bs_opt.delay, display, then);
}

// The user made a choice in the overlay, which is closed now.
void bs_capture_picked(BSPick *k, BOOL headless) {
    BSShot *s = k.shot;
    double r[4] = {k.local.origin.x, k.local.origin.y, k.local.size.width, k.local.size.height};
    int64_t px[4];
    if (bs_capture_geom_pixels(r, 4, s.scale, (int64_t)s.pw, (int64_t)s.ph, px, 4) != 0) { bs_capture_fail(@"The area is empty"); return; }
    int64_t ox = px[0], oy = px[1], pw = px[2], ph = px[3]; // blocks cannot hold an array
    CGRect local = CGRectMake(px[0] / s.scale, px[1] / s.scale, px[2] / s.scale, px[3] / s.scale);
    CGRect global = CGRectOffset(local, s.frame.origin.x, s.frame.origin.y);
    BSMode mode = g_bs_opt.mode;
    if (mode == BSModePick) {
        bs_capture_finish(@"area.picked", [NSString stringWithFormat:@"%@\t%@\t%u", g_bs_label, rect_text(global), s.displayID]);
        return;
    }
    if (mode == BSModeScroll && !headless) { bs_capture_scroll(s.displayID, local); return; }
    if (!headless && (g_bs_opt.delay > 0 || k.windowID)) {
        CGRect at = global;
        for (BSWindowInfo *w in k.windowID ? bs_capture_window_list(NO) : @[]) if (w.windowID == k.windowID) at = w.frame;
        after_delay(s.displayID, ^{ bs_capture_live(mode, s.displayID, at, k.windowID, k.points); });
        return;
    }
    dispatch_async(work(), ^{
        CGImageRef all = bs_capture_image(s.cursorRgba ?: s.rgba, s.pw, s.ph);
        CGImageRef cut = CGImageCreateWithImageInRect(all, CGRectMake(ox, oy, pw, ph));
        NSString *pts = k.points ? points_text(k.points, s.scale, ox, oy, pw, ph) : nil;
        if (cut) write_done(cut, s.scale, global, pts, k.windowID ? @"window" : g_bs_label); else bs_capture_fail(@"The area could not be cut out");
        CGImageRelease(cut);
        CGImageRelease(all);
    });
}

static BSShot *freeze(CGDirectDisplayID id, BOOL cursor, NSSet *skip, BOOL skip_own, BOOL hide_icons, NSError **err) {
    CGRect b = CGDisplayBounds(id);
    BSShot *s = [BSShot new];
    s.displayID = id;
    s.frame = b;
    for (int pass = 0; pass < (cursor ? 2 : 1); pass++) {
        CGImageRef i = bs_capture_grab_rect_sync(id, (CGRect){CGPointZero, b.size}, pass == 1, skip, skip_own, hide_icons, err);
        if (!i) return nil;
        s.pw = CGImageGetWidth(i); s.ph = CGImageGetHeight(i);
        if (pass == 0) s.rgba = bs_capture_rgba(i); else s.cursorRgba = bs_capture_rgba(i);
        CGImageRelease(i);
    }
    s.scale = (double)s.pw / b.size.width;
    return s;
}

static void open_overlay(void) {
    BSOptions o = g_bs_opt;
    NSSet *skip = bs_capture_overlay_ids();
    NSArray *windows = bs_capture_window_list(o.hide_app);
    dispatch_async(work(), ^{
        CGDirectDisplayID ids[16];
        uint32_t n = 0;
        CGGetActiveDisplayList(16, ids, &n);
        NSMutableArray *shots = [NSMutableArray array];
        NSError *err = nil;
        for (uint32_t i = 0; i < n; i++) {
            BSShot *s = freeze(ids[i], o.cursor, skip, o.hide_app, o.hide_icons, &err);
            if (s) [shots addObject:s];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (atomic_load(&g_bs_cancel)) { bs_capture_cancelled(); return; }
            if (shots.count == 0) { bs_capture_fail(err.localizedDescription ?: @"No display"); return; }
            g_bs_overlay = [[BSOverlay alloc] initWithShots:shots windows:windows headless:NO];
        });
    });
}

// Starts a capture. 0: started, -1: one is already running, -2: no screen access, -3: not the main thread,
// -4: bad argument. The result comes as an event.
int32_t bs_capture_start(const BSOptions *opt, const uint8_t *label, size_t ln, const uint8_t *path, size_t pn) {
    @autoreleasepool {
        if (!NSThread.isMainThread) return -3;
        NSString *l = [[NSString alloc] initWithBytes:label length:ln encoding:NSUTF8StringEncoding];
        NSString *p = [[NSString alloc] initWithBytes:path length:pn encoding:NSUTF8StringEncoding];
        if (!l.length || !p || (opt->mode != BSModePick && !p.isAbsolutePath)) return -4;
        if (!CGPreflightScreenCaptureAccess()) return -2;
        if (atomic_exchange(&g_bs_active, 1)) return -1;
        [NSApplication sharedApplication];
        atomic_store(&g_bs_cancel, 0);
        g_bs_opt = *opt;
        g_bs_label = clean(l);
        g_bs_path = clean(p);
        CGPoint mouse = bs_capture_quartz_from_cocoa((NSRect){NSEvent.mouseLocation, NSZeroSize}).origin;
        CGDirectDisplayID display = bs_capture_display_at(mouse);
        CGRect area = CGRectMake(opt->x, opt->y, opt->w, opt->h);
        CGWindowID window = 0;
        switch ((BSMode)opt->mode) {
            case BSModeFullscreen: case BSModeAll: area = CGDisplayBounds(display); break;
            case BSModeDisplay:
                display = opt->target;
                if (!CGDisplayIsActive(display)) { bs_capture_fail(@"The display is not connected"); return 0; }
                area = CGDisplayBounds(display);
                break;
            case BSModeWindowId: {
                window = opt->target;
                for (BSWindowInfo *w in bs_capture_window_list(NO)) if (w.windowID == window) area = w.frame;
                display = bs_capture_display_at(CGPointMake(CGRectGetMidX(area), CGRectGetMidY(area)));
                break;
            }
            case BSModeRect:
                display = bs_capture_display_at(CGPointMake(CGRectGetMidX(area), CGRectGetMidY(area)));
                break;
            default: open_overlay(); return 0;
        }
        BSMode mode = opt->mode;
        after_delay(display, ^{ bs_capture_live(mode, display, area, window, nil); });
        return 0;
    }
}

// Starts a scrolling capture of a known area, without the overlay. Same results as bs_capture_start.
int32_t bs_capture_scroll_rect(const BSOptions *opt, const uint8_t *path, size_t pn) {
    @autoreleasepool {
        if (!NSThread.isMainThread) return -3;
        NSString *p = [[NSString alloc] initWithBytes:path length:pn encoding:NSUTF8StringEncoding];
        CGRect area = CGRectMake(opt->x, opt->y, opt->w, opt->h);
        if (!p.isAbsolutePath || area.size.width < 1 || area.size.height < 1) return -4;
        if (!CGPreflightScreenCaptureAccess()) return -2;
        if (atomic_exchange(&g_bs_active, 1)) return -1;
        [NSApplication sharedApplication];
        atomic_store(&g_bs_cancel, 0);
        g_bs_opt = *opt;
        g_bs_label = @"scroll";
        g_bs_path = clean(p);
        CGDirectDisplayID d = bs_capture_display_at(CGPointMake(CGRectGetMidX(area), CGRectGetMidY(area)));
        CGRect b = CGDisplayBounds(d);
        area = CGRectIntersection(area, b);
        if (CGRectIsEmpty(area)) { bs_capture_fail(@"The area is not on a display"); return 0; }
        bs_capture_scroll(d, CGRectOffset(area, -b.origin.x, -b.origin.y));
        return 0;
    }
}

// Stops the running capture. `keep` keeps the frames of a scrolling capture; every other mode is cancelled.
int32_t bs_capture_stop(int32_t keep) {
    if (!NSThread.isMainThread) return -3;
    if (!atomic_load(&g_bs_active)) return 0;
    if (g_bs_overlay) { [g_bs_overlay key:53 down:YES flags:0]; return 0; }
    if (g_bs_opt.mode == BSModeScroll && bs_capture_scroll_stop(keep != 0)) return 0;
    if (bs_capture_countdown_stop()) { bs_capture_cancelled(); return 0; }
    atomic_store(&g_bs_cancel, 1); // a picture is on its way: it is dropped when it arrives
    return 0;
}

int32_t bs_capture_active(void) { return atomic_load(&g_bs_active); }
int32_t bs_capture_can_scroll(void) { return CGPreflightPostEventAccess() ? 1 : 0; }
int32_t bs_capture_request_scroll(void) {
    if (CGPreflightPostEventAccess()) return 1;
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt: @YES});
    return CGRequestPostEventAccess() ? 1 : 0;
}

static int64_t copy_out(NSString *s, uint8_t *buf, size_t cap) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (d.length > cap) return -(int64_t)d.length;
    memcpy(buf, d.bytes, d.length);
    return (int64_t)d.length;
}

// One line for each window, front to back: id, layer, x, y, w, h, own, app, title.
int64_t bs_capture_windows(uint8_t *buf, size_t cap) {
    @autoreleasepool {
        NSMutableString *s = [NSMutableString string];
        for (BSWindowInfo *w in bs_capture_window_list(NO))
            [s appendFormat:@"%u\t%ld\t%@\t%d\t%@\t%@\n", w.windowID, (long)w.layer, rect_text(w.frame), w.pid == getpid(), clean(w.app), clean(w.title)];
        return copy_out(s, buf, cap);
    }
}

// One line for each display, main display first: id, x, y, w, h, scale, name.
int64_t bs_capture_displays(uint8_t *buf, size_t cap) {
    @autoreleasepool {
        CGDirectDisplayID ids[16];
        uint32_t n = 0;
        CGGetActiveDisplayList(16, ids, &n);
        NSMutableString *s = [NSMutableString string];
        for (uint32_t i = 0; i < n; i++) {
            NSString *name = NSThread.isMainThread ? bs_capture_screen(ids[i]).localizedName : nil;
            [s appendFormat:@"%u\t%@\t%.10g\t%@\n", ids[i], rect_text(CGDisplayBounds(ids[i])), bs_capture_scale(ids[i]),
                            clean(name ?: [NSString stringWithFormat:@"Display %u", i + 1])];
        }
        return copy_out(s, buf, cap);
    }
}
