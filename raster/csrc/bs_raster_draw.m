// Draws encoded shapes and text into a premultiplied RGBA8 sRGB buffer with CoreGraphics and CoreText.
// `render.blood` writes the numbers; keep the two in step.
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>

enum { OP_STROKE = 1, OP_FILL, OP_STROKE_RECT, OP_FILL_RECT, OP_STROKE_OVAL, OP_FILL_OVAL, OP_TEXT, OP_MULTIPLY, OP_BADGE_TEXT, OP_EMOJI };

typedef struct { const double *at, *end; const uint8_t *text; size_t text_len; bool bad; } Reader;

static double num(Reader *r) {
    if (r->at >= r->end) { r->bad = true; return 0; }
    return *r->at++;
}
static CGRect rect(Reader *r) {
    double x = num(r), y = num(r), w = num(r), h = num(r);
    return CGRectStandardize(CGRectMake(x, y, w, h));
}
static NSString *string(Reader *r) {
    size_t from = (size_t)num(r), len = (size_t)num(r);
    if (from > r->text_len || len > r->text_len - from) { r->bad = true; return @""; }
    return [[NSString alloc] initWithBytes:r->text + from length:len encoding:NSUTF8StringEncoding] ?: @"";
}

static CGColorRef make_color(CGColorSpaceRef space, double rgb, double opacity) {
    uint32_t v = (uint32_t)rgb;
    CGFloat c[4] = { ((v >> 16) & 255) / 255.0, ((v >> 8) & 255) / 255.0, (v & 255) / 255.0, opacity };
    return CGColorCreate(space, c);
}

static void set_color(CGContextRef c, CGColorSpaceRef space, double rgb, double opacity) {
    CGColorRef k = make_color(space, rgb, opacity);
    CGContextSetFillColorWithColor(c, k);
    CGContextSetStrokeColorWithColor(c, k);
    CGColorRelease(k);
}

static void add_points(CGContextRef c, Reader *r, size_t n) {
    CGContextBeginPath(c);
    for (size_t i = 0; i < n && !r->bad; i++) {
        double x = num(r), y = num(r);
        if (i == 0) CGContextMoveToPoint(c, x, y); else CGContextAddLineToPoint(c, x, y);
    }
}

static void add_round_rect(CGContextRef c, CGRect b, double radius) {
    double m = MIN(radius, MIN(b.size.width, b.size.height) / 2);
    CGContextBeginPath(c);
    if (m <= 0) { CGContextAddRect(c, b); return; }
    CGPathRef p = CGPathCreateWithRoundedRect(b, m, m, NULL);
    CGContextAddPath(c, p);
    CGPathRelease(p);
}

static CTLineRef make_line(NSString *s, double size, bool bold, CGColorRef color) {
    CTFontRef font = CTFontCreateUIFontForLanguage(bold ? kCTFontUIFontEmphasizedSystem : kCTFontUIFontSystem,
                                                   MAX(size, 1), NULL);
    NSMutableDictionary *a = [NSMutableDictionary dictionary];
    a[(id)kCTFontAttributeName] = (__bridge id)font;
    if (color) a[(id)kCTForegroundColorAttributeName] = (__bridge id)color;
    CFRelease(font);
    NSAttributedString *text = [[NSAttributedString alloc] initWithString:s attributes:a];
    return CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
}

static void draw_line(CGContextRef c, CTLineRef line, double x, double baseline) {
    CGContextSetTextMatrix(c, CGAffineTransformMakeScale(1, -1));
    CGContextSetTextPosition(c, x, baseline);
    CTLineDraw(line, c);
}

// The width of the widest line in pixels.
double bs_raster_measure(const uint8_t *text, size_t n, double font_size, int32_t bold) {
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:text length:n encoding:NSUTF8StringEncoding];
        double widest = 0;
        for (NSString *part in [s componentsSeparatedByString:@"\n"]) {
            CTLineRef line = make_line(part, font_size, bold != 0, NULL);
            widest = MAX(widest, CTLineGetTypographicBounds(line, NULL, NULL, NULL));
            CFRelease(line);
        }
        return widest;
    }
}

static void draw_text(CGContextRef c, CGColorSpaceRef space, Reader *r) {
    CGRect box = rect(r);
    double x = num(r), y = num(r);
    NSString *s = string(r);
    double size = num(r), step = num(r), rgb = num(r), back = num(r), radius = num(r), opacity = num(r);
    if (r->bad) return;
    // One layer, so that text and background fade as one.
    CGContextSaveGState(c);
    CGContextSetAlpha(c, opacity);
    bool layer = opacity < 1 && back >= 0;
    NSArray<NSString *> *parts = [s componentsSeparatedByString:@"\n"];
    if (layer) {
        // A layer as large as the picture is slow, so give it only the area of the text.
        double wide = 0;
        for (NSString *part in parts) {
            CTLineRef line = make_line(part, size, false, NULL);
            wide = MAX(wide, CTLineGetTypographicBounds(line, NULL, NULL, NULL));
            CFRelease(line);
        }
        CGRect ink = CGRectMake(x, y, wide, step * parts.count);
        CGContextBeginTransparencyLayerWithRect(c, CGRectUnion(box, CGRectInset(ink, -size * 2, -size * 2)), NULL);
    }
    if (back >= 0) {
        set_color(c, space, back, 1);
        add_round_rect(c, box, radius);
        CGContextFillPath(c);
    }
    CGColorRef ink = make_color(space, rgb, 1);
    for (NSUInteger i = 0; i < parts.count; i++) {
        CTLineRef line = make_line(parts[i], size, false, ink);
        CGFloat up = 0, down = 0;
        CTLineGetTypographicBounds(line, &up, &down, NULL);
        draw_line(c, line, x, y + step * i + (step - up - down) / 2 + up);
        CFRelease(line);
    }
    CGColorRelease(ink);
    if (layer) CGContextEndTransparencyLayer(c);
    CGContextRestoreGState(c);
}

// A badge: a filled circle with bold text in the visual center.
static void draw_badge(CGContextRef c, CGColorSpaceRef space, Reader *r) {
    double x = num(r), y = num(r), radius = num(r);
    NSString *s = string(r);
    double size = num(r), rgb = num(r), text_rgb = num(r), opacity = num(r);
    if (r->bad) return;
    CGContextSaveGState(c);
    CGContextSetAlpha(c, opacity);
    if (opacity < 1) {
        double reach = MAX(radius, size * (s.length + 1)) + 2;
        CGContextBeginTransparencyLayerWithRect(c, CGRectMake(x - reach, y - reach, reach * 2, reach * 2), NULL);
    }
    set_color(c, space, rgb, 1);
    CGContextFillEllipseInRect(c, CGRectMake(x - radius, y - radius, radius * 2, radius * 2));
    CGColorRef ink = make_color(space, text_rgb, 1);
    CTLineRef line = make_line(s, size, true, ink);
    CGRect g = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseGlyphPathBounds);
    draw_line(c, line, x - CGRectGetMidX(g), y + CGRectGetMidY(g));
    CFRelease(line);
    CGColorRelease(ink);
    if (opacity < 1) CGContextEndTransparencyLayer(c);
    CGContextRestoreGState(c);
}

static void draw_emoji(CGContextRef c, Reader *r) {
    CGRect box = rect(r);
    NSString *s = string(r);
    double opacity = num(r);
    if (r->bad || box.size.width <= 0 || box.size.height <= 0) return;
    // Measure at a fixed size, then scale the glyph into the box and keep its shape.
    double side = MIN(box.size.width, box.size.height);
    CTLineRef line = make_line(s, side, false, NULL);
    CGRect g = CTLineGetBoundsWithOptions(line, 0);
    CGRect ink = CTLineGetImageBounds(line, c);
    if (!CGRectIsNull(ink) && ink.size.width > 1 && ink.size.height > 1) {
        CGPoint pen = CGContextGetTextPosition(c);
        g = CGRectOffset(ink, -pen.x, -pen.y);
    }
    if (g.size.width > 0 && g.size.height > 0) {
        double k = MIN(box.size.width / g.size.width, box.size.height / g.size.height);
        CGContextSaveGState(c);
        CGContextSetAlpha(c, opacity);
        CGContextTranslateCTM(c, CGRectGetMidX(box), CGRectGetMidY(box));
        CGContextScaleCTM(c, k, -k);
        CGContextSetTextMatrix(c, CGAffineTransformIdentity);
        CGContextSetTextPosition(c, -CGRectGetMidX(g), -CGRectGetMidY(g));
        CTLineDraw(line, c);
        CGContextRestoreGState(c);
    }
    CFRelease(line);
}

// buf is changed in place. Returns 0, or -1 for bad numbers or no memory.
int bs_raster_draw(uint8_t *buf, size_t len, uint32_t w, uint32_t h, const double *nums, size_t count,
                   const uint8_t *text, size_t text_len) {
    @autoreleasepool {
        if (w == 0 || h == 0 || len != (size_t)w * h * 4) return -1;
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(buf, w, h, 8, (size_t)w * 4, space,
                                               (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        if (!c) { CGColorSpaceRelease(space); return -1; }
        CGContextTranslateCTM(c, 0, h);
        CGContextScaleCTM(c, 1, -1);
        CGContextSetShouldSmoothFonts(c, false);
        CGContextSetLineCap(c, kCGLineCapRound);
        CGContextSetLineJoin(c, kCGLineJoinRound);
        Reader r = { nums, nums + count, text, text_len, false };
        while (r.at < r.end && !r.bad) {
            int op = (int)num(&r);
            switch (op) {
                case OP_STROKE:
                case OP_FILL: {
                    size_t n = (size_t)num(&r);
                    double width = num(&r), rgb = num(&r), opacity = num(&r);
                    set_color(c, space, rgb, opacity);
                    CGContextSetLineWidth(c, width);
                    add_points(c, &r, n);
                    if (r.bad) break;
                    if (op == OP_FILL) { CGContextClosePath(c); CGContextFillPath(c); break; }
                    // CoreGraphics draws a dot only when the path has a segment.
                    if (n == 1) { CGPoint p = CGContextGetPathCurrentPoint(c); CGContextAddLineToPoint(c, p.x, p.y); }
                    CGContextStrokePath(c);
                    break;
                }
                case OP_STROKE_RECT:
                case OP_FILL_RECT: {
                    CGRect b = rect(&r);
                    double radius = num(&r), width = num(&r), rgb = num(&r), opacity = num(&r);
                    set_color(c, space, rgb, opacity);
                    CGContextSetLineWidth(c, width);
                    add_round_rect(c, b, radius);
                    if (op == OP_FILL_RECT) { CGContextFillPath(c); break; }
                    CGContextSaveGState(c);
                    if (radius <= 0) CGContextSetLineJoin(c, kCGLineJoinMiter);
                    CGContextStrokePath(c);
                    CGContextRestoreGState(c);
                    break;
                }
                case OP_STROKE_OVAL:
                case OP_FILL_OVAL: {
                    CGRect b = rect(&r);
                    double width = num(&r), rgb = num(&r), opacity = num(&r);
                    set_color(c, space, rgb, opacity);
                    CGContextSetLineWidth(c, width);
                    if (op == OP_FILL_OVAL) CGContextFillEllipseInRect(c, b); else CGContextStrokeEllipseInRect(c, b);
                    break;
                }
                case OP_MULTIPLY: {
                    CGRect b = rect(&r);
                    double rgb = num(&r), opacity = num(&r);
                    CGContextSaveGState(c);
                    CGContextSetBlendMode(c, kCGBlendModeMultiply);
                    set_color(c, space, rgb, opacity);
                    CGContextFillRect(c, b);
                    CGContextRestoreGState(c);
                    break;
                }
                case OP_TEXT: draw_text(c, space, &r); break;
                case OP_BADGE_TEXT: draw_badge(c, space, &r); break;
                case OP_EMOJI: draw_emoji(c, &r); break;
                default: r.bad = true;
            }
        }
        CGContextFlush(c);
        CGContextRelease(c);
        CGColorSpaceRelease(space);
        return r.bad ? -1 : 0;
    }
}
