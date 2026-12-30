// Reads and writes image files with ImageIO. Pixels are straight-alpha RGBA8 in sRGB.
#import <Accelerate/Accelerate.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <math.h>

enum { BS_OK = 0, BS_OPEN = -1, BS_DECODE = -2, BS_ENCODE = -3, BS_WRITE = -4, BS_SIZE = -5 };

static NSURL *file_url(const uint8_t *path, size_t n) {
    NSString *s = [[NSString alloc] initWithBytes:path length:n encoding:NSUTF8StringEncoding];
    return s.length ? [NSURL fileURLWithPath:s] : nil;
}

static CGImageSourceRef open_source(const uint8_t *path, size_t n) {
    NSURL *url = file_url(path, n);
    if (!url) return NULL;
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (src && CGImageSourceGetCount(src) == 0) { CFRelease(src); return NULL; }
    return src;
}

// out: width, height, dpi. Width and height are those of the upright picture.
int bs_raster_size(const uint8_t *path, size_t n, double *out, size_t cap) {
    @autoreleasepool {
        if (cap < 3) return BS_SIZE;
        NSURL *url = file_url(path, n);
        if (!url || ![NSFileManager.defaultManager isReadableFileAtPath:url.path]) return BS_OPEN;
        CGImageSourceRef src = open_source(path, n);
        if (!src) return BS_DECODE;
        NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
        CFRelease(src);
        double w = [p[(id)kCGImagePropertyPixelWidth] doubleValue];
        double h = [p[(id)kCGImagePropertyPixelHeight] doubleValue];
        if (w < 1 || h < 1) return BS_DECODE;
        int turn = [p[(id)kCGImagePropertyOrientation] intValue];
        double dpi = [p[(id)(turn >= 5 ? kCGImagePropertyDPIHeight : kCGImagePropertyDPIWidth)] doubleValue];
        out[0] = turn >= 5 ? h : w;
        out[1] = turn >= 5 ? w : h;
        out[2] = dpi > 0 ? dpi : 72;
        return BS_OK;
    }
}

// Copies the stored picture (sw x sh) to the upright picture for EXIF orientation 2 to 8.
static void turn_upright(const uint32_t *src, size_t sw, size_t sh, uint32_t *dst, int turn) {
    size_t dw = turn >= 5 ? sh : sw;
    for (size_t y = 0; y < sh; y++) {
        for (size_t x = 0; x < sw; x++) {
            size_t rx = sw - 1 - x, ry = sh - 1 - y, dx, dy;
            switch (turn) {
                case 2: dx = rx; dy = y; break;
                case 3: dx = rx; dy = ry; break;
                case 4: dx = x; dy = ry; break;
                case 5: dx = y; dy = x; break;
                case 6: dx = ry; dy = x; break;
                case 7: dx = ry; dy = rx; break;
                default: dx = y; dy = rx; break;
            }
            dst[dy * dw + dx] = src[y * sw + x];
        }
    }
}

static int read_pixels(CGImageRef img, uint8_t *out) {
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    vImage_CGImageFormat fmt = {
        .bitsPerComponent = 8, .bitsPerPixel = 32, .colorSpace = srgb,
        .bitmapInfo = (CGBitmapInfo)kCGImageAlphaLast | kCGBitmapByteOrderDefault,
        .renderingIntent = kCGRenderingIntentDefault,
    };
    // vImage keeps straight alpha, so a PNG that we wrote comes back with the same bytes.
    vImage_Buffer buf = { .data = out, .height = h, .width = w, .rowBytes = w * 4 };
    vImage_Error e = vImageBuffer_InitWithCGImage(&buf, &fmt, NULL, img, kvImageNoAllocate);
    int code = BS_OK;
    if (e != kvImageNoError) {
        memset(out, 0, w * h * 4);
        CGContextRef c = CGBitmapContextCreate(out, w, h, 8, w * 4, srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        if (c) {
            CGContextDrawImage(c, CGRectMake(0, 0, w, h), img);
            CGContextRelease(c);
            vImage_Buffer b = { .data = out, .height = h, .width = w, .rowBytes = w * 4 };
            vImageUnpremultiplyData_RGBA8888(&b, &b, kvImageNoFlags);
        } else {
            code = BS_DECODE;
        }
    }
    CGColorSpaceRelease(srgb);
    return code;
}

// buf must hold w * h * 4 bytes, with w and h from bs_raster_size.
int bs_raster_load(const uint8_t *path, size_t n, uint8_t *buf, size_t cap) {
    @autoreleasepool {
        CGImageSourceRef src = open_source(path, n);
        if (!src) return BS_DECODE;
        NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
        int turn = [p[(id)kCGImagePropertyOrientation] intValue];
        CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        CFRelease(src);
        if (!img) return BS_DECODE;
        size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
        int code = BS_OK;
        if (w * h * 4 != cap) {
            code = BS_SIZE;
        } else if (turn >= 2 && turn <= 8) {
            uint8_t *tmp = malloc(cap);
            code = tmp ? read_pixels(img, tmp) : BS_DECODE;
            if (code == BS_OK) turn_upright((const uint32_t *)tmp, w, h, (uint32_t *)buf, turn);
            free(tmp);
        } else {
            code = read_pixels(img, buf);
        }
        CGImageRelease(img);
        return code;
    }
}

// A window picture on a background picture, written as a PNG. The background fills the canvas (the middle
// part is kept), and the window is centered with rounded corners and, when `shadow` is not 0, a soft shadow.
// `pad` and `radius` are in points at 72 dpi; the DPI of the window picture gives the pixel scale.
// Returns BS_OPEN when the window file is missing, BS_DECODE when a picture cannot be read, BS_SIZE for a
// bad size, BS_ENCODE when the PNG cannot be made and BS_WRITE when the file cannot be written.
int bs_raster_frame(const uint8_t *window_path, size_t wn, const uint8_t *bg_path, size_t bn,
                    const uint8_t *out_path, size_t on, double pad, double radius, int32_t shadow) {
    @autoreleasepool {
        NSURL *wurl = file_url(window_path, wn), *burl = file_url(bg_path, bn), *ourl = file_url(out_path, on);
        if (!wurl) return BS_OPEN;
        if (!ourl) return BS_WRITE;
        if (![NSFileManager.defaultManager isReadableFileAtPath:wurl.path]) return BS_OPEN;
        if (!burl || ![NSFileManager.defaultManager isReadableFileAtPath:burl.path]) return BS_DECODE;
        CGImageSourceRef wsrc = open_source(window_path, wn);
        CGImageSourceRef bsrc = open_source(bg_path, bn);
        if (!wsrc || !bsrc) {
            if (wsrc) CFRelease(wsrc);
            if (bsrc) CFRelease(bsrc);
            return BS_DECODE;
        }
        NSDictionary *wp = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(wsrc, 0, NULL));
        NSDictionary *bp = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(bsrc, 0, NULL));
        double dpi = [wp[(id)kCGImagePropertyDPIWidth] doubleValue];
        double k = dpi > 0 ? dpi / 72.0 : 1.0;
        CGImageRef win = CGImageSourceCreateImageAtIndex(wsrc, 0, NULL);
        // A picture from a camera or a phone can have a rotation. Turn the background upright.
        size_t bw = [bp[(id)kCGImagePropertyPixelWidth] unsignedIntegerValue];
        size_t bh = [bp[(id)kCGImagePropertyPixelHeight] unsignedIntegerValue];
        size_t long_side = MAX(bw, bh);
        CGImageRef bg = long_side ? CGImageSourceCreateThumbnailAtIndex(bsrc, 0, (__bridge CFDictionaryRef)@{
            (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize: @(long_side),
        }) : NULL;
        if (!bg) bg = CGImageSourceCreateImageAtIndex(bsrc, 0, NULL);
        CFRelease(wsrc);
        CFRelease(bsrc);
        if (!win || !bg) {
            if (win) CGImageRelease(win);
            if (bg) CGImageRelease(bg);
            return BS_DECODE;
        }
        size_t ww = CGImageGetWidth(win), wh = CGImageGetHeight(win);
        bw = CGImageGetWidth(bg);
        bh = CGImageGetHeight(bg);
        double p = MAX(isfinite(pad) ? pad : 0, 0) * k;
        double r = MAX(isfinite(radius) ? radius : 0, 0) * k;
        size_t cw = ww + (size_t)llround(2 * p), ch = wh + (size_t)llround(2 * p);
        if (ww < 1 || wh < 1 || bw < 1 || bh < 1 || cw < 1 || ch < 1 || cw > 32768 || ch > 32768) {
            CGImageRelease(win);
            CGImageRelease(bg);
            return BS_SIZE;
        }
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(NULL, cw, ch, 8, 0, srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        if (!ctx) {
            CGColorSpaceRelease(srgb);
            CGImageRelease(win);
            CGImageRelease(bg);
            return BS_SIZE;
        }
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        // The background keeps its shape and fills the canvas; the outer parts are cut off.
        double cover = MAX((double)cw / bw, (double)ch / bh);
        double dw = bw * cover, dh = bh * cover;
        CGContextDrawImage(ctx, CGRectMake(((double)cw - dw) / 2, ((double)ch - dh) / 2, dw, dh), bg);
        CGRect wr = CGRectMake(p, p, ww, wh);
        double rr = MIN(r, MIN(ww, wh) / 2);
        CGPathRef shape = CGPathCreateWithRoundedRect(wr, rr, rr, NULL);
        if (shadow) {
            CGContextSaveGState(ctx);
            CGFloat parts[4] = {0, 0, 0, 0.35};
            CGColorRef ink = CGColorCreate(srgb, parts);
            CGContextSetShadowWithColor(ctx, CGSizeMake(0, -MAX(2.0, r * 0.6)), MAX(4.0, r * 2.2), ink);
            CGContextSetRGBFillColor(ctx, 0, 0, 0, 1);
            CGContextAddPath(ctx, shape);
            CGContextFillPath(ctx);
            CGColorRelease(ink);
            CGContextRestoreGState(ctx);
        }
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, shape);
        CGContextClip(ctx);
        CGContextDrawImage(ctx, wr, win);
        CGContextRestoreGState(ctx);
        CGPathRelease(shape);
        CGImageRelease(win);
        CGImageRelease(bg);
        CGImageRef out = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        CGColorSpaceRelease(srgb);
        if (!out) return BS_ENCODE;
        NSMutableData *bytes = [NSMutableData data];
        CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)bytes,
                                                                     (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
        bool ok = false;
        if (dst) {
            NSDictionary *opt = @{(id)kCGImagePropertyDPIWidth: @(72 * k), (id)kCGImagePropertyDPIHeight: @(72 * k)};
            CGImageDestinationAddImage(dst, out, (__bridge CFDictionaryRef)opt);
            ok = CGImageDestinationFinalize(dst);
            CFRelease(dst);
        }
        CGImageRelease(out);
        if (!ok) return BS_ENCODE;
        return [bytes writeToURL:ourl options:NSDataWritingAtomic error:nil] ? BS_OK : BS_WRITE;
    }
}

// kind: 0 PNG, 1 JPEG. The file is replaced only after a full encode.
int bs_raster_save(const uint8_t *path, size_t n, const uint8_t *rgba, size_t len, uint32_t w, uint32_t h,
                   double dpi, int32_t kind, double quality) {
    @autoreleasepool {
        NSURL *url = file_url(path, n);
        if (!url) return BS_WRITE;
        if (w == 0 || h == 0 || len != (size_t)w * h * 4) return BS_SIZE;
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGDataProviderRef data = CGDataProviderCreateWithData(NULL, rgba, len, NULL);
        CGImageRef img = CGImageCreate(w, h, 8, 32, (size_t)w * 4, srgb,
                                       (CGBitmapInfo)(kind == 1 ? kCGImageAlphaNoneSkipLast : kCGImageAlphaLast),
                                       data, NULL, false, kCGRenderingIntentDefault);
        CGDataProviderRelease(data);
        CGColorSpaceRelease(srgb);
        if (!img) return BS_ENCODE;
        NSMutableData *bytes = [NSMutableData data];
        NSString *type = kind == 1 ? UTTypeJPEG.identifier : UTTypePNG.identifier;
        CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)bytes,
                                                                     (__bridge CFStringRef)type, 1, NULL);
        bool ok = false;
        if (dst) {
            NSMutableDictionary *opt = [@{
                (id)kCGImagePropertyDPIWidth: @(dpi),
                (id)kCGImagePropertyDPIHeight: @(dpi),
            } mutableCopy];
            if (kind == 1) opt[(id)kCGImageDestinationLossyCompressionQuality] = @(quality);
            CGImageDestinationAddImage(dst, img, (__bridge CFDictionaryRef)opt);
            ok = CGImageDestinationFinalize(dst);
            CFRelease(dst);
        }
        CGImageRelease(img);
        if (!ok) return BS_ENCODE;
        return [bytes writeToURL:url options:NSDataWritingAtomic error:nil] ? BS_OK : BS_WRITE;
    }
}
