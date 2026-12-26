// A small HTTP server for shared captures. Only two routes answer: `/s/<id>` (a page) and
// `/f/<id>` (the file). An id is 128 random bits. A request never becomes a file path: the id has
// only hex digits, and the file name comes from the record that `publish` wrote.
#import "bs_share.h"
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/stat.h>

#define ID_LEN 32
#define MAX_HEAD 8192
#define MAX_CLIENTS 64

extern int64_t bs_share_random_id(uint8_t *out, size_t cap);

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static dispatch_source_t g_source;
static dispatch_semaphore_t g_closed;
static NSString *g_dir;
static int g_port, g_wanted, g_lan;
static atomic_int g_clients;

static BOOL valid_id(NSString *s) {
    if (s.length != ID_LEN) return NO;
    for (NSUInteger i = 0; i < ID_LEN; i++) {
        unichar c = [s characterAtIndex:i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return NO;
    }
    return YES;
}

static NSString *valid_ext(NSString *s) {
    s = s.lowercaseString;
    if (s.length > 8) return @"";
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z'))) return @"";
    }
    return s;
}

static NSString *record_path(NSString *dir, NSString *id) { return [dir stringByAppendingPathComponent:[id stringByAppendingString:@".share.json"]]; }
static NSString *data_path(NSString *dir, NSString *id, NSString *ext) {
    return [dir stringByAppendingPathComponent:ext.length ? [id stringByAppendingPathExtension:ext] : id];
}

static NSDictionary *read_record(NSString *dir, NSString *id) {
    int fd = open(record_path(dir, id).fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return nil;
    char buf[8192];
    ssize_t n = read(fd, buf, sizeof buf);
    close(fd);
    if (n <= 0) return nil;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:buf length:n] options:0 error:nil];
    if (![d isKindOfClass:NSDictionary.class]) return nil;
    for (NSString *k in @[@"name", @"type", @"ext"]) if (![d[k] isKindOfClass:NSString.class]) return nil;
    return d;
}

static BOOL send_all(int fd, const void *p, size_t n) {
    while (n) {
        ssize_t k = send(fd, p, n, 0);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return NO;
        p = (const char *)p + k;
        n -= k;
    }
    return YES;
}

static NSString *html(NSString *s) {
    s = [s stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    s = [s stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    s = [s stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    s = [s stringByReplacingOccurrencesOfString:@"'" withString:@"&#39;"];
    return [s stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
}

static const char *phrase(int code) {
    switch (code) {
        case 200: return "OK";
        case 206: return "Partial Content";
        case 400: return "Bad Request";
        case 405: return "Method Not Allowed";
        case 416: return "Range Not Satisfiable";
        default: return "Not Found";
    }
}

static BOOL send_head(int fd, int code, NSString *type, int64_t length, NSString *more) {
    NSString *h = [NSString stringWithFormat:@"HTTP/1.1 %d %s\r\nContent-Type: %@\r\nContent-Length: %lld\r\nConnection: close\r\n"
        "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nX-Robots-Tag: noindex, nofollow\r\n"
        "Cache-Control: private, max-age=300\r\nContent-Security-Policy: default-src 'none'; img-src 'self'; media-src 'self'; "
        "style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'\r\n%@\r\n", code, phrase(code), type, length, more];
    return send_all(fd, h.UTF8String, strlen(h.UTF8String));
}

static void send_text(int fd, int code, NSString *type, NSString *body, BOOL only_head, NSString *more) {
    NSData *b = [body dataUsingEncoding:NSUTF8StringEncoding];
    if (send_head(fd, code, type, b.length, more) && !only_head) send_all(fd, b.bytes, b.length);
}

static void send_page(int fd, NSString *id, NSDictionary *rec, BOOL only_head) {
    NSString *type = rec[@"type"], *name = html(rec[@"name"]), *item;
    if ([type hasPrefix:@"image/"]) item = [NSString stringWithFormat:@"<img src='/f/%@' alt='%@'>", id, name];
    else if ([type hasPrefix:@"video/"]) item = [NSString stringWithFormat:@"<video src='/f/%@' controls playsinline></video>", id];
    else item = @"<p>This file has no preview.</p>";
    NSString *page = [NSString stringWithFormat:
        @"<!doctype html><html lang='en'><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'>"
        "<title>%@</title><style>:root{color-scheme:light dark}body{margin:0;min-height:100vh;display:flex;flex-direction:column;"
        "font:15px/1.4 system-ui,sans-serif;background:light-dark(#f4f1ec,#1b1a19);color:light-dark(#26231f,#ece8e1)}"
        "header{display:flex;gap:16px;justify-content:space-between;padding:14px 20px}header span{overflow-wrap:anywhere}"
        "a{color:light-dark(#a3301c,#ff9a84)}main{flex:1;display:grid;place-items:center;padding:0 20px 24px}"
        "img,video{max-width:100%%;max-height:86vh;border-radius:8px;box-shadow:0 4px 24px #0003}</style></head>"
        "<body><header><span>%@</span><a href='/f/%@?download'>Download</a></header><main>%@</main></body></html>", name, name, id, item];
    send_text(fd, 200, @"text/html; charset=utf-8", page, only_head, @"");
}

// Only media types that cannot run a script open in the browser.
static BOOL is_safe_type(NSString *t) {
    return [@[@"image/png", @"image/jpeg", @"image/gif", @"image/webp", @"image/heic", @"image/tiff", @"video/mp4", @"video/quicktime"] containsObject:t];
}

// `bytes=a-b`, `bytes=a-` or `bytes=-n`. Returns 0 for no usable range, 1 for a range, -1 when it is outside the file.
static int parse_range(NSString *v, int64_t size, int64_t *from, int64_t *to) {
    if (![v hasPrefix:@"bytes="] || [v containsString:@","]) return 0;
    NSArray<NSString *> *p = [[v substringFromIndex:6] componentsSeparatedByString:@"-"];
    NSCharacterSet *other = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet;
    if (p.count != 2 || (!p[0].length && !p[1].length)) return 0;
    for (NSString *s in p) if (s.length > 18 || [s rangeOfCharacterFromSet:other].location != NSNotFound) return 0;
    if (!p[0].length) {
        int64_t n = p[1].longLongValue;
        if (n == 0 || size == 0) return -1;
        *from = MAX(size - n, 0);
        *to = size - 1;
        return 1;
    }
    int64_t a = p[0].longLongValue;
    if (p[1].length && p[1].longLongValue < a) return 0;
    if (a >= size) return -1;
    *from = a;
    *to = p[1].length ? MIN(p[1].longLongValue, size - 1) : size - 1;
    return 1;
}

static void not_found(int fd, BOOL only_head) { send_text(fd, 404, @"text/plain; charset=utf-8", @"Not found\n", only_head, @""); }

static void send_file(int fd, NSString *dir, NSString *id, NSDictionary *rec, NSString *range, BOOL download, BOOL only_head) {
    int in = open(data_path(dir, id, valid_ext(rec[@"ext"])).fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    struct stat st;
    if (in < 0 || fstat(in, &st) != 0 || !S_ISREG(st.st_mode)) {
        if (in >= 0) close(in);
        return not_found(fd, only_head);
    }
    BOOL safe = is_safe_type(rec[@"type"]);
    NSCharacterSet *plain = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *name = [rec[@"name"] stringByAddingPercentEncodingWithAllowedCharacters:plain] ?: @"capture";
    NSMutableString *more = [NSMutableString stringWithFormat:@"Accept-Ranges: bytes\r\nContent-Disposition: %@; filename*=UTF-8''%@\r\n",
                                                              safe && !download ? @"inline" : @"attachment", name];
    int64_t from = 0, to = st.st_size - 1;
    int part = range ? parse_range(range, st.st_size, &from, &to) : 0;
    if (part < 0) {
        close(in);
        return send_text(fd, 416, @"text/plain", @"", only_head, [NSString stringWithFormat:@"Content-Range: bytes */%lld\r\n", st.st_size]);
    }
    if (part) [more appendFormat:@"Content-Range: bytes %lld-%lld/%lld\r\n", from, to, st.st_size];
    if (send_head(fd, part ? 206 : 200, safe ? rec[@"type"] : @"application/octet-stream", to - from + 1, more) && !only_head) {
        const int64_t block = 1 << 17;
        char *buf = malloc(block);
        while (from <= to) {
            ssize_t n = pread(in, buf, MIN(block, to - from + 1), from);
            if (n <= 0 || !send_all(fd, buf, n)) break;
            from += n;
        }
        free(buf);
    }
    close(in);
}

static void bad_request(int fd) { send_text(fd, 400, @"text/plain", @"Bad request\n", NO, @""); }

static void serve(int fd, NSString *dir) {
    char buf[MAX_HEAD + 1];
    size_t n = 0;
    time_t end = time(NULL) + 10;
    char *stop = NULL;
    while (!stop && n < MAX_HEAD) {
        ssize_t k = recv(fd, buf + n, MAX_HEAD - n, 0);
        if (k <= 0 || time(NULL) > end) return;
        n += k;
        buf[n] = 0;
        stop = strstr(buf, "\r\n\r\n");
    }
    if (!stop) return bad_request(fd);
    NSString *text = [[NSString alloc] initWithBytes:buf length:stop - buf encoding:NSUTF8StringEncoding];
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\r\n"];
    NSArray<NSString *> *first = [lines.firstObject componentsSeparatedByString:@" "];
    if (first.count != 3 || ![first[2] hasPrefix:@"HTTP/1."]) return bad_request(fd);
    BOOL only_head = [first[0] isEqual:@"HEAD"];
    if (!only_head && ![first[0] isEqual:@"GET"]) return send_text(fd, 405, @"text/plain", @"Method not allowed\n", NO, @"Allow: GET, HEAD\r\n");
    NSString *range = nil;
    for (NSString *l in lines)
        if ([l.lowercaseString hasPrefix:@"range:"]) range = [[l substringFromIndex:6] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;

    NSRange q = [first[1] rangeOfString:@"?"];
    NSString *path = q.location == NSNotFound ? first[1] : [first[1] substringToIndex:q.location];
    BOOL download = q.location != NSNotFound && [[first[1] substringFromIndex:NSMaxRange(q)] isEqual:@"download"];
    BOOL page = [path hasPrefix:@"/s/"], file = [path hasPrefix:@"/f/"];
    NSString *id = page || file ? [path substringFromIndex:3] : @"";
    NSDictionary *rec = valid_id(id) ? read_record(dir, id) : nil;
    if (!rec) return not_found(fd, only_head);
    if (page) send_page(fd, id, rec, only_head);
    else send_file(fd, dir, id, rec, range, download, only_head);
}

static void accept_all(int fd, NSString *dir) {
    int c;
    while ((c = accept(fd, NULL, NULL)) >= 0) {
        if (atomic_fetch_add(&g_clients, 1) >= MAX_CLIENTS) {
            atomic_fetch_sub(&g_clients, 1);
            close(c);
            continue;
        }
        struct timeval in = {5, 0}, wait = {20, 0};
        int yes = 1;
        fcntl(c, F_SETFL, 0);
        fcntl(c, F_SETFD, FD_CLOEXEC);
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &in, sizeof in);
        setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &wait, sizeof wait);
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool { serve(c, dir); }
            shutdown(c, SHUT_WR);
            close(c);
            atomic_fetch_sub(&g_clients, 1);
        });
    }
}

static void stop_locked(void) {
    if (!g_source) return;
    dispatch_source_cancel(g_source);
    // The port is free only after the socket closes.
    dispatch_semaphore_wait(g_closed, DISPATCH_TIME_FOREVER);
    g_source = nil;
    g_port = 0;
}

static int start_locked(NSString *dir, int port, int lan) {
    // Make the folder first: the standard form of a path changes when the folder exists.
    if (![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                                  attributes:@{NSFilePosixPermissions: @0700} error:nil])
        return bs_share_fail(@"Cannot make the share folder");
    dir = dir.stringByStandardizingPath;
    if (g_source && [g_dir isEqual:dir] && g_wanted == port && g_lan == lan) return g_port;
    stop_locked();
    int fd = socket(AF_INET, SOCK_STREAM, 0), on = 1;
    if (fd < 0) return bs_share_fail(@"Cannot open a socket");
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    fcntl(fd, F_SETFL, O_NONBLOCK);
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    a.sin_addr.s_addr = htonl(lan ? INADDR_ANY : INADDR_LOOPBACK);
    socklen_t len = sizeof a;
    if (bind(fd, (void *)&a, sizeof a) != 0 || listen(fd, 32) != 0 || getsockname(fd, (void *)&a, &len) != 0) {
        bs_share_fail(errno == EADDRINUSE ? @"Another program uses this port" : @"Cannot listen on this port");
        close(fd);
        return -1;
    }
    dispatch_semaphore_t closed = dispatch_semaphore_create(0);
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, dispatch_queue_create("bs.share.server", DISPATCH_QUEUE_SERIAL));
    dispatch_source_set_event_handler(src, ^{ accept_all(fd, dir); });
    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
        dispatch_semaphore_signal(closed);
    });
    dispatch_resume(src);
    g_source = src;
    g_closed = closed;
    g_dir = dir;
    g_wanted = port;
    g_lan = lan;
    return g_port = ntohs(a.sin_port);
}

int bs_share_server_start(const uint8_t *d, size_t dn, int port, int lan) {
    @autoreleasepool {
        pthread_mutex_lock(&g_lock);
        int out = start_locked(bs_share_str(d, dn), port, lan ? 1 : 0);
        pthread_mutex_unlock(&g_lock);
        return out;
    }
}

int bs_share_server_stop(void) {
    @autoreleasepool {
        pthread_mutex_lock(&g_lock);
        stop_locked();
        pthread_mutex_unlock(&g_lock);
        return 0;
    }
}

int bs_share_server_port(void) {
    pthread_mutex_lock(&g_lock);
    int p = g_port;
    pthread_mutex_unlock(&g_lock);
    return p;
}

static NSString *lan_address(void) {
    struct ifaddrs *list = NULL;
    NSString *best = @"127.0.0.1";
    if (getifaddrs(&list) != 0) return best;
    for (struct ifaddrs *i = list; i; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || !(i->ifa_flags & IFF_UP) || strncmp(i->ifa_name, "en", 2) != 0) continue;
        char s[INET_ADDRSTRLEN];
        inet_ntop(AF_INET, &((struct sockaddr_in *)i->ifa_addr)->sin_addr, s, sizeof s);
        if (strncmp(s, "169.254.", 8) == 0) continue;
        best = @(s);
        break;
    }
    freeifaddrs(list);
    return best;
}

static NSString *base_locked(void) {
    return g_port ? [NSString stringWithFormat:@"http://%@:%d", g_lan ? lan_address() : @"127.0.0.1", g_port] : @"";
}

int64_t bs_share_server_base(uint8_t *out, size_t cap) {
    @autoreleasepool {
        pthread_mutex_lock(&g_lock);
        NSString *s = base_locked();
        pthread_mutex_unlock(&g_lock);
        return bs_share_text(s, out, cap);
    }
}

int bs_share_server_publish(const uint8_t *p, size_t n, const uint8_t *t, size_t tn, const uint8_t *b, size_t bn) {
    @autoreleasepool {
        NSString *path = bs_share_str(p, n), *type = bs_share_str(t, tn);
        pthread_mutex_lock(&g_lock);
        NSString *dir = g_dir, *base = bn ? bs_share_str(b, bn) : base_locked();
        BOOL runs = g_port != 0;
        pthread_mutex_unlock(&g_lock);
        if (!runs) return bs_share_fail(@"The share server does not run");
        uint8_t raw[ID_LEN];
        if (bs_share_random_id(raw, sizeof raw) != ID_LEN) return -1;
        NSString *id = bs_share_str(raw, sizeof raw);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSString *ext = valid_ext(path.pathExtension), *copy = data_path(dir, id, ext), *record = record_path(dir, id);
                NSFileManager *fm = NSFileManager.defaultManager;
                NSDictionary *mode = @{NSFilePosixPermissions: @0600};
                NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"name": path.lastPathComponent, @"type": type, @"ext": ext} options:0 error:nil];
                // Resolve a link first, so that the folder holds the file itself.
                BOOL ok = [fm copyItemAtPath:path.stringByResolvingSymlinksInPath toPath:copy error:nil] &&
                          [fm setAttributes:mode ofItemAtPath:copy error:nil] &&
                          [json writeToFile:record options:NSDataWritingAtomic error:nil] &&
                          [fm setAttributes:mode ofItemAtPath:record error:nil];
                if (ok) {
                    bs_share_post(@"upload.done", [NSString stringWithFormat:@"%@\t%@/s/%@", path, base, id]);
                } else {
                    [fm removeItemAtPath:record error:nil];
                    [fm removeItemAtPath:copy error:nil];
                    bs_share_post(@"upload.error", [path stringByAppendingString:@"\tCannot copy the file to the share folder"]);
                }
            }
        });
        return 0;
    }
}

int bs_share_server_remove(const uint8_t *d, size_t dn, const uint8_t *i, size_t in) {
    @autoreleasepool {
        NSString *dir = bs_share_str(d, dn), *id = bs_share_str(i, in);
        NSDictionary *rec = valid_id(id) ? read_record(dir, id) : nil;
        if (!rec) return 0;
        // Without its record a file has no address, so remove the record first.
        if (unlink(record_path(dir, id).fileSystemRepresentation) != 0 ||
            unlink(data_path(dir, id, valid_ext(rec[@"ext"])).fileSystemRepresentation) != 0) return bs_share_fail(@"Cannot delete the shared file");
        return 1;
    }
}
