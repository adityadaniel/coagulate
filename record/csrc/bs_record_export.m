// Reads a recording: facts, one frame, a trimmed copy, and an animated GIF.
#import "bs_record_objc.h"
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <pthread.h>
#include <stdatomic.h>

static _Atomic int g_busy, g_cancel;
static AVAssetExportSession *g_export;  // guarded by g_exportLock
static pthread_mutex_t g_exportLock = PTHREAD_MUTEX_INITIALIZER;

static AVURLAsset *asset_at(NSString *path) {
    return [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
}

int bs_record_probe(const uint8_t *path, size_t np, double *out, size_t n) {
    @autoreleasepool {
        if (n < 5) return bs_record_fail(@"probe needs five numbers");
        AVURLAsset *a = asset_at(bs_record_string(path, np));
        AVAssetTrack *v = [a tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (!v) return bs_record_fail(@"This file is not a video that can be read");
        CGSize s = CGSizeApplyAffineTransform(v.naturalSize, v.preferredTransform);
        out[0] = CMTimeGetSeconds(a.duration);
        out[1] = fabs(s.width); out[2] = fabs(s.height);
        out[3] = v.nominalFrameRate;
        out[4] = [a tracksWithMediaType:AVMediaTypeAudio].count;
        return isfinite(out[0]) && out[0] > 0 ? 0 : bs_record_fail(@"The video has no duration");
    }
}

int bs_record_poster(const uint8_t *path, size_t np, const uint8_t *outp, size_t no, double at, uint32_t max_width) {
    @autoreleasepool {
        AVAssetImageGenerator *g = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset_at(bs_record_string(path, np))];
        g.appliesPreferredTrackTransform = YES;
        g.requestedTimeToleranceBefore = g.requestedTimeToleranceAfter = kCMTimeZero;
        if (max_width) g.maximumSize = CGSizeMake(max_width, 0);
        NSError *e = nil;
        CGImageRef i = [g copyCGImageAtTime:CMTimeMakeWithSeconds(at, 48000) actualTime:NULL error:&e];
        if (!i) return bs_record_fail(e.localizedDescription ?: @"The video has no frame at this time");
        NSURL *url = [NSURL fileURLWithPath:bs_record_string(outp, no)];
        CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
        BOOL ok = NO;
        if (d) { CGImageDestinationAddImage(d, i, NULL); ok = CGImageDestinationFinalize(d); CFRelease(d); }
        CGImageRelease(i);
        return ok ? 0 : bs_record_fail(@"The picture file cannot be written");
    }
}

static int claim(NSString *in, NSString *out) {
    if (![NSFileManager.defaultManager fileExistsAtPath:in]) return bs_record_fail(@"The video file is not there");
    if ([NSFileManager.defaultManager fileExistsAtPath:out]) return bs_record_fail(@"A file with this name exists already");
    int no = 0;
    if (!atomic_compare_exchange_strong(&g_busy, &no, 1)) return bs_record_fail(@"An export runs already");
    atomic_store(&g_cancel, 0);
    return 0;
}

int bs_record_cancel_export(void) {
    if (!atomic_load(&g_busy)) return bs_record_fail(@"No export runs");
    atomic_store(&g_cancel, 1);
    pthread_mutex_lock(&g_exportLock);
    [g_export cancelExport];
    pthread_mutex_unlock(&g_exportLock);
    return 0;
}

// ---- trim ----

int bs_record_trim(const uint8_t *path, size_t np, const uint8_t *outp, size_t no, double start, double end) {
    NSString *in = bs_record_string(path, np), *out = bs_record_string(outp, no);
    if (claim(in, out) != 0) return -1;
    AVURLAsset *a = asset_at(in);
    // A cut at the start can be between key frames, so it encodes again. A cut at the end only copies.
    NSString *preset = AVAssetExportPresetPassthrough;
    if (start > 0.001) {
        AVAssetTrack *v = [a tracksWithMediaType:AVMediaTypeVideo].firstObject;
        CMFormatDescriptionRef d = (__bridge CMFormatDescriptionRef)v.formatDescriptions.firstObject;
        preset = d && CMFormatDescriptionGetMediaSubType(d) == kCMVideoCodecType_HEVC ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality;
    }
    AVAssetExportSession *s = [AVAssetExportSession exportSessionWithAsset:a presetName:preset];
    if (!s) { atomic_store(&g_busy, 0); return bs_record_fail(@"This video cannot be trimmed"); }
    s.outputURL = [NSURL fileURLWithPath:out];
    s.outputFileType = AVFileTypeMPEG4;
    s.timeRange = CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(start, 48000), CMTimeMakeWithSeconds(end, 48000));
    pthread_mutex_lock(&g_exportLock); g_export = s; pthread_mutex_unlock(&g_exportLock);
    [s exportAsynchronouslyWithCompletionHandler:^{
        pthread_mutex_lock(&g_exportLock); g_export = nil; pthread_mutex_unlock(&g_exportLock);
        BOOL ok = s.status == AVAssetExportSessionStatusCompleted;
        NSString *why = s.status == AVAssetExportSessionStatusCancelled ? @"cancelled" : s.error.localizedDescription ?: @"The trim did not complete";
        if (!ok) [NSFileManager.defaultManager removeItemAtPath:out error:nil];
        double ms = ok ? CMTimeGetSeconds(asset_at(out).duration) * 1000 : 0;
        atomic_store(&g_busy, 0);
        if (ok) bs_post("trim.done", [NSString stringWithFormat:@"%@\t%lld", out, llround(ms)].UTF8String);
        else bs_post("trim.error", why.UTF8String);
    }];
    return 0;
}

// ---- GIF ----

// Returns nil, or an error message. Each GIF frame shows the last video frame at or before its time.
static NSString *write_gif(NSString *in, NSString *part, NSData *timeData, NSData *delayData, uint32_t maxWidth, uint32_t loops) {
    const double *times = timeData.bytes; const uint32_t *delays = delayData.bytes;
    size_t count = timeData.length / sizeof(double);
    AVURLAsset *a = asset_at(in);
    AVAssetTrack *v = [a tracksWithMediaType:AVMediaTypeVideo].firstObject;
    NSError *e = nil;
    AVAssetReader *r = v ? [AVAssetReader assetReaderWithAsset:a error:&e] : nil;
    if (!r) return e.localizedDescription ?: @"The video cannot be read";
    // TODO: a video with a rotation from another app is not turned. Our own videos have none.
    AVAssetReaderTrackOutput *o = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:v outputSettings:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}];
    o.alwaysCopiesSampleData = NO;
    [r addOutput:o];
    double from = MAX(times[0] - 2, 0);
    r.timeRange = CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(from, 48000), CMTimeMakeWithSeconds(times[count - 1] + 1, 48000));
    if (![r startReading]) return r.error.localizedDescription ?: @"The video cannot be read";

    int sw = (int)v.naturalSize.width, sh = (int)v.naturalSize.height;
    int w = MIN(sw, (int)maxWidth), h = MAX((int)lround((double)sh * w / sw), 1);
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, (size_t)w * 4, rgb, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(rgb);
    BSGif *g = c ? bs_record_gif_open(part.fileSystemRepresentation, w, h, (int)loops) : NULL;
    if (!g) { if (c) CGContextRelease(c); return @"The GIF file cannot be made"; }
    CGContextSetInterpolationQuality(c, kCGInterpolationHigh);

    NSString *bad = nil;
    CMSampleBufferRef now = [o copyNextSampleBuffer], next = now ? [o copyNextSampleBuffer] : NULL;
    if (!now) bad = r.error.localizedDescription ?: @"The video has no frames in this range";
    BOOL fresh = YES;
    int shown = -1;
    for (size_t i = 0; i < count && !bad; i++) @autoreleasepool {
        if (atomic_load(&g_cancel)) { bad = @"cancelled"; break; }
        while (next && (!CMSampleBufferGetImageBuffer(next) || CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(next)) <= times[i] + 0.0005)) {
            if (CMSampleBufferGetImageBuffer(next)) { CFRelease(now); now = next; fresh = YES; } else CFRelease(next);
            next = [o copyNextSampleBuffer];
        }
        if (fresh) {
            CVPixelBufferRef b = CMSampleBufferGetImageBuffer(now);
            CGImageRef image = b ? bs_record_image(b) : NULL;
            if (image) { CGContextDrawImage(c, CGRectMake(0, 0, w, h), image); CGImageRelease(image); }
            fresh = NO;
        }
        if (bs_record_gif_frame(g, CGBitmapContextGetData(c), (int)delays[i]) != 0) bad = @"The GIF file cannot be written";
        int percent = (int)((i + 1) * 100 / count);
        if (percent != shown) { shown = percent; bs_post("gif.progress", [NSString stringWithFormat:@"%d", percent].UTF8String); }
    }
    if (!bad && r.status == AVAssetReaderStatusFailed) bad = r.error.localizedDescription ?: @"The video cannot be read";
    if (now) CFRelease(now);
    if (next) CFRelease(next);
    [r cancelReading];
    CGContextRelease(c);
    if (bs_record_gif_close(g) != 0 && !bad) bad = @"The GIF file cannot be written";
    return bad;
}

int bs_record_export_gif(const uint8_t *path, size_t np, const uint8_t *outp, size_t no, const double *times, size_t nt,
                         const uint32_t *delays, size_t nd, uint32_t max_width, uint32_t loops) {
    if (nt == 0 || nt != nd) return bs_record_fail(@"The GIF has no frames");
    NSString *in = bs_record_string(path, np), *out = bs_record_string(outp, no);
    if (claim(in, out) != 0) return -1;
    NSData *t = [NSData dataWithBytes:times length:nt * sizeof(double)], *d = [NSData dataWithBytes:delays length:nd * sizeof(uint32_t)];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *part = [out stringByAppendingString:@".part"];
        NSString *bad = write_gif(in, part, t, d, max_width, loops);
        NSError *e = nil;
        if (!bad && ![NSFileManager.defaultManager moveItemAtPath:part toPath:out error:&e]) bad = e.localizedDescription ?: @"The GIF file cannot be written";
        if (bad) [NSFileManager.defaultManager removeItemAtPath:part error:nil];
        atomic_store(&g_busy, 0);
        if (bad) bs_post("gif.error", bad.UTF8String); else bs_post("gif.done", out.UTF8String);
    });
    return 0;
}
