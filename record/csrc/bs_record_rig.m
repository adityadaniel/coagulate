// A test rig: it feeds synthetic pictures, clicks and sound to the real compositor and writer, and
// reads the files back. The app does not use it.
#import "bs_record_objc.h"
#import <ImageIO/ImageIO.h>

static BSRecordEngine *g_sim;
static CGRect g_simScreen;

static CVPixelBufferRef buffer_from(const uint8_t *rgba, int w, int h) CF_RETURNS_RETAINED {
    CVPixelBufferRef b = NULL;
    if (CVPixelBufferCreate(NULL, (size_t)w, (size_t)h, kCVPixelFormatType_32BGRA, NULL, &b) != kCVReturnSuccess) return NULL;
    CVPixelBufferLockBaseAddress(b, 0);
    for (int y = 0; y < h; y++) {
        uint8_t *to = (uint8_t *)CVPixelBufferGetBaseAddress(b) + (size_t)y * CVPixelBufferGetBytesPerRow(b);
        const uint8_t *from = rgba + (size_t)y * (size_t)w * 4;
        for (int x = 0; x < w; x++, to += 4, from += 4) { to[0] = from[2]; to[1] = from[1]; to[2] = from[0]; to[3] = 255; }
    }
    CVPixelBufferUnlockBaseAddress(b, 0);
    return b;
}

static CGImageRef image_from(const uint8_t *rgba, size_t n, int w, int h) CF_RETURNS_RETAINED {
    if (w < 1 || h < 1 || n < (size_t)w * (size_t)h * 4) return NULL;
    CVPixelBufferRef b = buffer_from(rgba, w, h);
    CGImageRef i = b ? bs_record_image(b) : NULL;
    if (b) CVPixelBufferRelease(b);
    return i;
}

int bs_record_rig_open(const BSRecordOpts *o, const uint8_t *path, size_t np, int w, int h) {
    g_simScreen = CGRectMake(o->x, o->y, o->w, o->h);
    g_sim = [[BSRecordEngine alloc] initWithOpts:*o path:bs_record_string(path, np) width:w height:h live:NO];
    NSString *bad = [g_sim open];
    return bad ? bs_record_fail(bad) : 0;
}
int bs_record_rig_frame(const uint8_t *rgba, size_t n, int w, int h) {
    if (n < (size_t)w * (size_t)h * 4) return bs_record_fail(@"short picture");
    CVPixelBufferRef b = buffer_from(rgba, w, h);
    dispatch_sync(g_sim.queue, ^{ [g_sim setBase:b content:CGRectMake(0, 0, g_sim.width, g_sim.height) screen:g_simScreen]; });
    CVPixelBufferRelease(b);
    return 0;
}
int bs_record_rig_cam(const uint8_t *rgba, size_t n, int w, int h) {
    CGImageRef i = image_from(rgba, n, w, h);
    if (!i) return bs_record_fail(@"short picture");
    dispatch_sync(g_sim.queue, ^{ [g_sim setCam:i]; });
    CGImageRelease(i);
    return 0;
}
void bs_record_rig_opts(const BSRecordOpts *o) { BSRecordOpts v = *o; dispatch_sync(g_sim.queue, ^{ g_sim.opts = v; }); }
void bs_record_rig_begin(double t) { dispatch_sync(g_sim.queue, ^{ [g_sim startAt:t]; }); }
void bs_record_rig_cursor(double x, double y) { dispatch_sync(g_sim.queue, ^{ [g_sim setCursor:CGPointMake(x, y)]; }); }
void bs_record_rig_click(int button, double x, double y, double t) { dispatch_sync(g_sim.queue, ^{ [g_sim click:button at:CGPointMake(x, y) time:t]; }); }
void bs_record_rig_keys(const uint8_t *s, size_t n, double t) { NSString *k = bs_record_string(s, n); dispatch_sync(g_sim.queue, ^{ [g_sim keys:k time:t]; }); }
void bs_record_rig_pause(int on, double t) { dispatch_sync(g_sim.queue, ^{ [g_sim pause:on != 0 at:t]; }); }
int bs_record_rig_tick(double t) {
    __block NSString *bad;
    dispatch_sync(g_sim.queue, ^{ bad = [g_sim tick:t]; });
    return bad ? bs_record_fail(bad) : 0;
}

// Sound as macOS sends it: planar 32-bit float.
int bs_record_rig_audio(int source, const float *pcm, size_t n, int channels, double rate, double t) {
    AudioStreamBasicDescription d = {rate, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved, 4, 1, 4, (UInt32)channels, 32, 0};
    CMAudioFormatDescriptionRef f = NULL;
    CMAudioFormatDescriptionCreate(NULL, &d, 0, NULL, 0, NULL, NULL, &f);
    size_t bytes = n * sizeof(float);
    CMBlockBufferRef block = NULL;
    CMBlockBufferCreateWithMemoryBlock(NULL, NULL, bytes, NULL, NULL, 0, bytes, kCMBlockBufferAssureMemoryNowFlag, &block);
    CMBlockBufferReplaceDataBytes(pcm, block, 0, bytes);
    CMSampleBufferRef s = NULL;
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, f, (CMItemCount)(n / (size_t)channels), CMTimeMakeWithSeconds(t, 1000000000), NULL, &s);
    if (s) dispatch_sync(g_sim.queue, ^{ [g_sim audio:s source:source]; });
    int ok = s ? 0 : bs_record_fail(@"no sound buffer");
    if (s) CFRelease(s);
    CFRelease(block); CFRelease(f);
    return ok;
}

// Returns the duration in milliseconds, or -1.
double bs_record_rig_finish(double t) {
    __block double out = -1;
    dispatch_semaphore_t over = dispatch_semaphore_create(0);
    dispatch_async(g_sim.queue, ^{
        [g_sim finishAt:t done:^(NSString *bad, double ms) {
            if (bad) bs_record_fail(bad); else out = ms;
            dispatch_semaphore_signal(over);
        }];
    });
    dispatch_semaphore_wait(over, DISPATCH_TIME_FOREVER);
    g_sim = nil;
    return out;
}

// ---- reads files back with the system decoders ----

static int64_t color_at(CGImageRef i, int x, int y) {
    if (!i) return -1;
    size_t w = CGImageGetWidth(i), h = CGImageGetHeight(i);
    if (x < 0 || y < 0 || (size_t)x >= w || (size_t)y >= h) return -1;
    uint8_t px[4] = {0};
    CGColorSpaceRef s = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(px, 1, 1, 8, 4, s, kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(c, CGRectMake(-x, y + 1 - (double)h, w, h), i);
    CGContextRelease(c); CGColorSpaceRelease(s);
    return px[3] == 0 ? -1 : (int64_t)px[0] << 16 | px[1] << 8 | px[2];
}

// The color 0xRRGGBB of one pixel of a picture file, or -1 when there is none. For a GIF, the full frame.
int64_t bs_record_rig_pixel(const uint8_t *path, size_t np, int frame, int x, int y) {
    CGImageSourceRef s = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:bs_record_string(path, np)], NULL);
    if (!s) return -1;
    CGImageRef i = CGImageSourceCreateImageAtIndex(s, (size_t)frame, NULL);
    int64_t v = color_at(i, x, y);
    CGImageRelease(i); CFRelease(s);
    return v;
}

// frames, width, height, loop count, sum of the delays in seconds, delay of the first frame
int bs_record_rig_gif(const uint8_t *path, size_t np, double *out, size_t n) {
    CGImageSourceRef s = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:bs_record_string(path, np)], NULL);
    if (!s || n < 6) return -1;
    size_t count = CGImageSourceGetCount(s);
    NSDictionary *all = CFBridgingRelease(CGImageSourceCopyProperties(s, NULL));
    out[0] = count; out[3] = [all[(id)kCGImagePropertyGIFDictionary][(id)kCGImagePropertyGIFLoopCount] doubleValue]; out[4] = 0;
    for (size_t i = 0; i < count; i++) {
        NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(s, i, NULL));
        double d = [p[(id)kCGImagePropertyGIFDictionary][(id)kCGImagePropertyGIFUnclampedDelayTime] doubleValue];
        if (i == 0) { out[1] = [p[(id)kCGImagePropertyPixelWidth] doubleValue]; out[2] = [p[(id)kCGImagePropertyPixelHeight] doubleValue]; out[5] = d; }
        out[4] += d;
    }
    CFRelease(s);
    return 0;
}

// The number of video frames in a file, or -1.
int64_t bs_record_rig_frames(const uint8_t *path, size_t np) {
    AVURLAsset *a = [AVURLAsset assetWithURL:[NSURL fileURLWithPath:bs_record_string(path, np)]];
    AVAssetTrack *v = [a tracksWithMediaType:AVMediaTypeVideo].firstObject;
    AVAssetReader *r = v ? [AVAssetReader assetReaderWithAsset:a error:nil] : nil;
    if (!r) return -1;
    AVAssetReaderTrackOutput *o = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:v outputSettings:nil];
    [r addOutput:o];
    [r startReading];
    int64_t n = 0;
    for (CMSampleBufferRef s; (s = [o copyNextSampleBuffer]);) { n += CMSampleBufferGetNumSamples(s); CFRelease(s); }
    return n;
}

// The strength of one tone (0 to 1) in one channel of the sound between two times, or -1.
double bs_record_rig_tone(const uint8_t *path, size_t np, int channel, double hz, double from, double to) {
    AVURLAsset *a = [AVURLAsset assetWithURL:[NSURL fileURLWithPath:bs_record_string(path, np)]];
    AVAssetTrack *v = [a tracksWithMediaType:AVMediaTypeAudio].firstObject;
    AVAssetReader *r = v ? [AVAssetReader assetReaderWithAsset:a error:nil] : nil;
    if (!r) return -1;
    AVAssetReaderTrackOutput *o = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:v outputSettings:@{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2, AVLinearPCMBitDepthKey: @32,
        AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsNonInterleaved: @NO, AVLinearPCMIsBigEndianKey: @NO}];
    [r addOutput:o];
    [r startReading];
    double re = 0, im = 0, n = 0;
    for (CMSampleBufferRef s; (s = [o copyNextSampleBuffer]);) {
        double t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(s));
        CMBlockBufferRef b = CMSampleBufferGetDataBuffer(s);
        size_t bytes = b ? CMBlockBufferGetDataLength(b) : 0;
        NSMutableData *d = [NSMutableData dataWithLength:bytes];
        if (bytes) CMBlockBufferCopyDataBytes(b, 0, bytes, d.mutableBytes);
        const float *p = d.bytes;
        for (size_t i = 0; i < bytes / 8; i++) {
            double at = t + i / 48000.0;
            if (at < from || at >= to) continue;
            re += p[i * 2 + (size_t)channel] * cos(2 * M_PI * hz * at); im += p[i * 2 + (size_t)channel] * sin(2 * M_PI * hz * at); n++;
        }
        CFRelease(s);
    }
    return n > 0 ? 2 * hypot(re, im) / n : 0;
}

// ---- panels, not shown on the screen ----

static int64_t view_color(NSView *v, int x, int y) {
    NSBitmapImageRep *b = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:(NSInteger)v.bounds.size.width pixelsHigh:(NSInteger)v.bounds.size.height
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:32];
    b = [b bitmapImageRepByRetaggingWithColorSpace:NSColorSpace.sRGBColorSpace];
    [v cacheDisplayInRect:v.bounds toBitmapImageRep:b];
    return color_at(b.CGImage, x, y);
}

// Puts a picture in the camera panel. out: panel x, y, w, h (top-left points), then the color at (px, py)
// of the panel, then the corner after a drag of the panel by (dx, dy).
int bs_record_rig_preview(const BSRecordOpts *o, const uint8_t *rgba, size_t n, int w, int h, int px, int py, double dx, double dy, double *out, size_t no) {
    if (no < 6) return -1;
    [NSApplication sharedApplication];
    CGImageRef i = image_from(rgba, n, w, h);
    BSRecordPreview *p = [[BSRecordPreview alloc] initWithOpts:*o over:CGRectMake(o->x, o->y, o->w, o->h)];
    [p setImage:i];
    CGImageRelease(i);
    CGRect f = bs_record_flip(p.panel.frame);
    out[0] = f.origin.x; out[1] = f.origin.y; out[2] = f.size.width; out[3] = f.size.height;
    out[4] = view_color(p.view, px, py);
    __block int corner = -1;
    p.onCorner = ^(int c) { corner = c; };
    [p.panel setFrame:bs_record_flip(CGRectOffset(f, dx, dy)) display:NO];
    [p snap];
    out[5] = corner;
    return 0;
}

// The text of the time label, and the colors of the state dot when it records and when it pauses.
int64_t bs_record_rig_controls(int64_t ms, uint8_t *buf, size_t cap, double *dots, size_t nd) {
    if (nd < 2) return -1;
    [NSApplication sharedApplication];
    BSRecordControls *c = [[BSRecordControls alloc] initNear:CGRectMake(100, 100, 300, 200)];
    [c showMs:ms paused:NO];
    dots[0] = view_color(c.panel.contentView, 19, 22);
    [c showMs:ms paused:YES];
    dots[1] = view_color(c.panel.contentView, 19, 22);
    NSData *d = [c.time.stringValue dataUsingEncoding:NSUTF8StringEncoding];
    size_t n = MIN(d.length, cap);
    memcpy(buf, d.bytes, n);
    return (int64_t)n;
}

// ---- live test: one colored window of this process ----

static NSWindow *g_window;
int64_t bs_record_rig_window(double x, double y, double w, double h, int64_t rgb) {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    g_window = [[NSWindow alloc] initWithContentRect:bs_record_flip(CGRectMake(x, y, w, h)) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    g_window.releasedWhenClosed = NO;
    g_window.level = NSStatusWindowLevel; // over other windows, under the controls
    g_window.ignoresMouseEvents = NO;
    g_window.backgroundColor = [NSColor colorWithSRGBRed:(rgb >> 16 & 255) / 255.0 green:(rgb >> 8 & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1];
    [g_window orderFrontRegardless];
    return g_window.windowNumber;
}
void bs_record_rig_window_close(void) { [g_window orderOut:nil]; g_window = nil; }

// Moves the open recording controls to a point on the screen. Returns 1 when they are open.
int bs_record_rig_move_controls(double x, double y) {
    for (NSWindow *w in NSApp.windows) if ([w.contentView isKindOfClass:NSClassFromString(@"BSRecordBar")] && w.visible) {
        CGRect f = bs_record_flip(w.frame);
        f.origin = CGPointMake(x, y);
        [w setFrame:bs_record_flip(f) display:YES];
        return 1;
    }
    return 0;
}

// Runs the app event loop as the `ui` runner does.
void bs_record_rig_pump(int ms) {
    [NSApplication sharedApplication];
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:ms / 1000.0];
    while (end.timeIntervalSinceNow > 0) @autoreleasepool {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:end inMode:NSDefaultRunLoopMode dequeue:YES];
        if (e) [NSApp sendEvent:e];
    }
}
