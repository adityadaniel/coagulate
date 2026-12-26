// The quick-access panels and the pins. All of this runs on the main thread.
#import "bs_share.h"
#import <QuartzCore/QuartzCore.h>
#import <QuickLookThumbnailing/QuickLookThumbnailing.h>

static BOOL calm(void) { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion; }

@interface BSSharePanel : NSPanel
@end
@implementation BSSharePanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

static BSSharePanel *make_panel(NSRect r, NSWindowLevel level) {
    BSSharePanel *p = [[BSSharePanel alloc] initWithContentRect:r styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                              backing:NSBackingStoreBuffered defer:NO];
    p.releasedWhenClosed = NO;
    p.level = level;
    p.hidesOnDeactivate = NO;
    p.opaque = NO;
    p.backgroundColor = NSColor.clearColor;
    p.hasShadow = YES;
    p.animationBehavior = NSWindowAnimationBehaviorNone;
    p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    return p;
}

static NSScreen *pointer_screen(void) {
    for (NSScreen *s in NSScreen.screens)
        if (NSPointInRect(NSEvent.mouseLocation, s.frame)) return s;
    return NSScreen.mainScreen ?: NSScreen.screens.firstObject;
}

static NSButton *icon_button(NSString *symbol, NSString *label, CGFloat size, id target, SEL action) {
    NSImage *img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:label];
    img = [img imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightMedium]];
    NSButton *b = [NSButton buttonWithImage:img ?: [NSImage new] target:target action:action];
    b.bordered = NO;
    b.toolTip = label;
    b.accessibilityLabel = label;
    return b;
}

// Quick access

#define PAD 10.0
#define ROW 30.0
#define GAP 12.0

@class BSShareQuick;
static NSMutableArray<BSShareQuick *> *g_quick;
static int g_next_id = 1;

@interface BSShareThumb : NSView
@property(weak) BSShareQuick *owner;
@property(strong) NSImage *image;
@end

@interface BSShareQuick : NSObject
@property int ident, corner;
@property(copy) NSString *path;
@property(strong) BSSharePanel *panel;
@property(strong) BSShareThumb *thumb;
@property(strong) NSTimer *timer;
@property double dismiss;
@property(strong) NSScreen *screen;
- (void)act:(NSString *)action;
- (void)hold;
- (void)resume;
@end

static NSArray<NSArray<NSString *> *> *quick_actions(void) {
    return @[@[@"copy", @"doc.on.doc", @"Copy"], @[@"save", @"square.and.arrow.down", @"Save"],
             @[@"edit", @"pencil.tip", @"Edit"], @[@"pin", @"pin", @"Pin to screen"],
             @[@"upload", @"link", @"Upload and copy link"], @[@"ocr", @"text.viewfinder", @"Copy text"],
             @[@"close", @"xmark", @"Close"]];
}

static void quick_layout(void) {
    // The oldest panel stays at the corner; new panels go on the free side.
    NSMutableDictionary<NSString *, NSNumber *> *used = [NSMutableDictionary dictionary];
    for (BSShareQuick *q in g_quick) {
        NSRect area = q.screen.visibleFrame;
        NSString *key = [NSString stringWithFormat:@"%d %@", q.corner, NSStringFromRect(area)];
        CGFloat at = used[key].doubleValue + GAP;
        NSSize s = q.panel.frame.size;
        BOOL right = q.corner & 1, top = q.corner & 2;
        NSPoint o = NSMakePoint(right ? NSMaxX(area) - s.width - GAP : NSMinX(area) + GAP,
                                top ? NSMaxY(area) - s.height - at : NSMinY(area) + at);
        used[key] = @(at + s.height);
        [q.panel setFrameOrigin:o];
    }
}

static void quick_remove(BSShareQuick *q) {
    if (![g_quick containsObject:q]) return;
    [q.timer invalidate];
    q.timer = nil;
    [g_quick removeObject:q];
    [q.panel orderOut:nil];
    [q.panel close];
    quick_layout();
}

@implementation BSShareThumb {
    NSPoint _down;
    BOOL _armed;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)isAccessibilityElement { return YES; }
- (NSString *)accessibilityRole { return NSAccessibilityImageRole; }
- (NSString *)accessibilityLabel { return @"Capture. Drag it to another app."; }
- (void)drawRect:(NSRect)dirty {
    NSSize s = self.image.size;
    if (s.width < 1 || s.height < 1) return;
    CGFloat k = MIN(NSWidth(self.bounds) / s.width, NSHeight(self.bounds) / s.height);
    NSRect r = NSMakeRect((NSWidth(self.bounds) - s.width * k) / 2, (NSHeight(self.bounds) - s.height * k) / 2, s.width * k, s.height * k);
    [NSGraphicsContext saveGraphicsState];
    [[NSBezierPath bezierPathWithRoundedRect:r xRadius:5 yRadius:5] addClip];
    [self.image drawInRect:r fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES
                     hints:@{NSImageHintInterpolation: @(NSImageInterpolationHigh)}];
    [NSGraphicsContext restoreGraphicsState];
}
- (void)mouseDown:(NSEvent *)e {
    _down = e.locationInWindow;
    _armed = YES;
    if (e.clickCount == 2) {
        _armed = NO;
        [self.owner act:@"edit"];
    }
}
- (void)mouseDragged:(NSEvent *)e {
    if (!_armed || hypot(e.locationInWindow.x - _down.x, e.locationInWindow.y - _down.y) < 4) return;
    _armed = NO;
    BSShareQuick *q = self.owner;
    [q hold];
    BOOL ok = [BSShareFileDrag startFrom:self event:e path:q.path image:self.image done:^(BOOL copied) {
        if (copied) [q act:@"drag"];
        else [q resume];
    }];
    if (!ok) [q resume];
}
@end

@interface BSShareQuickView : NSVisualEffectView
@property(weak) BSShareQuick *owner;
@end
@implementation BSShareQuickView
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *a in self.trackingAreas.copy) if (a.owner == self) [self removeTrackingArea:a];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:self userInfo:nil]];
}
- (void)mouseEntered:(NSEvent *)e { [self.owner hold]; }
- (void)mouseExited:(NSEvent *)e { [self.owner resume]; }
- (void)cancelOperation:(id)sender { [self.owner act:@"close"]; }
@end

@implementation BSShareQuick
- (void)hold {
    [self.timer invalidate];
    self.timer = nil;
}
- (void)resume {
    [self hold];
    if (self.dismiss <= 0 || ![g_quick containsObject:self]) return;
    __weak BSShareQuick *me = self;
    self.timer = [NSTimer timerWithTimeInterval:self.dismiss repeats:NO block:^(NSTimer *t) { [me act:@"timeout"]; }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}
- (void)pressed:(NSButton *)b { [self act:b.identifier]; }
- (void)act:(NSString *)action {
    if (![g_quick containsObject:self]) return;
    BSShareQuick *me = self; // Removal can drop the last owner.
    bs_share_post(@"quick", [NSString stringWithFormat:@"%@\t%@\t%d", action, me.path, me.ident]);
    if ([@[@"edit", @"pin", @"close", @"drag", @"timeout"] containsObject:action]) quick_remove(me);
}
@end

static void load_thumb(BSShareQuick *q, NSSize box) {
    CGImageRef cg = bs_share_thumb(q.path, MAX(box.width, box.height) * 2);
    if (cg) {
        q.thumb.image = [[NSImage alloc] initWithCGImage:cg size:NSZeroSize];
        CGImageRelease(cg);
        return;
    }
    // A recording: show the file icon until Quick Look has a picture.
    q.thumb.image = [NSWorkspace.sharedWorkspace iconForFile:q.path];
    QLThumbnailGenerationRequest *r = [[QLThumbnailGenerationRequest alloc] initWithFileAtURL:[NSURL fileURLWithPath:q.path]
        size:box scale:2 representationTypes:QLThumbnailGenerationRequestRepresentationTypeThumbnail];
    __weak BSShareThumb *view = q.thumb;
    [QLThumbnailGenerator.sharedGenerator generateBestRepresentationForRequest:r
        completionHandler:^(QLThumbnailRepresentation *t, NSError *e) {
            if (!t) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                view.image = t.NSImage;
                view.needsDisplay = YES;
            });
        }];
}

int bs_share_quick_show(const uint8_t *p, size_t n, int corner, double width, double dismiss) {
    @autoreleasepool {
        if (bs_share_ui_ready() < 0) return -1;
        NSString *path = bs_share_str(p, n);
        if (![NSFileManager.defaultManager isReadableFileAtPath:path]) return bs_share_fail(@"The file is not there");
        if (!NSScreen.screens.count) return bs_share_fail(@"There is no display");
        if (!g_quick) g_quick = [NSMutableArray array];
        width = MIN(MAX(isfinite(width) ? width : 236, 210), 480);
        NSSize box = NSMakeSize(width - PAD * 2, round((width - PAD * 2) * 0.6));

        BSShareQuick *q = [BSShareQuick new];
        q.ident = g_next_id++;
        q.corner = corner & 3;
        q.path = path;
        q.dismiss = isfinite(dismiss) ? dismiss : 0;
        q.screen = pointer_screen();
        NSRect frame = NSMakeRect(0, 0, width, box.height + PAD * 2 + ROW);
        q.panel = make_panel(frame, NSStatusWindowLevel);
        q.panel.identifier = [NSString stringWithFormat:@"bs.quick.%d", q.ident];
        q.panel.title = @"Capture actions";
        q.panel.becomesKeyOnlyIfNeeded = YES;
        // The panel must not be in the next capture.
        q.panel.sharingType = NSWindowSharingNone;

        BSShareQuickView *back = [[BSShareQuickView alloc] initWithFrame:frame];
        back.owner = q;
        back.material = NSVisualEffectMaterialHUDWindow;
        back.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        back.state = NSVisualEffectStateActive;
        back.wantsLayer = YES;
        back.layer.cornerRadius = 14;
        back.layer.cornerCurve = kCACornerCurveContinuous;
        back.layer.masksToBounds = YES;
        q.panel.contentView = back;

        q.thumb = [[BSShareThumb alloc] initWithFrame:NSMakeRect(PAD, ROW + PAD, box.width, box.height)];
        q.thumb.owner = q;
        load_thumb(q, box);
        [back addSubview:q.thumb];

        NSArray *actions = quick_actions();
        CGFloat step = box.width / actions.count;
        for (NSUInteger i = 0; i < actions.count; i++) {
            NSButton *b = icon_button(actions[i][1], actions[i][2], 13, q, @selector(pressed:));
            b.identifier = actions[i][0];
            b.frame = NSMakeRect(PAD + step * i, 5, step, ROW - 2);
            [back addSubview:b];
        }

        [g_quick addObject:q];
        // Too many for the screen: the oldest ones go.
        CGFloat need = (NSHeight(frame) + GAP) * g_quick.count + GAP;
        while (g_quick.count > 1 && need > NSHeight(q.screen.visibleFrame)) {
            [g_quick.firstObject act:@"timeout"];
            need -= NSHeight(frame) + GAP;
        }
        quick_layout();
        q.panel.alphaValue = calm() ? 1 : 0;
        [q.panel orderFrontRegardless];
        if (!calm()) q.panel.animator.alphaValue = 1;
        [q resume];
        return q.ident;
    }
}

int bs_share_quick_close(int id) {
    @autoreleasepool {
        if (![NSThread isMainThread]) return 0;
        int n = 0;
        for (BSShareQuick *q in g_quick.copy)
            if (id == 0 || q.ident == id) {
                quick_remove(q);
                n = 1;
            }
        return n;
    }
}

int64_t bs_share_quick_list(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSMutableString *s = [NSMutableString string];
        for (BSShareQuick *q in g_quick) [s appendFormat:@"%d\n", q.ident];
        return bs_share_text(s, out, cap);
    }
}

// Pins

#define GRIP 18.0
#define MIN_SIDE 48.0
#define MIN_OPACITY 0.1

@class BSSharePin;
static NSMutableArray<BSSharePin *> *g_pins;
static NSTimer *g_watch;

@interface BSSharePinView : NSView
@property(weak) BSSharePin *owner;
@property(strong) NSButton *closer;
@end

@interface BSSharePin : NSObject
@property int ident;
@property(copy) NSString *path;
@property(strong) BSSharePanel *panel;
@property(strong) BSSharePinView *view;
@property NSSize natural;
@property double opacity, fadeTo, shown;
@property BOOL autoFade, locked;
- (void)refresh;
- (void)scaleTo:(CGFloat)width anchor:(NSPoint)unit;
@end

static void watch_pins(void) {
    BOOL needed = NO;
    for (BSSharePin *p in g_pins) needed |= p.autoFade || p.locked;
    if (needed == (g_watch != nil)) return;
    [g_watch invalidate];
    g_watch = nil;
    if (!needed) return;
    // A window that lets clicks through gets no pointer events, so look at the pointer instead.
    g_watch = [NSTimer timerWithTimeInterval:0.12 repeats:YES block:^(NSTimer *t) {
        for (BSSharePin *p in g_pins) [p refresh];
    }];
    [NSRunLoop.mainRunLoop addTimer:g_watch forMode:NSRunLoopCommonModes];
}

static void pin_remove(BSSharePin *p) {
    if (![g_pins containsObject:p]) return;
    [g_pins removeObject:p];
    [p.panel orderOut:nil];
    [p.panel close];
    watch_pins();
    bs_share_post(@"pin.closed", [NSString stringWithFormat:@"%d", p.ident]);
}

@implementation BSSharePin
- (void)refresh {
    BOOL inside = NSPointInRect(NSEvent.mouseLocation, self.panel.frame);
    BOOL reach = inside && (NSEvent.modifierFlags & NSEventModifierFlagOption);
    BOOL through = self.locked && !reach;
    if (self.panel.ignoresMouseEvents != through) self.panel.ignoresMouseEvents = through;
    self.view.closer.hidden = !inside || through;
    double a = self.autoFade && !inside ? MIN(self.fadeTo, self.opacity) : self.opacity;
    if (fabs(self.shown - a) < 0.005) return;
    self.shown = a;
    if (self.autoFade && !calm()) self.panel.animator.alphaValue = a;
    else self.panel.alphaValue = a;
}
// Keeps the aspect ratio. `unit` is the point that stays in its place, from (0,0) to (1,1).
- (void)scaleTo:(CGFloat)width anchor:(NSPoint)unit {
    CGFloat ratio = self.natural.height / self.natural.width;
    CGFloat least = MIN(MAX(MIN_SIDE, MIN_SIDE / ratio), self.natural.width * 4);
    width = MIN(MAX(width, least), MAX(self.natural.width * 8, least));
    NSRect f = self.panel.frame;
    NSSize s = NSMakeSize(round(width), MAX(1, round(width * ratio)));
    NSRect r = NSMakeRect(NSMinX(f) + (NSWidth(f) - s.width) * unit.x, NSMinY(f) + (NSHeight(f) - s.height) * unit.y, s.width, s.height);
    [self.panel setFrame:r display:YES];
    [self.panel invalidateShadow];
}
@end

@implementation BSSharePinView {
    NSPoint _start;
    NSRect _frame;
    NSPoint _anchor;
    BOOL _resize, _file, _armed;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)isAccessibilityElement { return YES; }
- (NSString *)accessibilityRole { return NSAccessibilityImageRole; }
- (NSString *)accessibilityLabel { return @"Pinned capture"; }
- (NSArray *)accessibilityChildren { return self.closer ? @[self.closer] : @[]; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *a in self.trackingAreas.copy) if (a.owner == self) [self removeTrackingArea:a];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:self userInfo:nil]];
}
- (void)mouseEntered:(NSEvent *)e { [self.owner refresh]; }
- (void)mouseExited:(NSEvent *)e { [self.owner refresh]; }

- (void)mouseDown:(NSEvent *)e {
    [self.window makeKeyWindow];
    if (e.clickCount == 2) {
        _armed = NO;
        [self editPin:nil];
        return;
    }
    NSPoint p = e.locationInWindow;
    NSSize s = self.bounds.size;
    CGFloat grip = MIN(GRIP, MIN(s.width, s.height) / 3);
    BOOL left = p.x < grip, right = p.x > s.width - grip, low = p.y < grip, high = p.y > s.height - grip;
    _resize = (left || right) && (low || high);
    _anchor = NSMakePoint(left ? 1 : 0, low ? 1 : 0);
    _file = (e.modifierFlags & NSEventModifierFlagCommand) != 0;
    _start = [self.window convertPointToScreen:p];
    _frame = self.window.frame;
    _armed = YES;
}

- (void)mouseDragged:(NSEvent *)e {
    if (!_armed) return;
    NSPoint p = [self.window convertPointToScreen:e.locationInWindow];
    CGFloat dx = p.x - _start.x, dy = p.y - _start.y;
    if (_file) {
        if (hypot(dx, dy) < 4) return;
        _armed = NO;
        [BSShareFileDrag startFrom:self event:e path:self.owner.path image:[[NSImage alloc] initWithContentsOfFile:self.owner.path] done:nil];
    } else if (_resize) {
        // Use the axis that moved more, so that both a flat and a steep drag work.
        CGFloat w = NSWidth(_frame) + (_anchor.x ? -dx : dx);
        CGFloat h = NSHeight(_frame) + (_anchor.y ? -dy : dy);
        CGFloat by_h = h * self.owner.natural.width / self.owner.natural.height;
        [self.owner scaleTo:fabs(w - NSWidth(_frame)) >= fabs(by_h - NSWidth(_frame)) ? w : by_h anchor:_anchor];
    } else {
        [self.window setFrameOrigin:NSMakePoint(NSMinX(_frame) + dx, NSMinY(_frame) + dy)];
    }
}

- (void)scrollWheel:(NSEvent *)e {
    double d = e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 0.004 : 0.05);
    // Up is always more opaque, also with natural scrolling.
    if (e.isDirectionInvertedFromDevice) d = -d;
    self.owner.opacity = MIN(MAX(self.owner.opacity + d, MIN_OPACITY), 1);
    self.owner.shown = self.owner.opacity;
    self.window.alphaValue = self.owner.opacity;
}
- (void)magnifyWithEvent:(NSEvent *)e {
    [self.owner scaleTo:NSWidth(self.window.frame) * (1 + e.magnification) anchor:NSMakePoint(0.5, 0.5)];
}

- (void)keyDown:(NSEvent *)e {
    NSString *k = e.charactersIgnoringModifiers;
    unichar c = k.length ? [k characterAtIndex:0] : 0;
    BOOL command = (e.modifierFlags & NSEventModifierFlagCommand) != 0;
    CGFloat step = e.modifierFlags & NSEventModifierFlagShift ? 10 : 1;
    NSPoint o = self.window.frame.origin;
    if (c == 27) return [self closePin:nil];
    if (!command && (c == '+' || c == '=')) return [self.owner scaleTo:NSWidth(self.window.frame) * 1.1 anchor:NSMakePoint(0.5, 0.5)];
    if (!command && c == '-') return [self.owner scaleTo:NSWidth(self.window.frame) / 1.1 anchor:NSMakePoint(0.5, 0.5)];
    if (c == NSLeftArrowFunctionKey) o.x -= step;
    else if (c == NSRightArrowFunctionKey) o.x += step;
    else if (c == NSUpArrowFunctionKey) o.y += step;
    else if (c == NSDownArrowFunctionKey) o.y -= step;
    else return [super keyDown:e];
    [self.window setFrameOrigin:o];
}
// Command keys come here before `keyDown`.
- (BOOL)performKeyEquivalent:(NSEvent *)e {
    if (!(e.modifierFlags & NSEventModifierFlagCommand) || !self.window.isKeyWindow) return NO;
    if ([e.charactersIgnoringModifiers isEqual:@"w"]) [self closePin:nil];
    else if ([e.charactersIgnoringModifiers isEqual:@"c"]) [self copyPin:nil];
    else return NO;
    return YES;
}

- (NSMenu *)menuForEvent:(NSEvent *)e {
    NSMenu *m = [NSMenu new];
    m.autoenablesItems = NO;
    NSMenuItem * (^add)(NSString *, SEL, NSInteger) = ^(NSString *title, SEL sel, NSInteger tag) {
        NSMenuItem *i = [m addItemWithTitle:title action:sel keyEquivalent:@""];
        i.target = self;
        i.tag = tag;
        return i;
    };
    add(@"Edit", @selector(editPin:), 0);
    add(@"Copy Image", @selector(copyPin:), 0);
    add(@"Actual Size", @selector(resetPin:), 0);
    [m addItem:NSMenuItem.separatorItem];
    for (NSNumber *v in @[@100, @75, @50, @25]) {
        NSMenuItem *i = add([NSString stringWithFormat:@"Opacity %@%%", v], @selector(opacityPin:), v.integerValue);
        i.state = lround(self.owner.opacity * 100) == v.integerValue;
    }
    add(@"Fade When Pointer Is Away", @selector(fadePin:), 0).state = self.owner.autoFade;
    add(@"Let Clicks Through (hold Option to reach)", @selector(lockPin:), 0).state = self.owner.locked;
    [m addItem:NSMenuItem.separatorItem];
    add(@"Close", @selector(closePin:), 0);
    add(@"Close All Pins", @selector(closeAll:), 0);
    return m;
}
- (void)editPin:(id)s { bs_share_post(@"pin.edit", [NSString stringWithFormat:@"%d\t%@", self.owner.ident, self.owner.path]); }
- (void)copyPin:(id)s { if (bs_share_put_image(self.owner.path, NSPasteboard.generalPasteboard) < 0) NSBeep(); }
- (void)resetPin:(id)s { [self.owner scaleTo:self.owner.natural.width anchor:NSMakePoint(0.5, 0.5)]; }
- (void)opacityPin:(NSMenuItem *)i { self.owner.opacity = i.tag / 100.0; [self.owner refresh]; }
- (void)fadePin:(id)s { self.owner.autoFade = !self.owner.autoFade; watch_pins(); [self.owner refresh]; }
- (void)lockPin:(id)s { self.owner.locked = !self.owner.locked; watch_pins(); [self.owner refresh]; }
- (void)closePin:(id)s { BSSharePin *p = self.owner; if (p) pin_remove(p); }
- (void)closeAll:(id)s { for (BSSharePin *p in g_pins.copy) pin_remove(p); }
@end

static BSSharePin *find_pin(int id) {
    for (BSSharePin *p in g_pins) if (p.ident == id) return p;
    return nil;
}

static double unit(double v, double fallback, double least) { return isfinite(v) ? MIN(MAX(v, least), 1) : fallback; }

// flags: 1 auto-fade, 2 locked, 4 use x and y.
int bs_share_pin(const uint8_t *p, size_t n, double x, double y, double scale, double opacity, double fade_to, int flags) {
    @autoreleasepool {
        if (bs_share_ui_ready() < 0) return -1;
        if (!NSScreen.screens.count) return bs_share_fail(@"There is no display");
        NSString *path = bs_share_str(p, n);
        CGImageRef img = bs_share_load(path);
        if (!img) return bs_share_fail(@"Cannot read the image");
        if (!g_pins) g_pins = [NSMutableArray array];
        NSScreen *screen = pointer_screen();
        CGFloat dots = screen.backingScaleFactor;

        BSSharePin *pin = [BSSharePin new];
        pin.ident = g_next_id++;
        pin.path = path;
        pin.natural = NSMakeSize(MAX(CGImageGetWidth(img) / dots, 1), MAX(CGImageGetHeight(img) / dots, 1));
        pin.opacity = unit(opacity, 1, MIN_OPACITY);
        pin.fadeTo = unit(fade_to, 0.25, 0);
        pin.autoFade = (flags & 1) != 0;
        pin.locked = (flags & 2) != 0;

        // A capture of the full screen would cover the screen, so start smaller.
        NSRect area = screen.visibleFrame;
        CGFloat w = pin.natural.width * (isfinite(scale) && scale > 0 ? scale : 1);
        w = MIN(w, MIN(NSWidth(area) * 0.8, NSHeight(area) * 0.8 * pin.natural.width / pin.natural.height));
        pin.panel = make_panel(NSMakeRect(NSMidX(area), NSMidY(area), 0, 0), NSFloatingWindowLevel);
        pin.panel.identifier = [NSString stringWithFormat:@"bs.pin.%d", pin.ident];
        pin.panel.title = @"Pinned capture";
        BSSharePinView *v = [[BSSharePinView alloc] initWithFrame:NSZeroRect];
        v.owner = pin;
        v.wantsLayer = YES;
        v.layer.contents = (__bridge id)img;
        v.layer.contentsGravity = kCAGravityResize;
        v.layer.minificationFilter = kCAFilterTrilinear;
        v.layer.cornerRadius = 6;
        v.layer.masksToBounds = YES;
        v.layer.borderWidth = 0.5;
        v.layer.borderColor = [NSColor colorWithWhite:0.5 alpha:0.6].CGColor;
        CGImageRelease(img);
        pin.view = v;
        pin.panel.contentView = v;
        [pin scaleTo:w anchor:NSMakePoint(0.5, 0.5)];
        v.closer = icon_button(@"xmark.circle.fill", @"Close pin", 16, v, @selector(closePin:));
        v.closer.identifier = @"close";
        v.closer.contentTintColor = NSColor.blackColor;
        v.closer.hidden = YES;
        v.closer.wantsLayer = YES;
        v.closer.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.7].CGColor;
        v.closer.layer.cornerRadius = 11;
        // Not in the corner itself: that is a resize grip.
        v.closer.frame = NSMakeRect(20, NSHeight(v.bounds) - 28, 22, 22);
        v.closer.autoresizingMask = NSViewMaxXMargin | NSViewMinYMargin;
        [v addSubview:v.closer];
        [pin.panel makeFirstResponder:v];
        if ((flags & 4) && isfinite(x) && isfinite(y)) {
            [pin.panel setFrameOrigin:NSMakePoint(x, bs_share_flip(y) - NSHeight(pin.panel.frame))];
        } else if (g_pins.count) {
            // Do not put a pin exactly on top of another one.
            CGFloat d = 24.0 * (g_pins.count % 8);
            NSPoint o = pin.panel.frame.origin;
            [pin.panel setFrameOrigin:NSMakePoint(o.x + d, o.y - d)];
        }

        [g_pins addObject:pin];
        pin.shown = pin.opacity;
        pin.panel.alphaValue = pin.opacity;
        [pin.panel orderFrontRegardless];
        watch_pins();
        [pin refresh];
        return pin.ident;
    }
}

int bs_share_unpin(int id) {
    @autoreleasepool {
        if (![NSThread isMainThread]) return 0;
        int n = 0;
        for (BSSharePin *p in g_pins.copy)
            if (id == 0 || p.ident == id) {
                pin_remove(p);
                n = 1;
            }
        return n;
    }
}

int bs_share_pin_set(int id, int what, double value) {
    @autoreleasepool {
        if (bs_share_ui_ready() < 0) return -1;
        BSSharePin *p = find_pin(id);
        if (!p) return bs_share_fail(@"There is no such pin");
        if (what == 0) p.opacity = unit(value, p.opacity, MIN_OPACITY);
        else if (what == 1) p.autoFade = value != 0;
        else p.locked = value != 0;
        watch_pins();
        [p refresh];
        return 0;
    }
}

int64_t bs_share_pin_list(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSMutableString *s = [NSMutableString string];
        for (BSSharePin *p in g_pins) {
            NSRect f = p.panel.frame;
            [s appendFormat:@"%d\t%.1f\t%.1f\t%.1f\t%.1f\t%.3f\t%d\t%d\t%@\n", p.ident, NSMinX(f), bs_share_flip(NSMaxY(f)),
                            NSWidth(f), NSHeight(f), p.opacity, p.autoFade, p.locked, p.path];
        }
        return bs_share_text(s, out, cap);
    }
}
