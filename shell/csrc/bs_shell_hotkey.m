// Global hotkeys with Carbon, and the panel that reads a new shortcut.
#import "bs_shell.h"
#import <Carbon/Carbon.h>

// Our signature. The `ui` package has a handler on the same target with different signatures, so
// each handler returns eventNotHandledErr for a hotkey that is not its own.
#define BS_SIGNATURE 'BsHk'

enum { MOD_CMD = 1, MOD_SHIFT = 2, MOD_ALT = 4, MOD_CTRL = 8 };

@interface BSHotkey : NSObject {
@public
    NSString *command;
    UInt32 number, code, mods;
    EventHotKeyRef ref;
}
@end
@implementation BSHotkey
@end

static NSMutableDictionary<NSString *, BSHotkey *> *g_keys;
static UInt32 g_next = 1;
static EventHandlerRef g_handler;
static BOOL g_paused;

static UInt32 carbon_mods(UInt32 m) {
    return ((m & MOD_CMD) ? cmdKey : 0) | ((m & MOD_SHIFT) ? shiftKey : 0) |
           ((m & MOD_ALT) ? optionKey : 0) | ((m & MOD_CTRL) ? controlKey : 0);
}

static OSStatus on_hotkey(EventHandlerCallRef next, EventRef event, void *data) {
    EventHotKeyID hk;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof hk, NULL, &hk) != noErr) return eventNotHandledErr;
    if (hk.signature != BS_SIGNATURE) return eventNotHandledErr;
    for (BSHotkey *key in g_keys.allValues) {
        if (key->number == hk.id) { bs_post("hotkey", key->command.UTF8String); return noErr; }
    }
    return eventNotHandledErr;
}

// True when an enabled system shortcut (Keyboard settings) has this key.
static BOOL macos_uses(UInt32 code, UInt32 carbon) {
    CFArrayRef list = NULL;
    if (CopySymbolicHotKeys(&list) != noErr || !list) return NO;
    BOOL found = NO;
    for (NSDictionary *d in (__bridge NSArray *)list) {
        if (![d[(__bridge NSString *)kHISymbolicHotKeyEnabled] boolValue]) continue;
        UInt32 c = [d[(__bridge NSString *)kHISymbolicHotKeyCode] unsignedIntValue];
        UInt32 m = [d[(__bridge NSString *)kHISymbolicHotKeyModifiers] unsignedIntValue];
        if (c == code && (m & (cmdKey | shiftKey | optionKey | controlKey)) == carbon) { found = YES; break; }
    }
    CFRelease(list);
    return found;
}

static OSStatus turn_on(BSHotkey *key) {
    EventHotKeyID hk = {.signature = BS_SIGNATURE, .id = key->number};
    return RegisterEventHotKey(key->code, carbon_mods(key->mods), hk, GetApplicationEventTarget(), kEventHotKeyExclusive, &key->ref);
}

static void turn_off(BSHotkey *key) {
    if (key->ref) UnregisterEventHotKey(key->ref);
    key->ref = NULL;
}

// 0 good, 1 used by another command here, 2 used by macOS, 3 used by another app, or an OSStatus.
// On an error the old hotkey of the command stays.
int bs_shell_hotkey_set(const uint8_t *command, size_t n, uint32_t code, uint32_t mods) {
    if (!NSThread.isMainThread) return paramErr;
    @autoreleasepool {
        NSString *name = bs_text(command, n);
        if (!name.length) return paramErr;
        [NSApplication sharedApplication]; // Carbon hotkeys need the connection to the window server.
        if (!g_keys) g_keys = [NSMutableDictionary dictionary];
        if (!g_handler) {
            EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
            OSStatus s = InstallApplicationEventHandler(on_hotkey, 1, &spec, NULL, &g_handler);
            if (s != noErr) return s;
        }
        for (BSHotkey *k in g_keys.allValues) {
            if (k->code != code || k->mods != mods) continue;
            return [k->command isEqualToString:name] ? 0 : 1;
        }
        if (macos_uses(code, carbon_mods(mods))) return 2;
        BSHotkey *key = [BSHotkey new];
        key->command = name;
        key->number = g_next++;
        key->code = code;
        key->mods = mods;
        OSStatus s = turn_on(key);
        if (s == eventHotKeyExistsErr) return 3;
        if (s != noErr) return s;
        BSHotkey *old = g_keys[name];
        if (old) turn_off(old);
        if (g_paused) turn_off(key);
        g_keys[name] = key;
        return 0;
    }
}

int bs_shell_hotkey_remove(const uint8_t *command, size_t n) {
    if (!NSThread.isMainThread) return -1;
    @autoreleasepool {
        NSString *name = bs_text(command, n);
        BSHotkey *key = g_keys[name];
        if (!key) return -1;
        turn_off(key);
        [g_keys removeObjectForKey:name];
        return 0;
    }
}

void bs_shell_hotkey_clear(void) {
    if (!NSThread.isMainThread) return;
    for (BSHotkey *key in g_keys.allValues) turn_off(key);
    [g_keys removeAllObjects];
}

int bs_shell_hotkey_count(void) { return (int)g_keys.count; }

void bs_shell_hotkeys_pause(BOOL paused) {
    if (g_paused == paused) return;
    g_paused = paused;
    for (BSHotkey *key in g_keys.allValues) {
        if (paused) turn_off(key);
        else if (!key->ref) (void)turn_on(key);
    }
}

// The shortcut panel. The `ui` run loop takes key events for its own windows before AppKit sees
// them, so a field in a `ui` window cannot read a shortcut. A separate panel gets normal events.

@interface BSKeyPanel : NSPanel <NSWindowDelegate>
@property(strong) NSTextField *keys;
@property(strong) NSTextField *hint;
@property(strong) id monitor;
@property NSTimeInterval opened;
@end

static BSKeyPanel *g_panel;

static UInt32 our_mods(NSEventModifierFlags f) {
    return ((f & NSEventModifierFlagCommand) ? MOD_CMD : 0) | ((f & NSEventModifierFlagShift) ? MOD_SHIFT : 0) |
           ((f & NSEventModifierFlagOption) ? MOD_ALT : 0) | ((f & NSEventModifierFlagControl) ? MOD_CTRL : 0);
}

static BOOL is_function_key(unsigned short code) {
    static const unsigned short list[] = {122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90};
    for (size_t i = 0; i < sizeof list / sizeof *list; i++) if (list[i] == code) return YES;
    return NO;
}

static void close_panel(const char *kind, const char *payload) {
    BSKeyPanel *panel = g_panel;
    if (!panel) return;
    g_panel = nil;
    [NSEvent removeMonitor:panel.monitor];
    panel.monitor = nil;
    panel.delegate = nil;
    [panel orderOut:nil];
    bs_shell_hotkeys_pause(NO);
    bs_post(kind, payload);
}

@implementation BSKeyPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (void)windowDidResignKey:(NSNotification *)note {
    if (NSDate.timeIntervalSinceReferenceDate - self.opened > 0.5) { close_panel("shortcut.cancel", ""); return; }
    // An earlier close can make the app inactive just after this panel opens. Take the focus again.
    __weak BSKeyPanel *weak = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        BSKeyPanel *panel = weak;
        if (!panel || panel != g_panel) return;
        [NSApp activateIgnoringOtherApps:YES];
        [panel makeKeyAndOrderFront:nil];
    });
}

- (NSEvent *)take:(NSEvent *)event {
    if (g_panel != self || !self.isKeyWindow) return event;
    UInt32 mods = our_mods(event.modifierFlags);
    if (event.type == NSEventTypeFlagsChanged) {
        NSMutableString *text = [NSMutableString string];
        if (mods & MOD_CTRL) [text appendString:@"⌃"];
        if (mods & MOD_ALT) [text appendString:@"⌥"];
        if (mods & MOD_SHIFT) [text appendString:@"⇧"];
        if (mods & MOD_CMD) [text appendString:@"⌘"];
        self.keys.stringValue = text.length ? text : @"…";
        return nil;
    }
    if (event.isARepeat) return nil;
    unsigned short code = event.keyCode;
    if (mods == 0 && code == kVK_Escape) { close_panel("shortcut.cancel", ""); return nil; }
    if (mods == 0 && (code == kVK_Delete || code == kVK_ForwardDelete)) { close_panel("shortcut.cleared", ""); return nil; }
    if (!(mods & (MOD_CMD | MOD_ALT | MOD_CTRL)) && !is_function_key(code)) {
        self.hint.stringValue = @"Add Command, Option or Control.";
        self.hint.textColor = NSColor.systemRedColor;
        return nil;
    }
    char payload[32];
    snprintf(payload, sizeof payload, "%u\t%u", (unsigned)code, (unsigned)mods);
    close_panel("shortcut.recorded", payload);
    return nil;
}
@end

static NSTextField *label(NSString *text, CGFloat y, CGFloat h, NSFont *font, NSColor *color) {
    NSTextField *f = [NSTextField labelWithString:text];
    f.frame = NSMakeRect(16, y, 288, h);
    f.alignment = NSTextAlignmentCenter;
    f.lineBreakMode = NSLineBreakByTruncatingTail;
    f.font = font;
    f.textColor = color;
    return f;
}

int bs_shell_record_shortcut(const uint8_t *title, size_t n) {
    if (!NSThread.isMainThread) return bs_shell_fail(@"The shortcut panel needs the main thread.");
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (g_panel) close_panel("shortcut.cancel", "");
        BSKeyPanel *panel = [[BSKeyPanel alloc] initWithContentRect:NSMakeRect(0, 0, 320, 140)
                                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskFullSizeContentView
                                                            backing:NSBackingStoreBuffered defer:NO];
        panel.releasedWhenClosed = NO;
        panel.titlebarAppearsTransparent = YES;
        panel.titleVisibility = NSWindowTitleHidden;
        panel.title = @"New shortcut";
        panel.level = NSModalPanelWindowLevel;
        panel.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace | NSWindowCollectionBehaviorFullScreenAuxiliary;
        NSView *view = panel.contentView;
        [view addSubview:label(bs_text(title, n), 102, 20, [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold], NSColor.labelColor)];
        panel.keys = label(@"…", 54, 38, [NSFont systemFontOfSize:28 weight:NSFontWeightMedium], NSColor.labelColor);
        [view addSubview:panel.keys];
        panel.hint = label(@"Press the keys. Esc cancels, Delete clears.", 20, 18, [NSFont systemFontOfSize:11], NSColor.secondaryLabelColor);
        [view addSubview:panel.hint];

        __weak BSKeyPanel *weak = panel;
        panel.monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskFlagsChanged
                                                             handler:^NSEvent *(NSEvent *event) {
            BSKeyPanel *strong = weak;
            return strong ? [strong take:event] : event;
        }];
        panel.opened = NSDate.timeIntervalSinceReferenceDate;
        g_panel = panel;
        bs_shell_hotkeys_pause(YES);
        [panel center];
        [NSApp activateIgnoringOtherApps:YES];
        [panel makeKeyAndOrderFront:nil];
        panel.delegate = panel;
        return 0;
    }
}

void bs_shell_record_cancel(void) {
    if (NSThread.isMainThread) close_panel("shortcut.cancel", "");
}
