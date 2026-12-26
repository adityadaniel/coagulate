// Test support only: a known pattern, a scripted overlay without a window, and a private test window.
#import "bs_capture.h"
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>

// The colour of pattern pixel (x, y). It is different for each pixel of a 4096 x 4096 picture.
static void pattern(size_t x, size_t y, uint8_t *p) {
    p[0] = x & 255; p[1] = y & 255; p[2] = (uint8_t)(((x >> 8) & 15) | (((y >> 8) & 15) << 4)); p[3] = 255;
}
static NSMutableData *pattern_data(size_t w, size_t h) {
    NSMutableData *d = [NSMutableData dataWithLength:w * h * 4];
    uint8_t *p = d.mutableBytes;
    for (size_t y = 0; y < h; y++) for (size_t x = 0; x < w; x++, p += 4) pattern(x, y, p);
    return d;
}

int32_t bs_capture_test_main(void) { return NSThread.isMainThread; }

// Runs the main loop for a time, as the app's window runner does.
int32_t bs_capture_test_pump(int32_t ms) {
    if (!NSThread.isMainThread) return -1;
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:ms / 1000.0];
        while (end.timeIntervalSinceNow > 0) {
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[end earlierDate:[NSDate dateWithTimeIntervalSinceNow:0.02]]
                                               inMode:NSDefaultRunLoopMode dequeue:YES];
            if (e) [NSApp sendEvent:e];
        }
    }
    return 0;
}

// Drives a headless overlay over two synthetic displays: A at (0,0) 400x300 points, scale 2, and B at (400,0)
// 300x200 points, scale 1. The desktop has window 11 (50,40 120x90) in front of window 12 (30,20 300x200),
// and window 13 (500,50 100x80) on B. Script commands are separated by ';':
//   hover V X Y | down V X Y FLAGS CLICKS | drag V X Y FLAGS | up V X Y | key CODE DOWN FLAGS | shot V PATH
int32_t bs_capture_test_overlay(const BSOptions *opt, const uint8_t *label, size_t ln, const uint8_t *path, size_t pn,
                                const uint8_t *script, size_t sn) {
    @autoreleasepool {
        if (atomic_exchange(&g_bs_active, 1)) return -1;
        [NSApplication sharedApplication];
        g_bs_opt = *opt;
        g_bs_label = [[NSString alloc] initWithBytes:label length:ln encoding:NSUTF8StringEncoding];
        g_bs_path = [[NSString alloc] initWithBytes:path length:pn encoding:NSUTF8StringEncoding];
        BSShot *a = [BSShot new], *b = [BSShot new];
        a.displayID = 7; a.frame = CGRectMake(0, 0, 400, 300); a.scale = 2; a.pw = 800; a.ph = 600; a.rgba = pattern_data(800, 600);
        b.displayID = 8; b.frame = CGRectMake(400, 0, 300, 200); b.scale = 1; b.pw = 300; b.ph = 200; b.rgba = pattern_data(300, 200);
        const double w[3][5] = {{11, 50, 40, 120, 90}, {12, 30, 20, 300, 200}, {13, 500, 50, 100, 80}};
        NSMutableArray *windows = [NSMutableArray array];
        for (int i = 0; i < 3; i++) {
            BSWindowInfo *n = [BSWindowInfo new];
            n.windowID = (CGWindowID)w[i][0];
            n.app = @"Test"; n.title = @"";
            n.frame = CGRectMake(w[i][1], w[i][2], w[i][3], w[i][4]);
            [windows addObject:n];
        }
        BSOverlay *o = [[BSOverlay alloc] initWithShots:@[a, b] windows:windows headless:YES];
        g_bs_overlay = o;
        NSString *text = [[NSString alloc] initWithBytes:script length:sn encoding:NSUTF8StringEncoding];
        for (NSString *line in [text componentsSeparatedByString:@";"]) {
            NSArray<NSString *> *f = [[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] componentsSeparatedByString:@" "];
            double n[6] = {0};
            for (NSUInteger i = 1; i < f.count && i < 6; i++) n[i] = f[i].doubleValue;
            NSString *c = f[0];
            CGPoint p = CGPointMake(n[2], n[3]);
            NSUInteger v = (NSUInteger)n[1];
            if ([c isEqualToString:@"hover"]) [o hover:p view:v];
            else if ([c isEqualToString:@"down"]) [o down:p view:v flags:(NSUInteger)n[4] clicks:(NSInteger)n[5]];
            else if ([c isEqualToString:@"drag"]) [o drag:p view:v flags:(NSUInteger)n[4]];
            else if ([c isEqualToString:@"up"]) [o up:p view:v flags:0];
            else if ([c isEqualToString:@"key"]) [o key:(unsigned short)n[1] down:n[2] != 0 flags:(NSUInteger)n[3]];
            else if ([c isEqualToString:@"shot"] && f.count > 2) {
                CGImageRef i = [o renderView:v];
                BOOL ok = bs_capture_write_png(i, 1, f[2], nil);
                CGImageRelease(i);
                if (!ok) return -3;
            } else if (c.length) return -2;
        }
        return 0;
    }
}

static CGImageRef load(const uint8_t *path, size_t n) CF_RETURNS_RETAINED {
    NSString *p = [[NSString alloc] initWithBytes:path length:n encoding:NSUTF8StringEncoding];
    CGImageSourceRef s = p ? CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:p], NULL) : NULL;
    if (!s) return NULL;
    CGImageRef i = CGImageSourceCreateImageAtIndex(s, 0, NULL);
    CFRelease(s);
    return i;
}

// Size of a picture as w * 65536 + h, or -1.
int64_t bs_capture_test_size(const uint8_t *path, size_t n) {
    CGImageRef i = load(path, n);
    if (!i) return -1;
    int64_t r = (int64_t)CGImageGetWidth(i) * 65536 + (int64_t)CGImageGetHeight(i);
    CGImageRelease(i);
    return r;
}

// Counts pixels that are not the pattern moved by (ox, oy). `zoom` is the picture's pixels for each pattern pixel.
int64_t bs_capture_test_mismatch(const uint8_t *path, size_t n, int64_t ox, int64_t oy, int32_t zoom, int32_t tolerance) {
    @autoreleasepool {
        CGImageRef i = load(path, n);
        if (!i || zoom < 1) return -1;
        size_t w = CGImageGetWidth(i), h = CGImageGetHeight(i);
        NSData *d = bs_capture_rgba(i);
        CGImageRelease(i);
        const uint8_t *p = d.bytes;
        int64_t bad = 0;
        for (size_t y = 0; y < h; y++) for (size_t x = 0; x < w; x++, p += 4) {
            uint8_t q[4];
            pattern(x / (size_t)zoom + (size_t)ox, y / (size_t)zoom + (size_t)oy, q);
            for (int k = 0; k < 4; k++) if (abs(p[k] - q[k]) > tolerance) { bad++; break; }
        }
        return bad;
    }
}

// Alpha of the top left pixel, or -1.
int32_t bs_capture_test_corner_alpha(const uint8_t *path, size_t n) {
    @autoreleasepool {
        CGImageRef i = load(path, n);
        if (!i) return -1;
        NSData *d = bs_capture_rgba(i);
        CGImageRelease(i);
        return ((const uint8_t *)d.bytes)[3];
    }
}

// --- a test window with the pattern, near the lower left corner of the main display ---
@interface BSPatternView : NSView
@property double offset, limit; // scroll position in points
@end
@implementation BSPatternView
- (instancetype)initWithFrame:(NSRect)f {
    self = [super initWithFrame:f];
    self.wantsLayer = YES;
    return self;
}
- (BOOL)isFlipped { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {
    double k = self.window.backingScaleFactor;
    size_t w = (size_t)(self.bounds.size.width * k), h = (size_t)(self.bounds.size.height * k);
    NSMutableData *d = [NSMutableData dataWithLength:w * h * 4];
    uint8_t *p = d.mutableBytes;
    size_t oy = (size_t)(self.offset * k);
    for (size_t y = 0; y < h; y++) for (size_t x = 0; x < w; x++, p += 4) pattern(x, y + oy, p);
    CGImageRef i = bs_capture_image(d, w, h);
    self.layer.magnificationFilter = kCAFilterNearest;
    self.layer.contentsScale = k;
    self.layer.contents = (__bridge id)i;
    CGImageRelease(i);
}
- (void)scrollWheel:(NSEvent *)e {
    self.offset = MIN(MAX(self.offset - e.scrollingDeltaY, 0), self.limit);
    self.needsDisplay = YES;
}
@end
static NSWindow *g_window;

// Opens a w x h point window with `extra` points of content below its lower edge. Returns the window id.
int64_t bs_capture_test_window(int32_t w, int32_t h, int32_t extra) {
    if (!NSThread.isMainThread) return -1;
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        g_window = [[NSWindow alloc] initWithContentRect:NSMakeRect(60, 120, w, h) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        g_window.releasedWhenClosed = NO;
        g_window.hasShadow = YES;
        g_window.level = NSStatusWindowLevel;
        g_window.colorSpace = NSColorSpace.sRGBColorSpace;
        BSPatternView *v = [[BSPatternView alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
        v.limit = extra;
        g_window.contentView = v;
        [g_window orderFrontRegardless];
        return g_window.windowNumber;
    }
}
// Sets the window level, so that a test can treat the window as an ordinary app window.
int32_t bs_capture_test_window_level(int32_t level) { g_window.level = level; return 0; }
int32_t bs_capture_test_window_visible(void) { return g_window.visible ? 1 : 0; }
int32_t bs_capture_test_window_close(void) {
    [g_window orderOut:nil];
    [g_window close];
    g_window = nil;
    return 0;
}
int32_t bs_capture_test_overlay_count(void) { return (int32_t)bs_capture_overlay_ids().count; }

// Live tests run one at a time: ScreenCaptureKit stalls when many new processes ask together, and test
// windows would cover each other. The lock ends with the process. Returns 1 when this process has it.
#include <fcntl.h>
#include <sys/file.h>
int32_t bs_capture_test_exclusive(void) {
    static int fd = -1;
    if (fd >= 0) return 1;
    NSString *p = [NSTemporaryDirectory() stringByAppendingPathComponent:@"bs-capture-tests.lock"];
    fd = open(p.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    return fd >= 0 && flock(fd, LOCK_EX) == 0;
}
