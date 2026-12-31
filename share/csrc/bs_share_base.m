// Errors, text and images.
#import "bs_share.h"
#import <ImageIO/ImageIO.h>

static _Thread_local char t_error[1024];

int bs_share_fail(NSString *message) {
    strlcpy(t_error, message.UTF8String ?: "Unknown failure", sizeof t_error);
    return -1;
}

NSString *bs_share_str(const uint8_t *p, size_t n) {
    if (!n) return @"";
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

int64_t bs_share_text(NSString *s, uint8_t *out, size_t cap) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if (d.length <= cap && d.length > 0) memcpy(out, d.bytes, d.length);
    return (int64_t)d.length;
}

int64_t bs_share_last_error(uint8_t *out, size_t cap) {
    @autoreleasepool { return bs_share_text(@(t_error), out, cap); }
}

NSString *bs_share_escape(NSString *s) {
    s = [s stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    s = [s stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    return [s stringByReplacingOccurrencesOfString:@"\t" withString:@"\\t"];
}

void bs_share_post(NSString *kind, NSString *payload) { bs_post(kind.UTF8String, payload.UTF8String); }

CGImageRef bs_share_load(NSString *path) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!src) return NULL;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    return img;
}

CGImageRef bs_share_thumb(NSString *path, CGFloat max_px) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!src) return NULL;
    NSDictionary *o = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                        (id)kCGImageSourceThumbnailMaxPixelSize: @(max_px)};
    CGImageRef img = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)o);
    CFRelease(src);
    return img;
}

int bs_share_ui_ready(void) {
    if (![NSThread isMainThread]) return bs_share_fail(@"This needs the main thread");
    [NSApplication sharedApplication];
    return 0;
}

CGFloat bs_share_flip(CGFloat y) { return NSMaxY(NSScreen.screens.firstObject.frame) - y; }
