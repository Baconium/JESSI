//go:build ios

#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
CFArrayRef SecTrustCopyCertificateChain(SecTrustRef trust) {
    if (trust == NULL) return NULL;

    CFIndex count = SecTrustGetCertificateCount(trust);
    CFMutableArrayRef chain = CFArrayCreateMutable(kCFAllocatorDefault, count,
                                                  &kCFTypeArrayCallBacks);
    if (chain == NULL) return NULL;

    for (CFIndex i = 0; i < count; i++) {
        SecCertificateRef certificate = SecTrustGetCertificateAtIndex(trust, i);
        if (certificate == NULL) {
            CFRelease(chain);
            return NULL;
        }
        CFArrayAppendValue(chain, certificate);
    }
    return chain;
}
#pragma clang diagnostic pop
