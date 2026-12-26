// The small recording controls and the live camera picture. Main thread only.
#import "bs_record_objc.h"

int bs_record_stop(void);
int bs_record_pause(int on);
int bs_record_state(void);

CGRect bs_record_flip(CGRect r) {
    double high = NSScreen.screens.firstObject.frame.size.height;
    return CGRectMake(r.origin.x, high - r.origin.y - r.size.height, r.size.width, r.size.height);
}

static NSPanel *floating_panel(NSRect frame) {
    NSPanel *p = [[NSPanel alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                              backing:NSBackingStoreBuffered defer:NO];
    p.level = NSStatusWindowLevel;
    p.opaque = NO;
    p.backgroundColor = NSColor.clearColor;
    p.hasShadow = YES;
    p.hidesOnDeactivate = NO;
    p.releasedWhenClosed = NO;
    p.movableByWindowBackground = YES;
    p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
    return p;
}

// ---- controls ----

@interface BSRecordBar : NSView
@property BOOL paused;
@end
@implementation BSRecordBar
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    [[NSColor colorWithSRGBRed:0.09 green:0.095 blue:0.11 alpha:0.96] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:12 yRadius:12] fill];
    [(self.paused ? [NSColor colorWithSRGBRed:0.95 green:0.72 blue:0.25 alpha:1] : [NSColor colorWithSRGBRed:0.93 green:0.24 blue:0.27 alpha:1]) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(14, NSMidY(self.bounds) - 5, 10, 10)] fill];
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }
@end

@interface BSRecordButton : NSButton
@end
@implementation BSRecordButton
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }
@end

@implementation BSRecordControls { BSRecordBar *_bar; }

- (NSButton *)button:(NSString *)symbol name:(NSString *)name action:(SEL)action x:(double)x {
    NSButton *b = [[BSRecordButton alloc] initWithFrame:NSMakeRect(x, 6, 32, 32)];
    b.bordered = NO;
    b.imagePosition = NSImageOnly;
    b.contentTintColor = NSColor.whiteColor;
    b.target = self;
    b.action = action;
    [self symbol:symbol name:name on:b];
    [_bar addSubview:b];
    return b;
}
- (void)symbol:(NSString *)symbol name:(NSString *)name on:(NSButton *)b {
    b.image = [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:name]
        imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightSemibold]];
    b.toolTip = name;
    b.accessibilityLabel = name;
}

- (instancetype)initNear:(CGRect)screenRect {
    if (!(self = [super init])) return nil;
    NSSize size = NSMakeSize(186, 44);
    NSRect over = bs_record_flip(screenRect);
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *s in NSScreen.screens) if (NSPointInRect(NSMakePoint(NSMidX(over), NSMidY(over)), s.frame)) screen = s;
    NSRect room = screen.visibleFrame;
    double x = MIN(MAX(NSMidX(over) - size.width / 2, NSMinX(room) + 8), NSMaxX(room) - size.width - 8);
    double y = NSMinY(over) - size.height - 12; // below the recorded part when there is room
    if (y < NSMinY(room) + 8) y = NSMinY(room) + 16;
    _panel = floating_panel(NSMakeRect(x, y, size.width, size.height));
    _bar = [[BSRecordBar alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    _panel.contentView = _bar;
    _time = [NSTextField labelWithString:@"0:00"];
    _time.font = [NSFont monospacedDigitSystemFontOfSize:15 weight:NSFontWeightMedium];
    _time.textColor = NSColor.whiteColor;
    _time.frame = NSMakeRect(32, 12, 70, 20);
    [_bar addSubview:_time];
    _pause = [self button:@"pause.fill" name:@"Pause" action:@selector(togglePause:) x:106];
    _stop = [self button:@"stop.fill" name:@"Stop" action:@selector(stopNow:) x:144];
    return self;
}
- (void)togglePause:(id)s { (void)s; bs_record_pause(bs_record_state() == 3 ? 0 : 1); }
- (void)stopNow:(id)s { (void)s; bs_record_stop(); }

- (void)showMs:(int64_t)ms paused:(BOOL)paused {
    int64_t s = ms / 1000;
    _time.stringValue = s >= 3600 ? [NSString stringWithFormat:@"%lld:%02lld:%02lld", s / 3600, s / 60 % 60, s % 60]
                                  : [NSString stringWithFormat:@"%lld:%02lld", s / 60, s % 60];
    if (paused != _bar.paused) {
        _bar.paused = paused;
        _bar.needsDisplay = YES;
        [self symbol:paused ? @"play.fill" : @"pause.fill" name:paused ? @"Continue" : @"Pause" on:_pause];
    }
}
@end

// ---- camera preview ----

@implementation BSRecordCamView { NSPoint _grab; }
@synthesize image = _image;
- (BOOL)isFlipped { return YES; }
- (void)setImage:(CGImageRef)i { CGImageRetain(i); CGImageRelease(_image); _image = i; self.needsDisplay = YES; }
- (CGImageRef)image { return _image; }
- (void)dealloc { CGImageRelease(_image); }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    BSRecordOpts o = self.opts;
    CGContextRef c = NSGraphicsContext.currentContext.CGContext;
    if (_image) { bs_record_draw_cam(c, self.bounds, _image, &o, 1); return; }
    [[NSColor colorWithWhite:0.15 alpha:0.9] setFill]; // the camera has no picture yet
    double r = o.cam_shape == 1 ? self.bounds.size.height * 0.14 : self.bounds.size.height / 2;
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:r yRadius:r] fill];
}
- (void)mouseDown:(NSEvent *)e { _grab = e.locationInWindow; }
- (void)mouseDragged:(NSEvent *)e {
    (void)e;
    NSPoint p = NSEvent.mouseLocation;
    [self.window setFrameOrigin:NSMakePoint(p.x - _grab.x, p.y - _grab.y)];
}
- (void)mouseUp:(NSEvent *)e { (void)e; if (self.onDrop) self.onDrop(); }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }
@end

@implementation BSRecordPreview { BSRecordOpts _opts; }

- (instancetype)initWithOpts:(BSRecordOpts)o over:(CGRect)screenRect {
    if (!(self = [super init])) return nil;
    _panel = floating_panel(NSMakeRect(0, 0, 100, 100));
    _panel.movableByWindowBackground = NO; // the view moves it, so that it can go to a corner
    _view = [[BSRecordCamView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
    _panel.contentView = _view;
    __weak BSRecordPreview *me = self;
    _view.onDrop = ^{ [me snap]; };
    [self setOpts:o over:screenRect];
    return self;
}
- (void)setOpts:(BSRecordOpts)o over:(CGRect)screenRect {
    _opts = o; _over = screenRect; _view.opts = o;
    double r[4];
    bs_record_cam_rect(screenRect.size.width, screenRect.size.height, 1, &o, r, 4);
    [_panel setFrame:bs_record_flip(CGRectMake(screenRect.origin.x + r[0], screenRect.origin.y + r[1], r[2], r[3])) display:YES];
    _view.needsDisplay = YES;
}
- (void)setImage:(CGImageRef)image { _view.image = image; [_panel invalidateShadow]; }

// The end of a drag: the picture goes to the nearest corner, in the video also.
- (void)snap {
    CGRect f = bs_record_flip(_panel.frame);
    int corner = bs_record_nearest_corner(CGRectGetMidX(f) - _over.origin.x, CGRectGetMidY(f) - _over.origin.y, _over.size.width, _over.size.height);
    BSRecordOpts o = _opts;
    o.cam_corner = corner;
    [self setOpts:o over:_over];
    if (self.onCorner) self.onCorner(corner);
}
@end
