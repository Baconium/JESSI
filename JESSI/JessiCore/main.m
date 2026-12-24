#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <string.h>
#import <stdlib.h>

#import "JessiAppDelegate.h"
#import "JESSI-Swift.h"

int jessi_server_main(int argc, char *argv[]);
int jessi_tool_main(int argc, char *argv[]);
int jessi_cloudflared_main(int argc, char *argv[]);
int jessi_playit_main(int argc, char *argv[]);
#if JESSI_TUNNEL
int jessi_pro_main(void);
#endif

static BOOL streq(const char *a, const char *b) {
    return (a && b && strcmp(a, b) == 0);
}

static const char *getenv_nonempty(const char *k) {
    const char *v = getenv(k);
    return (v && *v) ? v : NULL;
}

static NSString *const kJessiBundleId = @"com.baconmania.jessi";
static NSString *(*gOrigBundleIdentifier)(id, SEL) = NULL;

static NSString *jessi_bundleIdentifier(NSBundle *self, SEL _cmd) {
    if (!gOrigBundleIdentifier) {
        return kJessiBundleId;
    }

    NSString *bid = gOrigBundleIdentifier(self, _cmd);
    if (bid.length > 0) {
        return bid;
    }

    if (self == [NSBundle mainBundle]) {
        return kJessiBundleId;
    }

    return bid;
}

static void jessi_install_bundleid_fallback(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = [NSBundle class];
        SEL sel = @selector(bundleIdentifier);
        Method method = class_getInstanceMethod(cls, sel);
        if (!method) {
            return;
        }

        IMP oldImp = method_getImplementation(method);
        gOrigBundleIdentifier = (NSString *(*)(id, SEL))oldImp;
        method_setImplementation(method, (IMP)jessi_bundleIdentifier);
    });
}

__attribute__((visibility("default"))) int main(int argc, char *argv[]) {
    static BOOL s_appLaunched = NO;

    BOOL isMainThread = pthread_main_np() != 0;

    if (argc == 3 && streq(argv[1], "--server-backup")) {
        @autoreleasepool {
            NSString *directory = [NSString stringWithUTF8String:argv[2]];
            if (!directory) return 2;
            return [JessiSwiftUIEntry runServerBackupAtPath:directory];
        }
    }

    if (argc > 1 && argv[1] && streq(argv[1], "--server")) {
        return jessi_server_main(argc - 1, argv + 1);
    }

    if (argc > 1 && argv[1] && streq(argv[1], "--tool")) {
        return jessi_tool_main(argc - 1, argv + 1);
    }

    if (argc > 1 && argv[1] && streq(argv[1], "--cloudflared")) {
        return jessi_cloudflared_main(argc - 1, argv + 1);
    }

#if JESSI_TUNNEL
    if (argc == 2 && streq(argv[1], "--pro-tunnel")) {
        return jessi_pro_main();
    }
#endif

    if (argc > 1 && argv[1] && streq(argv[1], "--playit")) {
        return jessi_playit_main(argc - 1, argv + 1);
    }

    const char *jliRelaunch = getenv_nonempty("JESSI_LAUNCHED_BY_JLI");
    if (jliRelaunch) {
        const char *mode = getenv_nonempty("JESSI_MODE");

        if (mode && streq(mode, "tool")) {
            const char *jar = getenv_nonempty("JESSI_TOOL_JAR");
            const char *ver = getenv_nonempty("JESSI_TOOL_JAVA_VERSION");
            const char *wd  = getenv_nonempty("JESSI_TOOL_WORKDIR");
            const char *argsPath  = getenv_nonempty("JESSI_TOOL_ARGS_PATH");

            if (jar && ver && wd) {
                char *argv0 = "--tool";
                char *argv1 = (char *)jar;
                char *argv2 = (char *)ver;
                char *argv3 = (char *)wd;
                char *argv4 = (char *)(argsPath ? argsPath : "");
                char *argvv[] = { argv0, argv1, argv2, argv3, argv4, NULL };
                return jessi_tool_main(argsPath ? 5 : 4, argvv);
            }

            return 0;
        }

        const char *jar = getenv_nonempty("JESSI_SERVER_JAR");
        const char *ver = getenv_nonempty("JESSI_SERVER_JAVA_VERSION");
        const char *wd  = getenv_nonempty("JESSI_SERVER_WORKDIR");

        if (jar && ver && wd) {
            char *argv0 = "--server";
            char *argv1 = (char *)jar;
            char *argv2 = (char *)ver;
            char *argv3 = (char *)wd;
            char *argvv[] = { argv0, argv1, argv2, argv3, NULL };
            return jessi_server_main(4, argvv);
        }

        return 0;
    }

    if (s_appLaunched) {
        return 0;
    }
    s_appLaunched = YES;

    if (!isMainThread) {
        return 0;
    }

    @autoreleasepool {
        jessi_install_bundleid_fallback();
        (void)[[NSBundle mainBundle] bundleIdentifier];
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([JessiAppDelegate class]));
    }
}
