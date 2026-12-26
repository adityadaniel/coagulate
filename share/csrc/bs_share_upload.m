// Sends one file over HTTP with NSURLSession. No URL, header or answer goes into an error text,
// because each of them can hold a token.
#import "bs_share.h"
#include <pthread.h>

enum { LINK_FIXED, LINK_JSON, LINK_LOCATION, LINK_BODY };
#define MAX_ANSWER (1 << 20)

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray *g_running;

@interface BSShareUpload : NSObject <NSURLSessionDataDelegate>
@property(copy) NSString *path, *linkArg, *temp;
@property int linkKind, percent;
@property(strong) NSURL *url;
@property(strong) NSMutableData *answer;
@property(strong) NSURLSessionTask *task;
@property BOOL cancelled;
@end

static void finish(BSShareUpload *u, NSString *kind, NSString *text) {
    pthread_mutex_lock(&g_lock);
    BOOL first = [g_running containsObject:u];
    [g_running removeObject:u];
    pthread_mutex_unlock(&g_lock);
    if (u.temp) [NSFileManager.defaultManager removeItemAtPath:u.temp error:nil];
    if (first) bs_share_post(kind, [NSString stringWithFormat:@"%@\t%@", u.path, text]);
}

static int port_of(NSURL *u) { return u.port ? u.port.intValue : [u.scheme.lowercaseString isEqual:@"https"] ? 443 : 80; }
static BOOL same_origin(NSURL *a, NSURL *b) {
    return a.host && b.host && [a.scheme.lowercaseString isEqual:b.scheme.lowercaseString] &&
           [a.host.lowercaseString isEqual:b.host.lowercaseString] && port_of(a) == port_of(b);
}

static NSString *reason(NSError *e) {
    if ([e.domain isEqual:NSURLErrorDomain]) switch (e.code) {
        case NSURLErrorTimedOut: return @"The server did not answer in time";
        case NSURLErrorCannotFindHost:
        case NSURLErrorDNSLookupFailed: return @"Cannot find the server";
        case NSURLErrorCannotConnectToHost: return @"Cannot connect to the server";
        case NSURLErrorNetworkConnectionLost: return @"The connection stopped";
        case NSURLErrorNotConnectedToInternet: return @"There is no network connection";
        case NSURLErrorAppTransportSecurityRequiresSecureConnection: return @"macOS blocks this address because it is not https";
        case NSURLErrorSecureConnectionFailed:
        case NSURLErrorServerCertificateUntrusted:
        case NSURLErrorServerCertificateHasBadDate:
        case NSURLErrorServerCertificateHasUnknownRoot:
        case NSURLErrorServerCertificateNotYetValid: return @"The server certificate is not safe";
    }
    return [NSString stringWithFormat:@"The upload failed (%ld)", (long)e.code];
}

// Follows `a.b.0.c` through dictionaries and arrays.
static NSString *json_text(NSData *d, NSString *path) {
    id v = [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingFragmentsAllowed error:nil];
    NSCharacterSet *other = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet;
    for (NSString *key in [path componentsSeparatedByString:@"."]) {
        BOOL number = key.length && key.length < 9 && [key rangeOfCharacterFromSet:other].location == NSNotFound;
        if ([v isKindOfClass:NSDictionary.class]) v = v[key];
        else if ([v isKindOfClass:NSArray.class] && number && (NSUInteger)key.integerValue < [v count]) v = v[(NSUInteger)key.integerValue];
        else return nil;
    }
    return [v isKindOfClass:NSString.class] ? v : nil;
}

@implementation BSShareUpload
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didSendBodyData:(int64_t)n totalBytesSent:(int64_t)sent
    totalBytesExpectedToSend:(int64_t)total {
    if (total <= 0) return;
    int p = (int)(sent * 100 / total);
    if (p == self.percent || (p < self.percent + 5 && p != 100)) return;
    self.percent = p;
    bs_share_post(@"upload.progress", [NSString stringWithFormat:@"%@\t%d", self.path, p]);
}

- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)r
        newRequest:(NSURLRequest *)req completionHandler:(void (^)(NSURLRequest *))go {
    // A redirect can be the answer itself, and the headers with the token must not go to another server.
    go(self.linkKind != LINK_LOCATION && same_origin(self.url, req.URL) ? req : nil);
}

- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)t didReceiveData:(NSData *)d {
    if (self.answer.length + d.length <= MAX_ANSWER) [self.answer appendData:d];
    else [t cancel];
}

- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)e {
    [s finishTasksAndInvalidate];
    if (e) {
        NSString *why = self.cancelled ? @"The upload was cancelled" : e.code == NSURLErrorCancelled ? @"The answer of the server is too long" : reason(e);
        return finish(self, @"upload.error", why);
    }
    NSHTTPURLResponse *r = (id)t.response;
    NSInteger code = r.statusCode;
    NSString *location = [r valueForHTTPHeaderField:@"Location"];
    BOOL moved = self.linkKind == LINK_LOCATION && code >= 300 && code < 400 && location;
    if ((code < 200 || code > 299) && !moved)
        return finish(self, @"upload.error", [NSString stringWithFormat:@"The server answered with status %ld", (long)code]);

    NSString *link = self.linkArg;
    if (self.linkKind == LINK_JSON) link = json_text(self.answer, self.linkArg);
    if (self.linkKind == LINK_LOCATION) link = location;
    if (self.linkKind == LINK_BODY) link = [[NSString alloc] initWithData:self.answer encoding:NSUTF8StringEncoding];
    link = [link stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSURL *url = link.length && link.length < 4096 ? [NSURL URLWithString:link relativeToURL:self.linkKind == LINK_FIXED ? nil : self.url].absoluteURL : nil;
    NSString *scheme = url.scheme.lowercaseString;
    if (!url.host.length || !([scheme isEqual:@"https"] || [scheme isEqual:@"http"]))
        return finish(self, @"upload.error", @"The file was sent, but there is no correct link to it");
    finish(self, @"upload.done", url.absoluteString);
}
@end

// Writes the form with the file to a temporary file, so that a long recording does not fill the memory.
static NSString *form_file(NSString *path, NSString *field, NSString *mime, NSString *boundary) {
    NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"bs-upload-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *name = path.lastPathComponent;
    for (NSString *bad in @[@"\"", @"\\", @"\r", @"\n"]) name = [name stringByReplacingOccurrencesOfString:bad withString:@"_"];
    NSString *head = [NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"%@\"; filename=\"%@\"\r\nContent-Type: %@\r\n\r\n", boundary, field, name, mime];
    NSString *tail = [NSString stringWithFormat:@"\r\n--%@--\r\n", boundary];
    FILE *in = fopen(path.fileSystemRepresentation, "rb");
    if (!in) return nil;
    int fd = open(temp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0600);
    FILE *out = fd >= 0 ? fdopen(fd, "wb") : NULL;
    if (!out) {
        fclose(in);
        return nil;
    }
    fputs(head.UTF8String, out);
    const size_t block = 1 << 18;
    char *buf = malloc(block);
    size_t n;
    while ((n = fread(buf, 1, block, in)) > 0) fwrite(buf, 1, n, out);
    free(buf);
    fputs(tail.UTF8String, out);
    BOOL bad = ferror(in) || ferror(out);
    fclose(in);
    bad |= fclose(out) != 0;
    if (!bad) return temp;
    unlink(temp.fileSystemRepresentation);
    return nil;
}

int bs_share_upload(const uint8_t *p, size_t pn, const uint8_t *m, size_t mn, const uint8_t *a, size_t an, const uint8_t *h, size_t hn,
                    const uint8_t *f, size_t fn, const uint8_t *t, size_t tn, int kind, const uint8_t *l, size_t ln, double timeout) {
    @autoreleasepool {
        NSURL *url = [NSURL URLWithString:bs_share_str(a, an)];
        if (!url.host.length) return bs_share_fail(@"The upload address is not correct");
        BSShareUpload *u = [BSShareUpload new];
        u.path = bs_share_str(p, pn);
        u.url = url;
        u.linkKind = kind;
        u.linkArg = bs_share_str(l, ln);
        u.answer = [NSMutableData data];
        NSString *field = bs_share_str(f, fn), *mime = bs_share_str(t, tn);
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = bs_share_str(m, mn);
        req.HTTPShouldHandleCookies = NO;
        NSString *boundary = [@"bs-" stringByAppendingString:NSUUID.UUID.UUIDString];
        [req setValue:mime forHTTPHeaderField:@"Content-Type"];
        for (NSString *line in [bs_share_str(h, hn) componentsSeparatedByString:@"\n"]) {
            NSRange c = [line rangeOfString:@": "];
            if (c.location != NSNotFound) [req setValue:[line substringFromIndex:NSMaxRange(c)] forHTTPHeaderField:[line substringToIndex:c.location]];
        }
        if (field.length) [req setValue:[@"multipart/form-data; boundary=" stringByAppendingString:boundary] forHTTPHeaderField:@"Content-Type"];

        pthread_mutex_lock(&g_lock);
        if (!g_running) g_running = [NSMutableArray array];
        [g_running addObject:u];
        pthread_mutex_unlock(&g_lock);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *body = u.path;
            if (field.length) body = u.temp = form_file(u.path, field, mime, boundary);
            if (!body) return finish(u, @"upload.error", @"Cannot read the file");
            NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
            c.timeoutIntervalForRequest = timeout > 0 ? timeout : 60;
            c.timeoutIntervalForResource = 3600;
            c.HTTPCookieStorage = nil;
            c.URLCache = nil;
            NSURLSession *s = [NSURLSession sessionWithConfiguration:c delegate:u delegateQueue:nil];
            NSURLSessionTask *task = [s uploadTaskWithRequest:req fromFile:[NSURL fileURLWithPath:body]];
            pthread_mutex_lock(&g_lock);
            u.task = task;
            BOOL stop = u.cancelled;
            pthread_mutex_unlock(&g_lock);
            [task resume];
            if (stop) [task cancel];
        });
        return 0;
    }
}

int bs_share_upload_cancel(const uint8_t *p, size_t n) {
    @autoreleasepool {
        NSString *path = bs_share_str(p, n);
        int count = 0;
        pthread_mutex_lock(&g_lock);
        for (BSShareUpload *u in g_running)
            if ([u.path isEqual:path]) {
                u.cancelled = YES;
                [u.task cancel];
                count++;
            }
        pthread_mutex_unlock(&g_lock);
        return count;
    }
}
