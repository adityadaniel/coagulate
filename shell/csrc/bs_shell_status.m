// The menu bar item: an original template icon, a menu from JSON, and a recording state.
#import "bs_shell.h"
#import <ImageIO/ImageIO.h>

@interface BSMenuTarget : NSObject
- (void)pick:(NSMenuItem *)sender;
@end
@implementation BSMenuTarget
- (void)pick:(NSMenuItem *)sender {
    NSString *command = sender.representedObject;
    if (command.length) bs_post("menu", command.UTF8String);
}
@end

static NSStatusItem *g_item;
static NSMenu *g_menu;
static BSMenuTarget *g_target;
static NSImage *g_idle, *g_live;

NSMenu *bs_shell_current_menu(void) { return g_menu; }

// Four viewfinder corners around one drop. The canvas is 18 x 18 points, origin at the bottom.
static NSImage *make_icon(BOOL live) {
    NSImage *image = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect r) {
        NSColor *line = live ? NSColor.systemRedColor : NSColor.blackColor;
        [line set];
        NSBezierPath *frame = [NSBezierPath bezierPath];
        const CGFloat lo = 1.75, hi = 16.25, arm = 3.5, bend = 1.75;
        const CGFloat corner[4][2] = {{lo, lo}, {lo, hi}, {hi, hi}, {hi, lo}};
        for (int i = 0; i < 4; i++) {
            CGFloat x = corner[i][0], y = corner[i][1];
            CGFloat dx = x == lo ? 1 : -1, dy = y == lo ? 1 : -1;
            [frame moveToPoint:NSMakePoint(x + dx * arm, y)];
            [frame lineToPoint:NSMakePoint(x + dx * bend, y)];
            [frame curveToPoint:NSMakePoint(x, y + dy * bend)
                  controlPoint1:NSMakePoint(x + dx * bend * 0.45, y)
                  controlPoint2:NSMakePoint(x, y + dy * bend * 0.45)];
            [frame lineToPoint:NSMakePoint(x, y + dy * arm)];
        }
        frame.lineWidth = 1.5;
        frame.lineCapStyle = NSLineCapStyleRound;
        [frame stroke];

        NSBezierPath *drop = [NSBezierPath bezierPath];
        [drop moveToPoint:NSMakePoint(9, 14.1)];
        [drop curveToPoint:NSMakePoint(12.4, 7.5) controlPoint1:NSMakePoint(10.1, 11.9) controlPoint2:NSMakePoint(12.4, 9.7)];
        [drop curveToPoint:NSMakePoint(9, 4.1) controlPoint1:NSMakePoint(12.4, 5.6) controlPoint2:NSMakePoint(10.9, 4.1)];
        [drop curveToPoint:NSMakePoint(5.6, 7.5) controlPoint1:NSMakePoint(7.1, 4.1) controlPoint2:NSMakePoint(5.6, 5.6)];
        [drop curveToPoint:NSMakePoint(9, 14.1) controlPoint1:NSMakePoint(5.6, 9.7) controlPoint2:NSMakePoint(7.9, 11.9)];
        [drop closePath];
        [drop fill];
        return YES;
    }];
    image.template = !live;
    return image;
}

// Reads a small version of the picture; the full picture is not decoded to its full size in memory.
static NSImage *thumbnail(NSString *path) {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) return nil;
    NSDictionary *options = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @80,
    };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    if (!cg) return nil;
    CGFloat w = CGImageGetWidth(cg), h = CGImageGetHeight(cg), side = 36;
    CGFloat k = MIN(side / w, 24 / h);
    NSImage *picture = [[NSImage alloc] initWithCGImage:cg size:NSMakeSize(w * k, h * k)];
    CGImageRelease(cg);
    return [NSImage imageWithSize:NSMakeSize(side, 24) flipped:NO drawingHandler:^BOOL(NSRect r) {
        NSSize s = picture.size;
        NSRect box = NSMakeRect((r.size.width - s.width) / 2, (r.size.height - s.height) / 2, s.width, s.height);
        [[NSBezierPath bezierPathWithRoundedRect:box xRadius:3 yRadius:3] addClip];
        [picture drawInRect:box];
        return YES;
    }];
}

static NSString *str_of(NSDictionary *d, NSString *key) {
    id v = d[key];
    return [v isKindOfClass:NSString.class] ? v : @"";
}

static NSMenu *build_menu(NSArray *rows) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    for (NSDictionary *row in rows) {
        if ([row[@"separator"] boolValue]) { [menu addItem:NSMenuItem.separatorItem]; continue; }
        unichar key = (unichar)[row[@"key"] unsignedIntValue];
        unsigned mods = [row[@"mods"] unsignedIntValue];
        NSString *equivalent = key ? [NSString stringWithCharacters:&key length:1] : @"";
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:str_of(row, @"title") action:@selector(pick:) keyEquivalent:equivalent];
        NSEventModifierFlags flags = 0;
        if (mods & 1) flags |= NSEventModifierFlagCommand;
        if (mods & 2) flags |= NSEventModifierFlagShift;
        if (mods & 4) flags |= NSEventModifierFlagOption;
        if (mods & 8) flags |= NSEventModifierFlagControl;
        item.keyEquivalentModifierMask = flags;
        item.target = g_target;
        item.representedObject = str_of(row, @"command");
        item.enabled = [row[@"enabled"] boolValue];
        item.state = [row[@"checked"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        NSString *image = str_of(row, @"image");
        if (image.length) item.image = thumbnail(image);
        NSArray *children = row[@"children"];
        if ([children isKindOfClass:NSArray.class] && children.count) {
            item.action = NULL;
            item.submenu = build_menu(children);
        }
        [menu addItem:item];
    }
    return menu;
}

int bs_shell_status_install(const uint8_t *tip, size_t n) {
    if (!NSThread.isMainThread) return bs_shell_fail(@"The menu needs the main thread.");
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!g_item) {
            g_target = [BSMenuTarget new];
            g_idle = make_icon(NO);
            g_live = make_icon(YES);
            g_item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
            g_item.button.image = g_idle;
            g_item.button.imagePosition = NSImageLeading;
            g_item.menu = g_menu;
        }
        NSString *text = bs_text(tip, n);
        g_item.button.toolTip = text;
        g_item.button.accessibilityLabel = text;
        return 0;
    }
}

void bs_shell_status_remove(void) {
    if (!NSThread.isMainThread || !g_item) return;
    [NSStatusBar.systemStatusBar removeStatusItem:g_item];
    g_item = nil;
}

int bs_shell_status_menu(const uint8_t *json, size_t n) {
    if (!NSThread.isMainThread) return bs_shell_fail(@"The menu needs the main thread.");
    @autoreleasepool {
        if (!g_item) return bs_shell_fail(@"The menu bar icon is not installed.");
        NSArray *rows = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json length:n] options:0 error:NULL];
        if (![rows isKindOfClass:NSArray.class]) return bs_shell_fail(@"The menu data is not correct.");
        g_menu = build_menu(rows);
        g_item.menu = g_menu;
        return 0;
    }
}

int bs_shell_status_recording(int32_t on, const uint8_t *text, size_t n) {
    if (!NSThread.isMainThread) return bs_shell_fail(@"The menu needs the main thread.");
    @autoreleasepool {
        if (!g_item) return bs_shell_fail(@"The menu bar icon is not installed.");
        NSStatusBarButton *button = g_item.button;
        button.image = on ? g_live : g_idle;
        if (on) {
            NSFont *font = [NSFont monospacedDigitSystemFontOfSize:NSFont.systemFontSize weight:NSFontWeightMedium];
            NSString *title = [@" " stringByAppendingString:bs_text(text, n)];
            button.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{NSFontAttributeName: font}];
        } else {
            button.title = @"";
        }
        return 0;
    }
}
