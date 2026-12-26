// Errors, text, images, hashes and the keychain.
#import "bs_share.h"
#import <CommonCrypto/CommonDigest.h>
#import <ImageIO/ImageIO.h>
#import <Security/Security.h>
#include <sys/stat.h>
#include <time.h>

static _Thread_local char t_error[1024];

int bs_share_fail(NSString *message) {
    strlcpy(t_error, message.UTF8String ?: "Unknown failure", sizeof t_error);
    return -1;
}

NSString *bs_share_str(const uint8_t *p, size_t n) {
    if (!n) return @"";
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

int64_t bs_share_text(NSString *s, uint8_t *out, size_t cap) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if (d.length <= cap && d.length > 0) memcpy(out, d.bytes, d.length);
    return (int64_t)d.length;
}

int64_t bs_share_last_error(uint8_t *out, size_t cap) {
    @autoreleasepool { return bs_share_text(@(t_error), out, cap); }
}

NSString *bs_share_escape(NSString *s) {
    s = [s stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    s = [s stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    return [s stringByReplacingOccurrencesOfString:@"\t" withString:@"\\t"];
}

void bs_share_post(NSString *kind, NSString *payload) { bs_post(kind.UTF8String, payload.UTF8String); }

CGImageRef bs_share_load(NSString *path) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!src) return NULL;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    return img;
}

CGImageRef bs_share_thumb(NSString *path, CGFloat max_px) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!src) return NULL;
    NSDictionary *o = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                        (id)kCGImageSourceThumbnailMaxPixelSize: @(max_px)};
    CGImageRef img = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)o);
    CFRelease(src);
    return img;
}

int bs_share_ui_ready(void) {
    if (![NSThread isMainThread]) return bs_share_fail(@"This needs the main thread");
    [NSApplication sharedApplication];
    return 0;
}

CGFloat bs_share_flip(CGFloat y) { return NSMaxY(NSScreen.screens.firstObject.frame) - y; }

int64_t bs_share_file_size(const uint8_t *path, size_t n) {
    @autoreleasepool {
        struct stat st;
        if (stat(bs_share_str(path, n).fileSystemRepresentation, &st) != 0) return bs_share_fail(@"The file is not there");
        if (!S_ISREG(st.st_mode)) return bs_share_fail(@"The path is not a file");
        return st.st_size;
    }
}

int64_t bs_share_file_sha256(const uint8_t *path, size_t n, uint8_t *out, size_t cap) {
    @autoreleasepool {
        FILE *f = fopen(bs_share_str(path, n).fileSystemRepresentation, "rb");
        if (!f) return bs_share_fail(@"Cannot read the file");
        CC_SHA256_CTX c;
        CC_SHA256_Init(&c);
        static const size_t block = 1 << 20;
        uint8_t *buf = malloc(block);
        size_t got;
        while ((got = fread(buf, 1, block, f)) > 0) CC_SHA256_Update(&c, buf, (CC_LONG)got);
        int bad = ferror(f);
        free(buf);
        fclose(f);
        if (bad) return bs_share_fail(@"Cannot read the file");
        uint8_t d[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(d, &c);
        NSMutableString *s = [NSMutableString string];
        for (size_t i = 0; i < sizeof d; i++) [s appendFormat:@"%02x", d[i]];
        return bs_share_text(s, out, cap);
    }
}

int64_t bs_share_random_id(uint8_t *out, size_t cap) {
    @autoreleasepool {
        uint8_t r[16];
        if (SecRandomCopyBytes(kSecRandomDefault, sizeof r, r) != errSecSuccess) return bs_share_fail(@"No random numbers");
        NSMutableString *s = [NSMutableString string];
        for (size_t i = 0; i < sizeof r; i++) [s appendFormat:@"%02x", r[i]];
        return bs_share_text(s, out, cap);
    }
}

int64_t bs_share_amz_date(uint8_t *out, size_t cap) {
    @autoreleasepool {
        time_t now = time(NULL);
        struct tm t;
        gmtime_r(&now, &t);
        char b[32];
        strftime(b, sizeof b, "%Y%m%dT%H%M%SZ", &t);
        return bs_share_text(@(b), out, cap);
    }
}

// Keychain. The values never go into an error text.

static NSMutableDictionary *item_query(const uint8_t *s, size_t sn, const uint8_t *a, size_t an) {
    return [@{(id)kSecClass: (id)kSecClassGenericPassword,
              (id)kSecAttrService: bs_share_str(s, sn),
              (id)kSecAttrAccount: bs_share_str(a, an)} mutableCopy];
}

static int keychain_fail(OSStatus st) {
    NSString *why = CFBridgingRelease(SecCopyErrorMessageString(st, NULL));
    return bs_share_fail([NSString stringWithFormat:@"%@ (%d)", why ?: @"Keychain failure", (int)st]);
}

int bs_share_secret_store(const uint8_t *s, size_t sn, const uint8_t *a, size_t an, const uint8_t *v, size_t vn) {
    @autoreleasepool {
        if (!sn || !an) return bs_share_fail(@"The item needs a service and an account");
        NSMutableDictionary *q = item_query(s, sn, a, an);
        NSData *value = [NSData dataWithBytes:v length:vn];
        OSStatus st = SecItemUpdate((__bridge CFDictionaryRef)q, (__bridge CFDictionaryRef)@{(id)kSecValueData: value});
        if (st == errSecItemNotFound) {
            q[(id)kSecValueData] = value;
            st = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
        }
        return st == errSecSuccess ? 0 : keychain_fail(st);
    }
}

// Returns the length, -2 when there is no item, or -1.
int64_t bs_share_secret_read(const uint8_t *s, size_t sn, const uint8_t *a, size_t an, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSMutableDictionary *q = item_query(s, sn, a, an);
        q[(id)kSecReturnData] = @YES;
        q[(id)kSecMatchLimit] = (id)kSecMatchLimitOne;
        CFTypeRef r = NULL;
        OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &r);
        if (st == errSecItemNotFound) return -2;
        if (st != errSecSuccess) return keychain_fail(st);
        NSData *d = CFBridgingRelease(r);
        if (d.length <= cap && d.length > 0) memcpy(out, d.bytes, d.length);
        return (int64_t)d.length;
    }
}

int bs_share_secret_delete(const uint8_t *s, size_t sn, const uint8_t *a, size_t an) {
    @autoreleasepool {
        if (!sn || !an) return bs_share_fail(@"The item needs a service and an account");
        OSStatus st = SecItemDelete((__bridge CFDictionaryRef)item_query(s, sn, a, an));
        if (st == errSecItemNotFound) return 0;
        return st == errSecSuccess ? 1 : keychain_fail(st);
    }
}
