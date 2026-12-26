// I love skidding from pojav :3 

#import <Foundation/Foundation.h>
#import <unistd.h>
#import <sys/utsname.h>
#import <sys/sysctl.h>
#import "JessiJITCheck.h"
#import <dirent.h>
#import <limits.h>
#import <stdio.h>
#import <string.h>
#import <mach-o/dyld.h>
#import <TargetConditionals.h>
#if __has_include(<sys/codesign.h>)
#import <sys/codesign.h>
#else
#import <sys/types.h>
#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif
int csops(pid_t pid, int ops, void *useraddr, size_t nbytes);
#endif

#import <dlfcn.h>

#if __has_include(<Security/SecTask.h>)
#import <Security/SecTask.h>
#else
typedef const struct __SecTask *SecTaskRef;
SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error);
#endif

#define CS_DEBUGGED 0x10000000

static void jessi_append_livecontainer_log(NSString *line) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs.length == 0 || line.length == 0) return;

    NSString *path = [docs stringByAppendingPathComponent:@"livecontainerdetectiondebug.log"];
    NSData *data = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;

    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:path]) {
        [data writeToFile:path atomically:YES];
        return;
    }

    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [data writeToFile:path atomically:YES];
        return;
    }

    @try {
        [handle seekToEndOfFile];
        [handle writeData:data];
    } @catch (NSException *exception) {
        (void)exception;
    } @finally {
        [handle closeFile];
    }
}

static BOOL getEntitlementValue(NSString *key) {
    SecTaskRef task = SecTaskCreateFromSelf(NULL);
    if (!task) return NO;

    CFTypeRef value = SecTaskCopyValueForEntitlement(task, (__bridge CFStringRef)key, NULL);
    if (!value) return NO;

    BOOL result = NO;
    if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
        result = CFBooleanGetValue((CFBooleanRef)value);
    }

    CFRelease(value);
    return result;
}

BOOL jessi_is_running_on_macos(void) {
#if TARGET_OS_OSX || TARGET_OS_MACCATALYST
    return YES;
#else
    if (@available(iOS 14.0, *)) {
        return [NSProcessInfo processInfo].isiOSAppOnMac;
    }
    return NO;
#endif
}

static BOOL jessi_try_enable_jit_on_macos(void) {
#if TARGET_OS_OSX || TARGET_OS_MACCATALYST
    
    
    return YES;
#else
    return NO;
#endif
}

BOOL jessi_check_jit_enabled(void) {

    if (jessi_is_running_on_macos()) {
        if (getEntitlementValue(@"com.apple.security.cs.allow-jit") ||
            getEntitlementValue(@"dynamic-codesigning") ||
            getEntitlementValue(@"com.apple.private.security.no-sandbox")) {
            return YES;
        }

        int flags = 0;
        if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) == 0 && (flags & CS_DEBUGGED) != 0) {
            return YES;
        }

        (void)jessi_try_enable_jit_on_macos();
        flags = 0;
        if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) == 0 && (flags & CS_DEBUGGED) != 0) {
            return YES;
        }

        return YES;
    }

    if (getEntitlementValue(@"dynamic-codesigning") || getEntitlementValue(@"com.apple.private.security.no-sandbox")) {
        return YES;
    }

    int flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) != 0) {
        return NO;
    }

    return (flags & CS_DEBUGGED) != 0;
}

unsigned int jessi_codesign_flags(void) {
    int flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) != 0) return 0;
    return (unsigned int)flags;
}

BOOL jessi_is_debugger_attached(void) {
    struct kinfo_proc info = {0};
    size_t size = sizeof(info);
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    return sysctl(mib, 4, &info, &size, NULL, 0) == 0 && (info.kp_proc.p_flag & P_TRACED) != 0;
}

BOOL jessi_check_jit_usable(void) {
    return jessi_check_jit_enabled() && (!jessi_is_txm_device() || jessi_is_debugger_attached());
}

BOOL jessi_is_ios26_or_later(void) {
    if (jessi_is_running_on_macos()) {
        return NO;
    }
    if (@available(iOS 26, *)) {
        return YES;
    }
    return NO;
}

static BOOL jessi_probe_txm_firmware(BOOL *known) {
    *known = NO;
    DIR *d = opendir("/private/preboot");
    if (!d) return NO;

    struct dirent *dir = NULL;
    char txmPath[PATH_MAX] = {0};
    while ((dir = readdir(d)) != NULL) {
        if (strlen(dir->d_name) == 96) {
            snprintf(txmPath, sizeof(txmPath), "/private/preboot/%s/usr/standalone/firmware/FUD/Ap,TrustedExecutionMonitor.img4", dir->d_name);
            break;
        }
    }
    closedir(d);

    if (txmPath[0] == '\0') return NO;
    *known = YES;
    return access(txmPath, F_OK) == 0;
}

static BOOL jessi_model_has_txm(void) {
    struct utsname systemInfo;
    uname(&systemInfo);
    const char *machine = systemInfo.machine;

    if (@available(iOS 27, *)) {
        return strcmp(machine, "iPad8,11") != 0 && strcmp(machine, "iPad8,12") != 0;
    }

    BOOL isPad = strncmp(machine, "iPad", 4) == 0;
    int major = 0, minor = 0;
    if (sscanf(machine + (isPad ? 4 : 6), "%d,%d", &major, &minor) != 2) {
        return YES;
    }
    double divisor = 1;
    for (int m = minor; m > 0; m /= 10) divisor *= 10;
    double version = major + minor / divisor;
    return version >= (isPad ? 14.5 : 14.2);
}

BOOL jessi_is_txm_device(void) {
    static BOOL result = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!jessi_is_ios26_or_later()) return;
        BOOL known = NO;
        BOOL firmwareHasTxm = jessi_probe_txm_firmware(&known);
        result = known ? firmwareHasTxm : jessi_model_has_txm();
    });
    return result;
}

BOOL jessi_is_trollstore_installed(void) {
    NSString *container = NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent;
    return access([container stringByAppendingPathComponent:@"_TrollStore"].fileSystemRepresentation, F_OK) == 0 ||
           access([container stringByAppendingPathComponent:@"_TrollStoreLite"].fileSystemRepresentation, F_OK) == 0;
}

static NSString *jessi_jailbreak_scheme(void) {
    static NSString *scheme = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id value = [NSBundle.mainBundle objectForInfoDictionaryKey:@"JESSIJailbreakType"];
        if ([value isKindOfClass:[NSString class]] && [value length] > 0) scheme = [value lowercaseString];
    });
    return scheme;
}

BOOL jessi_is_jailbreak_installed(void) {
    return jessi_jailbreak_scheme() != nil;
}

const char *jessi_jailbreak_type(void) {
    NSString *scheme = jessi_jailbreak_scheme();
    if (!scheme) return NULL;

    NSString *path = NSBundle.mainBundle.bundlePath.stringByResolvingSymlinksInPath;
    if ([path containsString:@"/.jbroot-"]) return "Roothide";
    if ([path hasPrefix:@"/var/jb/"] || [path hasPrefix:@"/private/var/jb/"] || [path containsString:@"/procursus/"]) return "Rootless";
    if ([path hasPrefix:@"/Applications/"]) return "Rootful";

    if ([scheme isEqualToString:@"roothide"]) return "Roothide";
    if ([scheme isEqualToString:@"rootless"]) return "Rootless";
    if ([scheme isEqualToString:@"rootful"]) return "Rootful";
    return "Unknown";
}

BOOL jessi_has_trollstore_privileges(void) {
    return jessi_is_trollstore_installed() || jessi_is_jailbreak_installed();
}

BOOL jessi_is_livecontainer_installed(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *logpath = [docs stringByAppendingPathComponent:@"uhislivecontainerinstalledorlikenahnotsomuch.log"];
    NSMutableString *log = [NSMutableString string];

    [log appendString:@"\nloaded images:\n"];

    BOOL detected = NO;

    uint32_t count = _dyld_image_count();
    [log appendFormat:@"image count: %u\n\n", count];

    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;

        NSString *lower = [[NSString stringWithUTF8String:name] lowercaseString];
        BOOL match = [lower containsString:@"tweakinjector.dylib"] || [lower containsString:@"tweakloader.dylib"];

        [log appendFormat:@"[%u] %s %s\n",
            i,
            name,
            match ? "<- aha!" : ""
        ];

        if (match) {
            detected = YES;
        }
    }

    [log appendFormat:@"\nlivecontainer detected: %s\n", detected ? "yeah" : "fuck nah"];
    [log writeToFile:logpath atomically:YES encoding:NSUTF8StringEncoding error:nil];

    return detected;
}

const char * _Nullable jessi_team_identifier(void) {
    SecTaskRef task = SecTaskCreateFromSelf(NULL);
    if (!task) return NULL;

    CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.developer.team-identifier"), NULL);
    if (value && CFGetTypeID(value) == CFStringGetTypeID()) {
        NSString *team = [(__bridge NSString *)value copy];
        CFRelease(value);
        if (team.length > 0) {
            return strdup(team.UTF8String);
        }
        return NULL;
    }
    if (value) CFRelease(value);

    value = SecTaskCopyValueForEntitlement(task, CFSTR("application-identifier"), NULL);
    if (value && CFGetTypeID(value) == CFStringGetTypeID()) {
        NSString *appID = [(__bridge NSString *)value copy];
        CFRelease(value);
        if (appID.length > 0) {
            NSArray<NSString *> *parts = [appID componentsSeparatedByString:@"."];
            NSString *prefix = parts.firstObject ?: @"";
            if (prefix.length > 0) {
                return strdup(prefix.UTF8String);
            }
        }
        return NULL;
    }
    if (value) CFRelease(value);

    return NULL;
}
