// Reads and writes image files with ImageIO. Pixels are straight-alpha RGBA8 in sRGB.
#import <Accelerate/Accelerate.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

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
