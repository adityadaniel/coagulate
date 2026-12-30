// Composes a picture on a background: a colour, a gradient, a picture, or a blurred copy of the picture.
// The picture sits on a rounded card with an optional inset and a soft shadow. All pixels are straight-alpha
// RGBA8 in sRGB. `out` holds ow * oh * 4 bytes.
#import <Accelerate/Accelerate.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

enum { BS_OK = 0, BS_SIZE = -5, BS_ENCODE = -3 };

static CGImageRef straight_image(const uint8_t *px, size_t len, uint32_t w, uint32_t h) {
    if (!px || w < 1 || h < 1 || len < (size_t)w * h * 4) return NULL;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef data = CGDataProviderCreateWithData(NULL, px, (size_t)w * h * 4, NULL);
    CGImageRef img = CGImageCreate(w, h, 8, 32, (size_t)w * 4, srgb,
                                   (CGBitmapInfo)kCGImageAlphaLast, data, NULL, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(data);
    CGColorSpaceRelease(srgb);
    return img;
}

// Draws `img` to fill the `cw` by `ch` area, keeping its shape and cutting the outer parts.
static void draw_cover(CGContextRef ctx, CGImageRef img, double cw, double ch) {
    double iw = (double)CGImageGetWidth(img), ih = (double)CGImageGetHeight(img);
    if (iw < 1.0 || ih < 1.0) return;
    double k = fmax(cw / iw, ch / ih);
    double dw = iw * k, dh = ih * k;
    CGContextDrawImage(ctx, CGRectMake((cw - dw) / 2.0, (ch - dh) / 2.0, dw, dh), img);
}

// A soft blurred copy of `src` fills the context. The blur runs on a small copy, which is fast and smooth.
static void draw_blur(CGContextRef ctx, CGImageRef src, double ow, double oh, double strength) {
    double max_side = 96.0;
    double k = max_side / fmax(ow, oh);
    uint32_t bw = (uint32_t)fmax(round(ow * k), 8.0);
    uint32_t bh = (uint32_t)fmax(round(oh * k), 8.0);
    if (bw > 256) bw = 256;
    if (bh > 256) bh = 256;
    size_t bytes = (size_t)bw * bh * 4;
    uint8_t *buf = calloc(bytes, 1);
    if (!buf) return;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef small = CGBitmapContextCreate(buf, bw, bh, 8, (size_t)bw * 4, srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (small) {
        CGContextSetInterpolationQuality(small, kCGInterpolationHigh);
        draw_cover(small, src, bw, bh);
        CGContextRelease(small);
        uint8_t *tmp = malloc(bytes);
        if (tmp) {
            vImage_Buffer a = { buf, bh, bw, (size_t)bw * 4 };
            vImage_Buffer b = { tmp, bh, bw, (size_t)bw * 4 };
            uint32_t r = (uint32_t)fmax(2.0, 1.0 + strength * 6.0);
            uint32_t kern = 2 * r + 1;
            vImageBoxConvolve_ARGB8888(&a, &b, NULL, 0, 0, kern, kern, NULL, kvImageEdgeExtend);
            vImageBoxConvolve_ARGB8888(&b, &a, NULL, 0, 0, kern, kern, NULL, kvImageEdgeExtend);
            free(tmp);
            CGDataProviderRef d = CGDataProviderCreateWithData(NULL, buf, bytes, NULL);
            CGImageRef blurred = CGImageCreate(bw, bh, 8, 32, (size_t)bw * 4, srgb,
                                               (CGBitmapInfo)kCGImageAlphaPremultipliedLast, d, NULL, false, kCGRenderingIntentDefault);
            CGDataProviderRelease(d);
            if (blurred) {
                CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                draw_cover(ctx, blurred, ow, oh);
                CGImageRelease(blurred);
            }
        }
    }
    CGColorSpaceRelease(srgb);
    free(buf);
}

// kind: 0 colour (`rgb`), 1 gradient (`pic`), 2 picture (`pic`), 3 blurred source.
// nums: card_x, card_y, card_w, card_h, src_x, src_y, radius, shadow_blur, shadow_dy, shadow_alpha,
//       blur_strength, shadow_on. All in output pixels; positions start at the top-left corner.
int bs_raster_compose(uint8_t *out, size_t out_len, uint32_t ow, uint32_t oh,
                      const uint8_t *src, size_t src_len, uint32_t sw, uint32_t sh,
                      const uint8_t *pic, size_t pic_len, uint32_t pw, uint32_t ph,
                      int32_t kind, double rgb, const double *nums, size_t count) {
    @autoreleasepool {
        if (ow < 1 || oh < 1 || ow > 32768 || oh > 32768 || out_len < (size_t)ow * oh * 4) return BS_SIZE;
        if (count < 12 || !src || sw < 1 || sh < 1 || src_len < (size_t)sw * sh * 4) return BS_SIZE;
        double card_x = nums[0], card_y = nums[1], card_w = nums[2], card_h = nums[3];
        double src_x = nums[4], src_y = nums[5], radius = nums[6];
        double shadow_blur = nums[7], shadow_dy = nums[8], shadow_alpha = nums[9], blur_strength = nums[10];
        int shadow_on = nums[11] > 0.5;
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        uint8_t *pm = malloc((size_t)ow * oh * 4);
        if (!pm) { CGColorSpaceRelease(srgb); return BS_SIZE; }
        CGContextRef ctx = CGBitmapContextCreate(pm, ow, oh, 8, (size_t)ow * 4, srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        if (!ctx) { free(pm); CGColorSpaceRelease(srgb); return BS_ENCODE; }
        if (kind == 0) {
            uint32_t v = (uint32_t)rgb;
            CGFloat c[4] = { ((v >> 16) & 255) / 255.0, ((v >> 8) & 255) / 255.0, (v & 255) / 255.0, 1.0 };
            CGColorRef col = CGColorCreate(srgb, c);
            CGContextSetFillColorWithColor(ctx, col);
            CGContextFillRect(ctx, CGRectMake(0, 0, ow, oh));
            CGColorRelease(col);
        } else if (kind == 1 || kind == 2) {
            CGImageRef bg = straight_image(pic, pic_len, pw, ph);
            if (bg) {
                CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                draw_cover(ctx, bg, ow, oh);
                CGImageRelease(bg);
            }
        } else if (kind == 3) {
            CGImageRef s = straight_image(src, src_len, sw, sh);
            if (s) { draw_blur(ctx, s, ow, oh, blur_strength); CGImageRelease(s); }
        }
        CGImageRef s = straight_image(src, src_len, sw, sh);
        if (!s) { CGContextRelease(ctx); free(pm); CGColorSpaceRelease(srgb); return BS_ENCODE; }
        double cy = (double)oh - (card_y + card_h);
        CGRect card = CGRectMake(card_x, cy, card_w, card_h);
        double rr = fmin(radius, fmin(card_w, card_h) / 2.0);
        CGPathRef shape = rr > 0.01 ? CGPathCreateWithRoundedRect(card, rr, rr, NULL) : CGPathCreateWithRect(card, NULL);
        if (shadow_on && shadow_alpha > 0.0) {
            CGContextSaveGState(ctx);
            CGFloat ink[4] = { 0.0, 0.0, 0.0, shadow_alpha };
            CGColorRef col = CGColorCreate(srgb, ink);
            CGContextSetShadowWithColor(ctx, CGSizeMake(0.0, -shadow_dy), shadow_blur, col);
            CGColorRelease(col);
            CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, 1.0);
            CGContextAddPath(ctx, shape);
            CGContextFillPath(ctx);
            CGContextRestoreGState(ctx);
        }
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, shape);
        CGContextClip(ctx);
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextDrawImage(ctx, CGRectMake(src_x, (double)oh - src_y - (double)sh, (double)sw, (double)sh), s);
        CGContextRestoreGState(ctx);
        CGPathRelease(shape);
        CGImageRelease(s);
        CGContextRelease(ctx);
        vImage_Buffer a = { pm, oh, ow, (size_t)ow * 4 };
        vImage_Buffer b = { out, oh, ow, (size_t)ow * 4 };
        vImageUnpremultiplyData_RGBA8888(&a, &b, kvImageNoFlags);
        free(pm);
        CGColorSpaceRelease(srgb);
        return BS_OK;
    }
}

// The box of pixels with alpha above 8. `out`: x, y, w, h. The full picture when every pixel is clear.
int bs_raster_bounds(const uint8_t *rgba, size_t len, uint32_t w, uint32_t h, double *out, size_t cap) {
    if (cap < 4 || !rgba || w < 1 || h < 1 || len < (size_t)w * h * 4) return BS_SIZE;
    uint32_t x0 = w, y0 = h, x1 = 0, y1 = 0;
    for (uint32_t y = 0; y < h; y++) {
        const uint8_t *row = rgba + (size_t)y * w * 4;
        for (uint32_t x = 0; x < w; x++) {
            if (row[x * 4 + 3] > 8) {
                if (x < x0) x0 = x;
                if (x + 1 > x1) x1 = x + 1;
                if (y < y0) y0 = y;
                if (y + 1 > y1) y1 = y + 1;
            }
        }
    }
    if (x1 <= x0 || y1 <= y0) {
        out[0] = 0.0; out[1] = 0.0; out[2] = (double)w; out[3] = (double)h;
        return BS_OK;
    }
    out[0] = (double)x0; out[1] = (double)y0; out[2] = (double)(x1 - x0); out[3] = (double)(y1 - y0);
    return BS_OK;
}
