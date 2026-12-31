// Internal types shared by the capture sources. Main thread only, unless a comment says otherwise.
#pragma once
#import <AppKit/AppKit.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <stdatomic.h>
#include "bs_capture_geom.h"

extern void bs_post(const char *kind, const char *payload); // from package native, any thread

// Must match capture.Mode.code() in Blood.
typedef NS_ENUM(int32_t, BSMode) {
    BSModeFullscreen = 0, BSModeAll, BSModeDisplay, BSModeArea, BSModeWindow, BSModeWindowId, BSModeRect,
    BSModeLasso, BSModeOcr, BSModeScroll, BSModePick
};

// Must match capture.NativeOptions in Blood.
typedef struct {
    double x, y, w, h;
    int32_t mode;
    uint32_t target;
    int32_t delay, cursor, shadow, loupe, crosshair, snap, adjust, hide_app, hide_icons, auto_scroll, max_frames;
} BSOptions;

@interface BSWindowInfo : NSObject
@property CGWindowID windowID;
@property pid_t pid;
@property NSInteger layer;
@property CGRect frame; // global points, top-left origin
@property(copy) NSString *app, *title;
@end

// One frozen display: RGBA8 sRGB pixels in rows of pw * 4 bytes.
@interface BSShot : NSObject
@property CGDirectDisplayID displayID;
@property CGRect frame; // global points, top-left origin
@property double scale;
@property size_t pw, ph;
@property NSMutableData *rgba;
@property NSMutableData *cursorRgba; // the same picture with the pointer, or nil
@end

// What the user chose in the overlay.
@interface BSPick : NSObject
@property BSShot *shot;
@property CGRect local;            // points in the display
@property CGWindowID windowID;     // 0 when the choice is not a window
@property NSArray<NSValue *> *points; // lasso corners in display points, or nil
@end

// --- shared state (bs_capture_api.m) ---
extern _Atomic int g_bs_active, g_bs_cancel;
extern BSOptions g_bs_opt;
extern NSString *g_bs_label, *g_bs_path; // mode name or purpose; output file or folder
void bs_capture_finish(NSString *kind, NSString *payload);        // any thread; ends the session, then posts
void bs_capture_fail(NSString *message);                          // any thread
void bs_capture_cancelled(void);                                  // any thread
void bs_capture_picked(BSPick *pick, BOOL headless);
void bs_capture_live(BSMode mode, CGDirectDisplayID display, CGRect global, CGWindowID window, NSArray<NSValue *> *points);
void bs_capture_hide_own(void);
void bs_capture_show_own(void);

// --- shots (bs_capture_shot.m). The *_sync functions block: call them off the main thread. ---
NSArray<BSWindowInfo *> *bs_capture_window_list(BOOL skip_own);
CGRect bs_capture_quartz_from_cocoa(NSRect r);
NSRect bs_capture_cocoa_from_quartz(CGRect r);
NSScreen *bs_capture_screen(CGDirectDisplayID display);
double bs_capture_scale(CGDirectDisplayID display);
CGDirectDisplayID bs_capture_display_at(CGPoint p);
void bs_capture_register_overlay(NSWindow *w, BOOL on); // excluded from every capture
NSSet<NSNumber *> *bs_capture_overlay_ids(void);
SCContentFilter *bs_capture_filter_sync(CGDirectDisplayID display, NSSet<NSNumber *> *skip, BOOL skip_own, BOOL hide_icons, NSError **err);
CGImageRef bs_capture_grab_filter_sync(SCContentFilter *filter, CGRect local, double scale, BOOL cursor, NSError **err) CF_RETURNS_RETAINED;
CGImageRef bs_capture_grab_rect_sync(CGDirectDisplayID display, CGRect local, BOOL cursor, NSSet<NSNumber *> *skip, BOOL skip_own, BOOL hide_icons, NSError **err) CF_RETURNS_RETAINED;
CGImageRef bs_capture_grab_window_sync(CGWindowID window, BOOL shadow, BOOL cursor, NSError **err) CF_RETURNS_RETAINED;
NSMutableData *bs_capture_rgba(CGImageRef image);
CGImageRef bs_capture_image(NSData *rgba, size_t w, size_t h) CF_RETURNS_RETAINED;
BOOL bs_capture_write_png(CGImageRef image, double scale, NSString *path, NSError **err);

// --- overlay (bs_capture_overlay.m) ---
@interface BSOverlay : NSObject
@property(readonly) NSArray *views;
- (instancetype)initWithShots:(NSArray<BSShot *> *)shots windows:(NSArray<BSWindowInfo *> *)windows headless:(BOOL)headless;
- (void)close;
- (void)down:(CGPoint)p view:(NSUInteger)i flags:(NSUInteger)flags clicks:(NSInteger)clicks;
- (void)drag:(CGPoint)p view:(NSUInteger)i flags:(NSUInteger)flags;
- (void)up:(CGPoint)p view:(NSUInteger)i flags:(NSUInteger)flags;
- (void)hover:(CGPoint)p view:(NSUInteger)i;
- (void)key:(unsigned short)code down:(BOOL)down flags:(NSUInteger)flags;
- (BOOL)picking;
- (CGImageRef)renderView:(NSUInteger)i CF_RETURNS_RETAINED; // a picture of the overlay, for tests
@end
extern BSOverlay *g_bs_overlay;
@interface BSPanel : NSPanel
@property BOOL key;
@end
BSPanel *bs_capture_panel(NSRect frame, BOOL can_key);

// --- countdown and scroll ---
void bs_capture_countdown(int seconds, CGDirectDisplayID display, void (^then)(void));
BOOL bs_capture_countdown_stop(void); // NO when no countdown runs
void bs_capture_esc(void (^on_esc)(void)); // nil removes the Esc hot key
void bs_capture_scroll(CGDirectDisplayID display, CGRect local);
BOOL bs_capture_scroll_stop(BOOL keep); // NO when no scroll capture runs
