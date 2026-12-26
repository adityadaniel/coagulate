// Shared by the native files of this package. Not public.
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

extern void bs_post(const char *kind, const char *payload);

int bs_share_fail(NSString *message);                       // Keeps the text; returns -1.
NSString *bs_share_str(const uint8_t *p, size_t n);         // Never nil.
int64_t bs_share_text(NSString *s, uint8_t *out, size_t cap); // Copies when it fits; returns the length.
NSString *bs_share_escape(NSString *s);                     // \n, \t and \\ for event text.
void bs_share_post(NSString *kind, NSString *payload);
CGImageRef bs_share_load(NSString *path) CF_RETURNS_RETAINED;
CGImageRef bs_share_thumb(NSString *path, CGFloat max_px) CF_RETURNS_RETAINED;
int bs_share_ui_ready(void);                                // Main thread and NSApp, or -1.
CGFloat bs_share_flip(CGFloat y);                           // Quartz global y <-> Cocoa global y.
int bs_share_put_image(NSString *path, NSPasteboard *board);
int bs_share_put_file(NSString *path, NSPasteboard *board);

// Drags one file out of `view`.
@interface BSShareFileDrag : NSObject <NSDraggingSource>
+ (BOOL)startFrom:(NSView *)view event:(NSEvent *)event path:(NSString *)path image:(NSImage *)image
             done:(void (^)(BOOL copied))done;
@end
