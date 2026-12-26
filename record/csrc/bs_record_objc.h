// Shared Objective-C declarations of the `record` package.
#pragma once
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#include "bs_record.h"

// Remembers the message for `last_error` and returns -1.
int bs_record_fail(NSString *message);
NSString *bs_record_string(const uint8_t *p, size_t n);
static inline double bs_record_now(void) { return CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())); }

// ---- bs_record_draw.m ----
// All drawing contexts have a top-left origin, and one unit is one pixel.
CGContextRef bs_record_context(CVPixelBufferRef b) CF_RETURNS_RETAINED; // b must stay locked
CGImageRef bs_record_image(CVPixelBufferRef b) CF_RETURNS_RETAINED;     // copies the pixels
void bs_record_draw_image(CGContextRef c, CGImageRef image, CGRect to);
void bs_record_draw_cam(CGContextRef c, CGRect r, CGImageRef image, const BSRecordOpts *o, double scale);
void bs_record_draw_halo(CGContextRef c, CGPoint at, const BSRecordOpts *o, double scale);
void bs_record_draw_ripple(CGContextRef c, CGPoint at, int button, double age_ms, const BSRecordOpts *o, double scale);
void bs_record_draw_keys(CGContextRef c, NSString *text, double w, double h, double alpha, double scale);

// ---- bs_record_engine.m ----
// The compositor and the file writer. Use it on `queue` only. Times are host-clock seconds. The live
// recorder and the tests use the same methods.
@interface BSRecordEngine : NSObject
@property(readonly) dispatch_queue_t queue;
@property(readonly) int width, height;
@property(readonly) BOOL started, paused;
@property(readonly) int64_t frames, dropped;
@property BSRecordOpts opts;
- (instancetype)initWithOpts:(BSRecordOpts)o path:(NSString *)path width:(int)w height:(int)h live:(BOOL)live;
- (NSString *)open; // nil, or an error message
- (void)startAt:(double)t;
- (void)setBase:(CVPixelBufferRef)b content:(CGRect)content screen:(CGRect)screen;
- (void)setCam:(CGImageRef)image;
- (void)setCursor:(CGPoint)screenPoint;
- (void)click:(int)button at:(CGPoint)screenPoint time:(double)t; // button 0 left, 1 right
- (void)keys:(NSString *)text time:(double)t;
- (void)audio:(CMSampleBufferRef)s source:(int)source; // 0 system, 1 microphone
- (NSString *)tick:(double)t; // composes and writes the frame for t; nil, or an error message
- (void)pause:(BOOL)on at:(double)t;
- (double)videoTime:(double)t;
- (void)finishAt:(double)t done:(void (^)(NSString *error, double ms))done;
@end

// ---- bs_record_panels.m (main thread only) ----
@interface BSRecordCamView : NSView
@property CGImageRef image;
@property BSRecordOpts opts;
@property(copy) void (^onDrop)(void);
@end
@interface BSRecordControls : NSObject
@property(readonly) NSPanel *panel;
@property(readonly) NSTextField *time;
@property(readonly) NSButton *pause, *stop;
- (instancetype)initNear:(CGRect)screenRect; // global points, top-left origin
- (void)showMs:(int64_t)ms paused:(BOOL)paused;
@end
@interface BSRecordPreview : NSObject
@property(readonly) NSPanel *panel;
@property(readonly) BSRecordCamView *view;
@property(readonly) CGRect over;
@property(copy) void (^onCorner)(int corner);
- (instancetype)initWithOpts:(BSRecordOpts)o over:(CGRect)screenRect;
- (void)setOpts:(BSRecordOpts)o over:(CGRect)screenRect;
- (void)setImage:(CGImageRef)image;
- (void)snap; // moves the panel to the nearest corner
@end
CGRect bs_record_flip(CGRect r); // between Quartz (top-left) and AppKit (bottom-left) screen points
