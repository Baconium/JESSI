#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const JessiPumpkinLibraryFileName;

@protocol JessiServerServiceDelegate <NSObject>
- (void)serverServiceDidAppendConsole:(NSString *)text reset:(BOOL)reset directory:(nullable NSString *)directory;
- (void)serverServiceDidChangeRunning:(BOOL)isRunning stoppedServerDirectory:(nullable NSString *)directory;
@optional
- (void)serverServiceDidFailToEnableJIT:(NSString *)message;
@end

@interface JessiServerService : NSObject
@property (class, nonatomic, readonly) NSInteger activeGamePort;
@property (nonatomic, assign, nullable) id<JessiServerServiceDelegate> delegate;
@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly) BOOL stopWillCloseApp;
@property (nonatomic, copy, readonly, nullable) NSString *activeServerDir;

- (NSArray<NSString *> *)availableServerFolders;
- (NSString *)serversRoot;
- (BOOL)isPumpkinServerNamed:(NSString *)serverName;

- (void)startServerNamed:(NSString *)serverName;
- (void)startServerNamed:(NSString *)serverName withJavaVersion:(nullable NSString *)javaVersionOverride;
- (void)stopServer;
- (void)clearConsole;
- (BOOL)sendRcon:(NSString *)command;
- (NSString *)cleanupStaleJVMProcessesOnMac;

- (void)importServerJarFromURL:(NSURL *)url serverNameHint:(NSString *)nameHint completion:(void (^)(NSError * _Nullable error, NSString * _Nullable serverName))completion;

@end

NS_ASSUME_NONNULL_END
