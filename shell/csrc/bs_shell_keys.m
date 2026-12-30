// The macOS screenshot shortcuts: read them, turn them off, and turn them back on.
#import "bs_shell.h"

static NSString *const kKeysDomain = @"com.apple.symbolichotkeys";
static NSString *const kKeysName = @"AppleSymbolicHotKeys";

// The ids of the screenshot shortcuts in AppleSymbolicHotKeys, in bit order:
// 28 full screen, 29 full screen to clipboard, 30 area, 31 area to clipboard, 184 options.
static NSArray<NSNumber *> *tracked_ids(void) { return @[@28, @29, @30, @31, @184]; }

// The stock entry of a shortcut. macOS needs the parameters when the entry was not there.
static NSDictionary *stock_entry(NSNumber *id) {
    NSArray *params = @{
        @28: @[@51, @20, @1179648],   // 3, key 20, cmd+shift
        @29: @[@51, @20, @1441792],   // 3, key 20, ctrl+cmd+shift
        @30: @[@52, @21, @1179648],   // 4, key 21, cmd+shift
        @31: @[@52, @21, @1441792],   // 4, key 21, ctrl+cmd+shift
        @184: @[@53, @23, @1179648],  // 5, key 23, cmd+shift
    }[id];
    return @{ @"enabled": @YES, @"value": @{ @"parameters": params, @"type": @"standard" } };
}

static NSDictionary *read_all(void) {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)kKeysName, (__bridge CFStringRef)kKeysDomain);
    if (!value) return @{};
    if (CFGetTypeID(value) != CFDictionaryGetTypeID()) { CFRelease(value); return @{}; }
    return (__bridge_transfer NSDictionary *)value;
}

// A shortcut is on when its entry says so. A missing entry is a stock shortcut, which is on.
static BOOL entry_on(NSDictionary *all, NSString *key) {
    NSDictionary *entry = all[key];
    if (![entry isKindOfClass:NSDictionary.class]) return YES;
    return [entry[@"enabled"] boolValue];
}

// 1 for each shortcut that is on, in the order of tracked_ids.
int bs_shell_system_keys(void) {
    @autoreleasepool {
        NSDictionary *all = read_all();
        int mask = 0;
        NSArray<NSNumber *> *ids = tracked_ids();
        for (NSUInteger i = 0; i < ids.count; i++) {
            if (entry_on(all, ids[i].stringValue)) mask |= (1 << i);
        }
        return mask;
    }
}

static NSTask *run_tool(NSString *path, NSArray<NSString *> *args) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:path];
    task.arguments = args;
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) return nil;
    return task;
}

static int apply_all(NSDictionary *all) {
    CFPreferencesSetAppValue((__bridge CFStringRef)kKeysName, (__bridge CFPropertyListRef)all, (__bridge CFStringRef)kKeysDomain);
    if (!CFPreferencesAppSynchronize((__bridge CFStringRef)kKeysDomain)) return bs_shell_fail(@"macOS did not save the shortcut change.");
    // A read of the domain, then activateSettings, makes the change work without a logout.
    [run_tool(@"/usr/bin/defaults", @[@"read", kKeysDomain]) waitUntilExit];
    NSString *tool = @"/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings";
    if (![NSFileManager.defaultManager isExecutableFileAtPath:tool]) {
        return bs_shell_fail(@"This macOS version cannot change the shortcuts from an app. Turn them off in System Settings.");
    }
    NSTask *task = run_tool(tool, @[@"-u"]);
    if (!task) return bs_shell_fail(@"macOS did not apply the shortcut change. Turn the shortcuts off in System Settings.");
    [task waitUntilExit];
    if (task.terminationStatus != 0) return bs_shell_fail(@"macOS did not apply the shortcut change. Turn the shortcuts off in System Settings.");
    return 0;
}

int bs_shell_system_keys_backed_up(const uint8_t *path, size_t n) {
    @autoreleasepool {
        NSString *backup = bs_text(path, n);
        if (!backup.length) return 0;
        return [NSFileManager.defaultManager fileExistsAtPath:backup] ? 1 : 0;
    }
}

int bs_shell_system_keys_disable(const uint8_t *path, size_t n) {
    @autoreleasepool {
        NSString *backup = bs_text(path, n);
        if (!backup.length) return bs_shell_fail(@"The backup path is empty.");
        NSDictionary *all = read_all();
        // The first call keeps the old state. A later call must not replace it with the off state.
        if (![NSFileManager.defaultManager fileExistsAtPath:backup]) {
            NSMutableDictionary *saved = [NSMutableDictionary dictionary];
            for (NSNumber *number in tracked_ids()) {
                NSString *key = number.stringValue;
                // A plain plist has no null, so a missing entry gets its own record.
                saved[key] = @{ @"present": @(all[key] != nil), @"entry": all[key] ?: @{} };
            }
            NSError *error = nil;
            if (![NSFileManager.defaultManager createDirectoryAtPath:backup.stringByDeletingLastPathComponent
                                         withIntermediateDirectories:YES attributes:nil error:&error]) {
                return bs_shell_fail(error.localizedDescription ?: @"The old shortcut settings were not saved.");
            }
            if (![saved writeToFile:backup atomically:YES]) return bs_shell_fail(@"The old shortcut settings were not saved.");
        }
        NSMutableDictionary *next = [all mutableCopy] ?: [NSMutableDictionary dictionary];
        for (NSNumber *number in tracked_ids()) {
            NSString *key = number.stringValue;
            NSMutableDictionary *entry = [all[key] isKindOfClass:NSDictionary.class] ? [all[key] mutableCopy] : [stock_entry(number) mutableCopy];
            entry[@"enabled"] = @NO;
            next[key] = entry;
        }
        return apply_all(next);
    }
}

int bs_shell_system_keys_restore(const uint8_t *path, size_t n) {
    @autoreleasepool {
        NSString *backup = bs_text(path, n);
        NSDictionary *saved = backup.length ? [NSDictionary dictionaryWithContentsOfFile:backup] : nil;
        if (![saved isKindOfClass:NSDictionary.class]) return bs_shell_fail(@"There is no saved copy of the macOS shortcuts.");
        NSMutableDictionary *next = [read_all() mutableCopy] ?: [NSMutableDictionary dictionary];
        for (NSNumber *number in tracked_ids()) {
            NSString *key = number.stringValue;
            NSDictionary *record = [saved[key] isKindOfClass:NSDictionary.class] ? saved[key] : nil;
            if (!record) continue;
            // A shortcut that was not in the file before goes away again: macOS uses its stock value.
            if (![record[@"present"] boolValue]) [next removeObjectForKey:key];
            else if ([record[@"entry"] isKindOfClass:NSDictionary.class]) next[key] = record[@"entry"];
        }
        int code = apply_all(next);
        if (code == 0) [NSFileManager.defaultManager removeItemAtPath:backup error:NULL];
        return code;
    }
}
