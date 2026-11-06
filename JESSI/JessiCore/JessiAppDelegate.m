#import "JessiAppDelegate.h"
#import "JESSI-Swift.h"

@interface JessiSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation JessiSceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [JessiSwiftUIEntry makeRootTabViewController];
    [self.window makeKeyAndVisible];
}

@end

@implementation JessiAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    [JessiPaths migrateLegacyStorage];

    return YES;
}

@end
