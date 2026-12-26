// Draws the camera picture, the pointer halo, click ripples and key names.
#import "bs_record_objc.h"

static CGColorSpaceRef srgb(void) {
    static CGColorSpaceRef s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); });
    return s;
}

static void set_color(CGContextRef c, int64_t rgb, double alpha, BOOL stroke) {
    CGFloat v[4] = {(rgb >> 16 & 255) / 255.0, (rgb >> 8 & 255) / 255.0, (rgb & 255) / 255.0, alpha};
    if (stroke) { CGContextSetStrokeColorSpace(c, srgb()); CGContextSetStrokeColor(c, v); }
    else { CGContextSetFillColorSpace(c, srgb()); CGContextSetFillColor(c, v); }
}

static CGContextRef raw_context(CVPixelBufferRef b) CF_RETURNS_RETAINED {
    return CGBitmapContextCreate(CVPixelBufferGetBaseAddress(b), CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b), 8,
                                 CVPixelBufferGetBytesPerRow(b), srgb(), kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
}

CGContextRef bs_record_context(CVPixelBufferRef b) {
    CGContextRef c = raw_context(b);
    if (!c) return NULL;
    CGContextTranslateCTM(c, 0, CVPixelBufferGetHeight(b));
    CGContextScaleCTM(c, 1, -1);
    CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
    return c;
}

CGImageRef bs_record_image(CVPixelBufferRef b) {
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CGContextRef c = raw_context(b);
    CGImageRef i = c ? CGBitmapContextCreateImage(c) : NULL;
    // The image can share memory with the buffer until a write, so force a copy.
    CGImageRef copy = NULL;
    if (i) {
        CFDataRef d = CGDataProviderCopyData(CGImageGetDataProvider(i));
        CGDataProviderRef p = CGDataProviderCreateWithCFData(d);
        copy = CGImageCreate(CGImageGetWidth(i), CGImageGetHeight(i), 8, 32, CGImageGetBytesPerRow(i), srgb(),
                             kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, p, NULL, true, kCGRenderingIntentDefault);
        CGDataProviderRelease(p); CFRelease(d); CGImageRelease(i);
    }
    if (c) CGContextRelease(c);
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    return copy;
}

void bs_record_draw_image(CGContextRef c, CGImageRef image, CGRect to) {
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, to.origin.x, to.origin.y + to.size.height);
    CGContextScaleCTM(c, 1, -1);
    CGContextDrawImage(c, CGRectMake(0, 0, to.size.width, to.size.height), image);
    CGContextRestoreGState(c);
}

static void cam_path(CGContextRef c, CGRect r, const BSRecordOpts *o) {
    double radius = o->cam_shape == 1 ? r.size.height * 0.14 : r.size.height / 2;
    radius = fmin(radius, fmin(r.size.width, r.size.height) / 2);
    CGPathRef p = CGPathCreateWithRoundedRect(r, radius, radius, NULL);
    CGContextAddPath(c, p);
    CGPathRelease(p);
}

void bs_record_draw_cam(CGContextRef c, CGRect r, CGImageRef image, const BSRecordOpts *o, double scale) {
    if (!image) return;
    double border = fmin(o->cam_border * scale, r.size.height / 4);
    if (border > 0) { set_color(c, o->cam_border_color, 1, NO); cam_path(c, r, o); CGContextFillPath(c); }
    CGRect in = CGRectInset(r, border, border);
    double iw = CGImageGetWidth(image), ih = CGImageGetHeight(image);
    double k = fmax(in.size.width / iw, in.size.height / ih); // fills the shape and cuts the rest
    CGRect to = CGRectMake(CGRectGetMidX(in) - iw * k / 2, CGRectGetMidY(in) - ih * k / 2, iw * k, ih * k);
    CGContextSaveGState(c);
    cam_path(c, in, o);
    CGContextClip(c);
    if (o->cam_mirror) {
        CGContextTranslateCTM(c, 2 * CGRectGetMidX(in), 0);
        CGContextScaleCTM(c, -1, 1);
    }
    bs_record_draw_image(c, image, to);
    CGContextRestoreGState(c);
}

static CGRect around(CGPoint p, double r) { return CGRectMake(p.x - r, p.y - r, 2 * r, 2 * r); }

void bs_record_draw_halo(CGContextRef c, CGPoint at, const BSRecordOpts *o, double scale) {
    double r = o->halo_radius * scale;
    set_color(c, o->halo_color, 0.35, NO);
    CGContextFillEllipseInRect(c, around(at, r));
    set_color(c, o->halo_color, 0.8, YES);
    CGContextSetLineWidth(c, 1.5 * scale);
    CGContextStrokeEllipseInRect(c, around(at, r));
}

void bs_record_draw_ripple(CGContextRef c, CGPoint at, int button, double age_ms, const BSRecordOpts *o, double scale) {
    double v[2];
    bs_record_ripple(age_ms, o->ripple_ms, o->ripple_radius * scale, v, 2);
    if (v[1] <= 0) return;
    int64_t color = button == 1 ? o->right_color : o->left_color;
    set_color(c, color, v[1] * 0.35, NO);
    CGContextFillEllipseInRect(c, around(at, v[0]));
    set_color(c, color, v[1], YES);
    CGContextSetLineWidth(c, 3 * scale);
    CGContextStrokeEllipseInRect(c, around(at, v[0]));
}

void bs_record_draw_keys(CGContextRef c, NSString *text, double w, double h, double alpha, double scale) {
    NSDictionary *look = @{NSFontAttributeName: [NSFont systemFontOfSize:22 * scale weight:NSFontWeightSemibold],
                           NSForegroundColorAttributeName: [NSColor colorWithSRGBRed:1 green:1 blue:1 alpha:alpha]};
    NSSize size = [text sizeWithAttributes:look];
    double pad = 14 * scale;
    CGRect box = CGRectMake((w - size.width) / 2 - pad, h - 48 * scale - size.height - pad, size.width + 2 * pad, size.height + pad);
    set_color(c, 0x17181C, 0.78 * alpha, NO);
    CGPathRef p = CGPathCreateWithRoundedRect(box, fmin(10 * scale, box.size.height / 2), fmin(10 * scale, box.size.height / 2), NULL);
    CGContextAddPath(c, p);
    CGContextFillPath(c);
    CGPathRelease(p);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:YES];
    [text drawAtPoint:NSMakePoint(box.origin.x + pad, box.origin.y + pad / 2) withAttributes:look];
    [NSGraphicsContext restoreGraphicsState];
}
