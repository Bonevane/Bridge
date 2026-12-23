// bridge-keychain: keeps Bridge's keychain entry (the phone's address and the
// pairing secret) so that macOS doesn't ask about it after every update.
//
// macOS remembers which program may read an entry. Without a paid Apple
// certificate it goes by the exact build, so each new Bridge was a stranger and
// asked for your password again. This program is that "exact build" instead:
// built and signed once, committed as a binary, and copied unchanged into every
// version. DON'T rebuild it without a reason: a new one asks everybody again.
//
// It isn't an open door to the entry: it answers only when the program that
// started it is Bridge, signed with the same certificate as itself.
//
//   bridge-keychain get      prints the entry
//   bridge-keychain set      stores what comes in on stdin
//   bridge-keychain delete
// Exit codes: 0 done, 1 no such entry, 2 not started by Bridge, 3 keychain error.
#include <CommonCrypto/CommonDigest.h>
#include <Security/Security.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int startedByBridge(void) {
    pid_t parent = getppid();
    SecCodeRef me = NULL, them = NULL;
    SecStaticCodeRef meStatic = NULL;
    CFDictionaryRef info = NULL;
    if (parent <= 1 || SecCodeCopySelf(kSecCSDefaultFlags, &me) || SecCodeCopyStaticCode(me, kSecCSDefaultFlags, &meStatic)
        || SecCodeCopySigningInformation(meStatic, kSecCSSigningInformation, &info)) return 0;
    CFArrayRef certificates = CFDictionaryGetValue(info, kSecCodeInfoCertificates);
    if (!certificates || CFArrayGetCount(certificates) == 0) return 0;
    CFDataRef leaf = SecCertificateCopyData((SecCertificateRef)CFArrayGetValueAtIndex(certificates, 0));
    unsigned char hash[CC_SHA1_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_SHA1(CFDataGetBytePtr(leaf), (CC_LONG)CFDataGetLength(leaf), hash);   // what requirements are written in
#pragma clang diagnostic pop
    char hex[41];
    for (int i = 0; i < 20; i++) snprintf(hex + i * 2, 3, "%02x", hash[i]);
    CFStringRef text = CFStringCreateWithFormat(NULL, NULL,
        CFSTR("identifier \"com.bonevane.bridge.mac\" and certificate leaf = H\"%s\""), hex);
    SecRequirementRef requirement = NULL;
    if (SecRequirementCreateWithString(text, kSecCSDefaultFlags, &requirement)) return 0;
    CFNumberRef pid = CFNumberCreate(NULL, kCFNumberIntType, &parent);
    const void *key = kSecGuestAttributePid, *value = pid;
    CFDictionaryRef who = CFDictionaryCreate(NULL, &key, &value, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    return !SecCodeCopyGuestWithAttributes(NULL, who, kSecCSDefaultFlags, &them)
        && !SecCodeCheckValidity(them, kSecCSDefaultFlags, requirement)
        && getppid() == parent;
}

static CFMutableDictionaryRef entry(void) {
    CFMutableDictionaryRef q = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(q, kSecClass, kSecClassGenericPassword);
    CFDictionarySetValue(q, kSecAttrService, CFSTR("com.bonevane.bridge.mac"));
    CFDictionarySetValue(q, kSecAttrAccount, CFSTR("pairing"));
    return q;
}

static int result(OSStatus s) { return s == errSecSuccess ? 0 : s == errSecItemNotFound ? 1 : 3; }

int main(int argc, char **argv) {
    if (argc != 2 || !startedByBridge()) return 2;
    CFMutableDictionaryRef q = entry();
    if (!strcmp(argv[1], "get")) {
        CFDictionarySetValue(q, kSecReturnData, kCFBooleanTrue);
        CFTypeRef data = NULL;
        OSStatus s = SecItemCopyMatching(q, &data);
        if (s) return result(s);
        fwrite(CFDataGetBytePtr(data), 1, CFDataGetLength(data), stdout);
        return 0;
    }
    if (!strcmp(argv[1], "delete")) return result(SecItemDelete(q));
    if (!strcmp(argv[1], "set")) {
        static UInt8 buffer[64 * 1024];
        size_t n = fread(buffer, 1, sizeof buffer, stdin);
        if (n == 0 || n == sizeof buffer) return 3;
        CFDataRef data = CFDataCreate(NULL, buffer, (CFIndex)n);
        CFMutableDictionaryRef change = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(change, kSecValueData, data);
        OSStatus s = SecItemUpdate(q, change);
        if (s == errSecItemNotFound) {
            CFDictionarySetValue(q, kSecValueData, data);
            CFDictionarySetValue(q, kSecAttrLabel, CFSTR("Bridge"));
            s = SecItemAdd(q, NULL);
        }
        return result(s);
    }
    return 2;
}
