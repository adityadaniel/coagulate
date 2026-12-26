// One process-wide event queue. Native code posts from any thread; Blood wakes on the pipe fd.
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <pthread.h>
#include <string.h>
#include <unistd.h>

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<NSData *> *g_queue;
static int g_pipe[2] = {-1, -1};

static void ensure_open(void) {
    if (g_pipe[0] >= 0) return;
    if (pipe(g_pipe) != 0) { g_pipe[0] = g_pipe[1] = -1; return; }
    for (int i = 0; i < 2; i++) {
        fcntl(g_pipe[i], F_SETFL, O_NONBLOCK);
        fcntl(g_pipe[i], F_SETFD, FD_CLOEXEC);
    }
}

// Shared by every native file: void bs_post(const char *kind, const char *payload);
void bs_post(const char *kind, const char *payload) {
    @autoreleasepool {
        NSString *line = [NSString stringWithFormat:@"%s\t%s", kind, payload ? payload : ""];
        pthread_mutex_lock(&g_lock);
        ensure_open();
        if (!g_queue) g_queue = [NSMutableArray array];
        [g_queue addObject:[line dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]];
        if (g_pipe[1] >= 0) { char b = 1; (void)!write(g_pipe[1], &b, 1); }
        pthread_mutex_unlock(&g_lock);
    }
}

int bs_event_fd(void) {
    pthread_mutex_lock(&g_lock);
    ensure_open();
    int fd = g_pipe[0];
    pthread_mutex_unlock(&g_lock);
    return fd;
}

// Copies the next event to buf. Returns its length, 0 when empty, or -(needed) when buf is too small.
int64_t bs_event_next(uint8_t *buf, size_t cap) {
    @autoreleasepool {
        int64_t out = 0;
        pthread_mutex_lock(&g_lock);
        NSData *d = g_queue.firstObject;
        if (d && d.length > cap) {
            out = -(int64_t)d.length;
        } else if (d) {
            memcpy(buf, d.bytes, d.length);
            out = (int64_t)d.length;
            [g_queue removeObjectAtIndex:0];
        }
        if (g_queue.count == 0 && g_pipe[0] >= 0) {
            char sink[64];
            while (read(g_pipe[0], sink, sizeof sink) > 0) {}
        }
        pthread_mutex_unlock(&g_lock);
        return out;
    }
}

int bs_event_post(const uint8_t *text, size_t n) {
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:text length:n encoding:NSUTF8StringEncoding];
        if (!s) return -1;
        NSRange tab = [s rangeOfString:@"\t"];
        NSString *kind = tab.location == NSNotFound ? s : [s substringToIndex:tab.location];
        NSString *rest = tab.location == NSNotFound ? @"" : [s substringFromIndex:tab.location + 1];
        bs_post(kind.UTF8String, rest.UTF8String);
        return 0;
    }
}
