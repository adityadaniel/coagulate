// Shared by the native files of the `shell` package.
#import <AppKit/AppKit.h>
#include <stdint.h>

extern void bs_post(const char *kind, const char *payload);

// Text from Blood is bytes and a length, not a C string.
static inline NSString *bs_text(const uint8_t *p, size_t n) {
    if (n == 0) return @"";
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// Keeps the reason for bs_shell_last_error and returns -1.
int bs_shell_fail(NSString *why);

// Stops and starts Carbon delivery while the shortcut panel is open.
void bs_shell_hotkeys_pause(BOOL paused);

// The current menu of the status item, or nil.
NSMenu *bs_shell_current_menu(void);
