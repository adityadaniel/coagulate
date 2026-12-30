// App state, launch at login, sounds, Finder, the folder and picture pickers, the wallpaper and the toast.
#import "bs_shell.h"
#import <ServiceManagement/ServiceManagement.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSString *g_error;

int bs_shell_fail(NSString *why) {
    @synchronized(NSApplication.class) { g_error = [why copy]; }
    return -1;
}

int64_t bs_shell_last_error(uint8_t *buf, size_t cap) {
    @autoreleasepool {
        NSString *why;
        @synchronized(NSApplication.class) { why = g_error; g_error = nil; }
        if (!why) return 0;
        NSUInteger used = 0;
        [why getBytes:buf maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0
                range:NSMakeRange(0, why.length) remainingRange:NULL];
        return (int64_t)used;
    }
}

static BOOL off_main(void) {
    if (NSThread.isMainThread) return NO;
    (void)bs_shell_fail(@"This call needs the main thread.");
    return YES;
}

int bs_shell_set_policy(int32_t regular) {
    if (off_main()) return -1;
    [NSApplication sharedApplication];
    NSApplicationActivationPolicy want = regular ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory;
    if (NSApp.activationPolicy == want) return 0;
    return [NSApp setActivationPolicy:want] ? 0 : bs_shell_fail(@"macOS did not change the Dock icon.");
}

void bs_shell_activate(void) {
    if (!NSThread.isMainThread) return;
    [NSApplication sharedApplication];
    [NSApp activateIgnoringOtherApps:YES];
}

static BOOL in_bundle(void) {
    NSBundle *b = NSBundle.mainBundle;
    return b.bundleIdentifier.length && [b.bundlePath.pathExtension isEqualToString:@"app"];
}

// 0 off, 1 on, 2 the user must approve it, 3 not in an app bundle.
int bs_shell_login_status(void) {
    @autoreleasepool {
        if (!in_bundle()) return 3;
        switch (SMAppService.mainAppService.status) {
            case SMAppServiceStatusEnabled: return 1;
            case SMAppServiceStatusRequiresApproval: return 2;
            default: return 0;
        }
    }
}

int bs_shell_login_set(int32_t on) {
    @autoreleasepool {
        if (!in_bundle()) return bs_shell_fail(@"Launch at login works only when the program runs from its app bundle (.app).");
        SMAppService *service = SMAppService.mainAppService;
        if (!on && service.status == SMAppServiceStatusNotRegistered) return 0;
        NSError *error = nil;
        BOOL good = on ? [service registerAndReturnError:&error] : [service unregisterAndReturnError:&error];
        if (good || (on && service.status == SMAppServiceStatusRequiresApproval)) return 0;
        return bs_shell_fail(error.localizedDescription ?: @"macOS did not change launch at login.");
    }
}

int bs_shell_play_sound(const uint8_t *name, size_t n) {
    @autoreleasepool {
        NSString *text = bs_text(name, n);
        NSSound *sound = text.length ? [NSSound soundNamed:text] : nil;
        if (!sound) return bs_shell_fail([NSString stringWithFormat:@"The sound \"%@\" is not on this Mac.", text]);
        [sound stop]; // A sound that still plays does not start again.
        return [sound play] ? 0 : bs_shell_fail(@"The sound did not play.");
    }
}

static NSURL *existing_file(const uint8_t *path, size_t n) {
    NSString *text = bs_text(path, n);
    if (!text.length || ![NSFileManager.defaultManager fileExistsAtPath:text]) {
        (void)bs_shell_fail([NSString stringWithFormat:@"The file \"%@\" is not there.", text.lastPathComponent]);
        return nil;
    }
    return [NSURL fileURLWithPath:text];
}

int bs_shell_reveal(const uint8_t *path, size_t n) {
    @autoreleasepool {
        NSURL *url = existing_file(path, n);
        if (!url) return -1;
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
        return 0;
    }
}

int bs_shell_open_path(const uint8_t *path, size_t n) {
    @autoreleasepool {
        NSURL *url = existing_file(path, n);
        if (!url) return -1;
        return [NSWorkspace.sharedWorkspace openURL:url] ? 0 : bs_shell_fail(@"No app can open this file.");
    }
}

int bs_shell_open_url(const uint8_t *text, size_t n) {
    @autoreleasepool {
        NSURL *url = [NSURL URLWithString:bs_text(text, n)];
        NSString *scheme = url.scheme.lowercaseString;
        NSArray *good = @[@"http", @"https", @"mailto", @"x-apple.systempreferences"];
        if (!scheme || ![good containsObject:scheme]) return bs_shell_fail(@"This is not a link that the app can open.");
        return [NSWorkspace.sharedWorkspace openURL:url] ? 0 : bs_shell_fail(@"No app can open this link.");
    }
}

static NSOpenPanel *g_open;

int bs_shell_choose_folder(const uint8_t *start, size_t sn, const uint8_t *prompt, size_t pn) {
    if (off_main()) return -1;
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (g_open) { [g_open makeKeyAndOrderFront:nil]; return 0; }
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = NO;
        panel.canChooseDirectories = YES;
        panel.canCreateDirectories = YES;
        panel.allowsMultipleSelection = NO;
        NSString *message = bs_text(prompt, pn);
        if (message.length) panel.message = message;
        NSString *from = bs_text(start, sn);
        BOOL dir = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:from isDirectory:&dir] && dir) panel.directoryURL = [NSURL fileURLWithPath:from];
        g_open = panel;
        [NSApp activateIgnoringOtherApps:YES];
        [panel beginWithCompletionHandler:^(NSModalResponse r) {
            NSString *path = panel.URL.path;
            g_open = nil;
            if (r == NSModalResponseOK && path) bs_post("folder.picked", path.UTF8String);
            else bs_post("folder.cancel", "");
        }];
        return 0;
    }
}

static NSOpenPanel *g_open_image;

// Asks for a picture file. Posts `image.picked` with its path, or `image.cancel`.
int bs_shell_choose_image(const uint8_t *start, size_t sn, const uint8_t *prompt, size_t pn) {
    if (off_main()) return -1;
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (g_open_image) { [g_open_image makeKeyAndOrderFront:nil]; return 0; }
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = NO;
        panel.allowsMultipleSelection = NO;
        panel.allowedContentTypes = @[UTTypeImage];
        NSString *message = bs_text(prompt, pn);
        if (message.length) panel.message = message;
        NSString *from = bs_text(start, sn);
        BOOL dir = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:from isDirectory:&dir] && dir) panel.directoryURL = [NSURL fileURLWithPath:from];
        g_open_image = panel;
        [NSApp activateIgnoringOtherApps:YES];
        [panel beginWithCompletionHandler:^(NSModalResponse r) {
            NSString *path = panel.URL.path;
            g_open_image = nil;
            if (r == NSModalResponseOK && path) bs_post("image.picked", path.UTF8String);
            else bs_post("image.cancel", "");
        }];
        return 0;
    }
}

// The desktop wallpaper of the display at `x`, `y` (global points, top-left origin). 0 when there is none.
int64_t bs_shell_wallpaper(double x, double y, uint8_t *buf, size_t cap) {
    @autoreleasepool {
        NSScreen *main_screen = NSScreen.screens.firstObject;
        if (!main_screen) return 0;
        // Cocoa puts the origin at the bottom left of the main display.
        NSPoint p = NSMakePoint(x, NSMaxY(main_screen.frame) - y);
        NSScreen *screen = nil;
        for (NSScreen *s in NSScreen.screens) if (NSMouseInRect(p, s.frame, NO)) { screen = s; break; }
        if (!screen) screen = main_screen;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        NSURL *url = [NSWorkspace.sharedWorkspace desktopImageURLForScreen:screen];
#pragma clang diagnostic pop
        NSData *d = [url.path dataUsingEncoding:NSUTF8StringEncoding];
        if (!d.length || d.length > cap) return 0;
        memcpy(buf, d.bytes, d.length);
        return (int64_t)d.length;
    }
}

static NSPanel *g_toast;
static NSTimer *g_toast_timer;

static void hide_toast(void) {
    [g_toast_timer invalidate];
    g_toast_timer = nil;
    NSPanel *panel = g_toast;
    g_toast = nil;
    if (!panel) return;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
        c.duration = 0.2;
        panel.animator.alphaValue = 0;
    } completionHandler:^{ [panel orderOut:nil]; }];
}

static NSScreen *mouse_screen(void) {
    NSPoint at = NSEvent.mouseLocation;
    for (NSScreen *s in NSScreen.screens) if (NSMouseInRect(at, s.frame, NO)) return s;
    return NSScreen.mainScreen;
}

int bs_shell_toast(const uint8_t *title, size_t tn, const uint8_t *text, size_t xn, uint32_t ms) {
    if (off_main()) return -1;
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSScreen *screen = mouse_screen();
        if (!screen) return bs_shell_fail(@"There is no screen for the message.");
        [g_toast_timer invalidate];
        [g_toast orderOut:nil];

        NSTextField *head = [NSTextField labelWithString:bs_text(tn ? title : text, tn ? tn : xn)];
        head.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        NSMutableArray *rows = [NSMutableArray arrayWithObject:head];
        if (tn && xn) {
            NSTextField *body = [NSTextField wrappingLabelWithString:bs_text(text, xn)];
            body.font = [NSFont systemFontOfSize:12];
            body.textColor = NSColor.secondaryLabelColor;
            body.selectable = NO;
            body.maximumNumberOfLines = 3;
            body.preferredMaxLayoutWidth = 320;
            [rows addObject:body];
        }
        for (NSTextField *f in rows) {
            NSSize need = [f.cell cellSizeForBounds:NSMakeRect(0, 0, 320, 1000)];
            [f.widthAnchor constraintEqualToConstant:MIN(ceil(need.width) + 2, 320)].active = YES;
        }
        NSStackView *stack = [NSStackView stackViewWithViews:rows];
        stack.orientation = NSUserInterfaceLayoutOrientationVertical;
        stack.alignment = NSLayoutAttributeLeading;
        stack.spacing = 2;
        stack.edgeInsets = NSEdgeInsetsMake(10, 16, 10, 16);
        NSSize size = stack.fittingSize;

        NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, size.width, size.height)
                                                    styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                      backing:NSBackingStoreBuffered defer:NO];
        panel.releasedWhenClosed = NO;
        panel.opaque = NO;
        panel.backgroundColor = NSColor.clearColor;
        panel.hasShadow = YES;
        panel.level = NSStatusWindowLevel;
        panel.ignoresMouseEvents = YES;
        panel.hidesOnDeactivate = NO;
        panel.sharingType = NSWindowSharingNone; // Not in our own captures.
        panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
        NSVisualEffectView *back = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
        back.material = NSVisualEffectMaterialHUDWindow;
        back.state = NSVisualEffectStateActive;
        back.wantsLayer = YES;
        back.layer.cornerRadius = 12;
        back.layer.masksToBounds = YES;
        stack.frame = back.bounds;
        [back addSubview:stack];
        panel.contentView = back;
        NSRect area = screen.visibleFrame;
        [panel setFrameOrigin:NSMakePoint(NSMidX(area) - size.width / 2, NSMinY(area) + 64)];
        [panel orderFrontRegardless];
        g_toast = panel;
        double seconds = MIN(MAX(ms, 500u), 15000u) / 1000.0;
        g_toast_timer = [NSTimer timerWithTimeInterval:seconds repeats:NO block:^(NSTimer *t) { hide_toast(); }];
        [NSRunLoop.mainRunLoop addTimer:g_toast_timer forMode:NSRunLoopCommonModes];
        NSAccessibilityPostNotificationWithUserInfo(NSApp, NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey: bs_text(tn ? title : text, tn ? tn : xn)});
        return 0;
    }
}
