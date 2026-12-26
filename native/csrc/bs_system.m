// System facts that Blood's std does not expose: displays and permissions.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <spawn.h>
#include <unistd.h>

extern char **environ;

int bs_display_count(void) {
    uint32_t count = 0;
    if (CGGetActiveDisplayList(0, NULL, &count) != kCGErrorSuccess) return 0;
    return (int)count;
}

int bs_screen_access(void) { return CGPreflightScreenCaptureAccess() ? 1 : 0; }
int bs_request_screen_access(void) { return CGRequestScreenCaptureAccess() ? 1 : 0; }

// Opens this app again after this process ends. macOS gives a process its screen permission only
// once, so a new permission needs a new process. Returns 0 when the app is not in a bundle.
int bs_relaunch(void) {
    @autoreleasepool {
        NSString *path = NSBundle.mainBundle.bundlePath;
        if (![path.pathExtension isEqualToString:@"app"]) return 0;
        NSString *pid = [NSString stringWithFormat:@"%d", getpid()];
        char *argv[] = {"sh", "-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$2\"", "sh",
                        (char *)pid.UTF8String, (char *)path.fileSystemRepresentation, NULL};
        posix_spawnattr_t attr;
        posix_spawnattr_init(&attr);
        posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
        pid_t child = 0;
        int bad = posix_spawn(&child, "/bin/sh", NULL, &attr, argv, environ);
        posix_spawnattr_destroy(&attr);
        return bad ? 0 : 1;
    }
}
