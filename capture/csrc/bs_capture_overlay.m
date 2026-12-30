// The selection overlay: one borderless panel on each display, over a frozen picture of that display.
#import "bs_capture.h"
#import <QuartzCore/QuartzCore.h>

BSOverlay *g_bs_overlay;

enum { KEY_RETURN = 36, KEY_ENTER = 76, KEY_ESC = 53, KEY_SPACE = 49, KEY_LEFT = 123, KEY_RIGHT = 124, KEY_DOWN = 125, KEY_UP = 126 };
static const CGFloat kHandle = 8, kGrab = 8, kMinSize = 4, kCell = 8, kLoupeText = 34;
static const int kCells = 15;

@implementation BSPick
@end

@implementation BSPanel
- (BOOL)canBecomeKeyWindow { return self.key; }
- (BOOL)canBecomeMainWindow { return NO; }
// AppKit keeps ordinary windows below the menu bar. Ours cover the whole display.
- (NSRect)constrainFrameRect:(NSRect)r toScreen:(NSScreen *)s { return r; }
@end

BSPanel *bs_capture_panel(NSRect frame, BOOL can_key) {
    BSPanel *p = [[BSPanel alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                              backing:NSBackingStoreBuffered defer:NO];
    p.key = can_key;
    p.releasedWhenClosed = NO;
    p.hidesOnDeactivate = NO;
    p.opaque = NO;
    p.backgroundColor = NSColor.clearColor;
    p.hasShadow = NO;
    p.level = NSScreenSaverWindowLevel;
    p.animationBehavior = NSWindowAnimationBehaviorNone;
    p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
                           NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
    [p setFrame:frame display:NO];
    return p;
}

static CGColorRef rgba(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return (CGColorRef)CFAutorelease(CGColorCreateSRGB(r, g, b, a));
}
static CGColorRef accent(CGFloat a) { return rgba(0.93, 0.25, 0.33, a); }
static CGColorRef pick(CGFloat a) { return rgba(0.16, 0.52, 1.0, a); }

// A camera pointer for window pick mode, like the macOS screenshot tool.
static NSCursor *camera_cursor(void) {
    static NSCursor *cursor = nil;
    if (cursor) return cursor;
    NSImage *base = [NSImage imageWithSystemSymbolName:@"camera.fill" accessibilityDescription:@"Capture window"];
    if (!base) return NSCursor.pointingHandCursor;
    NSImageSymbolConfiguration *size = [NSImageSymbolConfiguration configurationWithPointSize:22 weight:NSFontWeightSemibold];
    NSImageSymbolConfiguration *color = [NSImageSymbolConfiguration configurationWithHierarchicalColor:NSColor.whiteColor];
    NSImage *symbol = [base imageWithSymbolConfiguration:[size configurationByApplyingConfiguration:color]] ?: base;
    NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(32, 32)];
    [image lockFocus];
    NSShadow *shadow = [NSShadow new];
    shadow.shadowBlurRadius = 2.5;
    shadow.shadowOffset = NSMakeSize(0, -1);
    shadow.shadowColor = [NSColor colorWithWhite:0 alpha:0.75];
    [NSGraphicsContext saveGraphicsState];
    [shadow set];
    [symbol drawInRect:NSMakeRect(5, 5, 22, 22)];
    [NSGraphicsContext restoreGraphicsState];
    [image unlockFocus];
    cursor = [[NSCursor alloc] initWithImage:image hotSpot:NSMakePoint(16, 16)];
    return cursor;
}

@interface BSOverlayView : NSView
@property(weak) BSOverlay *owner;
@property NSUInteger index;
@property BSShot *shot;
@property CALayer *root, *labelBox, *loupe, *hintBox;
@property CAShapeLayer *dim, *snap, *border, *handles, *cross, *crossDark;
@property CATextLayer *label, *hint;
@end

@implementation BSOverlayView
- (instancetype)initWithShot:(BSShot *)shot {
    self = [super initWithFrame:NSMakeRect(0, 0, shot.frame.size.width, shot.frame.size.height)];
    _shot = shot;
    _root = [CALayer layer];
    _root.geometryFlipped = YES;
    _root.frame = self.bounds;
    _root.contentsScale = shot.scale;
    CALayer *image = [CALayer layer];
    image.frame = self.bounds;
    CGImageRef img = bs_capture_image(shot.rgba, shot.pw, shot.ph);
    image.contents = (__bridge id)img;
    CGImageRelease(img);
    [_root addSublayer:image];
    _dim = [self shape:NULL stroke:NULL width:0];
    _dim.fillRule = kCAFillRuleEvenOdd;
    _snap = [self shape:pick(0.16) stroke:pick(1) width:2];
    _crossDark = [self shape:NULL stroke:rgba(0, 0, 0, 0.35) width:3];
    _cross = [self shape:NULL stroke:rgba(1, 1, 1, 0.9) width:1];
    _border = [self shape:NULL stroke:accent(1) width:1.5];
    _handles = [self shape:rgba(1, 1, 1, 1) stroke:accent(1) width:1.5];
    _loupe = [CALayer layer];
    _loupe.contentsScale = shot.scale;
    _loupe.shadowOpacity = 0.4; _loupe.shadowRadius = 6; _loupe.shadowOffset = CGSizeZero;
    _label = [self textIn:&_labelBox];
    _hint = [self textIn:&_hintBox];
    [_root addSublayer:_loupe]; // above the labels
    self.layer = _root;
    self.wantsLayer = YES;
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingActiveAlways | NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingCursorUpdate | NSTrackingInVisibleRect
          owner:self userInfo:nil]];
    return self;
}
- (CAShapeLayer *)shape:(CGColorRef)fill stroke:(CGColorRef)stroke width:(CGFloat)w {
    CAShapeLayer *l = [CAShapeLayer layer];
    l.frame = self.bounds;
    l.contentsScale = _shot.scale;
    l.fillColor = fill; l.strokeColor = stroke; l.lineWidth = w;
    [_root addSublayer:l];
    return l;
}
- (CATextLayer *)textIn:(CALayer *__strong *)box {
    CALayer *b = [CALayer layer];
    b.backgroundColor = rgba(0.08, 0.07, 0.09, 0.88);
    b.cornerRadius = 6;
    CATextLayer *t = [CATextLayer layer];
    t.contentsScale = _shot.scale;
    t.font = (__bridge CFTypeRef)[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    t.fontSize = 12;
    t.foregroundColor = rgba(1, 1, 1, 1);
    t.alignmentMode = kCAAlignmentCenter;
    [b addSublayer:t];
    [_root addSublayer:b];
    *box = b;
    return t;
}
- (CGSize)setText:(NSString *)s layer:(CATextLayer *)t box:(CALayer *)b {
    b.hidden = s.length == 0;
    if (b.hidden) return CGSizeZero;
    NSSize z = [s sizeWithAttributes:@{NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium]}];
    CGSize box = CGSizeMake(ceil(z.width) + 18, 24);
    t.string = s;
    t.frame = CGRectMake(0, 4, box.width, 18);
    return box;
}
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (CGPoint)at:(NSEvent *)e { return [self convertPoint:e.locationInWindow fromView:nil]; }
- (void)cursorUpdate:(NSEvent *)e { [(_owner.picking ? camera_cursor() : NSCursor.crosshairCursor) set]; }
- (void)mouseEntered:(NSEvent *)e {
    [self.window makeKeyWindow];
    [self cursorUpdate:e];
    [_owner hover:[self at:e] view:_index];
}
- (void)mouseExited:(NSEvent *)e { [_owner hover:CGPointMake(-1, -1) view:_index]; }
- (void)mouseMoved:(NSEvent *)e { [self cursorUpdate:e]; [_owner hover:[self at:e] view:_index]; }
- (void)mouseDown:(NSEvent *)e { [_owner down:[self at:e] view:_index flags:e.modifierFlags clicks:e.clickCount]; }
- (void)mouseDragged:(NSEvent *)e { [_owner drag:[self at:e] view:_index flags:e.modifierFlags]; }
- (void)mouseUp:(NSEvent *)e { [_owner up:[self at:e] view:_index flags:e.modifierFlags]; }
- (void)rightMouseUp:(NSEvent *)e { [_owner key:KEY_ESC down:YES flags:0]; }
- (void)keyDown:(NSEvent *)e {
    if (e.isARepeat && e.keyCode == KEY_SPACE) return;
    [_owner key:e.keyCode down:YES flags:e.modifierFlags];
}
- (void)keyUp:(NSEvent *)e { [_owner key:e.keyCode down:NO flags:e.modifierFlags]; }
- (BOOL)performKeyEquivalent:(NSEvent *)e { return NO; }
@end

typedef NS_ENUM(int, BSPhase) { BSPhaseIdle, BSPhaseDrag, BSPhaseLasso, BSPhaseAdjust, BSPhaseHandle, BSPhaseMove };

@implementation BSOverlay {
    NSArray<BSShot *> *_shots;
    NSArray<BSWindowInfo *> *_windows;
    NSArray<BSPanel *> *_panels;
    BOOL _headless, _space, _done, _pick;
    BSPhase _phase;
    NSUInteger _view;        // the display that has the pointer or the selection
    CGPoint _anchor, _last, _mouse;
    double _sel[4];
    int _handle;
    NSInteger _hot;          // index in _windows, or -1
    NSMutableArray<NSValue *> *_points;
    id _observer;
}

- (instancetype)initWithShots:(NSArray<BSShot *> *)shots windows:(NSArray<BSWindowInfo *> *)windows headless:(BOOL)headless {
    self = [super init];
    _shots = shots;
    _headless = headless;
    _pick = g_bs_opt.mode == BSModeWindow;
    _hot = -1;
    _mouse = CGPointMake(-1, -1);
    // Keep application windows, floating panels and open menus. The Dock and the menu bar do not snap.
    NSMutableArray *keep = [NSMutableArray array];
    for (BSWindowInfo *w in windows)
        if ((w.layer >= 0 && w.layer <= NSModalPanelWindowLevel) || w.layer == NSPopUpMenuWindowLevel)
            if (w.frame.size.width >= 24 && w.frame.size.height >= 24) [keep addObject:w];
    _windows = keep;
    NSMutableArray *views = [NSMutableArray array], *panels = [NSMutableArray array];
    for (NSUInteger i = 0; i < shots.count; i++) {
        BSOverlayView *v = [[BSOverlayView alloc] initWithShot:shots[i]];
        v.owner = self;
        v.index = i;
        [views addObject:v];
        if (headless) continue;
        BSPanel *p = bs_capture_panel(bs_capture_cocoa_from_quartz(shots[i].frame), YES);
        p.opaque = YES;
        p.acceptsMouseMovedEvents = YES;
        p.contentView = v;
        [p makeFirstResponder:v];
        [p orderFrontRegardless];
        bs_capture_register_overlay(p, YES);
        [panels addObject:p];
    }
    _views = views;
    _panels = panels;
    if (!headless) {
        CGPoint m = bs_capture_quartz_from_cocoa((NSRect){NSEvent.mouseLocation, NSZeroSize}).origin;
        for (NSUInteger i = 0; i < shots.count; i++)
            if (CGRectContainsPoint(shots[i].frame, m)) {
                _view = i;
                _mouse = CGPointMake(m.x - shots[i].frame.origin.x, m.y - shots[i].frame.origin.y);
            }
        [_panels[_view] makeKeyAndOrderFront:nil];
        [self updateCursor];
        __weak BSOverlay *me = self;
        // The frozen pictures are wrong after a display change.
        _observer = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { [me cancel]; }];
    }
    [self hover:_mouse view:_view];
    return self;
}

- (void)close {
    _done = YES;
    if (_observer) [NSNotificationCenter.defaultCenter removeObserver:_observer];
    _observer = nil;
    for (BSPanel *p in _panels) {
        bs_capture_register_overlay(p, NO);
        [p orderOut:nil];
        [p close];
    }
    _panels = @[];
    if (!_headless) [NSCursor.arrowCursor set];
}

- (void)cancel {
    if (_done) return;
    [self close];
    if (g_bs_overlay == self) g_bs_overlay = nil;
    bs_capture_cancelled();
}

- (BOOL)picking { return _pick; }

- (void)updateCursor {
    if (_headless) return;
    [(self.picking ? camera_cursor() : NSCursor.crosshairCursor) set];
}

// Area and Window mode do not dim the screen; the live picture stays as it is.
- (BOOL)clearScreen { return g_bs_opt.mode == BSModeArea || g_bs_opt.mode == BSModeWindow; }

- (BOOL)snaps {
    if (g_bs_opt.mode == BSModeWindow) return _pick;
    if (g_bs_opt.mode == BSModeArea) return _pick && g_bs_opt.snap;
    return g_bs_opt.snap && g_bs_opt.mode != BSModeLasso;
}

- (NSInteger)windowAt:(CGPoint)p {
    if (p.x < 0 || ![self snaps]) return -1;
    CGPoint o = _shots[_view].frame.origin;
    NSMutableData *d = [NSMutableData dataWithLength:_windows.count * 4 * sizeof(double)];
    double *r = d.mutableBytes;
    for (NSUInteger i = 0; i < _windows.count; i++) {
        CGRect f = _windows[i].frame;
        r[i * 4] = f.origin.x; r[i * 4 + 1] = f.origin.y; r[i * 4 + 2] = f.size.width; r[i * 4 + 3] = f.size.height;
    }
    return (NSInteger)bs_capture_geom_snap(r, _windows.count * 4, p.x + o.x, p.y + o.y);
}

// The part of a window that is on the current display.
- (CGRect)windowRect:(NSInteger)i {
    CGRect f = _shots[_view].frame, r = CGRectIntersection(_windows[(NSUInteger)i].frame, f);
    return CGRectIsNull(r) ? CGRectZero : CGRectOffset(r, -f.origin.x, -f.origin.y);
}

- (void)finishWindow:(NSInteger)win points:(NSArray<NSValue *> *)points {
    if (_done) return;
    BSPick *k = [BSPick new];
    k.shot = _shots[_view];
    k.local = CGRectMake(_sel[0], _sel[1], _sel[2], _sel[3]);
    k.windowID = win >= 0 ? _windows[(NSUInteger)win].windowID : 0;
    k.points = points;
    [self close];
    if (g_bs_overlay == self) g_bs_overlay = nil;
    bs_capture_picked(k, _headless);
}

- (void)takeWindow:(NSInteger)i {
    CGRect r = [self windowRect:i];
    _sel[0] = r.origin.x; _sel[1] = r.origin.y; _sel[2] = r.size.width; _sel[3] = r.size.height;
    if (g_bs_opt.adjust && g_bs_opt.mode != BSModeWindow) { _phase = BSPhaseAdjust; [self draw]; return; }
    BOOL live = g_bs_opt.mode == BSModeWindow || g_bs_opt.mode == BSModeArea;
    [self finishWindow:live ? i : -1 points:nil];
}

- (void)hover:(CGPoint)p view:(NSUInteger)i {
    if (_done || _phase == BSPhaseDrag || _phase == BSPhaseLasso || _phase == BSPhaseHandle || _phase == BSPhaseMove) return;
    if (_phase == BSPhaseAdjust) return;
    if (p.x < 0 && i != _view) return; // a late exit from the other display
    _view = i;
    _mouse = p;
    _hot = [self windowAt:p];
    [self draw];
}

- (void)down:(CGPoint)p view:(NSUInteger)i flags:(NSUInteger)flags clicks:(NSInteger)clicks {
    if (_done) return;
    if (_phase == BSPhaseAdjust && i == _view) {
        int h = bs_capture_geom_hit(_sel, 4, p.x, p.y, kGrab);
        if (h == BS_HIT_INSIDE && clicks >= 2) { [self finishWindow:-1 points:nil]; return; }
        _last = p;
        if (h == BS_HIT_INSIDE) { _phase = BSPhaseMove; return; }
        if (h != BS_HIT_NONE) { _handle = h; _phase = BSPhaseHandle; return; }
    }
    _view = i;
    _anchor = _last = _mouse = p;
    _hot = [self windowAt:p];
    memset(_sel, 0, sizeof _sel);
    if (g_bs_opt.mode == BSModeLasso) {
        _points = [NSMutableArray arrayWithObject:[NSValue valueWithPoint:p]];
        _phase = BSPhaseLasso;
    } else {
        _phase = BSPhaseDrag;
    }
    [self draw];
}

- (void)drag:(CGPoint)p view:(NSUInteger)i flags:(NSUInteger)flags {
    if (_done || i != _view) return;
    CGSize b = _shots[_view].frame.size;
    double dx = p.x - _last.x, dy = p.y - _last.y;
    int square = (flags & NSEventModifierFlagShift) != 0, center = (flags & NSEventModifierFlagOption) != 0;
    _mouse = CGPointMake(MIN(MAX(p.x, 0), b.width), MIN(MAX(p.y, 0), b.height));
    if (_phase == BSPhaseDrag && !_pick) {
        if (_space && _sel[2] > 0) {
            double x = _sel[0], y = _sel[1];
            bs_capture_geom_move(_sel, 4, dx, dy, b.width, b.height);
            _anchor.x += _sel[0] - x; _anchor.y += _sel[1] - y;
        } else {
            bs_capture_geom_drag(_anchor.x, _anchor.y, p.x, p.y, square, center, b.width, b.height, _sel, 4);
        }
        if (_sel[2] >= kMinSize || _sel[3] >= kMinSize) _hot = -1;
    } else if (_phase == BSPhaseLasso) {
        CGPoint q = _points.lastObject.pointValue;
        if (hypot(_mouse.x - q.x, _mouse.y - q.y) >= 1.5) [_points addObject:[NSValue valueWithPoint:_mouse]];
    } else if (_phase == BSPhaseMove) {
        bs_capture_geom_move(_sel, 4, dx, dy, b.width, b.height);
    } else if (_phase == BSPhaseHandle) {
        _handle = bs_capture_geom_resize(_sel, 4, _handle, p.x, p.y, square, b.width, b.height);
    }
    _last = p;
    [self draw];
}

- (void)up:(CGPoint)p view:(NSUInteger)i flags:(NSUInteger)flags {
    if (_done) return;
    if (_phase == BSPhaseMove || _phase == BSPhaseHandle) { _phase = BSPhaseAdjust; [self draw]; return; }
    if (_phase == BSPhaseLasso) {
        CGFloat x0 = CGFLOAT_MAX, y0 = CGFLOAT_MAX, x1 = 0, y1 = 0;
        for (NSValue *v in _points) {
            CGPoint q = v.pointValue;
            x0 = MIN(x0, q.x); y0 = MIN(y0, q.y); x1 = MAX(x1, q.x); y1 = MAX(y1, q.y);
        }
        _phase = BSPhaseIdle;
        if (_points.count >= 3 && x1 - x0 >= kMinSize && y1 - y0 >= kMinSize) {
            _sel[0] = floor(x0); _sel[1] = floor(y0); _sel[2] = ceil(x1) - floor(x0); _sel[3] = ceil(y1) - floor(y0);
            [self finishWindow:-1 points:_points];
        } else {
            _points = nil;
            [self draw];
        }
        return;
    }
    if (_phase != BSPhaseDrag) return;
    _phase = BSPhaseIdle;
    if (_pick) {
        NSInteger hit = i == _view ? [self windowAt:p] : -1;
        if (hit >= 0 && hit == _hot) { [self takeWindow:hit]; return; }
    } else if (_sel[2] >= kMinSize && _sel[3] >= kMinSize) {
        if (g_bs_opt.adjust) { _phase = BSPhaseAdjust; [self draw]; } else [self finishWindow:-1 points:nil];
        return;
    } else if (_sel[2] < kMinSize && _sel[3] < kMinSize && _hot >= 0) {
        [self takeWindow:_hot];
        return;
    }
    memset(_sel, 0, sizeof _sel); // too thin: start again
    [self draw];
}

- (void)key:(unsigned short)code down:(BOOL)down flags:(NSUInteger)flags {
    if (_done) return;
    if (code == KEY_SPACE) {
        if (!down) { _space = NO; return; }
        if (_phase == BSPhaseIdle && g_bs_opt.mode == BSModeArea && g_bs_opt.snap) {
            _pick = !_pick;
            _hot = _pick ? [self windowAt:_mouse] : -1;
            [self updateCursor];
            [self draw];
            return;
        }
        _space = YES;
        return;
    }
    if (!down) return;
    if (code == KEY_ESC) { [self cancel]; return; }
    if (code == KEY_RETURN || code == KEY_ENTER) {
        if (_phase == BSPhaseAdjust) [self finishWindow:-1 points:nil];
        else if (_phase == BSPhaseIdle && g_bs_opt.mode == BSModeWindow && _hot >= 0) [self takeWindow:_hot];
        return;
    }
    if (_phase != BSPhaseAdjust || code < KEY_LEFT || code > KEY_UP) return;
    CGSize b = _shots[_view].frame.size;
    double step = (flags & NSEventModifierFlagShift) ? 10 : 1;
    double dx = code == KEY_LEFT ? -step : code == KEY_RIGHT ? step : 0, dy = code == KEY_UP ? -step : code == KEY_DOWN ? step : 0;
    if (flags & NSEventModifierFlagOption) { // Option and an arrow move the right or the lower edge
        _sel[2] = MIN(MAX(_sel[2] + dx, kMinSize), b.width - _sel[0]);
        _sel[3] = MIN(MAX(_sel[3] + dy, kMinSize), b.height - _sel[1]);
    } else {
        bs_capture_geom_move(_sel, 4, dx, dy, b.width, b.height);
    }
    [self draw];
}

// --- drawing ---

- (NSString *)hintText {
    if (_phase == BSPhaseAdjust) return @"Return: accept    Arrows: move    Option + arrows: resize    Esc: cancel";
    if (_phase != BSPhaseIdle) return nil;
    switch (g_bs_opt.mode) {
        case BSModeWindow: return @"Click a window    Esc: cancel";
        case BSModeArea:
            if (_pick) return @"Click a window    Space: back to area    Esc: cancel";
            return g_bs_opt.snap ? @"Drag an area, or press Space for a window    Esc: cancel" : @"Drag an area    Esc: cancel";
        case BSModeLasso: return @"Draw around the part you want    Esc: cancel";
        case BSModeScroll: return @"Select the area that scrolls    Esc: cancel";
        case BSModeOcr: return @"Select the text to read    Esc: cancel";
        default: return [self snaps] ? @"Drag an area, or click a window    Esc: cancel" : @"Drag an area    Esc: cancel";
    }
}

- (void)draw {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (NSUInteger i = 0; i < _views.count; i++) [self drawView:_views[i] active:i == _view];
    [CATransaction commit];
}

- (void)drawView:(BSOverlayView *)v active:(BOOL)active {
    CGRect all = v.bounds, sel = CGRectMake(_sel[0], _sel[1], _sel[2], _sel[3]);
    BOOL has_sel = active && sel.size.width > 0 && sel.size.height > 0;
    BOOL lasso = active && _phase == BSPhaseLasso;
    BOOL hot = active && _hot >= 0 && !has_sel && !lasso;
    CGRect win = hot ? [self windowRect:_hot] : CGRectZero;

    CGMutablePathRef dim = CGPathCreateMutable(), edge = CGPathCreateMutable();
    CGPathAddRect(dim, NULL, all);
    if (has_sel) { CGPathAddRect(dim, NULL, sel); CGPathAddRect(edge, NULL, sel); }
    else if (hot) CGPathAddRect(dim, NULL, win);
    if (lasso) {
        CGMutablePathRef poly = CGPathCreateMutable();
        CGPoint first = _points[0].pointValue;
        CGPathMoveToPoint(poly, NULL, first.x, first.y);
        for (NSValue *q in _points) CGPathAddLineToPoint(poly, NULL, q.pointValue.x, q.pointValue.y);
        CGPathCloseSubpath(poly);
        CGPathAddPath(dim, NULL, poly);
        CGPathAddPath(edge, NULL, poly);
        CGPathRelease(poly);
    }
    v.dim.path = dim;
    v.dim.fillColor = rgba(0, 0, 0, has_sel || lasso ? 0.45 : 0.28);
    v.dim.hidden = [self clearScreen];
    v.border.path = edge;
    CGPathRelease(dim);
    CGPathRelease(edge);

    CGPathRef snap = hot ? CGPathCreateWithRect(CGRectInset(win, 1, 1), NULL) : NULL;
    v.snap.path = snap;
    CGPathRelease(snap);

    CGMutablePathRef dots = CGPathCreateMutable();
    if (has_sel && (_phase == BSPhaseAdjust || _phase == BSPhaseHandle || _phase == BSPhaseMove))
        for (int c = 0; c < 3; c++) for (int r = 0; r < 3; r++) {
            if (c == 1 && r == 1) continue;
            CGPoint q = CGPointMake(sel.origin.x + sel.size.width * c / 2, sel.origin.y + sel.size.height * r / 2);
            CGPathAddEllipseInRect(dots, NULL, CGRectMake(q.x - kHandle / 2, q.y - kHandle / 2, kHandle, kHandle));
        }
    v.handles.path = dots;
    CGPathRelease(dots);

    BOOL pointer = active && _mouse.x >= 0 && !_pick && (_phase == BSPhaseIdle || _phase == BSPhaseDrag || lasso);
    CGMutablePathRef cross = CGPathCreateMutable();
    if (pointer && g_bs_opt.crosshair && !lasso) {
        CGFloat gap = 10, x = _mouse.x, y = _mouse.y;
        const CGPoint a[8] = {{0, y}, {x - gap, y}, {x + gap, y}, {all.size.width, y}, {x, 0}, {x, y - gap}, {x, y + gap}, {x, all.size.height}};
        for (int k = 0; k < 8; k += 2) CGPathAddLines(cross, NULL, a + k, 2);
    }
    v.cross.path = cross;
    v.crossDark.path = cross;
    CGPathRelease(cross);

    NSString *text = nil;
    double anchor[4] = {sel.origin.x, sel.origin.y, sel.size.width, sel.size.height};
    if (hot) {
        anchor[0] = win.origin.x; anchor[1] = win.origin.y; anchor[2] = win.size.width; anchor[3] = win.size.height;
    }
    if (has_sel || hot) {
        int64_t px[4] = {0};
        bs_capture_geom_pixels(anchor, 4, v.shot.scale, (int64_t)v.shot.pw, (int64_t)v.shot.ph, px, 4);
        uint8_t buf[64];
        int64_t n = bs_capture_geom_label(px[2], px[3], buf, sizeof buf);
        text = [[NSString alloc] initWithBytes:buf length:(NSUInteger)MAX(n, 0) encoding:NSUTF8StringEncoding];
        if (hot && _windows[(NSUInteger)_hot].app.length) text = [NSString stringWithFormat:@"%@   %@", _windows[(NSUInteger)_hot].app, text];
    }
    CGSize z = [v setText:text layer:v.label box:v.labelBox];
    double at[4];
    bs_capture_geom_place(anchor, 4, z.width, z.height, all.size.width, all.size.height, 8, at, 4);
    v.labelBox.frame = CGRectMake(round(at[0]), round(at[1]), z.width, z.height);

    z = [v setText:active ? [self hintText] : nil layer:v.hint box:v.hintBox];
    v.hintBox.frame = CGRectMake(round((all.size.width - z.width) / 2), 44, z.width, z.height);

    v.loupe.hidden = !(pointer && g_bs_opt.loupe);
    if (!v.loupe.hidden) {
        CGFloat w = kCells * kCell, h = w + kLoupeText, off = 22;
        CGFloat x = _mouse.x + off + w > all.size.width ? _mouse.x - off - w : _mouse.x + off;
        CGFloat y = _mouse.y + off + h > all.size.height ? _mouse.y - off - h : _mouse.y + off;
        v.loupe.frame = CGRectMake(MAX(round(x), 0), MAX(round(y), 0), w, h);
        CGImageRef img = [self loupeFor:v.shot width:w height:h];
        v.loupe.contents = (__bridge id)img;
        CGImageRelease(img);
    }
}

// Magnified pixels around the pointer, a pixel grid, the centre pixel's colour and its position.
- (CGImageRef)loupeFor:(BSShot *)s width:(CGFloat)w height:(CGFloat)h CF_RETURNS_RETAINED {
    CGFloat k = MAX(s.scale, 1);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, (size_t)(w * k), (size_t)(h * k), 8, 0, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!c) return NULL;
    CGContextTranslateCTM(c, 0, h * k);
    CGContextScaleCTM(c, k, -k);
    CGPathRef clip = CGPathCreateWithRoundedRect(CGRectMake(0, 0, w, h), 10, 10, NULL);
    CGContextAddPath(c, clip);
    CGContextClip(c);
    CGPathRelease(clip);
    CGContextSetRGBFillColor(c, 0.08, 0.07, 0.09, 1);
    CGContextFillRect(c, CGRectMake(0, 0, w, h));
    long cx = MIN((long)(_mouse.x * s.scale), (long)s.pw - 1), cy = MIN((long)(_mouse.y * s.scale), (long)s.ph - 1);
    const uint8_t *p = s.rgba.bytes;
    int mid = kCells / 2;
    for (int r = 0; r < kCells; r++) for (int q = 0; q < kCells; q++) {
        long x = cx + q - mid, y = cy + r - mid;
        if (x < 0 || y < 0 || x >= (long)s.pw || y >= (long)s.ph) continue;
        const uint8_t *t = p + ((size_t)y * s.pw + (size_t)x) * 4;
        CGContextSetRGBFillColor(c, t[0] / 255.0, t[1] / 255.0, t[2] / 255.0, 1);
        CGContextFillRect(c, CGRectMake(q * kCell, r * kCell, kCell, kCell));
    }
    CGContextSetRGBFillColor(c, 0.5, 0.5, 0.5, 0.35);
    for (int i = 1; i < kCells; i++) {
        CGContextFillRect(c, CGRectMake(i * kCell - 0.25, 0, 0.5, w));
        CGContextFillRect(c, CGRectMake(0, i * kCell - 0.25, w, 0.5));
    }
    CGRect centre = CGRectMake(mid * kCell, mid * kCell, kCell, kCell);
    CGContextSetRGBStrokeColor(c, 0, 0, 0, 1);
    CGContextStrokeRectWithWidth(c, CGRectInset(centre, -1.5, -1.5), 1);
    CGContextSetRGBStrokeColor(c, 1, 1, 1, 1);
    CGContextStrokeRectWithWidth(c, CGRectInset(centre, -0.5, -0.5), 1);
    const uint8_t *t = p + ((size_t)MAX(cy, 0) * s.pw + (size_t)MAX(cx, 0)) * 4;
    NSGraphicsContext *old = NSGraphicsContext.currentContext;
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:YES];
    CGContextSetRGBFillColor(c, t[0] / 255.0, t[1] / 255.0, t[2] / 255.0, 1);
    CGContextFillRect(c, CGRectMake(9, w + 5, 10, 10));
    NSDictionary *big = @{NSFontAttributeName: [NSFont monospacedSystemFontOfSize:10.5 weight:NSFontWeightSemibold], NSForegroundColorAttributeName: NSColor.whiteColor};
    NSDictionary *small = @{NSFontAttributeName: [NSFont monospacedSystemFontOfSize:9.5 weight:NSFontWeightRegular], NSForegroundColorAttributeName: [NSColor colorWithWhite:0.75 alpha:1]};
    [[NSString stringWithFormat:@"#%02X%02X%02X", t[0], t[1], t[2]] drawAtPoint:NSMakePoint(24, w + 3) withAttributes:big];
    [[NSString stringWithFormat:@"%ld, %ld", cx, cy] drawAtPoint:NSMakePoint(9, w + 18) withAttributes:small];
    NSGraphicsContext.currentContext = old;
    CGImageRef img = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    return img;
}

- (CGImageRef)renderView:(NSUInteger)i {
    BSOverlayView *v = _views[i];
    CGSize z = v.bounds.size;
    CGFloat k = v.shot.scale;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, (size_t)(z.width * k), (size_t)(z.height * k), 8, 0, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    CGContextScaleCTM(c, k, k);
    [v.layer renderInContext:c];
    CGImageRef img = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    return img;
}
@end
